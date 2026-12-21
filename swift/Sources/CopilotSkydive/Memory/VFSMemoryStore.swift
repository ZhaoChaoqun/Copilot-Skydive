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
    public nonisolated static var defaultRootDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".copilot-skydive", isDirectory: true)
            .appendingPathComponent("vfs", isDirectory: true)
            .standardizedFileURL
    }

    public nonisolated let rootDirectory: URL

    public init(rootDirectory: URL? = nil) {
        self.rootDirectory = (rootDirectory ?? Self.defaultRootDirectory).standardizedFileURL
    }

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

    public func listFiles() -> [VFSFileMetadata] {
        let fm = FileManager.default
        return VFSVirtualFile.allCases.map { file in
            guard let url = try? resolvedURL(for: file), fm.fileExists(atPath: url.path) else {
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
    }
}
