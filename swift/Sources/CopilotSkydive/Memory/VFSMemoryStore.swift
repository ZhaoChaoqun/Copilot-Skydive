import Darwin
import Foundation

/// Whitelisted virtual Markdown files managed by `VFSMemoryStore`.
public enum VFSVirtualFile: String, CaseIterable, Codable, Hashable, Sendable {
    case notes = "notes.md"
    case memory = "memory.md"
    case preferences = "preferences.md"

    public var filename: String { rawValue }

    /// Strictly resolves a raw model-supplied path to a whitelisted virtual file.
    /// Rejects absolute paths, path traversal (`..`), directory separators, null bytes, and unknown filenames.
    public static func resolve(_ rawPath: String) throws -> VFSVirtualFile {
        let trimmed = rawPath.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(".."),
              !trimmed.contains("\0"),
              !trimmed.contains("\n"),
              !trimmed.contains("\r"),
              let file = VFSVirtualFile(rawValue: trimmed) else {
            throw VFSError.disallowedPath(rawPath)
        }
        return file
    }
}

/// Typed errors thrown by VFS path resolution and persistence.
public enum VFSError: Error, Equatable, LocalizedError, Sendable {
    case disallowedPath(String)
    case ioFailure(file: VFSVirtualFile?, message: String)

    public var errorDescription: String? {
        switch self {
        case .disallowedPath(let path):
            return "Disallowed VFS path '\(path)'; only notes.md, memory.md, and preferences.md are permitted."
        case .ioFailure(let file, let message):
            if let file {
                return "VFS I/O failure for \(file.filename): \(message)"
            }
            return "VFS I/O failure: \(message)"
        }
    }
}

/// Metadata summary for a virtual file in `VFSMemoryStore`.
public struct VFSFileMetadata: Equatable, Sendable {
    public let file: VFSVirtualFile
    public let sizeBytes: Int
    public let lineCount: Int
    public let updatedAt: Date?
    public let exists: Bool

    public var filename: String { file.filename }
    public var size: Int { sizeBytes }

    public init(file: VFSVirtualFile, sizeBytes: Int, lineCount: Int, updatedAt: Date?, exists: Bool) {
        self.file = file
        self.sizeBytes = sizeBytes
        self.lineCount = lineCount
        self.updatedAt = updatedAt
        self.exists = exists
    }
}

/// Lightweight, actor-isolated virtual filesystem store for `notes.md`, `memory.md`, and `preferences.md`.
/// Enforces whitelisted path isolation, atomic temp-file rename writes, and zero-noise prompt rendering.
public actor VFSMemoryStore {
    public nonisolated static let defaultMaxLongTermSnapshotChars = 1800
    public nonisolated static let defaultMaxEntriesPerFile = 60

    public nonisolated static var defaultRootDirectory: URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("CopilotSkydive", isDirectory: true)
            .appendingPathComponent("vfs", isDirectory: true)
            .standardizedFileURL
    }

    public nonisolated static var legacyRootDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".copilot-skydive", isDirectory: true)
            .appendingPathComponent("vfs", isDirectory: true)
            .standardizedFileURL
    }

    public nonisolated let rootDirectory: URL
    public nonisolated let legacyFallbackDirectory: URL?
    private var mutationGeneration: UInt64 = 0

    public init(rootDirectory: URL? = nil, legacyFallbackDirectory: URL? = nil) {
        let resolvedRoot = (rootDirectory ?? Self.defaultRootDirectory).standardizedFileURL
        self.rootDirectory = resolvedRoot
        if let legacyFallbackDirectory {
            self.legacyFallbackDirectory = legacyFallbackDirectory.standardizedFileURL
        } else if rootDirectory == nil {
            self.legacyFallbackDirectory = Self.legacyRootDirectory
        } else {
            self.legacyFallbackDirectory = nil
        }
    }

    /// Monotonic counter incremented on every persisted mutation; guards against stale async writes.
    public func currentGeneration() -> UInt64 {
        mutationGeneration
    }

    /// Atomically reads `memory.md`, `preferences.md`, and the current `mutationGeneration` in one actor turn.
    public func snapshotForConsolidation() -> (memory: String, preferences: String, generation: UInt64) {
        (read(.memory), read(.preferences), mutationGeneration)
    }

    /// Atomically reads, transforms, and persists `file` inside the actor.
    /// When `expectedGeneration` is non-nil and mismatches `mutationGeneration`, aborts without writing.
    @discardableResult
    public func transform(
        _ file: VFSVirtualFile,
        expectedGeneration: UInt64? = nil,
        _ body: @Sendable (String) throws -> String
    ) throws -> (applied: Bool, before: String, after: String, generation: UInt64) {
        let before = read(file)
        if let expectedGeneration, expectedGeneration != mutationGeneration {
            return (false, before, before, mutationGeneration)
        }
        let after = try body(before)
        if after != before {
            try write(file, content: after)
        }
        return (true, before, after, mutationGeneration)
    }

    public struct ConsolidationApplyResult: Equatable, Sendable {
        public let applied: Bool
        public let addedMemory: [String]
        public let removedMemory: [String]
        public let addedPreferences: [String]
        public let removedPreferences: [String]
        public let generation: UInt64
    }

    /// Atomically applies background consolidation deltas only if `mutationGeneration` still equals `expectedGeneration`.
    public func applyConsolidationIfGenerationMatches(
        expectedGeneration: UInt64,
        memoryRemove: [String],
        memoryAdd: [String],
        preferencesRemove: [String],
        preferencesAdd: [String],
        maxEntriesPerFile: Int = VFSMemoryStore.defaultMaxEntriesPerFile
    ) throws -> ConsolidationApplyResult {
        guard mutationGeneration == expectedGeneration else {
            return ConsolidationApplyResult(
                applied: false,
                addedMemory: [],
                removedMemory: [],
                addedPreferences: [],
                removedPreferences: [],
                generation: mutationGeneration
            )
        }
        let removedMemory = try removeEntries(matching: memoryRemove, in: .memory)
        let removedPreferences = try removeEntries(matching: preferencesRemove, in: .preferences)
        let addedMemory = try upsertEntries(memoryAdd, in: .memory, maxEntries: maxEntriesPerFile)
        let addedPreferences = try upsertEntries(preferencesAdd, in: .preferences, maxEntries: maxEntriesPerFile)
        return ConsolidationApplyResult(
            applied: true,
            addedMemory: addedMemory,
            removedMemory: removedMemory,
            addedPreferences: addedPreferences,
            removedPreferences: removedPreferences,
            generation: mutationGeneration
        )
    }

    public func read(_ file: VFSVirtualFile) -> String {
        Self.readSync(file, rootDirectory: rootDirectory, legacyFallbackDirectory: legacyFallbackDirectory)
    }

    public func read(path: String) throws -> String {
        read(try VFSVirtualFile.resolve(path))
    }

    public func write(_ file: VFSVirtualFile, content: String) throws {
        try atomicWrite(content: content, to: try resolvedURL(for: file), file: file)
    }

    public func write(path: String, content: String) throws {
        try write(try VFSVirtualFile.resolve(path), content: content)
    }

    public func append(_ file: VFSVirtualFile, content: String) throws {
        let existing = read(file)
        let updated: String
        if existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            updated = content
        } else if existing.hasSuffix("\n") {
            updated = existing + content
        } else {
            updated = existing + "\n" + content
        }
        try write(file, content: updated)
    }

    public func append(path: String, content: String) throws {
        try append(try VFSVirtualFile.resolve(path), content: content)
    }

    public func delete(_ file: VFSVirtualFile) throws {
        try write(file, content: "")
    }

    public func delete(path: String) throws {
        try delete(try VFSVirtualFile.resolve(path))
    }

    // MARK: - Structured Bullet-Line Helpers

    /// Normalizes a single bullet or plain line into a clean single-line entry string.
    public nonisolated static func normalizeBulletEntry(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        for prefix in ["- ", "* ", "• ", "· ", "+ "] {
            if text.hasPrefix(prefix) {
                text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        let collapsed = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return collapsed
    }

    /// Canonical case- and whitespace-insensitive comparison key for deduplication.
    public nonisolated static func normalizedComparisonKey(_ raw: String) -> String {
        normalizeBulletEntry(raw).lowercased()
    }

    /// Parses structured entries from a Markdown file, skipping blank lines and `#` heading lines.
    public nonisolated static func parseEntries(from content: String) -> [String] {
        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n")
        var entries: [String] = []
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let entry = normalizeBulletEntry(trimmed)
            if !entry.isEmpty {
                entries.append(entry)
            }
        }
        return entries
    }

    /// Formats bullet entries back into clean Markdown while preserving any leading `#` heading lines.
    public nonisolated static func formatEntries(_ entries: [String], preservingHeadingsFrom existingContent: String = "") -> String {
        let cleaned = entries
            .map(normalizeBulletEntry)
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return "" }

        var headingLines: [String] = []
        for rawLine in existingContent.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") {
                headingLines.append(trimmed)
            } else if !trimmed.isEmpty {
                break
            }
        }

        let bullets = cleaned.map { "- \($0)" }
        let allLines = headingLines + bullets
        return allLines.joined(separator: "\n") + "\n"
    }

    /// Reads structured bullet entries from the specified virtual file.
    public func readEntries(from file: VFSVirtualFile) -> [String] {
        Self.parseEntries(from: read(file))
    }

    /// Deletes the bullet entry at `index` in `file` and persists atomically. Returns the removed entry, or `nil`.
    @discardableResult
    public func deleteEntry(at index: Int, in file: VFSVirtualFile) throws -> String? {
        let existingRaw = read(file)
        var entries = Self.parseEntries(from: existingRaw)
        guard index >= 0 && index < entries.count else { return nil }
        let removed = entries.remove(at: index)
        let formatted = Self.formatEntries(entries, preservingHeadingsFrom: existingRaw)
        try write(file, content: formatted)
        return removed
    }

    /// Deletes the first entry matching `entry` by exact normalized key and persists atomically.
    @discardableResult
    public func deleteEntry(matching entry: String, in file: VFSVirtualFile) throws -> String? {
        let targetKey = Self.normalizedComparisonKey(entry)
        guard !targetKey.isEmpty else { return nil }
        let existingRaw = read(file)
        var entries = Self.parseEntries(from: existingRaw)
        guard let idx = entries.firstIndex(where: { Self.normalizedComparisonKey($0) == targetKey }) else {
            return nil
        }
        let removed = entries.remove(at: idx)
        let formatted = Self.formatEntries(entries, preservingHeadingsFrom: existingRaw)
        try write(file, content: formatted)
        return removed
    }

    /// Removes entries matching normalized keys (exact match first; conservative substring fallback
    /// only when exact match does not hit, both strings have length >= 8, the shorter covers at least 50%
    /// of the longer, and the query matches a single unique candidate).
    /// Returns the actually removed entry texts.
    @discardableResult
    public func removeEntries(matching queries: [String], in file: VFSVirtualFile) throws -> [String] {
        let normalizedQueries = queries
            .map(Self.normalizedComparisonKey)
            .filter { !$0.isEmpty }
        guard !normalizedQueries.isEmpty else { return [] }

        let existingRaw = read(file)
        let entries = Self.parseEntries(from: existingRaw)
        guard !entries.isEmpty else { return [] }

        let entryKeys = entries.map(Self.normalizedComparisonKey)
        var indicesToRemove = Set<Int>()
        for query in normalizedQueries {
            let exactIndices = entryKeys.indices.filter { entryKeys[$0] == query }
            if !exactIndices.isEmpty {
                indicesToRemove.formUnion(exactIndices)
                continue
            }
            guard query.count >= 8 else { continue }
            let fallbackIndices = entryKeys.indices.filter { idx in
                let key = entryKeys[idx]
                guard key.count >= 8, key.contains(query) || query.contains(key) else { return false }
                let shorter = min(query.count, key.count)
                let longer = max(query.count, key.count)
                return shorter * 2 >= longer
            }
            if fallbackIndices.count == 1, let uniqueIdx = fallbackIndices.first {
                indicesToRemove.insert(uniqueIdx)
            }
        }
        guard !indicesToRemove.isEmpty else { return [] }

        var remaining: [String] = []
        var removed: [String] = []
        for (idx, entry) in entries.enumerated() {
            if indicesToRemove.contains(idx) {
                removed.append(entry)
            } else {
                remaining.append(entry)
            }
        }
        let formatted = Self.formatEntries(remaining, preservingHeadingsFrom: existingRaw)
        try write(file, content: formatted)
        return removed
    }

    /// Upserts bullet entries into `file`, deduplicating normalized lines and capping to `maxEntries`.
    /// Returns the newly added entries (empty if everything was already present or blank).
    @discardableResult
    public func upsertEntries(
        _ newEntries: [String],
        in file: VFSVirtualFile,
        maxEntries: Int = VFSMemoryStore.defaultMaxEntriesPerFile
    ) throws -> [String] {
        let cap = max(1, maxEntries)
        let existingRaw = read(file)
        var entries = Self.parseEntries(from: existingRaw)
        var seenKeys = Set(entries.map(Self.normalizedComparisonKey))
        var added: [String] = []

        for raw in newEntries {
            let cleaned = Self.normalizeBulletEntry(raw)
            let key = Self.normalizedComparisonKey(cleaned)
            guard !cleaned.isEmpty, !key.isEmpty, !seenKeys.contains(key) else { continue }
            seenKeys.insert(key)
            entries.append(cleaned)
            added.append(cleaned)
        }

        let trimmedToCap = entries.count > cap
        if trimmedToCap {
            entries = Array(entries.suffix(cap))
        }

        guard !added.isEmpty || trimmedToCap else { return [] }
        let formatted = Self.formatEntries(entries, preservingHeadingsFrom: existingRaw)
        try write(file, content: formatted)
        return added
    }

    // MARK: - Prompt & Long-Term Memory Snapshot Renderers

    /// Renders non-empty VFS files into a compact prompt snapshot; returns `""` when all 3 files are empty.
    public func renderPromptSnapshot(maxCharsPerFile: Int = 1200) -> String {
        let limit = max(64, maxCharsPerFile)
        var sections: [String] = []
        for file in VFSVirtualFile.allCases {
            let raw = read(file).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { continue }
            let body = raw.count > limit ? (String(raw.prefix(limit)) + "\n...(truncated)") : raw
            sections.append("## \(file.filename)\n\(body)")
        }
        guard !sections.isEmpty else { return "" }
        return "<vfs_memory>\n" + sections.joined(separator: "\n\n") + "\n</vfs_memory>"
    }

    /// Renders ONLY non-empty `memory.md` and `preferences.md` (excluding bulky `notes.md` task scratchpads),
    /// bounded cleanly within `maxTotalChars` (default `1800` chars). Returns `""` when both are empty.
    public func renderLongTermMemorySnapshot(maxTotalChars: Int = VFSMemoryStore.defaultMaxLongTermSnapshotChars) -> String {
        Self.formatLongTermMemorySnapshot(
            memoryContent: read(.memory),
            preferencesContent: read(.preferences),
            maxTotalChars: maxTotalChars
        )
    }

    /// Synchronous startup read helper for Tier-1 initialization without blocking the actor.
    public nonisolated func readLongTermMemorySnapshotSync(
        maxTotalChars: Int = VFSMemoryStore.defaultMaxLongTermSnapshotChars
    ) -> String {
        Self.readLongTermMemorySnapshotSync(
            rootDirectory: rootDirectory,
            legacyFallbackDirectory: legacyFallbackDirectory,
            maxTotalChars: maxTotalChars
        )
    }

    /// Synchronous startup read helper reading ONLY `memory.md` and `preferences.md` from disk
    /// (with transparent fallback to legacy `~/.copilot-skydive/vfs` when targeting `defaultRootDirectory`).
    public nonisolated static func readLongTermMemorySnapshotSync(
        rootDirectory: URL = defaultRootDirectory,
        legacyFallbackDirectory: URL? = nil,
        maxTotalChars: Int = defaultMaxLongTermSnapshotChars
    ) -> String {
        let standardizedRoot = rootDirectory.standardizedFileURL
        let effectiveFallback: URL?
        if let legacyFallbackDirectory {
            effectiveFallback = legacyFallbackDirectory.standardizedFileURL
        } else if standardizedRoot.path == defaultRootDirectory.standardizedFileURL.path {
            effectiveFallback = legacyRootDirectory
        } else {
            effectiveFallback = nil
        }
        let memoryText = readSync(.memory, rootDirectory: standardizedRoot, legacyFallbackDirectory: effectiveFallback)
        let preferencesText = readSync(.preferences, rootDirectory: standardizedRoot, legacyFallbackDirectory: effectiveFallback)
        return formatLongTermMemorySnapshot(
            memoryContent: memoryText,
            preferencesContent: preferencesText,
            maxTotalChars: maxTotalChars
        )
    }

    public nonisolated static func formatLongTermMemorySnapshot(
        memoryContent: String,
        preferencesContent: String,
        maxTotalChars: Int = defaultMaxLongTermSnapshotChars
    ) -> String {
        let limit = max(64, maxTotalChars)
        let memoryTrimmed = memoryContent.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefsTrimmed = preferencesContent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !memoryTrimmed.isEmpty || !prefsTrimmed.isEmpty else { return "" }

        let memoryHeader = "### General Memory (memory.md)\n"
        let prefsHeader = "### User Preferences (preferences.md)\n"
        let separator = "\n\n"

        if !memoryTrimmed.isEmpty && prefsTrimmed.isEmpty {
            let budget = max(0, limit - memoryHeader.count)
            return enforceHardCharLimit(memoryHeader + truncateAtLineBoundary(memoryTrimmed, maxChars: budget), limit: limit)
        }
        if memoryTrimmed.isEmpty && !prefsTrimmed.isEmpty {
            let budget = max(0, limit - prefsHeader.count)
            return enforceHardCharLimit(prefsHeader + truncateAtLineBoundary(prefsTrimmed, maxChars: budget), limit: limit)
        }

        let overhead = memoryHeader.count + separator.count + prefsHeader.count
        let availableBody = max(0, limit - overhead)
        let half = availableBody / 2

        let memoryBudget: Int
        let prefsBudget: Int
        if memoryTrimmed.count <= half && prefsTrimmed.count <= (availableBody - memoryTrimmed.count) {
            memoryBudget = memoryTrimmed.count
            prefsBudget = prefsTrimmed.count
        } else if prefsTrimmed.count <= half {
            prefsBudget = prefsTrimmed.count
            memoryBudget = max(0, availableBody - prefsBudget)
        } else if memoryTrimmed.count <= half {
            memoryBudget = memoryTrimmed.count
            prefsBudget = max(0, availableBody - memoryBudget)
        } else {
            memoryBudget = half
            prefsBudget = max(0, availableBody - half)
        }

        let rendered = memoryHeader
            + truncateAtLineBoundary(memoryTrimmed, maxChars: memoryBudget)
            + separator
            + prefsHeader
            + truncateAtLineBoundary(prefsTrimmed, maxChars: prefsBudget)
        return enforceHardCharLimit(rendered, limit: limit)
    }

    private nonisolated static func truncateAtLineBoundary(_ text: String, maxChars: Int) -> String {
        guard maxChars > 0 else { return "" }
        guard text.count > maxChars else { return text }
        let suffix = "\n...(truncated)"
        if maxChars <= suffix.count {
            return String(text.prefix(maxChars))
        }
        let bodyBudget = maxChars - suffix.count
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        var kept: [String] = []
        var used = 0
        for line in lines {
            let lineStr = String(line)
            let cost = kept.isEmpty ? lineStr.count : (1 + lineStr.count)
            if used + cost > bodyBudget {
                break
            }
            kept.append(lineStr)
            used += cost
        }
        if kept.isEmpty {
            return String(text.prefix(bodyBudget)) + suffix
        }
        return kept.joined(separator: "\n") + suffix
    }

    private nonisolated static func enforceHardCharLimit(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit))
    }

    public func listFiles() -> [VFSFileMetadata] {
        let fm = FileManager.default
        return VFSVirtualFile.allCases.map { file in
            guard let url = Self.existingReadableURL(
                for: file,
                rootDirectory: rootDirectory,
                legacyFallbackDirectory: legacyFallbackDirectory
            ), fm.fileExists(atPath: url.path) else {
                return VFSFileMetadata(file: file, sizeBytes: 0, lineCount: 0, updatedAt: nil, exists: false)
            }
            let content = read(file)
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            let sizeBytes = (attrs?[.size] as? NSNumber)?.intValue ?? content.utf8.count
            let updatedAt = attrs?[.modificationDate] as? Date
            let lineCount = content.isEmpty ? 0 : content.split(separator: "\n", omittingEmptySubsequences: false).count - (content.hasSuffix("\n") ? 1 : 0)
            return VFSFileMetadata(file: file, sizeBytes: sizeBytes, lineCount: max(0, lineCount), updatedAt: updatedAt, exists: true)
        }
    }

    private nonisolated static func resolvedURL(for file: VFSVirtualFile, in directory: URL) throws -> URL {
        let root = directory.standardizedFileURL
        let candidate = root.appendingPathComponent(file.filename, isDirectory: false).standardizedFileURL
        guard candidate.deletingLastPathComponent().path == root.path,
              candidate.lastPathComponent == file.filename else {
            throw VFSError.disallowedPath(file.filename)
        }
        return candidate
    }

    private nonisolated static func existingReadableURL(
        for file: VFSVirtualFile,
        rootDirectory: URL,
        legacyFallbackDirectory: URL?
    ) -> URL? {
        let fm = FileManager.default
        if let primary = try? resolvedURL(for: file, in: rootDirectory),
           fm.fileExists(atPath: primary.path) {
            return primary
        }
        if let legacyDir = legacyFallbackDirectory,
           let legacy = try? resolvedURL(for: file, in: legacyDir),
           fm.fileExists(atPath: legacy.path) {
            return legacy
        }
        return nil
    }

    private nonisolated static func readSync(
        _ file: VFSVirtualFile,
        rootDirectory: URL,
        legacyFallbackDirectory: URL?
    ) -> String {
        guard let url = existingReadableURL(
            for: file,
            rootDirectory: rootDirectory,
            legacyFallbackDirectory: legacyFallbackDirectory
        ),
              let data = try? Data(contentsOf: url),
              let content = String(data: data, encoding: .utf8) else {
            return ""
        }
        return content
    }

    private func resolvedURL(for file: VFSVirtualFile) throws -> URL {
        try Self.resolvedURL(for: file, in: rootDirectory)
    }

    private func atomicWrite(content: String, to targetURL: URL, file: VFSVirtualFile) throws {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        } catch {
            throw VFSError.ioFailure(file: file, message: "Failed to create VFS root directory: \(error.localizedDescription)")
        }
        let tempURL = rootDirectory.appendingPathComponent(".\(file.filename).\(UUID().uuidString).tmp", isDirectory: false)
        var renamed = false
        defer { if !renamed { try? fm.removeItem(at: tempURL) } }
        do {
            try Data(content.utf8).write(to: tempURL, options: .withoutOverwriting)
        } catch {
            throw VFSError.ioFailure(file: file, message: "Failed to write temporary file: \(error.localizedDescription)")
        }
        let rc = tempURL.path.withCString { src in targetURL.path.withCString { dst in Darwin.rename(src, dst) } }
        if rc != 0 {
            throw VFSError.ioFailure(file: file, message: "Atomic rename failed: \(String(cString: strerror(errno)))")
        }
        renamed = true
        mutationGeneration &+= 1
    }
}
