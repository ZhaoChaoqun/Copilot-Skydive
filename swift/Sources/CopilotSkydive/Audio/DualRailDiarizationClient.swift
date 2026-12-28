import Foundation

// MARK: - Dual-Rail Diarization Protocol Models (`mai-transcribe-2` / `mai-transcribe-2.5`)

/// Output metadata selectors supported by Voice Live standalone transcription `session.include`.
public enum DualRailIncludeSelector: String, CaseIterable, Codable, Sendable, Equatable, Hashable {
    case segments = "item.input_audio_transcription.segments"
    case phrases = "item.input_audio_transcription.phrases"
}

/// Optional caller-supplied inline speaker reference (explicit opt-in ONLY, never persisted to disk).
/// Matches Voice Live standalone transcription contract: 1.5-5s 16 kHz mono PCM16 encoded as
/// `data:audio/pcm;base64,<...>`.
public struct DualRailSpeakerReference: Sendable, Equatable {
    public let id: String
    public let name: String?
    public let pcm16At16k: Data

    public init(id: String, name: String? = nil, pcm16At16k: Data) {
        self.id = id
        self.name = name
        self.pcm16At16k = pcm16At16k
    }

    public func toWireObject() -> [String: Any] {
        var obj: [String: Any] = [
            "id": id,
            "audio": "data:audio/pcm;base64,\(pcm16At16k.base64EncodedString())"
        ]
        if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            obj["name"] = name
        }
        return obj
    }
}

/// Configuration for the opt-in selective Dual-Rail cloud diarization client (`mai-transcribe-2` / `mai-transcribe-2.5`).
public struct DualRailDiarizationConfiguration: Sendable, Equatable {
    public static let defaultModel = "mai-transcribe-2"
    public static let defaultSampleRate = 16_000
    public static let defaultChunkBytes = 6_400 // 200 ms @ 16 kHz PCM16 mono
    public static let defaultRequestTimeoutSeconds: Double = 15.0

    public var enabled: Bool
    public var model: String
    public var endpoint: String?
    public var language: String?
    public var sampleRate: Int
    public var apiVersion: String
    public var diarization: Bool
    public var crossRequestSpeakerTracking: Bool?
    public var speakerReferences: [DualRailSpeakerReference]?
    public var include: [DualRailIncludeSelector]
    public var keywords: [String]
    public var chunkBytes: Int
    public var requestTimeoutSeconds: Double

    public init(
        enabled: Bool = false,
        model: String = DualRailDiarizationConfiguration.defaultModel,
        endpoint: String? = nil,
        language: String? = nil,
        sampleRate: Int = DualRailDiarizationConfiguration.defaultSampleRate,
        apiVersion: String = "v1",
        diarization: Bool = true,
        crossRequestSpeakerTracking: Bool? = nil,
        speakerReferences: [DualRailSpeakerReference]? = nil,
        include: [DualRailIncludeSelector] = [.segments, .phrases],
        keywords: [String] = [],
        chunkBytes: Int = DualRailDiarizationConfiguration.defaultChunkBytes,
        requestTimeoutSeconds: Double = DualRailDiarizationConfiguration.defaultRequestTimeoutSeconds
    ) {
        self.enabled = enabled
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = trimmedModel.isEmpty ? Self.defaultModel : trimmedModel
        let trimmedEndpoint = endpoint?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.endpoint = (trimmedEndpoint?.isEmpty == false) ? trimmedEndpoint : nil
        let trimmedLang = language?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.language = (trimmedLang?.isEmpty == false) ? trimmedLang : nil
        self.sampleRate = (sampleRate == 8_000 || sampleRate == 16_000 || sampleRate == 24_000)
            ? sampleRate
            : Self.defaultSampleRate
        self.apiVersion = apiVersion
        self.diarization = diarization
        self.crossRequestSpeakerTracking = crossRequestSpeakerTracking
        self.speakerReferences = speakerReferences
        self.include = include
        self.keywords = keywords
        self.chunkBytes = max(640, chunkBytes)
        self.requestTimeoutSeconds = (requestTimeoutSeconds.isFinite && requestTimeoutSeconds > 0)
            ? requestTimeoutSeconds
            : Self.defaultRequestTimeoutSeconds
    }

    public static func from(config: EnvConfig) -> DualRailDiarizationConfiguration {
        DualRailDiarizationConfiguration(
            enabled: config.dualRailDiarizationEnabled,
            model: config.dualRailModel,
            endpoint: config.dualRailEndpoint,
            language: config.transcriptionLanguage,
            sampleRate: Self.defaultSampleRate,
            diarization: true,
            crossRequestSpeakerTracking: nil,
            speakerReferences: nil,
            include: [.segments, .phrases],
            keywords: config.dualRailKeywords
        )
    }
}

// MARK: - Strict Selective Trigger Gate

/// Pure selective trigger policy deciding whether a committed utterance should fan out to the
/// cloud `mai-transcribe-2` diarization truth rail.
///
/// Hard invariants:
/// - Default OFF (`enabled == false` -> never triggers).
/// - NEVER triggers when already auto-degraded for the session (`isDegradedForSession == true`).
/// - NEVER triggers on urgent brake phrases (`isUrgentBrake == true`).
/// - NEVER triggers on `< 1.5s` (`< 1500 ms`) short turns.
/// - Triggers ONLY when `mode == .meetingAssist` OR (`voicedMs >= 2000 && localOverlapDetected == true`).
public struct DualRailTriggerPolicy: Sendable, Equatable {
    public static let minShortTurnGuardMs: Int = 1_500
    public static let minOverlapVoicedMs: Int = 2_000

    public static func shouldTrigger(
        enabled: Bool,
        isDegradedForSession: Bool = false,
        mode: VoiceInteractionMode,
        voicedMs: Int,
        localOverlapDetected: Bool,
        isUrgentBrake: Bool
    ) -> Bool {
        guard enabled,
              !isDegradedForSession,
              !isUrgentBrake,
              voicedMs >= minShortTurnGuardMs else {
            return false
        }
        if mode == .meetingAssist {
            return true
        }
        return voicedMs >= minOverlapVoicedMs && localOverlapDetected
    }
}

// MARK: - Parsed Diarization Segments & Result

/// Single speaker-attributed segment parsed from `conversation.item.input_audio_transcription.completed`.
public struct DiarizedTranscriptSegment: Sendable, Equatable, Codable {
    public let id: String?
    public let speaker: String
    public let start: Double
    public let end: Double
    public let text: String

    public init(id: String? = nil, speaker: String, start: Double, end: Double, text: String) {
        self.id = id
        self.speaker = speaker
        self.start = start
        self.end = end
        self.text = text
    }
}

/// Optional word/phrase timing entry parsed from `phrases` in `conversation.item.input_audio_transcription.completed`.
public struct DiarizedTranscriptPhrase: Sendable, Equatable, Codable {
    public let speaker: String?
    public let text: String
    public let offsetMilliseconds: Int
    public let durationMilliseconds: Int
    public let locale: String?

    public init(
        speaker: String? = nil,
        text: String,
        offsetMilliseconds: Int,
        durationMilliseconds: Int,
        locale: String? = nil
    ) {
        self.speaker = speaker
        self.text = text
        self.offsetMilliseconds = offsetMilliseconds
        self.durationMilliseconds = durationMilliseconds
        self.locale = locale
    }
}

/// Structured result returned by `DualRailDiarizationClient` after `input_audio_buffer.commit`.
public struct DualRailDiarizationResult: Sendable, Equatable {
    public let itemID: String
    public let transcript: String
    public let segments: [DiarizedTranscriptSegment]
    public let phrases: [DiarizedTranscriptPhrase]
    public let audioStartMs: Int?
    public let audioEndMs: Int?
    public let usageSeconds: Double?

    public init(
        itemID: String,
        transcript: String,
        segments: [DiarizedTranscriptSegment],
        phrases: [DiarizedTranscriptPhrase] = [],
        audioStartMs: Int? = nil,
        audioEndMs: Int? = nil,
        usageSeconds: Double? = nil
    ) {
        self.itemID = itemID
        self.transcript = transcript
        self.segments = segments
        self.phrases = phrases
        self.audioStartMs = audioStartMs
        self.audioEndMs = audioEndMs
        self.usageSeconds = usageSeconds
    }

    /// Unique speakers ordered by first appearance in `segments`.
    public var orderedSpeakers: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for seg in segments where !seg.speaker.isEmpty {
            if seen.insert(seg.speaker).inserted {
                result.append(seg.speaker)
            }
        }
        return result
    }

    /// Compact multi-speaker representation (`"[speaker_1] ... / [speaker_2] ..."`).
    public var formattedMultiSpeakerTranscript: String {
        guard !segments.isEmpty else { return transcript }
        return segments
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { "[\($0.speaker)] \($0.text.trimmingCharacters(in: .whitespacesAndNewlines))" }
            .joined(separator: " / ")
    }
}

// MARK: - Injectable WebSocket Transport Closure

/// Lightweight text-frame WebSocket connection abstraction allowing 100% deterministic unit tests
/// without live Azure network connections.
public struct DualRailTransportConnection: Sendable {
    public let sendText: @Sendable (String) async throws -> Void
    public let receiveText: @Sendable () async throws -> String
    public let close: @Sendable () async -> Void

    public init(
        sendText: @escaping @Sendable (String) async throws -> Void,
        receiveText: @escaping @Sendable () async throws -> String,
        close: @escaping @Sendable () async -> Void
    ) {
        self.sendText = sendText
        self.receiveText = receiveText
        self.close = close
    }
}

public typealias DualRailTransportFactory = @Sendable (URL, [String: String]) async throws -> DualRailTransportConnection

// MARK: - DualRailDiarizationClient

/// Opt-in selective Cloud Truth Rail client implementing Voice Live standalone transcription
/// (`api-version=v1&intent=transcription`) for `mai-transcribe-2` / `mai-transcribe-2.5` diarization.
///
/// Key guarantees:
/// - Strict selective trigger gating via `DualRailTriggerPolicy` (default OFF; never fires on `< 1.5s` or urgent brakes).
/// - Never blocks or disrupts the fast streaming ASR rail.
/// - Graceful session-scoped auto-degrade on `diarization_not_supported` / `invalid_include_configuration`
///   with a single `voice.dual_rail_degraded` telemetry event and zero infinite retries.
public actor DualRailDiarizationClient {
    /// Server error codes indicating the selected region/backend does not support requested diarization
    /// or include selectors -> latch permanent session degradation without throwing or retrying.
    public static let autoDegradeErrorCodes: Set<String> = [
        "diarization_not_supported",
        "invalid_include_configuration",
        "transcription_upstream_not_configured",
        "invalid_input_audio_transcription_model"
    ]

    public let configuration: DualRailDiarizationConfiguration
    private let config: EnvConfig
    private let auth: AuthProvider
    private let headersOverride: (@Sendable () async throws -> [String: String])?
    private let transportFactory: DualRailTransportFactory
    private let telemetry: TelemetryLogger

    public private(set) var isDegradedForSession: Bool = false
    public private(set) var degradedReason: String?
    public private(set) var degradationEventCount: Int = 0
    public private(set) var requestCount: Int = 0

    public init(
        config: EnvConfig = .shared,
        configuration: DualRailDiarizationConfiguration? = nil,
        auth: AuthProvider? = nil,
        headersOverride: (@Sendable () async throws -> [String: String])? = nil,
        transportFactory: DualRailTransportFactory? = nil,
        telemetry: TelemetryLogger = .shared
    ) {
        self.config = config
        self.configuration = configuration ?? DualRailDiarizationConfiguration.from(config: config)
        self.auth = auth ?? AuthProvider(config: config)
        self.headersOverride = headersOverride
        self.transportFactory = transportFactory ?? Self.liveTransportFactory
        self.telemetry = telemetry
    }

    // MARK: - Wire Protocol Builders & Parsers

    /// Builds the exact Voice Live standalone transcription WebSocket URL
    /// (`wss://<resource>.cognitiveservices.azure.com/voice-live/realtime?api-version=v1&intent=transcription`),
    /// honoring `configuration.endpoint` > `config.dualRailEndpoint` > `config.azureEndpoint`.
    public static func buildWebSocketURL(
        config: EnvConfig = .shared,
        configuration: DualRailDiarizationConfiguration
    ) throws -> URL {
        let resolvedEndpoint = configuration.endpoint ?? config.dualRailEndpoint
        return try AzureTranscriptionClient.buildWebSocketURL(
            config: config,
            endpoint: resolvedEndpoint,
            customURL: nil,
            apiVersion: configuration.apiVersion
        )
    }

    /// Builds the exact Voice Live standalone `session.update` payload for `mai-transcribe-2` / `mai-transcribe-2.5`.
    public static func makeSessionUpdatePayload(
        configuration: DualRailDiarizationConfiguration,
        sampleRateOverride: Int? = nil
    ) -> [String: Any] {
        let effectiveRate: Int = {
            if let override = sampleRateOverride,
               override == 8_000 || override == 16_000 || override == 24_000 {
                return override
            }
            return configuration.sampleRate
        }()

        var transcription: [String: Any] = [
            "model": configuration.model,
            "diarization": configuration.diarization
        ]

        if let lang = configuration.language?.trimmingCharacters(in: .whitespacesAndNewlines),
           !lang.isEmpty,
           !lang.contains(",") {
            transcription["language"] = lang
        }

        // Honor explicit caller privacy opt-out: when `crossRequestSpeakerTracking == false`,
        // NEVER silently flip it to `true` — omit `speaker_references` instead.
        if configuration.crossRequestSpeakerTracking == false {
            transcription["cross_request_speaker_tracking"] = false
        } else {
            if let tracking = configuration.crossRequestSpeakerTracking {
                transcription["cross_request_speaker_tracking"] = tracking
            }
            if let refs = configuration.speakerReferences, !refs.isEmpty {
                transcription["speaker_references"] = Array(refs.prefix(10)).map { $0.toWireObject() }
            }
        }

        // Sanitize keywords per Voice Live standalone MAI limits (no commas, <= 50 chars each).
        let maxKeywords = configuration.model.contains("2.5") ? 10_000 : 200
        let sanitizedKeywords: [String] = configuration.keywords
            .map { $0.replacingOccurrences(of: ",", with: " ").trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { String($0.prefix(50)) }
        if !sanitizedKeywords.isEmpty {
            transcription["keywords"] = Array(sanitizedKeywords.prefix(maxKeywords))
        }

        var sessionObj: [String: Any] = [
            "type": "transcription",
            "audio": [
                "input": [
                    "format": [
                        "type": "audio/pcm",
                        "rate": effectiveRate
                    ],
                    "transcription": transcription,
                    "turn_detection": NSNull()
                ]
            ]
        ]

        if !configuration.include.isEmpty {
            sessionObj["include"] = configuration.include.map(\.rawValue)
        }

        return [
            "type": "session.update",
            "session": sessionObj
        ]
    }

    /// Parses `conversation.item.input_audio_transcription.completed` including multi-speaker `segments` and `phrases`.
    public static func parseCompletedEvent(_ object: [String: Any]) -> DualRailDiarizationResult? {
        guard (object["type"] as? String) == "conversation.item.input_audio_transcription.completed" else {
            return nil
        }

        let itemID = (object["item_id"] as? String) ?? ""
        let transcript = (object["transcript"] as? String) ?? ""
        let audioStartMs = intValue(object["audio_start_ms"])
        let audioEndMs = intValue(object["audio_end_ms"])
        let usageSeconds: Double? = {
            if let usage = object["usage"] as? [String: Any] {
                return doubleValue(usage["seconds"])
            }
            return nil
        }()

        var parsedSegments: [DiarizedTranscriptSegment] = []
        if let rawSegments = object["segments"] as? [[String: Any]] {
            for seg in rawSegments {
                let text = (seg["text"] as? String) ?? ""
                let speaker = (seg["speaker"] as? String)
                    ?? (seg["speaker_id"] as? String)
                    ?? (seg["speakerId"] as? String)
                    ?? (seg["speaker_label"] as? String)
                    ?? "speaker_unknown"
                let start: Double = doubleValue(seg["start"])
                    ?? doubleValue(seg["start_seconds"])
                    ?? (doubleValue(seg["offset_milliseconds"]).map { $0 / 1000.0 })
                    ?? 0.0
                let end: Double = doubleValue(seg["end"])
                    ?? doubleValue(seg["end_seconds"])
                    ?? {
                        if let off = doubleValue(seg["offset_milliseconds"]),
                           let dur = doubleValue(seg["duration_milliseconds"]) {
                            return (off + dur) / 1000.0
                        }
                        return start
                    }()
                parsedSegments.append(
                    DiarizedTranscriptSegment(
                        id: seg["id"] as? String,
                        speaker: speaker,
                        start: start,
                        end: max(start, end),
                        text: text
                    )
                )
            }
        }

        var parsedPhrases: [DiarizedTranscriptPhrase] = []
        if let rawPhrases = object["phrases"] as? [[String: Any]] {
            for phrase in rawPhrases {
                let text = (phrase["text"] as? String) ?? ""
                let offsetMs = intValue(phrase["offset_milliseconds"]) ?? 0
                let durationMs = intValue(phrase["duration_milliseconds"]) ?? 0
                let speaker = (phrase["speaker"] as? String)
                    ?? (phrase["speaker_id"] as? String)
                let locale = phrase["locale"] as? String
                parsedPhrases.append(
                    DiarizedTranscriptPhrase(
                        speaker: speaker,
                        text: text,
                        offsetMilliseconds: offsetMs,
                        durationMilliseconds: durationMs,
                        locale: locale
                    )
                )
            }
        }

        return DualRailDiarizationResult(
            itemID: itemID,
            transcript: transcript,
            segments: parsedSegments,
            phrases: parsedPhrases,
            audioStartMs: audioStartMs,
            audioEndMs: audioEndMs,
            usageSeconds: usageSeconds
        )
    }

    // MARK: - Selective Diarization Execution

    /// Evaluates `DualRailTriggerPolicy` and, ONLY when triggered, executes a single non-disruptive
    /// standalone `mai-transcribe-2` diarization turn.
    ///
    /// - Returns `nil` cleanly (never throws) when gated off, auto-degraded, or encountering a backend error.
    public func diarizeIfTriggered(
        pcmData: Data,
        sampleRate: Int = 24_000,
        mode: VoiceInteractionMode,
        voicedMs: Int,
        localOverlapDetected: Bool,
        isUrgentBrake: Bool
    ) async -> DualRailDiarizationResult? {
        guard DualRailTriggerPolicy.shouldTrigger(
            enabled: configuration.enabled,
            isDegradedForSession: isDegradedForSession,
            mode: mode,
            voicedMs: voicedMs,
            localOverlapDetected: localOverlapDetected,
            isUrgentBrake: isUrgentBrake
        ) else {
            return nil
        }
        guard !pcmData.isEmpty else { return nil }

        return await performDiarizationTurn(pcmData: pcmData, inputSampleRate: sampleRate)
    }

    /// Resets session degradation latch (e.g. when starting a fresh session after changing endpoint).
    public func resetSessionDegradation() {
        isDegradedForSession = false
        degradedReason = nil
    }

    // MARK: - Private Turn Runner

    private func performDiarizationTurn(
        pcmData: Data,
        inputSampleRate: Int
    ) async -> DualRailDiarizationResult? {
        guard !isDegradedForSession else { return nil }

        let url: URL
        let headers: [String: String]
        do {
            url = try Self.buildWebSocketURL(config: config, configuration: configuration)
            if let headersOverride {
                headers = try await headersOverride()
            } else {
                headers = try await auth.azureHeaders()
            }
        } catch {
            telemetry.logEvent("voice.dual_rail_skipped", fields: [
                "reason": "endpoint_or_auth_unavailable",
                "model": configuration.model,
                "error_code": Self.structuredErrorCode(from: error)
            ])
            return nil
        }

        let wireSampleRate: Int = (inputSampleRate == 8_000 || inputSampleRate == 16_000 || inputSampleRate == 24_000)
            ? inputSampleRate
            : configuration.sampleRate

        let connection: DualRailTransportConnection
        do {
            connection = try await transportFactory(url, headers)
        } catch {
            telemetry.logEvent("voice.dual_rail_error", fields: [
                "stage": "connect",
                "model": configuration.model,
                "error_code": Self.structuredErrorCode(from: error)
            ])
            return nil
        }

        requestCount += 1
        let timeoutNs = UInt64(max(0.5, configuration.requestTimeoutSeconds) * 1_000_000_000.0)
        let timeoutWatchdog = Task {
            try? await Task.sleep(nanoseconds: timeoutNs)
            guard !Task.isCancelled else { return }
            await connection.close()
        }
        defer {
            timeoutWatchdog.cancel()
            Task { await connection.close() }
        }

        do {
            // 1. Wait for `session.created` (or handle an immediate server error).
            var sentUpdate = false
            var sessionReady = false
            let sessionUpdateJSON = try Self.encodeJSONString(
                Self.makeSessionUpdatePayload(configuration: configuration, sampleRateOverride: wireSampleRate)
            )

            while !sessionReady {
                let raw = try await connection.receiveText()
                guard let obj = Self.decodeJSONObject(raw),
                      let eventType = obj["type"] as? String else {
                    continue
                }
                if eventType == "session.created" {
                    if !sentUpdate {
                        try await connection.sendText(sessionUpdateJSON)
                        sentUpdate = true
                    }
                } else if eventType == "session.updated" {
                    sessionReady = true
                } else if let err = Self.extractError(from: obj) {
                    handleServerError(code: err.code, httpStatus: err.httpStatus)
                    return nil
                }
            }

            // 2. Append raw PCM16 chunks + explicit `input_audio_buffer.commit`.
            let chunkBytes = max(640, configuration.chunkBytes)
            var offset = 0
            while offset < pcmData.count {
                let end = min(pcmData.count, offset + chunkBytes)
                let slice = pcmData.subdata(in: offset..<end)
                let appendJSON = try Self.encodeJSONString([
                    "type": "input_audio_buffer.append",
                    "audio": slice.base64EncodedString()
                ])
                try await connection.sendText(appendJSON)
                offset = end
            }

            let commitJSON = try Self.encodeJSONString(["type": "input_audio_buffer.commit"])
            try await connection.sendText(commitJSON)

            // 3. Read events until `conversation.item.input_audio_transcription.completed` or error.
            while true {
                let raw = try await connection.receiveText()
                guard let obj = Self.decodeJSONObject(raw),
                      let eventType = obj["type"] as? String else {
                    continue
                }
                if eventType == "conversation.item.input_audio_transcription.completed",
                   let result = Self.parseCompletedEvent(obj) {
                    telemetry.logEvent("voice.dual_rail_completed", fields: [
                        "model": configuration.model,
                        "segment_count": result.segments.count,
                        "speaker_count": result.orderedSpeakers.count,
                        "phrase_count": result.phrases.count
                    ])
                    return result
                }
                if let err = Self.extractError(from: obj) {
                    handleServerError(code: err.code, httpStatus: err.httpStatus)
                    return nil
                }
            }
        } catch {
            telemetry.logEvent("voice.dual_rail_error", fields: [
                "stage": "turn",
                "model": configuration.model,
                "error_code": Self.structuredErrorCode(from: error)
            ])
            return nil
        }
    }

    /// Logs strictly structured error code / HTTP status (never raw server message strings).
    private func handleServerError(code: String?, httpStatus: Int?) {
        let normalizedCode = code?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let normalizedCode, Self.autoDegradeErrorCodes.contains(normalizedCode) {
            if !isDegradedForSession {
                isDegradedForSession = true
                degradedReason = normalizedCode
                degradationEventCount += 1
                var fields: [String: Any] = [
                    "reason": normalizedCode,
                    "model": configuration.model
                ]
                if let httpStatus {
                    fields["http_status"] = httpStatus
                }
                telemetry.logEvent("voice.dual_rail_degraded", fields: fields)
            }
            return
        }

        var fields: [String: Any] = [
            "code": normalizedCode ?? "unknown",
            "model": configuration.model
        ]
        if let httpStatus {
            fields["http_status"] = httpStatus
        }
        telemetry.logEvent("voice.dual_rail_error", fields: fields)
    }

    private static func structuredErrorCode(from error: Error) -> String {
        if let urlError = error as? URLError {
            return "url_error_\(urlError.errorCode)"
        }
        if let txError = error as? AzureTranscriptionError {
            switch txError {
            case .missingEndpoint: return "missing_endpoint"
            case .invalidURL: return "invalid_url"
            case .notConnected: return "not_connected"
            case .handshakeTimeout: return "handshake_timeout"
            case .serverError(let code, _): return code ?? "server_error"
            }
        }
        let nsErr = error as NSError
        return "\(nsErr.domain):\(nsErr.code)"
    }

    // MARK: - Live URLSessionWebSocketTask Transport

    private static let liveTransportFactory: DualRailTransportFactory = { url, headers in
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        for (k, v) in headers {
            request.setValue(v, forHTTPHeaderField: k)
        }
        let session = URLSession(configuration: .default)
        let ws = session.webSocketTask(with: request)
        ws.maximumMessageSize = 16 * 1024 * 1024
        ws.resume()

        return DualRailTransportConnection(
            sendText: { text in
                try await ws.send(.string(text))
            },
            receiveText: {
                let message = try await ws.receive()
                switch message {
                case .string(let s):
                    return s
                case .data(let d):
                    return String(data: d, encoding: .utf8) ?? ""
                @unknown default:
                    return ""
                }
            },
            close: {
                ws.cancel(with: .normalClosure, reason: nil)
                session.invalidateAndCancel()
            }
        )
    }

    // MARK: - JSON Helpers

    private static func encodeJSONString(_ obj: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    private static func decodeJSONObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    private static func extractError(from obj: [String: Any]) -> (code: String?, httpStatus: Int?)? {
        let type = (obj["type"] as? String) ?? ""
        guard type == "error" || type == "conversation.item.input_audio_transcription.failed" else {
            return nil
        }
        if let errObj = obj["error"] as? [String: Any] {
            let code = errObj["code"] as? String
            let status = intValue(errObj["status"]) ?? intValue(errObj["http_status"])
            return (code, status)
        }
        let code = obj["code"] as? String
        let status = intValue(obj["status"]) ?? intValue(obj["http_status"])
        return (code, status)
    }

    private static func doubleValue(_ raw: Any?) -> Double? {
        if let d = raw as? Double { return d.isFinite ? d : nil }
        if let f = raw as? Float { return f.isFinite ? Double(f) : nil }
        if let i = raw as? Int { return Double(i) }
        if let n = raw as? NSNumber {
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        return nil
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let i = raw as? Int { return i }
        if let d = raw as? Double, d.isFinite { return Int(d.rounded()) }
        if let n = raw as? NSNumber { return n.intValue }
        return nil
    }
}
