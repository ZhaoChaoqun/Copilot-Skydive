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
        idleDormancySeconds: Double = 60.0,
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
        idleDormancySeconds: Double = 60.0,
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

/// Protocol abstraction for standalone transcription clients (allows mocking in session orchestrators).
public protocol AzureTranscriptionTransport: Sendable {
    func setEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent) -> Void) async
    /// Registers a context-aware handler receiving `(event, telemetryUtteranceID)` so each voice
    /// event carries its immutable ASR-allocated utterance ID across async boundaries.
    func setContextualEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent, String?) -> Void) async
    func connect() async throws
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
    /// Returns the runtime-active VAD telemetry tag (e.g. `"silero_vad"`, `"silero_vad+smart_turn"`,
    /// `"client_energy"`, `"client_energy+smart_turn"`, `"azure_semantic_vad"`, `"server_vad"`, `"manual"`),
    /// or `nil` when the transport does not expose runtime detector state.
    func activeVADMode() async -> String?
    /// Registers an optional lightweight callback fired when the transcription transport transitions
    /// into or out of silent `.dormant` mode without emitting noisy protocol events.
    func setDormancyHandler(_ handler: @escaping @Sendable (Bool) -> Void) async
}

public extension AzureTranscriptionTransport {
    func setContextualEventHandler(_ handler: @escaping @Sendable (AzureTranscriptionEvent, String?) -> Void) async {
        await setEventHandler { event in
            handler(event, nil)
        }
    }

    nonisolated func consumeLastEndpointLatencyMs() -> Double? { nil }
    nonisolated func lastSpeechStoppedItemID() -> String? { nil }
    nonisolated func lastSpeechStoppedPartialTranscript(forUtteranceID utteranceID: String) -> String? { nil }
    nonisolated func resolveUtteranceID(forCompletedItemID itemID: String) -> String? {
        itemID.isEmpty ? nil : itemID
    }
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
/// to evaluate zero-cost Shadow Mode partial speculation when the final transcript arrives.
public struct PartialASRShadowSnapshot: Sendable, Equatable {
    public let lastVoicedFrameAt: TimeInterval?
    public let smartTurnCommitAt: TimeInterval?
    public let firstStablePartialAt: TimeInterval?
    public let partialTranscript: String?
    public let firstStablePartial: String?
    public let stoppedLatestPartial: String?
    public let stablePartialRevised: Bool

    public init(
        lastVoicedFrameAt: TimeInterval? = nil,
        smartTurnCommitAt: TimeInterval? = nil,
        firstStablePartialAt: TimeInterval? = nil,
        partialTranscript: String? = nil,
        firstStablePartial: String? = nil,
        stoppedLatestPartial: String? = nil,
        stablePartialRevised: Bool = false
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
    }

    public func withCommitTimestamp(_ commitAt: TimeInterval) -> PartialASRShadowSnapshot {
        PartialASRShadowSnapshot(
            lastVoicedFrameAt: lastVoicedFrameAt,
            smartTurnCommitAt: commitAt,
            firstStablePartialAt: firstStablePartialAt,
            firstStablePartial: firstStablePartial,
            stoppedLatestPartial: stoppedLatestPartial,
            stablePartialRevised: stablePartialRevised
        )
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
        case audio(Data)
        /// Already-VAD-processed audio (pre-roll + speech frames) queued during dormant wake-up;
        /// flushed directly via `sendAudioAppend` without running `vad.process` a second time.
        case rawAudio(Data)
        case commit(
            metrics: SpeechUtteranceMetrics?,
            shadowSnapshot: PartialASRShadowSnapshot?,
            telemetryUtteranceID: String? = nil,
            commitReason: String? = nil
        )
        case clear
    }

    private struct CommittedTurnContext: Sendable {
        let utteranceID: String
        let telemetryUtteranceID: String?
        let metrics: SpeechUtteranceMetrics?
        let shadowSnapshot: PartialASRShadowSnapshot?
    }

    private struct PendingCommitSlot {
        let token: UUID
        var commit: PendingASRCommit
        let context: CommittedTurnContext
        var deadlineTask: Task<Void, Never>?

        var boundItemID: String? { commit.itemID }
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
        var lastVoicedFrameAt: TimeInterval?
        var latestPartialText: String?
        var latestItemID: String?
        var lastPartialNormalized: String?
        var lastPartialChangedAt: TimeInterval?
        var firstStablePartialAt: TimeInterval?
        var stablePartialText: String?
        var stablePartialNormalized: String?
        var stablePartialRevised: Bool = false
        var partialBuffer = StreamingPartialTranscriptBuffer()

        var hasData: Bool {
            lastVoicedFrameAt != nil || latestPartialText != nil || !partialBuffer.isEmpty
        }

        mutating func reset() {
            lastVoicedFrameAt = nil
            latestPartialText = nil
            latestItemID = nil
            lastPartialNormalized = nil
            lastPartialChangedAt = nil
            firstStablePartialAt = nil
            stablePartialText = nil
            stablePartialNormalized = nil
            stablePartialRevised = false
            partialBuffer.reset()
        }

        mutating func recordVoicedFrame(at now: TimeInterval) {
            lastVoicedFrameAt = now
            // Resuming speech invalidates any earlier mid-sentence pause stability.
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
            trailingSilenceMs: Double
        ) -> String? {
            if let itemID, !itemID.isEmpty {
                latestItemID = itemID
            }
            let combined = partialBuffer.applyIntermediate(text)
            return applyPartialText(combined, at: now, trailingSilenceMs: trailingSilenceMs)
        }

        @discardableResult
        mutating func recordDelta(
            _ delta: String,
            itemID: String? = nil,
            at now: TimeInterval,
            trailingSilenceMs: Double
        ) -> String? {
            if let itemID, !itemID.isEmpty {
                latestItemID = itemID
            }
            let combined = partialBuffer.applyDelta(delta)
            return applyPartialText(combined, at: now, trailingSilenceMs: trailingSilenceMs)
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
                stablePartialRevised: stablePartialRevised
            )
            reset()
            return snapshot
        }

        private mutating func applyPartialText(
            _ text: String,
            at now: TimeInterval,
            trailingSilenceMs: Double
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
            latestPartialText = trimmed
            if normalized != lastPartialNormalized {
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
    private var pendingActions: [PendingAction] = []
    private var committedItemIDs: [String] = []
    private var recentlyFinishedItemIDs: [String] = []
    private var pendingCommitSlots: [PendingCommitSlot] = []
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
        receiveLoopTask?.cancel()
        reconnectTask?.cancel()
        for slot in pendingCommitSlots {
            slot.deadlineTask?.cancel()
        }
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
        return resolved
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
        for case .commit(_, _, let uid, _) in pendingActions {
            notifySpeechDiscarded(uid, reason: reason)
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

    public func currentHandshakeState() -> HandshakeState {
        handshakeState
    }

    public func totalReconnectCount() -> Int {
        reconnectCount
    }

    public func currentConnectionGeneration() -> UInt64 {
        connectionGeneration
    }

    public func pendingASRCommits() -> [PendingASRCommit] {
        pendingCommitSlots.map(\.commit)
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
        reconnectTask?.cancel()
        reconnectTask = nil
        wakingFromDormant = false
        teardownConnection(emitDisconnectedReason: nil, discardReason: .disconnected)
        explicitlyDisconnected = false
        confirmedModel = configuration.model
        vad.reset()

        try await openWebSocketConnection()
    }

    @discardableResult
    private func allocateConnectionGeneration() -> UInt64 {
        connectionGeneration &+= 1
        activeConnectionGeneration = connectionGeneration
        return connectionGeneration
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
            _ = allocateConnectionGeneration()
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
        reconnectTask?.cancel()
        reconnectTask = nil
        wakingFromDormant = false
        serverVADSpeechActive = false
        teardownConnection(emitDisconnectedReason: nil, discardReason: .cleared)
    }

    /// Updates session configuration; sends a fresh `session.update` immediately if already ready.
    public func updateSession(_ newConfiguration: AzureTranscriptionConfiguration) async throws {
        self.configuration = newConfiguration
        self.vad = HybridVoiceActivityDetector(
            configuration: Self.resolveVADConfiguration(newConfiguration.vadConfiguration, envConfig: config),
            predictor: newConfiguration.turnDetectionMode.serverVADEnabled ? nil : turnPredictor,
            speechDetector: speechDetector
        )
        serverVADSpeechActive = false
        clearCommitTrackingState(reason: .disconnected)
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
            let now = nowProvider()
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

    /// Clears any uncommitted audio on the server (`{"type": "input_audio_buffer.clear"}`) and resets local VAD.
    public func clearAudioBuffer() async throws {
        vad.reset()
        serverVADSpeechActive = false
        discardActiveSpeech(reason: .cleared)
        if handshakeState == .ready && !isFlushingPending {
            try await sendJSON(["type": "input_audio_buffer.clear"])
            resetIdleDormancyTimer()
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
        guard configuration.turnDetectionMode == .clientEnergyVAD else { return }
        let now = nowProvider()
        let trailingBeforeForce = vad.trailingSilenceMs
        let decision = vad.forceEndTurn()

        let ready = handshakeState == .ready && !isFlushingPending
        if decision.shouldClearBuffer {
            let discardedTelemetryUID = activeTelemetryUtteranceID
            discardActiveSpeech(reason: Self.localVADDiscardReason(for: decision))
            if let shadowTelemetry = decision.smartTurnShadowTelemetry {
                logSmartTurnShadowTelemetry(
                    shadowTelemetry,
                    outcome: "flush_discard",
                    telemetryUtteranceID: discardedTelemetryUID
                )
            }
            logDiscardedUtterance(decision, reason: "flush_turn")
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
            discardActiveSpeech(reason: .commitFailed)
            return
        }

        activeShadow.checkPartialStability(now: now, trailingSilenceMs: trailingBeforeForce)
        let shadowItemID = activeShadow.latestItemID
        let preCommitSnapshot = activeShadow.makePreCommitSnapshotAndReset()
        let committedTelemetryUID = activeTelemetryUtteranceID
        activeTelemetryUtteranceID = nil
        if let shadowTelemetry = decision.smartTurnShadowTelemetry {
            logSmartTurnShadowTelemetry(
                shadowTelemetry,
                outcome: "flush_commit",
                telemetryUtteranceID: committedTelemetryUID
            )
        }
        let utteranceID: String?
        if ready {
            utteranceID = try await sendCommit(
                metrics: decision.utteranceMetrics,
                preCommitSnapshot: preCommitSnapshot,
                preferredItemID: shadowItemID,
                telemetryUtteranceID: committedTelemetryUID,
                commitReason: "flush"
            )
            resetIdleDormancyTimer()
        } else {
            utteranceID = nil
            pendingActions.append(.commit(
                metrics: decision.utteranceMetrics,
                shadowSnapshot: preCommitSnapshot,
                telemetryUtteranceID: committedTelemetryUID,
                commitReason: "flush"
            ))
        }
        notifySpeechStopped(
            endpointLatencyMs: decision.endpointLatencyMs,
            metrics: decision.utteranceMetrics,
            utteranceID: utteranceID,
            stoppedPartial: preCommitSnapshot.stoppedLatestPartial,
            telemetryUtteranceID: committedTelemetryUID
        )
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
            wakingFromDormant = false
            handshakeState = .ready
            explicitlyDisconnected = false
            if wasDormant {
                dormancyHandler?(false)
            }
            resumeAllReadyWaiters()
            if !wasReady {
                emitEvent(.connected(model: confirmedModel))
            }
            await flushPendingActions()
            scheduleIdleDormancyTimerIfNeeded()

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
            let parsedIntermediate: String?
            if let explicitIntermediate = json["intermediate"] as? String {
                // Voice Live v1 wire field (`intermediate`): preserve non-empty text verbatim
                // (including leading spaces such as " safari" after delta "open"), and preserve
                // explicit "" (or whitespace-only) as "" so it clears the provisional suffix
                // while retaining `confirmedPrefix`.
                let isWhitespaceOnly = explicitIntermediate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                parsedIntermediate = isWhitespaceOnly ? "" : explicitIntermediate
            } else if let fallback = (json["transcript"] as? String)
                ?? (json["delta"] as? String)
                ?? (json["text"] as? String) {
                let trimmed = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
                parsedIntermediate = trimmed.isEmpty ? nil : trimmed
            } else {
                parsedIntermediate = nil
            }
            if let intermediateText = parsedIntermediate {
                let rawItemID = (json["item_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let itemID = (rawItemID?.isEmpty == false) ? rawItemID : nil
                if !shouldDropStalePartialEvent(itemID: itemID) {
                    var newlyStabilizedPartial: String? = nil
                    if isShadowTrackingActive && !isStaleCommittedItemID(itemID) {
                        let now = nowProvider()
                        newlyStabilizedPartial = activeShadow.recordIntermediate(
                            intermediateText,
                            itemID: itemID,
                            at: now,
                            trailingSilenceMs: currentTrailingSilenceMsForShadow(at: now)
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
            let deltaText = (json["delta"] as? String)
                ?? (json["transcript"] as? String)
            if let deltaText, !deltaText.isEmpty {
                let rawItemID = (json["item_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let itemID = (rawItemID?.isEmpty == false) ? rawItemID : nil
                if !shouldDropStalePartialEvent(itemID: itemID) {
                    var newlyStabilizedPartial: String? = nil
                    if isShadowTrackingActive && !isStaleCommittedItemID(itemID) {
                        let now = nowProvider()
                        newlyStabilizedPartial = activeShadow.recordDelta(
                            deltaText,
                            itemID: itemID,
                            at: now,
                            trailingSilenceMs: currentTrailingSilenceMsForShadow(at: now)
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

            let (itemID, turnContext) = consumeCompletedItem(from: json)
            consecutiveCommitTimeouts = 0
            timedOutCommitRecords.removeAll { $0.boundItemID == nil }
            if !itemID.isEmpty {
                recordFinishedItemID(itemID)
            }
            if turnContext == nil && !vad.isSpeaking && !serverVADSpeechActive {
                activeShadow.reset()
            }
            let completedUID = turnContext?.telemetryUtteranceID
            let trimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if let snapshot = turnContext?.shadowSnapshot {
                    let shadowEval = PartialASRShadowEvaluator.evaluate(
                        snapshot: snapshot,
                        finalTranscript: trimmed,
                        finalReceivedAt: completedAt
                    )
                    logPartialShadowEval(shadowEval, telemetryUtteranceID: completedUID)
                }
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
                resetIdleDormancyTimer()
            }

        case "conversation.item.input_audio_transcription.failed":
            var consumedCommit = false
            var failedContext: CommittedTurnContext? = nil
            let rawFailedItemID = (json["item_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let failedItemID = (rawFailedItemID?.isEmpty == false) ? rawFailedItemID : nil
            if consumeTimedOutRecordIfMatching(explicitItemID: failedItemID) != nil {
                if let failedItemID {
                    removeCommittedItemID(failedItemID)
                    recordFinishedItemID(failedItemID)
                }
                return
            }
            if let itemID = failedItemID {
                removeCommittedItemID(itemID)
                recordFinishedItemID(itemID)
                if let removed = removePendingCommitSlot(matchingItemID: itemID, fallbackUnboundOldest: true) {
                    failedContext = removed.context
                    consumedCommit = true
                }
            } else if let removed = removeOldestPendingCommitSlot(unboundOnly: false) {
                failedContext = removed.context
                consumedCommit = true
            }
            if !consumedCommit && !vad.isSpeaking && !serverVADSpeechActive {
                activeShadow.reset()
            }
            let (code, message) = extractErrorInfo(from: json, fallbackMessage: "Transcription failed")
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
        guard decision.didStartSpeech || !decision.chunksToSend.isEmpty || decision.didEndSpeech else {
            return false
        }
        if decision.didStartSpeech {
            emitEvent(.speechStarted, telemetryUtteranceID: startedTelemetryUID)
        }
        for chunk in decision.chunksToSend {
            enqueuePendingRawAudio(chunk)
        }
        if decision.shouldCommit {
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
        } else if decision.shouldClearBuffer {
            discardActiveSpeech(reason: Self.localVADDiscardReason(for: decision))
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
            _ = allocateConnectionGeneration()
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
        activeConnectionGeneration = nil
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
            case .commit(let queuedMetrics, let queuedSnapshot, let queuedTelemetryUID, let queuedCommitReason):
                let now = nowProvider()
                let resolvedCommitUID = queuedTelemetryUID ?? activeTelemetryUtteranceID
                if queuedTelemetryUID == nil {
                    activeTelemetryUtteranceID = nil
                }
                var metricsToSend = queuedMetrics
                var snapshotToSend = queuedSnapshot
                var stopLatencyToEmit: Double? = nil
                if queuedMetrics == nil && configuration.turnDetectionMode == .clientEnergyVAD && vad.isSpeaking {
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
                        commitReason: queuedCommitReason ?? "queued"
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
                    // Commit failed to transmit; rollback already cleared the FIFO slot.
                }
            case .clear:
                try? await sendJSON(["type": "input_audio_buffer.clear"])
            }
        }
    }

    private func processReadyAudioChunk(_ pcmData: Data) async {
        let now = nowProvider()
        switch configuration.turnDetectionMode {
        case .clientEnergyVAD:
            let decision = vad.process(pcmData)
            updateShadowStateForClientVADDecision(decision, at: now, notifyStablePartial: true)
            let preCommitSnapshot: PartialASRShadowSnapshot?
            let shadowItemID: String?
            if decision.shouldCommit {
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
            // activeTelemetryUtteranceID was already cleared above before any `await` suspension.
            if decision.shouldClearBuffer {
                activeShadow.reset()
                notifySpeechDiscarded(currentTelemetryUID, reason: Self.localVADDiscardReason(for: decision))
            }
            for chunk in decision.chunksToSend {
                await sendAudioAppend(chunk)
            }
            if decision.shouldCommit {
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
            } else if decision.shouldClearBuffer {
                // Short noise (< minSpeechMs) or far-field speech (< minUtterancePeakRMS):
                // clear server buffer and emit `.speechDiscarded` (already sent above) without `.speechStopped`.
                logDiscardedUtterance(decision, reason: "ready")
                try? await sendJSON(["type": "input_audio_buffer.clear"])
                resetIdleDormancyTimer()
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
            if idleDormancyTask == nil {
                scheduleIdleDormancyTimerIfNeeded()
            }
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
        if decision.didStartSpeech {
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
        pendingCommitSlots.append(
            PendingCommitSlot(
                token: token,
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

    private func removePendingCommitSlot(token: UUID) -> PendingCommitSlot? {
        guard let idx = pendingCommitSlots.firstIndex(where: { $0.token == token }) else {
            return nil
        }
        let slot = pendingCommitSlots.remove(at: idx)
        slot.deadlineTask?.cancel()
        return slot
    }

    private func removePendingCommitSlot(matchingItemID itemID: String, fallbackUnboundOldest: Bool) -> PendingCommitSlot? {
        if let exactIdx = pendingCommitSlots.firstIndex(where: {
            $0.boundItemID == itemID || $0.commit.utteranceID == itemID
        }) {
            let slot = pendingCommitSlots.remove(at: exactIdx)
            slot.deadlineTask?.cancel()
            return slot
        }
        if fallbackUnboundOldest {
            return removeOldestPendingCommitSlot(unboundOnly: true)
        }
        return nil
    }

    private func removeOldestPendingCommitSlot(unboundOnly: Bool) -> PendingCommitSlot? {
        let idx: Int?
        if unboundOnly {
            idx = pendingCommitSlots.firstIndex(where: { $0.boundItemID == nil })
        } else {
            idx = pendingCommitSlots.isEmpty ? nil : 0
        }
        guard let idx else { return nil }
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
        guard let slot = removePendingCommitSlot(token: token) else { return }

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

        emitEvent(
            .commitTimedOut(
                utteranceID: slot.commit.utteranceID,
                itemID: slot.boundItemID,
                connectionGeneration: slot.commit.connectionGeneration,
                elapsedMs: elapsedMs
            ),
            telemetryUtteranceID: slot.commit.telemetryUtteranceID
        )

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
                reason: reason,
                immediateFirstAttempt: true,
                fallbackDisconnectReason: "Failed to recover transcription connection after ASR commit stall"
            )
        }
    }

    private func cancelAndClearActivePendingCommits(forGeneration generation: UInt64, at now: TimeInterval) {
        var remaining: [PendingCommitSlot] = []
        for slot in pendingCommitSlots {
            if slot.commit.connectionGeneration == generation {
                slot.deadlineTask?.cancel()
                if let itemID = slot.boundItemID, !itemID.isEmpty {
                    removeCommittedItemID(itemID)
                    recordFinishedItemID(itemID)
                    recordTimedOutItemID(itemID)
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
    /// atomically with rollback if transmission throws, keeping FIFO alignment 1:1 with server commits.
    @discardableResult
    private func sendCommit(
        metrics: SpeechUtteranceMetrics?,
        preCommitSnapshot: PartialASRShadowSnapshot? = nil,
        preferredItemID: String? = nil,
        telemetryUtteranceID: String? = nil,
        commitReason: String? = nil
    ) async throws -> String {
        let token = UUID()
        let commitAt = nowProvider()
        let baseSnapshot = preCommitSnapshot ?? PartialASRShadowSnapshot()
        let snapshot = baseSnapshot.withCommitTimestamp(commitAt)
        let utteranceID = allocateUtteranceID(preferredServerItemID: preferredItemID)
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
        do {
            try await sendJSON(["type": "input_audio_buffer.commit"])
            lastSpeechStoppedItemIDBox.store(utteranceID)
            return utteranceID
        } catch {
            if let failed = removePendingCommitSlot(token: token) {
                notifySpeechDiscarded(failed.context.telemetryUtteranceID, reason: .commitFailed)
            }
            throw error
        }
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
        for slot in pendingCommitSlots {
            slot.deadlineTask?.cancel()
            notifySpeechDiscarded(slot.context.telemetryUtteranceID, reason: reason)
        }
        pendingCommitSlots.removeAll()
        // Preserve idle pre-roll, but never carry an abandoned utterance into a reconnect.
        if vad.isSpeaking { vad.reset() }
        discardActiveSpeech(reason: reason)
        committedItemIDs.removeAll()
        recentlyFinishedItemIDs.removeAll()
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
        serverVADSpeechActive = false
        closeWebSocketOnly()
        let wasDormant = (handshakeState == .dormant)
        handshakeState = .idle
        wakingFromDormant = false
        isFlushingPending = false
        discardPendingActions(reason: discardReason)
        clearCommitTrackingState(reason: discardReason)
        lastEndpointLatencyMs.store(nil)
        activeSessionID = nil
        vad.reset()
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

    private func consumeCompletedItem(from json: [String: Any]) -> (itemID: String, context: CommittedTurnContext?) {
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
           let slot = removePendingCommitSlot(matchingItemID: itemID, fallbackUnboundOldest: true) {
            utteranceAliasMap.store(serverItemID: itemID, utteranceID: slot.context.utteranceID)
            return (itemID, slot.context)
        }
        if itemID.isEmpty,
           let slot = removeOldestPendingCommitSlot(unboundOnly: false) {
            return (itemID, slot.context)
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
