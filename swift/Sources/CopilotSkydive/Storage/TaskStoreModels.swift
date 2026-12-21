import Foundation

// MARK: - Task Lifecycle Enums

public enum TaskState: String, Codable, Equatable, Sendable {
    case queued
    case active
    case waitingInput = "waiting_input"
    case done
    case failed
    case cancelled

    public var isTerminal: Bool {
        switch self {
        case .done, .failed, .cancelled:
            return true
        case .queued, .active, .waitingInput:
            return false
        }
    }

    public static func parse(_ raw: String) -> TaskState? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "queued":
            return .queued
        case "active":
            return .active
        case "waiting_input", "waitinginput", "waiting-input":
            return .waitingInput
        case "done", "completed":
            return .done
        case "failed", "error":
            return .failed
        case "cancelled", "canceled":
            return .cancelled
        default:
            return nil
        }
    }
}

public enum TaskReason: String, Codable, Equatable, Sendable {
    case success
    case interrupted
    case error
    case paused
    case preempted
    case awaitingUserContent = "awaiting_user_content"
    case userCancelled = "user_cancelled"
    case resumed

    public static func parse(_ raw: String) -> TaskReason? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "success":
            return .success
        case "interrupted":
            return .interrupted
        case "error":
            return .error
        case "paused":
            return .paused
        case "preempted":
            return .preempted
        case "awaiting_user_content", "awaitingusercontent", "awaiting-user-content":
            return .awaitingUserContent
        case "user_cancelled", "user_canceled", "usercancelled":
            return .userCancelled
        case "resumed":
            return .resumed
        default:
            return nil
        }
    }
}

public enum TaskSource: String, Codable, Equatable, Sendable {
    case voice
    case text
    case eval
}

// MARK: - Core Records (aligned with native Skydive primary.sqlite3, plaintext JSON)

/// Plaintext JSON task record persisted in `tasks.record`.
public struct TaskRecord: Codable, Equatable, Sendable, Identifiable {
    public var id: Int64
    public var title: String
    public var request: String
    public var state: TaskState
    public var reason: TaskReason?
    public var source: TaskSource
    public var hidden: Bool
    public var appsUsed: [String]
    public var summary: String?
    public var originItemID: String?
    public var pendingInputPrompt: String?
    public var contextNotes: String?
    public var preemptedOrder: Int64?
    public var created: Double
    public var activated: Double?
    public var deactivated: Double?
    public var changed: Double
    public var lastAccessed: Double

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case request
        case state
        case reason
        case source
        case hidden
        case appsUsed = "apps_used"
        case summary
        case originItemID = "origin_item_id"
        case pendingInputPrompt = "pending_input_prompt"
        case contextNotes = "context_notes"
        case preemptedOrder = "preempted_order"
        case created
        case activated
        case deactivated
        case changed
        case lastAccessed = "last_accessed"
    }

    public init(
        id: Int64,
        title: String,
        request: String,
        state: TaskState = .active,
        reason: TaskReason? = nil,
        source: TaskSource = .text,
        hidden: Bool = false,
        appsUsed: [String] = [],
        summary: String? = nil,
        originItemID: String? = nil,
        pendingInputPrompt: String? = nil,
        contextNotes: String? = nil,
        preemptedOrder: Int64? = nil,
        created: Double,
        activated: Double? = nil,
        deactivated: Double? = nil,
        changed: Double? = nil,
        lastAccessed: Double? = nil
    ) {
        self.id = id
        self.title = title
        self.request = request
        self.state = state
        self.reason = reason
        self.source = source
        self.hidden = hidden
        self.appsUsed = appsUsed
        self.summary = summary
        self.originItemID = originItemID
        self.pendingInputPrompt = pendingInputPrompt
        self.contextNotes = contextNotes
        self.preemptedOrder = preemptedOrder
        self.created = created
        self.activated = activated
        self.deactivated = deactivated
        self.changed = changed ?? created
        self.lastAccessed = lastAccessed ?? created
    }
}

/// Persistent plaintext memory/note file stored in `files`.
public struct MemoryFile: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var ownerTaskID: Int64?
    public var revision: Int
    public var title: String
    public var content: String
    public var wireBytes: Int
    public var created: Double
    public var updated: Double

    enum CodingKeys: String, CodingKey {
        case id
        case ownerTaskID = "owner_task_id"
        case revision
        case title
        case content
        case wireBytes = "wire_bytes"
        case created
        case updated
    }

    public init(
        id: String,
        ownerTaskID: Int64?,
        revision: Int,
        title: String,
        content: String,
        wireBytes: Int,
        created: Double,
        updated: Double
    ) {
        self.id = id
        self.ownerTaskID = ownerTaskID
        self.revision = revision
        self.title = title
        self.content = content
        self.wireBytes = wireBytes
        self.created = created
        self.updated = updated
    }
}

// MARK: - History Records

public enum HistoryItemKind: String, Codable, Equatable, Sendable {
    case userText = "user_text"
    case command = "command"
    case commandResult = "command_result"
    case assistantReply = "assistant_reply"
    case reasoning = "reasoning"

    /// Retention TTL matching native Skydive (30d for user/assistant text, 7d for commands/results/reasoning).
    public var defaultTTL: TimeInterval {
        switch self {
        case .userText, .assistantReply:
            return 2_592_000.0 // 30 days
        case .command, .commandResult, .reasoning:
            return 604_800.0 // 7 days
        }
    }
}

/// Plaintext JSON item record persisted in `history_items.record`.
public struct HistoryItemRecord: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var kind: HistoryItemKind
    public var created: Double
    public var expiresAt: Double
    public var revision: Int
    public var taskIDs: [Int64]
    public var text: String?
    public var source: String?
    public var callID: String?
    public var toolName: String?
    public var arguments: String?
    public var output: String?
    public var ok: Bool?
    public var frontmostApp: String?
    public var durationMs: Double?

    enum CodingKeys: String, CodingKey {
        case id
        case kind
        case created
        case expiresAt = "expires_at"
        case revision
        case taskIDs = "task_ids"
        case text
        case source
        case callID = "call_id"
        case toolName = "tool_name"
        case arguments
        case output
        case ok
        case frontmostApp = "frontmost_app"
        case durationMs = "duration_ms"
    }

    public init(
        id: String,
        kind: HistoryItemKind,
        created: Double,
        expiresAt: Double,
        revision: Int = 1,
        taskIDs: [Int64] = [],
        text: String? = nil,
        source: String? = nil,
        callID: String? = nil,
        toolName: String? = nil,
        arguments: String? = nil,
        output: String? = nil,
        ok: Bool? = nil,
        frontmostApp: String? = nil,
        durationMs: Double? = nil
    ) {
        self.id = id
        self.kind = kind
        self.created = created
        self.expiresAt = expiresAt
        self.revision = revision
        self.taskIDs = taskIDs
        self.text = text
        self.source = source
        self.callID = callID
        self.toolName = toolName
        self.arguments = arguments
        self.output = output
        self.ok = ok
        self.frontmostApp = frontmostApp
        self.durationMs = durationMs
    }
}

/// Binary attachment persisted in `history_blobs` (cascades on `history_items` delete).
public struct HistoryBlob: Equatable, Sendable, Identifiable {
    public var id: String
    public var itemID: String
    public var mediaType: String
    public var byteCount: Int
    public var data: Data

    public init(id: String, itemID: String, mediaType: String, byteCount: Int, data: Data) {
        self.id = id
        self.itemID = itemID
        self.mediaType = mediaType
        self.byteCount = byteCount
        self.data = data
    }
}

// MARK: - Singleton Metadata Records

public struct StoreState: Equatable, Sendable {
    public var singleton: Int
    public var revision: Int
    public var nextTaskID: Int64
    public var writerEpoch: String
    public var updatedAt: Double

    public init(singleton: Int = 1, revision: Int, nextTaskID: Int64, writerEpoch: String, updatedAt: Double) {
        self.singleton = singleton
        self.revision = revision
        self.nextTaskID = nextTaskID
        self.writerEpoch = writerEpoch
        self.updatedAt = updatedAt
    }
}

public struct HistorySessionRecord: Equatable, Sendable {
    public var singleton: Int
    public var number: Int
    public var id: String?
    public var confirmed: Bool
    public var activity: Double
    public var writerPID: Int?
    public var writerProcess: String?

    public init(
        singleton: Int = 1,
        number: Int,
        id: String?,
        confirmed: Bool,
        activity: Double,
        writerPID: Int?,
        writerProcess: String?
    ) {
        self.singleton = singleton
        self.number = number
        self.id = id
        self.confirmed = confirmed
        self.activity = activity
        self.writerPID = writerPID
        self.writerProcess = writerProcess
    }
}

// MARK: - Search Results

public struct ScoredTaskHit: Equatable, Sendable {
    public var task: TaskRecord
    public var score: Double

    public init(task: TaskRecord, score: Double) {
        self.task = task
        self.score = score
    }
}

public struct ScoredFileHit: Equatable, Sendable {
    public var file: MemoryFile
    public var score: Double

    public init(file: MemoryFile, score: Double) {
        self.file = file
        self.score = score
    }
}

public struct MemorySearchResult: Equatable, Sendable {
    public var query: String
    public var tasks: [ScoredTaskHit]
    public var files: [ScoredFileHit]

    public var isEmpty: Bool { tasks.isEmpty && files.isEmpty }
    public var totalCount: Int { tasks.count + files.count }

    public init(query: String, tasks: [ScoredTaskHit] = [], files: [ScoredFileHit] = []) {
        self.query = query
        self.tasks = tasks
        self.files = files
    }
}

// MARK: - Errors

public enum TaskStoreError: Error, LocalizedError, Equatable {
    case openFailed(path: String, message: String)
    case sqlError(code: Int32, message: String)
    case invalidInput(String)
    case notFound(String)
    case encodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let path, let message):
            return "Failed to open SQLite store at \(path): \(message)"
        case .sqlError(let code, let message):
            return "SQLite error (\(code)): \(message)"
        case .invalidInput(let msg):
            return "Invalid TaskStore input: \(msg)"
        case .notFound(let msg):
            return "TaskStore record not found: \(msg)"
        case .encodingFailed(let msg):
            return "TaskStore JSON encoding failed: \(msg)"
        }
    }
}
