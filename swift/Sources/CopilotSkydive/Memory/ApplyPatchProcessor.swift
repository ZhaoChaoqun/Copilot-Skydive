import Foundation

/// Parses and applies standard `*** Begin Patch` / `*** End Patch` VFS patches against `VFSMemoryStore`.
/// Supports `notes.md`, `memory.md`, `preferences.md`, and `taskN/notes.md` strictly inside the VFS sandbox.
public enum ApplyPatchProcessor {

    public enum PatchError: Error, Equatable, LocalizedError, Sendable {
        case malformedEnvelope
        case invalidFilePath(String)
        case unsupportedOperation(String)
        case hunkMismatch(file: String)

        public var errorDescription: String? {
            switch self {
            case .malformedEnvelope:
                return "Patch must start with '*** Begin Patch' and end with '*** End Patch'."
            case .invalidFilePath(let path):
                return "Disallowed VFS patch path: \(path)"
            case .unsupportedOperation(let op):
                return "Unsupported patch directive: \(op)"
            case .hunkMismatch(let file):
                return "Failed to match update hunk context in \(file)."
            }
        }
    }

    public struct PatchSummary: Equatable, Sendable {
        public let added: [String]
        public let updated: [String]
        public let deleted: [String]
        public let memoryNotices: [String]

        public init(
            added: [String],
            updated: [String],
            deleted: [String],
            memoryNotices: [String] = []
        ) {
            self.added = added
            self.updated = updated
            self.deleted = deleted
            self.memoryNotices = memoryNotices
        }

        public var description: String {
            var parts: [String] = []
            if !added.isEmpty { parts.append("added: \(added.joined(separator: ", "))") }
            if !updated.isEmpty { parts.append("updated: \(updated.joined(separator: ", "))") }
            if !deleted.isEmpty { parts.append("deleted: \(deleted.joined(separator: ", "))") }
            return parts.isEmpty ? "No files changed." : "Applied patch (\(parts.joined(separator: "; ")))."
        }
    }

    public enum Operation: Equatable, Sendable {
        case add(path: String, content: String)
        case update(path: String, hunks: [Hunk])
        case delete(path: String)
    }

    public struct Hunk: Equatable, Sendable {
        public let lines: [HunkLine]
    }

    public enum HunkLine: Equatable, Sendable {
        case context(String)
        case remove(String)
        case add(String)
    }

    /// Validates that `rawPath` is a safe relative VFS note path (`notes.md`, `memory.md`, `preferences.md`, or `task<N>/notes.md`).
    public static func validateVFSPath(_ rawPath: String) throws -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"),
              !trimmed.contains(".."),
              !trimmed.contains("\\") else {
            throw PatchError.invalidFilePath(rawPath)
        }
        if VFSVirtualFile(rawValue: trimmed) != nil {
            return trimmed
        }
        // Allow `task<digits>/notes.md`
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        if parts.count == 2,
           parts[0].hasPrefix("task"),
           parts[0].count > 4,
           parts[0].dropFirst(4).allSatisfy(\.isNumber),
           parts[1] == "notes.md" {
            return trimmed
        }
        throw PatchError.invalidFilePath(rawPath)
    }

    /// Parses a `*** Begin Patch` ... `*** End Patch` text block into structured operations.
    public static func parse(_ patchText: String) throws -> [Operation] {
        let rawLines = patchText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        guard let startIdx = rawLines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "*** Begin Patch" }),
              let endIdx = rawLines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "*** End Patch" }),
              endIdx > startIdx else {
            throw PatchError.malformedEnvelope
        }

        let body = Array(rawLines[(startIdx + 1)..<endIdx])
        var ops: [Operation] = []
        var i = 0

        while i < body.count {
            let line = body[i]
            if line.hasPrefix("*** Add File:") {
                let rawPath = String(line.dropFirst("*** Add File:".count))
                let path = try validateVFSPath(rawPath)
                i += 1
                var contentLines: [String] = []
                while i < body.count && !body[i].hasPrefix("*** ") {
                    let l = body[i]
                    if l.hasPrefix("+") {
                        contentLines.append(String(l.dropFirst()))
                    } else {
                        contentLines.append(l)
                    }
                    i += 1
                }
                ops.append(.add(path: path, content: contentLines.joined(separator: "\n")))
            } else if line.hasPrefix("*** Delete File:") {
                let rawPath = String(line.dropFirst("*** Delete File:".count))
                let path = try validateVFSPath(rawPath)
                ops.append(.delete(path: path))
                i += 1
            } else if line.hasPrefix("*** Update File:") {
                let rawPath = String(line.dropFirst("*** Update File:".count))
                let path = try validateVFSPath(rawPath)
                i += 1
                var hunks: [Hunk] = []
                var currentHunkLines: [HunkLine] = []

                while i < body.count && !body[i].hasPrefix("*** ") {
                    let l = body[i]
                    if l.hasPrefix("@@") {
                        if !currentHunkLines.isEmpty {
                            hunks.append(Hunk(lines: currentHunkLines))
                            currentHunkLines = []
                        }
                    } else if l.hasPrefix("+") {
                        currentHunkLines.append(.add(String(l.dropFirst())))
                    } else if l.hasPrefix("-") {
                        currentHunkLines.append(.remove(String(l.dropFirst())))
                    } else if l.hasPrefix(" ") {
                        currentHunkLines.append(.context(String(l.dropFirst())))
                    } else {
                        currentHunkLines.append(.context(l))
                    }
                    i += 1
                }
                if !currentHunkLines.isEmpty {
                    hunks.append(Hunk(lines: currentHunkLines))
                }
                ops.append(.update(path: path, hunks: hunks))
            } else if line.trimmingCharacters(in: .whitespaces).isEmpty {
                i += 1
            } else {
                throw PatchError.unsupportedOperation(line)
            }
        }

        return ops
    }

    /// Applies a single update hunk list to existing file text.
    public static func applyHunks(_ hunks: [Hunk], to original: String, fileName: String) throws -> String {
        var lines = original.isEmpty
            ? [String]()
            : original.replacingOccurrences(of: "\r\n", with: "\n")
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map(String.init)

        for hunk in hunks {
            let expectedOld: [String] = hunk.lines.compactMap { hl in
                switch hl {
                case .context(let s), .remove(let s): return s
                case .add: return nil
                }
            }
            let replacement: [String] = hunk.lines.compactMap { hl in
                switch hl {
                case .context(let s), .add(let s): return s
                case .remove: return nil
                }
            }

            if expectedOld.isEmpty {
                lines.append(contentsOf: replacement)
                continue
            }

            guard let matchIndex = findSubsequence(expectedOld, in: lines) else {
                throw PatchError.hunkMismatch(file: fileName)
            }
            lines.replaceSubrange(matchIndex..<(matchIndex + expectedOld.count), with: replacement)
        }

        return lines.joined(separator: "\n")
    }

    /// Applies a patch block to `VFSMemoryStore` (for standard files) and task note subpaths under `store.rootURL`.
    public static func apply(
        _ patchText: String,
        to store: VFSMemoryStore
    ) async throws -> PatchSummary {
        let ops = try parse(patchText)
        var added: [String] = []
        var updated: [String] = []
        var deleted: [String] = []
        var memoryNotices: [String] = []

        for op in ops {
            switch op {
            case .add(let path, let content):
                if isLongTermMemoryFile(path) {
                    let existing = try await readFile(path: path, store: store)
                    if !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        let merged = mergeAdditiveLines(existing: existing, incoming: content)
                        try await writeFile(path: path, content: merged, store: store)
                        updated.append(path)
                        memoryNotices.append(contentsOf: diffMemoryNotices(path: path, before: existing, after: merged))
                        continue
                    }
                    try await writeFile(path: path, content: content, store: store)
                    added.append(path)
                    memoryNotices.append(contentsOf: diffMemoryNotices(path: path, before: "", after: content))
                } else {
                    try await writeFile(path: path, content: content, store: store)
                    added.append(path)
                }

            case .update(let path, let hunks):
                let current = try await readFile(path: path, store: store)
                let patched = try applyHunks(hunks, to: current, fileName: path)
                try await writeFile(path: path, content: patched, store: store)
                updated.append(path)
                if isLongTermMemoryFile(path) {
                    memoryNotices.append(contentsOf: diffMemoryNotices(path: path, before: current, after: patched))
                }

            case .delete(let path):
                let previous = isLongTermMemoryFile(path) ? (try await readFile(path: path, store: store)) : ""
                try await deleteFile(path: path, store: store)
                deleted.append(path)
                if isLongTermMemoryFile(path), !previous.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    memoryNotices.append("Cleared \(path)")
                }
            }
        }

        return PatchSummary(added: added, updated: updated, deleted: deleted, memoryNotices: memoryNotices)
    }

    private static func isLongTermMemoryFile(_ path: String) -> Bool {
        path == VFSVirtualFile.memory.filename || path == VFSVirtualFile.preferences.filename
    }

    /// Merges incoming lines into an already-non-empty `memory.md` / `preferences.md` without overwriting
    /// existing memories or duplicating normalized lines/headings.
    public static func mergeAdditiveLines(existing: String, incoming: String) -> String {
        let normalizedExisting = existing.replacingOccurrences(of: "\r\n", with: "\n")
        let normalizedIncoming = incoming.replacingOccurrences(of: "\r\n", with: "\n")

        var existingLines = normalizedExisting.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while existingLines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            existingLines.removeLast()
        }

        var existingHeadings = Set<String>()
        var existingKeys = Set<String>()
        for line in existingLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            if trimmed.hasPrefix("#") {
                existingHeadings.insert(trimmed.lowercased())
            } else {
                let key = VFSMemoryStore.normalizedComparisonKey(trimmed)
                if !key.isEmpty {
                    existingKeys.insert(key)
                }
            }
        }

        var appended: [String] = []
        for rawLine in normalizedIncoming.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            if trimmed.hasPrefix("#") {
                let headingKey = trimmed.lowercased()
                if !existingHeadings.contains(headingKey) {
                    existingHeadings.insert(headingKey)
                    appended.append(trimmed)
                }
                continue
            }
            let key = VFSMemoryStore.normalizedComparisonKey(trimmed)
            guard !key.isEmpty, !existingKeys.contains(key) else { continue }
            existingKeys.insert(key)
            appended.append(line)
        }

        let merged = existingLines + appended
        guard !merged.isEmpty else { return "" }
        return merged.joined(separator: "\n") + "\n"
    }

    private static func diffMemoryNotices(path: String, before: String, after: String) -> [String] {
        let beforeEntries = VFSMemoryStore.parseEntries(from: before)
        let afterEntries = VFSMemoryStore.parseEntries(from: after)
        let beforeKeys = Set(beforeEntries.map(VFSMemoryStore.normalizedComparisonKey))
        let afterKeys = Set(afterEntries.map(VFSMemoryStore.normalizedComparisonKey))

        if afterEntries.isEmpty && !beforeEntries.isEmpty {
            return ["Cleared \(path)"]
        }

        var notices: [String] = []
        for entry in afterEntries {
            let key = VFSMemoryStore.normalizedComparisonKey(entry)
            if !beforeKeys.contains(key) {
                notices.append("+ Added to \(path): \(entry)")
            }
        }
        for entry in beforeEntries {
            let key = VFSMemoryStore.normalizedComparisonKey(entry)
            if !afterKeys.contains(key) {
                notices.append("- Removed from \(path): \(entry)")
            }
        }
        return notices
    }

    // MARK: - Store Dispatch Helpers

    private static func readFile(path: String, store: VFSMemoryStore) async throws -> String {
        if let vfsFile = VFSVirtualFile(rawValue: path) {
            return await store.read(vfsFile)
        }
        let url = store.rootDirectory.appendingPathComponent(path)
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    private static func writeFile(path: String, content: String, store: VFSMemoryStore) async throws {
        if let vfsFile = VFSVirtualFile(rawValue: path) {
            try await store.write(vfsFile, content: content)
            return
        }
        let url = store.rootDirectory.appendingPathComponent(path)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func deleteFile(path: String, store: VFSMemoryStore) async throws {
        if let vfsFile = VFSVirtualFile(rawValue: path) {
            try await store.delete(vfsFile)
            return
        }
        let url = store.rootDirectory.appendingPathComponent(path)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private static func findSubsequence(_ needle: [String], in haystack: [String]) -> Int? {
        guard !needle.isEmpty, needle.count <= haystack.count else { return nil }
        let limit = haystack.count - needle.count
        for start in 0...limit {
            var matched = true
            for offset in 0..<needle.count {
                if haystack[start + offset] != needle[offset] {
                    matched = false
                    break
                }
            }
            if matched { return start }
        }
        return nil
    }
}
