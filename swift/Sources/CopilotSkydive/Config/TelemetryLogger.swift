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
    private var fileHandle: FileHandle?
    private var turn: Int = 0
    private var turnStartTime: CFAbsoluteTime = 0

    public var currentTurn: Int { lock.withLock { turn } }

    public init(
        config: EnvConfig = .shared,
        directory: URL? = nil,
        enabledOverride: Bool? = nil,
        keepTextOverride: Bool? = nil,
        saveScreenshotsOverride: Bool? = nil,
        eventsFileURL: URL? = nil
    ) {
        let defaultEnabled = (directory != nil || eventsFileURL != nil || config.telemetryDir != nil || !Self.isRunningUnderXCTest)
            ? config.telemetryEnabled
            : false
        self.enabled = enabledOverride ?? defaultEnabled
        self.keepText = keepTextOverride ?? config.telemetryKeepText
        self.saveScreenshots = saveScreenshotsOverride ?? (Self.isRunningUnderXCTest ? false : config.telemetrySaveScreenshots)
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

    public func newTurn(
        source: String,
        prompt: String? = nil,
        frontmostApp: String? = nil,
        generation: UInt64? = nil
    ) {
        let nextTurn: Int = lock.withLock {
            turn += 1
            turnStartTime = CFAbsoluteTimeGetCurrent()
            return turn
        }
        var fields: [String: Any] = ["source": source, "turn": nextTurn]
        if let app = frontmostApp, !app.isEmpty { fields["frontmost_app"] = app }
        if let p = prompt, !p.isEmpty { fields["prompt"] = keepText ? String(p.prefix(400)) : "<redacted:\(p.count)>" }
        if let generation { fields["generation"] = generation }
        logEvent("turn.start", fields: fields)
    }

    public func finishTurn(
        status: String = "completed",
        interrupted: Bool = false,
        error: String? = nil,
        generation: UInt64? = nil
    ) {
        let elapsedMs: Double = lock.withLock {
            turnStartTime > 0 ? round((CFAbsoluteTimeGetCurrent() - turnStartTime) * 1000.0 * 10.0) / 10.0 : 0.0
        }
        var fields: [String: Any] = ["status": status, "interrupted": interrupted, "elapsed_ms": elapsedMs]
        if let error, !error.isEmpty { fields["error"] = String(error.prefix(300)) }
        if let generation { fields["generation"] = generation }
        logEvent("turn.end", fields: fields)
    }

    @discardableResult
    public func saveScreenshot(_ jpegData: Data, step: Int, action: String) -> URL? {
        guard enabled, saveScreenshots, let dir = framesDirURL, !jpegData.isEmpty else { return nil }
        let safeAction = action.lowercased().map { $0.isLetter || $0.isNumber || $0 == "_" ? $0 : "_" }
        let name = String(format: "t%03d-s%03d-%@.jpg", currentTurn, step, String(safeAction.prefix(24)))
        let url = dir.appendingPathComponent(name)
        ioQueue.async {
            try? jpegData.write(to: url, options: .atomic)
        }
        return url
    }

    public func logSessionStart(backend: String, model: String, voiceHotkey: String) {
        logEvent("session.start", fields: ["backend": backend, "model": model, "voice_hotkey": voiceHotkey])
    }

    public func logResponsesUsage(
        model: String,
        reasoningEffort: String,
        inputTokens: Int,
        cachedTokens: Int,
        outputTokens: Int,
        reasoningTokens: Int,
        activeImageCount: Int? = nil
    ) {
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
        logEvent("responses.usage", fields: fields)
    }

    public func logProtocolTiming(
        stage: String,
        commandProtocol: String,
        latencyMs: Double,
        schemaPromptChars: Int,
        tool: String? = nil
    ) {
        var fields: [String: Any] = [
            "stage": stage,
            "command_protocol": commandProtocol,
            "schema_prompt_chars": schemaPromptChars,
            stage == "first_token" ? "first_token_ms" : "first_command_dispatch_ms": round(latencyMs * 10.0) / 10.0
        ]
        if let tool { fields["tool"] = tool }
        logEvent("protocol.ab_timing", fields: fields)
    }

    public func logUserInput(source: String, text: String, isFinal: Bool = true, speechMs: Double? = nil) {
        var fields: [String: Any] = [
            "source": source,
            "is_final": isFinal,
            "text": keepText ? String(text.prefix(500)) : "<redacted:\(text.count)>"
        ]
        if let speechMs { fields["speech_ms"] = round(speechMs * 10.0) / 10.0 }
        logEvent("user.input", fields: fields)
    }

    public func logWSEvent(direction: String, eventType: String, fields: [String: Any] = [:]) {
        var merged = fields
        merged["direction"] = direction
        merged["event_type"] = eventType
        logEvent("ws.event", fields: merged)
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
        bundleID: String? = nil
    ) {
        var fields: [String: Any] = [
            "step": step,
            "tool": tool,
            "ok": ok,
            "duration_ms": round(durationMs * 10.0) / 10.0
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
            fields["screen_x"] = round(Double(pt.x) * 10.0) / 10.0
            fields["screen_y"] = round(Double(pt.y) * 10.0) / 10.0
        }
        if let generation { fields["generation"] = generation }
        if let composerHoldsKeyFocus { fields["composer_holds_key_focus"] = composerHoldsKeyFocus }
        logEvent("tool.call", fields: fields)
    }

    public func logAssistantFirstToken(_ preview: String? = nil) {
        var fields: [String: Any] = [:]
        if let preview, !preview.isEmpty {
            fields["preview"] = keepText ? String(preview.prefix(120)) : "<redacted:\(preview.count)>"
        }
        logEvent("assistant.first_token", fields: fields)
    }

    public func logAssistantReply(_ text: String) {
        logEvent("assistant.reply", fields: [
            "text": keepText ? String(text.prefix(1200)) : "<redacted:\(text.count)>"
        ])
    }

    /// Logs the complete verbatim Wire output emitted by the model for a response
    /// (all command lines, prose lines, and patch blocks) so coordinate / syntax debugging
    /// never has to guess what the model actually emitted.
    public func logAssistantRawWire(_ rawWire: String) {
        guard !rawWire.isEmpty else { return }
        logEvent("assistant.raw_wire", fields: [
            "chars": rawWire.count,
            "raw": keepText ? String(rawWire.prefix(4000)) : "<redacted:\(rawWire.count)>"
        ])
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

    public func logEvent(_ name: String, fields: [String: Any] = [:]) {
        guard enabled else { return }
        var record = fields
        record["ts"] = ISO8601DateFormatter().string(from: Date())
        if record["mono_ns"] == nil {
            record["mono_ns"] = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        }
        record["sid"] = sid
        record["turn"] = currentTurn
        record["name"] = name
        guard JSONSerialization.isValidJSONObject(record),
              let data = try? JSONSerialization.data(withJSONObject: record) else { return }
        var line = data
        line.append(0x0A)
        if Self.isRunningUnderXCTest {
            ioQueue.sync {
                self.fileHandle?.write(line)
            }
        } else {
            ioQueue.async { [weak self] in
                self?.fileHandle?.write(line)
            }
        }
    }
}
