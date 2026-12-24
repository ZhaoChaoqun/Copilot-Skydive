import Foundation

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

public enum RealtimeEvent: Sendable {
    case connected(backend: String)
    case disconnected(reason: String)
    case speechStarted
    case speechStopped
    case userTranscript(String, isFinal: Bool, utteranceMetrics: SpeechUtteranceMetrics? = nil)
    case responseCreated
    case assistantTextDelta(String)
    case assistantTextDone(String)
    case responseDone
    case error(String)
}

/// Abstract multimodal transport implemented by `TerraVoiceDirectTransport` (primary) and
/// `TerraResponsesClient` (direct Responses SSE client), mockable in unit tests.
public protocol RealtimeTransport: Sendable {
    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async
    func connect() async throws
    func disconnect() async
    func connected() async -> Bool
    func appendAudioPCM16(_ pcmData: Data) async
    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws
    func sendUserText(_ text: String, attachedImages: [ScreenImageAttachment], triggerResponse: Bool) async throws
    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws
    func createResponse() async throws
    func cancelResponse() async
    /// Pops the real measured client-side endpointing latency (ms) associated with the most recent `.speechStopped` event, or `nil` when server-side VAD fired.
    nonisolated func consumeLastEndpointLatencyMs() -> Double?
    /// Registers an optional lightweight callback notified when voice transcription enters or exits silent `.dormant` mode.
    func setDormancyHandler(_ handler: @escaping @Sendable (Bool) -> Void) async
    /// Immediately disconnects the voice transcription WebSocket (if active) without disconnecting
    /// or resetting the Responses reasoning transport or conversation history.
    func stopVoiceTranscription() async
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
    func sendUserText(_ text: String, attachedImages: [ScreenImageAttachment], triggerResponse: Bool) async throws {
        try await sendUserText(text, attachedJPEG: attachedImages.last?.jpegData, triggerResponse: triggerResponse)
    }

    nonisolated func consumeLastEndpointLatencyMs() -> Double? { nil }
    func setDormancyHandler(_ handler: @escaping @Sendable (Bool) -> Void) async {}
    func stopVoiceTranscription() async {}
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
