import Foundation

/// Per-session JSONL telemetry logger aligned with `src/copilot_skydive/telemetry.py`.
///
/// Appends one JSON object per line to:
/// `~/Library/Logs/copilot-skydive/<YYYYMMDD-HHMMSS>-swift-<sid>.jsonl`
///
/// Env controls:
/// - `SKYDIVE_TELEMETRY=0` disables logging completely.
/// - `SKYDIVE_TELEMETRY_DIR` overrides the output folder.
/// - `SKYDIVE_TELEMETRY_TEXT=0` omits free-text fields (`text`, `transcript`, `reply`, `target`, etc.).
public final class TelemetryLogger: @unchecked Sendable {
    public static let shared = TelemetryLogger(config: .shared)

    private static let textFields: Set<String> = [
        "text", "transcript", "reply", "target", "instruction", "summary", "message", "prompt"
    ]

    public let enabled: Bool
    public let keepText: Bool
    public let sid: String
    public let fileURL: URL?

    private let startTime: CFAbsoluteTime
    private let lock = NSLock()
    private var turnCounter: Int = 0

    public init(config: EnvConfig = .shared, directory: URL? = nil, enabledOverride: Bool? = nil, keepTextOverride: Bool? = nil) {
        self.enabled = enabledOverride ?? config.telemetryEnabled
        self.keepText = keepTextOverride ?? config.telemetryKeepText
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        self.sid = String(hex.prefix(10))
        self.startTime = CFAbsoluteTimeGetCurrent()

        if self.enabled {
            let dir: URL
            if let directory {
                dir = directory
            } else if let custom = config.telemetryDir, !custom.isEmpty {
                dir = URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
            } else {
                let home = FileManager.default.homeDirectoryForCurrentUser
                dir = home.appendingPathComponent("Library/Logs/copilot-skydive", isDirectory: true)
            }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.dateFormat = "yyyyMMdd-HHmmss"
            let stamp = df.string(from: Date())
            self.fileURL = dir.appendingPathComponent("\(stamp)-swift-\(sid).jsonl")
        } else {
            self.fileURL = nil
        }
    }

    public var currentTurn: Int {
        lock.lock()
        defer { lock.unlock() }
        return turnCounter
    }

    public func logSessionStart(backend: String, grounder: String?) {
        var fields: [String: Any] = [
            "kind": "swift",
            "pid": Int(getpid()),
            "bundle_id": Bundle.main.bundleIdentifier ?? "com.copilot.skydive",
            "backend": backend
        ]
        if let grounder, !grounder.isEmpty {
            fields["grounder"] = grounder
        }
        logEvent("session.start", fields: fields)
    }

    @discardableResult
    public func newTurn(source: String, prompt: String? = nil, frontmostApp: String? = nil) -> Int {
        lock.lock()
        turnCounter += 1
        let turn = turnCounter
        lock.unlock()

        var fields: [String: Any] = ["source": source]
        if let prompt, !prompt.isEmpty {
            fields["prompt"] = prompt
        }
        if let frontmostApp, !frontmostApp.isEmpty {
            fields["frontmost_app"] = frontmostApp
        }
        logEvent("turn.start", fields: fields, explicitTurn: turn)
        return turn
    }

    public func logUserInput(source: String, text: String, isFinal: Bool = true) {
        logEvent("user.input", fields: [
            "source": source,
            "transcript": text,
            "is_final": isFinal
        ])
    }

    public func logGrounding(
        target: String,
        source: String,
        ms: Double,
        ok: Bool,
        x: Double? = nil,
        y: Double? = nil,
        escalate: Bool = false,
        error: String? = nil
    ) {
        var fields: [String: Any] = [
            "target": target,
            "source": source,
            "ms": (ms * 10.0).rounded() / 10.0,
            "ok": ok,
            "escalate": escalate
        ]
        if let x { fields["x"] = Int(round(x)) }
        if let y { fields["y"] = Int(round(y)) }
        if let error, !error.isEmpty { fields["error"] = String(error.prefix(300)) }
        logEvent("ground", fields: fields)
    }

    public func logToolCall(
        name: String,
        ms: Double,
        ok: Bool,
        source: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        screenChanged: Bool? = nil,
        frontmostApp: String? = nil,
        target: String? = nil,
        error: String? = nil
    ) {
        var fields: [String: Any] = [
            "action": name,
            "ms": (ms * 10.0).rounded() / 10.0,
            "ok": ok
        ]
        if let source, !source.isEmpty { fields["source"] = source }
        if let x { fields["x"] = Int(round(x)) }
        if let y { fields["y"] = Int(round(y)) }
        if let screenChanged { fields["screen_changed"] = screenChanged }
        if let frontmostApp, !frontmostApp.isEmpty { fields["frontmost_app"] = frontmostApp }
        if let target, !target.isEmpty { fields["target"] = target }
        if let error, !error.isEmpty { fields["error"] = String(error.prefix(300)) }
        logEvent("action.exec", fields: fields)
    }

    public func logAssistantReply(_ text: String) {
        logEvent("assistant.reply", fields: [
            "reply": text,
            "chars": text.count
        ])
    }

    public func logError(_ message: String, context: String = "") {
        var fields: [String: Any] = ["error": String(message.prefix(400))]
        if !context.isEmpty { fields["context"] = context }
        logEvent("error", fields: fields)
    }

    public func logEvent(_ name: String, fields: [String: Any] = [:], explicitTurn: Int? = nil) {
        guard enabled, let url = fileURL else { return }

        lock.lock()
        let turn = explicitTurn ?? turnCounter
        let elapsedMs = ((CFAbsoluteTimeGetCurrent() - startTime) * 10000.0).rounded() / 10.0
        lock.unlock()

        let epochTs = (Date().timeIntervalSince1970 * 1000.0).rounded() / 1000.0
        var record: [String: Any] = [
            "ts": epochTs,
            "t_ms": elapsedMs,
            "sid": sid,
            "turn": turn,
            "name": name
        ]

        for (k, v) in fields {
            if Self.textFields.contains(k) {
                guard keepText else { continue }
                record[k] = String(String(describing: v).prefix(500))
            } else if JSONSerialization.isValidJSONObject(["v": v]) {
                record[k] = v
            } else {
                record[k] = String(describing: v)
            }
        }

        guard let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]),
              var line = String(data: data, encoding: .utf8) else { return }
        line.append("\n")
        guard let lineData = line.data(using: .utf8) else { return }

        lock.lock()
        defer { lock.unlock() }
        if FileManager.default.fileExists(atPath: url.path) {
            if let handle = try? FileHandle(forWritingTo: url) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: lineData)
                try? handle.close()
            }
        } else {
            try? lineData.write(to: url, options: .atomic)
        }
    }
}
