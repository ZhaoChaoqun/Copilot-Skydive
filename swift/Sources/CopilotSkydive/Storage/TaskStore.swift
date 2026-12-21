import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Minimal zero-dependency native macOS SQLite3 task persistence store (`state` + `tasks` tables).
/// User notes, long-term memory, and preferences live in `VFSMemoryStore` (`notes.md`/`memory.md`/`preferences.md`).
///
/// Default location: `~/Library/Application Support/CopilotSkydive/primary.sqlite3`
/// Override via `SKYDIVE_DB_PATH` environment variable or `TaskStore(path:)`.
public final class TaskStore: @unchecked Sendable {
    public static let schemaVersion: Int32 = 5

    public static let shared: TaskStore = {
        do {
            return try TaskStore(config: .shared)
        } catch {
            return (try? TaskStore(inMemory: true)) ?? {
                fatalError("Unable to initialize fallback in-memory TaskStore: \(error)")
            }()
        }
    }()

    public let databasePath: String
    public let isInMemory: Bool

    private let lock = NSRecursiveLock()
    private var db: OpaquePointer?
    private let writerEpoch: String
    private var savepointDepth: Int = 0

    private let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return enc
    }()

    private let decoder = JSONDecoder()

    // MARK: - Paths & Initialization

    public static func defaultURL(config: EnvConfig = .shared) -> URL {
        if let custom = config.dbPath, !custom.isEmpty {
            let expanded = (custom as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded)
        }
        let fm = FileManager.default
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            return appSupport
                .appendingPathComponent("CopilotSkydive", isDirectory: true)
                .appendingPathComponent("primary.sqlite3")
        }
        return fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CopilotSkydive/primary.sqlite3")
    }

    public convenience init(config: EnvConfig = .shared) throws {
        try self.init(path: Self.defaultURL(config: config))
    }

    public init(path: URL) throws {
        self.databasePath = path.path
        self.isInMemory = false
        self.writerEpoch = UUID().uuidString
        let parent = path.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try openAndMigrate(path: path.path)
    }

    public init(inMemory: Bool) throws {
        precondition(inMemory, "Use init(path:) for file-backed stores")
        self.databasePath = ":memory:"
        self.isInMemory = true
        self.writerEpoch = UUID().uuidString
        try openAndMigrate(path: ":memory:")
    }

    deinit {
        close()
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if let conn = db {
            sqlite3_close_v2(conn)
            db = nil
        }
    }

    // MARK: - Schema & Pragmas

    private func openAndMigrate(path: String) throws {
        lock.lock()
        defer { lock.unlock() }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(path, &handle, flags, nil)
        guard rc == SQLITE_OK, let conn = handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed (\(rc))"
            if let handle { sqlite3_close_v2(handle) }
            throw TaskStoreError.openFailed(path: path, message: msg)
        }
        self.db = conn

        try exec("PRAGMA foreign_keys = ON;")
        try exec("PRAGMA busy_timeout = 5000;")
        if !isInMemory {
            try exec("PRAGMA journal_mode = WAL;")
            try exec("PRAGMA synchronous = NORMAL;")
        }
        try exec("PRAGMA user_version = \(Self.schemaVersion);")

        try createSchema()
        try seedSingletons(now: Date().timeIntervalSince1970)
    }

    // NOTE: Schema v5 only manages `state` and `tasks`. Earlier v4 databases may also contain
    // legacy `files` / `history` tables that are NOT auto-migrated into `VFSMemoryStore`.
    // Keep `createSchema()` strictly additive (`CREATE TABLE IF NOT EXISTS`) and never drop
    // legacy tables or delete existing user databases.
    private func createSchema() throws {
        let ddl = """
        CREATE TABLE IF NOT EXISTS state (
            singleton INTEGER PRIMARY KEY CHECK(singleton=1),
            revision INTEGER NOT NULL DEFAULT 0,
            last_update_id TEXT,
            last_digest BLOB,
            writer_epoch TEXT NOT NULL,
            next_task_id INTEGER NOT NULL DEFAULT 1,
            updated_at REAL NOT NULL DEFAULT 0
        );

        CREATE TABLE IF NOT EXISTS tasks (
            id INTEGER PRIMARY KEY CHECK(id>0),
            record TEXT NOT NULL,
            wire_bytes INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS task_wire_sizes ON tasks(wire_bytes);
        """
        try exec(ddl)
    }

    private func seedSingletons(now: Double) throws {
        try inTransaction {
            let stateStmt = try prepare(
                "INSERT OR IGNORE INTO state (singleton, revision, writer_epoch, next_task_id, updated_at) VALUES (1, 0, ?, 1, ?);"
            )
            defer { sqlite3_finalize(stateStmt) }
            bindText(stateStmt, 1, writerEpoch)
            sqlite3_bind_double(stateStmt, 2, now)
            try stepDone(stateStmt)

            let epochStmt = try prepare("UPDATE state SET writer_epoch = ? WHERE singleton = 1;")
            defer { sqlite3_finalize(epochStmt) }
            bindText(epochStmt, 1, writerEpoch)
            try stepDone(epochStmt)
        }
    }

    // MARK: - Introspection & Diagnostics

    public func journalMode() throws -> String {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("PRAGMA journal_mode;")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return "" }
        return columnText(stmt, 0).lowercased()
    }

    public func foreignKeysEnabled() throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("PRAGMA foreign_keys;")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return false }
        return sqlite3_column_int(stmt, 0) == 1
    }

    public func userVersion() throws -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("PRAGMA user_version;")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int(stmt, 0)
    }

    public func schemaTableNames() throws -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%';")
        defer { sqlite3_finalize(stmt) }
        var names = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            names.insert(columnText(stmt, 0))
        }
        return names
    }

    public func schemaIndexNames() throws -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("SELECT name FROM sqlite_master WHERE type = 'index' AND name NOT LIKE 'sqlite_%';")
        defer { sqlite3_finalize(stmt) }
        var names = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            names.insert(columnText(stmt, 0))
        }
        return names
    }

    public func storeState() throws -> StoreState {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("SELECT singleton, revision, next_task_id, writer_epoch, updated_at FROM state WHERE singleton = 1;")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw TaskStoreError.notFound("state singleton row missing")
        }
        return StoreState(
            singleton: Int(sqlite3_column_int(stmt, 0)),
            revision: Int(sqlite3_column_int64(stmt, 1)),
            nextTaskID: sqlite3_column_int64(stmt, 2),
            writerEpoch: columnText(stmt, 3),
            updatedAt: sqlite3_column_double(stmt, 4)
        )
    }

    // MARK: - Tasks CRUD & State Machine

    public static func deriveTitle(from request: String, maxChars: Int = 48) -> String {
        let collapsed = request
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return "未命名任务" }
        if collapsed.count <= maxChars {
            return collapsed
        }
        return String(collapsed.prefix(maxChars - 1)) + "…"
    }

    @discardableResult
    public func createTask(
        request: String,
        title: String? = nil,
        source: TaskSource = .text,
        state: TaskState = .active,
        reason: TaskReason? = nil,
        appsUsed: [String] = [],
        summary: String? = nil,
        hidden: Bool = false,
        originItemID: String? = nil,
        pendingInputPrompt: String? = nil,
        contextNotes: String? = nil,
        preemptedOrder: Int64? = nil,
        now: Double = Date().timeIntervalSince1970
    ) throws -> TaskRecord {
        try inTransaction {
            let taskID = try allocateNextTaskIDLocked(now: now)
            let resolvedTitle: String
            if let t = title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                resolvedTitle = t
            } else {
                resolvedTitle = Self.deriveTitle(from: request)
            }
            let dedupedApps = Self.dedupeApps(appsUsed)
            let resolvedReason = reason ?? (state == .waitingInput ? .awaitingUserContent : nil)
            let cleanedPending = Self.cleanOptionalText(pendingInputPrompt)
            let cleanedNotes = Self.cleanOptionalText(contextNotes)
            let record = TaskRecord(
                id: taskID,
                title: resolvedTitle,
                request: request,
                state: state,
                reason: resolvedReason,
                source: source,
                hidden: hidden,
                appsUsed: dedupedApps,
                summary: summary,
                originItemID: originItemID,
                pendingInputPrompt: state == .waitingInput ? cleanedPending : nil,
                contextNotes: cleanedNotes,
                preemptedOrder: state == .queued ? preemptedOrder : nil,
                created: now,
                activated: state == .active ? now : nil,
                deactivated: state.isTerminal ? now : nil,
                changed: now,
                lastAccessed: now
            )
            try saveTaskRecordLocked(record, isInsert: true, now: now)
            return record
        }
    }

    public func getTask(id: Int64, touchLastAccessed: Bool = false, now: Double = Date().timeIntervalSince1970) throws -> TaskRecord? {
        if touchLastAccessed {
            return try inTransaction {
                guard var task = try fetchTaskLocked(id: id) else { return nil }
                task.lastAccessed = now
                try saveTaskRecordLocked(task, isInsert: false, now: now)
                return task
            }
        }
        lock.lock()
        defer { lock.unlock() }
        return try fetchTaskLocked(id: id)
    }

    public func openTasks(includeHidden: Bool = false) throws -> [TaskRecord] {
        lock.lock()
        defer { lock.unlock() }
        return try fetchOpenTasksLocked(includeHidden: includeHidden)
    }

    public func tasks(inStates states: Set<TaskState>, includeHidden: Bool = false) throws -> [TaskRecord] {
        lock.lock()
        defer { lock.unlock() }
        let all = try fetchAllTasksLocked(includeHidden: includeHidden)
        return all.filter { states.contains($0.state) }
    }

    public func activeTask(includeHidden: Bool = false) throws -> TaskRecord? {
        lock.lock()
        defer { lock.unlock() }
        return try fetchActiveTaskLocked(includeHidden: includeHidden)
    }

    public func nextQueuedTask(includeHidden: Bool = false) throws -> TaskRecord? {
        lock.lock()
        defer { lock.unlock() }
        let queued = try fetchQueuedTasksOrderedLocked(includeHidden: includeHidden)
        return queued.first
    }

    @discardableResult
    public func enqueueTask(
        id: Int64,
        reason: TaskReason = .preempted,
        contextNotes: String? = nil,
        appendNotes: Bool = true,
        now: Double = Date().timeIntervalSince1970
    ) throws -> TaskRecord {
        try inTransaction {
            guard var task = try fetchTaskLocked(id: id) else {
                throw TaskStoreError.notFound("task \(id)")
            }
            guard !task.state.isTerminal else {
                throw TaskStoreError.invalidInput("Cannot enqueue terminal task #\(id) in state \(task.state.rawValue)")
            }
            task.state = .queued
            task.reason = reason
            task.deactivated = nil
            task.pendingInputPrompt = nil
            if reason == .preempted {
                task.preemptedOrder = try nextPreemptedOrderLocked()
            } else if task.preemptedOrder == nil {
                task.preemptedOrder = nil
            }
            if let cleaned = Self.cleanOptionalText(contextNotes) {
                task.contextNotes = Self.mergeNotes(existing: task.contextNotes, incoming: cleaned, append: appendNotes)
            }
            task.changed = now
            task.lastAccessed = max(task.lastAccessed, now)
            try saveTaskRecordLocked(task, isInsert: false, now: now)
            return task
        }
    }

    @discardableResult
    public func resumeNextQueuedTask(now: Double = Date().timeIntervalSince1970) throws -> TaskRecord? {
        try inTransaction {
            if try fetchActiveTaskLocked(includeHidden: false) != nil {
                return nil
            }
            guard var candidate = try fetchQueuedTasksOrderedLocked(includeHidden: false).first else {
                return nil
            }
            candidate.state = .active
            candidate.reason = .resumed
            candidate.preemptedOrder = nil
            candidate.pendingInputPrompt = nil
            candidate.deactivated = nil
            if candidate.activated == nil {
                candidate.activated = now
            }
            candidate.changed = now
            candidate.lastAccessed = max(candidate.lastAccessed, now)
            try saveTaskRecordLocked(candidate, isInsert: false, now: now)
            return candidate
        }
    }

    @discardableResult
    public func updateWaitingInputTask(
        id: Int64,
        description: String? = nil,
        pendingInputPrompt: String? = nil,
        contextNotes: String? = nil,
        activate: Bool = false,
        reason: TaskReason? = nil,
        now: Double = Date().timeIntervalSince1970
    ) throws -> TaskRecord {
        try inTransaction {
            guard var task = try fetchTaskLocked(id: id) else {
                throw TaskStoreError.notFound("task \(id)")
            }
            guard !task.state.isTerminal else {
                throw TaskStoreError.invalidInput("Cannot update terminal task #\(id)")
            }
            if let desc = Self.cleanOptionalText(description) {
                task.contextNotes = Self.mergeNotes(existing: task.contextNotes, incoming: desc, append: true)
                if activate, !task.request.contains(desc) {
                    task.request = task.request.isEmpty ? desc : "\(task.request) — \(desc)"
                }
            }
            if let notes = Self.cleanOptionalText(contextNotes) {
                task.contextNotes = Self.mergeNotes(existing: task.contextNotes, incoming: notes, append: true)
            }
            if activate {
                task.state = .active
                task.reason = reason ?? .resumed
                task.pendingInputPrompt = nil
                task.preemptedOrder = nil
                task.deactivated = nil
                if task.activated == nil {
                    task.activated = now
                }
            } else {
                task.state = .waitingInput
                task.reason = reason ?? task.reason ?? .awaitingUserContent
                if let prompt = Self.cleanOptionalText(pendingInputPrompt) {
                    task.pendingInputPrompt = prompt
                }
            }
            task.changed = now
            task.lastAccessed = max(task.lastAccessed, now)
            try saveTaskRecordLocked(task, isInsert: false, now: now)
            return task
        }
    }

    @discardableResult
    public func activateTask(id: Int64, now: Double = Date().timeIntervalSince1970) throws -> TaskRecord {
        try updateTask(id: id, state: .active, now: now)
    }

    @discardableResult
    public func completeTask(
        id: Int64,
        state: TaskState = .done,
        reason: TaskReason = .success,
        summary: String? = nil,
        now: Double = Date().timeIntervalSince1970
    ) throws -> TaskRecord {
        try updateTask(id: id, state: state, reason: reason, summary: summary, now: now)
    }

    @discardableResult
    public func recordAppUsed(taskID: Int64, appName: String, now: Double = Date().timeIntervalSince1970) throws -> TaskRecord {
        let cleaned = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != "Unknown" else {
            if let existing = try getTask(id: taskID) { return existing }
            throw TaskStoreError.notFound("task \(taskID)")
        }
        return try updateTask(id: taskID, addApp: cleaned, now: now)
    }

    @discardableResult
    public func touchTaskAccess(id: Int64, now: Double = Date().timeIntervalSince1970) throws -> TaskRecord {
        try inTransaction {
            guard var task = try fetchTaskLocked(id: id) else {
                throw TaskStoreError.notFound("task \(id)")
            }
            task.lastAccessed = now
            try saveTaskRecordLocked(task, isInsert: false, now: now)
            return task
        }
    }

    @discardableResult
    public func updateTask(
        id: Int64,
        title: String? = nil,
        request: String? = nil,
        state: TaskState? = nil,
        reason: TaskReason? = nil,
        summary: String? = nil,
        addApp: String? = nil,
        originItemID: String? = nil,
        hidden: Bool? = nil,
        pendingInputPrompt: String? = nil,
        clearPendingInputPrompt: Bool = false,
        contextNotes: String? = nil,
        appendContextNotes: Bool = false,
        preemptedOrder: Int64? = nil,
        clearPreemptedOrder: Bool = false,
        clearReason: Bool = false,
        now: Double = Date().timeIntervalSince1970
    ) throws -> TaskRecord {
        try inTransaction {
            guard var task = try fetchTaskLocked(id: id) else {
                throw TaskStoreError.notFound("task \(id)")
            }
            if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                task.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let request {
                task.request = request
            }
            if let state {
                task.state = state
                if state == .active {
                    if task.activated == nil {
                        task.activated = now
                    }
                    task.deactivated = nil
                    task.preemptedOrder = nil
                    if pendingInputPrompt == nil {
                        task.pendingInputPrompt = nil
                    }
                } else if state == .waitingInput {
                    task.deactivated = nil
                    task.preemptedOrder = nil
                    if reason == nil && task.reason == nil {
                        task.reason = .awaitingUserContent
                    }
                } else if state == .queued {
                    task.deactivated = nil
                    task.pendingInputPrompt = nil
                } else if state.isTerminal {
                    task.deactivated = now
                    task.pendingInputPrompt = nil
                    task.preemptedOrder = nil
                }
            }
            if clearReason {
                task.reason = nil
            } else if let reason {
                task.reason = reason
            }
            if let summary {
                task.summary = summary
            }
            if let addApp {
                let cleaned = addApp.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty && cleaned != "Unknown" &&
                    !task.appsUsed.contains(where: { $0.caseInsensitiveCompare(cleaned) == .orderedSame }) {
                    task.appsUsed.append(cleaned)
                }
            }
            if let originItemID {
                task.originItemID = originItemID
            }
            if let hidden {
                task.hidden = hidden
            }
            if clearPendingInputPrompt {
                task.pendingInputPrompt = nil
            } else if let cleanedPrompt = Self.cleanOptionalText(pendingInputPrompt) {
                task.pendingInputPrompt = cleanedPrompt
            }
            if let cleanedNotes = Self.cleanOptionalText(contextNotes) {
                task.contextNotes = Self.mergeNotes(existing: task.contextNotes, incoming: cleanedNotes, append: appendContextNotes)
            }
            if clearPreemptedOrder {
                task.preemptedOrder = nil
            } else if let order = preemptedOrder {
                task.preemptedOrder = order
            } else if task.state == .queued && task.reason == .preempted && task.preemptedOrder == nil {
                task.preemptedOrder = try nextPreemptedOrderLocked()
            }
            task.changed = now
            task.lastAccessed = max(task.lastAccessed, now)
            try saveTaskRecordLocked(task, isInsert: false, now: now)
            return task
        }
    }

    public func deleteTask(id: Int64, now: Double = Date().timeIntervalSince1970) throws {
        try inTransaction {
            let stmt = try prepare("DELETE FROM tasks WHERE id = ?;")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, id)
            try stepDone(stmt)
            try bumpRevisionLocked(now: now)
        }
    }

    public func recentTasks(limit: Int = 80, includeHidden: Bool = false) throws -> [TaskRecord] {
        lock.lock()
        defer { lock.unlock() }
        let all = try fetchAllTasksLocked(includeHidden: includeHidden)
        let sorted = all.sorted { lhs, rhs in
            if lhs.created != rhs.created { return lhs.created > rhs.created }
            return lhs.id > rhs.id
        }
        return Array(sorted.prefix(max(0, limit)))
    }

    // MARK: - Internal Task Queries

    private func fetchTaskLocked(id: Int64) throws -> TaskRecord? {
        let stmt = try prepare("SELECT record FROM tasks WHERE id = ?;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return try decodeJSON(TaskRecord.self, from: columnText(stmt, 0))
    }

    private func fetchAllTasksLocked(includeHidden: Bool) throws -> [TaskRecord] {
        let stmt = try prepare("SELECT record FROM tasks ORDER BY id DESC;")
        defer { sqlite3_finalize(stmt) }
        var tasks: [TaskRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let task = try? decodeJSON(TaskRecord.self, from: columnText(stmt, 0)) {
                if includeHidden || !task.hidden {
                    tasks.append(task)
                }
            }
        }
        return tasks
    }

    private func fetchActiveTaskLocked(includeHidden: Bool) throws -> TaskRecord? {
        let all = try fetchAllTasksLocked(includeHidden: includeHidden)
        return all
            .filter { $0.state == .active }
            .sorted { lhs, rhs in
                if lhs.changed != rhs.changed { return lhs.changed > rhs.changed }
                return lhs.id > rhs.id
            }
            .first
    }

    private func fetchQueuedTasksOrderedLocked(includeHidden: Bool) throws -> [TaskRecord] {
        let all = try fetchAllTasksLocked(includeHidden: includeHidden)
        let queued = all.filter { $0.state == .queued }
        return queued.sorted { lhs, rhs in
            switch (lhs.preemptedOrder, rhs.preemptedOrder) {
            case let (l?, r?):
                if l != r { return l > r }
                if lhs.changed != rhs.changed { return lhs.changed > rhs.changed }
                return lhs.id > rhs.id
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            case (.none, .none):
                if lhs.created != rhs.created { return lhs.created < rhs.created }
                return lhs.id < rhs.id
            }
        }
    }

    private func fetchOpenTasksLocked(includeHidden: Bool) throws -> [TaskRecord] {
        let all = try fetchAllTasksLocked(includeHidden: includeHidden)
        let actives = all
            .filter { $0.state == .active }
            .sorted { lhs, rhs in
                if lhs.changed != rhs.changed { return lhs.changed > rhs.changed }
                return lhs.id > rhs.id
            }
        let waiting = all
            .filter { $0.state == .waitingInput }
            .sorted { lhs, rhs in
                if lhs.changed != rhs.changed { return lhs.changed > rhs.changed }
                return lhs.id > rhs.id
            }
        let queued = try fetchQueuedTasksOrderedLocked(includeHidden: includeHidden)
        return actives + waiting + queued
    }

    private func nextPreemptedOrderLocked() throws -> Int64 {
        let revStmt = try prepare("SELECT revision FROM state WHERE singleton = 1;")
        defer { sqlite3_finalize(revStmt) }
        var currentRevision: Int64 = 0
        if sqlite3_step(revStmt) == SQLITE_ROW {
            currentRevision = sqlite3_column_int64(revStmt, 0)
        }
        let existingMax = try fetchAllTasksLocked(includeHidden: true)
            .compactMap(\.preemptedOrder)
            .max() ?? 0
        return max(currentRevision + 1, existingMax + 1)
    }

    private func saveTaskRecordLocked(_ record: TaskRecord, isInsert: Bool, now: Double) throws {
        let jsonStr = try encodeJSON(record)
        let wireBytes = jsonStr.utf8.count
        let sql = isInsert
            ? "INSERT INTO tasks (id, record, wire_bytes) VALUES (?, ?, ?);"
            : "UPDATE tasks SET record = ?, wire_bytes = ? WHERE id = ?;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        if isInsert {
            sqlite3_bind_int64(stmt, 1, record.id)
            bindText(stmt, 2, jsonStr)
            sqlite3_bind_int64(stmt, 3, Int64(wireBytes))
        } else {
            bindText(stmt, 1, jsonStr)
            sqlite3_bind_int64(stmt, 2, Int64(wireBytes))
            sqlite3_bind_int64(stmt, 3, record.id)
        }
        try stepDone(stmt)
        try bumpRevisionLocked(now: now)
    }

    private func allocateNextTaskIDLocked(now: Double) throws -> Int64 {
        let readStmt = try prepare("SELECT next_task_id FROM state WHERE singleton = 1;")
        defer { sqlite3_finalize(readStmt) }
        guard sqlite3_step(readStmt) == SQLITE_ROW else {
            throw TaskStoreError.notFound("state singleton row missing")
        }
        let nextID = sqlite3_column_int64(readStmt, 0)
        let updateStmt = try prepare("UPDATE state SET next_task_id = ?, updated_at = ? WHERE singleton = 1;")
        defer { sqlite3_finalize(updateStmt) }
        sqlite3_bind_int64(updateStmt, 1, nextID + 1)
        sqlite3_bind_double(updateStmt, 2, now)
        try stepDone(updateStmt)
        return nextID
    }

    private static func dedupeApps(_ apps: [String]) -> [String] {
        var result: [String] = []
        for app in apps {
            let cleaned = app.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, cleaned != "Unknown" else { continue }
            if !result.contains(where: { $0.caseInsensitiveCompare(cleaned) == .orderedSame }) {
                result.append(cleaned)
            }
        }
        return result
    }

    private static func cleanOptionalText(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func mergeNotes(existing: String?, incoming: String, append: Bool) -> String {
        guard append, let existing = cleanOptionalText(existing) else {
            return incoming
        }
        if existing.contains(incoming) {
            return existing
        }
        return "\(existing)\n\(incoming)"
    }

    // MARK: - Low-level SQLite Helpers

    private func bumpRevisionLocked(now: Double) throws {
        let stmt = try prepare("UPDATE state SET revision = revision + 1, updated_at = ? WHERE singleton = 1;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, now)
        try stepDone(stmt)
    }

    private func inTransaction<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        let nested = sqlite3_get_autocommit(db) == 0
        var savepointName: String? = nil
        if nested {
            savepointDepth += 1
            let name = "sp_nested_\(savepointDepth)"
            savepointName = name
            try exec("SAVEPOINT \(name);")
        } else {
            try exec("BEGIN IMMEDIATE;")
        }
        defer {
            if nested {
                savepointDepth = max(0, savepointDepth - 1)
            }
        }
        do {
            let value = try body()
            if let name = savepointName {
                try exec("RELEASE SAVEPOINT \(name);")
            } else {
                try exec("COMMIT;")
            }
            return value
        } catch {
            if let name = savepointName {
                try? exec("ROLLBACK TO SAVEPOINT \(name);")
                try? exec("RELEASE SAVEPOINT \(name);")
            } else {
                try? exec("ROLLBACK;")
            }
            throw error
        }
    }

    private func exec(_ sql: String) throws {
        guard let conn = db else {
            throw TaskStoreError.sqlError(code: SQLITE_MISUSE, message: "Database is closed")
        }
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(conn, sql, nil, nil, &errPtr)
        if rc != SQLITE_OK {
            let msg = errPtr.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(conn))
            if let errPtr { sqlite3_free(errPtr) }
            throw TaskStoreError.sqlError(code: rc, message: msg)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        guard let conn = db else {
            throw TaskStoreError.sqlError(code: SQLITE_MISUSE, message: "Database is closed")
        }
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(conn, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let prepared = stmt else {
            throw TaskStoreError.sqlError(code: rc, message: String(cString: sqlite3_errmsg(conn)))
        }
        return prepared
    }

    private func stepDone(_ stmt: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_step failed"
            throw TaskStoreError.sqlError(code: rc, message: msg)
        }
    }

    private func bindText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String) {
        _ = value.withCString { cstr in
            sqlite3_bind_text(stmt, idx, cstr, -1, sqliteTransient)
        }
    }

    private func columnText(_ stmt: OpaquePointer, _ idx: Int32) -> String {
        guard let cstr = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: cstr)
    }

    private func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        let data = try encoder.encode(value)
        guard let str = String(data: data, encoding: .utf8) else {
            throw TaskStoreError.encodingFailed("UTF-8 conversion failed")
        }
        return str
    }

    private func decodeJSON<T: Decodable>(_ type: T.Type, from json: String) throws -> T {
        guard let data = json.data(using: .utf8) else {
            throw TaskStoreError.encodingFailed("Invalid UTF-8 JSON")
        }
        return try decoder.decode(type, from: data)
    }
}
