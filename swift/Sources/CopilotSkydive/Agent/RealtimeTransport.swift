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
    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws
    func createResponse() async throws
    func cancelResponse() async
    /// Pops the real measured client-side endpointing latency (ms) associated with the most recent `.speechStopped` event, or `nil` when server-side VAD fired.
    nonisolated func consumeLastEndpointLatencyMs() -> Double?
}

/// Default no-op implementations so transport mocks keep compiling cleanly.
public extension RealtimeTransport {
    nonisolated func consumeLastEndpointLatencyMs() -> Double? { nil }
}
