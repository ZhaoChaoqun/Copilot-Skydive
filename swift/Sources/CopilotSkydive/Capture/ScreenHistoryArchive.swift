import Foundation

/// Query modes supported by `recall_screen`.
public enum ScreenHistoryQuery: Sendable, Equatable {
    case list(filter: String?)
    case frames([Int])
    case last(seconds: TimeInterval, filter: String?)
    case timeRange(startHHMMSS: String, endHHMMSS: String, filter: String?)
}

/// Lightweight metadata entry for a single archived screenshot sent to the model during a session.
/// Full JPEG bytes stay on disk (`fileURL`) so RAM usage stays minimal across long sessions.
public struct ScreenHistoryEntry: Sendable, Equatable {
    public let seq: Int
    public let timestamp: Date
    public let timeString: String
    public let elapsedSec: Int
    public let app: String
    public let windowTitle: String
    public let action: String
    public let hint: String
    public let fileURL: URL

    public init(
        seq: Int,
        timestamp: Date,
        timeString: String,
        elapsedSec: Int,
        app: String,
        windowTitle: String,
        action: String,
        hint: String,
        fileURL: URL
    ) {
        self.seq = seq
        self.timestamp = timestamp
        self.timeString = timeString
        self.elapsedSec = elapsedSec
        self.app = app
        self.windowTitle = windowTitle
        self.action = action
        self.hint = hint
        self.fileURL = fileURL
    }

    /// Compact single-line catalog entry returned by `recall_screen list` and `summaryJSON`.
    public var catalogLine: String {
        let win = windowTitle.isEmpty ? "-" : windowTitle
        if hint.isEmpty {
            return "#\(seq) | \(timeString) | \(app) | \(win) | \(action)"
        }
        return "#\(seq) | \(timeString) | \(app) | \(win) | \(action) | \(hint)"
    }

    /// Per-image caption attached when this historical frame is recalled to the model.
    public var recalledCaption: String {
        if windowTitle.isEmpty {
            return "[Recalled frame #\(seq) | \(timeString) | \(app) | \(action)]"
        }
        return "[Recalled frame #\(seq) | \(timeString) | \(app) | \(windowTitle) | \(action)]"
    }

    /// Anchor placeholder used when `ResponsesConversationWindow` prunes an older screenshot from active context.
    public var pruneMarker: String {
        "[screenshot #\(seq) pruned | \(timeString) | \(app) | \(action) — use recall_screen #\(seq)]"
    }
}

/// Per-session historical screen archive storing lightweight metadata in RAM and JPEGs on disk.
/// Enables zero-disturbance `recall_screen` queries without switching apps or moving the cursor.
public final class ScreenHistoryArchive: @unchecked Sendable {
    public static let maxRecalledImages: Int = 4
    public static let maxHintChars: Int = 120

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.copilot.skydive.screenhistory.io", qos: .utility)
    private var storageDirectory: URL
    private var ownsStorageDirectory: Bool
    private let maxStoredFrames: Int
    private let sessionStart: Date
    private var nextSeq: Int = 1
    private var entries: [ScreenHistoryEntry] = []
    private let timeFormatter: DateFormatter

    public init(
        directory: URL? = nil,
        maxStoredFrames: Int = 200,
        sessionStart: Date = Date(),
        timeZone: TimeZone = .current
    ) {
        if let directory {
            self.storageDirectory = directory
            self.ownsStorageDirectory = false
        } else {
            self.storageDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("skydive-screen-history-\(UUID().uuidString)", isDirectory: true)
            self.ownsStorageDirectory = true
        }
        self.maxStoredFrames = max(1, maxStoredFrames)
        self.sessionStart = sessionStart

        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = timeZone
        df.dateFormat = "HH:mm:ss"
        self.timeFormatter = df
    }

    deinit {
        if ownsStorageDirectory {
            try? FileManager.default.removeItem(at: storageDirectory)
        }
    }

    /// Directs subsequent archived JPEGs into an external session directory (e.g. `SessionRecorder.framesDir`).
    public func setStorageDirectory(_ dir: URL) {
        lock.lock()
        defer { lock.unlock() }
        storageDirectory = dir
        ownsStorageDirectory = false
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    public func allEntries() -> [ScreenHistoryEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    /// Indexes a screenshot under a monotonic `#seq` in RAM.
    /// Reuses `existingFileURL` when the single shared step JPEG was already persisted on disk (zero duplicate copy);
    /// otherwise writes to the archive directory off the main thread.
    @discardableResult
    public func record(
        jpegData: Data,
        app: String,
        windowTitle: String = "",
        action: String,
        hint: String = "",
        at date: Date = Date(),
        existingFileURL: URL? = nil
    ) -> ScreenHistoryEntry? {
        guard !jpegData.isEmpty else { return nil }

        let cleanedApp = sanitizeField(app, maxLength: 80, fallback: "Unknown")
        let cleanedWindow = sanitizeField(windowTitle, maxLength: 100, fallback: "")
        let cleanedAction = sanitizeField(action, maxLength: 100, fallback: "frame")
        let cleanedHint = sanitizeField(hint, maxLength: Self.maxHintChars, fallback: "")

        lock.lock()
        let seq = nextSeq
        nextSeq += 1
        let dir = storageDirectory
        let timeStr = timeFormatter.string(from: date)
        let elapsed = max(0, Int(date.timeIntervalSince(sessionStart).rounded()))
        lock.unlock()

        let fileURL: URL
        if let existingFileURL {
            fileURL = existingFileURL
        } else {
            let fileName = String(format: "history_%04d.jpg", seq)
            let targetURL = dir.appendingPathComponent(fileName)
            fileURL = targetURL
            let writeBlock = {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try? jpegData.write(to: targetURL, options: .atomic)
            }
            if TelemetryLogger.isRunningUnderXCTest {
                ioQueue.sync(execute: writeBlock)
            } else {
                ioQueue.async(execute: writeBlock)
            }
        }

        let entry = ScreenHistoryEntry(
            seq: seq,
            timestamp: date,
            timeString: timeStr,
            elapsedSec: elapsed,
            app: cleanedApp,
            windowTitle: cleanedWindow,
            action: cleanedAction,
            hint: cleanedHint,
            fileURL: fileURL
        )

        var evictedURL: URL? = nil
        lock.lock()
        entries.append(entry)
        if entries.count > maxStoredFrames {
            let removed = entries.removeFirst()
            if ownsStorageDirectory && existingFileURL == nil {
                evictedURL = removed.fileURL
            }
        }
        lock.unlock()

        if let evictedURL {
            ioQueue.async {
                try? FileManager.default.removeItem(at: evictedURL)
            }
        }
        return entry
    }

    /// Queries archived entries chronologically according to `ScreenHistoryQuery`.
    public func query(_ query: ScreenHistoryQuery, now: Date = Date()) -> [ScreenHistoryEntry] {
        let snapshot: [ScreenHistoryEntry]
        lock.lock()
        snapshot = entries
        lock.unlock()

        switch query {
        case .list(let filter):
            return snapshot.filter { Self.matchesFilter($0, filter: filter) }

        case .frames(let seqs):
            let wanted = Set(seqs)
            guard !wanted.isEmpty else { return [] }
            return snapshot.filter { wanted.contains($0.seq) }

        case .last(let seconds, let filter):
            let windowSec = max(0, seconds)
            let cutoff = now.addingTimeInterval(-windowSec)
            return snapshot.filter { entry in
                entry.timestamp >= cutoff && entry.timestamp <= now.addingTimeInterval(1.0)
                    && Self.matchesFilter(entry, filter: filter)
            }

        case .timeRange(let startRaw, let endRaw, let filter):
            guard let startNorm = Self.normalizeClockBound(startRaw, isEnd: false),
                  let endNorm = Self.normalizeClockBound(endRaw, isEnd: true) else {
                return []
            }
            return snapshot.filter { entry in
                let inRange: Bool
                if startNorm <= endNorm {
                    inRange = entry.timeString >= startNorm && entry.timeString <= endNorm
                } else {
                    // Midnight wrap (e.g. 23:55:00 to 00:05:00)
                    inRange = entry.timeString >= startNorm || entry.timeString <= endNorm
                }
                return inRange && Self.matchesFilter(entry, filter: filter)
            }
        }
    }

    /// Uniformly samples up to `maxCount` entries chronologically, always preserving the first and last match.
    public static func sampleUniformly(
        _ entries: [ScreenHistoryEntry],
        maxCount: Int = maxRecalledImages
    ) -> [ScreenHistoryEntry] {
        let cap = max(1, maxCount)
        guard entries.count > cap else { return entries }
        if cap == 1 {
            return [entries[entries.count - 1]]
        }
        var sampled: [ScreenHistoryEntry] = []
        sampled.reserveCapacity(cap)
        var lastPicked = -1
        for slot in 0..<cap {
            var idx = Int((Double(slot) * Double(entries.count - 1) / Double(cap - 1)).rounded())
            if slot == cap - 1 {
                idx = entries.count - 1
            } else if idx <= lastPicked {
                idx = min(entries.count - 1, lastPicked + 1)
            }
            sampled.append(entries[idx])
            lastPicked = idx
        }
        return sampled
    }

    /// Loads up to `maxImages` evenly-sampled JPEGs from disk as `ScreenImageAttachment` items.
    public func loadAttachments(
        for entries: [ScreenHistoryEntry],
        maxImages: Int = maxRecalledImages
    ) -> [(entry: ScreenHistoryEntry, attachment: ScreenImageAttachment)] {
        let picked = Self.sampleUniformly(entries, maxCount: maxImages)
        var out: [(entry: ScreenHistoryEntry, attachment: ScreenImageAttachment)] = []
        out.reserveCapacity(picked.count)
        for entry in picked {
            guard let data = try? Data(contentsOf: entry.fileURL), !data.isEmpty else { continue }
            let attachment = ScreenImageAttachment(
                jpegData: data,
                caption: entry.recalledCaption,
                pruneMarker: entry.pruneMarker
            )
            out.append((entry: entry, attachment: attachment))
        }
        return out
    }

    /// Parses duration strings like `30s`, `10m`, `1.5h` into seconds.
    public static func parseDurationSeconds(_ raw: String) -> TimeInterval? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !s.isEmpty else { return nil }
        let suffixes: [(String, Double)] = [
            ("hours", 3600), ("hour", 3600), ("hrs", 3600), ("hr", 3600), ("h", 3600),
            ("mins", 60), ("min", 60), ("m", 60),
            ("secs", 1), ("sec", 1), ("s", 1)
        ]
        for (suffix, mult) in suffixes where s.hasSuffix(suffix) {
            let numStr = String(s.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            if let value = Double(numStr), value > 0, value.isFinite {
                return value * mult
            }
            return nil
        }
        if let bare = Double(s), bare > 0, bare.isFinite {
            return bare
        }
        return nil
    }

    /// Normalizes `HH:MM` or `HH:MM:SS` into zero-padded `HH:MM:SS`.
    public static func normalizeClockBound(_ raw: String, isEnd: Bool) -> String? {
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
        guard parts.count == 2 || parts.count == 3,
              let hh = Int(parts[0]), (0...23).contains(hh),
              let mm = Int(parts[1]), (0...59).contains(mm) else {
            return nil
        }
        let ss: Int
        if parts.count == 3 {
            guard let parsed = Int(parts[2]), (0...59).contains(parsed) else { return nil }
            ss = parsed
        } else {
            ss = isEnd ? 59 : 0
        }
        return String(format: "%02d:%02d:%02d", hh, mm, ss)
    }

    private static func matchesFilter(_ entry: ScreenHistoryEntry, filter: String?) -> Bool {
        guard let raw = filter?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return true
        }
        let haystack = "\(entry.app) \(entry.windowTitle) \(entry.action) \(entry.hint)".lowercased()
        let tokens = raw.lowercased().split(whereSeparator: { $0.isWhitespace })
        guard !tokens.isEmpty else { return true }
        return tokens.allSatisfy { haystack.contains($0) }
    }

    private func sanitizeField(_ raw: String, maxLength: Int, fallback: String) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return fallback }
        if collapsed.count <= maxLength { return collapsed }
        return String(collapsed.prefix(maxLength - 1)) + "…"
    }
}
