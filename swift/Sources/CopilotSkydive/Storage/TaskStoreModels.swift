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

// MARK: - Singleton Metadata Record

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
