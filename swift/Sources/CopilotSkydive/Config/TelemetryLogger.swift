import Foundation

/// Compact async buffered JSONL logger backed by a single serial I/O queue and persistent `FileHandle`.
public final class TelemetryLogger: @unchecked Sendable {
    public static let shared = TelemetryLogger()

    public static var isRunningUnderXCTest: Bool {
        if NSClassFromString("XCTestCase") != nil { return true }
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil
    }

    public let enabled: Bool
    public let keepText: Bool
    public let saveScreenshots: Bool
    public let sid: String
    public let fileURL: URL?
    public let framesDirURL: URL?

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.copilot.skydive.telemetry.io", qos: .utility)
    private let useAsyncIO: Bool
    private let sessionStartMonoNs: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    private let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private var fileHandle: FileHandle?
    private var turn: Int = 0
    private var turnStartTime: CFAbsoluteTime = 0
    private var seq: Int = 0
    private var utteranceSeq: Int = 0
    private var activeRound: Int = 0
    private var activeCallID: String? = nil
    private var screenshotNameCounts: [String: Int] = [:]

    public var currentTurn: Int { lock.withLock { turn } }
    public var currentLLMRoundContext: (round: Int, callID: String)? {
        lock.withLock {
            guard activeRound > 0, let cid = activeCallID else { return nil }
            return (activeRound, cid)
        }
    }

    public static func formatCallID(turn: Int, round: Int) -> String {
        String(format: "t%03d-r%02d", max(0, turn), max(1, round))
    }

    @discardableResult
    public func allocateVoiceUtteranceID() -> String {
        lock.withLock {
            utteranceSeq += 1
            return String(format: "u%03d", utteranceSeq)
        }
    }

    @discardableResult
    public func beginLLMRound(turnOverride: Int? = nil) -> (round: Int, callID: String) {
        lock.withLock {
            let effectiveTurn = turnOverride ?? turn
            activeRound += 1
            let cid = Self.formatCallID(turn: effectiveTurn, round: activeRound)
            activeCallID = cid
            return (activeRound, cid)
        }
    }

    public func clearActiveLLMRound() {
        lock.withLock {
            activeRound = 0
            activeCallID = nil
        }
    }

    public init(
        config: EnvConfig = .shared,
        directory: URL? = nil,
        enabledOverride: Bool? = nil,
        keepTextOverride: Bool? = nil,
        saveScreenshotsOverride: Bool? = nil,
        eventsFileURL: URL? = nil,
        asyncIOOverride: Bool? = nil
    ) {
        let defaultEnabled = (directory != nil || eventsFileURL != nil || config.telemetryDir != nil || !Self.isRunningUnderXCTest)
            ? config.telemetryEnabled
            : false
        self.enabled = enabledOverride ?? defaultEnabled
        self.keepText = keepTextOverride ?? config.telemetryKeepText
        self.saveScreenshots = saveScreenshotsOverride ?? (Self.isRunningUnderXCTest ? false : config.telemetrySaveScreenshots)
        self.useAsyncIO = asyncIOOverride ?? !Self.isRunningUnderXCTest
        self.sid = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()

        guard self.enabled else {
            self.fileURL = nil
            self.framesDirURL = nil
            return
        }

        let fm = FileManager.default
        if let explicit = eventsFileURL {
            let parent = explicit.deletingLastPathComponent()
            try? fm.createDirectory(at: parent, withIntermediateDirectories: true)
            let framesDir = parent.appendingPathComponent("frames", isDirectory: true)
            if self.saveScreenshots {
                try? fm.createDirectory(at: framesDir, withIntermediateDirectories: true)
            }
            self.fileURL = explicit
            self.framesDirURL = self.saveScreenshots ? framesDir : nil
        } else {
            let baseDir: URL = directory ?? {
                if let custom = config.telemetryDir, !custom.isEmpty {
                    return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
                }
                let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                    ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
                return appSupport.appendingPathComponent("CopilotSkydive/telemetry", isDirectory: true)
            }()
            try? fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
            let df = DateFormatter()
            df.dateFormat = "yyyyMMdd"
            let day = df.string(from: Date())
            self.fileURL = baseDir.appendingPathComponent("events-\(day).jsonl")
            let framesDir = baseDir.appendingPathComponent("frames-\(day)-\(self.sid)", isDirectory: true)
            if self.saveScreenshots {
                try? fm.createDirectory(at: framesDir, withIntermediateDirectories: true)
            }
            self.framesDirURL = self.saveScreenshots ? framesDir : nil
        }

        if let url = self.fileURL {
            if !fm.fileExists(atPath: url.path) {
                fm.createFile(atPath: url.path, contents: nil)
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                _ = try? handle.seekToEnd()
                self.fileHandle = handle
            }
        }
    }

    deinit {
        try? fileHandle?.close()
    }

    public func flush() {
        ioQueue.sync { [weak self] in
            try? self?.fileHandle?.synchronize()
        }
    }

    @discardableResult
    public func newTurn(
        source: String,
        prompt: String? = nil,
        frontmostApp: String? = nil,
        generation: UInt64? = nil,
        utteranceIDs: [String] = []
    ) -> Int {
        let nextTurn: Int = lock.withLock {
            turn += 1
            turnStartTime = CFAbsoluteTimeGetCurrent()
            activeRound = 0
            activeCallID = nil
            return turn
        }
        var fields: [String: Any] = ["source": source, "turn": nextTurn]
        if let app = frontmostApp, !app.isEmpty { fields["frontmost_app"] = app }
        if let p = prompt, !p.isEmpty { fields["prompt"] = keepText ? String(p.prefix(400)) : "<redacted:\(p.count)>" }
        if let generation { fields["generation"] = generation }
        if !utteranceIDs.isEmpty { fields["utterance_ids"] = utteranceIDs }
        logEvent("turn.start", fields: fields, turnOverride: nextTurn)
        return nextTurn
    }

    public func finishTurn(
        status: String = "completed",
        interrupted: Bool = false,
        error: String? = nil,
        generation: UInt64? = nil,
        turnOverride: Int? = nil
    ) {
        let elapsedMs: Double = lock.withLock {
            activeRound = 0
            activeCallID = nil
            return turnStartTime > 0 ? round((CFAbsoluteTimeGetCurrent() - turnStartTime) * 1000.0 * 10.0) / 10.0 : 0.0
        }
        var fields: [String: Any] = ["status": status, "interrupted": interrupted, "elapsed_ms": elapsedMs]
        if let error, !error.isEmpty { fields["error"] = String(error.prefix(300)) }
        if let generation { fields["generation"] = generation }
        logEvent("turn.end", fields: fields, turnOverride: turnOverride)
    }

    @discardableResult
    public func saveScreenshot(
        _ jpegData: Data,
        step: Int,
        action: String,
        round: Int? = nil,
        turnOverride: Int? = nil
    ) -> URL? {
        guard enabled, saveScreenshots, let dir = framesDirURL, !jpegData.isEmpty else { return nil }
        let safeAction = String(
            action.lowercased().map { $0.isLetter || $0.isNumber || $0 == "_" ? $0 : "_" }
                .prefix(24)
        )
        let name: String = lock.withLock {
            let effectiveTurn = turnOverride ?? turn
            let resolvedRound = round ?? (activeRound > 0 ? activeRound : nil)
            let baseName: String
            if let resolvedRound, resolvedRound > 1 {
                baseName = String(format: "t%03d-r%02d-s%03d-%@", effectiveTurn, resolvedRound, step, safeAction)
            } else {
                baseName = String(format: "t%03d-s%03d-%@", effectiveTurn, step, safeAction)
            }
            let seenCount = screenshotNameCounts[baseName, default: 0]
            screenshotNameCounts[baseName] = seenCount + 1
            return seenCount > 0 ? "\(baseName)-\(seenCount + 1).jpg" : "\(baseName).jpg"
        }
        let url = dir.appendingPathComponent(name)
        ioQueue.async {
            try? jpegData.write(to: url, options: .atomic)
        }
        return url
    }

    public func logSessionStart(
        backend: String,
        model: String,
        voiceHotkey: String,
        replyActionOrder: ReplyActionOrder = .actionBeforeReply,
        endpointHost: String? = nil,
        endpointSource: String? = nil
    ) {
        var fields: [String: Any] = [
            "backend": backend,
            "model": model,
            "voice_hotkey": voiceHotkey,
            "reply_action_order": replyActionOrder.rawValue
        ]
        if let endpointHost, !endpointHost.isEmpty {
            fields["endpoint_host"] = endpointHost
        }
        if let endpointSource, !endpointSource.isEmpty {
            fields["endpoint_source"] = endpointSource
        }
        logEvent("session.start", fields: fields)
    }

    private func sanitizeDiagnosticString(_ raw: String, maxLength: Int = 300) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(min(raw.unicodeScalars.count, maxLength))
        for scalar in raw.unicodeScalars {
            if out.count >= maxLength { break }
            if scalar.value < 0x20 || scalar.value == 0x7F {
                out.append(" ")
            } else {
                out.append(scalar)
            }
        }
        return String(out).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func logResponseTerminal(
        _ metadata: ResponseTerminalMetadata,
        round: Int? = nil,
        callID: String? = nil,
        turnOverride: Int? = nil,
        executedCommands: Int? = nil,
        superseded: Bool = false
    ) {
        let activeCtx = currentLLMRoundContext
        let resolvedRound = round ?? activeCtx?.round
        let resolvedCallID = callID ?? activeCtx?.callID
        var fields: [String: Any] = [
            "outcome": metadata.outcome.telemetryStatus,
            "has_refusal_content": metadata.hasRefusalContent,
            "usage_present": metadata.usagePresent,
            "input_tokens_present": metadata.inputTokensPresent,
            "output_tokens_present": metadata.outputTokensPresent,
            "first_delta_chars": metadata.firstDeltaChars,
            "delta_count": metadata.deltaCount,
            "total_text_chars": metadata.totalTextChars,
            "refusal_chars": metadata.refusalChars,
            "used_previous_response_id": metadata.usedPreviousResponseID,
            "transmitted_image_count": metadata.transmittedImageCount,
            "retained_image_count": metadata.retainedImageCount,
        ]
        if let reason = metadata.outcome.reasonDetail {
            let clean = sanitizeDiagnosticString(reason)
            if !clean.isEmpty { fields["outcome_reason"] = clean }
        }
        if let rid = metadata.responseID {
            let clean = sanitizeDiagnosticString(rid)
            if !clean.isEmpty { fields["response_id"] = clean }
        }
        if let status = metadata.responseStatus {
            let clean = sanitizeDiagnosticString(status)
            if !clean.isEmpty { fields["response_status"] = clean }
        }
        if let incompleteReason = metadata.incompleteReason {
            let clean = sanitizeDiagnosticString(incompleteReason)
            if !clean.isEmpty { fields["incomplete_reason"] = clean }
        }
        if let httpStatusCode = metadata.httpStatusCode {
            fields["http_status_code"] = httpStatusCode
        }
        if let requestID = metadata.requestID {
            let clean = sanitizeDiagnosticString(requestID)
            if !clean.isEmpty { fields["request_id"] = clean }
        }
        if !metadata.contentFilters.isEmpty {
            fields["content_filters"] = metadata.contentFilters.map {
                $0.telemetryDictionary { self.sanitizeDiagnosticString($0) }
            }
        }
        if !metadata.outputContentTypes.isEmpty {
            fields["output_content_types"] = metadata.outputContentTypes.map {
                sanitizeDiagnosticString($0, maxLength: 64)
            }
        }
        if let inputTokens = metadata.inputTokens {
            fields["input_tokens"] = inputTokens
        }
        if let outputTokens = metadata.outputTokens {
            fields["output_tokens"] = outputTokens
        }
        if let cachedTokens = metadata.cachedTokens {
            fields["cached_tokens"] = cachedTokens
        }
        if let reasoningTokens = metadata.reasoningTokens {
            fields["reasoning_tokens"] = reasoningTokens
        }
        if let executedCommands {
            fields["executed_commands"] = executedCommands
        }
        if superseded {
            fields["superseded"] = true
        }
        if let resolvedRound, resolvedRound > 0 {
            fields["round"] = resolvedRound
        }
        if let resolvedCallID, !resolvedCallID.isEmpty {
            fields["call_id"] = resolvedCallID
        }
        logEvent("response.terminal", fields: fields, turnOverride: turnOverride)
    }

    public func logResponsesUsage(
        model: String,
        reasoningEffort: String,
        inputTokens: Int,
        cachedTokens: Int,
        outputTokens: Int,
        reasoningTokens: Int,
        activeImageCount: Int? = nil,
        round: Int? = nil,
        callID: String? = nil,
        turnOverride: Int? = nil,
        includeActiveRoundContext: Bool = true,
        speculative: Bool? = nil,
        promoted: Bool? = nil
    ) {
        let activeCtx = includeActiveRoundContext ? currentLLMRoundContext : nil
        let resolvedRound = round ?? activeCtx?.round
        let resolvedCallID = callID ?? activeCtx?.callID
        var fields: [String: Any] = [
            "model": model,
            "reasoning_effort": reasoningEffort,
            "input_tokens": inputTokens,
            "cached_tokens": cachedTokens,
            "output_tokens": outputTokens,
            "reasoning_tokens": reasoningTokens
        ]
        if let activeImageCount {
            fields["active_image_count"] = activeImageCount
        }
        if let resolvedRound, resolvedRound > 0 {
            fields["round"] = resolvedRound
        }
        if let resolvedCallID, !resolvedCallID.isEmpty {
            fields["call_id"] = resolvedCallID
        }
        if let speculative {
            fields["speculative"] = speculative
        }
        if let promoted {
            fields["promoted"] = promoted
        }
        logEvent("responses.usage", fields: fields, turnOverride: turnOverride)
    }

    public func logProtocolTiming(
        stage: String,
        commandProtocol: String,
        latencyMs: Double,
        schemaPromptChars: Int,
        tool: String? = nil,
        round: Int? = nil,
        callID: String? = nil,
        turnOverride: Int? = nil
    ) {
        let activeCtx = currentLLMRoundContext
        let resolvedRound = round ?? activeCtx?.round
        let resolvedCallID = callID ?? activeCtx?.callID
        var fields: [String: Any] = [
            "stage": stage,
            "command_protocol": commandProtocol,
            "schema_prompt_chars": schemaPromptChars,
            stage == "first_token" ? "first_token_ms" : "first_command_dispatch_ms": roundValue(latencyMs)
        ]
        if let tool { fields["tool"] = tool }
        if let resolvedRound, resolvedRound > 0 { fields["round"] = resolvedRound }
        if let resolvedCallID, !resolvedCallID.isEmpty { fields["call_id"] = resolvedCallID }
        logEvent("protocol.ab_timing", fields: fields, turnOverride: turnOverride)
    }

    public func logUserInput(
        source: String,
        text: String,
        isFinal: Bool = true,
        inputStage: String? = nil,
        speechMs: Double? = nil
    ) {
        let resolvedStage = inputStage ?? (isFinal ? "final" : "early_partial")
        var fields: [String: Any] = [
            "source": source,
            "is_final": isFinal,
            "input_stage": resolvedStage,
            "text": keepText ? String(text.prefix(500)) : "<redacted:\(text.count)>"
        ]
        if let speechMs { fields["speech_ms"] = round(speechMs * 10.0) / 10.0 }
        logEvent("user.input", fields: fields)
    }

    public func logWSEvent(
        direction: String,
        eventType: String,
        fields: [String: Any] = [:],
        round: Int? = nil,
        callID: String? = nil,
        turnOverride: Int? = nil
    ) {
        var merged = fields
        merged["direction"] = direction
        merged["event_type"] = eventType
        if let round, round > 0, merged["round"] == nil {
            merged["round"] = round
        }
        if let callID, !callID.isEmpty, merged["call_id"] == nil {
            merged["call_id"] = callID
        }
        logEvent("ws.event", fields: merged, turnOverride: turnOverride)
    }

    public func logToolCall(
        step: Int,
        tool: String,
        ok: Bool,
        durationMs: Double,
        frontmostApp: String? = nil,
        screenChanged: Bool? = nil,
        screenshot: String? = nil,
        error: String? = nil,
        rawLine: String? = nil,
        argsJSON: String? = nil,
        screenPoint: CGPoint? = nil,
        generation: UInt64? = nil,
        composerHoldsKeyFocus: Bool? = nil,
        bundleID: String? = nil,
        round: Int? = nil,
        callID: String? = nil,
        turnOverride: Int? = nil
    ) {
        let activeCtx = currentLLMRoundContext
        let resolvedRound = round ?? activeCtx?.round
        let resolvedCallID = callID ?? activeCtx?.callID
        var fields: [String: Any] = [
            "step": step,
            "tool": tool,
            "ok": ok,
            "duration_ms": roundValue(durationMs)
        ]
        if let frontmostApp, !frontmostApp.isEmpty { fields["frontmost_app"] = frontmostApp }
        if let bundleID, !bundleID.isEmpty { fields["bundle_id"] = bundleID }
        if let screenChanged { fields["screen_changed"] = screenChanged }
        if let screenshot, !screenshot.isEmpty { fields["screenshot"] = screenshot }
        if let error, !error.isEmpty { fields["error"] = String(error.prefix(300)) }
        if let rawLine, !rawLine.isEmpty {
            fields["raw_line"] = keepText ? String(rawLine.prefix(400)) : "<redacted:\(rawLine.count)>"
        }
        if let argsJSON, !argsJSON.isEmpty {
            fields["args"] = keepText ? String(argsJSON.prefix(800)) : "<redacted:\(argsJSON.count)>"
        }
        if let pt = screenPoint, pt.x.isFinite, pt.y.isFinite {
            fields["screen_x"] = roundValue(Double(pt.x))
            fields["screen_y"] = roundValue(Double(pt.y))
        }
        if let generation { fields["generation"] = generation }
        if let composerHoldsKeyFocus { fields["composer_holds_key_focus"] = composerHoldsKeyFocus }
        if let resolvedRound, resolvedRound > 0 { fields["round"] = resolvedRound }
        if let resolvedCallID, !resolvedCallID.isEmpty { fields["call_id"] = resolvedCallID }
        logEvent("tool.call", fields: fields, turnOverride: turnOverride)
    }

    private func roundValue(_ value: Double) -> Double {
        Foundation.round(value * 10.0) / 10.0
    }

    public func logAssistantFirstToken(
        _ preview: String? = nil,
        round: Int? = nil,
        callID: String? = nil,
        turnOverride: Int? = nil
    ) {
        let activeCtx = currentLLMRoundContext
        let resolvedRound = round ?? activeCtx?.round
        let resolvedCallID = callID ?? activeCtx?.callID
        var fields: [String: Any] = [:]
        if let preview, !preview.isEmpty {
            fields["preview"] = keepText ? String(preview.prefix(120)) : "<redacted:\(preview.count)>"
        }
        if let resolvedRound, resolvedRound > 0 { fields["round"] = resolvedRound }
        if let resolvedCallID, !resolvedCallID.isEmpty { fields["call_id"] = resolvedCallID }
        logEvent("assistant.first_token", fields: fields, turnOverride: turnOverride)
    }

    public func logAssistantReply(
        _ text: String,
        round: Int? = nil,
        callID: String? = nil,
        turnOverride: Int? = nil
    ) {
        let activeCtx = currentLLMRoundContext
        let resolvedRound = round ?? activeCtx?.round
        let resolvedCallID = callID ?? activeCtx?.callID
        var fields: [String: Any] = [
            "text": keepText ? String(text.prefix(1200)) : "<redacted:\(text.count)>"
        ]
        if let resolvedRound, resolvedRound > 0 { fields["round"] = resolvedRound }
        if let resolvedCallID, !resolvedCallID.isEmpty { fields["call_id"] = resolvedCallID }
        logEvent("assistant.reply", fields: fields, turnOverride: turnOverride)
    }

    /// Logs the complete verbatim Wire output emitted by the model for a response
    /// (all command lines, prose lines, and patch blocks) so coordinate / syntax debugging
    /// never has to guess what the model actually emitted.
    public func logAssistantRawWire(
        _ rawWire: String,
        round: Int? = nil,
        callID: String? = nil,
        turnOverride: Int? = nil
    ) {
        guard !rawWire.isEmpty else { return }
        let activeCtx = currentLLMRoundContext
        let resolvedRound = round ?? activeCtx?.round
        let resolvedCallID = callID ?? activeCtx?.callID
        var fields: [String: Any] = [
            "chars": rawWire.count,
            "truncated": rawWire.count > 4000,
            "raw": keepText ? String(rawWire.prefix(4000)) : "<redacted:\(rawWire.count)>"
        ]
        if let resolvedRound, resolvedRound > 0 { fields["round"] = resolvedRound }
        if let resolvedCallID, !resolvedCallID.isEmpty { fields["call_id"] = resolvedCallID }
        logEvent("assistant.raw_wire", fields: fields, turnOverride: turnOverride)
    }

    /// Logs a command line rejected by `DesktopCommandSyntax` so diagnostics can immediately
    /// distinguish model syntax mistakes from parser misses or runtime execution failures.
    public func logWireParseError(rawLine: String, error: String) {
        logEvent("wire.parse_error", fields: [
            "raw_line": keepText ? String(rawLine.prefix(400)) : "<redacted:\(rawLine.count)>",
            "error": String(error.prefix(400))
        ])
    }

    public func logError(_ message: String, context: String = "") {
        var fields: [String: Any] = ["error": String(message.prefix(400))]
        if !context.isEmpty { fields["context"] = context }
        logEvent("error", fields: fields)
    }

    public func logEvent(
        _ name: String,
        fields: [String: Any] = [:],
        turnOverride: Int? = nil
    ) {
        guard enabled else { return }
        let capturedDate = Date()
        let capturedMonoNs = (fields["mono_ns"] as? UInt64) ?? clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let effectiveTurn = turnOverride ?? currentTurn
        let emitOnIOQueue: (TelemetryLogger) -> Void = { logger in
            var record = fields
            let sessionElapsedMs: Double = capturedMonoNs >= logger.sessionStartMonoNs
                ? Foundation.round((Double(capturedMonoNs - logger.sessionStartMonoNs) / 1_000_000.0) * 10.0) / 10.0
                : 0.0
            let nextSeq = logger.seq + 1
            record["ts"] = logger.isoFormatter.string(from: capturedDate)
            record["mono_ns"] = capturedMonoNs
            record["seq"] = nextSeq
            if record["elapsed_ms"] == nil {
                record["elapsed_ms"] = sessionElapsedMs
            } else if record["session_elapsed_ms"] == nil {
                record["session_elapsed_ms"] = sessionElapsedMs
            }
            record["sid"] = logger.sid
            record["turn"] = effectiveTurn
            record["name"] = name
            guard JSONSerialization.isValidJSONObject(record),
                  let data = try? JSONSerialization.data(withJSONObject: record) else { return }
            logger.seq = nextSeq
            var line = data
            line.append(0x0A)
            logger.fileHandle?.write(line)
        }
        if useAsyncIO {
            ioQueue.async { [weak self] in
                guard let self else { return }
                emitOnIOQueue(self)
            }
        } else {
            ioQueue.sync {
                emitOnIOQueue(self)
            }
        }
    }
}
