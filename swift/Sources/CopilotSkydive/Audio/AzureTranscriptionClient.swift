import Foundation

// MARK: - Models

/// Standalone Azure Voice Live v1 Realtime transcription models (`intent=transcription`).
/// Model selection is always sent inside `session.update`, never in the WebSocket URL query string.
public enum AzureTranscriptionModel: String, CaseIterable, Codable, Sendable, Equatable, Hashable {
    case streamingASR = "azure-streaming-asr"
    case streamingASRV25 = "azure-streaming-asr-v25"
    case batchASR = "azure-batch-asr"
    case azureSpeech = "azure-speech"
    case azureSpeechStreaming = "azure-speech-streaming"
    case gpt4oTranscribe = "gpt-4o-transcribe"

    public static let `default`: AzureTranscriptionModel = .streamingASR

    /// Whether this model emits streaming replaceable `intermediate` / `delta` hypotheses.
    public var supportsStreamingPartials: Bool {
        switch self {
        case .streamingASR, .streamingASRV25, .azureSpeechStreaming:
            return true
        case .batchASR, .azureSpeech, .gpt4oTranscribe:
            return false
        }
    }

    /// Whether this model uses client-committed turns (`turn_detection: null`) by default in GA v1.
    public var prefersClientCommit: Bool {
        switch self {
        case .streamingASR, .streamingASRV25, .batchASR:
            return true
        case .azureSpeech, .azureSpeechStreaming, .gpt4oTranscribe:
            return false
        }
    }
}

// MARK: - Configuration, Events & Errors

/// Runtime configuration for `AzureTranscriptionClient`.
public struct AzureTranscriptionConfiguration: Sendable, Equatable {
    /// Default local idle silence timeout (seconds) before proactively entering `.dormant` (5 minutes).
    public static let defaultIdleDormancySeconds: Double = 300.0
    /// Default periodic WebSocket `sendPing` keepalive interval (seconds) while `.ready` and idle.
    public static let defaultKeepalivePingIntervalSeconds: Double = 25.0
    /// Default per-utterance deadline (seconds) waiting for an ASR `.completed` Final after commit.
    public static let defaultCommitFinalTimeoutSeconds: Double = 3.0
    /// Environment variable overriding `commitFinalTimeoutSeconds` (`<= 0` disables client-side deadlines).
    public static let commitFinalTimeoutEnvKey = "SKYDIVE_ASR_FINAL_TIMEOUT_SECONDS"
    /// Consecutive timed-out commits required before triggering bounded WebSocket stall recovery.
    public static let defaultStallRecoveryTimeoutThreshold: Int = 2
    /// Minimum interval (seconds) between bounded stall-recovery reconnect attempts.
    public static let defaultStallRecoveryCooldownSeconds: Double = 10.0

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
    /// Periodic WebSocket `sendPing` keepalive interval (seconds) while `.ready` and idle (`<= 0` disables).
    public var keepalivePingIntervalSeconds: Double
    /// Independent per-utterance deadline (seconds) waiting for `.completed` Final after commit.
    /// `nil` defers to `EnvConfig` (`SKYDIVE_ASR_FINAL_TIMEOUT_SECONDS`, default `3.0s`); `<= 0` disables.
    public var commitFinalTimeoutSeconds: Double?
    /// Consecutive timed-out commits without a valid Final before triggering bounded WS reconnect (`<= 0` disables).
    public var stallRecoveryTimeoutThreshold: Int
    /// Cooldown (seconds) between stall-recovery reconnects to prevent reconnect storms.
    public var stallRecoveryCooldownSeconds: Double

    public var serverVADEnabled: Bool {
        turnDetectionMode.serverVADEnabled
    }

    /// Resolves `SKYDIVE_ASR_FINAL_TIMEOUT_SECONDS` from `EnvConfig`, falling back to `defaultCommitFinalTimeoutSeconds` (`3.0s`).
    public static func resolveCommitFinalTimeoutSeconds(from config: EnvConfig) -> Double {
        guard let raw = config[commitFinalTimeoutEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Double(raw),
              parsed.isFinite else {
            return defaultCommitFinalTimeoutSeconds
        }
        return parsed > 0 ? parsed : 0.0
    }

    /// Returns the effective per-utterance deadline (seconds), honoring an explicit override over `EnvConfig`.
    public func effectiveCommitFinalTimeoutSeconds(config: EnvConfig = .shared) -> Double {
        if let explicit = commitFinalTimeoutSeconds {
            return (explicit.isFinite && explicit > 0) ? explicit : 0.0
        }
        return Self.resolveCommitFinalTimeoutSeconds(from: config)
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
        idleDormancySeconds: Double = AzureTranscriptionConfiguration.defaultIdleDormancySeconds,
        keepalivePingIntervalSeconds: Double = AzureTranscriptionConfiguration.defaultKeepalivePingIntervalSeconds,
        commitFinalTimeoutSeconds: Double? = nil,
        stallRecoveryTimeoutThreshold: Int = AzureTranscriptionConfiguration.defaultStallRecoveryTimeoutThreshold,
        stallRecoveryCooldownSeconds: Double = AzureTranscriptionConfiguration.defaultStallRecoveryCooldownSeconds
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
            idleDormancySeconds: idleDormancySeconds,
            keepalivePingIntervalSeconds: keepalivePingIntervalSeconds,
            commitFinalTimeoutSeconds: commitFinalTimeoutSeconds,
            stallRecoveryTimeoutThreshold: stallRecoveryTimeoutThreshold,
            stallRecoveryCooldownSeconds: stallRecoveryCooldownSeconds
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
        idleDormancySeconds: Double = AzureTranscriptionConfiguration.defaultIdleDormancySeconds,
        keepalivePingIntervalSeconds: Double = AzureTranscriptionConfiguration.defaultKeepalivePingIntervalSeconds,
        commitFinalTimeoutSeconds: Double? = nil,
        stallRecoveryTimeoutThreshold: Int = AzureTranscriptionConfiguration.defaultStallRecoveryTimeoutThreshold,
        stallRecoveryCooldownSeconds: Double = AzureTranscriptionConfiguration.defaultStallRecoveryCooldownSeconds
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
        self.keepalivePingIntervalSeconds = (keepalivePingIntervalSeconds.isFinite && keepalivePingIntervalSeconds > 0)
            ? keepalivePingIntervalSeconds
            : 0.0
        if let explicit = commitFinalTimeoutSeconds {
            self.commitFinalTimeoutSeconds = (explicit.isFinite && explicit > 0) ? explicit : 0.0
        } else {
            self.commitFinalTimeoutSeconds = nil
        }
        self.stallRecoveryTimeoutThreshold = max(0, stallRecoveryTimeoutThreshold)
        self.stallRecoveryCooldownSeconds = (stallRecoveryCooldownSeconds.isFinite && stallRecoveryCooldownSeconds >= 0)
            ? stallRecoveryCooldownSeconds
            : 0.0
    }
}

/// Immutable per-utterance ledger record tracking one committed ASR utterance awaiting its `.completed` Final.
public struct PendingASRCommit: Sendable, Equatable {
    public let utteranceID: String
    public let telemetryUtteranceID: String?
    public let itemID: String?
    public let commitMonotonicTime: TimeInterval
    public let connectionGeneration: UInt64
    public let deadlineSeconds: Double
    public let commitReason: String?

    public init(
        utteranceID: String,
        telemetryUtteranceID: String? = nil,
        itemID: String? = nil,
        commitMonotonicTime: TimeInterval,
        connectionGeneration: UInt64,
        deadlineSeconds: Double,
        commitReason: String? = nil
    ) {
        self.utteranceID = utteranceID
        self.telemetryUtteranceID = telemetryUtteranceID
        self.itemID = itemID
        self.commitMonotonicTime = commitMonotonicTime
        self.connectionGeneration = connectionGeneration
        self.deadlineSeconds = deadlineSeconds
        self.commitReason = commitReason
    }
}

/// Public events emitted by `AzureTranscriptionClient`.
public enum AzureTranscriptionEvent: Sendable, Equatable {
    case connected(model: String)
    case disconnected(reason: String)
    case speechStarted
    case speechStopped(endpointLatencyMs: Double? = nil, metrics: SpeechUtteranceMetrics? = nil)
    /// The started utterance will not produce a final transcript.
    case speechDiscarded(reason: SpeechDiscardReason = .shortBurst)
    case intermediateHypothesis(String, itemID: String? = nil, metrics: SpeechUtteranceMetrics? = nil)
    case delta(String, itemID: String? = nil, metrics: SpeechUtteranceMetrics? = nil)
    case stablePartial(String, itemID: String? = nil, metrics: SpeechUtteranceMetrics? = nil)
    case completed(itemID: String, transcript: String, metrics: SpeechUtteranceMetrics? = nil)
    case commitTimedOut(utteranceID: String, itemID: String?, connectionGeneration: UInt64, elapsedMs: Double)
    case error(code: String?, message: String, itemID: String? = nil)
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

/// Stage-breakdown telemetry captured across one Azure Voice Live WebSocket handshake
/// (`connect` / dormant wake / reconnect → `session.created` → `session.updated`).
public struct AzureTranscriptionHandshakeTelemetry: Sendable, Equatable {
    public let model: String
    public let vad: String
    public let connectTrigger: String
    public let authMs: Double
    public let wsOpenMs: Double
    public let sessionUpdatedMs: Double
    public let bufferedPcmMs: Double
    public let oldestPcmAgeMs: Double
    public let connectionGeneration: UInt64

    public init(
        model: String,
        vad: String,
        connectTrigger: String,
        authMs: Double,
        wsOpenMs: Double,
        sessionUpdatedMs: Double,
        bufferedPcmMs: Double,
        oldestPcmAgeMs: Double,
        connectionGeneration: UInt64
    ) {
        self.model = model
        self.vad = vad
        self.connectTrigger = connectTrigger
        self.authMs = authMs
        self.wsOpenMs = wsOpenMs
        self.sessionUpdatedMs = sessionUpdatedMs
        self.bufferedPcmMs = bufferedPcmMs
        self.oldestPcmAgeMs = oldestPcmAgeMs
        self.connectionGeneration = connectionGeneration
    }
}

/// Protocol abstraction for standalone transcription clients (allows mocking in session orchestrators).
public protocol AzureTranscriptionTransport: Sendable {
    func setEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent) -> Void) async
    /// Registers a context-aware handler receiving `(event, telemetryUtteranceID)` so each voice
    /// event carries its immutable ASR-allocated utterance ID across async boundaries.
    func setContextualEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent, String?) -> Void) async
    func connect() async throws
    /// Connects with an explicit telemetry trigger tag (e.g. `"prewarm"`, `"voice_resume"`, `"first_audio"`).
    func connect(trigger: String) async throws
    func disconnect() async
    func connected() async -> Bool
    func appendAudioPCM16(_ pcmData: Data) async
    func commitAudioBuffer() async throws
    func clearAudioBuffer() async throws
    /// Returns and clears the measured client-side endpointing latency (ms) from the most recent `.speechStopped` event, or `nil` when server-side VAD fired.
    nonisolated func consumeLastEndpointLatencyMs() -> Double?
    /// Peeks the utterance/item identifier associated with the most recent `.speechStopped` event, if available.
    nonisolated func lastSpeechStoppedItemID() -> String?
    /// Peeks the exact commit-time partial snapshot captured at `.speechStopped` for `utteranceID` (`""` when empty, `nil` when unavailable or mismatched).
    nonisolated func lastSpeechStoppedPartialTranscript(forUtteranceID utteranceID: String) -> String?
    /// Resolves a completed server `item_id` back to the utterance identifier exposed at `.speechStopped`, if mapped.
    nonisolated func resolveUtteranceID(forCompletedItemID itemID: String) -> String?
    /// Whether this transcription transport emits `voice.partial_clause_timeline` telemetry directly on completion.
    nonisolated var emitsPartialClauseTimelineTelemetry: Bool { get }
    /// Whether this transcription transport emits `transcription.connected` telemetry directly on handshake completion.
    nonisolated var emitsConnectedTelemetry: Bool { get }
    /// Returns the runtime-active VAD telemetry tag (e.g. `"silero_vad"`, `"silero_vad+smart_turn"`,
    /// `"client_energy"`, `"client_energy+smart_turn"`, `"azure_semantic_vad"`, `"server_vad"`, `"manual"`),
    /// or `nil` when the transport does not expose runtime detector state.
    func activeVADMode() async -> String?
    /// Registers an optional lightweight callback fired when the transcription transport transitions
    /// into or out of silent `.dormant` mode without emitting noisy protocol events.
    func setDormancyHandler(_ handler: @escaping @Sendable (Bool) -> Void) async
    /// Proactively reconnects a `.dormant` transcription transport back toward `.ready` without
    /// waiting for incoming speech frames. Returns `true` when a wake reconnect was initiated.
    @discardableResult
    func wakeIfDormant() async -> Bool
    /// Proactively reconnects a `.dormant` transcription transport with an explicit telemetry trigger tag.
    @discardableResult
    func wakeIfDormant(trigger: String) async -> Bool
    /// Returns `true` when a connection or handshake is already active or pending (including `.dormant`),
    /// so non-blocking prewarm avoids tearing down an externally initiated session.
    func hasActiveOrPendingConnection() async -> Bool
    /// Returns the monotonic connection generation identifier of the underlying socket (`0` if unversioned).
    func currentConnectionGeneration() async -> UInt64
    /// Disconnects only when `currentConnectionGeneration()` still matches `expectedGeneration`,
    /// preventing stale prewarm tasks from tearing down a newer voice session.
    func disconnectIfGeneration(_ expectedGeneration: UInt64) async
    /// Returns `true` when automatic background prewarm should be skipped under `XCTest` to avoid
    /// opening live network WebSockets when no test transport override is configured.
    nonisolated var skipsAutomaticPrewarmUnderXCTest: Bool { get }
}

public extension AzureTranscriptionTransport {
    func setContextualEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent, String?) -> Void) async {
        await setEventHandler { event in
            handler(event, nil)
        }
    }

    func connect(trigger: String) async throws {
        _ = trigger
        try await connect()
    }

    nonisolated func consumeLastEndpointLatencyMs() -> Double? { nil }
    nonisolated func lastSpeechStoppedItemID() -> String? { nil }
    nonisolated func lastSpeechStoppedPartialTranscript(forUtteranceID utteranceID: String) -> String? { nil }
    nonisolated func resolveUtteranceID(forCompletedItemID itemID: String) -> String? {
        itemID.isEmpty ? nil : itemID
    }
    nonisolated var emitsPartialClauseTimelineTelemetry: Bool { false }
    nonisolated var emitsConnectedTelemetry: Bool { false }
    func activeVADMode() async -> String? { nil }
    func setDormancyHandler(_ handler: @escaping @Sendable (Bool) -> Void) async {}
    @discardableResult
    func wakeIfDormant() async -> Bool { false }
    @discardableResult
    func wakeIfDormant(trigger: String) async -> Bool {
        _ = trigger
        return await wakeIfDormant()
    }
    func hasActiveOrPendingConnection() async -> Bool { await connected() }
    func currentConnectionGeneration() async -> UInt64 { 0 }
    func disconnectIfGeneration(_ expectedGeneration: UInt64) async {
        guard await currentConnectionGeneration() == expectedGeneration else { return }
        await disconnect()
    }
    nonisolated var skipsAutomaticPrewarmUnderXCTest: Bool { false }
}

private final class AtomicLastValueBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?

    func store(_ value: T?) {
        lock.lock()
        stored = value
        lock.unlock()
    }

    func peek() -> T? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func take() -> T? {
        lock.lock()
        let value = stored
        stored = nil
        lock.unlock()
        return value
    }
}

private final class AtomicStoppedPartialStore: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    private var order: [String] = []

    func store(utteranceID: String?, text: String) {
        guard let utteranceID, !utteranceID.isEmpty else { return }
        lock.withLock {
            if values[utteranceID] == nil {
                order.append(utteranceID)
                if order.count > 8 { values.removeValue(forKey: order.removeFirst()) }
            }
            values[utteranceID] = text
        }
    }

    func peek(utteranceID: String) -> String? {
        guard !utteranceID.isEmpty else { return nil }
        return lock.withLock { values[utteranceID] }
    }

    func clear() {
        lock.withLock { values.removeAll(); order.removeAll() }
    }
}

private final class AtomicUtteranceAliasMap: @unchecked Sendable {
    private let lock = NSLock()
    private var map: [String: String] = [:]
    private var order: [String] = []
    private let capacity = 64

    func store(serverItemID: String, utteranceID: String) {
        guard !serverItemID.isEmpty, !utteranceID.isEmpty else { return }
        lock.lock()
        if map[serverItemID] == nil {
            order.append(serverItemID)
        }
        map[serverItemID] = utteranceID
        while order.count > capacity {
            let evicted = order.removeFirst()
            map.removeValue(forKey: evicted)
        }
        lock.unlock()
    }

    func take(serverItemID: String) -> String? {
        guard !serverItemID.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return map.removeValue(forKey: serverItemID)
    }

    func clear() {
        lock.lock()
        map.removeAll()
        order.removeAll()
        lock.unlock()
    }
}

// MARK: - Streaming Partial Transcript Two-Buffer Model

/// Two-buffer streaming partial transcript accumulator matching Azure Voice Live v1 semantics:
/// - `conversation.item.input_audio_transcription.delta` appends committed text to `confirmedPrefix`
///   and clears the superseded `provisionalSuffix`.
/// - `conversation.item.input_audio_transcription.intermediate` replaces `provisionalSuffix` after
///   `confirmedPrefix`; an empty string (`""`) clears `provisionalSuffix` while retaining `confirmedPrefix`.
/// - `completed`, transcription failure, and turn/session resets clear both buffers.
public struct StreamingPartialTranscriptBuffer: Sendable, Equatable {
    public private(set) var confirmedPrefix: String = ""
    public private(set) var provisionalSuffix: String = ""

    public init() {}

    /// Combined live hypothesis (`confirmedPrefix + provisionalSuffix`).
    public var combinedText: String {
        confirmedPrefix + provisionalSuffix
    }

    public var isEmpty: Bool {
        confirmedPrefix.isEmpty && provisionalSuffix.isEmpty
    }

    /// Appends committed incremental `delta` text to `confirmedPrefix` and clears the
    /// superseded `provisionalSuffix` to prevent double-duplication.
    @discardableResult
    public mutating func applyDelta(_ delta: String) -> String {
        confirmedPrefix.append(delta)
        provisionalSuffix = ""
        return combinedText
    }

    /// Replaces `provisionalSuffix` after `confirmedPrefix`.
    /// Passing `""` clears `provisionalSuffix` while preserving `confirmedPrefix`.
    @discardableResult
    public mutating func applyIntermediate(_ intermediate: String) -> String {
        provisionalSuffix = intermediate
        return combinedText
    }

    /// Clears both `confirmedPrefix` and `provisionalSuffix`.
    public mutating func reset() {
        confirmedPrefix = ""
        provisionalSuffix = ""
    }
}

// MARK: - Partial ASR Shadow Speculation Evaluation

/// Pure text-structural divergence classification under `strictPromotionKey` (logged as enum only).
public enum PartialASRStrictDiffKind: String, Sendable, Equatable, CaseIterable {
    case identical = "identical"
    case outerWhitespace = "outer_whitespace"
    case trailingPunctuation = "trailing_punctuation"
    case internalPunctuation = "internal_punctuation"
    case internalWhitespace = "internal_whitespace"
    case caseOnly = "case_only"
    case tailAppend = "tail_append"
    case tailDelete = "tail_delete"
    case lexicalRewrite = "lexical_rewrite"
}

/// Monotonic timestamps and pre-commit partial ASR state captured for a single utterance
/// to evaluate zero-cost Shadow Mode partial speculation and continuous mid-utterance partial timelines
/// when the final transcript arrives.
public struct PartialASRShadowSnapshot: Sendable, Equatable {
    public let lastVoicedFrameAt: TimeInterval?
    public let smartTurnCommitAt: TimeInterval?
    public let firstStablePartialAt: TimeInterval?
    public let partialTranscript: String?
    public let firstStablePartial: String?
    public let stoppedLatestPartial: String?
    public let stablePartialRevised: Bool
    /// Continuous mid-utterance partial tracking fields (populated without requiring 160ms trailing silence).
    public let speechStartedAt: TimeInterval?
    public let firstPartialAt: TimeInterval?
    public let partialRevisionCount: Int
    public let firstActionableClauseAt: TimeInterval?
    public let clausePrefixCandidate: String?

    public init(
        lastVoicedFrameAt: TimeInterval? = nil,
        smartTurnCommitAt: TimeInterval? = nil,
        firstStablePartialAt: TimeInterval? = nil,
        partialTranscript: String? = nil,
        firstStablePartial: String? = nil,
        stoppedLatestPartial: String? = nil,
        stablePartialRevised: Bool = false,
        speechStartedAt: TimeInterval? = nil,
        firstPartialAt: TimeInterval? = nil,
        partialRevisionCount: Int = 0,
        firstActionableClauseAt: TimeInterval? = nil,
        clausePrefixCandidate: String? = nil
    ) {
        self.lastVoicedFrameAt = lastVoicedFrameAt
        self.smartTurnCommitAt = smartTurnCommitAt
        self.firstStablePartialAt = firstStablePartialAt
        let resolvedStable = firstStablePartial ?? ((firstStablePartialAt != nil) ? partialTranscript : nil)
        let resolvedStopped = stoppedLatestPartial ?? partialTranscript
        self.firstStablePartial = resolvedStable
        self.stoppedLatestPartial = resolvedStopped
        self.partialTranscript = partialTranscript ?? resolvedStable ?? resolvedStopped
        self.stablePartialRevised = stablePartialRevised
        self.speechStartedAt = speechStartedAt
        self.firstPartialAt = firstPartialAt
        self.partialRevisionCount = max(0, partialRevisionCount)
        self.firstActionableClauseAt = firstActionableClauseAt
        self.clausePrefixCandidate = clausePrefixCandidate
    }

    public func withCommitTimestamp(_ commitAt: TimeInterval) -> PartialASRShadowSnapshot {
        PartialASRShadowSnapshot(
            lastVoicedFrameAt: lastVoicedFrameAt,
            smartTurnCommitAt: commitAt,
            firstStablePartialAt: firstStablePartialAt,
            firstStablePartial: firstStablePartial,
            stoppedLatestPartial: stoppedLatestPartial,
            stablePartialRevised: stablePartialRevised,
            speechStartedAt: speechStartedAt,
            firstPartialAt: firstPartialAt,
            partialRevisionCount: partialRevisionCount,
            firstActionableClauseAt: firstActionableClauseAt,
            clausePrefixCandidate: clausePrefixCandidate
        )
    }
}

/// Phase 0A continuous mid-utterance partial clause timeline emitted as `"voice.partial_clause_timeline"`.
public struct PartialClauseTimelineEvaluation: Sendable, Equatable {
    public let partialRevisionCount: Int
    public let firstPartialAt: TimeInterval?
    public let firstActionableClauseAt: TimeInterval?
    /// Accurate acoustic EOS lead: `(lastVoicedFrameAt - firstActionableClauseAt) * 1000` (never inflated by Smart-Turn commit lag).
    public let firstActionablePrefixBeforeAcousticEOSMs: Double?
    /// Commit-boundary lead: `(smartTurnCommitAt - firstActionableClauseAt) * 1000`.
    public let firstActionablePrefixBeforeCommitMs: Double?
    /// Backwards-compatible summary lead (strictly equals acoustic EOS lead when `lastVoicedFrameAt` is known, else commit lead).
    public let firstActionablePrefixBeforeEOSMs: Double?
    public let utteranceDurationMs: Double?
    public let clausePrefixCandidate: String?
    public let clausePrefixChars: Int
    public let clausePrefixMatchedFinal: Bool
    public let hadStablePartial: Bool

    public init(
        partialRevisionCount: Int,
        firstPartialAt: TimeInterval?,
        firstActionableClauseAt: TimeInterval?,
        firstActionablePrefixBeforeAcousticEOSMs: Double? = nil,
        firstActionablePrefixBeforeCommitMs: Double? = nil,
        firstActionablePrefixBeforeEOSMs: Double?,
        utteranceDurationMs: Double?,
        clausePrefixCandidate: String?,
        clausePrefixChars: Int,
        clausePrefixMatchedFinal: Bool,
        hadStablePartial: Bool
    ) {
        self.partialRevisionCount = partialRevisionCount
        self.firstPartialAt = firstPartialAt
        self.firstActionableClauseAt = firstActionableClauseAt
        self.firstActionablePrefixBeforeAcousticEOSMs = firstActionablePrefixBeforeAcousticEOSMs
        self.firstActionablePrefixBeforeCommitMs = firstActionablePrefixBeforeCommitMs
        self.firstActionablePrefixBeforeEOSMs = firstActionablePrefixBeforeEOSMs
        self.utteranceDurationMs = utteranceDurationMs
        self.clausePrefixCandidate = clausePrefixCandidate
        self.clausePrefixChars = clausePrefixChars
        self.clausePrefixMatchedFinal = clausePrefixMatchedFinal
        self.hadStablePartial = hadStablePartial
    }
}

/// Deterministic Shadow Mode evaluation metrics emitted as `"voice.partial_shadow_eval"`.
public struct PartialASRShadowEvaluation: Sendable, Equatable {
    public let commitToFinalMs: Double?
    public let lastVoicedToFinalMs: Double?
    public let hadStablePartial: Bool
    public let hadStoppedPartial: Bool
    public let stablePartialRevised: Bool
    public let exactMatch: Bool
    public let prefixMatch: Bool
    public let speculativeLeadMs: Double
    public let stableStrictMatch: Bool
    public let stoppedStrictMatch: Bool
    public let stableStrictDiffKind: PartialASRStrictDiffKind?
    public let stoppedStrictDiffKind: PartialASRStrictDiffKind?
    public let strictDiffKind: PartialASRStrictDiffKind?
    public let firstStablePartialChars: Int
    public let stoppedLatestPartialChars: Int
    public let finalChars: Int

    public init(
        commitToFinalMs: Double?, lastVoicedToFinalMs: Double?,
        hadStablePartial: Bool, hadStoppedPartial: Bool = false, stablePartialRevised: Bool = false,
        exactMatch: Bool, prefixMatch: Bool, speculativeLeadMs: Double,
        stableStrictMatch: Bool = false, stoppedStrictMatch: Bool = false,
        stableStrictDiffKind: PartialASRStrictDiffKind? = nil, stoppedStrictDiffKind: PartialASRStrictDiffKind? = nil,
        strictDiffKind: PartialASRStrictDiffKind? = nil,
        firstStablePartialChars: Int = 0, stoppedLatestPartialChars: Int = 0, finalChars: Int = 0
    ) {
        self.commitToFinalMs = commitToFinalMs
        self.lastVoicedToFinalMs = lastVoicedToFinalMs
        self.hadStablePartial = hadStablePartial
        self.hadStoppedPartial = hadStoppedPartial
        self.stablePartialRevised = stablePartialRevised
        self.exactMatch = exactMatch
        self.prefixMatch = prefixMatch
        self.speculativeLeadMs = speculativeLeadMs
        self.stableStrictMatch = stableStrictMatch
        self.stoppedStrictMatch = stoppedStrictMatch
        self.stableStrictDiffKind = stableStrictDiffKind
        self.stoppedStrictDiffKind = stoppedStrictDiffKind
        self.strictDiffKind = strictDiffKind ?? stoppedStrictDiffKind ?? stableStrictDiffKind
        self.firstStablePartialChars = firstStablePartialChars
        self.stoppedLatestPartialChars = stoppedLatestPartialChars
        self.finalChars = finalChars
    }
}

/// Pure, deterministic text normalization and Shadow Mode evaluation helpers for Partial ASR speculation.
public enum PartialASRShadowEvaluator {
    /// Minimum unchanged duration (ms) during trailing silence required for a partial hypothesis to be considered stable.
    public static let stablePartialMinDurationMs: Double = 160.0

    /// Minimum normalized longest-common-prefix ratio (`commonPrefix / max(partial.count, final.count)`)
    /// treated as a prefix match when `final` does not literally start with `partial`.
    public static let prefixMatchMinRatio: Double = 0.80

    private static let preservedMathAndCodeSymbols = CharacterSet(charactersIn: "+-$%#")
    private static let separatorCharacters = CharacterSet.punctuationCharacters
        .union(.whitespacesAndNewlines)
        .subtracting(preservedMathAndCodeSymbols)

    private static let trailingSentencePunctuation = CharacterSet(charactersIn: "。.,，!！?？")

    /// Strict text canonicalizer for TTFT-4 speculative promotion gating.
    /// ONLY trims leading/trailing whitespace and trailing sentence-end punctuation
    /// (`。`, `.`, `,`, `，`, `!`, `！`, `?`, `？`), preserving all internal punctuation,
    /// symbols, and letter case verbatim (so `"输入 A/B"` != `"输入 A.B"`, `"输入 1.5"` != `"输入 1/5"`,
    /// and `"type Hello"` != `"type HELLO!"`).
    public static func strictPromotionKey(_ text: String) -> String {
        let trimSet = CharacterSet.whitespacesAndNewlines
        var s = text.trimmingCharacters(in: trimSet)
        while let last = s.unicodeScalars.last,
              trailingSentencePunctuation.contains(last) || trimSet.contains(last) {
            s.unicodeScalars.removeLast()
        }
        return s
    }

    /// Returns `true` iff `partial` and `final` are strictly equivalent for speculative promotion
    /// (non-empty and identical after trimming surrounding whitespace and trailing sentence-end punctuation only).
    public static func matchesForSpeculativePromotion(partial: String, final: String) -> Bool {
        let lhs = strictPromotionKey(partial)
        let rhs = strictPromotionKey(final)
        return !lhs.isEmpty && lhs == rhs
    }

    /// Classifies the pure text-structural divergence between `partial` and `final` under
    /// `strictPromotionKey`. Returns `nil` whenever either strict key is empty, guaranteeing that
    /// `matchesForSpeculativePromotion == true` iff the kind is `.identical`, `.outerWhitespace`,
    /// or `.trailingPunctuation`.
    public static func classifyStrictDiff(partial: String, final: String) -> PartialASRStrictDiffKind? {
        let pKey = strictPromotionKey(partial)
        let fKey = strictPromotionKey(final)
        guard !pKey.isEmpty, !fKey.isEmpty else { return nil }
        if partial == final { return .identical }
        if partial.trimmingCharacters(in: .whitespacesAndNewlines)
            == final.trimmingCharacters(in: .whitespacesAndNewlines) {
            return .outerWhitespace
        }
        if pKey == fKey { return .trailingPunctuation }

        let pLower = pKey.lowercased()
        let fLower = fKey.lowercased()
        if pLower == fLower { return .caseOnly }
        if stripScalars(in: .whitespacesAndNewlines, from: pLower)
            == stripScalars(in: .whitespacesAndNewlines, from: fLower) {
            return .internalWhitespace
        }
        if stripScalars(in: separatorCharacters, from: pLower)
            == stripScalars(in: separatorCharacters, from: fLower) {
            return .internalPunctuation
        }
        if fLower.hasPrefix(pLower) && fLower.count > pLower.count { return .tailAppend }
        if pLower.hasPrefix(fLower) && pLower.count > fLower.count { return .tailDelete }
        return .lexicalRewrite
    }

    /// Classifies why speculative promotion was declined so TTFT-4.1 distinguishes benign streaming
    /// `tail_append` continuations (e.g. `"打开 Teams"` -> `"打开 Teams 然后给 Yulin 发消息"`) from
    /// genuine lexical rewrites or self-correction contradictions.
    ///
    /// Pure `.tailAppend` requires:
    /// 1. Final strictly starts with the speculated partial prefix (allowing only whitespace/case normalization
    ///    so internal symbol/number rewrites like `"1.5"` -> `"1/5"` are NEVER misclassified as `tail_append`).
    /// 2. The newly appended tail does NOT contain an explicit cancellation/negation contradiction.
    public static func classifySpeculativeMismatchKind(
        partial: String,
        final: String
    ) -> PartialASRStrictDiffKind {
        if let strict = classifyStrictDiff(partial: partial, final: final) {
            if strict == .tailAppend {
                let pLower = strictPromotionKey(partial).lowercased()
                let fLower = strictPromotionKey(final).lowercased()
                let appendedTail = String(fLower.dropFirst(pLower.count))
                return VoiceBrakeClassifier.containsNegationOrCancel(appendedTail)
                    ? .lexicalRewrite
                    : .tailAppend
            }
            if strict == .lexicalRewrite {
                let pCompact = stripScalars(in: .whitespacesAndNewlines, from: strictPromotionKey(partial).lowercased())
                let fCompact = stripScalars(in: .whitespacesAndNewlines, from: strictPromotionKey(final).lowercased())
                if !pCompact.isEmpty && fCompact.hasPrefix(pCompact) && fCompact.count > pCompact.count {
                    let appendedTail = String(fCompact.dropFirst(pCompact.count))
                    return VoiceBrakeClassifier.containsNegationOrCancel(appendedTail)
                        ? .lexicalRewrite
                        : .tailAppend
                }
            }
            return strict
        }
        return .lexicalRewrite
    }

    private static let clauseBoundaryTrimSet = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "。.,，!！?？;；:：、…"))

    /// Extracts an actionable leading clause prefix from a continuous mid-utterance partial
    /// based on explicit ZH/EN multi-clause connectors (used by `voice.partial_clause_timeline`).
    public static func extractActionableClausePrefix(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !VoiceBrakeClassifier.containsNegationOrCancel(trimmed) else { return nil }

        let cnConnectors = ["然后", "并且", "顺便", "接着", "再帮我", "再把", "帮我", "再", "并", "给", "把"]
        for connector in cnConnectors {
            if let range = trimmed.range(of: connector) {
                let prefix = String(trimmed[..<range.lowerBound])
                    .trimmingCharacters(in: clauseBoundaryTrimSet)
                let after = String(trimmed[range.upperBound...])
                    .trimmingCharacters(in: clauseBoundaryTrimSet)
                if prefix.count >= 4 && (!after.isEmpty || connector.count >= 2) {
                    return prefix
                }
            }
        }

        let lower = trimmed.lowercased()
        let enConnectors = [" and then ", " then ", " and "]
        for connector in enConnectors {
            if let range = lower.range(of: connector) {
                let prefixLen = lower.distance(from: lower.startIndex, to: range.lowerBound)
                if let prefixEnd = trimmed.index(trimmed.startIndex, offsetBy: prefixLen, limitedBy: trimmed.endIndex) {
                    let prefix = String(trimmed[..<prefixEnd])
                        .trimmingCharacters(in: clauseBoundaryTrimSet)
                    if prefix.split(whereSeparator: \.isWhitespace).count >= 2 {
                        return prefix
                    }
                }
            }
        }
        return nil
    }

    /// Evaluates Phase 0A continuous mid-utterance partial timeline metrics without requiring trailing silence.
    /// Separates true acoustic EOS lead (`lastVoicedFrameAt`) from commit-boundary lead (`smartTurnCommitAt`)
    /// so acoustic EOS lead is never inflated by Smart-Turn trailing silence / commit latency.
    public static func evaluateClauseTimeline(
        snapshot: PartialASRShadowSnapshot,
        finalTranscript: String,
        finalReceivedAt: TimeInterval
    ) -> PartialClauseTimelineEvaluation {
        let acousticEOSAt = snapshot.lastVoicedFrameAt
        let commitEOSAt = snapshot.smartTurnCommitAt
        let durationEndAt = acousticEOSAt ?? commitEOSAt ?? finalReceivedAt
        let startAt = snapshot.speechStartedAt ?? snapshot.firstPartialAt
        let utteranceDurationMs: Double? = startAt.map { max(0.0, (durationEndAt - $0) * 1000.0) }

        let acousticLeadMs: Double? = {
            guard let clauseAt = snapshot.firstActionableClauseAt, let voicedAt = acousticEOSAt else { return nil }
            return max(0.0, (voicedAt - clauseAt) * 1000.0)
        }()
        let commitLeadMs: Double? = {
            guard let clauseAt = snapshot.firstActionableClauseAt, let commitAt = commitEOSAt else { return nil }
            return max(0.0, (commitAt - clauseAt) * 1000.0)
        }()
        let summaryLeadMs: Double? = acousticLeadMs ?? commitLeadMs ?? snapshot.firstActionableClauseAt.map {
            max(0.0, (finalReceivedAt - $0) * 1000.0)
        }

        let candidateTrimmed = snapshot.clausePrefixCandidate?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normFinal = normalize(finalTranscript)
        let normCandidate = candidateTrimmed.map(normalize) ?? ""
        let matchedFinal = !normCandidate.isEmpty && !normFinal.isEmpty && normFinal.hasPrefix(normCandidate)
        let hadStablePartial = (snapshot.firstStablePartialAt != nil)
            && !(snapshot.firstStablePartial?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)

        return PartialClauseTimelineEvaluation(
            partialRevisionCount: snapshot.partialRevisionCount,
            firstPartialAt: snapshot.firstPartialAt,
            firstActionableClauseAt: snapshot.firstActionableClauseAt,
            firstActionablePrefixBeforeAcousticEOSMs: acousticLeadMs,
            firstActionablePrefixBeforeCommitMs: commitLeadMs,
            firstActionablePrefixBeforeEOSMs: summaryLeadMs,
            utteranceDurationMs: utteranceDurationMs,
            clausePrefixCandidate: (candidateTrimmed?.isEmpty == false) ? candidateTrimmed : nil,
            clausePrefixChars: candidateTrimmed?.count ?? 0,
            clausePrefixMatchedFinal: matchedFinal,
            hadStablePartial: hadStablePartial
        )
    }

    private static func stripScalars(in set: CharacterSet, from text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !set.contains($0) }))
    }

    /// Normalizes transcripts for bilingual (EN/ZH) partial-vs-final matching:
    /// lowercases, strips apostrophes and punctuation (while preserving math/code symbols `+`, `-`, `$`, `%`, `#`),
    /// collapses whitespace, and joins space-delimited scripts with a single ASCII space while joining CJK cleanly.
    public static func normalize(_ text: String) -> String {
        let segments = text.lowercased()
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "’", with: "")
            .components(separatedBy: separatorCharacters)
            .filter { !$0.isEmpty }
        guard !segments.isEmpty else { return "" }

        var result = segments[0]
        for idx in 1..<segments.count {
            let prev = segments[idx - 1]
            let next = segments[idx]
            if let prevLast = prev.unicodeScalars.last,
               let nextFirst = next.unicodeScalars.first,
               !isNoSpaceScriptScalar(prevLast),
               !isNoSpaceScriptScalar(nextFirst) {
                result.append(" ")
            }
            result.append(next)
        }
        return result
    }

    /// Evaluates match accuracy and monotonic stage latencies between a pre-commit/at-commit partial snapshot
    /// and the authoritative `completed` final transcript, including dual-candidate strict Shadow comparison
    /// (`first_stable_partial` vs `stopped_latest_partial`).
    public static func evaluate(
        snapshot: PartialASRShadowSnapshot,
        finalTranscript: String,
        finalReceivedAt: TimeInterval
    ) -> PartialASRShadowEvaluation {
        let commitToFinalMs: Double? = snapshot.smartTurnCommitAt.map {
            max(0.0, (finalReceivedAt - $0) * 1000.0)
        }
        let lastVoicedToFinalMs: Double? = snapshot.lastVoicedFrameAt.map {
            max(0.0, (finalReceivedAt - $0) * 1000.0)
        }

        let normFinal = normalize(finalTranscript)
        let normPartial = snapshot.partialTranscript.map(normalize) ?? ""
        let hasNonEmptyPartial = !normPartial.isEmpty
        let hadStablePartial = hasNonEmptyPartial && (snapshot.firstStablePartialAt != nil)
        let stablePartialRevised = hadStablePartial && snapshot.stablePartialRevised

        let exactMatch: Bool
        let prefixMatch: Bool
        if hasNonEmptyPartial && !normFinal.isEmpty {
            exactMatch = (normPartial == normFinal)
            if normFinal.hasPrefix(normPartial) {
                prefixMatch = true
            } else {
                let partialChars = Array(normPartial)
                let finalChars = Array(normFinal)
                let minLen = min(partialChars.count, finalChars.count)
                var commonPrefix = 0
                while commonPrefix < minLen && partialChars[commonPrefix] == finalChars[commonPrefix] {
                    commonPrefix += 1
                }
                let maxLen = max(partialChars.count, finalChars.count)
                let ratio = maxLen > 0 ? (Double(commonPrefix) / Double(maxLen)) : 0.0
                prefixMatch = ratio + 1e-9 >= prefixMatchMinRatio
            }
        } else {
            exactMatch = false
            prefixMatch = false
        }

        let speculativeLeadMs: Double
        if hadStablePartial, let stableAt = snapshot.firstStablePartialAt {
            speculativeLeadMs = max(0.0, (finalReceivedAt - stableAt) * 1000.0)
        } else if hasNonEmptyPartial, let commitAt = snapshot.smartTurnCommitAt {
            speculativeLeadMs = max(0.0, (finalReceivedAt - commitAt) * 1000.0)
        } else {
            speculativeLeadMs = 0.0
        }

        let stableTrimmed = snapshot.firstStablePartial?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stoppedTrimmed = snapshot.stoppedLatestPartial?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stableDiff = snapshot.firstStablePartial.flatMap { classifyStrictDiff(partial: $0, final: finalTranscript) }
        let stoppedDiff = snapshot.stoppedLatestPartial.flatMap { classifyStrictDiff(partial: $0, final: finalTranscript) }

        return PartialASRShadowEvaluation(
            commitToFinalMs: commitToFinalMs, lastVoicedToFinalMs: lastVoicedToFinalMs,
            hadStablePartial: hadStablePartial, hadStoppedPartial: !stoppedTrimmed.isEmpty,
            stablePartialRevised: stablePartialRevised,
            exactMatch: exactMatch, prefixMatch: prefixMatch, speculativeLeadMs: speculativeLeadMs,
            stableStrictMatch: snapshot.firstStablePartial.map { matchesForSpeculativePromotion(partial: $0, final: finalTranscript) } ?? false,
            stoppedStrictMatch: snapshot.stoppedLatestPartial.map { matchesForSpeculativePromotion(partial: $0, final: finalTranscript) } ?? false,
            stableStrictDiffKind: stableDiff, stoppedStrictDiffKind: stoppedDiff,
            strictDiffKind: stoppedDiff ?? stableDiff,
            firstStablePartialChars: stableTrimmed.count,
            stoppedLatestPartialChars: stoppedTrimmed.count,
            finalChars: finalTranscript.trimmingCharacters(in: .whitespacesAndNewlines).count
        )
    }

    private static func isNoSpaceScriptScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF,   // Hiragana & Katakana
             0x3400...0x4DBF,   // CJK Unified Ideographs Extension A
             0x4E00...0x9FFF,   // CJK Unified Ideographs
             0xF900...0xFAFF,   // CJK Compatibility Ideographs
             0xFF66...0xFF9F,   // Halfwidth Katakana
             0x20000...0x2FA1F: // CJK Extensions B..F & Compatibility Supplement
            return true
        default:
            return false
        }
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
        case audio(Data, enqueuedAt: TimeInterval)
        /// Already-VAD-processed audio (pre-roll + speech frames) queued during dormant wake-up;
        /// flushed directly via `sendAudioAppend` without running `vad.process` a second time.
        case rawAudio(Data, enqueuedAt: TimeInterval)
        case commit(
            metrics: SpeechUtteranceMetrics?,
            shadowSnapshot: PartialASRShadowSnapshot?,
            telemetryUtteranceID: String? = nil,
            commitReason: String? = nil,
            preallocatedToken: UUID? = nil,
            preallocatedUtteranceID: String? = nil,
            isTentative: Bool = false
        )
        case clear
    }

    private struct PendingHandshakeTiming: Sendable {
        let attemptEpoch: UInt64
        var connectTrigger: String
        var connectStartedAt: TimeInterval?
        var authCompletedAt: TimeInterval?
        var sessionCreatedAt: TimeInterval?
        var authMs: Double?
    }

    private struct CommittedTurnContext: Sendable {
        let utteranceID: String
        let telemetryUtteranceID: String?
        let metrics: SpeechUtteranceMetrics?
        let shadowSnapshot: PartialASRShadowSnapshot?
    }

    private struct PendingCommitSlot {
        let token: UUID
        let commitSequence: UInt64
        var commit: PendingASRCommit
        let context: CommittedTurnContext
        var deadlineTask: Task<Void, Never>?

        var boundItemID: String? { commit.itemID }
    }

    private struct ContinuationUtteranceChain: Sendable {
        enum Phase: Sendable, Equatable {
            case tentativeGuarded
            case speakingNextSegment
            case promotingAfterNoiseClear
            case finalized(speechStoppedEmitted: Bool)
        }

        enum SegmentResolution: Sendable {
            case pending(slotToken: UUID, utteranceID: String, metrics: SpeechUtteranceMetrics?)
            case ready(itemID: String, utteranceID: String, transcript: String, metrics: SpeechUtteranceMetrics?)
            case timedOut(utteranceID: String, itemID: String?, connectionGeneration: UInt64, elapsedMs: Double)
            case failed(code: String?, message: String, itemID: String?)

            var slotToken: UUID? {
                if case .pending(let token, _, _) = self { return token }
                return nil
            }

            var isPending: Bool {
                if case .pending = self { return true }
                return false
            }

            var utteranceID: String? {
                switch self {
                case .pending(_, let uid, _), .ready(_, let uid, _, _), .timedOut(let uid, _, _, _):
                    return uid
                case .failed:
                    return nil
                }
            }

            var metrics: SpeechUtteranceMetrics? {
                switch self {
                case .pending(_, _, let m), .ready(_, _, _, let m):
                    return m
                case .timedOut, .failed:
                    return nil
                }
            }
        }

        let id: UUID
        let telemetryUtteranceID: String?
        var connectionGeneration: UInt64
        var phase: Phase
        var segments: [SegmentResolution]
        var latestTentativeCommittedAt: TimeInterval?
        /// Monotonic timestamp of the latest tentative segment's last valid voiced frame,
        /// preserved across discarded `< minSpeechMs` / far-field continuation noise bursts.
        var originalSpeechEndAt: TimeInterval?
        var latestTentativePreCommitSnapshot: PartialASRShadowSnapshot?
        var latestTentativeUtteranceID: String?
        var latestTentativeMetrics: SpeechUtteranceMetrics?
        var stoppedUtteranceID: String?
        var terminalEmitted: Bool = false

        var isActiveCapture: Bool {
            switch phase {
            case .tentativeGuarded, .speakingNextSegment: return true
            case .promotingAfterNoiseClear, .finalized: return false
            }
        }

        var speechStoppedEmitted: Bool {
            if case .finalized(let emitted) = phase { return emitted }
            return false
        }

        var allSegmentsResolved: Bool {
            !segments.contains(where: \.isPending)
        }

        var allSegmentsReady: Bool {
            !segments.isEmpty && segments.allSatisfy {
                if case .ready = $0 { return true }
                return false
            }
        }

        var pendingSlotTokens: [UUID] {
            segments.compactMap(\.slotToken)
        }

        func contains(slotToken: UUID) -> Bool {
            segments.contains { $0.slotToken == slotToken }
        }

        mutating func resolve(slotToken: UUID, with resolution: SegmentResolution) -> Bool {
            guard let idx = segments.firstIndex(where: { $0.slotToken == slotToken }) else {
                return false
            }
            segments[idx] = resolution
            return true
        }
    }

    private struct TimedOutCommitRecord: Sendable {
        let token: UUID
        let utteranceID: String
        let telemetryUtteranceID: String?
        var boundItemID: String?
        let commitMonotonicTime: TimeInterval
        let connectionGeneration: UInt64
        let timedOutAt: TimeInterval
    }

    private struct ActiveUtteranceShadowState: Sendable {
        var speechStartedAt: TimeInterval?
        var lastVoicedFrameAt: TimeInterval?
        var latestPartialText: String?
        var latestItemID: String?
        var lastPartialNormalized: String?
        var lastPartialChangedAt: TimeInterval?
        var firstPartialAt: TimeInterval?
        var partialRevisionCount: Int = 0
        var firstActionableClauseAt: TimeInterval?
        var clausePrefixCandidate: String?
        var firstStablePartialAt: TimeInterval?
        var stablePartialText: String?
        var stablePartialNormalized: String?
        var stablePartialRevised: Bool = false
        var partialBuffer = StreamingPartialTranscriptBuffer()

        var hasData: Bool {
            speechStartedAt != nil || lastVoicedFrameAt != nil || latestPartialText != nil || !partialBuffer.isEmpty
        }

        mutating func reset() {
            speechStartedAt = nil
            lastVoicedFrameAt = nil
            latestPartialText = nil
            latestItemID = nil
            lastPartialNormalized = nil
            lastPartialChangedAt = nil
            firstPartialAt = nil
            partialRevisionCount = 0
            firstActionableClauseAt = nil
            clausePrefixCandidate = nil
            firstStablePartialAt = nil
            stablePartialText = nil
            stablePartialNormalized = nil
            stablePartialRevised = false
            partialBuffer.reset()
        }

        mutating func recordVoicedFrame(at now: TimeInterval) {
            if speechStartedAt == nil {
                speechStartedAt = now
            }
            lastVoicedFrameAt = now
            // Resuming speech invalidates any earlier mid-sentence pause stability
            // while keeping Phase 0A continuous mid-utterance partial timeline intact.
            firstStablePartialAt = nil
            stablePartialText = nil
            stablePartialNormalized = nil
            stablePartialRevised = false
        }

        func wallSilenceMs(at now: TimeInterval) -> Double {
            guard let voicedAt = lastVoicedFrameAt else { return 0.0 }
            return max(0.0, (now - voicedAt) * 1000.0)
        }

        @discardableResult
        mutating func recordIntermediate(
            _ text: String,
            itemID: String? = nil,
            at now: TimeInterval,
            trailingSilenceMs: Double,
            extractClausePrefix: Bool = true
        ) -> String? {
            if let itemID, !itemID.isEmpty {
                latestItemID = itemID
            }
            let combined = partialBuffer.applyIntermediate(text)
            return applyPartialText(
                combined,
                at: now,
                trailingSilenceMs: trailingSilenceMs,
                extractClausePrefix: extractClausePrefix
            )
        }

        @discardableResult
        mutating func recordDelta(
            _ delta: String,
            itemID: String? = nil,
            at now: TimeInterval,
            trailingSilenceMs: Double,
            extractClausePrefix: Bool = true
        ) -> String? {
            if let itemID, !itemID.isEmpty {
                latestItemID = itemID
            }
            let combined = partialBuffer.applyDelta(delta)
            return applyPartialText(
                combined,
                at: now,
                trailingSilenceMs: trailingSilenceMs,
                extractClausePrefix: extractClausePrefix
            )
        }

        @discardableResult
        mutating func checkPartialStability(now: TimeInterval, trailingSilenceMs: Double) -> String? {
            guard firstStablePartialAt == nil,
                  let partial = latestPartialText,
                  let normalized = lastPartialNormalized,
                  !normalized.isEmpty,
                  let changedAt = lastPartialChangedAt else {
                return nil
            }
            let epsilonMs = 1e-6
            let minDurationMs = PartialASRShadowEvaluator.stablePartialMinDurationMs
            let unchangedMs = max(0.0, (now - changedAt) * 1000.0)
            if trailingSilenceMs + epsilonMs >= minDurationMs && unchangedMs + epsilonMs >= minDurationMs {
                firstStablePartialAt = now
                stablePartialText = partial
                stablePartialNormalized = normalized
                stablePartialRevised = false
                return partial
            }
            return nil
        }

        mutating func makePreCommitSnapshotAndReset() -> PartialASRShadowSnapshot {
            let snapshot = PartialASRShadowSnapshot(
                lastVoicedFrameAt: lastVoicedFrameAt,
                smartTurnCommitAt: nil,
                firstStablePartialAt: firstStablePartialAt,
                firstStablePartial: stablePartialText,
                stoppedLatestPartial: latestPartialText,
                stablePartialRevised: stablePartialRevised,
                speechStartedAt: speechStartedAt,
                firstPartialAt: firstPartialAt,
                partialRevisionCount: partialRevisionCount,
                firstActionableClauseAt: firstActionableClauseAt,
                clausePrefixCandidate: clausePrefixCandidate
            )
            reset()
            return snapshot
        }

        private mutating func applyPartialText(
            _ text: String,
            at now: TimeInterval,
            trailingSilenceMs: Double,
            extractClausePrefix: Bool
        ) -> String? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = PartialASRShadowEvaluator.normalize(trimmed)
            guard !normalized.isEmpty else {
                latestPartialText = nil
                lastPartialNormalized = nil
                lastPartialChangedAt = nil
                if firstStablePartialAt != nil {
                    stablePartialRevised = true
                }
                return nil
            }
            if firstPartialAt == nil {
                firstPartialAt = now
            }
            if extractClausePrefix,
               firstActionableClauseAt == nil,
               let clausePrefix = PartialASRShadowEvaluator.extractActionableClausePrefix(from: trimmed) {
                firstActionableClauseAt = now
                clausePrefixCandidate = clausePrefix
            }
            latestPartialText = trimmed
            if normalized != lastPartialNormalized {
                partialRevisionCount += 1
                lastPartialNormalized = normalized
                lastPartialChangedAt = now
                if firstStablePartialAt != nil {
                    // Lock the first stable snapshot during continuous trailing silence so
                    // Phase-2 speculation hit-rate telemetry has zero survivor bias.
                    if normalized != stablePartialNormalized {
                        stablePartialRevised = true
                    }
                }
                return nil
            } else {
                return checkPartialStability(now: now, trailingSilenceMs: trailingSilenceMs)
            }
        }
    }

    private static let defaultRealtimePath = "/voice-live/realtime"
    private static let maxTrackedCommittedItemIDs = 64
    public static let defaultReconnectBackoffSeconds: [Double] = [0.5, 1.5, 3.0]

    private let config: EnvConfig
    private var configuration: AzureTranscriptionConfiguration
    private let auth: AuthProvider
    private let headersOverride: (@Sendable () async throws -> [String: String])?
    private let outboundSenderOverride: (@Sendable (String) async throws -> Void)?
    private let pingSenderOverride: (@Sendable () async throws -> Void)?
    private let hasOutboundSenderOverride: Bool
    private let turnPredictor: (any AcousticTurnPredictor)?
    private let speechDetector: (any SpeechActivityDetector)?
    private let telemetry: TelemetryLogger
    private let reconnectBackoffSeconds: [Double]
    private let nowProvider: @Sendable () -> TimeInterval

    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var receiveLoopTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var idleDormancyTask: Task<Void, Never>?
    private var keepalivePingTask: Task<Void, Never>?
    private var keepalivePingTaskID: UUID?
    private var keepalivePingGeneration: UInt64?

    private var handshakeState: HandshakeState = .idle
    private var explicitlyDisconnected = false
    private var wakingFromDormant = false
    private var isFlushingPending = false
    private var serverVADSpeechActive = false
    private var reconnectCount = 0
    private var connectionGeneration: UInt64 = 0
    private var activeConnectionGeneration: UInt64?
    private var consecutiveCommitTimeouts = 0
    private var lastStallRecoveryAt: TimeInterval?
    private var hasUncommittedManualAudio: Bool {
        configuration.turnDetectionMode == .manualCommit && outboundAudioBytesSinceLastReset > 0
    }

    private var pendingActions: [PendingAction] = []
    private var serverVADDormantWakePreRoll: [(data: Data, enqueuedAt: TimeInterval)] = []
    private var handshakeAttemptEpoch: UInt64 = 0
    private var pendingHandshakeTiming: PendingHandshakeTiming?
    private var lastHandshakeTelemetrySnapshot: AzureTranscriptionHandshakeTelemetry?
    /// Exact PCM16 byte count transmitted via `input_audio_buffer.append` on the current WebSocket
    /// generation since the last `input_audio_buffer.commit` or `input_audio_buffer.clear`.
    private var outboundAudioBytesSinceLastReset: Int = 0
    /// Monotonic epoch incremented synchronously whenever the server audio buffer resets
    /// (new connection, `commit`, or `clear`) so suspended `sendAudioAppend` calls cannot
    /// misattribute pre-reset bytes across actor reentrancy boundaries.
    private var outboundAudioBufferResetEpoch: UInt64 = 0
    /// Set when an earlier segment of an active continuation chain is evicted/dropped so the
    /// remainder of that spoken utterance is silently drained through VAD until silence rather
    /// than executing standalone without its leading prefix.
    private var suppressedEvictedUtteranceActive: Bool = false
    private var committedItemIDs: [String] = []
    private var recentlyFinishedItemIDs: [String] = []
    private var pendingCommitSlots: [PendingCommitSlot] = []
    private var continuationChains: [ContinuationUtteranceChain] = []
    private var suppressedItemIDs: Set<String> = []
    private var suppressedItemIDOrder: [String] = []
    private var nextCommitSequence: UInt64 = 0
    private var oldestUnacknowledgedSuppressedCommit: (generation: UInt64, sequence: UInt64)?
    private var inFlightOutboundVADSendCount = 0
    private var turnOperationGeneration: UInt64 = 0
    private var audioBufferClearEpoch: UInt64 = 0
    private var flushTurnWaiters: [CheckedContinuation<Void, Never>] = []
    private var timedOutCommitRecords: [TimedOutCommitRecord] = []
    private var timedOutItemIDs: Set<String> = []
    private var timedOutItemIDOrder: [String] = []
    private var activeShadow = ActiveUtteranceShadowState()
    private var lastCommittedItemID: String?
    private var confirmedModel: String
    private var activeSessionID: String?
    private var vad: HybridVoiceActivityDetector
    private var nextUtteranceSeq: UInt64 = 0
    private var activeTelemetryUtteranceID: String?
    private let lastEndpointLatencyMs = AtomicLastValueBox<Double>()
    private let lastSpeechStoppedItemIDBox = AtomicLastValueBox<String>()
    private let lastSpeechStoppedPartials = AtomicStoppedPartialStore()
    private let utteranceAliasMap = AtomicUtteranceAliasMap()
    private var contextualEventHandler: (@Sendable (AzureTranscriptionEvent, String?) -> Void)?
    private var dormancyHandler: (@Sendable (Bool) -> Void)?
    private var readyWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    deinit {
        idleDormancyTask?.cancel()
        keepalivePingTask?.cancel()
        receiveLoopTask?.cancel()
        reconnectTask?.cancel()
        for slot in pendingCommitSlots {
            slot.deadlineTask?.cancel()
        }
    }

    public nonisolated var skipsAutomaticPrewarmUnderXCTest: Bool {
        !hasOutboundSenderOverride && TelemetryLogger.isRunningUnderXCTest
    }

    public nonisolated func consumeLastEndpointLatencyMs() -> Double? {
        lastEndpointLatencyMs.take()
    }

    public nonisolated func lastSpeechStoppedItemID() -> String? {
        lastSpeechStoppedItemIDBox.peek()
    }

    public nonisolated func lastSpeechStoppedPartialTranscript(forUtteranceID utteranceID: String) -> String? {
        lastSpeechStoppedPartials.peek(utteranceID: utteranceID)
    }

    public nonisolated func resolveUtteranceID(forCompletedItemID itemID: String) -> String? {
        if let mapped = utteranceAliasMap.take(serverItemID: itemID) {
            return mapped
        }
        return itemID.isEmpty ? nil : itemID
    }

    public nonisolated var emitsPartialClauseTimelineTelemetry: Bool { true }
    public nonisolated var emitsConnectedTelemetry: Bool { true }

    private func allocateUtteranceID(preferredServerItemID: String? = nil) -> String {
        if let preferred = preferredServerItemID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !preferred.isEmpty {
            return preferred
        }
        nextUtteranceSeq &+= 1
        return "utt_\(nextUtteranceSeq)"
    }

    public init(
        config: EnvConfig = .shared,
        configuration: AzureTranscriptionConfiguration = AzureTranscriptionConfiguration(),
        auth: AuthProvider? = nil,
        headersOverride: (@Sendable () async throws -> [String: String])? = nil,
        outboundSenderOverride: (@Sendable (String) async throws -> Void)? = nil,
        pingSenderOverride: (@Sendable () async throws -> Void)? = nil,
        turnPredictor: (any AcousticTurnPredictor)? = nil,
        useDefaultTurnPredictor: Bool? = nil,
        speechDetector: (any SpeechActivityDetector)? = nil,
        useDefaultSpeechDetector: Bool? = nil,
        telemetry: TelemetryLogger = .shared,
        reconnectBackoffSeconds: [Double] = AzureTranscriptionClient.defaultReconnectBackoffSeconds,
        nowProvider: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.config = config
        self.configuration = configuration
        self.auth = auth ?? AuthProvider(config: config)
        self.headersOverride = headersOverride
        self.outboundSenderOverride = outboundSenderOverride
        self.pingSenderOverride = pingSenderOverride
        self.hasOutboundSenderOverride = (outboundSenderOverride != nil)
        self.telemetry = telemetry
        self.reconnectBackoffSeconds = reconnectBackoffSeconds
        self.nowProvider = nowProvider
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
            configuration: Self.resolveVADConfiguration(configuration.vadConfiguration, envConfig: config),
            predictor: resolvedPredictor,
            speechDetector: resolvedSpeechDetector
        )
    }

    private static func resolveVADConfiguration(
        _ base: HybridVoiceActivityDetector.Configuration,
        envConfig: EnvConfig
    ) -> HybridVoiceActivityDetector.Configuration {
        var resolved = base
        if resolved.smartTurnProbeSilenceMs == HybridVoiceActivityDetector.Configuration.defaultSmartTurnProbeSilenceMs,
           let envProbeMs = envConfig.smartTurnProbeSilenceMsOverride {
            resolved.smartTurnProbeSilenceMs = envProbeMs
            resolved.smartTurnMaxSilenceMs = max(resolved.smartTurnMaxSilenceMs, envProbeMs)
        }
        if resolved.smartTurnRecheckIntervalMs == HybridVoiceActivityDetector.Configuration.defaultSmartTurnRecheckIntervalMs,
           let envRecheckMs = envConfig.smartTurnRecheckIntervalMsOverride {
            resolved.smartTurnRecheckIntervalMs = envRecheckMs
        }
        if resolved.earlySmartTurnMinSilenceMs == HybridVoiceActivityDetector.Configuration.defaultEarlySmartTurnMinSilenceMs,
           let envEarlyMinMs = envConfig.smartTurnEarlyMinSilenceMsOverride {
            resolved.earlySmartTurnMinSilenceMs = envEarlyMinMs
        }
        if !resolved.hasExplicitEarlySmartTurnThreshold,
           let envEarlyThreshold = envConfig.smartTurnEarlyThresholdOverride {
            resolved.earlySmartTurnThreshold = envEarlyThreshold
        }
        if resolved.smartTurnShadowProbesEnabled == HybridVoiceActivityDetector.Configuration.defaultSmartTurnShadowProbesEnabled,
           let envShadowEnabled = envConfig.smartTurnShadowProbesEnabledOverride {
            resolved.smartTurnShadowProbesEnabled = envShadowEnabled
        }
        if resolved.smartTurnTentativeCommitMs == HybridVoiceActivityDetector.Configuration.defaultSmartTurnTentativeCommitMs,
           let envTentativeMs = envConfig.smartTurnTentativeCommitMsOverride {
            resolved.smartTurnTentativeCommitMs = envTentativeMs
        }
        return resolved
    }

    /// Joins consecutive speech segments from a tentative-commit continuation chain,
    /// inserting a single ASCII space between space-delimited scripts (e.g. Latin/digits)
    /// while joining CJK / kana scripts without spurious spaces.
    public static func joinContinuationSegments(_ segments: [String]) -> String {
        let nonEmpty = segments
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard var result = nonEmpty.first else { return "" }
        for segment in nonEmpty.dropFirst() {
            if let prevLast = result.unicodeScalars.last,
               let nextFirst = segment.unicodeScalars.first,
               !isNoSpaceJoinScalar(prevLast),
               !isNoSpaceJoinScalar(nextFirst),
               !isLeadingNoSpacePunctuation(nextFirst) {
                result.append(" ")
            }
            result.append(segment)
        }
        return result
    }

    /// Combines per-segment acoustic metrics across a multi-segment continuation utterance
    /// (`peakRMS = max`, `speechDurationMs = sum`, `frameCount = sum`, weighted `meanRMS`).
    public static func mergeUtteranceMetrics(_ list: [SpeechUtteranceMetrics]) -> SpeechUtteranceMetrics? {
        guard let first = list.first else { return nil }
        guard list.count > 1 else { return first }
        var peakRMS = first.peakRMS
        var totalDurationMs = first.speechDurationMs
        var totalFrames = first.frameCount
        var weightedRMSSum = first.meanRMS * Double(max(0, first.frameCount))
        for item in list.dropFirst() {
            peakRMS = max(peakRMS, item.peakRMS)
            totalDurationMs += item.speechDurationMs
            totalFrames += item.frameCount
            weightedRMSSum += item.meanRMS * Double(max(0, item.frameCount))
        }
        let meanRMS = totalFrames > 0 ? (weightedRMSSum / Double(totalFrames)) : 0.0
        return SpeechUtteranceMetrics(
            peakRMS: peakRMS,
            meanRMS: meanRMS,
            speechDurationMs: totalDurationMs,
            frameCount: totalFrames
        )
    }

    private static func isNoSpaceJoinScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3000...0x303F,   // CJK Symbols and Punctuation
             0x3040...0x30FF,   // Hiragana & Katakana
             0x3400...0x4DBF,   // CJK Unified Ideographs Extension A
             0x4E00...0x9FFF,   // CJK Unified Ideographs
             0xF900...0xFAFF,   // CJK Compatibility Ideographs
             0xFF01...0xFF60,   // Fullwidth Forms & CJK Punctuation
             0xFF66...0xFF9F,   // Halfwidth Katakana
             0x20000...0x2FA1F: // CJK Extensions B..F & Compatibility Supplement
            return true
        default:
            return false
        }
    }

    private static func isLeadingNoSpacePunctuation(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case ".", ",", "!", "?", ";", ":", ")", "]", "}":
            return true
        default:
            return false
        }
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
        self.contextualEventHandler = { event, _ in handler(event) }
    }

    public func setContextualEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent, String?) -> Void) async {
        self.contextualEventHandler = handler
    }

    private func emitEvent(_ event: AzureTranscriptionEvent, telemetryUtteranceID: String? = nil) {
        contextualEventHandler?(event, telemetryUtteranceID)
    }

    private func notifySpeechDiscarded(
        _ telemetryUtteranceID: String?,
        reason: SpeechDiscardReason
    ) {
        // Manual commits and clears without a matching speechStarted have no voice lifecycle.
        guard let telemetryUtteranceID else { return }
        emitEvent(.speechDiscarded(reason: reason), telemetryUtteranceID: telemetryUtteranceID)
    }

    private func discardActiveSpeech(reason: SpeechDiscardReason) {
        activeShadow.reset()
        notifySpeechDiscarded(activeTelemetryUtteranceID, reason: reason)
        activeTelemetryUtteranceID = nil
    }

    private func discardPendingActions(reason: SpeechDiscardReason) {
        var notifiedUIDs = Set<String>()
        for case .commit(_, _, let uid, _, let preallocatedToken, _, _) in pendingActions {
            if let token = preallocatedToken,
               let idx = continuationChains.firstIndex(where: { $0.contains(slotToken: token) }) {
                let removed = continuationChains.remove(at: idx)
                for priorToken in removed.pendingSlotTokens where priorToken != token {
                    quarantinePendingCommitSlot(token: priorToken)
                }
                if let chainUID = removed.telemetryUtteranceID, notifiedUIDs.insert(chainUID).inserted {
                    notifySpeechDiscarded(chainUID, reason: reason)
                }
            } else if let uid, notifiedUIDs.insert(uid).inserted {
                notifySpeechDiscarded(uid, reason: reason)
            }
        }
        pendingActions.removeAll()
    }

    private static func localVADDiscardReason(for decision: HybridVoiceActivityDetector.Decision) -> SpeechDiscardReason {
        decision.rejectedAsFarField ? .farField : .shortBurst
    }

    public func setDormancyHandler(_ handler: @escaping @Sendable (Bool) -> Void) async {
        self.dormancyHandler = handler
        handler(handshakeState == .dormant)
    }

    public func connected() -> Bool {
        handshakeState == .ready || handshakeState == .dormant
    }

    public func hasActiveOrPendingConnection() async -> Bool {
        switch handshakeState {
        case .awaitingSessionCreated, .awaitingSessionUpdated, .ready, .dormant:
            return true
        case .idle:
            return reconnectTask != nil
        }
    }

    /// Proactively reconnects a `.dormant` transcription session back toward `.ready` without waiting
    /// for incoming speech frames (e.g. on macOS wake, voice resume, or transport prewarm). Safe no-op in all other states.
    @discardableResult
    public func wakeIfDormant() async -> Bool {
        await wakeIfDormant(trigger: "proactive_wake")
    }

    @discardableResult
    public func wakeIfDormant(trigger: String) async -> Bool {
        guard !explicitlyDisconnected, handshakeState == .dormant, reconnectTask == nil else {
            return false
        }
        let resolvedTrigger = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
        triggerDormantReconnectIfNeeded(reason: resolvedTrigger.isEmpty ? "proactive_wake" : resolvedTrigger)
        return true
    }

    public func lastHandshakeTelemetry() -> AzureTranscriptionHandshakeTelemetry? {
        lastHandshakeTelemetrySnapshot
    }

    internal func hasActiveKeepalivePingTaskForTesting() -> Bool {
        keepalivePingTask != nil
    }

    public func currentHandshakeState() -> HandshakeState {
        handshakeState
    }

    public func totalReconnectCount() -> Int {
        reconnectCount
    }

    public func currentConnectionGeneration() async -> UInt64 {
        connectionGeneration
    }

    public func pendingASRCommits() -> [PendingASRCommit] {
        pendingCommitSlots.map(\.commit)
    }

    internal func hasActiveContinuationStateForTesting() -> Bool {
        !continuationChains.isEmpty
    }

    internal func isVADTentativeCommitActiveForTesting() -> Bool {
        vad.isTentativeCommitActive
    }

    public func timedOutASRCommitCount() -> Int {
        timedOutCommitRecords.count
    }

    public func consecutiveASRCommitTimeouts() -> Int {
        consecutiveCommitTimeouts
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

    public func currentVADConfiguration() -> HybridVoiceActivityDetector.Configuration {
        vad.configuration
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
        try await connect(trigger: "connect")
    }

    public func connect(trigger: String) async throws {
        // Reuse an already-fresh unused cold-start handshake (e.g. started by eager prewarm) instead
        // of tearing down an identical in-flight WebSocket before `session.created` has even arrived.
        if handshakeState == .awaitingSessionCreated,
           !explicitlyDisconnected,
           reconnectTask == nil,
           !wakingFromDormant,
           activeSessionID == nil,
           pendingCommitSlots.isEmpty,
           pendingActions.isEmpty,
           outboundAudioBytesSinceLastReset == 0 {
            return
        }
        reconnectTask?.cancel()
        reconnectTask = nil
        wakingFromDormant = false
        teardownConnection(emitDisconnectedReason: nil, discardReason: .disconnected)
        explicitlyDisconnected = false
        confirmedModel = configuration.model
        vad.reset()
        serverVADDormantWakePreRoll.removeAll()
        suppressedEvictedUtteranceActive = false

        let resolvedTrigger = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
        try await openWebSocketConnection(trigger: resolvedTrigger.isEmpty ? "connect" : resolvedTrigger)
    }

    private func resetOutboundAudioByteCounter() {
        outboundAudioBytesSinceLastReset = 0
        outboundAudioBufferResetEpoch &+= 1
    }

    @discardableResult
    private func allocateConnectionGeneration() -> UInt64 {
        connectionGeneration &+= 1
        activeConnectionGeneration = connectionGeneration
        resetOutboundAudioByteCounter()
        return connectionGeneration
    }

    private func openWebSocketConnection(trigger: String = "connect") async throws {
        try Task.checkCancellation()
        let url = try Self.buildWebSocketURL(
            config: config,
            endpoint: configuration.endpoint,
            customURL: configuration.customURL,
            apiVersion: configuration.apiVersion
        )

        let connectStart = nowProvider()
        handshakeAttemptEpoch &+= 1
        let attemptEpoch = handshakeAttemptEpoch
        pendingHandshakeTiming = PendingHandshakeTiming(
            attemptEpoch: attemptEpoch,
            connectTrigger: trigger,
            connectStartedAt: connectStart,
            authCompletedAt: nil,
            sessionCreatedAt: nil,
            authMs: nil
        )

        if outboundSenderOverride != nil {
            if let headersOverride {
                _ = try await headersOverride()
            }
            try Task.checkCancellation()
            guard !explicitlyDisconnected else {
                if pendingHandshakeTiming?.attemptEpoch == attemptEpoch {
                    pendingHandshakeTiming = nil
                }
                return
            }
            let authEnd = nowProvider()
            if pendingHandshakeTiming?.attemptEpoch == attemptEpoch {
                pendingHandshakeTiming?.authCompletedAt = authEnd
                pendingHandshakeTiming?.authMs = max(0.0, (authEnd - connectStart) * 1000.0)
            }
            _ = allocateConnectionGeneration()
            handshakeState = .awaitingSessionCreated
            return
        }

        let headers = try await resolveRequestHeaders()
        try Task.checkCancellation()
        guard !explicitlyDisconnected else {
            if pendingHandshakeTiming?.attemptEpoch == attemptEpoch {
                pendingHandshakeTiming = nil
            }
            return
        }
        let authEnd = nowProvider()
        if pendingHandshakeTiming?.attemptEpoch == attemptEpoch {
            pendingHandshakeTiming?.authCompletedAt = authEnd
            pendingHandshakeTiming?.authMs = max(0.0, (authEnd - connectStart) * 1000.0)
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let urlSession = URLSession(configuration: .default)
        let ws = urlSession.webSocketTask(with: request)
        ws.maximumMessageSize = 16 * 1024 * 1024
        ws.resume()

        let wsGeneration = allocateConnectionGeneration()
        self.session = urlSession
        self.task = ws
        self.handshakeState = .awaitingSessionCreated

        receiveLoopTask = Task { [weak self] in
            await self?.runReceiveLoop(ws, connectionGeneration: wsGeneration)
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
        cancelKeepalivePingLoop()
        reconnectTask?.cancel()
        reconnectTask = nil
        wakingFromDormant = false
        serverVADSpeechActive = false
        teardownConnection(emitDisconnectedReason: nil, discardReason: .cleared)
    }

    public func disconnectIfGeneration(_ expectedGeneration: UInt64) async {
        guard connectionGeneration == expectedGeneration else { return }
        disconnect()
    }

    /// Updates session configuration; sends a fresh `session.update` immediately if already ready.
    public func updateSession(_ newConfiguration: AzureTranscriptionConfiguration) async throws {
        self.configuration = newConfiguration
        self.vad = HybridVoiceActivityDetector(
            configuration: Self.resolveVADConfiguration(newConfiguration.vadConfiguration, envConfig: config),
            predictor: newConfiguration.turnDetectionMode.serverVADEnabled ? nil : turnPredictor,
            speechDetector: speechDetector
        )
        suppressedEvictedUtteranceActive = false
        serverVADSpeechActive = false
        clearCommitTrackingState(reason: .disconnected)
        if handshakeState == .ready || handshakeState == .awaitingSessionUpdated {
            try await sendSessionUpdate()
        }
        if handshakeState == .ready {
            resetIdleDormancyTimer()
            cancelKeepalivePingLoop()
            startKeepalivePingLoopIfNeeded()
        }
    }

    // MARK: - Audio Streaming & Commits

    private func wakeFlushTurnWaiters() {
        guard !flushTurnWaiters.isEmpty else { return }
        let waiters = flushTurnWaiters
        flushTurnWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func resetTurnOperationGateForNewGeneration() {
        turnOperationGeneration &+= 1
        inFlightOutboundVADSendCount = 0
        wakeFlushTurnWaiters()
    }

    /// Marks an outbound VAD send (`sendAudioAppend` + `sendCommit`) as in-flight so manual
    /// `flushTurnIfSpeaking()` / `commitAudioBuffer()` waits for it to finish before mutating VAD,
    /// without blocking overlapping `appendAudioPCM16` actor reentrancy or inbound server events.
    private func beginInFlightOutboundVADSend() -> UInt64 {
        let gen = turnOperationGeneration
        inFlightOutboundVADSendCount += 1
        return gen
    }

    private func endInFlightOutboundVADSend(generation gen: UInt64) {
        guard turnOperationGeneration == gen else { return }
        inFlightOutboundVADSendCount = max(0, inFlightOutboundVADSendCount - 1)
        if inFlightOutboundVADSendCount == 0 {
            wakeFlushTurnWaiters()
            isolateTaintedGenerationIntoDormancyIfSafe()
        }
    }

    /// Waits for in-flight outbound VAD sends to drain while snapshotting
    /// `(connectionGeneration, audioBufferClearEpoch, turnOperationGeneration)` before suspension.
    /// Returns `false` if any epoch changed during suspension so stale flush/commit waiters abort cleanly.
    private func waitForInFlightOutboundVADSends() async -> Bool {
        let startConnectionGen = connectionGeneration
        let startClearEpoch = audioBufferClearEpoch
        let startTurnOpGen = turnOperationGeneration
        while inFlightOutboundVADSendCount > 0 {
            await withCheckedContinuation { continuation in
                flushTurnWaiters.append(continuation)
            }
            if connectionGeneration != startConnectionGen
                || audioBufferClearEpoch != startClearEpoch
                || turnOperationGeneration != startTurnOpGen
                || explicitlyDisconnected {
                return false
            }
        }
        return connectionGeneration == startConnectionGen
            && audioBufferClearEpoch == startClearEpoch
            && turnOperationGeneration == startTurnOpGen
            && !explicitlyDisconnected
    }

    /// Streams 24 kHz mono PCM16 audio chunks.
    /// - When `.ready`: runs local VAD / streams directly.
    /// - When `.dormant`: runs local VAD with rolling `preRollBuffer`; stays dormant on silence
    ///   (zero idle reconnects/cost) and triggers a zero-clipping non-blocking reconnect on speech onset.
    /// - When handshaking: buffers frames cleanly in FIFO order (processing through VAD once during
    ///   dormant wake-up so `flushPendingActions()` never double-VADs).
    public func appendAudioPCM16(_ pcmData: Data) async {
        guard !pcmData.isEmpty, !explicitlyDisconnected else { return }

        if suppressedEvictedUtteranceActive && configuration.turnDetectionMode == .clientEnergyVAD {
            let decision = vad.process(pcmData)
            if decision.didEndSpeech || !vad.isSpeaking {
                suppressedEvictedUtteranceActive = false
            }
            if handshakeState == .ready && !isFlushingPending && !vad.isSpeaking && idleDormancyTask == nil {
                scheduleIdleDormancyTimerIfNeeded()
            }
            return
        }

        if handshakeState == .ready && !isFlushingPending {
            await processReadyAudioChunkUnlocked(pcmData)
            return
        }

        if handshakeState == .dormant {
            await processDormantAudioChunk(pcmData)
            return
        }

        if shouldBufferBeforeReady() {
            if wakingFromDormant {
                switch configuration.turnDetectionMode {
                case .clientEnergyVAD:
                    processVADAndQueueRawActions(pcmData)
                case .serverVAD:
                    if pendingActions.isEmpty {
                        if let wakeChunks = vad.evaluateDormantWakeFrame(pcmData) {
                            serverVADDormantWakePreRoll.removeAll()
                            activeShadow.reset()
                            activeShadow.recordVoicedFrame(at: nowProvider())
                            for chunk in wakeChunks {
                                enqueuePendingRawAudio(chunk)
                            }
                        } else {
                            let cap = max(0, vad.configuration.preRollChunks)
                            if cap > 0 {
                                serverVADDormantWakePreRoll.append((data: pcmData, enqueuedAt: nowProvider()))
                                if serverVADDormantWakePreRoll.count > cap {
                                    serverVADDormantWakePreRoll.removeFirst(serverVADDormantWakePreRoll.count - cap)
                                }
                            }
                        }
                    } else {
                        enqueuePendingRawAudio(pcmData)
                    }
                case .manualCommit:
                    enqueuePendingRawAudio(pcmData)
                }
            } else {
                enqueuePendingAudio(pcmData)
            }
        }
    }

    /// Explicitly commits the server's input audio buffer (`{"type": "input_audio_buffer.commit"}`).
    /// Used in `.manualCommit` mode or when forcing an early commit.
    public func commitAudioBuffer() async throws {
        guard !explicitlyDisconnected else { throw AzureTranscriptionError.notConnected }
        if inFlightOutboundVADSendCount > 0 {
            guard await waitForInFlightOutboundVADSends() else { return }
        }
        try await commitAudioBufferUnlocked()
    }

    private func commitAudioBufferUnlocked() async throws {
        guard !explicitlyDisconnected else { throw AzureTranscriptionError.notConnected }
        if suppressedEvictedUtteranceActive && configuration.turnDetectionMode == .clientEnergyVAD {
            vad.reset()
            activeShadow.reset()
            activeTelemetryUtteranceID = nil
            suppressedEvictedUtteranceActive = false
            if handshakeState == .ready && !isFlushingPending {
                resetIdleDormancyTimer()
            }
            return
        }

        if handshakeState == .ready && !isFlushingPending {
            let now = nowProvider()
            if configuration.turnDetectionMode == .clientEnergyVAD,
               vad.isSpeaking,
               vad.isTentativeCommitActive,
               let activeIdx = activeContinuationChainIndex() {
                let measuredMs = vad.trailingSilenceMs
                let metrics = vad.currentUtteranceMetrics
                if let manualShadowTelemetry = vad.takeShadowTelemetry(didResume: false) {
                    logSmartTurnShadowTelemetry(
                        manualShadowTelemetry,
                        outcome: "manual_commit",
                        telemetryUtteranceID: continuationChains[activeIdx].telemetryUtteranceID
                    )
                }
                vad.reset()
                activeShadow.reset()
                activeTelemetryUtteranceID = nil
                promoteChain(
                    at: activeIdx,
                    endpointLatencyMs: measuredMs,
                    fallbackMetrics: metrics,
                    smartTurnProbe: nil,
                    promotionReason: "manual_commit",
                    now: now
                )
                resetIdleDormancyTimer()
                return
            }
            let stopInfo: (Double, SpeechUtteranceMetrics?)?
            var manualShadowTelemetry: HybridVoiceActivityDetector.SmartTurnShadowTelemetry? = nil
            if configuration.turnDetectionMode == .clientEnergyVAD && vad.isSpeaking {
                let measuredMs = vad.trailingSilenceMs
                let metrics = vad.currentUtteranceMetrics
                activeShadow.checkPartialStability(now: now, trailingSilenceMs: measuredMs)
                manualShadowTelemetry = vad.takeShadowTelemetry(didResume: false)
                vad.reset()
                stopInfo = (measuredMs, metrics)
            } else {
                activeShadow.checkPartialStability(now: now, trailingSilenceMs: activeShadow.wallSilenceMs(at: now))
                stopInfo = nil
            }
            let shadowItemID = activeShadow.latestItemID
            let preCommitSnapshot = activeShadow.makePreCommitSnapshotAndReset()
            let committedTelemetryUID = activeTelemetryUtteranceID
            activeTelemetryUtteranceID = nil
            if let manualShadowTelemetry {
                logSmartTurnShadowTelemetry(
                    manualShadowTelemetry,
                    outcome: "manual_commit",
                    telemetryUtteranceID: committedTelemetryUID
                )
            }
            if let activeIdx = activeContinuationChainIndex() {
                try await commitFinalSegmentIntoActiveChain(
                    at: activeIdx,
                    metrics: stopInfo?.1,
                    preCommitSnapshot: preCommitSnapshot,
                    preferredItemID: shadowItemID,
                    telemetryUtteranceID: committedTelemetryUID,
                    commitReason: "manual",
                    endpointLatencyMs: stopInfo?.0,
                    smartTurnProbe: nil
                )
                resetIdleDormancyTimer()
                return
            }
            let utteranceID = try await sendCommit(
                metrics: stopInfo?.1,
                preCommitSnapshot: preCommitSnapshot,
                preferredItemID: shadowItemID,
                telemetryUtteranceID: committedTelemetryUID,
                commitReason: "manual"
            )
            if let (measuredMs, metrics) = stopInfo {
                notifySpeechStopped(
                    endpointLatencyMs: measuredMs,
                    metrics: metrics,
                    utteranceID: utteranceID,
                    stoppedPartial: preCommitSnapshot.stoppedLatestPartial,
                    telemetryUtteranceID: committedTelemetryUID
                )
            } else {
                lastSpeechStoppedPartials.store(utteranceID: committedTelemetryUID, text: preCommitSnapshot.stoppedLatestPartial ?? "")
            }
            resetIdleDormancyTimer()
            return
        }

        if handshakeState == .dormant {
            let now = nowProvider()
            let committedTelemetryUID = activeTelemetryUtteranceID
            var commitMetrics: SpeechUtteranceMetrics? = nil
            var dormantStoppedLatency: Double? = nil
            if configuration.turnDetectionMode == .clientEnergyVAD && vad.isSpeaking {
                dormantStoppedLatency = vad.trailingSilenceMs
                let metrics = vad.currentUtteranceMetrics
                activeShadow.checkPartialStability(now: now, trailingSilenceMs: dormantStoppedLatency ?? 0.0)
                if let shadowTelemetry = vad.takeShadowTelemetry(didResume: false) {
                    logSmartTurnShadowTelemetry(
                        shadowTelemetry,
                        outcome: "manual_commit",
                        telemetryUtteranceID: committedTelemetryUID
                    )
                }
                vad.reset()
                commitMetrics = metrics
            } else {
                activeShadow.checkPartialStability(now: now, trailingSilenceMs: activeShadow.wallSilenceMs(at: now))
            }
            activeTelemetryUtteranceID = nil
            let preCommitSnapshot = activeShadow.makePreCommitSnapshotAndReset()
            if let measuredMs = dormantStoppedLatency {
                notifySpeechStopped(
                    endpointLatencyMs: measuredMs,
                    metrics: commitMetrics,
                    stoppedPartial: preCommitSnapshot.stoppedLatestPartial,
                    telemetryUtteranceID: committedTelemetryUID
                )
            } else {
                lastSpeechStoppedPartials.store(utteranceID: committedTelemetryUID, text: preCommitSnapshot.stoppedLatestPartial ?? "")
            }
            pendingActions.append(.commit(
                metrics: commitMetrics,
                shadowSnapshot: preCommitSnapshot,
                telemetryUtteranceID: committedTelemetryUID,
                commitReason: "manual"
            ))
            triggerDormantReconnectIfNeeded()
            return
        }

        if shouldBufferBeforeReady() {
            let committedTelemetryUID = activeTelemetryUtteranceID
            activeTelemetryUtteranceID = nil
            pendingActions.append(.commit(
                metrics: nil,
                shadowSnapshot: nil,
                telemetryUtteranceID: committedTelemetryUID,
                commitReason: "manual"
            ))
            return
        }

        throw AzureTranscriptionError.notConnected
    }

    /// Clears only active in-progress capture (local VAD, unsubmitted audio buffer, and any active
    /// unpromoted continuation chain) without wiping already-promoted finalized chains awaiting Finals.
    public func clearAudioBuffer() async throws {
        try await clearAudioBufferUnlocked()
    }

    private func clearAudioBufferUnlocked() async throws {
        audioBufferClearEpoch &+= 1
        wakeFlushTurnWaiters()
        vad.reset()
        suppressedEvictedUtteranceActive = false
        serverVADSpeechActive = false
        let cancelledActiveUIDs = cancelAllActiveContinuationChains(reason: .cleared)
        if let activeUID = activeTelemetryUtteranceID, cancelledActiveUIDs.contains(activeUID) {
            activeShadow.reset()
            activeTelemetryUtteranceID = nil
        } else {
            discardActiveSpeech(reason: .cleared)
        }
        if handshakeState == .ready && !isFlushingPending {
            try await sendJSON(["type": "input_audio_buffer.clear"])
            isolateTaintedGenerationIntoDormancyIfSafe()
            if handshakeState == .ready {
                resetIdleDormancyTimer()
            }
            return
        }

        if handshakeState == .dormant || shouldBufferBeforeReady() {
            discardPendingActions(reason: .cleared)
            return
        }

        throw AzureTranscriptionError.notConnected
    }

    /// Forces any active `.clientEnergyVAD` utterance to finish (committing if `minSpeechMs` and
    /// `minUtterancePeakRMS` were met, or reporting `.speechDiscarded` instead of `.speechStopped`).
    public func flushTurnIfSpeaking() async throws {
        if inFlightOutboundVADSendCount > 0 {
            guard await waitForInFlightOutboundVADSends() else { return }
        }
        try await flushTurnIfSpeakingUnlocked()
    }

    private func flushTurnIfSpeakingUnlocked() async throws {
        guard configuration.turnDetectionMode == .clientEnergyVAD else { return }
        if suppressedEvictedUtteranceActive {
            _ = vad.forceEndTurn()
            activeShadow.reset()
            activeTelemetryUtteranceID = nil
            suppressedEvictedUtteranceActive = false
            if handshakeState == .ready && !isFlushingPending {
                resetIdleDormancyTimer()
            }
            return
        }
        let now = nowProvider()
        let trailingBeforeForce = vad.trailingSilenceMs
        let decision = vad.forceEndTurn()

        let ready = handshakeState == .ready && !isFlushingPending
        if decision.shouldClearBuffer {
            let discardedTelemetryUID = activeTelemetryUtteranceID
            if let shadowTelemetry = decision.smartTurnShadowTelemetry {
                logSmartTurnShadowTelemetry(
                    shadowTelemetry,
                    outcome: "flush_discard",
                    telemetryUtteranceID: discardedTelemetryUID
                )
            }
            logDiscardedUtterance(decision, reason: "flush_turn")
            if let activeIdx = activeContinuationChainIndex() {
                try await promoteActiveChainAfterNoiseClear(
                    at: activeIdx,
                    decision: decision,
                    now: now,
                    ready: ready,
                    propagateClearError: true
                )
                if ready { resetIdleDormancyTimer() }
                return
            }
            discardActiveSpeech(reason: Self.localVADDiscardReason(for: decision))
            if ready {
                try await sendJSON(["type": "input_audio_buffer.clear"])
                resetIdleDormancyTimer()
            } else if shouldBufferBeforeReady() {
                pendingActions.append(.clear)
            }
            return
        }
        guard decision.shouldCommit else { return }
        guard ready || shouldBufferBeforeReady() else {
            let cancelledUIDs = cancelAllActiveContinuationChains(reason: .commitFailed)
            if let activeUID = activeTelemetryUtteranceID, cancelledUIDs.contains(activeUID) {
                activeShadow.reset()
                activeTelemetryUtteranceID = nil
            } else {
                discardActiveSpeech(reason: .commitFailed)
            }
            return
        }

        let committedTelemetryUID = activeTelemetryUtteranceID
        activeTelemetryUtteranceID = nil
        if let shadowTelemetry = decision.smartTurnShadowTelemetry {
            logSmartTurnShadowTelemetry(
                shadowTelemetry,
                outcome: "flush_commit",
                telemetryUtteranceID: committedTelemetryUID
            )
        }
        if decision.didPromoteTentativeCommit, let activeIdx = activeContinuationChainIndex() {
            activeShadow.reset()
            promoteChain(
                at: activeIdx,
                endpointLatencyMs: decision.endpointLatencyMs,
                fallbackMetrics: decision.utteranceMetrics,
                smartTurnProbe: decision.smartTurnProbe,
                promotionReason: "flush",
                now: now
            )
            if ready {
                resetIdleDormancyTimer()
            }
            return
        }

        activeShadow.checkPartialStability(now: now, trailingSilenceMs: trailingBeforeForce)
        let shadowItemID = activeShadow.latestItemID
        let preCommitSnapshot = activeShadow.makePreCommitSnapshotAndReset()
        if ready {
            if let activeIdx = activeContinuationChainIndex() {
                try await commitFinalSegmentIntoActiveChain(
                    at: activeIdx,
                    metrics: decision.utteranceMetrics,
                    preCommitSnapshot: preCommitSnapshot,
                    preferredItemID: shadowItemID,
                    telemetryUtteranceID: committedTelemetryUID,
                    commitReason: "flush",
                    endpointLatencyMs: decision.endpointLatencyMs,
                    smartTurnProbe: decision.smartTurnProbe
                )
                resetIdleDormancyTimer()
                return
            }
            let utteranceID = try await sendCommit(
                metrics: decision.utteranceMetrics,
                preCommitSnapshot: preCommitSnapshot,
                preferredItemID: shadowItemID,
                telemetryUtteranceID: committedTelemetryUID,
                commitReason: "flush"
            )
            resetIdleDormancyTimer()
            notifySpeechStopped(
                endpointLatencyMs: decision.endpointLatencyMs,
                metrics: decision.utteranceMetrics,
                utteranceID: utteranceID,
                stoppedPartial: preCommitSnapshot.stoppedLatestPartial,
                telemetryUtteranceID: committedTelemetryUID
            )
        } else {
            if let activeIdx = activeContinuationChainIndex() {
                let token = UUID()
                let utteranceID = allocateUtteranceID(preferredServerItemID: shadowItemID)
                continuationChains[activeIdx].phase = .finalized(speechStoppedEmitted: true)
                continuationChains[activeIdx].segments.append(.pending(slotToken: token, utteranceID: utteranceID, metrics: decision.utteranceMetrics))
                continuationChains[activeIdx].stoppedUtteranceID = utteranceID
                let chainSnapshot = continuationChains[activeIdx]
                pendingActions.append(.commit(
                    metrics: decision.utteranceMetrics,
                    shadowSnapshot: preCommitSnapshot,
                    telemetryUtteranceID: committedTelemetryUID,
                    commitReason: "flush",
                    preallocatedToken: token,
                    preallocatedUtteranceID: utteranceID,
                    isTentative: false
                ))
                notifySpeechStopped(
                    endpointLatencyMs: decision.endpointLatencyMs,
                    metrics: Self.mergeUtteranceMetrics(chainSnapshot.segments.compactMap(\.metrics)) ?? decision.utteranceMetrics,
                    utteranceID: utteranceID,
                    stoppedPartial: composeStoppedPartial(for: chainSnapshot, trailingPartial: preCommitSnapshot.stoppedLatestPartial),
                    telemetryUtteranceID: committedTelemetryUID
                )
                return
            }
            pendingActions.append(.commit(
                metrics: decision.utteranceMetrics,
                shadowSnapshot: preCommitSnapshot,
                telemetryUtteranceID: committedTelemetryUID,
                commitReason: "flush"
            ))
            notifySpeechStopped(
                endpointLatencyMs: decision.endpointLatencyMs,
                metrics: decision.utteranceMetrics,
                utteranceID: nil,
                stoppedPartial: preCommitSnapshot.stoppedLatestPartial,
                telemetryUtteranceID: committedTelemetryUID
            )
        }
    }

    // MARK: - Server Event Handling (Deterministic Injection Point)

    /// Parses and applies one raw JSON server event frame.
    /// Exposed as a public `async` method so tests can deterministically drive every protocol transition.
    public func handleServerEventJSON(_ rawJSON: String) async {
        await handleServerEventJSON(rawJSON, connectionGeneration: nil)
    }

    /// Parses and applies one raw JSON server event frame tagged with the `connectionGeneration`
    /// that produced it. Frames arriving from a stale generation are cleanly dropped.
    public func handleServerEventJSON(_ rawJSON: String, connectionGeneration eventGeneration: UInt64?) async {
        guard let data = rawJSON.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return
        }

        if let eventGeneration {
            let expectedGeneration = activeConnectionGeneration
            if expectedGeneration == nil || eventGeneration != expectedGeneration {
                if type == "conversation.item.input_audio_transcription.completed" {
                    let rawItemID = (json["item_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let rawTranscript = (json["transcript"] as? String) ?? ""
                    var fields: [String: Any] = [
                        "reason": "stale_connection_generation",
                        "event_connection_generation": eventGeneration,
                        "current_connection_generation": self.connectionGeneration,
                        "raw_length": rawTranscript.count
                    ]
                    if let itemID = rawItemID, !itemID.isEmpty {
                        fields["item_id"] = itemID
                        fields["utterance_id"] = itemID
                    }
                    telemetry.logEvent("voice.asr_stale_final_dropped", fields: fields)
                }
                return
            }
        }

        switch type {
        case "session.created":
            let createdAt = nowProvider()
            if pendingHandshakeTiming == nil {
                handshakeAttemptEpoch &+= 1
                pendingHandshakeTiming = PendingHandshakeTiming(
                    attemptEpoch: handshakeAttemptEpoch,
                    connectTrigger: "connect",
                    connectStartedAt: createdAt,
                    authCompletedAt: createdAt,
                    sessionCreatedAt: createdAt,
                    authMs: 0.0
                )
            } else {
                pendingHandshakeTiming?.sessionCreatedAt = createdAt
            }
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
                    emitEvent(.error(code: "session_update_failed", message: message))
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
            let wasWakingFromDormant = wakingFromDormant
            wakingFromDormant = false
            handshakeState = .ready
            explicitlyDisconnected = false
            if wasDormant {
                dormancyHandler?(false)
            }
            if wasWakingFromDormant && configuration.turnDetectionMode.serverVADEnabled && pendingActions.isEmpty && !serverVADDormantWakePreRoll.isEmpty {
                for preRollChunk in serverVADDormantWakePreRoll {
                    enqueuePendingRawAudio(preRollChunk.data, enqueuedAt: preRollChunk.enqueuedAt)
                }
                serverVADDormantWakePreRoll.removeAll()
            } else {
                serverVADDormantWakePreRoll.removeAll()
            }
            resumeAllReadyWaiters()
            if !wasReady {
                let snapshot = finalizeHandshakeTelemetry(now: nowProvider())
                emitConnectedTelemetry(snapshot)
                emitEvent(.connected(model: confirmedModel))
            }
            await flushPendingActions()
            scheduleIdleDormancyTimerIfNeeded()
            startKeepalivePingLoopIfNeeded()

        case "input_audio_buffer.speech_started":
            serverVADSpeechActive = true
            discardActiveSpeech(reason: .cleared)
            activeShadow.recordVoicedFrame(at: nowProvider())
            cancelIdleDormancyTimer()
            let startedUID = telemetry.allocateVoiceUtteranceID()
            activeTelemetryUtteranceID = startedUID
            emitEvent(.speechStarted, telemetryUtteranceID: startedUID)

        case "input_audio_buffer.speech_stopped":
            let now = nowProvider()
            serverVADSpeechActive = false
            lastEndpointLatencyMs.store(nil)
            let rawServerItemID = (json["item_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedServerItemID = (rawServerItemID?.isEmpty == false) ? rawServerItemID : nil
            let preferredID = normalizedServerItemID ?? activeShadow.latestItemID
            let utteranceID = allocateUtteranceID(preferredServerItemID: preferredID)
            lastSpeechStoppedItemIDBox.store(utteranceID)
            let stoppedUID = activeTelemetryUtteranceID
            activeTelemetryUtteranceID = nil
            var stoppedPartial: String? = nil
            if configuration.turnDetectionMode != .clientEnergyVAD || activeShadow.hasData {
                activeShadow.checkPartialStability(now: now, trailingSilenceMs: activeShadow.wallSilenceMs(at: now))
                let snapshot = activeShadow.makePreCommitSnapshotAndReset().withCommitTimestamp(now)
                stoppedPartial = snapshot.stoppedLatestPartial
                registerPendingCommitSlot(
                    token: UUID(),
                    context: CommittedTurnContext(
                        utteranceID: utteranceID,
                        telemetryUtteranceID: stoppedUID,
                        metrics: nil,
                        shadowSnapshot: snapshot
                    ),
                    preboundItemID: normalizedServerItemID,
                    commitAt: now,
                    commitReason: "server_vad"
                )
            }
            lastSpeechStoppedPartials.store(utteranceID: stoppedUID, text: stoppedPartial ?? "")
            emitEvent(.speechStopped(endpointLatencyMs: nil, metrics: nil), telemetryUtteranceID: stoppedUID)
            resetIdleDormancyTimer()

        case "input_audio_buffer.committed":
            if let itemID = json["item_id"] as? String, !itemID.isEmpty {
                recordCommittedItemID(itemID)
            }

        case "input_audio_buffer.cleared":
            break

        case "conversation.item.input_audio_transcription.intermediate":
            let rawItemID = (json["item_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let itemID = (rawItemID?.isEmpty == false) ? rawItemID : nil
            let parsedIntermediate: String?
            if let explicitIntermediate = json["intermediate"] as? String {
                let (sanitized, fffdCount) = Self.sanitizeTranscriptReplacementChars(explicitIntermediate)
                if fffdCount > 0 {
                    logTranscriptReplacementCharsSanitized(
                        count: fffdCount,
                        stage: "intermediate",
                        utteranceID: activeTelemetryUtteranceID,
                        itemID: itemID
                    )
                }
                // Voice Live v1 wire field (`intermediate`): preserve non-empty text verbatim
                // (including leading spaces such as " safari" after delta "open"), and preserve
                // explicit "" (or whitespace-only) as "" so it clears the provisional suffix
                // while retaining `confirmedPrefix`.
                let isWhitespaceOnly = sanitized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                parsedIntermediate = isWhitespaceOnly ? "" : sanitized
            } else if let fallback = (json["transcript"] as? String)
                ?? (json["delta"] as? String)
                ?? (json["text"] as? String) {
                let (sanitized, fffdCount) = Self.sanitizeTranscriptReplacementChars(fallback)
                if fffdCount > 0 {
                    logTranscriptReplacementCharsSanitized(
                        count: fffdCount,
                        stage: "intermediate",
                        utteranceID: activeTelemetryUtteranceID,
                        itemID: itemID
                    )
                }
                let trimmed = sanitized.trimmingCharacters(in: .whitespacesAndNewlines)
                parsedIntermediate = trimmed.isEmpty ? (fffdCount > 0 ? "" : nil) : trimmed
            } else {
                parsedIntermediate = nil
            }
            if let intermediateText = parsedIntermediate {
                if !shouldDropStalePartialEvent(itemID: itemID) {
                    var newlyStabilizedPartial: String? = nil
                    if isShadowTrackingActive && !isStaleCommittedItemID(itemID) {
                        let now = nowProvider()
                        newlyStabilizedPartial = activeShadow.recordIntermediate(
                            intermediateText,
                            itemID: itemID,
                            at: now,
                            trailingSilenceMs: currentTrailingSilenceMsForShadow(at: now),
                            extractClausePrefix: true
                        )
                    }
                    emitEvent(
                        .intermediateHypothesis(intermediateText, itemID: itemID, metrics: currentPartialMetrics),
                        telemetryUtteranceID: activeTelemetryUtteranceID
                    )
                    if let stableText = newlyStabilizedPartial {
                        emitStablePartialIfQualified(stableText, itemID: itemID ?? activeShadow.latestItemID)
                    }
                }
            }

        case "conversation.item.input_audio_transcription.delta":
            let rawDeltaText = (json["delta"] as? String)
                ?? (json["transcript"] as? String)
            if let rawDeltaText, !rawDeltaText.isEmpty {
                let rawItemID = (json["item_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let itemID = (rawItemID?.isEmpty == false) ? rawItemID : nil
                let (deltaText, fffdCount) = Self.sanitizeTranscriptReplacementChars(rawDeltaText)
                if fffdCount > 0 {
                    logTranscriptReplacementCharsSanitized(
                        count: fffdCount,
                        stage: "delta",
                        utteranceID: activeTelemetryUtteranceID,
                        itemID: itemID
                    )
                }
                if !deltaText.isEmpty, !shouldDropStalePartialEvent(itemID: itemID) {
                    var newlyStabilizedPartial: String? = nil
                    if isShadowTrackingActive && !isStaleCommittedItemID(itemID) {
                        let now = nowProvider()
                        newlyStabilizedPartial = activeShadow.recordDelta(
                            deltaText,
                            itemID: itemID,
                            at: now,
                            trailingSilenceMs: currentTrailingSilenceMsForShadow(at: now),
                            extractClausePrefix: true
                        )
                    }
                    emitEvent(
                        .delta(deltaText, itemID: itemID, metrics: currentPartialMetrics),
                        telemetryUtteranceID: activeTelemetryUtteranceID
                    )
                    if let stableText = newlyStabilizedPartial {
                        emitStablePartialIfQualified(stableText, itemID: itemID ?? activeShadow.latestItemID)
                    }
                }
            }

        case "conversation.item.input_audio_transcription.completed":
            let completedAt = nowProvider()
            let rawTranscript = (json["transcript"] as? String) ?? ""
            let rawItemID = (json["item_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let explicitItemID = (rawItemID?.isEmpty == false) ? rawItemID : nil

            if let explicitItemID, suppressedItemIDs.contains(explicitItemID) {
                removeCommittedItemID(explicitItemID)
                recordFinishedItemID(explicitItemID)
                if handshakeState == .ready && !vad.isSpeaking && !serverVADSpeechActive {
                    resetIdleDormancyTimer()
                }
                return
            }

            if dropStaleCompletedIfTimedOut(
                explicitItemID: explicitItemID,
                rawTranscript: rawTranscript,
                completedAt: completedAt
            ) {
                if handshakeState == .ready && !vad.isSpeaking && !serverVADSpeechActive {
                    resetIdleDormancyTimer()
                }
                return
            }

            let suppressedSeq = oldestSuppressedSequenceForCurrentGeneration
            let (itemID, removedSlot) = consumeCompletedItem(
                from: json,
                maxFallbackSequenceExclusive: suppressedSeq
            )
            if removedSlot == nil && suppressedSeq != nil {
                // On a generation tainted by an unacknowledged muted/suppressed commit, any
                // completed event failing exact bound-itemID correlation and not matching an
                // older pre-suppression slot belongs to the suppressed commit — drop cleanly.
                if !itemID.isEmpty {
                    recordFinishedItemID(itemID)
                    recordSuppressedItemID(itemID)
                }
                if handshakeState == .ready && !vad.isSpeaking && !serverVADSpeechActive {
                    isolateTaintedGenerationIntoDormancyIfSafe()
                    if handshakeState == .ready { resetIdleDormancyTimer() }
                }
                return
            }
            let turnContext = removedSlot?.context
            consecutiveCommitTimeouts = 0
            timedOutCommitRecords.removeAll { $0.boundItemID == nil }
            if !itemID.isEmpty {
                recordFinishedItemID(itemID)
            }
            if turnContext == nil && !vad.isSpeaking && !serverVADSpeechActive {
                activeShadow.reset()
            }
            let completedUID = turnContext?.telemetryUtteranceID
            let (sanitizedTranscript, fffdCount) = Self.sanitizeTranscriptReplacementChars(rawTranscript)
            if fffdCount > 0 {
                logTranscriptReplacementCharsSanitized(
                    count: fffdCount,
                    stage: "completed",
                    utteranceID: completedUID ?? (itemID.isEmpty ? nil : itemID),
                    itemID: itemID.isEmpty ? nil : itemID
                )
            }
            let trimmed = sanitizedTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, let snapshot = turnContext?.shadowSnapshot {
                let shadowEval = PartialASRShadowEvaluator.evaluate(
                    snapshot: snapshot,
                    finalTranscript: trimmed,
                    finalReceivedAt: completedAt
                )
                logPartialShadowEval(shadowEval, telemetryUtteranceID: completedUID)
                let clauseTimeline = PartialASRShadowEvaluator.evaluateClauseTimeline(
                    snapshot: snapshot,
                    finalTranscript: trimmed,
                    finalReceivedAt: completedAt
                )
                logPartialClauseTimeline(clauseTimeline, telemetryUtteranceID: completedUID)
            }
            if let slotToken = removedSlot?.token,
               let slotUtteranceID = removedSlot?.commit.utteranceID,
               resolveContinuationSegment(
                   slotToken: slotToken,
                   with: .ready(
                       itemID: itemID,
                       utteranceID: slotUtteranceID,
                       transcript: trimmed,
                       metrics: turnContext?.metrics
                   )
               ) {
                if handshakeState == .ready && !vad.isSpeaking && !serverVADSpeechActive {
                    isolateTaintedGenerationIntoDormancyIfSafe()
                    if handshakeState == .ready { resetIdleDormancyTimer() }
                }
                return
            }
            if !trimmed.isEmpty {
                emitEvent(
                    .completed(itemID: itemID, transcript: trimmed, metrics: turnContext?.metrics),
                    telemetryUtteranceID: completedUID
                )
            } else {
                // Emit an explicit empty `.completed` signal so downstream transports & DesktopSession
                // reliably clear `.transcribing` / "转写中…" HUD and discard any pending speculation.
                emitEvent(
                    .completed(itemID: itemID, transcript: "", metrics: turnContext?.metrics),
                    telemetryUtteranceID: completedUID
                )
            }
            if handshakeState == .ready && !vad.isSpeaking && !serverVADSpeechActive {
                isolateTaintedGenerationIntoDormancyIfSafe()
                if handshakeState == .ready { resetIdleDormancyTimer() }
            }

        case "conversation.item.input_audio_transcription.failed":
            var consumedSlot: PendingCommitSlot? = nil
            let rawFailedItemID = (json["item_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let failedItemID = (rawFailedItemID?.isEmpty == false) ? rawFailedItemID : nil
            if let failedItemID, suppressedItemIDs.contains(failedItemID) {
                removeCommittedItemID(failedItemID)
                recordFinishedItemID(failedItemID)
                return
            }
            if consumeTimedOutRecordIfMatching(explicitItemID: failedItemID) != nil {
                if let failedItemID {
                    removeCommittedItemID(failedItemID)
                    recordFinishedItemID(failedItemID)
                }
                return
            }
            let suppressedSeq = oldestSuppressedSequenceForCurrentGeneration
            if let itemID = failedItemID {
                removeCommittedItemID(itemID)
                recordFinishedItemID(itemID)
                consumedSlot = removePendingCommitSlot(
                    matchingItemID: itemID,
                    fallbackUnboundOldest: true,
                    maxFallbackSequenceExclusive: suppressedSeq
                )
            } else {
                consumedSlot = removeOldestPendingCommitSlot(
                    unboundOnly: false,
                    maxSequenceExclusive: suppressedSeq
                )
            }
            if consumedSlot == nil && suppressedSeq != nil {
                if let failedItemID { recordSuppressedItemID(failedItemID) }
                isolateTaintedGenerationIntoDormancyIfSafe()
                return
            }
            let failedContext = consumedSlot?.context
            if consumedSlot == nil && !vad.isSpeaking && !serverVADSpeechActive {
                activeShadow.reset()
            }
            let (code, message) = extractErrorInfo(from: json, fallbackMessage: "Transcription failed")
            if let slotToken = consumedSlot?.token,
               resolveContinuationSegment(
                   slotToken: slotToken,
                   with: .failed(code: code, message: message, itemID: failedItemID)
               ) {
                return
            }
            notifySpeechDiscarded(failedContext?.telemetryUtteranceID, reason: .serverError)
            emitEvent(
                .error(code: code, message: message, itemID: failedItemID),
                telemetryUtteranceID: failedContext?.telemetryUtteranceID
            )

        case "error":
            let (code, message) = extractErrorInfo(from: json, fallbackMessage: "Azure transcription error")
            if Self.isSessionIdleTimeoutError(code: code, message: message) {
                enterDormantState(reason: code ?? "session_idle_timeout")
                return
            }
            var failedUID: String?
            if Self.isCommitError(code: code, message: message) {
                timedOutCommitRecords.removeAll { $0.boundItemID == nil }
                let failedSlot = removeOldestPendingCommitSlot(unboundOnly: true)
                    ?? removeOldestPendingCommitSlot(unboundOnly: false)
                if let slotToken = failedSlot?.token,
                   resolveContinuationSegment(
                       slotToken: slotToken,
                       with: .failed(code: code, message: message, itemID: failedSlot?.boundItemID)
                   ) {
                    if handshakeState != .ready {
                        failAllReadyWaiters(error: AzureTranscriptionError.serverError(code: code, message: message))
                    }
                    return
                }
                failedUID = failedSlot?.context.telemetryUtteranceID
                notifySpeechDiscarded(failedUID, reason: .serverError)
            }
            emitEvent(.error(code: code, message: message), telemetryUtteranceID: failedUID)
            if handshakeState != .ready {
                failAllReadyWaiters(error: AzureTranscriptionError.serverError(code: code, message: message))
            }

        default:
            break
        }
    }

    /// Removes stray `U+FFFD` Unicode replacement characters from incoming ASR transcripts
    /// and collapses any doubled horizontal spaces created at the removal site, while preserving
    /// legitimate CJK/Latin text, streaming leading spaces, and intentional line breaks.
    public static func sanitizeTranscriptReplacementChars(
        _ text: String
    ) -> (sanitized: String, replacementCount: Int) {
        let replacement: Unicode.Scalar = "\u{FFFD}"
        guard text.unicodeScalars.contains(replacement) else {
            return (text, 0)
        }

        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count)
        var count = 0
        var removedSinceLastKept = false

        for scalar in text.unicodeScalars {
            if scalar == replacement {
                count += 1
                removedSinceLastKept = true
                continue
            }
            if removedSinceLastKept,
               (scalar == " " || scalar == "\t"),
               let previous = out.last,
               (previous == " " || previous == "\t") {
                continue
            }
            removedSinceLastKept = false
            out.append(scalar)
        }

        return (String(out), count)
    }

    private func logTranscriptReplacementCharsSanitized(
        count: Int,
        stage: String,
        utteranceID: String?,
        itemID: String?
    ) {
        guard count > 0 else { return }
        var fields: [String: Any] = [
            "count": count,
            "replacement_char_count": count,
            "stage": stage
        ]
        if let utteranceID, !utteranceID.isEmpty {
            fields["utterance_id"] = utteranceID
        }
        if let itemID, !itemID.isEmpty {
            fields["item_id"] = itemID
        }
        telemetry.logEvent("voice.asr_fffd_sanitized", fields: fields)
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
        cancelKeepalivePingLoop()
        serverVADSpeechActive = false
        reconnectTask?.cancel()
        reconnectTask = nil
        closeWebSocketOnly()
        let wasDormant = (handshakeState == .dormant)
        handshakeState = .dormant
        wakingFromDormant = false
        isFlushingPending = false
        // Keep `vad` intact so `preRollBuffer` continues rolling across dormancy!
        pendingHandshakeTiming = nil
        serverVADDormantWakePreRoll.removeAll()
        discardPendingActions(reason: .disconnected)
        clearCommitTrackingState(reason: .disconnected)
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

    private func startKeepalivePingLoopIfNeeded() {
        guard !explicitlyDisconnected,
              handshakeState == .ready,
              configuration.keepalivePingIntervalSeconds > 0 else {
            return
        }
        let targetGen = connectionGeneration
        let targetActiveGen = activeConnectionGeneration
        if keepalivePingTask != nil && keepalivePingGeneration == targetGen {
            return
        }
        cancelKeepalivePingLoop()
        let intervalSeconds = configuration.keepalivePingIntervalSeconds
        let intervalNanos = UInt64(max(1.0, (intervalSeconds * 1_000_000_000.0).rounded()))
        let taskID = UUID()
        keepalivePingGeneration = targetGen
        keepalivePingTaskID = taskID
        keepalivePingTask = Task { [weak self] in
            defer {
                Task { [weak self] in
                    await self?.clearKeepalivePingTaskIfMatching(taskID)
                }
            }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: intervalNanos)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                let shouldContinue = await self.performKeepalivePingTick(
                    expectedGeneration: targetGen,
                    expectedActiveGeneration: targetActiveGen,
                    taskID: taskID
                )
                if !shouldContinue {
                    return
                }
            }
        }
    }

    private func cancelKeepalivePingLoop() {
        keepalivePingTask?.cancel()
        keepalivePingTask = nil
        keepalivePingTaskID = nil
        keepalivePingGeneration = nil
    }

    private func clearKeepalivePingTaskIfMatching(_ id: UUID) {
        guard keepalivePingTaskID == id else { return }
        keepalivePingTask = nil
        keepalivePingTaskID = nil
        keepalivePingGeneration = nil
    }

    private func performKeepalivePingTick(
        expectedGeneration: UInt64,
        expectedActiveGeneration: UInt64?,
        taskID: UUID
    ) async -> Bool {
        guard !Task.isCancelled,
              !explicitlyDisconnected,
              keepalivePingTaskID == taskID,
              handshakeState == .ready,
              connectionGeneration == expectedGeneration,
              activeConnectionGeneration == expectedActiveGeneration else {
            return false
        }
        // Only send pings while `.ready` and idle; active speech or uncommitted manual audio already keeps the session active.
        if vad.isSpeaking || serverVADSpeechActive || isFlushingPending || hasUncommittedManualAudio {
            return true
        }
        do {
            if let pingOverride = pingSenderOverride {
                try await pingOverride()
            } else if let ws = task {
                try await Self.sendWebSocketPing(on: ws)
            } else {
                return true
            }
            return !Task.isCancelled
                && !explicitlyDisconnected
                && keepalivePingTaskID == taskID
                && handshakeState == .ready
                && connectionGeneration == expectedGeneration
                && activeConnectionGeneration == expectedActiveGeneration
        } catch is CancellationError {
            return false
        } catch {
            guard !Task.isCancelled,
                  !explicitlyDisconnected,
                  keepalivePingTaskID == taskID,
                  handshakeState == .ready,
                  connectionGeneration == expectedGeneration,
                  activeConnectionGeneration == expectedActiveGeneration else {
                return false
            }
            telemetry.logEvent("transcription.keepalive_ping_failed", fields: [
                "error": error.localizedDescription,
                "connection_generation": expectedGeneration
            ])
            if !vad.isSpeaking
                && !serverVADSpeechActive
                && !hasUncommittedManualAudio
                && pendingActions.isEmpty
                && pendingCommitSlots.isEmpty {
                // Idle keepalive failure (e.g. lid close or brief Wi-Fi switch during the 300s warm window):
                // degrade silently into `.dormant` (keeping pre-roll VAD intact) instead of tearing down the session.
                enterDormantState(reason: "keepalive_ping_failed")
            } else {
                await handleTransportDrop(reason: "keepalive_ping_failed: \(error.localizedDescription)")
            }
            return false
        }
    }

    private static func sendWebSocketPing(
        on ws: URLSessionWebSocketTask,
        timeoutSeconds: Double = 10.0
    ) async throws {
        final class PingCompletionBox: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Void, Error>?
            private var completed = false

            func install(_ cont: CheckedContinuation<Void, Error>) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if completed { return false }
                continuation = cont
                return true
            }

            func resume() {
                let cont: CheckedContinuation<Void, Error>? = lock.withLock {
                    guard !completed else { return nil }
                    completed = true
                    let c = continuation
                    continuation = nil
                    return c
                }
                cont?.resume(returning: ())
            }

            func resume(throwing error: Error) {
                let cont: CheckedContinuation<Void, Error>? = lock.withLock {
                    guard !completed else { return nil }
                    completed = true
                    let c = continuation
                    continuation = nil
                    return c
                }
                cont?.resume(throwing: error)
            }
        }

        let box = PingCompletionBox()
        let timeoutNanos = UInt64(max(0.1, timeoutSeconds) * 1_000_000_000.0)
        let timeoutTask = Task {
            do {
                try await Task.sleep(nanoseconds: timeoutNanos)
            } catch {
                return
            }
            box.resume(throwing: URLError(.timedOut))
        }
        defer { timeoutTask.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                guard box.install(cont) else {
                    cont.resume(throwing: CancellationError())
                    return
                }
                ws.sendPing { error in
                    if let error {
                        box.resume(throwing: error)
                    } else {
                        box.resume()
                    }
                }
            }
        } onCancel: {
            box.resume(throwing: CancellationError())
        }
    }

    private func scheduleIdleDormancyTimerIfNeeded() {
        guard !explicitlyDisconnected,
              handshakeState == .ready,
              configuration.idleDormancySeconds > 0,
              !vad.isSpeaking,
              !serverVADSpeechActive,
              !hasUncommittedManualAudio else {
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
              !hasUncommittedManualAudio,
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
            activeShadow.reset()
            activeShadow.recordVoicedFrame(at: nowProvider())
            for chunk in wakeChunks {
                enqueuePendingRawAudio(chunk)
            }
            triggerDormantReconnectIfNeeded()

        case .manualCommit:
            let now = nowProvider()
            if HybridVoiceActivityDetector.computeEnergy(pcm16Data: pcmData).rms >= vad.configuration.effectiveStartRMS {
                activeShadow.recordVoicedFrame(at: now)
            }
            enqueuePendingRawAudio(pcmData)
            triggerDormantReconnectIfNeeded()
        }
    }

    /// Runs `vad.process(pcmData)` once and queues resulting pre-roll/speech chunks as `.rawAudio`
    /// (plus `.commit`/`.clear` if the turn ends) so `flushPendingActions()` never runs VAD twice.
    /// Returns `true` if speech activity occurred (meaning wake-up reconnect is needed).
    @discardableResult
    private func processVADAndQueueRawActions(_ pcmData: Data) -> Bool {
        if suppressedEvictedUtteranceActive {
            let decision = vad.process(pcmData)
            if decision.didEndSpeech || !vad.isSpeaking {
                suppressedEvictedUtteranceActive = false
            }
            return false
        }
        let now = nowProvider()
        let decision = vad.process(pcmData)
        updateShadowStateForClientVADDecision(decision, at: now)
        if decision.didStartSpeech {
            activeTelemetryUtteranceID = telemetry.allocateVoiceUtteranceID()
        }
        let startedTelemetryUID = activeTelemetryUtteranceID
        if let probe = decision.smartTurnProbe {
            logSmartTurnProbe(probe, telemetryUtteranceID: startedTelemetryUID)
        }
        if let shadowTelemetry = decision.smartTurnShadowTelemetry {
            logSmartTurnShadowTelemetry(
                shadowTelemetry,
                outcome: shadowTelemetry.didResumeAfterShadow
                    ? "resumed"
                    : (decision.smartTurnProbe?.decision ?? (decision.shouldCommit ? "commit" : "ended")),
                telemetryUtteranceID: startedTelemetryUID
            )
        }
        guard decision.didStartSpeech
                || !decision.chunksToSend.isEmpty
                || decision.didEndSpeech
                || decision.shouldTentativeCommit
                || decision.didContinueAfterTentativeCommit else {
            return false
        }
        if decision.didStartSpeech {
            emitEvent(.speechStarted, telemetryUtteranceID: startedTelemetryUID)
        }
        if decision.didContinueAfterTentativeCommit {
            markActiveChainContinued(pauseMs: decision.tentativeResumePauseMs, at: now)
        }
        for chunk in decision.chunksToSend {
            guard !suppressedEvictedUtteranceActive else { break }
            enqueuePendingRawAudio(chunk)
        }
        if suppressedEvictedUtteranceActive {
            if decision.didEndSpeech || !vad.isSpeaking {
                suppressedEvictedUtteranceActive = false
            }
            return false
        }
        if decision.shouldTentativeCommit {
            let shadowItemID = activeShadow.latestItemID
            let preCommitSnapshot = activeShadow.makePreCommitSnapshotAndReset()
            let token = UUID()
            let utteranceID = allocateUtteranceID(preferredServerItemID: shadowItemID)
            recordTentativeSegmentInActiveChain(
                slotToken: token,
                utteranceID: utteranceID,
                telemetryUtteranceID: startedTelemetryUID,
                metrics: decision.utteranceMetrics,
                preCommitSnapshot: preCommitSnapshot,
                committedAt: now,
                decision: decision
            )
            pendingActions.append(.commit(
                metrics: decision.utteranceMetrics,
                shadowSnapshot: preCommitSnapshot,
                telemetryUtteranceID: startedTelemetryUID,
                commitReason: "tentative_\(vad.configuration.smartTurnTentativeCommitMs)ms",
                preallocatedToken: token,
                preallocatedUtteranceID: utteranceID,
                isTentative: true
            ))
        } else if decision.shouldCommit {
            if decision.didPromoteTentativeCommit, let activeIdx = activeContinuationChainIndex() {
                activeShadow.reset()
                activeTelemetryUtteranceID = nil
                promoteChain(
                    at: activeIdx,
                    endpointLatencyMs: decision.endpointLatencyMs,
                    fallbackMetrics: decision.utteranceMetrics,
                    smartTurnProbe: decision.smartTurnProbe,
                    promotionReason: resolvePromotionReason(for: decision),
                    now: now
                )
            } else if let activeIdx = activeContinuationChainIndex() {
                let shadowItemID = activeShadow.latestItemID
                let preCommitSnapshot = activeShadow.makePreCommitSnapshotAndReset()
                activeTelemetryUtteranceID = nil
                let token = UUID()
                let utteranceID = allocateUtteranceID(preferredServerItemID: shadowItemID)
                continuationChains[activeIdx].phase = .finalized(speechStoppedEmitted: true)
                continuationChains[activeIdx].segments.append(.pending(slotToken: token, utteranceID: utteranceID, metrics: decision.utteranceMetrics))
                continuationChains[activeIdx].stoppedUtteranceID = utteranceID
                let chainSnapshot = continuationChains[activeIdx]
                notifySpeechStopped(
                    endpointLatencyMs: decision.endpointLatencyMs,
                    metrics: Self.mergeUtteranceMetrics(chainSnapshot.segments.compactMap(\.metrics)) ?? decision.utteranceMetrics,
                    smartTurnProbe: decision.smartTurnProbe,
                    utteranceID: utteranceID,
                    stoppedPartial: composeStoppedPartial(for: chainSnapshot, trailingPartial: preCommitSnapshot.stoppedLatestPartial),
                    telemetryUtteranceID: startedTelemetryUID
                )
                pendingActions.append(.commit(
                    metrics: decision.utteranceMetrics,
                    shadowSnapshot: preCommitSnapshot,
                    telemetryUtteranceID: startedTelemetryUID,
                    commitReason: resolveCommitReason(for: decision),
                    preallocatedToken: token,
                    preallocatedUtteranceID: utteranceID,
                    isTentative: false
                ))
            } else {
                let preCommitSnapshot = activeShadow.makePreCommitSnapshotAndReset()
                activeTelemetryUtteranceID = nil
                notifySpeechStopped(
                    endpointLatencyMs: decision.endpointLatencyMs,
                    metrics: decision.utteranceMetrics,
                    smartTurnProbe: decision.smartTurnProbe,
                    stoppedPartial: preCommitSnapshot.stoppedLatestPartial,
                    telemetryUtteranceID: startedTelemetryUID
                )
                pendingActions.append(.commit(
                    metrics: decision.utteranceMetrics,
                    shadowSnapshot: preCommitSnapshot,
                    telemetryUtteranceID: startedTelemetryUID,
                    commitReason: resolveCommitReason(for: decision)
                ))
            }
        } else if decision.shouldClearBuffer {
            if let activeIdx = activeContinuationChainIndex() {
                activeShadow.reset()
                activeTelemetryUtteranceID = nil
                logDiscardedUtterance(decision, reason: "continuation_noise_cleared")
                pendingActions.append(.clear)
                promoteChain(
                    at: activeIdx,
                    endpointLatencyMs: decision.endpointLatencyMs,
                    preservedEndpointLatencyMs: decision.preservedTentativeEndpointLatencyMs,
                    fallbackMetrics: nil,
                    smartTurnProbe: nil,
                    promotionReason: "continuation_noise_cleared",
                    now: now
                )
            } else {
                discardActiveSpeech(reason: Self.localVADDiscardReason(for: decision))
                logDiscardedUtterance(decision, reason: "pending_handshake")
                pendingActions.append(.clear)
            }
        }
        return true
    }

    private static func isProactiveWakeReason(_ reason: String) -> Bool {
        reason == "proactive_wake" || reason == "voice_resume"
    }

    private func recordOverrideAuthCompleted(generation: UInt64, authStart: TimeInterval) {
        guard connectionGeneration == generation else { return }
        let authEnd = nowProvider()
        pendingHandshakeTiming?.authCompletedAt = authEnd
        pendingHandshakeTiming?.authMs = max(0.0, (authEnd - authStart) * 1000.0)
    }

    private func finalizeHandshakeTelemetry(now: TimeInterval) -> AzureTranscriptionHandshakeTelemetry {
        let timing = pendingHandshakeTiming
        pendingHandshakeTiming = nil

        let connectTrigger = timing?.connectTrigger ?? "connect"
        let authMs = max(0.0, timing?.authMs ?? 0.0)

        let wsOpenMs: Double
        if let authDone = timing?.authCompletedAt, let createdAt = timing?.sessionCreatedAt {
            wsOpenMs = max(0.0, (createdAt - authDone) * 1000.0)
        } else if let authDone = timing?.authCompletedAt {
            wsOpenMs = max(0.0, (now - authDone) * 1000.0)
        } else if let startedAt = timing?.connectStartedAt, let createdAt = timing?.sessionCreatedAt {
            wsOpenMs = max(0.0, (createdAt - startedAt) * 1000.0)
        } else {
            wsOpenMs = 0.0
        }

        let sessionUpdatedMs: Double
        if let createdAt = timing?.sessionCreatedAt {
            sessionUpdatedMs = max(0.0, (now - createdAt) * 1000.0)
        } else {
            sessionUpdatedMs = 0.0
        }

        var totalBufferedBytes = 0
        var oldestEnqueuedAt: TimeInterval?
        for action in pendingActions {
            switch action {
            case .audio(let chunk, let enqueuedAt), .rawAudio(let chunk, let enqueuedAt):
                totalBufferedBytes += chunk.count
                if let currentOldest = oldestEnqueuedAt {
                    if enqueuedAt < currentOldest {
                        oldestEnqueuedAt = enqueuedAt
                    }
                } else {
                    oldestEnqueuedAt = enqueuedAt
                }
            case .commit, .clear:
                break
            }
        }

        let bytesPerSecond = Double(max(1, configuration.sampleRate) * 2)
        let bufferedPcmMs = Double(totalBufferedBytes) / bytesPerSecond * 1000.0
        let oldestPcmAgeMs = oldestEnqueuedAt.map { max(0.0, (now - $0) * 1000.0) } ?? 0.0

        let activeVAD = Self.resolveVADTag(
            turnDetectionMode: configuration.turnDetectionMode,
            hasSpeechDetector: vad.speechDetector != nil,
            hasTurnPredictor: vad.predictor != nil
        )
        let roundTenths: (Double) -> Double = { ($0 * 10.0).rounded() / 10.0 }
        let snapshot = AzureTranscriptionHandshakeTelemetry(
            model: confirmedModel,
            vad: activeVAD,
            connectTrigger: connectTrigger,
            authMs: roundTenths(authMs),
            wsOpenMs: roundTenths(wsOpenMs),
            sessionUpdatedMs: roundTenths(sessionUpdatedMs),
            bufferedPcmMs: roundTenths(bufferedPcmMs),
            oldestPcmAgeMs: roundTenths(oldestPcmAgeMs),
            connectionGeneration: connectionGeneration
        )
        lastHandshakeTelemetrySnapshot = snapshot
        return snapshot
    }

    private func emitConnectedTelemetry(_ snapshot: AzureTranscriptionHandshakeTelemetry) {
        telemetry.logEvent("transcription.connected", fields: [
            "model": snapshot.model,
            "vad": snapshot.vad,
            "connect_trigger": snapshot.connectTrigger,
            "auth_ms": snapshot.authMs,
            "ws_open_ms": snapshot.wsOpenMs,
            "session_updated_ms": snapshot.sessionUpdatedMs,
            "buffered_pcm_ms": snapshot.bufferedPcmMs,
            "oldest_pcm_age_ms": snapshot.oldestPcmAgeMs,
            "connection_generation": snapshot.connectionGeneration
        ])
    }

    private func triggerDormantReconnectIfNeeded(reason: String = "dormant_wake") {
        guard !explicitlyDisconnected, handshakeState == .dormant, reconnectTask == nil else {
            return
        }
        wakingFromDormant = true
        handshakeState = .awaitingSessionCreated
        dormancyHandler?(false)
        reconnectCount += 1
        let wakeStart = nowProvider()
        handshakeAttemptEpoch &+= 1
        let wakeAttemptEpoch = handshakeAttemptEpoch
        pendingHandshakeTiming = PendingHandshakeTiming(
            attemptEpoch: wakeAttemptEpoch,
            connectTrigger: reason,
            connectStartedAt: wakeStart,
            authCompletedAt: nil,
            sessionCreatedAt: nil,
            authMs: nil
        )
        telemetry.logEvent("transcription.wake_reconnect", fields: [
            "attempt": reconnectCount,
            "reason": reason
        ])

        if outboundSenderOverride != nil {
            let gen = allocateConnectionGeneration()
            if let headersOverride {
                reconnectTask = Task { [weak self] in
                    guard let self else { return }
                    do {
                        _ = try await headersOverride()
                        await self.recordOverrideAuthCompleted(generation: gen, authStart: wakeStart)
                    } catch {
                        await self.handleDormantReconnectFailure(error, reason: reason)
                    }
                    await self.clearReconnectTaskIfFinished()
                }
            } else {
                pendingHandshakeTiming?.authCompletedAt = wakeStart
                pendingHandshakeTiming?.authMs = 0.0
            }
            return
        }

        reconnectTask = Task { [weak self] in
            await self?.runReconnectWithBackoff(
                reason: reason,
                immediateFirstAttempt: true,
                fallbackDisconnectReason: "Failed to reconnect transcription after dormant wake-up"
            )
        }
    }

    private func handleDormantReconnectFailure(_ error: Error, reason: String = "dormant_wake") {
        guard !explicitlyDisconnected else { return }
        wakingFromDormant = false
        if Self.isProactiveWakeReason(reason)
            && pendingActions.isEmpty
            && pendingCommitSlots.isEmpty
            && !vad.isSpeaking
            && !serverVADSpeechActive {
            enterDormantState(reason: "\(reason)_failed")
            return
        }
        teardownConnection(emitDisconnectedReason: error.localizedDescription, discardReason: .disconnected)
    }

    private func clearReconnectTaskIfFinished() {
        reconnectTask = nil
    }

    private func runReconnectWithBackoff(
        reason: String,
        immediateFirstAttempt: Bool,
        initialDelaySeconds: Double = 0.0,
        fallbackDisconnectReason: String
    ) async {
        defer { reconnectTask = nil }

        let delays: [Double]
        if initialDelaySeconds > 0 {
            delays = [initialDelaySeconds] + reconnectBackoffSeconds
        } else if immediateFirstAttempt {
            delays = [0.0] + reconnectBackoffSeconds
        } else {
            delays = reconnectBackoffSeconds
        }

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
            if initialDelaySeconds > 0 && index == 0 {
                lastStallRecoveryAt = nowProvider()
            }

            do {
                closeWebSocketOnly()
                try await openWebSocketConnection(trigger: reason)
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
        if (Self.isProactiveWakeReason(reason) || reason == "keepalive_ping_failed")
            && pendingActions.isEmpty
            && pendingCommitSlots.isEmpty
            && !vad.isSpeaking
            && !serverVADSpeechActive {
            enterDormantState(reason: "\(reason)_failed")
            return
        }
        teardownConnection(emitDisconnectedReason: lastError, discardReason: .disconnected)
    }

    private func handleReceiveLoopFailure(
        from ws: URLSessionWebSocketTask,
        connectionGeneration eventGeneration: UInt64,
        reason: String
    ) async {
        // Ignore stale EOF/close callbacks from an older socket after dormancy or reconnect.
        guard ws === self.task, activeConnectionGeneration == eventGeneration else { return }
        await handleTransportDrop(reason: reason)
    }

    private func handleTransportDrop(reason: String) async {
        // Suppress follow-up EOF/close errors after explicit disconnect or silent dormancy.
        guard !explicitlyDisconnected, handshakeState != .dormant else { return }
        guard reconnectTask == nil else { return }

        cancelIdleDormancyTimer()
        cancelKeepalivePingLoop()
        serverVADSpeechActive = false
        clearCommitTrackingState(reason: .disconnected)
        closeWebSocketOnly()
        handshakeState = .idle
        telemetry.logEvent("transcription.transient_drop", fields: [
            "reason": reason,
            "connection_generation": connectionGeneration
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
        cancelKeepalivePingLoop()
        activeConnectionGeneration = nil
        resetOutboundAudioByteCounter()
        resetTurnOperationGateForNewGeneration()
        receiveLoopTask?.cancel()
        receiveLoopTask = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
    }

    // MARK: - Private Pipeline Helpers

    /// Minimum PCM16 audio bytes required by Azure Voice Live Realtime for a valid non-empty
    /// `input_audio_buffer.commit` (`100 ms` at `configuration.sampleRate`, mono 16-bit PCM).
    private var minCommitAudioBytes: Int {
        max(1, (configuration.sampleRate * 2 * 100) / 1000)
    }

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

    private func enqueuePendingAudio(_ pcmData: Data, enqueuedAt: TimeInterval? = nil) {
        pendingActions.append(.audio(pcmData, enqueuedAt: enqueuedAt ?? nowProvider()))
        trimPendingAudioIfNeeded()
    }

    private func enqueuePendingRawAudio(_ pcmData: Data, enqueuedAt: TimeInterval? = nil) {
        pendingActions.append(.rawAudio(pcmData, enqueuedAt: enqueuedAt ?? nowProvider()))
        trimPendingAudioIfNeeded()
    }

    /// Invalidates an active continuation chain whose prefix segment was evicted/dropped so
    /// trailing continuation speech (e.g. "send the email" after evicted "don't") can never
    /// execute standalone without its leading prefix.
    private func invalidateActiveContinuationChainOnEviction(
        at chainIdx: Int,
        fallbackUID: String?
    ) -> String? {
        let removed = continuationChains.remove(at: chainIdx)
        for priorToken in removed.pendingSlotTokens {
            quarantinePendingCommitSlot(token: priorToken)
        }
        let resolvedUID = removed.telemetryUtteranceID ?? fallbackUID
        if activeTelemetryUtteranceID == removed.telemetryUtteranceID {
            activeShadow.reset()
            activeTelemetryUtteranceID = nil
        }
        if vad.isSpeaking {
            suppressedEvictedUtteranceActive = true
        }
        return resolvedUID
    }

    private func trimPendingAudioIfNeeded() {
        var audioCount = bufferedChunkCount()
        while audioCount > configuration.maxBufferedChunks {
            if let boundaryIdx = pendingActions.firstIndex(where: {
                switch $0 {
                case .clear, .commit: return true
                case .audio, .rawAudio: return false
                }
            }) {
                switch pendingActions[boundaryIdx] {
                case .clear:
                    var droppedChunks = 0
                    for idx in 0..<boundaryIdx {
                        switch pendingActions[idx] {
                        case .audio, .rawAudio: droppedChunks += 1
                        case .commit, .clear: break
                        }
                    }
                    pendingActions.removeSubrange(0...boundaryIdx)
                    audioCount -= droppedChunks

                case .commit(_, _, let uid, let commitReason, let preallocatedToken, _, _):
                    var evictEndIndex = boundaryIdx
                    var evictedUID: String? = uid
                    var invalidatedActiveChain = false

                    if let token = preallocatedToken,
                       let chainIdx = continuationChains.firstIndex(where: { $0.contains(slotToken: token) }) {
                        if continuationChains[chainIdx].isActiveCapture {
                            // Evicting an earlier segment of an active continuation chain invalidates
                            // the ENTIRE logical utterance (prefix + buffered continuation chunks +
                            // any remaining spoken tail until VAD detects silence).
                            evictedUID = invalidateActiveContinuationChainOnEviction(at: chainIdx, fallbackUID: uid)
                            evictEndIndex = pendingActions.count - 1
                            invalidatedActiveChain = true
                        } else {
                            let removed = continuationChains.remove(at: chainIdx)
                            let chainTokens = Set(removed.pendingSlotTokens)
                            if !chainTokens.isEmpty,
                               let lastChainCommitIdx = pendingActions.lastIndex(where: { action in
                                   if case .commit(_, _, _, _, let pendingToken, _, _) = action,
                                      let pendingToken {
                                       return chainTokens.contains(pendingToken)
                                   }
                                   return false
                               }),
                               lastChainCommitIdx > evictEndIndex {
                                evictEndIndex = lastChainCommitIdx
                            }
                            for priorToken in removed.pendingSlotTokens {
                                quarantinePendingCommitSlot(token: priorToken)
                            }
                            evictedUID = removed.telemetryUtteranceID ?? uid
                        }
                    }

                    var droppedChunks = 0
                    var droppedBytes = 0
                    for idx in 0...evictEndIndex {
                        switch pendingActions[idx] {
                        case .audio(let chunk, _), .rawAudio(let chunk, _):
                            droppedChunks += 1
                            droppedBytes += chunk.count
                        case .commit, .clear:
                            break
                        }
                    }
                    pendingActions.removeSubrange(0...evictEndIndex)
                    audioCount -= droppedChunks

                    var evictFields: [String: Any] = [
                        "dropped_chunks": droppedChunks,
                        "dropped_bytes": droppedBytes,
                        "remaining_chunks": audioCount,
                        "max_buffered_chunks": configuration.maxBufferedChunks,
                        "invalidated_active_chain": invalidatedActiveChain
                    ]
                    if let resolvedUID = evictedUID ?? uid, !resolvedUID.isEmpty {
                        evictFields["utterance_id"] = resolvedUID
                    }
                    if let commitReason, !commitReason.isEmpty {
                        evictFields["commit_reason"] = commitReason
                    }
                    telemetry.logEvent("voice.asr_pending_utterance_evicted", fields: evictFields)

                    if let evictedUID {
                        notifySpeechDiscarded(evictedUID, reason: .disconnected)
                    }

                case .audio, .rawAudio:
                    break
                }
            } else if let oldestAudioIndex = pendingActions.firstIndex(where: {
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

    private func cleanupDroppedEmptyPendingCommit(
        preallocatedToken: UUID?,
        telemetryUtteranceID: String?
    ) {
        if let token = preallocatedToken,
           let chainIdx = continuationChains.firstIndex(where: { $0.contains(slotToken: token) }) {
            if continuationChains[chainIdx].isActiveCapture {
                let evictedUID = invalidateActiveContinuationChainOnEviction(
                    at: chainIdx,
                    fallbackUID: telemetryUtteranceID
                )
                pendingActions.removeAll()
                notifySpeechDiscarded(evictedUID, reason: .disconnected)
                return
            }

            let segIdx = continuationChains[chainIdx].segments.firstIndex(where: { $0.slotToken == token })
            let isTrailingSegment = (segIdx == continuationChains[chainIdx].segments.count - 1)
            if !isTrailingSegment && continuationChains[chainIdx].segments.count > 1 {
                // Dropping a non-trailing prefix segment of a multi-segment chain invalidates the
                // entire logical utterance so trailing segments cannot execute without their prefix.
                let removed = continuationChains.remove(at: chainIdx)
                let remainingTokens = Set(removed.pendingSlotTokens)
                if !remainingTokens.isEmpty,
                   let lastIdx = pendingActions.lastIndex(where: { action in
                       if case .commit(_, _, _, _, let pendingToken?, _, _) = action {
                           return remainingTokens.contains(pendingToken)
                       }
                       return false
                   }) {
                    pendingActions.removeSubrange(0...lastIdx)
                }
                for priorToken in removed.pendingSlotTokens {
                    quarantinePendingCommitSlot(token: priorToken)
                }
                notifySpeechDiscarded(removed.telemetryUtteranceID ?? telemetryUtteranceID, reason: .disconnected)
                return
            }

            continuationChains[chainIdx].segments.removeAll { $0.slotToken == token }
            if continuationChains[chainIdx].segments.isEmpty {
                let removed = continuationChains.remove(at: chainIdx)
                notifySpeechDiscarded(removed.telemetryUtteranceID ?? telemetryUtteranceID, reason: .disconnected)
            } else if continuationChains[chainIdx].speechStoppedEmitted && continuationChains[chainIdx].allSegmentsResolved {
                let completed = continuationChains.remove(at: chainIdx)
                emitTerminalOutcome(for: completed)
            }
            return
        }
        notifySpeechDiscarded(telemetryUtteranceID, reason: .disconnected)
    }

    private func handleFailedPendingClear(reason: String) async {
        // If any remaining queued actions belong to a continuation chain that `handleTransportDrop`
        // will clear, discard pending actions cleanly first; otherwise preserve standalone queued
        // utterances so they flush onto the clean reconnected WebSocket generation.
        let queuedChainTokens = Set(continuationChains.flatMap(\.pendingSlotTokens))
        let hasQueuedChainCommit = !queuedChainTokens.isEmpty && pendingActions.contains { action in
            if case .commit(_, _, _, _, let token?, _, _) = action {
                return queuedChainTokens.contains(token)
            }
            return false
        }
        if hasQueuedChainCommit {
            discardPendingActions(reason: .disconnected)
        }
        reconnectTask?.cancel()
        reconnectTask = nil
        await handleTransportDrop(reason: reason)
    }

    private func flushPendingActions() async {
        guard !pendingActions.isEmpty, !isFlushingPending else { return }
        let sendGen = beginInFlightOutboundVADSend()
        defer { endInFlightOutboundVADSend(generation: sendGen) }
        isFlushingPending = true
        defer { isFlushingPending = false }

        while handshakeState == .ready && !pendingActions.isEmpty {
            let next = pendingActions.removeFirst()
            switch next {
            case .audio(let chunk, _):
                await processReadyAudioChunkUnlocked(chunk)
            case .rawAudio(let chunk, _):
                await sendAudioAppend(chunk)
            case .commit(
                let queuedMetrics,
                let queuedSnapshot,
                let queuedTelemetryUID,
                let queuedCommitReason,
                let preallocatedToken,
                let preallocatedUtteranceID,
                let isTentative
            ):
                let now = nowProvider()
                let resolvedCommitUID = queuedTelemetryUID ?? activeTelemetryUtteranceID
                if queuedTelemetryUID == nil {
                    activeTelemetryUtteranceID = nil
                }
                if outboundAudioBytesSinceLastReset < minCommitAudioBytes {
                    let bufferedBytes = outboundAudioBytesSinceLastReset
                    var dropFields: [String: Any] = [
                        "buffered_bytes": bufferedBytes,
                        "min_commit_bytes": minCommitAudioBytes
                    ]
                    if let resolvedCommitUID, !resolvedCommitUID.isEmpty {
                        dropFields["utterance_id"] = resolvedCommitUID
                    }
                    if let queuedCommitReason, !queuedCommitReason.isEmpty {
                        dropFields["commit_reason"] = queuedCommitReason
                    }
                    telemetry.logEvent("voice.asr_pending_commit_dropped_empty", fields: dropFields)
                    if queuedMetrics == nil && !isTentative && configuration.turnDetectionMode == .clientEnergyVAD && vad.isSpeaking {
                        vad.reset()
                        activeShadow.reset()
                    }
                    cleanupDroppedEmptyPendingCommit(
                        preallocatedToken: preallocatedToken,
                        telemetryUtteranceID: resolvedCommitUID
                    )
                    if bufferedBytes > 0 {
                        do {
                            try await sendJSON(["type": "input_audio_buffer.clear"])
                        } catch {
                            await handleFailedPendingClear(reason: "residual_clear_failed")
                            break
                        }
                    }
                    continue
                }
                var metricsToSend = queuedMetrics
                var snapshotToSend = queuedSnapshot
                var stopLatencyToEmit: Double? = nil
                if queuedMetrics == nil && !isTentative && configuration.turnDetectionMode == .clientEnergyVAD && vad.isSpeaking {
                    stopLatencyToEmit = vad.trailingSilenceMs
                    metricsToSend = vad.currentUtteranceMetrics
                    activeShadow.checkPartialStability(now: now, trailingSilenceMs: vad.trailingSilenceMs)
                    snapshotToSend = activeShadow.makePreCommitSnapshotAndReset()
                    if let shadowTelemetry = vad.takeShadowTelemetry(didResume: false) {
                        logSmartTurnShadowTelemetry(
                            shadowTelemetry,
                            outcome: "manual_commit",
                            telemetryUtteranceID: resolvedCommitUID
                        )
                    }
                    vad.reset()
                } else if snapshotToSend == nil {
                    activeShadow.checkPartialStability(now: now, trailingSilenceMs: activeShadow.wallSilenceMs(at: now))
                    snapshotToSend = activeShadow.makePreCommitSnapshotAndReset()
                }
                do {
                    try await sendCommit(
                        metrics: metricsToSend,
                        preCommitSnapshot: snapshotToSend,
                        telemetryUtteranceID: resolvedCommitUID,
                        commitReason: queuedCommitReason ?? "queued",
                        preallocatedToken: preallocatedToken,
                        preallocatedUtteranceID: preallocatedUtteranceID,
                        storeStoppedItemID: !isTentative
                    )
                    if let measuredMs = stopLatencyToEmit {
                        notifySpeechStopped(
                            endpointLatencyMs: measuredMs,
                            metrics: metricsToSend,
                            stoppedPartial: snapshotToSend?.stoppedLatestPartial,
                            telemetryUtteranceID: resolvedCommitUID
                        )
                    }
                } catch {
                    // Rollback & single terminal `.commitFailed` already handled inside `sendCommit`.
                }
            case .clear:
                let hadUnflushedAudio = outboundAudioBytesSinceLastReset > 0
                do {
                    try await sendJSON(["type": "input_audio_buffer.clear"])
                } catch {
                    if hadUnflushedAudio {
                        await handleFailedPendingClear(reason: "pending_clear_failed")
                        break
                    }
                }
            }
        }
    }

    private func processReadyAudioChunkUnlocked(_ pcmData: Data) async {
        let now = nowProvider()
        switch configuration.turnDetectionMode {
        case .clientEnergyVAD:
            if suppressedEvictedUtteranceActive {
                let decision = vad.process(pcmData)
                if decision.didEndSpeech || !vad.isSpeaking {
                    suppressedEvictedUtteranceActive = false
                }
                if !vad.isSpeaking && idleDormancyTask == nil {
                    scheduleIdleDormancyTimerIfNeeded()
                }
                return
            }
            let sendGen = beginInFlightOutboundVADSend()
            defer { endInFlightOutboundVADSend(generation: sendGen) }
            let startClearEpoch = audioBufferClearEpoch
            let startConnectionGen = connectionGeneration

            let decision = vad.process(pcmData)
            updateShadowStateForClientVADDecision(decision, at: now, notifyStablePartial: true)
            let preCommitSnapshot: PartialASRShadowSnapshot?
            let shadowItemID: String?
            if decision.shouldTentativeCommit || (decision.shouldCommit && !decision.didPromoteTentativeCommit) {
                shadowItemID = activeShadow.latestItemID
                preCommitSnapshot = activeShadow.makePreCommitSnapshotAndReset()
            } else {
                shadowItemID = nil
                preCommitSnapshot = nil
            }
            if decision.didStartSpeech {
                activeTelemetryUtteranceID = telemetry.allocateVoiceUtteranceID()
            }
            let currentTelemetryUID = activeTelemetryUtteranceID
            let hasActiveChain = activeContinuationChainIndex() != nil
            // Freeze and release activeTelemetryUtteranceID BEFORE any `await` suspension point
            // so a reentrant next utterance starting mid-send never collides with or gets wiped by this turn.
            if decision.shouldCommit || decision.shouldClearBuffer || decision.didEndSpeech {
                activeTelemetryUtteranceID = nil
            }
            if let probe = decision.smartTurnProbe {
                logSmartTurnProbe(probe, telemetryUtteranceID: currentTelemetryUID)
            }
            if let shadowTelemetry = decision.smartTurnShadowTelemetry {
                logSmartTurnShadowTelemetry(
                    shadowTelemetry,
                    outcome: shadowTelemetry.didResumeAfterShadow
                        ? "resumed"
                        : (decision.smartTurnProbe?.decision ?? (decision.shouldCommit ? "commit" : "ended")),
                    telemetryUtteranceID: currentTelemetryUID
                )
            }
            if decision.didStartSpeech || vad.isSpeaking {
                cancelIdleDormancyTimer()
            }
            if decision.didStartSpeech {
                emitEvent(.speechStarted, telemetryUtteranceID: currentTelemetryUID)
            }
            if decision.didContinueAfterTentativeCommit {
                markActiveChainContinued(pauseMs: decision.tentativeResumePauseMs, at: now)
            }
            // activeTelemetryUtteranceID was already cleared above before any `await` suspension.
            if decision.shouldClearBuffer && !hasActiveChain {
                activeShadow.reset()
                notifySpeechDiscarded(currentTelemetryUID, reason: Self.localVADDiscardReason(for: decision))
            }
            // Synchronously pre-register a tentative segment BEFORE awaiting `sendAudioAppend` so the
            // chain ledger owns its slot token across any actor suspension point. Guarantee via `defer`
            // that any early exit before `sendCommit` resolves that token rather than leaving a stuck
            // uncommitted `.pending` segment with no real commit slot or deadline.
            var preallocatedTentative: (chainID: UUID, token: UUID, utteranceID: String)? = nil
            var handedPreallocatedTentativeToCommit = false
            defer {
                if !handedPreallocatedTentativeToCommit, let tentative = preallocatedTentative {
                    _ = resolveContinuationSegment(
                        slotToken: tentative.token,
                        with: .failed(
                            code: "commit_aborted",
                            message: "Tentative commit aborted before transmission",
                            itemID: nil
                        )
                    )
                }
            }
            if decision.shouldTentativeCommit {
                let token = UUID()
                let utteranceID = allocateUtteranceID(preferredServerItemID: shadowItemID)
                let chainID = recordTentativeSegmentInActiveChain(
                    slotToken: token,
                    utteranceID: utteranceID,
                    telemetryUtteranceID: currentTelemetryUID,
                    metrics: decision.utteranceMetrics,
                    preCommitSnapshot: preCommitSnapshot,
                    committedAt: now,
                    decision: decision
                )
                preallocatedTentative = (chainID, token, utteranceID)
            }
            for chunk in decision.chunksToSend {
                guard audioBufferClearEpoch == startClearEpoch, connectionGeneration == startConnectionGen else {
                    return
                }
                await sendAudioAppend(chunk)
            }
            guard audioBufferClearEpoch == startClearEpoch, connectionGeneration == startConnectionGen else {
                return
            }
            if let tentative = preallocatedTentative {
                guard handshakeState == .ready,
                      continuationChains.contains(where: {
                          $0.id == tentative.chainID && $0.contains(slotToken: tentative.token)
                      }) else {
                    return
                }
                handedPreallocatedTentativeToCommit = true
                do {
                    _ = try await sendCommit(
                        metrics: decision.utteranceMetrics,
                        preCommitSnapshot: preCommitSnapshot,
                        preferredItemID: shadowItemID,
                        telemetryUtteranceID: currentTelemetryUID,
                        commitReason: "tentative_\(vad.configuration.smartTurnTentativeCommitMs)ms",
                        preallocatedToken: tentative.token,
                        preallocatedUtteranceID: tentative.utteranceID,
                        storeStoppedItemID: false
                    )
                } catch {
                    // Rollback & single terminal `.commitFailed` already handled inside `sendCommit`.
                    resetIdleDormancyTimer()
                }
            } else if decision.shouldCommit {
                if decision.didPromoteTentativeCommit, let activeIdx = activeContinuationChainIndex() {
                    activeShadow.reset()
                    promoteChain(
                        at: activeIdx,
                        endpointLatencyMs: decision.endpointLatencyMs,
                        fallbackMetrics: decision.utteranceMetrics,
                        smartTurnProbe: decision.smartTurnProbe,
                        promotionReason: resolvePromotionReason(for: decision),
                        now: now
                    )
                    resetIdleDormancyTimer()
                } else if let activeIdx = activeContinuationChainIndex() {
                    do {
                        try await commitFinalSegmentIntoActiveChain(
                            at: activeIdx,
                            metrics: decision.utteranceMetrics,
                            preCommitSnapshot: preCommitSnapshot,
                            preferredItemID: shadowItemID,
                            telemetryUtteranceID: currentTelemetryUID,
                            commitReason: resolveCommitReason(for: decision),
                            endpointLatencyMs: decision.endpointLatencyMs,
                            smartTurnProbe: decision.smartTurnProbe
                        )
                    } catch {
                        // Rollback already handled inside `sendCommit`.
                    }
                    resetIdleDormancyTimer()
                } else {
                    do {
                        let utteranceID = try await sendCommit(
                            metrics: decision.utteranceMetrics,
                            preCommitSnapshot: preCommitSnapshot,
                            preferredItemID: shadowItemID,
                            telemetryUtteranceID: currentTelemetryUID,
                            commitReason: resolveCommitReason(for: decision)
                        )
                        notifySpeechStopped(
                            endpointLatencyMs: decision.endpointLatencyMs,
                            metrics: decision.utteranceMetrics,
                            smartTurnProbe: decision.smartTurnProbe,
                            utteranceID: utteranceID,
                            stoppedPartial: preCommitSnapshot?.stoppedLatestPartial,
                            telemetryUtteranceID: currentTelemetryUID
                        )
                    } catch {
                        // Commit failed to transmit; FIFO slot rolled back and no orphan `.speechStopped` emitted.
                    }
                    resetIdleDormancyTimer()
                }
            } else if decision.shouldClearBuffer {
                if let activeIdx = activeContinuationChainIndex() {
                    logDiscardedUtterance(decision, reason: "continuation_noise_cleared")
                    try? await promoteActiveChainAfterNoiseClear(
                        at: activeIdx,
                        decision: decision,
                        now: now,
                        ready: true,
                        propagateClearError: false
                    )
                    resetIdleDormancyTimer()
                } else {
                    // Short noise (< minSpeechMs) or far-field speech (< minUtterancePeakRMS):
                    // clear server buffer and emit `.speechDiscarded` (already sent above) without `.speechStopped`.
                    logDiscardedUtterance(decision, reason: "ready")
                    try? await sendJSON(["type": "input_audio_buffer.clear"])
                    resetIdleDormancyTimer()
                }
            } else if !vad.isSpeaking && idleDormancyTask == nil {
                scheduleIdleDormancyTimerIfNeeded()
            }

        case .serverVAD:
            let standbySpeech = vad.observeStandbyFrame(pcmData)
            if standbySpeech {
                activeShadow.recordVoicedFrame(at: now)
                resetIdleDormancyTimer()
            } else {
                if serverVADSpeechActive {
                    if let stableText = activeShadow.checkPartialStability(
                        now: now,
                        trailingSilenceMs: activeShadow.wallSilenceMs(at: now)
                    ) {
                        emitStablePartialIfQualified(stableText, itemID: activeShadow.latestItemID)
                    }
                } else if idleDormancyTask == nil {
                    scheduleIdleDormancyTimerIfNeeded()
                }
            }
            await sendAudioAppend(pcmData)

        case .manualCommit:
            if HybridVoiceActivityDetector.computeEnergy(pcm16Data: pcmData).rms >= vad.configuration.effectiveStartRMS {
                activeShadow.recordVoicedFrame(at: now)
            } else if activeShadow.lastVoicedFrameAt != nil {
                if let stableText = activeShadow.checkPartialStability(
                    now: now,
                    trailingSilenceMs: activeShadow.wallSilenceMs(at: now)
                ) {
                    emitStablePartialIfQualified(stableText, itemID: activeShadow.latestItemID)
                }
            }
            cancelIdleDormancyTimer()
            await sendAudioAppend(pcmData)
        }
    }

    private var currentPartialMetrics: SpeechUtteranceMetrics? {
        guard activeTelemetryUtteranceID != nil, configuration.turnDetectionMode == .clientEnergyVAD else { return nil }
        return vad.currentUtteranceMetrics
    }

    private func emitStablePartialIfQualified(_ text: String, itemID: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if configuration.turnDetectionMode == .clientEnergyVAD {
            guard let metrics = vad.currentUtteranceMetrics else { return }
            let minSpeechMs = Double(vad.configuration.minSpeechMs)
            guard metrics.speechDurationMs + 1e-6 >= minSpeechMs else { return }
            let minPeakRMS = vad.configuration.minUtterancePeakRMS
            if minPeakRMS > 0.0 && metrics.peakRMS < minPeakRMS {
                return
            }
            emitEvent(
                .stablePartial(trimmed, itemID: itemID, metrics: metrics),
                telemetryUtteranceID: activeTelemetryUtteranceID
            )
        } else {
            emitEvent(
                .stablePartial(trimmed, itemID: itemID, metrics: nil),
                telemetryUtteranceID: activeTelemetryUtteranceID
            )
        }
    }

    private var isShadowTrackingActive: Bool {
        vad.isSpeaking || serverVADSpeechActive || configuration.turnDetectionMode == .manualCommit
    }

    private func currentTrailingSilenceMsForShadow(at now: TimeInterval) -> Double {
        if configuration.turnDetectionMode == .clientEnergyVAD && vad.isSpeaking {
            return vad.trailingSilenceMs
        }
        return activeShadow.wallSilenceMs(at: now)
    }

    private func updateShadowStateForClientVADDecision(
        _ decision: HybridVoiceActivityDetector.Decision,
        at now: TimeInterval,
        notifyStablePartial: Bool = false
    ) {
        if decision.didStartSpeech || decision.didContinueAfterTentativeCommit {
            activeShadow.reset()
            activeShadow.recordVoicedFrame(at: now)
        } else if decision.isSpeechFrame && vad.isSpeaking {
            activeShadow.recordVoicedFrame(at: now)
        } else if !decision.isSpeechFrame && (vad.isSpeaking || decision.didEndSpeech) {
            let trailingSilenceMs = vad.isSpeaking
                ? vad.trailingSilenceMs
                : (decision.smartTurnProbe?.trailingSilenceMs ?? decision.endpointLatencyMs ?? activeShadow.wallSilenceMs(at: now))
            if let stableText = activeShadow.checkPartialStability(now: now, trailingSilenceMs: trailingSilenceMs),
               notifyStablePartial,
               vad.isSpeaking,
               !decision.shouldTentativeCommit,
               !decision.shouldCommit,
               !decision.shouldClearBuffer {
                emitStablePartialIfQualified(stableText, itemID: activeShadow.latestItemID)
            }
        }
    }

    private func resolveCommitReason(for decision: HybridVoiceActivityDetector.Decision) -> String {
        if let probe = decision.smartTurnProbe {
            return probe.decision
        }
        if let metrics = decision.utteranceMetrics,
           (decision.endpointLatencyMs ?? 0.0) <= 1e-6,
           metrics.speechDurationMs + 250.0 >= vad.configuration.maxTurnSeconds * 1000.0 {
            return "max_duration"
        }
        return "silence"
    }

    private func registerPendingCommitSlot(
        token: UUID,
        context: CommittedTurnContext,
        preboundItemID: String? = nil,
        commitAt: TimeInterval,
        commitReason: String? = nil
    ) {
        let normalizedPrebound = (preboundItemID?.isEmpty == false) ? preboundItemID : nil
        let deadlineSeconds = configuration.effectiveCommitFinalTimeoutSeconds(config: config)
        let commitGen = connectionGeneration
        let commit = PendingASRCommit(
            utteranceID: context.utteranceID,
            telemetryUtteranceID: context.telemetryUtteranceID,
            itemID: normalizedPrebound,
            commitMonotonicTime: commitAt,
            connectionGeneration: commitGen,
            deadlineSeconds: deadlineSeconds,
            commitReason: commitReason
        )
        var deadlineTask: Task<Void, Never>? = nil
        if deadlineSeconds > 0 {
            let timeoutNanos = UInt64(max(1.0, (deadlineSeconds * 1_000_000_000.0).rounded()))
            deadlineTask = Task { [weak self] in
                do {
                    try await Task.sleep(nanoseconds: timeoutNanos)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                await self?.handlePendingCommitDeadlineExpired(token: token, connectionGeneration: commitGen)
            }
        }
        nextCommitSequence &+= 1
        let commitSequence = nextCommitSequence
        pendingCommitSlots.append(
            PendingCommitSlot(
                token: token,
                commitSequence: commitSequence,
                commit: commit,
                context: context,
                deadlineTask: deadlineTask
            )
        )
        if let normalizedPrebound {
            utteranceAliasMap.store(serverItemID: normalizedPrebound, utteranceID: context.utteranceID)
        }
        while pendingCommitSlots.count > Self.maxTrackedCommittedItemIDs {
            let evicted = pendingCommitSlots.removeFirst()
            evicted.deadlineTask?.cancel()
        }
    }

    private func removePendingCommitSlot(token: UUID, expectedGeneration: UInt64? = nil) -> PendingCommitSlot? {
        guard let idx = pendingCommitSlots.firstIndex(where: { slot in
            slot.token == token
                && (expectedGeneration == nil || slot.commit.connectionGeneration == expectedGeneration)
        }) else {
            return nil
        }
        let slot = pendingCommitSlots.remove(at: idx)
        slot.deadlineTask?.cancel()
        return slot
    }

    private func removePendingCommitSlot(
        matchingItemID itemID: String,
        fallbackUnboundOldest: Bool,
        maxFallbackSequenceExclusive: UInt64? = nil
    ) -> PendingCommitSlot? {
        if let exactIdx = pendingCommitSlots.firstIndex(where: {
            $0.boundItemID == itemID || $0.commit.utteranceID == itemID
        }) {
            let slot = pendingCommitSlots.remove(at: exactIdx)
            slot.deadlineTask?.cancel()
            return slot
        }
        if fallbackUnboundOldest {
            return removeOldestPendingCommitSlot(
                unboundOnly: true,
                maxSequenceExclusive: maxFallbackSequenceExclusive
            )
        }
        return nil
    }

    private func removeOldestPendingCommitSlot(
        unboundOnly: Bool,
        maxSequenceExclusive: UInt64? = nil
    ) -> PendingCommitSlot? {
        let idx: Int?
        if unboundOnly {
            idx = pendingCommitSlots.firstIndex(where: { $0.boundItemID == nil })
        } else {
            idx = pendingCommitSlots.isEmpty ? nil : 0
        }
        guard let idx else { return nil }
        if let cap = maxSequenceExclusive, pendingCommitSlots[idx].commitSequence >= cap {
            return nil
        }
        let slot = pendingCommitSlots.remove(at: idx)
        slot.deadlineTask?.cancel()
        return slot
    }

    private func recordTimedOutItemID(_ itemID: String) {
        guard !itemID.isEmpty else { return }
        if timedOutItemIDs.insert(itemID).inserted {
            timedOutItemIDOrder.append(itemID)
            while timedOutItemIDOrder.count > Self.maxTrackedCommittedItemIDs {
                let evicted = timedOutItemIDOrder.removeFirst()
                timedOutItemIDs.remove(evicted)
            }
        }
    }

    private func recordTimedOutCommit(_ record: TimedOutCommitRecord) {
        timedOutCommitRecords.append(record)
        while timedOutCommitRecords.count > Self.maxTrackedCommittedItemIDs {
            timedOutCommitRecords.removeFirst()
        }
        if let itemID = record.boundItemID, !itemID.isEmpty {
            recordTimedOutItemID(itemID)
        }
    }

    private func consumeTimedOutRecordIfMatching(explicitItemID: String?) -> TimedOutCommitRecord? {
        if let itemID = explicitItemID, !itemID.isEmpty {
            if let idx = timedOutCommitRecords.firstIndex(where: {
                $0.boundItemID == itemID || $0.utteranceID == itemID
            }) {
                return timedOutCommitRecords.remove(at: idx)
            }
            return nil
        }
        if let idx = timedOutCommitRecords.firstIndex(where: {
            $0.connectionGeneration == self.connectionGeneration && $0.boundItemID == nil
        }) {
            let candidate = timedOutCommitRecords[idx]
            if let oldestActive = pendingCommitSlots.first,
               candidate.commitMonotonicTime > oldestActive.commit.commitMonotonicTime {
                return nil
            }
            return timedOutCommitRecords.remove(at: idx)
        }
        return nil
    }

    private func dropStaleCompletedIfTimedOut(
        explicitItemID: String?,
        rawTranscript: String,
        completedAt: TimeInterval
    ) -> Bool {
        if let record = consumeTimedOutRecordIfMatching(explicitItemID: explicitItemID) {
            if let itemID = explicitItemID, !itemID.isEmpty {
                removeCommittedItemID(itemID)
                recordFinishedItemID(itemID)
                recordTimedOutItemID(itemID)
            }
            let elapsedMs = max(0.0, (completedAt - record.commitMonotonicTime) * 1000.0)
            let lateAfterTimeoutMs = max(0.0, (completedAt - record.timedOutAt) * 1000.0)
            var fields: [String: Any] = [
                "reason": "timed_out_utterance",
                "utterance_id": record.telemetryUtteranceID ?? record.utteranceID,
                "commit_utterance_id": record.utteranceID,
                "connection_generation": record.connectionGeneration,
                "elapsed_ms": (elapsedMs * 10.0).rounded() / 10.0,
                "late_after_timeout_ms": (lateAfterTimeoutMs * 10.0).rounded() / 10.0,
                "raw_length": rawTranscript.count
            ]
            if let itemID = explicitItemID ?? record.boundItemID, !itemID.isEmpty {
                fields["item_id"] = itemID
            }
            telemetry.logEvent("voice.asr_stale_final_dropped", fields: fields)
            return true
        }
        if let itemID = explicitItemID, !itemID.isEmpty, timedOutItemIDs.contains(itemID) {
            removeCommittedItemID(itemID)
            recordFinishedItemID(itemID)
            telemetry.logEvent("voice.asr_stale_final_dropped", fields: [
                "reason": "timed_out_utterance",
                "utterance_id": itemID,
                "item_id": itemID,
                "connection_generation": connectionGeneration,
                "raw_length": rawTranscript.count
            ])
            return true
        }
        return false
    }

    private func handlePendingCommitDeadlineExpired(
        token: UUID,
        connectionGeneration commitGeneration: UInt64
    ) {
        let isLiveGeneration = (activeConnectionGeneration == commitGeneration)
            || (activeConnectionGeneration == nil && commitGeneration == 0 && connectionGeneration == 0)
        guard !explicitlyDisconnected, isLiveGeneration else { return }
        guard let slot = removePendingCommitSlot(token: token, expectedGeneration: commitGeneration) else { return }

        let now = nowProvider()
        if let boundItemID = slot.boundItemID, !boundItemID.isEmpty {
            removeCommittedItemID(boundItemID)
            recordFinishedItemID(boundItemID)
        }
        recordTimedOutCommit(
            TimedOutCommitRecord(
                token: slot.token,
                utteranceID: slot.commit.utteranceID,
                telemetryUtteranceID: slot.commit.telemetryUtteranceID,
                boundItemID: slot.boundItemID,
                commitMonotonicTime: slot.commit.commitMonotonicTime,
                connectionGeneration: slot.commit.connectionGeneration,
                timedOutAt: now
            )
        )
        consecutiveCommitTimeouts += 1

        let elapsedMs = max(0.0, (now - slot.commit.commitMonotonicTime) * 1000.0)
        var fields: [String: Any] = [
            "utterance_id": slot.commit.telemetryUtteranceID ?? slot.commit.utteranceID,
            "commit_utterance_id": slot.commit.utteranceID,
            "elapsed_ms": (elapsedMs * 10.0).rounded() / 10.0,
            "deadline_ms": (slot.commit.deadlineSeconds * 1000.0 * 10.0).rounded() / 10.0,
            "connection_generation": slot.commit.connectionGeneration,
            "pending_count": pendingCommitSlots.count,
            "consecutive_timeouts": consecutiveCommitTimeouts
        ]
        if let boundItemID = slot.boundItemID, !boundItemID.isEmpty {
            fields["item_id"] = boundItemID
        }
        if let commitReason = slot.commit.commitReason, !commitReason.isEmpty {
            fields["commit_reason"] = commitReason
        }
        telemetry.logEvent("voice.asr_final_timeout", fields: fields)

        let handledByChain = resolveContinuationSegment(
            slotToken: slot.token,
            with: .timedOut(
                utteranceID: slot.commit.utteranceID,
                itemID: slot.boundItemID,
                connectionGeneration: slot.commit.connectionGeneration,
                elapsedMs: elapsedMs
            )
        )
        if !handledByChain {
            emitEvent(
                .commitTimedOut(
                    utteranceID: slot.commit.utteranceID,
                    itemID: slot.boundItemID,
                    connectionGeneration: slot.commit.connectionGeneration,
                    elapsedMs: elapsedMs
                ),
                telemetryUtteranceID: slot.commit.telemetryUtteranceID
            )
        }

        let wasUnacknowledged = (slot.boundItemID == nil)
        if wasUnacknowledged {
            // Server never echoed `input_audio_buffer.committed` within the deadline, making WS FIFO
            // correlation ambiguous for any subsequent commit on this generation: always isolate
            // immediately even during reconnect cooldown (throttle only the WebSocket reconnect).
            triggerStallRecoveryReconnect(
                reason: "asr_commit_unacknowledged_timeout",
                at: now,
                mandatoryGenerationIsolation: true
            )
        } else if configuration.stallRecoveryTimeoutThreshold > 0,
                  consecutiveCommitTimeouts >= configuration.stallRecoveryTimeoutThreshold {
            triggerStallRecoveryReconnect(reason: "asr_commit_backlog_stall", at: now)
        }
    }

    private func triggerStallRecoveryReconnect(
        reason: String,
        at now: TimeInterval,
        mandatoryGenerationIsolation: Bool = false
    ) {
        guard !explicitlyDisconnected,
              reconnectTask == nil,
              handshakeState == .ready else {
            return
        }
        let remainingCooldown: Double
        if let lastRecovery = lastStallRecoveryAt,
           configuration.stallRecoveryCooldownSeconds > 0 {
            remainingCooldown = max(0.0, configuration.stallRecoveryCooldownSeconds - (now - lastRecovery))
        } else {
            remainingCooldown = 0.0
        }
        if !mandatoryGenerationIsolation && remainingCooldown > 0 {
            return
        }

        let previousGen = connectionGeneration
        let remainingPending = pendingCommitSlots.filter { $0.commit.connectionGeneration == previousGen }.count
        let timeoutsBeforeRecovery = consecutiveCommitTimeouts

        cancelIdleDormancyTimer()
        serverVADSpeechActive = false
        closeWebSocketOnly()
        cancelAndClearActivePendingCommits(forGeneration: previousGen, at: now)
        activeShadow.reset()
        consecutiveCommitTimeouts = 0
        handshakeState = .awaitingSessionCreated

        if remainingCooldown > 0 {
            // Generation is already isolated (`activeConnectionGeneration == nil` rejects all stale
            // frames from `previousGen`); throttle only the follow-up WebSocket reconnect.
            telemetry.logEvent("voice.asr_stall_recovery_triggered", fields: [
                "reason": reason,
                "previous_connection_generation": previousGen,
                "connection_generation": previousGen &+ 1,
                "consecutive_timeouts": timeoutsBeforeRecovery,
                "pending_count": remainingPending,
                "throttled_by_cooldown": true,
                "cooldown_remaining_s": (remainingCooldown * 100.0).rounded() / 100.0
            ])
            reconnectTask = Task { [weak self] in
                await self?.runReconnectWithBackoff(
                    reason: reason,
                    immediateFirstAttempt: false,
                    initialDelaySeconds: remainingCooldown,
                    fallbackDisconnectReason: "Failed to recover transcription connection after ASR commit stall"
                )
            }
            return
        }

        lastStallRecoveryAt = now
        reconnectCount += 1

        let nextGen: UInt64
        if outboundSenderOverride != nil {
            nextGen = allocateConnectionGeneration()
        } else {
            // Live WebSocket: `openWebSocketConnection()` inside `runReconnectWithBackoff` allocates
            // the single next `connectionGeneration` (`previousGen + 1`) while `activeConnectionGeneration == nil`
            // immediately blocks any late frames from `previousGen`.
            nextGen = previousGen &+ 1
        }

        telemetry.logEvent("voice.asr_stall_recovery_triggered", fields: [
            "reason": reason,
            "previous_connection_generation": previousGen,
            "connection_generation": nextGen,
            "consecutive_timeouts": timeoutsBeforeRecovery,
            "pending_count": remainingPending
        ])

        if outboundSenderOverride != nil {
            handshakeAttemptEpoch &+= 1
            pendingHandshakeTiming = PendingHandshakeTiming(
                attemptEpoch: handshakeAttemptEpoch,
                connectTrigger: reason,
                connectStartedAt: now,
                authCompletedAt: headersOverride == nil ? now : nil,
                sessionCreatedAt: nil,
                authMs: headersOverride == nil ? 0.0 : nil
            )
            if let headersOverride {
                reconnectTask = Task { [weak self] in
                    guard let self else { return }
                    do {
                        _ = try await headersOverride()
                        await self.recordOverrideAuthCompleted(generation: nextGen, authStart: now)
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
                reason: reason,
                immediateFirstAttempt: true,
                fallbackDisconnectReason: "Failed to recover transcription connection after ASR commit stall"
            )
        }
    }

    private func cancelAndClearActivePendingCommits(forGeneration generation: UInt64, at now: TimeInterval) {
        var handledChainTokens = Set<UUID>()
        var remainingChains: [ContinuationUtteranceChain] = []
        for chain in continuationChains {
            if chain.connectionGeneration == generation {
                if chain.isActiveCapture,
                   self.connectionGeneration == generation,
                   activeTelemetryUtteranceID == chain.telemetryUtteranceID {
                    vad.reset()
                    activeShadow.reset()
                    activeTelemetryUtteranceID = nil
                }
                for token in chain.pendingSlotTokens {
                    handledChainTokens.insert(token)
                }
                let stopID = chain.stoppedUtteranceID ?? chain.latestTentativeUtteranceID
                if !chain.speechStoppedEmitted {
                    notifySpeechStopped(
                        endpointLatencyMs: nil,
                        metrics: chain.latestTentativeMetrics,
                        utteranceID: stopID,
                        stoppedPartial: "",
                        telemetryUtteranceID: chain.telemetryUtteranceID
                    )
                }
                let elapsedMs = chain.latestTentativeCommittedAt.map { max(0.0, (now - $0) * 1000.0) } ?? 0.0
                emitEvent(
                    .commitTimedOut(
                        utteranceID: stopID ?? "",
                        itemID: nil,
                        connectionGeneration: generation,
                        elapsedMs: elapsedMs
                    ),
                    telemetryUtteranceID: chain.telemetryUtteranceID
                )
            } else {
                remainingChains.append(chain)
            }
        }
        continuationChains = remainingChains

        var remaining: [PendingCommitSlot] = []
        for slot in pendingCommitSlots {
            if slot.commit.connectionGeneration == generation {
                slot.deadlineTask?.cancel()
                if let itemID = slot.boundItemID, !itemID.isEmpty {
                    removeCommittedItemID(itemID)
                    recordFinishedItemID(itemID)
                    recordTimedOutItemID(itemID)
                }
                if handledChainTokens.contains(slot.token) {
                    continue
                }
                let elapsedMs = max(0.0, (now - slot.commit.commitMonotonicTime) * 1000.0)
                emitEvent(
                    .commitTimedOut(
                        utteranceID: slot.commit.utteranceID,
                        itemID: slot.boundItemID,
                        connectionGeneration: generation,
                        elapsedMs: elapsedMs
                    ),
                    telemetryUtteranceID: slot.commit.telemetryUtteranceID
                )
            } else {
                remaining.append(slot)
            }
        }
        pendingCommitSlots = remaining
        if remaining.isEmpty {
            committedItemIDs.removeAll()
            lastCommittedItemID = nil
        }
    }

    /// Sends `input_audio_buffer.commit` and records a per-utterance `PendingASRCommit` slot
    /// atomically with generation-and-token-scoped rollback if transmission throws.
    @discardableResult
    private func sendCommit(
        metrics: SpeechUtteranceMetrics?,
        preCommitSnapshot: PartialASRShadowSnapshot? = nil,
        preferredItemID: String? = nil,
        telemetryUtteranceID: String? = nil,
        commitReason: String? = nil,
        preallocatedToken: UUID? = nil,
        preallocatedUtteranceID: String? = nil,
        storeStoppedItemID: Bool = true,
        onRegistered: ((UUID, String, TimeInterval) -> Void)? = nil
    ) async throws -> String {
        let token = preallocatedToken ?? UUID()
        let commitAt = nowProvider()
        let commitGen = connectionGeneration
        let baseSnapshot = preCommitSnapshot ?? PartialASRShadowSnapshot()
        let snapshot = baseSnapshot.withCommitTimestamp(commitAt)
        let utteranceID = preallocatedUtteranceID ?? allocateUtteranceID(preferredServerItemID: preferredItemID)
        registerPendingCommitSlot(
            token: token,
            context: CommittedTurnContext(
                utteranceID: utteranceID,
                telemetryUtteranceID: telemetryUtteranceID,
                metrics: metrics,
                shadowSnapshot: snapshot
            ),
            preboundItemID: nil,
            commitAt: commitAt,
            commitReason: commitReason
        )
        if let preallocatedToken,
           let idx = continuationChains.firstIndex(where: { $0.contains(slotToken: preallocatedToken) }) {
            continuationChains[idx].connectionGeneration = commitGen
        }
        onRegistered?(token, utteranceID, commitAt)
        do {
            try await sendJSON(["type": "input_audio_buffer.commit"])
            if storeStoppedItemID && connectionGeneration == commitGen {
                lastSpeechStoppedItemIDBox.store(utteranceID)
            }
            return utteranceID
        } catch {
            let failed = removePendingCommitSlot(token: token, expectedGeneration: commitGen)
            handleCommitSendFailure(
                slotToken: token,
                connectionGeneration: commitGen,
                removedSlot: failed
            )
            throw error
        }
    }

    // MARK: - Tentative Commit & Continuation Guard Helpers

    private func activeContinuationChainIndex() -> Int? {
        continuationChains.firstIndex(where: \.isActiveCapture)
    }

    private func resolvePromotionReason(for decision: HybridVoiceActivityDetector.Decision) -> String {
        switch decision.smartTurnProbe?.decision {
        case "commit":
            return "smart_turn_flip"
        case "max_silence_commit":
            return "max_silence"
        case "fallback_commit":
            return "fallback_silence"
        default:
            return "max_turn"
        }
    }

    @discardableResult
    private func recordTentativeSegmentInActiveChain(
        slotToken: UUID,
        utteranceID: String,
        telemetryUtteranceID: String?,
        metrics: SpeechUtteranceMetrics?,
        preCommitSnapshot: PartialASRShadowSnapshot?,
        committedAt: TimeInterval,
        decision: HybridVoiceActivityDetector.Decision
    ) -> UUID {
        let newSegment = ContinuationUtteranceChain.SegmentResolution.pending(
            slotToken: slotToken,
            utteranceID: utteranceID,
            metrics: metrics
        )
        let fallbackSilenceMs = decision.smartTurnProbe?.trailingSilenceMs
            ?? decision.endpointLatencyMs
            ?? Double(vad.configuration.smartTurnTentativeCommitMs)
        let resolvedSpeechEndAt = preCommitSnapshot?.lastVoicedFrameAt
            ?? (committedAt - (fallbackSilenceMs / 1000.0))
        let segmentIndex: Int
        let chainID: UUID
        if let activeIdx = activeContinuationChainIndex() {
            continuationChains[activeIdx].phase = .tentativeGuarded
            continuationChains[activeIdx].segments.append(newSegment)
            continuationChains[activeIdx].latestTentativeCommittedAt = committedAt
            continuationChains[activeIdx].originalSpeechEndAt = resolvedSpeechEndAt
            continuationChains[activeIdx].latestTentativePreCommitSnapshot = preCommitSnapshot
            continuationChains[activeIdx].latestTentativeUtteranceID = utteranceID
            continuationChains[activeIdx].latestTentativeMetrics = metrics
            segmentIndex = continuationChains[activeIdx].segments.count
            chainID = continuationChains[activeIdx].id
        } else {
            let newID = UUID()
            continuationChains.append(
                ContinuationUtteranceChain(
                    id: newID,
                    telemetryUtteranceID: telemetryUtteranceID,
                    connectionGeneration: connectionGeneration,
                    phase: .tentativeGuarded,
                    segments: [newSegment],
                    latestTentativeCommittedAt: committedAt,
                    originalSpeechEndAt: resolvedSpeechEndAt,
                    latestTentativePreCommitSnapshot: preCommitSnapshot,
                    latestTentativeUtteranceID: utteranceID,
                    latestTentativeMetrics: metrics
                )
            )
            while continuationChains.count > Self.maxTrackedCommittedItemIDs {
                continuationChains.removeFirst()
            }
            segmentIndex = 1
            chainID = newID
        }
        var fields: [String: Any] = [
            "utterance_id": telemetryUtteranceID ?? utteranceID,
            "commit_utterance_id": utteranceID,
            "trailing_silence_ms": ((decision.smartTurnProbe?.trailingSilenceMs ?? decision.endpointLatencyMs ?? 0.0) * 10.0).rounded() / 10.0,
            "tentative_commit_ms": vad.configuration.smartTurnTentativeCommitMs,
            "max_silence_ms": vad.configuration.smartTurnMaxSilenceMs,
            "segment_index": segmentIndex
        ]
        if let prob = decision.smartTurnProbe?.probability {
            fields["smart_turn_prob"] = (prob * 10000.0).rounded() / 10000.0
        }
        if let peakRMS = metrics?.peakRMS {
            fields["peak_rms"] = (peakRMS * 10000.0).rounded() / 10000.0
        }
        telemetry.logEvent("smart_turn.tentative_commit", fields: fields)
        return chainID
    }

    private func markActiveChainContinued(pauseMs: Double?, at _: TimeInterval) {
        guard let activeIdx = activeContinuationChainIndex() else { return }
        continuationChains[activeIdx].phase = .speakingNextSegment
        let chain = continuationChains[activeIdx]

        let latestReady: Bool
        if let last = chain.segments.last, case .ready = last {
            latestReady = true
        } else {
            latestReady = false
        }
        var fields: [String: Any] = [
            "utterance_id": chain.telemetryUtteranceID ?? chain.latestTentativeUtteranceID ?? "",
            "segment_index": chain.segments.count,
            "final_already_ready": latestReady
        ]
        if let commitID = chain.latestTentativeUtteranceID, !commitID.isEmpty {
            fields["commit_utterance_id"] = commitID
        }
        if let pauseMs {
            fields["pause_ms"] = (pauseMs * 10.0).rounded() / 10.0
        }
        telemetry.logEvent("smart_turn.tentative_continued", fields: fields)
    }

    /// Strict ownership rollback when a commit transmission throws after suspension:
    /// requires positive match on BOTH `connectionGeneration` and `slotToken`, touching ONLY
    /// the owning chain and never resetting a younger utterance's VAD/UID or pending slots.
    private func handleCommitSendFailure(
        slotToken: UUID,
        connectionGeneration commitGen: UInt64,
        removedSlot: PendingCommitSlot?
    ) {
        if let idx = continuationChains.firstIndex(where: {
            $0.connectionGeneration == commitGen && $0.contains(slotToken: slotToken)
        }) {
            var chain = continuationChains.remove(at: idx)
            for otherToken in chain.pendingSlotTokens where otherToken != slotToken {
                quarantinePendingCommitSlot(token: otherToken)
            }
            if chain.isActiveCapture,
               self.connectionGeneration == commitGen,
               activeTelemetryUtteranceID == chain.telemetryUtteranceID {
                vad.reset()
                activeShadow.reset()
                activeTelemetryUtteranceID = nil
            }
            if !chain.terminalEmitted {
                chain.terminalEmitted = true
                notifySpeechDiscarded(chain.telemetryUtteranceID, reason: .commitFailed)
            }
            return
        }
        if let removedSlot {
            notifySpeechDiscarded(removedSlot.context.telemetryUtteranceID, reason: .commitFailed)
        }
    }

    private func promoteActiveChainAfterNoiseClear(
        at activeIdx: Int,
        decision: HybridVoiceActivityDetector.Decision,
        now: TimeInterval,
        ready: Bool,
        propagateClearError: Bool
    ) async throws {
        let chainID = continuationChains[activeIdx].id
        let expectedGen = continuationChains[activeIdx].connectionGeneration
        let uid = continuationChains[activeIdx].telemetryUtteranceID
        // Atomically transition BEFORE awaiting `sendJSON(clear)` so any segment-1 Final arriving
        // mid-suspension stays owned by this chain and never escapes before `.speechStopped`.
        continuationChains[activeIdx].phase = .promotingAfterNoiseClear
        activeShadow.reset()
        if activeTelemetryUtteranceID == uid {
            activeTelemetryUtteranceID = nil
        }
        if ready {
            do {
                try await sendJSON(["type": "input_audio_buffer.clear"])
            } catch {
                if propagateClearError {
                    if let idx = continuationChains.firstIndex(where: { $0.id == chainID && $0.connectionGeneration == expectedGen }) {
                        var cancelled = continuationChains.remove(at: idx)
                        for token in cancelled.pendingSlotTokens {
                            quarantinePendingCommitSlot(token: token)
                        }
                        if !cancelled.terminalEmitted {
                            cancelled.terminalEmitted = true
                            notifySpeechDiscarded(cancelled.telemetryUtteranceID, reason: .commitFailed)
                        }
                    }
                    throw error
                }
            }
        } else if shouldBufferBeforeReady() {
            pendingActions.append(.clear)
        }
        guard connectionGeneration == expectedGen,
              let idx = continuationChains.firstIndex(where: { $0.id == chainID && $0.connectionGeneration == expectedGen }) else {
            return
        }
        promoteChain(
            at: idx,
            endpointLatencyMs: decision.endpointLatencyMs,
            preservedEndpointLatencyMs: decision.preservedTentativeEndpointLatencyMs,
            fallbackMetrics: nil,
            smartTurnProbe: nil,
            promotionReason: "continuation_noise_cleared",
            now: now
        )
    }

    private func promoteChain(
        at idx: Int,
        endpointLatencyMs: Double?,
        preservedEndpointLatencyMs: Double? = nil,
        fallbackMetrics: SpeechUtteranceMetrics?,
        smartTurnProbe: HybridVoiceActivityDetector.SmartTurnProbeResult?,
        promotionReason: String,
        now: TimeInterval
    ) {
        let resolvedStopUtteranceID = continuationChains[idx].latestTentativeUtteranceID
            ?? continuationChains[idx].segments.last?.utteranceID
        continuationChains[idx].stoppedUtteranceID = resolvedStopUtteranceID
        continuationChains[idx].phase = .finalized(speechStoppedEmitted: true)

        let chain = continuationChains[idx]
        let mergedMetrics = Self.mergeUtteranceMetrics(chain.segments.compactMap(\.metrics))
            ?? chain.latestTentativeMetrics
            ?? fallbackMetrics
        let allResolved = chain.allSegmentsResolved
        let savedWaitMs = chain.latestTentativeCommittedAt.map { max(0.0, (now - $0) * 1000.0) } ?? 0.0

        let rawNoiseWaitMs: Double?
        let resolvedEndpointLatencyMs: Double?
        if promotionReason == "continuation_noise_cleared" {
            rawNoiseWaitMs = endpointLatencyMs
            let monotonicElapsedMs = chain.originalSpeechEndAt.map { max(0.0, (now - $0) * 1000.0) }
            if let monotonicElapsedMs,
               (endpointLatencyMs == nil || monotonicElapsedMs >= endpointLatencyMs!) {
                resolvedEndpointLatencyMs = monotonicElapsedMs
            } else if let preservedEndpointLatencyMs {
                resolvedEndpointLatencyMs = preservedEndpointLatencyMs
            } else {
                resolvedEndpointLatencyMs = monotonicElapsedMs ?? endpointLatencyMs
            }
        } else {
            rawNoiseWaitMs = nil
            resolvedEndpointLatencyMs = endpointLatencyMs
        }

        var promoFields: [String: Any] = [
            "utterance_id": chain.telemetryUtteranceID ?? resolvedStopUtteranceID ?? "",
            "promotion_reason": promotionReason,
            "segment_count": chain.segments.count,
            "final_already_ready": chain.allSegmentsReady,
            "saved_wait_ms": (savedWaitMs * 10.0).rounded() / 10.0
        ]
        if let commitID = resolvedStopUtteranceID, !commitID.isEmpty {
            promoFields["commit_utterance_id"] = commitID
        }
        if let resolvedEndpointLatencyMs {
            promoFields["endpoint_latency_ms"] = (resolvedEndpointLatencyMs * 10.0).rounded() / 10.0
        }
        if let trailingMs = smartTurnProbe?.trailingSilenceMs ?? resolvedEndpointLatencyMs {
            promoFields["trailing_silence_ms"] = (trailingMs * 10.0).rounded() / 10.0
        }
        if let rawNoiseWaitMs {
            promoFields["continuation_noise_wait_ms"] = (rawNoiseWaitMs * 10.0).rounded() / 10.0
        }
        if let prob = smartTurnProbe?.probability {
            promoFields["smart_turn_prob"] = (prob * 10000.0).rounded() / 10000.0
        }
        telemetry.logEvent("smart_turn.tentative_promoted", fields: promoFields)

        // When all Finals are already in hand, pass empty `stoppedPartial` so DesktopSession skips
        // speculative LLM launch and dispatches the authoritative Final immediately on the next event.
        let stoppedPartial: String? = allResolved
            ? ""
            : composeStoppedPartial(for: chain, trailingPartial: chain.latestTentativePreCommitSnapshot?.stoppedLatestPartial)

        notifySpeechStopped(
            endpointLatencyMs: resolvedEndpointLatencyMs,
            metrics: mergedMetrics,
            smartTurnProbe: smartTurnProbe,
            utteranceID: resolvedStopUtteranceID,
            stoppedPartial: stoppedPartial,
            telemetryUtteranceID: chain.telemetryUtteranceID
        )

        if allResolved {
            let finished = continuationChains.remove(at: idx)
            emitTerminalOutcome(for: finished)
        }
    }

    private func commitFinalSegmentIntoActiveChain(
        at activeIdx: Int,
        metrics: SpeechUtteranceMetrics?,
        preCommitSnapshot: PartialASRShadowSnapshot?,
        preferredItemID: String?,
        telemetryUtteranceID: String?,
        commitReason: String,
        endpointLatencyMs: Double?,
        smartTurnProbe: HybridVoiceActivityDetector.SmartTurnProbeResult?
    ) async throws {
        let chainID = continuationChains[activeIdx].id
        let expectedGen = connectionGeneration
        var finalizedSegmentUID: String?
        let utteranceID = try await sendCommit(
            metrics: metrics,
            preCommitSnapshot: preCommitSnapshot,
            preferredItemID: preferredItemID,
            telemetryUtteranceID: telemetryUtteranceID,
            commitReason: commitReason,
            onRegistered: { token, uid, _ in
                guard let idx = self.continuationChains.firstIndex(where: { $0.id == chainID }) else { return }
                self.continuationChains[idx].connectionGeneration = expectedGen
                self.continuationChains[idx].phase = .finalized(speechStoppedEmitted: false)
                self.continuationChains[idx].segments.append(.pending(slotToken: token, utteranceID: uid, metrics: metrics))
                self.continuationChains[idx].stoppedUtteranceID = uid
                finalizedSegmentUID = uid
            }
        )
        let resolvedUID = finalizedSegmentUID ?? utteranceID
        guard connectionGeneration == expectedGen,
              let idx = continuationChains.firstIndex(where: { $0.id == chainID && $0.connectionGeneration == expectedGen }) else {
            return
        }
        let latestChain = continuationChains[idx]
        let mergedMetrics = Self.mergeUtteranceMetrics(latestChain.segments.compactMap(\.metrics)) ?? metrics
        let stoppedPartial = latestChain.allSegmentsResolved
            ? ""
            : composeStoppedPartial(
                for: latestChain,
                trailingPartial: preCommitSnapshot?.stoppedLatestPartial
            )
        continuationChains[idx].phase = .finalized(speechStoppedEmitted: true)
        notifySpeechStopped(
            endpointLatencyMs: endpointLatencyMs,
            metrics: mergedMetrics,
            smartTurnProbe: smartTurnProbe,
            utteranceID: resolvedUID,
            stoppedPartial: stoppedPartial,
            telemetryUtteranceID: telemetryUtteranceID
        )
        if let updatedIdx = continuationChains.firstIndex(where: { $0.id == chainID && $0.allSegmentsResolved }) {
            let completed = continuationChains.remove(at: updatedIdx)
            emitTerminalOutcome(for: completed)
        }
    }

    private func composeStoppedPartial(
        for chain: ContinuationUtteranceChain,
        trailingPartial: String?
    ) -> String? {
        let trimmedTrailing = trailingPartial?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if chain.segments.count <= 1 {
            return trimmedTrailing.isEmpty ? nil : trimmedTrailing
        }
        var prefixTexts: [String] = []
        for segment in chain.segments.dropLast() {
            switch segment {
            case .ready(_, _, let text, _):
                if !text.isEmpty { prefixTexts.append(text) }
            case .pending, .timedOut, .failed:
                // Never speculate on a truncated tail while an earlier segment's Final is still missing.
                return ""
            }
        }
        guard !trimmedTrailing.isEmpty else { return "" }
        return Self.joinContinuationSegments(prefixTexts + [trimmedTrailing])
    }

    /// Single segment-resolution path enforcing Invariant 1 (each `slotToken` belongs to at most
    /// one chain) and Invariant 2 (each chain emits at most one terminal outcome).
    private func resolveContinuationSegment(
        slotToken: UUID,
        with resolution: ContinuationUtteranceChain.SegmentResolution
    ) -> Bool {
        guard let idx = continuationChains.firstIndex(where: { $0.contains(slotToken: slotToken) }) else {
            return false
        }
        _ = continuationChains[idx].resolve(slotToken: slotToken, with: resolution)
        let chain = continuationChains[idx]

        // Immediate fail-closed abort when the sole tentative segment fails/times out during the guard window.
        if chain.phase == .tentativeGuarded && chain.segments.count == 1 {
            switch resolution {
            case .failed, .timedOut:
                let removed = continuationChains.remove(at: idx)
                if connectionGeneration == removed.connectionGeneration,
                   activeTelemetryUtteranceID == removed.telemetryUtteranceID {
                    vad.reset()
                    activeShadow.reset()
                    activeTelemetryUtteranceID = nil
                }
                if case .timedOut(let uttID, _, _, _) = resolution {
                    notifySpeechStopped(
                        endpointLatencyMs: nil,
                        metrics: removed.latestTentativeMetrics,
                        utteranceID: uttID,
                        stoppedPartial: "",
                        telemetryUtteranceID: removed.telemetryUtteranceID
                    )
                }
                emitTerminalOutcome(for: removed)
                if handshakeState == .ready && !vad.isSpeaking && !serverVADSpeechActive {
                    resetIdleDormancyTimer()
                }
                return true
            case .ready, .pending:
                return true
            }
        }

        if chain.speechStoppedEmitted && chain.allSegmentsResolved {
            let completed = continuationChains.remove(at: idx)
            emitTerminalOutcome(for: completed)
        }
        return true
    }

    private func emitTerminalOutcome(for incomingChain: ContinuationUtteranceChain) {
        var chain = incomingChain
        guard !chain.terminalEmitted else { return }
        chain.terminalEmitted = true

        var readyTexts: [String] = []
        var readyMetrics: [SpeechUtteranceMetrics] = []
        var sawAnyReadySegment = false
        var finalItemID = ""
        var finalUtteranceID = chain.stoppedUtteranceID ?? chain.latestTentativeUtteranceID ?? ""
        var firstTimeout: (utteranceID: String, itemID: String?, connectionGeneration: UInt64, elapsedMs: Double)? = nil
        var firstFailure: (code: String?, message: String, itemID: String?)? = nil

        for segment in chain.segments {
            switch segment {
            case .pending:
                return
            case .ready(let itemID, let utteranceID, let transcript, let metrics):
                sawAnyReadySegment = true
                if !transcript.isEmpty {
                    readyTexts.append(transcript)
                }
                if let metrics {
                    readyMetrics.append(metrics)
                }
                if !itemID.isEmpty {
                    finalItemID = itemID
                }
                if finalUtteranceID.isEmpty && !utteranceID.isEmpty {
                    finalUtteranceID = utteranceID
                }
            case .timedOut(let utteranceID, let itemID, let gen, let elapsedMs):
                if firstTimeout == nil {
                    firstTimeout = (utteranceID, itemID, gen, elapsedMs)
                }
            case .failed(let code, let message, let itemID):
                if firstFailure == nil {
                    firstFailure = (code, message, itemID)
                }
            }
        }

        if let timeout = firstTimeout {
            emitEvent(
                .commitTimedOut(
                    utteranceID: timeout.utteranceID,
                    itemID: timeout.itemID,
                    connectionGeneration: timeout.connectionGeneration,
                    elapsedMs: timeout.elapsedMs
                ),
                telemetryUtteranceID: chain.telemetryUtteranceID
            )
        } else if let failure = firstFailure {
            notifySpeechDiscarded(chain.telemetryUtteranceID, reason: .serverError)
            emitEvent(
                .error(code: failure.code, message: failure.message, itemID: failure.itemID),
                telemetryUtteranceID: chain.telemetryUtteranceID
            )
        } else if !readyTexts.isEmpty {
            let mergedText = Self.joinContinuationSegments(readyTexts)
            let mergedMetrics = Self.mergeUtteranceMetrics(readyMetrics) ?? chain.latestTentativeMetrics
            if !finalItemID.isEmpty && !finalUtteranceID.isEmpty {
                utteranceAliasMap.store(serverItemID: finalItemID, utteranceID: finalUtteranceID)
            }
            emitEvent(
                .completed(itemID: finalItemID, transcript: mergedText, metrics: mergedMetrics),
                telemetryUtteranceID: chain.telemetryUtteranceID
            )
        } else if sawAnyReadySegment {
            let mergedMetrics = Self.mergeUtteranceMetrics(readyMetrics) ?? chain.latestTentativeMetrics
            if !finalItemID.isEmpty && !finalUtteranceID.isEmpty {
                utteranceAliasMap.store(serverItemID: finalItemID, utteranceID: finalUtteranceID)
            }
            emitEvent(
                .completed(itemID: finalItemID, transcript: "", metrics: mergedMetrics),
                telemetryUtteranceID: chain.telemetryUtteranceID
            )
        }
    }

    private func recordSuppressedItemID(_ itemID: String) {
        guard !itemID.isEmpty else { return }
        if suppressedItemIDs.insert(itemID).inserted {
            suppressedItemIDOrder.append(itemID)
            while suppressedItemIDOrder.count > Self.maxTrackedCommittedItemIDs {
                let evicted = suppressedItemIDOrder.removeFirst()
                suppressedItemIDs.remove(evicted)
            }
        }
    }

    private var oldestSuppressedSequenceForCurrentGeneration: UInt64? {
        guard let suppressed = oldestUnacknowledgedSuppressedCommit,
              suppressed.generation == connectionGeneration else {
            return nil
        }
        return suppressed.sequence
    }

    /// Removes a cancelled/muted slot from the live `pendingCommitSlots` FIFO immediately so an
    /// un-echoed muted commit can NEVER poison unbound correlation for a subsequent live utterance.
    /// Any already-bound server `itemID` is moved to `suppressedItemIDs` (explicit-ID match only);
    /// if the suppressed slot was still unbound (`boundItemID == nil`), records its `(generation,
    /// commitSequence)` watermark so older pre-suppression unbound slots remain eligible for FIFO
    /// fallback while younger post-suppression unbound slots require exact `boundItemID` match.
    private func quarantinePendingCommitSlot(token: UUID) {
        guard let slot = removePendingCommitSlot(token: token) else { return }
        if let itemID = slot.boundItemID, !itemID.isEmpty {
            removeCommittedItemID(itemID)
            recordFinishedItemID(itemID)
            recordSuppressedItemID(itemID)
        } else {
            let gen = slot.commit.connectionGeneration
            if let existing = oldestUnacknowledgedSuppressedCommit, existing.generation == gen {
                if slot.commitSequence < existing.sequence {
                    oldestUnacknowledgedSuppressedCommit = (gen, slot.commitSequence)
                }
            } else {
                oldestUnacknowledgedSuppressedCommit = (gen, slot.commitSequence)
            }
        }
    }

    private func isolateTaintedGenerationIntoDormancyIfSafe() {
        guard outboundSenderOverride == nil,
              !explicitlyDisconnected,
              handshakeState == .ready,
              oldestSuppressedSequenceForCurrentGeneration != nil,
              inFlightOutboundVADSendCount == 0,
              pendingCommitSlots.isEmpty,
              continuationChains.isEmpty,
              !vad.isSpeaking,
              !serverVADSpeechActive else {
            return
        }
        enterDormantState(reason: "unacknowledged_muted_commit_isolation")
    }

    /// Cancels ALL active in-progress capture chains (`.tentativeGuarded` / `.speakingNextSegment`),
    /// preserving already-promoted `.finalized` and `.promotingAfterNoiseClear` chains.
    @discardableResult
    private func cancelAllActiveContinuationChains(reason: SpeechDiscardReason) -> Set<String> {
        var cancelledUIDs = Set<String>()
        var remaining: [ContinuationUtteranceChain] = []
        for var chain in continuationChains {
            if chain.isActiveCapture {
                for token in chain.pendingSlotTokens {
                    quarantinePendingCommitSlot(token: token)
                }
                if !chain.terminalEmitted {
                    chain.terminalEmitted = true
                    notifySpeechDiscarded(chain.telemetryUtteranceID, reason: reason)
                }
                if let uid = chain.telemetryUtteranceID {
                    cancelledUIDs.insert(uid)
                }
            } else {
                remaining.append(chain)
            }
        }
        continuationChains = remaining
        return cancelledUIDs
    }

    private func notifySpeechStopped(
        endpointLatencyMs: Double?,
        metrics: SpeechUtteranceMetrics?,
        smartTurnProbe: HybridVoiceActivityDetector.SmartTurnProbeResult? = nil,
        utteranceID: String? = nil,
        stoppedPartial: String? = nil,
        telemetryUtteranceID: String?
    ) {
        lastEndpointLatencyMs.store(endpointLatencyMs)
        if let utteranceID, !utteranceID.isEmpty {
            lastSpeechStoppedItemIDBox.store(utteranceID)
        }
        lastSpeechStoppedPartials.store(utteranceID: telemetryUtteranceID, text: stoppedPartial ?? "")
        if let metrics {
            logUtteranceMetrics(
                metrics,
                endpointLatencyMs: endpointLatencyMs,
                smartTurnProbe: smartTurnProbe,
                telemetryUtteranceID: telemetryUtteranceID
            )
        }
        emitEvent(
            .speechStopped(endpointLatencyMs: endpointLatencyMs, metrics: metrics),
            telemetryUtteranceID: telemetryUtteranceID
        )
    }

    private func clearCommitTrackingState(reason: SpeechDiscardReason) {
        audioBufferClearEpoch &+= 1
        var notifiedUIDs = Set<String>()
        for slot in pendingCommitSlots {
            slot.deadlineTask?.cancel()
            if let uid = slot.context.telemetryUtteranceID,
               notifiedUIDs.insert(uid).inserted {
                notifySpeechDiscarded(uid, reason: reason)
            }
        }
        pendingCommitSlots.removeAll()
        for chain in continuationChains {
            if let uid = chain.telemetryUtteranceID, notifiedUIDs.insert(uid).inserted {
                notifySpeechDiscarded(uid, reason: reason)
            }
        }
        continuationChains.removeAll()
        // Preserve idle pre-roll and any active evicted-utterance tail suppression across transient
        // transport drops, while never carrying a live abandoned utterance into a reconnect.
        if vad.isSpeaking && !suppressedEvictedUtteranceActive { vad.reset() }
        if let activeUID = activeTelemetryUtteranceID, notifiedUIDs.contains(activeUID) {
            activeShadow.reset()
            activeTelemetryUtteranceID = nil
        } else {
            discardActiveSpeech(reason: reason)
        }
        committedItemIDs.removeAll()
        recentlyFinishedItemIDs.removeAll()
        suppressedItemIDs.removeAll()
        suppressedItemIDOrder.removeAll()
        oldestUnacknowledgedSuppressedCommit = nil
        timedOutCommitRecords.removeAll()
        timedOutItemIDs.removeAll()
        timedOutItemIDOrder.removeAll()
        consecutiveCommitTimeouts = 0
        utteranceAliasMap.clear()
        lastSpeechStoppedItemIDBox.store(nil)
        lastSpeechStoppedPartials.clear()
        lastCommittedItemID = nil
    }

    private func isStaleCommittedItemID(_ itemID: String?) -> Bool {
        guard let itemID, !itemID.isEmpty else { return false }
        return pendingCommitSlots.contains(where: { $0.boundItemID == itemID })
            || committedItemIDs.contains(itemID)
            || recentlyFinishedItemIDs.contains(itemID)
            || suppressedItemIDs.contains(itemID)
            || timedOutItemIDs.contains(itemID)
    }

    private func shouldDropStalePartialEvent(itemID: String?) -> Bool {
        guard let itemID, !itemID.isEmpty else { return false }
        if recentlyFinishedItemIDs.contains(itemID) {
            return true
        }
        return (vad.isSpeaking || serverVADSpeechActive) && isStaleCommittedItemID(itemID)
    }

    private func recordFinishedItemID(_ itemID: String) {
        recentlyFinishedItemIDs.append(itemID)
        while recentlyFinishedItemIDs.count > Self.maxTrackedCommittedItemIDs {
            recentlyFinishedItemIDs.removeFirst()
        }
    }

    private func logUtteranceMetrics(
        _ metrics: SpeechUtteranceMetrics,
        endpointLatencyMs: Double?,
        smartTurnProbe: HybridVoiceActivityDetector.SmartTurnProbeResult?,
        telemetryUtteranceID: String? = nil
    ) {
        var fields: [String: Any] = [
            "detector": vad.speechDetector?.name ?? "energy",
            "peak_rms": (metrics.peakRMS * 10000.0).rounded() / 10000.0,
            "mean_rms": (metrics.meanRMS * 10000.0).rounded() / 10000.0,
            "duration_ms": (metrics.speechDurationMs * 10.0).rounded() / 10.0,
            "frame_count": metrics.frameCount,
            "early_stepped_commit": smartTurnProbe?.earlySteppedCommit ?? false
        ]
        if let uid = telemetryUtteranceID, !uid.isEmpty {
            fields["utterance_id"] = uid
        }
        if let endpointLatencyMs {
            fields["endpoint_latency_ms"] = (endpointLatencyMs * 10.0).rounded() / 10.0
        }
        if let trailingSilenceMs = smartTurnProbe?.trailingSilenceMs ?? endpointLatencyMs {
            fields["trailing_silence_ms"] = (trailingSilenceMs * 10.0).rounded() / 10.0
        }
        if let probability = smartTurnProbe?.probability {
            fields["smart_turn_prob"] = (probability * 10000.0).rounded() / 10000.0
        }
        telemetry.logEvent("vad.utterance_metrics", fields: fields)
    }

    private func logPartialShadowEval(
        _ eval: PartialASRShadowEvaluation,
        telemetryUtteranceID: String? = nil
    ) {
        var fields: [String: Any] = [
            "had_stable_partial": eval.hadStablePartial,
            "had_stopped_partial": eval.hadStoppedPartial,
            "stable_partial_revised": eval.stablePartialRevised,
            "exact_match": eval.exactMatch,
            "prefix_match": eval.prefixMatch,
            "stable_strict_match": eval.stableStrictMatch,
            "stopped_strict_match": eval.stoppedStrictMatch,
            "first_stable_partial_chars": eval.firstStablePartialChars,
            "stopped_latest_partial_chars": eval.stoppedLatestPartialChars,
            "final_chars": eval.finalChars,
            "speculative_lead_ms": (eval.speculativeLeadMs * 10.0).rounded() / 10.0
        ]
        if let uid = telemetryUtteranceID, !uid.isEmpty {
            fields["utterance_id"] = uid
        }
        if let kind = eval.strictDiffKind { fields["strict_diff_kind"] = kind.rawValue }
        if let stableKind = eval.stableStrictDiffKind { fields["stable_strict_diff_kind"] = stableKind.rawValue }
        if let stoppedKind = eval.stoppedStrictDiffKind { fields["stopped_strict_diff_kind"] = stoppedKind.rawValue }
        if let commitToFinalMs = eval.commitToFinalMs {
            fields["commit_to_final_ms"] = (commitToFinalMs * 10.0).rounded() / 10.0
        }
        if let lastVoicedToFinalMs = eval.lastVoicedToFinalMs {
            fields["last_voiced_to_final_ms"] = (lastVoicedToFinalMs * 10.0).rounded() / 10.0
        }
        telemetry.logEvent("voice.partial_shadow_eval", fields: fields)
    }

    private func logPartialClauseTimeline(
        _ timeline: PartialClauseTimelineEvaluation,
        telemetryUtteranceID: String? = nil
    ) {
        var fields: [String: Any] = [
            "partial_revision_count": timeline.partialRevisionCount,
            "had_actionable_clause": timeline.firstActionableClauseAt != nil,
            "had_stable_partial": timeline.hadStablePartial,
            "clause_prefix_chars": timeline.clausePrefixChars,
            "clause_prefix_matched_final": timeline.clausePrefixMatchedFinal,
        ]
        if let uid = telemetryUtteranceID, !uid.isEmpty {
            fields["utterance_id"] = uid
        }
        if let firstPartialAt = timeline.firstPartialAt {
            fields["first_partial_at"] = (firstPartialAt * 1000.0).rounded() / 1000.0
        }
        if let firstActionableAt = timeline.firstActionableClauseAt {
            fields["first_actionable_clause_at"] = (firstActionableAt * 1000.0).rounded() / 1000.0
        }
        if let acousticLeadMs = timeline.firstActionablePrefixBeforeAcousticEOSMs {
            fields["first_actionable_prefix_before_acoustic_eos_ms"] = (acousticLeadMs * 10.0).rounded() / 10.0
        }
        if let commitLeadMs = timeline.firstActionablePrefixBeforeCommitMs {
            fields["first_actionable_prefix_before_commit_ms"] = (commitLeadMs * 10.0).rounded() / 10.0
        }
        if let leadBeforeEOSMs = timeline.firstActionablePrefixBeforeEOSMs {
            fields["first_actionable_prefix_before_eos_ms"] = (leadBeforeEOSMs * 10.0).rounded() / 10.0
        }
        if let durationMs = timeline.utteranceDurationMs {
            fields["utterance_duration_ms"] = (durationMs * 10.0).rounded() / 10.0
        }
        if let candidate = timeline.clausePrefixCandidate, !candidate.isEmpty {
            fields["clause_prefix_candidate"] = telemetry.keepText
                ? String(candidate.prefix(120))
                : "<redacted:\(candidate.count)>"
        }
        telemetry.logEvent("voice.partial_clause_timeline", fields: fields)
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

    private func logSmartTurnProbe(
        _ probe: HybridVoiceActivityDetector.SmartTurnProbeResult,
        telemetryUtteranceID: String? = nil
    ) {
        var fields: [String: Any] = [
            "infer_ms": (probe.inferenceMs * 100.0).rounded() / 100.0,
            "trailing_silence_ms": (probe.trailingSilenceMs * 10.0).rounded() / 10.0,
            "decision": probe.decision,
            "early_stepped_commit": probe.earlySteppedCommit
        ]
        if let uid = telemetryUtteranceID, !uid.isEmpty {
            fields["utterance_id"] = uid
        }
        if let probability = probe.probability {
            let roundedProb = (probability * 10000.0).rounded() / 10000.0
            fields["prob"] = roundedProb
            fields["smart_turn_prob"] = roundedProb
        }
        telemetry.logEvent("smart_turn.probe", fields: fields)
    }

    private func logSmartTurnShadowTelemetry(
        _ shadow: HybridVoiceActivityDetector.SmartTurnShadowTelemetry,
        outcome: String,
        telemetryUtteranceID: String? = nil
    ) {
        var fields: [String: Any] = [
            "did_resume_after_shadow": shadow.didResumeAfterShadow,
            "outcome": outcome
        ]
        if let uid = telemetryUtteranceID, !uid.isEmpty {
            fields["utterance_id"] = uid
        }
        if let p240 = shadow.shadow240msProb {
            fields["shadow_240ms_prob"] = (p240 * 10000.0).rounded() / 10000.0
        }
        if let actual240 = shadow.shadow240ActualMs {
            fields["shadow_240_actual_ms"] = (actual240 * 10.0).rounded() / 10.0
        }
        if let infer240 = shadow.shadow240InferMs {
            fields["shadow_240_infer_ms"] = (infer240 * 100.0).rounded() / 100.0
        }
        if let p320 = shadow.shadow320msProb {
            fields["shadow_320ms_prob"] = (p320 * 10000.0).rounded() / 10000.0
        }
        if let actual320 = shadow.shadow320ActualMs {
            fields["shadow_320_actual_ms"] = (actual320 * 10.0).rounded() / 10.0
        }
        if let infer320 = shadow.shadow320InferMs {
            fields["shadow_320_infer_ms"] = (infer320 * 100.0).rounded() / 100.0
        }
        telemetry.logEvent("smart_turn.shadow", fields: fields)
    }

    private func sendAudioAppend(_ pcmData: Data) async {
        guard handshakeState == .ready, !pcmData.isEmpty else { return }
        let sendGen = connectionGeneration
        let sendClearEpoch = audioBufferClearEpoch
        let sendResetEpoch = outboundAudioBufferResetEpoch
        do {
            try await sendJSON([
                "type": "input_audio_buffer.append",
                "audio": pcmData.base64EncodedString()
            ])
            if connectionGeneration == sendGen
                && audioBufferClearEpoch == sendClearEpoch
                && outboundAudioBufferResetEpoch == sendResetEpoch {
                outboundAudioBytesSinceLastReset += pcmData.count
            }
        } catch {
            // Send errors are handled by transport lifecycle; do not count unsent bytes.
        }
    }

    private func sendSessionUpdate() async throws {
        let payload = Self.makeSessionUpdatePayload(configuration: configuration)
        try await sendJSON(payload)
    }

    private func sendJSON(_ object: [String: Any]) async throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [])
        guard let text = String(data: data, encoding: .utf8) else { return }
        let resetsServerAudioBuffer: Bool
        if let type = object["type"] as? String {
            resetsServerAudioBuffer = (type == "input_audio_buffer.commit" || type == "input_audio_buffer.clear")
        } else {
            resetsServerAudioBuffer = false
        }
        let priorBytes = outboundAudioBytesSinceLastReset
        var epochAfterReset: UInt64 = outboundAudioBufferResetEpoch
        if resetsServerAudioBuffer {
            resetOutboundAudioByteCounter()
            epochAfterReset = outboundAudioBufferResetEpoch
        }
        do {
            if let override = outboundSenderOverride {
                try await override(text)
                return
            }
            guard let ws = task, handshakeState != .idle else {
                throw AzureTranscriptionError.notConnected
            }
            try await ws.send(.string(text))
        } catch {
            // Never silently zero local byte accounting if `.clear` / `.commit` failed to transmit.
            if resetsServerAudioBuffer && outboundAudioBufferResetEpoch == epochAfterReset {
                outboundAudioBytesSinceLastReset += priorBytes
            }
            throw error
        }
    }

    private func runReceiveLoop(_ ws: URLSessionWebSocketTask, connectionGeneration wsGeneration: UInt64) async {
        while !Task.isCancelled {
            do {
                let message = try await ws.receive()
                switch message {
                case .string(let text):
                    await handleServerEventJSON(text, connectionGeneration: wsGeneration)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        await handleServerEventJSON(text, connectionGeneration: wsGeneration)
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
                    await handleReceiveLoopFailure(
                        from: ws,
                        connectionGeneration: wsGeneration,
                        reason: closeNote
                    )
                }
                break
            }
        }
    }

    private func teardownConnection(
        emitDisconnectedReason reason: String?,
        discardReason: SpeechDiscardReason
    ) {
        cancelIdleDormancyTimer()
        cancelKeepalivePingLoop()
        serverVADSpeechActive = false
        closeWebSocketOnly()
        let wasDormant = (handshakeState == .dormant)
        handshakeState = .idle
        wakingFromDormant = false
        isFlushingPending = false
        pendingHandshakeTiming = nil
        discardPendingActions(reason: discardReason)
        clearCommitTrackingState(reason: discardReason)
        lastEndpointLatencyMs.store(nil)
        activeSessionID = nil
        vad.reset()
        serverVADDormantWakePreRoll.removeAll()
        suppressedEvictedUtteranceActive = false
        if wasDormant {
            dormancyHandler?(false)
        }
        failAllReadyWaiters(error: AzureTranscriptionError.notConnected)
        if let reason {
            emitEvent(.disconnected(reason: reason))
        }
    }

    // MARK: - Correlation & Parsing Helpers

    private func recordCommittedItemID(_ itemID: String) {
        lastCommittedItemID = itemID
        if !committedItemIDs.contains(itemID) {
            committedItemIDs.append(itemID)
        }
        // 1. Already pre-bound at server-VAD speech_stopped: keep alias without double-binding.
        if let existing = pendingCommitSlots.first(where: { $0.boundItemID == itemID }) {
            utteranceAliasMap.store(serverItemID: itemID, utteranceID: existing.context.utteranceID)
        // 2. Bind FIFO to the oldest unbound active commit on the current synchronized generation.
        } else if let unboundIdx = pendingCommitSlots.firstIndex(where: { $0.boundItemID == nil }) {
            let old = pendingCommitSlots[unboundIdx].commit
            pendingCommitSlots[unboundIdx].commit = PendingASRCommit(
                utteranceID: old.utteranceID,
                telemetryUtteranceID: old.telemetryUtteranceID,
                itemID: itemID,
                commitMonotonicTime: old.commitMonotonicTime,
                connectionGeneration: old.connectionGeneration,
                deadlineSeconds: old.deadlineSeconds,
                commitReason: old.commitReason
            )
            utteranceAliasMap.store(
                serverItemID: itemID,
                utteranceID: pendingCommitSlots[unboundIdx].context.utteranceID
            )
        }
        while committedItemIDs.count > Self.maxTrackedCommittedItemIDs {
            let evicted = committedItemIDs.removeFirst()
            if let idx = pendingCommitSlots.firstIndex(where: { $0.boundItemID == evicted }) {
                let slot = pendingCommitSlots.remove(at: idx)
                slot.deadlineTask?.cancel()
            }
        }
    }

    private func removeCommittedItemID(_ itemID: String) {
        if let idx = committedItemIDs.firstIndex(of: itemID) {
            committedItemIDs.remove(at: idx)
        }
    }

    private func consumeCompletedItem(
        from json: [String: Any],
        maxFallbackSequenceExclusive: UInt64? = nil
    ) -> (itemID: String, slot: PendingCommitSlot?) {
        let itemID: String
        if let explicitID = json["item_id"] as? String, !explicitID.isEmpty {
            removeCommittedItemID(explicitID)
            itemID = explicitID
        } else if !committedItemIDs.isEmpty {
            itemID = committedItemIDs.removeFirst()
        } else {
            itemID = lastCommittedItemID ?? ""
        }

        if !itemID.isEmpty,
           let slot = removePendingCommitSlot(
               matchingItemID: itemID,
               fallbackUnboundOldest: true,
               maxFallbackSequenceExclusive: maxFallbackSequenceExclusive
           ) {
            utteranceAliasMap.store(serverItemID: itemID, utteranceID: slot.context.utteranceID)
            return (itemID, slot)
        }
        if itemID.isEmpty,
           let slot = removeOldestPendingCommitSlot(
               unboundOnly: false,
               maxSequenceExclusive: maxFallbackSequenceExclusive
           ) {
            return (itemID, slot)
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
        // Bare Azure resource prefix such as "example-resource".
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
