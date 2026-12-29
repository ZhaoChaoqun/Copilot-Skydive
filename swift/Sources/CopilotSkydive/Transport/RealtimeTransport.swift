import Foundation
import os

/// Cross-actor atomic dispatch state shared between `DesktopSession` and `RealtimeTransport`
/// for one speculative attempt, ensuring exact `request_dispatched` accounting across actor hops.
public final class SpeculativeAttemptState: @unchecked Sendable {
    private enum Phase { case pending, dispatched, cancelled }
    private let state = OSAllocatedUnfairLock(initialState: Phase.pending)

    public init() {}
    public var wasDispatched: Bool { state.withLock { $0 == .dispatched } }
    public var isCancelled: Bool { state.withLock { $0 == .cancelled } }

    public func tryMarkDispatched() -> Bool {
        state.withLock { phase in
            if phase == .cancelled { return false }
            phase = .dispatched
            return true
        }
    }

    public func cancelAndQueryDispatched() -> Bool {
        state.withLock { phase in
            if phase == .dispatched { return true }
            phase = .cancelled
            return false
        }
    }
}

/// Single image attachment carried in a multimodal user turn (with optional per-image caption
/// and optional pruned-placeholder anchor used when screenshot pruning is configured).
public struct ScreenImageAttachment: Sendable, Equatable {
    public let jpegData: Data
    public let caption: String?
    public let pruneMarker: String?

    public init(jpegData: Data, caption: String? = nil, pruneMarker: String? = nil) {
        self.jpegData = jpegData
        self.caption = caption
        self.pruneMarker = pruneMarker
    }
}

/// Token usage snapshot carried out of a pre-completed speculative response so `DesktopSession`
/// logs `responses.usage` ONLY after passing all cancel/mute/epoch adoption guards and officially
/// allocating the adopted turn + round (`turn`, `round`, `call_id`).
public struct SpeculativeUsageSnapshot: Sendable, Equatable {
    public let model: String
    public let reasoningEffort: String
    public let inputTokens: Int
    public let cachedTokens: Int
    public let outputTokens: Int
    public let reasoningTokens: Int
    public let activeImageCount: Int?

    public init(
        model: String,
        reasoningEffort: String,
        inputTokens: Int,
        cachedTokens: Int,
        outputTokens: Int,
        reasoningTokens: Int,
        activeImageCount: Int? = nil
    ) {
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.inputTokens = inputTokens
        self.cachedTokens = cachedTokens
        self.outputTokens = outputTokens
        self.reasoningTokens = reasoningTokens
        self.activeImageCount = activeImageCount
    }
}

/// Buffered SSE snapshot handed off atomically when an isolated speculative response
/// passes the Final Verification Gate and promotes into the active formal turn.
public struct SpeculativePromotionSnapshot: Sendable, Equatable {
    public let id: UUID
    public let receivedResponseCreated: Bool
    public let bufferedDeltas: [String]
    public let fullAssistantTextIfNoDeltas: String?
    public let isCompleted: Bool
    public let isIncomplete: Bool
    /// Monotonic response stream generation bound to this promoted stream on the transport,
    /// allowing `DesktopSession` to drop late events from superseded turns deterministically.
    public let responseGeneration: UInt64?
    /// Usage payload recorded if the speculative response already finished before promotion.
    public let completedUsage: SpeculativeUsageSnapshot?

    public init(
        id: UUID,
        receivedResponseCreated: Bool,
        bufferedDeltas: [String],
        fullAssistantTextIfNoDeltas: String? = nil,
        isCompleted: Bool,
        isIncomplete: Bool = false,
        responseGeneration: UInt64? = nil,
        completedUsage: SpeculativeUsageSnapshot? = nil
    ) {
        self.id = id
        self.receivedResponseCreated = receivedResponseCreated
        self.bufferedDeltas = bufferedDeltas
        self.fullAssistantTextIfNoDeltas = fullAssistantTextIfNoDeltas
        self.isCompleted = isCompleted
        self.isIncomplete = isIncomplete
        self.responseGeneration = responseGeneration
        self.completedUsage = completedUsage
    }

    public var bufferedCharCount: Int {
        let deltaChars = bufferedDeltas.reduce(0) { $0 + $1.count }
        if deltaChars > 0 { return deltaChars }
        return fullAssistantTextIfNoDeltas?.count ?? 0
    }
}

/// Result of attempting to promote an isolated speculative response into the formal turn.
public enum SpeculativePromotionResult: Sendable, Equatable {
    case promoted(SpeculativePromotionSnapshot)
    case failed(reason: String)
}

/// Classifies why a started speech utterance ended without a final transcript so `DesktopSession`
/// releases a commit barrier ONLY on confirmed benign local discards and fails closed on ASR failures.
public enum SpeechDiscardReason: String, Sendable, Equatable {
    case shortBurst
    case farField
    case cleared
    case commitFailed
    case serverError
    case disconnected

    public var allowsCommitRelease: Bool {
        switch self {
        case .shortBurst, .farField, .cleared:
            return true
        case .commitFailed, .serverError, .disconnected:
            return false
        }
    }
}

public enum RealtimeEvent: Sendable {
    case connected(backend: String)
    case disconnected(reason: String)
    case speechStarted
    case speechStopped
    /// Terminal for the contextual utterance ID only; no final transcript will follow.
    case speechDiscarded(reason: SpeechDiscardReason = .shortBurst)
    case asrCommitTimedOut(utteranceID: String?, itemID: String?, connectionGeneration: UInt64)
    case stablePartialTranscript(String, utteranceMetrics: SpeechUtteranceMetrics? = nil, itemID: String? = nil)
    case userTranscript(String, isFinal: Bool, utteranceMetrics: SpeechUtteranceMetrics? = nil, itemID: String? = nil)
    case responseCreated
    case assistantTextDelta(String)
    case assistantTextDone(String)
    case responseDone
    case responseIncomplete
    case error(String)

    public static let transcriptionErrorPrefix = "Transcription error:"
    public static let transcriptionConnectErrorPrefix = "Transcription connect error:"

    public static func isTranscriptionErrorMessage(_ message: String) -> Bool {
        message.hasPrefix(transcriptionErrorPrefix) || message.hasPrefix(transcriptionConnectErrorPrefix)
    }

    public static func isTranscriptionConnectErrorMessage(_ message: String) -> Bool {
        message.hasPrefix(transcriptionConnectErrorPrefix)
    }
}

/// Abstract multimodal transport implemented by `ResponsesVoiceDirectTransport` (primary) and
/// `ResponsesClient` (direct Responses SSE client), mockable in unit tests.
public protocol RealtimeTransport: Sendable {
    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async
    /// Registers a generation-aware event handler receiving `(event, responseGeneration)`.
    /// Response stream events from generation-tracked transports carry their exact monotonic
    /// `responseGeneration` so `DesktopSession` can drop stale events from superseded turns deterministically.
    func setVersionedEventHandler(_ handler: @escaping @Sendable (RealtimeEvent, UInt64?) -> Void) async
    /// Registers a full-context event handler receiving `(event, responseGeneration, telemetryUtteranceID)`.
    /// Voice events carry their immutable ASR-allocated `telemetryUtteranceID` across async boundaries.
    func setContextualEventHandler(_ handler: @escaping @Sendable (RealtimeEvent, UInt64?, String?) -> Void) async
    /// Synchronously allocates a fresh monotonic response stream generation token, or returns `nil`
    /// for stateless/legacy mocks that do not tag response events with generations.
    nonisolated func reserveResponseGeneration() -> UInt64?
    func connect() async throws
    func disconnect() async
    func connected() async -> Bool
    func appendAudioPCM16(_ pcmData: Data) async
    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws
    func sendUserText(_ text: String, attachedImages: [ScreenImageAttachment], triggerResponse: Bool) async throws
    func sendUserText(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        triggerResponse: Bool,
        responseGeneration: UInt64?
    ) async throws
    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws
    func createResponse() async throws
    func cancelResponse() async
    /// Pops the real measured client-side endpointing latency (ms) associated with the most recent `.speechStopped` event, or `nil` when server-side VAD fired.
    nonisolated func consumeLastEndpointLatencyMs() -> Double?
    /// Peeks the acoustic utterance metrics associated with the most recent `.speechStopped` event, if available.
    nonisolated func lastSpeechStoppedUtteranceMetrics() -> SpeechUtteranceMetrics?
    /// Peeks the utterance/item identifier associated with the most recent `.speechStopped` event, if available.
    nonisolated func lastSpeechStoppedItemID() -> String?
    /// Peeks the exact commit-time partial snapshot captured at `.speechStopped` for `utteranceID` (`""` when empty, `nil` when unavailable or mismatched).
    nonisolated func lastSpeechStoppedPartialTranscript(forUtteranceID utteranceID: String) -> String?
    /// Whether this transport already emits `voice.partial_clause_timeline` telemetry from its underlying ASR client.
    nonisolated var emitsPartialClauseTimelineTelemetry: Bool { get }
    /// Whether this transport supports isolated speculative responses (`startSpeculativeResponse` / `promoteSpeculativeResponse` / `discardSpeculativeResponse`).
    nonisolated var supportsSpeculativeResponses: Bool { get }
    /// Current transport gate (rate-limit cooldown or retained image count), if speculation should be skipped.
    nonisolated var speculativeSkipReason: String? { get }
    /// Shared rate-limit gate owned by this transport, if any, so auxiliary services can share cooldown state.
    nonisolated var rateLimitGate: ResponsesRateLimitGate? { get }
    /// Pure read-only check whether the transport's currently synced Tier-1 picture geometry already matches
    /// the given frame geometry, so speculative launches never mutate live instructions or reset the server chain.
    func matchesSyncedPictureGeometry(
        pictureWidth: Int,
        pictureHeight: Int,
        displayPointsPerPixel: Double,
        cursorSpeedPreset: CursorSpeedPreset
    ) async -> Bool
    /// Launches an isolated speculative response from an immutable snapshot of the current conversation
    /// without mutating formal conversation history or emitting formal events.
    func startSpeculativeResponse(_ text: String, attachedJPEG: Data?) async -> UUID?
    func startSpeculativeResponse(_ text: String, attachedImages: [ScreenImageAttachment]) async -> UUID?
    func startSpeculativeResponse(_ text: String, attachedImages: [ScreenImageAttachment], utteranceID: String?, attempt: SpeculativeAttemptState?) async -> UUID?
    /// Atomically commits an unpromoted speculative response into formal conversation state and
    /// adopts its live stream / completion state.
    func promoteSpeculativeResponse(id: UUID) async -> SpeculativePromotionResult
    /// Aborts a prepared promotion strictly before adoption (`confirmPromotedSpeculativeAdoption`).
    func abortSpeculativePromotion(id: UUID, responseGeneration: UInt64?) async
    /// Cancels and discards an unpromoted speculative response, leaving formal conversation state untouched.
    func discardSpeculativeResponse(id: UUID) async
    /// Cancels a previously promoted speculative response ONLY if it is still the active stream (by `id`),
    /// guaranteeing late cancellation cleanup from a superseded turn never cancels a newer Turn B.
    func cancelPromotedSpeculativeResponse(id: UUID) async
    /// Binds a promoted in-flight speculative response generation to its formally adopted `(turn, round, callID)`
    /// and flushes any completion usage buffered before adoption finished.
    nonisolated func confirmPromotedSpeculativeAdoption(
        responseGeneration: UInt64,
        turn: Int,
        round: Int,
        callID: String
    )
    /// Marks a promoted in-flight speculative response generation as aborted before adoption and flushes
    /// any buffered completion usage as unpromoted (`turn: 0, speculative: true, promoted: false`).
    nonisolated func abortPromotedSpeculativeAdoption(responseGeneration: UInt64)
    /// Registers an optional lightweight callback notified when voice transcription enters or exits silent `.dormant` mode.
    func setDormancyHandler(_ handler: @escaping @Sendable (Bool) -> Void) async
    /// Immediately disconnects the voice transcription WebSocket (if active) without disconnecting
    /// or resetting the Responses reasoning transport or conversation history.
    func stopVoiceTranscription() async
    /// Clears any in-progress local VAD / tentative continuation buffer and uncommitted server audio
    /// (for example when muting mid-utterance) without tearing down the transcription WebSocket.
    func clearVoiceAudioBuffer() async
    /// Compacts committed history at the end of a user turn, after all continuations.
    func compactAfterCompletedTurn() async
    /// Runs an isolated, non-mutating visual KV Prompt Cache warmup for a static speech-start
    /// screenshot (`store: false`, exact prefix alignment through `input_image`).
    @discardableResult
    func prewarmVisualKVCache(jpegData: Data, frameHash: String?) async -> ResponsesKVWarmupOutcome
    /// Cancels any in-flight visual KV Prompt Cache warmup cleanly without mutating conversation state.
    func cancelVisualKVWarmup() async
    /// Resets conversation history and server response chain state (optional; no-op for stateless mocks).
    func resetConversation(rotateCacheKey: Bool) async
    /// Synchronizes Tier-1 system instructions with actual captured frame geometry.
    /// Returns the updated system prompt character count, or `nil` when not supported by the transport.
    @discardableResult
    func syncPictureGeometry(
        pictureWidth: Int,
        pictureHeight: Int,
        displayPointsPerPixel: Double,
        cursorSpeedPreset: CursorSpeedPreset
    ) async -> Int?
}

/// Default implementations so single-image transport mocks keep compiling cleanly.
public extension RealtimeTransport {
    func setVersionedEventHandler(_ handler: @escaping @Sendable (RealtimeEvent, UInt64?) -> Void) async {
        await setEventHandler { event in
            handler(event, nil)
        }
    }

    func setContextualEventHandler(_ handler: @escaping @Sendable (RealtimeEvent, UInt64?, String?) -> Void) async {
        await setVersionedEventHandler { event, generation in
            handler(event, generation, nil)
        }
    }

    nonisolated func reserveResponseGeneration() -> UInt64? { nil }

    func sendUserText(_ text: String, attachedImages: [ScreenImageAttachment], triggerResponse: Bool) async throws {
        try await sendUserText(text, attachedJPEG: attachedImages.last?.jpegData, triggerResponse: triggerResponse)
    }

    func sendUserText(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        triggerResponse: Bool,
        responseGeneration: UInt64?
    ) async throws {
        _ = responseGeneration
        try await sendUserText(text, attachedImages: attachedImages, triggerResponse: triggerResponse)
    }

    nonisolated func consumeLastEndpointLatencyMs() -> Double? { nil }
    nonisolated func lastSpeechStoppedUtteranceMetrics() -> SpeechUtteranceMetrics? { nil }
    nonisolated func lastSpeechStoppedItemID() -> String? { nil }
    nonisolated func lastSpeechStoppedPartialTranscript(forUtteranceID utteranceID: String) -> String? { nil }
    nonisolated var emitsPartialClauseTimelineTelemetry: Bool { false }
    nonisolated var supportsSpeculativeResponses: Bool { false }
    nonisolated var speculativeSkipReason: String? { nil }
    nonisolated var rateLimitGate: ResponsesRateLimitGate? { nil }

    func matchesSyncedPictureGeometry(
        pictureWidth: Int,
        pictureHeight: Int,
        displayPointsPerPixel: Double,
        cursorSpeedPreset: CursorSpeedPreset
    ) async -> Bool {
        true
    }

    func startSpeculativeResponse(_ text: String, attachedJPEG: Data?) async -> UUID? {
        let images = attachedJPEG.flatMap { $0.isEmpty ? nil : [ScreenImageAttachment(jpegData: $0)] } ?? []
        return await startSpeculativeResponse(text, attachedImages: images)
    }

    func startSpeculativeResponse(_ text: String, attachedImages: [ScreenImageAttachment]) async -> UUID? {
        nil
    }

    func startSpeculativeResponse(_ text: String, attachedImages: [ScreenImageAttachment], utteranceID: String?, attempt: SpeculativeAttemptState?) async -> UUID? {
        guard attempt?.isCancelled != true else { return nil }
        let id = await startSpeculativeResponse(text, attachedImages: attachedImages)
        if id != nil { _ = attempt?.tryMarkDispatched() }
        return id
    }

    func promoteSpeculativeResponse(id: UUID) async -> SpeculativePromotionResult { .failed(reason: "unsupported") }

    func abortSpeculativePromotion(id: UUID, responseGeneration: UInt64?) async {
        if let responseGeneration { abortPromotedSpeculativeAdoption(responseGeneration: responseGeneration) }
        await cancelPromotedSpeculativeResponse(id: id)
    }

    func discardSpeculativeResponse(id: UUID) async {}
    func cancelPromotedSpeculativeResponse(id: UUID) async {}
    nonisolated func confirmPromotedSpeculativeAdoption(
        responseGeneration: UInt64,
        turn: Int,
        round: Int,
        callID: String
    ) {}
    nonisolated func abortPromotedSpeculativeAdoption(responseGeneration: UInt64) {}
    func setDormancyHandler(_ handler: @escaping @Sendable (Bool) -> Void) async {}
    func stopVoiceTranscription() async {}
    func clearVoiceAudioBuffer() async {}
    func compactAfterCompletedTurn() async {}
    @discardableResult
    func prewarmVisualKVCache(jpegData: Data, frameHash: String?) async -> ResponsesKVWarmupOutcome {
        .skippedDisabled
    }
    func cancelVisualKVWarmup() async {}
    func resetConversation(rotateCacheKey: Bool) async {}

    func resetConversation() async {
        await resetConversation(rotateCacheKey: false)
    }

    @discardableResult
    func syncPictureGeometry(
        pictureWidth: Int,
        pictureHeight: Int,
        displayPointsPerPixel: Double,
        cursorSpeedPreset: CursorSpeedPreset
    ) async -> Int? {
        nil
    }
}
