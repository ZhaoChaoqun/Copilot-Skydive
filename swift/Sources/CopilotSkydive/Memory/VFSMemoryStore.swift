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

/// Typed errors thrown by VFS path resolution, patch parsing, patch application, and persistence.
public enum VFSError: Error, Equatable, LocalizedError, Sendable {
    case disallowedPath(String)
    case emptyPatch
    case malformedPatch(line: Int, message: String)
    case hunkMismatch(file: VFSVirtualFile, hunkIndex: Int, detail: String)
    case ioFailure(file: VFSVirtualFile?, message: String)

    public var errorDescription: String? {
        switch self {
        case .disallowedPath(let path):
            return "Disallowed VFS path '\(path)'; only notes.md, memory.md, and preferences.md are permitted."
        case .emptyPatch:
            return "VFS patch contains no file operations."
        case .malformedPatch(let line, let message):
            return "Malformed VFS patch at line \(line): \(message)"
        case .hunkMismatch(let file, let hunkIndex, let detail):
            return "Failed to apply hunk #\(hunkIndex + 1) to \(file.filename): \(detail)"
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

    public init(
        file: VFSVirtualFile,
        sizeBytes: Int,
        lineCount: Int,
        updatedAt: Date?,
        exists: Bool
    ) {
        self.file = file
        self.sizeBytes = sizeBytes
        self.lineCount = lineCount
        self.updatedAt = updatedAt
        self.exists = exists
    }
}

/// Summary returned after an atomic `VFSMemoryStore.applyPatch(_:)` succeeds.
public struct VFSPatchReport: Equatable, Sendable {
    public let modifiedFiles: [VFSVirtualFile]
    public let operationsApplied: Int
    public let hunksApplied: Int
    public let linesAdded: Int
    public let linesRemoved: Int
    public let fuzzyMatches: Int
    public let summary: String

    public init(
        modifiedFiles: [VFSVirtualFile],
        operationsApplied: Int,
        hunksApplied: Int,
        linesAdded: Int,
        linesRemoved: Int,
        fuzzyMatches: Int,
        summary: String
    ) {
        self.modifiedFiles = modifiedFiles
        self.operationsApplied = operationsApplied
        self.hunksApplied = hunksApplied
        self.linesAdded = linesAdded
        self.linesRemoved = linesRemoved
        self.fuzzyMatches = fuzzyMatches
        self.summary = summary
    }
}

/// Single line inside a unified / ApplyPatch update hunk.
public enum VFSPatchLine: Equatable, Sendable {
    case context(String)
    case removed(String)
    case added(String)
}

/// A parsed update hunk inside `*** Update File: <file>`.
public struct VFSPatchHunk: Equatable, Sendable {
    public let contextHint: String?
    public let unifiedOldStart: Int?
    public let lines: [VFSPatchLine]
    public let isEndOfFile: Bool

    public init(
        contextHint: String? = nil,
        unifiedOldStart: Int? = nil,
        lines: [VFSPatchLine],
        isEndOfFile: Bool = false
    ) {
        self.contextHint = contextHint
        self.unifiedOldStart = unifiedOldStart
        self.lines = lines
        self.isEndOfFile = isEndOfFile
    }
}

/// A single parsed file operation inside a VFS patch.
public enum VFSPatchOperation: Equatable, Sendable {
    case addFile(file: VFSVirtualFile, lines: [String])
    case updateFile(file: VFSVirtualFile, hunks: [VFSPatchHunk])
    case deleteFile(file: VFSVirtualFile)

    public var file: VFSVirtualFile {
        switch self {
        case .addFile(let file, _), .updateFile(let file, _), .deleteFile(let file):
            return file
        }
    }
}

/// Parser for native Skydive / ApplyPatch VFS patches.
public enum VFSPatchParser {
    private static let beginPatchMarker = "*** Begin Patch"
    private static let endPatchMarker = "*** End Patch"
    private static let endOfFileMarker = "*** End of File"
    private static let addFilePrefix = "*** Add File:"
    private static let updateFilePrefix = "*** Update File:"
    private static let deleteFilePrefix = "*** Delete File:"
    private static let moveToPrefix = "*** Move to:"

    public static func parse(_ patchText: String) throws -> [VFSPatchOperation] {
        let normalized = patchText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var rawLines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        // Strip a single trailing empty entry produced by a trailing newline at EOF.
        if normalized.hasSuffix("\n"), !rawLines.isEmpty {
            rawLines.removeLast()
        }

        var index = 0
        while index < rawLines.count && rawLines[index].trimmingCharacters(in: .whitespaces).isEmpty {
            index += 1
        }

        guard index < rawLines.count else {
            throw VFSError.emptyPatch
        }

        if trimTrailingWhitespace(rawLines[index]) == beginPatchMarker {
            index += 1
        }

        var operations: [VFSPatchOperation] = []

        while index < rawLines.count {
            let line = rawLines[index]
            let rightTrimmed = trimTrailingWhitespace(line)

            if rightTrimmed.trimmingCharacters(in: .whitespaces).isEmpty {
                index += 1
                continue
            }
            if rightTrimmed == endPatchMarker {
                break
            }

            if rightTrimmed.hasPrefix(addFilePrefix) {
                let rawPath = String(rightTrimmed.dropFirst(addFilePrefix.count))
                let file = try VFSVirtualFile.resolve(rawPath)
                index += 1
                let addedLines = try parseAddFileBody(lines: rawLines, index: &index)
                operations.append(.addFile(file: file, lines: addedLines))
            } else if rightTrimmed.hasPrefix(updateFilePrefix) {
                let rawPath = String(rightTrimmed.dropFirst(updateFilePrefix.count))
                let file = try VFSVirtualFile.resolve(rawPath)
                index += 1
                let hunks = try parseUpdateFileBody(lines: rawLines, index: &index, headerLine: index)
                operations.append(.updateFile(file: file, hunks: hunks))
            } else if rightTrimmed.hasPrefix(deleteFilePrefix) {
                let rawPath = String(rightTrimmed.dropFirst(deleteFilePrefix.count))
                let file = try VFSVirtualFile.resolve(rawPath)
                index += 1
                try validateDeleteFileBody(lines: rawLines, index: &index)
                operations.append(.deleteFile(file: file))
            } else if rightTrimmed.hasPrefix(moveToPrefix) {
                let rawPath = String(rightTrimmed.dropFirst(moveToPrefix.count))
                _ = try VFSVirtualFile.resolve(rawPath)
                throw VFSError.malformedPatch(line: index + 1, message: "Move operations are not supported on fixed virtual files.")
            } else {
                throw VFSError.malformedPatch(line: index + 1, message: "Unexpected directive or line '\(line)'.")
            }
        }

        guard !operations.isEmpty else {
            throw VFSError.emptyPatch
        }

        return operations
    }

    private static func trimTrailingWhitespace(_ text: String) -> String {
        var end = text.endIndex
        while end > text.startIndex {
            let prev = text.index(before: end)
            if text[prev] == " " || text[prev] == "\t" {
                end = prev
            } else {
                break
            }
        }
        return String(text[..<end])
    }

    private static func isOperationBoundary(_ line: String) -> Bool {
        // Require column-0 `*** ` so context lines starting with `" *** ..."` stay inside hunk bodies.
        let rightTrimmed = trimTrailingWhitespace(line)
        return rightTrimmed == endPatchMarker
            || rightTrimmed.hasPrefix(addFilePrefix)
            || rightTrimmed.hasPrefix(updateFilePrefix)
            || rightTrimmed.hasPrefix(deleteFilePrefix)
            || rightTrimmed.hasPrefix(moveToPrefix)
    }

    private static func parseAddFileBody(lines: [String], index: inout Int) throws -> [String] {
        var added: [String] = []
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if isOperationBoundary(line) {
                break
            }
            if trimmed == endOfFileMarker {
                index += 1
                continue
            }
            if line.hasPrefix("+") {
                added.append(String(line.dropFirst()))
                index += 1
                continue
            }
            if trimmed.isEmpty {
                // Allow blank separator lines before the next directive or EOF.
                if isFollowedByBoundaryOrEOF(lines: lines, from: index + 1) {
                    index += 1
                    continue
                }
            }
            throw VFSError.malformedPatch(line: index + 1, message: "Expected '+' line inside Add File block, found '\(line)'.")
        }
        return added
    }

    private static func validateDeleteFileBody(lines: [String], index: inout Int) throws {
        while index < lines.count {
            let line = lines[index]
            if isOperationBoundary(line) {
                break
            }
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                index += 1
                continue
            }
            throw VFSError.malformedPatch(line: index + 1, message: "Unexpected body line inside Delete File block: '\(line)'.")
        }
    }

    private static func parseUpdateFileBody(lines: [String], index: inout Int, headerLine: Int) throws -> [VFSPatchHunk] {
        var hunks: [VFSPatchHunk] = []
        var activeLines: [VFSPatchLine]?
        var activeHint: String?
        var activeOldStart: Int?
        var activeEOF = false
        var activeHeaderLine = headerLine

        func flushHunk() throws {
            guard let collected = activeLines else { return }
            guard !collected.isEmpty else {
                throw VFSError.malformedPatch(line: activeHeaderLine, message: "Update File hunk contains no diff lines.")
            }
            hunks.append(
                VFSPatchHunk(
                    contextHint: activeHint,
                    unifiedOldStart: activeOldStart,
                    lines: collected,
                    isEndOfFile: activeEOF
                )
            )
            activeLines = nil
            activeHint = nil
            activeOldStart = nil
            activeEOF = false
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if isOperationBoundary(line) {
                if trimmed.hasPrefix(moveToPrefix) {
                    let rawTarget = String(trimmed.dropFirst(moveToPrefix.count))
                    _ = try VFSVirtualFile.resolve(rawTarget)
                    throw VFSError.malformedPatch(line: index + 1, message: "Move operations are not supported on fixed virtual files.")
                }
                break
            }

            if line.hasPrefix("@@") {
                try flushHunk()
                let parsedHeader = parseHunkHeader(line)
                activeHint = parsedHeader.contextHint
                activeOldStart = parsedHeader.unifiedOldStart
                activeLines = []
                activeEOF = false
                activeHeaderLine = index + 1
                index += 1
                continue
            }

            if trimmed == endOfFileMarker {
                if activeLines != nil {
                    activeEOF = true
                }
                index += 1
                continue
            }

            if let first = line.first {
                switch first {
                case " ":
                    if activeLines == nil {
                        activeLines = []
                        activeHeaderLine = index + 1
                    }
                    activeLines?.append(.context(String(line.dropFirst())))
                    index += 1
                    continue
                case "-":
                    if activeLines == nil {
                        activeLines = []
                        activeHeaderLine = index + 1
                    }
                    activeLines?.append(.removed(String(line.dropFirst())))
                    index += 1
                    continue
                case "+":
                    if activeLines == nil {
                        activeLines = []
                        activeHeaderLine = index + 1
                    }
                    activeLines?.append(.added(String(line.dropFirst())))
                    index += 1
                    continue
                default:
                    throw VFSError.malformedPatch(line: index + 1, message: "Invalid hunk line prefix in '\(line)'.")
                }
            } else {
                // Empty line (`""`): treat as blank context line if followed by more hunk lines,
                // otherwise as a separator before the next hunk / directive / EOF.
                if activeLines != nil, isFollowedByHunkContent(lines: lines, from: index + 1) {
                    activeLines?.append(.context(""))
                }
                index += 1
            }
        }

        try flushHunk()

        guard !hunks.isEmpty else {
            throw VFSError.malformedPatch(line: headerLine, message: "Update File block has no hunks.")
        }

        return hunks
    }

    private static func isFollowedByBoundaryOrEOF(lines: [String], from start: Int) -> Bool {
        var i = start
        while i < lines.count {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                i += 1
                continue
            }
            return isOperationBoundary(lines[i])
        }
        return true
    }

    private static func isFollowedByHunkContent(lines: [String], from start: Int) -> Bool {
        var i = start
        while i < lines.count {
            let line = lines[i]
            if line.isEmpty {
                i += 1
                continue
            }
            if isOperationBoundary(line) || line.hasPrefix("@@") || line.trimmingCharacters(in: .whitespaces) == endOfFileMarker {
                return false
            }
            if let first = line.first, first == " " || first == "-" || first == "+" {
                return true
            }
            return false
        }
        return false
    }

    /// Parses `@@`, `@@ <context>`, `@@ -a,b +c,d @@`, and `@@ -a,b +c,d @@ <context>`.
    private static func parseHunkHeader(_ line: String) -> (contextHint: String?, unifiedOldStart: Int?) {
        let afterPrefix = String(line.dropFirst(2))
        let trimmed = afterPrefix.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            return (nil, nil)
        }

        // Unified diff format: `@@ -12,4 +12,5 @@ optional context`
        if let closingRange = trimmed.range(of: "@@") {
            let rangePart = String(trimmed[..<closingRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            let trailingContext = String(trimmed[closingRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            let oldStart = extractUnifiedOldStart(from: rangePart)
            return (trailingContext.isEmpty ? nil : trailingContext, oldStart)
        }

        return (trimmed, nil)
    }

    private static func extractUnifiedOldStart(from rangePart: String) -> Int? {
        let tokens = rangePart.split(whereSeparator: { $0 == " " || $0 == "\t" })
        for token in tokens where token.hasPrefix("-") {
            let numPart = token.dropFirst().split(separator: ",").first
            if let numPart, let value = Int(numPart) {
                return value
            }
        }
        return nil
    }
}

/// Persistent, actor-isolated virtual filesystem store for Copilot Skydive memory (`notes.md`, `memory.md`, `preferences.md`).
/// Guarantees whitelisted path isolation, atomic temp-file rename writes, transactional multi-file patch rollback,
/// and deterministic Prompt Cache snapshot rendering.
public actor VFSMemoryStore {
    public nonisolated static var defaultRootDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".copilot-skydive", isDirectory: true)
            .appendingPathComponent("vfs", isDirectory: true)
            .standardizedFileURL
    }

    public nonisolated let rootDirectory: URL

    public init(rootDirectory: URL? = nil) {
        if let rootDirectory {
            self.rootDirectory = rootDirectory.standardizedFileURL
        } else {
            self.rootDirectory = Self.defaultRootDirectory
        }
    }

    // MARK: - Basic Read / Write / Delete

    public func read(_ file: VFSVirtualFile) -> String {
        guard let url = try? resolvedURL(for: file),
              FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let content = String(data: data, encoding: .utf8) else {
            return ""
        }
        return content
    }

    public func read(path: String) throws -> String {
        let file = try VFSVirtualFile.resolve(path)
        return read(file)
    }

    public func write(_ file: VFSVirtualFile, content: String) throws {
        let targetURL = try resolvedURL(for: file)
        try atomicWrite(content: content, to: targetURL, file: file)
    }

    public func write(path: String, content: String) throws {
        let file = try VFSVirtualFile.resolve(path)
        try write(file, content: content)
    }

    public func delete(_ file: VFSVirtualFile) throws {
        try write(file, content: "")
    }

    public func delete(path: String) throws {
        let file = try VFSVirtualFile.resolve(path)
        try delete(file)
    }

    // MARK: - Atomic Multi-File Patching

    public func applyPatch(_ patchText: String) throws -> VFSPatchReport {
        let operations = try VFSPatchParser.parse(patchText)

        // Stage all file transitions purely in memory before touching disk.
        var stagedContents: [VFSVirtualFile: String] = [:]
        var originalSnapshots: [VFSVirtualFile: (existed: Bool, content: String)] = [:]
        var modifiedOrder: [VFSVirtualFile] = []

        func currentContent(for file: VFSVirtualFile) throws -> String {
            if let staged = stagedContents[file] {
                return staged
            }
            let url = try resolvedURL(for: file)
            let existed = FileManager.default.fileExists(atPath: url.path)
            let content = read(file)
            originalSnapshots[file] = (existed: existed, content: content)
            stagedContents[file] = content
            return content
        }

        func recordModified(_ file: VFSVirtualFile) {
            if !modifiedOrder.contains(file) {
                modifiedOrder.append(file)
            }
        }

        var hunksApplied = 0
        var totalAdded = 0
        var totalRemoved = 0
        var totalFuzzy = 0

        for operation in operations {
            switch operation {
            case .addFile(let file, let addedLines):
                let existing = try currentContent(for: file)
                let oldLineCount = Self.countLines(in: existing)
                let newContent = addedLines.isEmpty ? "" : (addedLines.joined(separator: "\n") + "\n")
                stagedContents[file] = newContent
                recordModified(file)
                totalAdded += addedLines.count
                totalRemoved += oldLineCount

            case .deleteFile(let file):
                let existing = try currentContent(for: file)
                totalRemoved += Self.countLines(in: existing)
                stagedContents[file] = ""
                recordModified(file)

            case .updateFile(let file, let hunks):
                let existing = try currentContent(for: file)
                let result = try Self.applyHunks(hunks, to: existing, file: file)
                stagedContents[file] = result.content
                recordModified(file)
                hunksApplied += hunks.count
                totalAdded += result.linesAdded
                totalRemoved += result.linesRemoved
                totalFuzzy += result.fuzzyMatches
            }
        }

        // Commit atomically across touched files; roll back any already-written file on I/O failure.
        var committedFiles: [VFSVirtualFile] = []
        do {
            for file in modifiedOrder {
                guard let newContent = stagedContents[file] else { continue }
                let targetURL = try resolvedURL(for: file)
                try atomicWrite(content: newContent, to: targetURL, file: file)
                committedFiles.append(file)
            }
        } catch {
            for file in committedFiles.reversed() {
                guard let snapshot = originalSnapshots[file],
                      let url = try? resolvedURL(for: file) else { continue }
                if snapshot.existed {
                    try? atomicWrite(content: snapshot.content, to: url, file: file)
                } else {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            throw error
        }

        let fileList = modifiedOrder.map(\.filename).joined(separator: ", ")
        let summary = "Applied \(operations.count) operation(s) across \(fileList) (+\(totalAdded)/-\(totalRemoved) lines)"
        return VFSPatchReport(
            modifiedFiles: modifiedOrder,
            operationsApplied: operations.count,
            hunksApplied: hunksApplied,
            linesAdded: totalAdded,
            linesRemoved: totalRemoved,
            fuzzyMatches: totalFuzzy,
            summary: summary
        )
    }

    // MARK: - Prompt Cache Snapshot & Metadata

    /// Renders all 3 virtual files in a deterministic, timestamp-free format suitable for a stable Prompt Cache prefix.
    public func renderPromptSnapshot(maxCharsPerFile: Int = 2_000) -> String {
        let cap = max(0, maxCharsPerFile)
        var sections: [String] = ["<vfs_memory>"]

        for file in VFSVirtualFile.allCases {
            let raw = read(file)
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            let body: String
            if raw.isEmpty {
                body = "(empty)"
            } else if cap == 0 {
                body = ""
            } else if raw.count > cap {
                let suffix = "\n... [truncated]"
                if cap > suffix.count {
                    body = String(raw.prefix(cap - suffix.count)) + suffix
                } else {
                    body = String(raw.prefix(cap))
                }
            } else {
                body = raw
            }

            sections.append("## \(file.filename)\n\(body)")
        }

        sections.append("</vfs_memory>")
        return sections.joined(separator: "\n\n")
    }

    /// Returns metadata for all whitelisted virtual files in canonical order.
    public func listFiles() -> [VFSFileMetadata] {
        let fm = FileManager.default
        return VFSVirtualFile.allCases.map { file in
            guard let url = try? resolvedURL(for: file),
                  fm.fileExists(atPath: url.path) else {
                return VFSFileMetadata(
                    file: file,
                    sizeBytes: 0,
                    lineCount: 0,
                    updatedAt: nil,
                    exists: false
                )
            }
            let content = read(file)
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            let sizeBytes = (attrs?[.size] as? NSNumber)?.intValue ?? content.utf8.count
            let updatedAt = attrs?[.modificationDate] as? Date
            return VFSFileMetadata(
                file: file,
                sizeBytes: sizeBytes,
                lineCount: Self.countLines(in: content),
                updatedAt: updatedAt,
                exists: true
            )
        }
    }

    // MARK: - Private Disk Helpers

    private func resolvedURL(for file: VFSVirtualFile) throws -> URL {
        let root = rootDirectory.standardizedFileURL
        let candidate = root.appendingPathComponent(file.filename, isDirectory: false).standardizedFileURL
        guard candidate.deletingLastPathComponent().path == root.path,
              candidate.lastPathComponent == file.filename else {
            throw VFSError.disallowedPath(file.filename)
        }
        return candidate
    }

    private func atomicWrite(content: String, to targetURL: URL, file: VFSVirtualFile) throws {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        } catch {
            throw VFSError.ioFailure(file: file, message: "Failed to create VFS root directory: \(error.localizedDescription)")
        }

        let tempURL = rootDirectory
            .appendingPathComponent(".\(file.filename).\(UUID().uuidString).tmp", isDirectory: false)
        let data = Data(content.utf8)

        var renamed = false
        defer {
            if !renamed {
                try? fm.removeItem(at: tempURL)
            }
        }

        do {
            try data.write(to: tempURL, options: .withoutOverwriting)
        } catch {
            throw VFSError.ioFailure(file: file, message: "Failed to write temporary file: \(error.localizedDescription)")
        }

        let rc = tempURL.path.withCString { src in
            targetURL.path.withCString { dst in
                Darwin.rename(src, dst)
            }
        }
        if rc != 0 {
            let errText = String(cString: strerror(errno))
            throw VFSError.ioFailure(file: file, message: "Atomic rename failed: \(errText)")
        }
        renamed = true
    }

    // MARK: - Private Hunk Application

    private struct HunkApplyResult {
        let content: String
        let linesAdded: Int
        let linesRemoved: Int
        let fuzzyMatches: Int
    }

    private enum MatchMode {
        case exact
        case trailingWhitespaceTrimmed
        case trimmed
        case collapsedWhitespace

        var isFuzzy: Bool { self != .exact }
    }

    private static func applyHunks(
        _ hunks: [VFSPatchHunk],
        to originalContent: String,
        file: VFSVirtualFile
    ) throws -> HunkApplyResult {
        let normalized = originalContent
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let hadTrailingNewline = normalized.hasSuffix("\n")
        var fileLines = splitPreservingEmpty(normalized)
        var cursor = 0
        var totalAdded = 0
        var totalRemoved = 0
        var totalFuzzy = 0

        for (hunkIdx, hunk) in hunks.enumerated() {
            let oldLines: [String] = hunk.lines.compactMap {
                switch $0 {
                case .context(let text), .removed(let text): return text
                case .added: return nil
                }
            }
            let addedCount = hunk.lines.reduce(0) { acc, entry in
                if case .added = entry { return acc + 1 }
                return acc
            }
            let removedCount = hunk.lines.reduce(0) { acc, entry in
                if case .removed = entry { return acc + 1 }
                return acc
            }

            // Pure-addition hunk (no context or removed lines).
            if oldLines.isEmpty {
                let inserted: [String] = hunk.lines.compactMap {
                    if case .added(let text) = $0 { return text }
                    return nil
                }
                let insertPos: Int
                if let hint = hunk.contextHint, !hint.isEmpty {
                    guard let anchor = findAnchorIndex(hint: hint, in: fileLines, startAt: cursor) else {
                        throw VFSError.hunkMismatch(
                            file: file,
                            hunkIndex: hunkIdx,
                            detail: "Context header '\(hint)' not found for insertion."
                        )
                    }
                    if anchor.isFuzzy { totalFuzzy += 1 }
                    insertPos = anchor.index + 1
                } else if let oldStart = hunk.unifiedOldStart, oldStart == 0, fileLines.isEmpty {
                    insertPos = 0
                } else {
                    insertPos = fileLines.count
                }

                fileLines.insert(contentsOf: inserted, at: insertPos)
                cursor = insertPos + inserted.count
                totalAdded += addedCount
                continue
            }

            var searchStart = cursor
            if let hint = hunk.contextHint, !hint.isEmpty,
               let anchor = findAnchorIndex(hint: hint, in: fileLines, startAt: cursor) {
                searchStart = anchor.index
            }

            guard let match = findSequence(
                oldLines,
                in: fileLines,
                searchStart: searchStart,
                preferredStart: hunk.unifiedOldStart.map { max(0, $0 - 1) },
                preferEOF: hunk.isEndOfFile
            ) else {
                let preview = oldLines.prefix(2).joined(separator: " | ")
                throw VFSError.hunkMismatch(
                    file: file,
                    hunkIndex: hunkIdx,
                    detail: "Unable to locate expected context: [\(preview)]"
                )
            }

            if match.mode.isFuzzy {
                totalFuzzy += 1
            }

            // Build replacement lines; preserve original file text on fuzzy-matched unchanged context lines.
            var replacement: [String] = []
            var oldOffset = 0
            for entry in hunk.lines {
                switch entry {
                case .context(let text):
                    if match.mode.isFuzzy {
                        replacement.append(fileLines[match.index + oldOffset])
                    } else {
                        replacement.append(text)
                    }
                    oldOffset += 1
                case .removed:
                    oldOffset += 1
                case .added(let text):
                    replacement.append(text)
                }
            }

            fileLines.replaceSubrange(match.index..<(match.index + oldLines.count), with: replacement)
            cursor = match.index + replacement.count
            totalAdded += addedCount
            totalRemoved += removedCount
        }

        let newContent: String
        if fileLines.isEmpty {
            newContent = ""
        } else if normalized.isEmpty || hadTrailingNewline {
            newContent = fileLines.joined(separator: "\n") + "\n"
        } else {
            newContent = fileLines.joined(separator: "\n")
        }

        return HunkApplyResult(
            content: newContent,
            linesAdded: totalAdded,
            linesRemoved: totalRemoved,
            fuzzyMatches: totalFuzzy
        )
    }

    private static func findAnchorIndex(
        hint: String,
        in lines: [String],
        startAt: Int
    ) -> (index: Int, isFuzzy: Bool)? {
        let clampedStart = min(max(0, startAt), lines.count)
        let passes: [(MatchMode, Range<Int>)] = [
            (.exact, clampedStart..<lines.count),
            (.exact, 0..<clampedStart),
            (.trimmed, clampedStart..<lines.count),
            (.trimmed, 0..<clampedStart),
            (.collapsedWhitespace, clampedStart..<lines.count),
            (.collapsedWhitespace, 0..<clampedStart)
        ]

        for (mode, range) in passes {
            for idx in range where linesMatch(lines[idx], hint, mode: mode) {
                return (idx, mode.isFuzzy)
            }
        }
        return nil
    }

    private static func findSequence(
        _ needle: [String],
        in haystack: [String],
        searchStart: Int,
        preferredStart: Int?,
        preferEOF: Bool
    ) -> (index: Int, mode: MatchMode)? {
        guard !needle.isEmpty, needle.count <= haystack.count else {
            return nil
        }

        let maxStart = haystack.count - needle.count
        let clampedStart = min(max(0, searchStart), maxStart + 1)
        let modes: [MatchMode] = [.exact, .trailingWhitespaceTrimmed, .trimmed, .collapsedWhitespace]

        for mode in modes {
            if preferEOF {
                let eofIndex = maxStart
                if matchesAt(haystack: haystack, needle: needle, index: eofIndex, mode: mode) {
                    return (eofIndex, mode)
                }
            }

            if clampedStart <= maxStart {
                let forwardMatches = (clampedStart...maxStart).filter {
                    matchesAt(haystack: haystack, needle: needle, index: $0, mode: mode)
                }
                if let chosen = pickBestMatch(forwardMatches, preferredStart: preferredStart) {
                    return (chosen, mode)
                }
            }

            if clampedStart > 0 {
                let earlierEnd = min(clampedStart - 1, maxStart)
                if earlierEnd >= 0 {
                    let earlierMatches = (0...earlierEnd).filter {
                        matchesAt(haystack: haystack, needle: needle, index: $0, mode: mode)
                    }
                    if let chosen = pickBestMatch(earlierMatches, preferredStart: preferredStart) {
                        return (chosen, mode)
                    }
                }
            }
        }

        return nil
    }

    private static func pickBestMatch(_ candidates: [Int], preferredStart: Int?) -> Int? {
        guard !candidates.isEmpty else { return nil }
        guard let preferredStart else { return candidates.first }
        return candidates.min { lhs, rhs in
            let dl = abs(lhs - preferredStart)
            let dr = abs(rhs - preferredStart)
            return dl == dr ? lhs < rhs : dl < dr
        }
    }

    private static func matchesAt(
        haystack: [String],
        needle: [String],
        index: Int,
        mode: MatchMode
    ) -> Bool {
        for offset in 0..<needle.count {
            if !linesMatch(haystack[index + offset], needle[offset], mode: mode) {
                return false
            }
        }
        return true
    }

    private static func linesMatch(_ lhs: String, _ rhs: String, mode: MatchMode) -> Bool {
        switch mode {
        case .exact:
            return lhs == rhs
        case .trailingWhitespaceTrimmed:
            return trimTrailingWhitespace(lhs) == trimTrailingWhitespace(rhs)
        case .trimmed:
            return lhs.trimmingCharacters(in: .whitespaces) == rhs.trimmingCharacters(in: .whitespaces)
        case .collapsedWhitespace:
            return collapseHorizontalWhitespace(lhs) == collapseHorizontalWhitespace(rhs)
        }
    }

    private static func trimTrailingWhitespace(_ text: String) -> String {
        var end = text.endIndex
        while end > text.startIndex {
            let prev = text.index(before: end)
            if text[prev] == " " || text[prev] == "\t" {
                end = prev
            } else {
                break
            }
        }
        return String(text[..<end])
    }

    private static func collapseHorizontalWhitespace(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        var out = ""
        out.reserveCapacity(trimmed.count)
        var lastWasSpace = false
        for ch in trimmed {
            if ch == " " || ch == "\t" {
                if !lastWasSpace {
                    out.append(" ")
                    lastWasSpace = true
                }
            } else {
                out.append(ch)
                lastWasSpace = false
            }
        }
        return out
    }

    private static func splitPreservingEmpty(_ content: String) -> [String] {
        guard !content.isEmpty else { return [] }
        var lines = content.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if content.hasSuffix("\n"), !lines.isEmpty {
            lines.removeLast()
        }
        return lines
    }

    private static func countLines(in content: String) -> Int {
        guard !content.isEmpty else { return 0 }
        let normalized = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return splitPreservingEmpty(normalized).count
    }
}
