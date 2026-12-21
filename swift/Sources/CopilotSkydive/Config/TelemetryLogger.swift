import CoreGraphics
import Foundation

/// Per-session JSONL telemetry logger aligned with `src/copilot_skydive/telemetry.py`.
///
/// Appends one JSON object per line to:
/// `~/Library/Logs/copilot-skydive/<YYYYMMDD-HHMMSS>-swift-<sid>.jsonl`
/// and optionally saves per-step JPEG screenshots into a sibling `<prefix>-frames/` directory.
///
/// Env controls:
/// - `SKYDIVE_TELEMETRY=0` disables logging completely.
/// - `SKYDIVE_TELEMETRY_DIR` overrides the output folder.
/// - `SKYDIVE_TELEMETRY_TEXT=0` omits/redacts free-text fields (`text`, `transcript`, `reply`, `target`, etc.).
/// - `SKYDIVE_TELEMETRY_SCREENSHOTS=0` disables per-step JPEG capture persistence.
public final class TelemetryLogger: @unchecked Sendable {
    public static let shared = TelemetryLogger(config: .shared)
    public static let defaultMaxFrameDirsToKeep = 20

    private static let textFields: Set<String> = [
        "text", "transcript", "reply", "target", "instruction", "summary", "message", "prompt"
    ]

    private static let structuredArgKeys: Set<String> = [
        "name", "action", "app", "keys", "button", "count", "scan", "limit",
        "escalate", "submit", "repeat", "dx", "dy", "x", "y",
        "from_x", "from_y", "to_x", "to_y", "element_id", "seconds",
        "modifiers", "path", "badge"
    ]

    private static let freeTextArgKeys: Set<String> = [
        "title", "target", "from_target", "to_target", "text", "body", "caption", "url"
    ]

    private static let structuredResultKeys: Set<String> = [
        "ok", "blocked_dock_click", "app_switched_unexpectedly", "previous_app",
        "no_effect", "interrupted", "target_app_frontmost", "visible_window_count",
        "window_on_other_display", "other_display_frame", "active_window_visible",
        "count", "frontmost_app", "screen_x", "screen_y", "screen_changed",
        "typed_chars", "submitted", "card_count", "image_width", "image_height", "source"
    ]

    private static let textResultKeys: Set<String> = [
        "message", "error", "warning", "hint", "hit_element"
    ]

    public static var isRunningUnderXCTest: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    public let enabled: Bool
    public let keepText: Bool
    public let saveScreenshots: Bool
    public let sid: String
    public let fileURL: URL?
    public let framesDirURL: URL?

    private let startTime: CFAbsoluteTime
    private let lock = NSLock()
    private var turnCounter: Int = 0

    public init(
        config: EnvConfig = .shared,
        directory: URL? = nil,
        enabledOverride: Bool? = nil,
        keepTextOverride: Bool? = nil,
        saveScreenshotsOverride: Bool? = nil,
        maxFrameDirsToKeep: Int = TelemetryLogger.defaultMaxFrameDirsToKeep
    ) {
        self.enabled = enabledOverride ?? config.telemetryEnabled
        self.keepText = keepTextOverride ?? config.telemetryKeepText
        let defaultSaveFrames = Self.isRunningUnderXCTest ? false : config.telemetrySaveScreenshots
        self.saveScreenshots = self.enabled && (saveScreenshotsOverride ?? defaultSaveFrames)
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
            let prefix = "\(stamp)-swift-\(sid)"
            self.fileURL = dir.appendingPathComponent("\(prefix).jsonl")

            if self.saveScreenshots {
                let framesDir = dir.appendingPathComponent("\(prefix)-frames", isDirectory: true)
                self.framesDirURL = framesDir
                try? FileManager.default.createDirectory(at: framesDir, withIntermediateDirectories: true)
                Self.pruneOldFrameDirectories(
                    in: dir,
                    keep: maxFrameDirsToKeep,
                    protecting: framesDir.lastPathComponent
                )
            } else {
                self.framesDirURL = nil
            }
        } else {
            self.fileURL = nil
            self.framesDirURL = nil
        }
    }

    /// Removes oldest `*-frames` directories inside `directory` so at most `keep` remain.
    public static func pruneOldFrameDirectories(
        in directory: URL,
        keep: Int = defaultMaxFrameDirsToKeep,
        protecting protectedName: String? = nil
    ) {
        let maxKeep = max(1, keep)
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        var frameDirs: [(url: URL, name: String, mtime: Date)] = []
        for url in entries {
            let name = url.lastPathComponent
            guard name.hasSuffix("-frames") else { continue }
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
            guard vals?.isDirectory == true else { continue }
            frameDirs.append((url: url, name: name, mtime: vals?.contentModificationDate ?? .distantPast))
        }

        guard frameDirs.count > maxKeep else { return }

        frameDirs.sort { lhs, rhs in
            if let protectedName {
                if lhs.name == protectedName && rhs.name != protectedName { return true }
                if rhs.name == protectedName && lhs.name != protectedName { return false }
            }
            if lhs.mtime != rhs.mtime {
                return lhs.mtime > rhs.mtime
            }
            return lhs.name > rhs.name
        }

        for victim in frameDirs.dropFirst(maxKeep) {
            if let protectedName, victim.name == protectedName { continue }
            try? fm.removeItem(at: victim.url)
        }
    }

    public var currentTurn: Int {
        lock.lock()
        defer { lock.unlock() }
        return turnCounter
    }

    /// Saves a step screenshot JPEG to `<prefix>-frames/` and returns its path relative to the telemetry log directory.
    @discardableResult
    public func saveScreenshot(
        _ jpegData: Data,
        step: Int,
        action: String,
        stage: String = "",
        explicitTurn: Int? = nil
    ) -> String? {
        guard enabled, saveScreenshots, let framesDir = framesDirURL, !jpegData.isEmpty else {
            return nil
        }

        let turn = max(0, explicitTurn ?? currentTurn)
        let safeStep = max(0, step)
        let cleanAction = Self.sanitizeFilenameComponent(action, fallback: "action")
        let cleanStage = Self.sanitizeFilenameComponent(stage, fallback: "")
        let turnStr = String(format: "%02d", turn)
        let stepStr = String(format: "%02d", safeStep)
        let filename: String
        if cleanStage.isEmpty {
            filename = "turn\(turnStr)-step\(stepStr)-\(cleanAction).jpg"
        } else {
            filename = "turn\(turnStr)-step\(stepStr)-\(cleanAction)-\(cleanStage).jpg"
        }

        let destURL = framesDir.appendingPathComponent(filename)
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.createDirectory(at: framesDir, withIntermediateDirectories: true)
        do {
            try jpegData.write(to: destURL, options: .atomic)
            return "\(framesDir.lastPathComponent)/\(filename)"
        } catch {
            return nil
        }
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
        if let framesDir = framesDirURL {
            fields["frames_dir"] = framesDir.lastPathComponent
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
        screenX: Double? = nil,
        screenY: Double? = nil,
        activeWindow: CGRect? = nil,
        activeWindowKnown: Bool = false,
        inDock: Bool? = nil,
        screenshot: String? = nil,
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
        if let screenX { fields["screen_x"] = Int(round(screenX)) }
        if let screenY { fields["screen_y"] = Int(round(screenY)) }
        if let activeWindow {
            fields["active_window"] = Self.rectArray(activeWindow)
            fields["active_window_visible"] = true
        } else if activeWindowKnown {
            fields["active_window_visible"] = false
        }
        if let inDock { fields["in_dock"] = inDock }
        if let screenshot, !screenshot.isEmpty { fields["screenshot"] = screenshot }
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
        error: String? = nil,
        args: [String: Any]? = nil,
        result: [String: Any]? = nil,
        activeWindow: CGRect? = nil,
        activeWindowKnown: Bool = false,
        screenBounds: CGRect? = nil,
        visibleBounds: CGRect? = nil,
        screenshot: String? = nil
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
        if let error, !error.isEmpty {
            fields["error"] = keepText ? Self.truncate(error, limit: 300) : Self.redactQuotedText(Self.truncate(error, limit: 300))
        }
        if let args {
            let sanitized = sanitizeToolArgs(args)
            if !sanitized.isEmpty {
                fields["args"] = sanitized
            }
        }
        if let result {
            let sanitized = sanitizeToolResult(result)
            if !sanitized.isEmpty {
                fields["result"] = sanitized
            }
        }
        if let activeWindow {
            fields["active_window"] = Self.rectArray(activeWindow)
            fields["active_window_visible"] = true
        } else if activeWindowKnown {
            fields["active_window_visible"] = false
        }
        if let screenBounds {
            fields["screen_bounds"] = Self.rectArray(screenBounds)
        }
        if let visibleBounds {
            fields["screen_visible_bounds"] = Self.rectArray(visibleBounds)
            if let screenBounds {
                fields["dock_insets"] = [
                    "top": max(0, Int(round(visibleBounds.minY - screenBounds.minY))),
                    "bottom": max(0, Int(round(screenBounds.maxY - visibleBounds.maxY))),
                    "left": max(0, Int(round(visibleBounds.minX - screenBounds.minX))),
                    "right": max(0, Int(round(screenBounds.maxX - visibleBounds.maxX)))
                ]
            }
        }
        if let screenshot, !screenshot.isEmpty {
            fields["screenshot"] = screenshot
        }
        logEvent("action.exec", fields: fields)
    }

    public func sanitizeToolArgs(_ args: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for (key, value) in args {
            if Self.structuredArgKeys.contains(key) {
                if let sanitized = Self.sanitizeJSONValue(value, stringLimit: 180, arrayLimit: 8) {
                    out[key] = sanitized
                }
            } else if Self.freeTextArgKeys.contains(key) {
                if keepText {
                    if let sanitized = Self.sanitizeJSONValue(value, stringLimit: 240, arrayLimit: 8) {
                        out[key] = sanitized
                    }
                } else {
                    out[key] = "[redacted]"
                }
            }
        }
        return out
    }

    public func sanitizeToolResult(_ result: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for (key, value) in result {
            if Self.structuredResultKeys.contains(key) {
                if let sanitized = Self.sanitizeJSONValue(value, stringLimit: 180, arrayLimit: 8) {
                    out[key] = sanitized
                }
            } else if Self.textResultKeys.contains(key) {
                if let str = value as? String, !str.isEmpty {
                    let clipped = Self.truncate(str, limit: 300)
                    if keepText {
                        out[key] = clipped
                    } else if key == "hit_element" || key == "message" {
                        out[key] = "[redacted]"
                    } else {
                        out[key] = Self.redactQuotedText(clipped)
                    }
                }
            } else if key == "windows", let arr = value as? [String] {
                let capped = arr.prefix(8).map { entry -> String in
                    let clipped = Self.truncate(entry, limit: 180)
                    return keepText ? clipped : Self.redactQuotedText(clipped)
                }
                out[key] = capped
            }
        }
        return out
    }

    private static func rectArray(_ rect: CGRect) -> [Int] {
        [
            Int(round(rect.minX)),
            Int(round(rect.minY)),
            Int(round(rect.width)),
            Int(round(rect.height))
        ]
    }

    private static func truncate(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "..."
    }

    private static func redactQuotedText(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "\"[^\"]*\"|「[^」]*」") else {
            return text
        }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "\"[redacted]\"")
    }

    private static func sanitizeJSONValue(_ value: Any, stringLimit: Int, arrayLimit: Int) -> Any? {
        if let str = value as? String {
            return truncate(str, limit: stringLimit)
        }
        if value is Bool || value is Int || value is Double || value is NSNumber {
            return value
        }
        if let arr = value as? [Any] {
            return arr.prefix(arrayLimit).compactMap { item -> Any? in
                if let s = item as? String { return truncate(s, limit: stringLimit) }
                if item is Bool || item is Int || item is Double || item is NSNumber { return item }
                return nil
            }
        }
        if JSONSerialization.isValidJSONObject(["v": value]) {
            return value
        }
        return truncate(String(describing: value), limit: stringLimit)
    }

    private static func sanitizeFilenameComponent(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let cleaned = String(trimmed.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return cleaned.isEmpty ? fallback : String(cleaned.prefix(40))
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
