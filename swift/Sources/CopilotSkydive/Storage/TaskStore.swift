import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Zero-dependency native macOS SQLite3 local task & memory database aligned with
/// ChatGPT Skydive's `primary.sqlite3` schema, storing searchable plaintext JSON records
/// in WAL mode.
///
/// Default location: `~/Library/Application Support/CopilotSkydive/primary.sqlite3`
/// Override via `SKYDIVE_DB_PATH` environment variable or `TaskStore(path:)`.
public final class TaskStore: @unchecked Sendable {
    public static let schemaVersion: Int32 = 4
    public static let maxBlobBytes = 8_388_608 // 8 MiB (matches native CHECK constraint)

    public static let shared: TaskStore = {
        do {
            return try TaskStore(config: .shared)
        } catch {
            // Fall back to in-memory database rather than crashing app startup if disk is unwritable.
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
    private var activeSessionNumber: Int?
    private var sessionItemSequence: Int = 0
    private var lastPurgeAt: Double = 0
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

        CREATE TABLE IF NOT EXISTS files (
            id TEXT PRIMARY KEY NOT NULL CHECK(length(id)>0),
            owner_task_id INTEGER REFERENCES tasks(id) ON DELETE CASCADE,
            revision INTEGER NOT NULL DEFAULT 1 CHECK(revision>=1),
            title TEXT NOT NULL DEFAULT '',
            content TEXT NOT NULL CHECK(length(content)>0),
            wire_bytes INTEGER NOT NULL DEFAULT 0,
            created REAL NOT NULL DEFAULT 0,
            updated REAL NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS file_wire_sizes ON files(wire_bytes);
        CREATE INDEX IF NOT EXISTS archive_file_sizes ON files(owner_task_id, wire_bytes);

        CREATE TABLE IF NOT EXISTS file_task_refs (
            file_id TEXT NOT NULL REFERENCES files(id) ON DELETE CASCADE,
            task_id INTEGER NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
            PRIMARY KEY(file_id, task_id)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS file_task_refs_by_task ON file_task_refs(task_id);

        CREATE TABLE IF NOT EXISTS history_session (
            singleton INTEGER PRIMARY KEY CHECK(singleton=1),
            number INTEGER NOT NULL DEFAULT 0,
            id TEXT,
            confirmed INTEGER NOT NULL DEFAULT 0,
            activity REAL NOT NULL DEFAULT 0,
            writer_pid INTEGER,
            writer_process TEXT
        );

        CREATE TABLE IF NOT EXISTS history_items (
            id TEXT PRIMARY KEY NOT NULL,
            kind TEXT NOT NULL,
            created REAL NOT NULL,
            expires_at REAL NOT NULL,
            revision INTEGER NOT NULL,
            record TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS history_by_created ON history_items(created DESC, id DESC);
        CREATE INDEX IF NOT EXISTS history_retention ON history_items(kind, expires_at, created, id);
        CREATE INDEX IF NOT EXISTS archive_history_order ON history_items(created DESC, id ASC);

        CREATE TABLE IF NOT EXISTS file_item_refs (
            file_id TEXT NOT NULL REFERENCES files(id) ON DELETE CASCADE,
            item_id TEXT NOT NULL REFERENCES history_items(id) ON DELETE CASCADE,
            PRIMARY KEY(file_id, item_id)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS file_item_refs_by_item ON file_item_refs(item_id);

        CREATE TABLE IF NOT EXISTS history_blobs (
            id TEXT PRIMARY KEY NOT NULL,
            item_id TEXT NOT NULL REFERENCES history_items(id) ON DELETE CASCADE,
            media_type TEXT NOT NULL,
            byte_count INTEGER NOT NULL CHECK(byte_count BETWEEN 1 AND \(Self.maxBlobBytes)),
            data BLOB NOT NULL CHECK(length(data)=byte_count)
        );
        CREATE INDEX IF NOT EXISTS blobs_by_item ON history_blobs(item_id);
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

            // Update writer_epoch for the active writer instance while preserving revision & next_task_id.
            let epochStmt = try prepare("UPDATE state SET writer_epoch = ? WHERE singleton = 1;")
            defer { sqlite3_finalize(epochStmt) }
            bindText(epochStmt, 1, writerEpoch)
            try stepDone(epochStmt)

            let sessStmt = try prepare(
                "INSERT OR IGNORE INTO history_session (singleton, number, id, confirmed, activity, writer_pid, writer_process) VALUES (1, 0, NULL, 0, 0, NULL, NULL);"
            )
            defer { sqlite3_finalize(sessStmt) }
            try stepDone(sessStmt)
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

    // MARK: - History Session Lifecycle

    @discardableResult
    public func beginSession(
        writerPID: Int = Int(getpid()),
        writerProcess: String = UUID().uuidString,
        now: Double = Date().timeIntervalSince1970
    ) throws -> HistorySessionRecord {
        try inTransaction {
            let cur = try currentSessionLocked()
            let nextNum = cur.number + 1
            let sessionID = "session\(nextNum)-\(UUID().uuidString.prefix(8).lowercased())"

            let stmt = try prepare(
                """
                UPDATE history_session
                SET number = ?, id = ?, confirmed = 1, activity = ?, writer_pid = ?, writer_process = ?
                WHERE singleton = 1;
                """
            )
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(nextNum))
            bindText(stmt, 2, sessionID)
            sqlite3_bind_double(stmt, 3, now)
            sqlite3_bind_int64(stmt, 4, Int64(writerPID))
            bindText(stmt, 5, writerProcess)
            try stepDone(stmt)

            self.activeSessionNumber = nextNum
            self.sessionItemSequence = 0
            try bumpRevisionLocked(now: now)

            return HistorySessionRecord(
                singleton: 1,
                number: nextNum,
                id: sessionID,
                confirmed: true,
                activity: now,
                writerPID: writerPID,
                writerProcess: writerProcess
            )
        }
    }

    public func currentSession() throws -> HistorySessionRecord {
        lock.lock()
        defer { lock.unlock() }
        return try currentSessionLocked()
    }

    public func touchSessionActivity(now: Double = Date().timeIntervalSince1970) throws {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("UPDATE history_session SET activity = ? WHERE singleton = 1;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, now)
        try stepDone(stmt)
    }

    private func currentSessionLocked() throws -> HistorySessionRecord {
        let stmt = try prepare("SELECT singleton, number, id, confirmed, activity, writer_pid, writer_process FROM history_session WHERE singleton = 1;")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw TaskStoreError.notFound("history_session singleton row missing")
        }
        return HistorySessionRecord(
            singleton: Int(sqlite3_column_int(stmt, 0)),
            number: Int(sqlite3_column_int64(stmt, 1)),
            id: columnOptionalText(stmt, 2),
            confirmed: sqlite3_column_int(stmt, 3) != 0,
            activity: sqlite3_column_double(stmt, 4),
            writerPID: columnOptionalInt64(stmt, 5).map(Int.init),
            writerProcess: columnOptionalText(stmt, 6)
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

    /// Queries all non-terminal tasks (`active`, `waiting_input`, `queued`), ordered with
    /// active first, then waiting_input (newest changed first), then queued (resume priority order).
    public func openTasks(includeHidden: Bool = false) throws -> [TaskRecord] {
        lock.lock()
        defer { lock.unlock() }
        return try fetchOpenTasksLocked(includeHidden: includeHidden)
    }

    /// Queries tasks matching any state in `states`.
    public func tasks(inStates states: Set<TaskState>, includeHidden: Bool = false) throws -> [TaskRecord] {
        lock.lock()
        defer { lock.unlock() }
        let all = try fetchAllTasksLocked(includeHidden: includeHidden)
        return all.filter { states.contains($0.state) }
    }

    /// Returns the currently active task, if any (most recently changed/highest id if multiple exist).
    public func activeTask(includeHidden: Bool = false) throws -> TaskRecord? {
        lock.lock()
        defer { lock.unlock() }
        return try fetchActiveTaskLocked(includeHidden: includeHidden)
    }

    /// Peeks the next `.queued` task that would be resumed (preempted LIFO stack first, then regular FIFO).
    public func nextQueuedTask(includeHidden: Bool = false) throws -> TaskRecord? {
        lock.lock()
        defer { lock.unlock() }
        let queued = try fetchQueuedTasksOrderedLocked(includeHidden: includeHidden)
        return queued.first
    }

    /// Demotes a non-terminal task (typically `.active`) into `.queued`, preserving context notes and
    /// assigning a monotonic preemption order when `reason == .preempted` so nested preemptions resume LIFO.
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

    /// Atomically promotes the highest-priority `.queued` task to `.active` (with `reason = .resumed`)
    /// if no `.active` task is currently running. Preempted tasks resume in LIFO order before FIFO backlog tasks.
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

    /// Updates supplemental details / pending input prompt / context notes on a `waiting_input` (or open) task,
    /// optionally transitioning it straight into `.active` once missing user content has been supplied.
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

    private func taskExistsLocked(id: Int64) throws -> Bool {
        let stmt = try prepare("SELECT 1 FROM tasks WHERE id = ? LIMIT 1;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    private func fetchTaskLocked(id: Int64) throws -> TaskRecord? {
        let stmt = try prepare("SELECT record FROM tasks WHERE id = ?;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let jsonStr = columnText(stmt, 0)
        return try decodeJSON(TaskRecord.self, from: jsonStr)
    }

    private func fetchAllTasksLocked(includeHidden: Bool) throws -> [TaskRecord] {
        let stmt = try prepare("SELECT record FROM tasks ORDER BY id DESC;")
        defer { sqlite3_finalize(stmt) }
        var tasks: [TaskRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let jsonStr = columnText(stmt, 0)
            if let task = try? decodeJSON(TaskRecord.self, from: jsonStr) {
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

    /// Orders `.queued` tasks by resume priority:
    /// 1. Preempted tasks (`preemptedOrder != nil`) in LIFO order (`preemptedOrder DESC`, then `changed DESC`, `id DESC`)
    /// 2. Regular queued tasks (`preemptedOrder == nil`) in FIFO order (`created ASC`, then `id ASC`)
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

    // MARK: - Files & References (`files`, `file_task_refs`, `file_item_refs`)

    /// Creates or updates a plaintext memory file. If `id` matches an existing file, or if `id` is omitted
    /// and a file with the same trimmed title (case-insensitive) already exists, updates it and bumps `revision`.
    @discardableResult
    public func saveFile(
        id: String? = nil,
        title: String,
        content: String,
        ownerTaskID: Int64? = nil,
        linkedTaskIDs: [Int64] = [],
        linkedItemIDs: [String] = [],
        now: Double = Date().timeIntervalSince1970
    ) throws -> MemoryFile {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedContent.isEmpty else {
            throw TaskStoreError.invalidInput("File content must not be empty")
        }

        return try inTransaction {
            var resolvedOwner: Int64? = nil
            if let candidate = ownerTaskID, try taskExistsLocked(id: candidate) {
                resolvedOwner = candidate
            }

            let existing: MemoryFile?
            if let explicitID = id, !explicitID.isEmpty {
                existing = try fetchFileLocked(id: explicitID)
            } else if !trimmedTitle.isEmpty {
                existing = try fetchFileByTitleLocked(trimmedTitle)
            } else {
                existing = nil
            }

            let wireBytes = trimmedTitle.utf8.count + trimmedContent.utf8.count
            let file: MemoryFile

            if let prev = existing {
                let finalOwner = resolvedOwner ?? prev.ownerTaskID
                let nextRev = prev.revision + 1
                let stmt = try prepare(
                    """
                    UPDATE files
                    SET owner_task_id = ?, revision = ?, title = ?, content = ?, wire_bytes = ?, updated = ?
                    WHERE id = ?;
                    """
                )
                defer { sqlite3_finalize(stmt) }
                bindNullableInt64(stmt, 1, finalOwner)
                sqlite3_bind_int64(stmt, 2, Int64(nextRev))
                bindText(stmt, 3, trimmedTitle.isEmpty ? prev.title : trimmedTitle)
                bindText(stmt, 4, trimmedContent)
                sqlite3_bind_int64(stmt, 5, Int64(wireBytes))
                sqlite3_bind_double(stmt, 6, now)
                bindText(stmt, 7, prev.id)
                try stepDone(stmt)

                file = MemoryFile(
                    id: prev.id,
                    ownerTaskID: finalOwner,
                    revision: nextRev,
                    title: trimmedTitle.isEmpty ? prev.title : trimmedTitle,
                    content: trimmedContent,
                    wireBytes: wireBytes,
                    created: prev.created,
                    updated: now
                )
            } else {
                let fileID = (id?.isEmpty == false ? id! : UUID().uuidString.lowercased())
                let stmt = try prepare(
                    """
                    INSERT INTO files (id, owner_task_id, revision, title, content, wire_bytes, created, updated)
                    VALUES (?, ?, 1, ?, ?, ?, ?, ?);
                    """
                )
                defer { sqlite3_finalize(stmt) }
                bindText(stmt, 1, fileID)
                bindNullableInt64(stmt, 2, resolvedOwner)
                bindText(stmt, 3, trimmedTitle)
                bindText(stmt, 4, trimmedContent)
                sqlite3_bind_int64(stmt, 5, Int64(wireBytes))
                sqlite3_bind_double(stmt, 6, now)
                sqlite3_bind_double(stmt, 7, now)
                try stepDone(stmt)

                file = MemoryFile(
                    id: fileID,
                    ownerTaskID: resolvedOwner,
                    revision: 1,
                    title: trimmedTitle,
                    content: trimmedContent,
                    wireBytes: wireBytes,
                    created: now,
                    updated: now
                )
            }

            var taskRefs = Set(linkedTaskIDs)
            if let owner = file.ownerTaskID {
                taskRefs.insert(owner)
            }
            for tid in taskRefs where try taskExistsLocked(id: tid) {
                try linkFileToTaskLocked(fileID: file.id, taskID: tid)
            }
            for itemID in Set(linkedItemIDs) where try historyItemExistsLocked(id: itemID) {
                try linkFileToItemLocked(fileID: file.id, itemID: itemID)
            }

            try bumpRevisionLocked(now: now)
            return file
        }
    }

    public func getFile(id: String) throws -> MemoryFile? {
        lock.lock()
        defer { lock.unlock() }
        return try fetchFileLocked(id: id)
    }

    public func listFiles(ownerTaskID: Int64? = nil, limit: Int = 100) throws -> [MemoryFile] {
        lock.lock()
        defer { lock.unlock() }
        let sql: String
        if ownerTaskID != nil {
            sql = "SELECT id, owner_task_id, revision, title, content, wire_bytes, created, updated FROM files WHERE owner_task_id = ? ORDER BY updated DESC, id DESC LIMIT ?;"
        } else {
            sql = "SELECT id, owner_task_id, revision, title, content, wire_bytes, created, updated FROM files ORDER BY updated DESC, id DESC LIMIT ?;"
        }
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        if let ownerTaskID {
            sqlite3_bind_int64(stmt, 1, ownerTaskID)
            sqlite3_bind_int64(stmt, 2, Int64(max(0, limit)))
        } else {
            sqlite3_bind_int64(stmt, 1, Int64(max(0, limit)))
        }
        var results: [MemoryFile] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            results.append(readFileRow(stmt))
        }
        return results
    }

    public func linkFile(_ fileID: String, toTask taskID: Int64) throws {
        try inTransaction {
            try linkFileToTaskLocked(fileID: fileID, taskID: taskID)
        }
    }

    public func linkFile(_ fileID: String, toItem itemID: String) throws {
        try inTransaction {
            try linkFileToItemLocked(fileID: fileID, itemID: itemID)
        }
    }

    public func fileIDsLinkedToTask(_ taskID: Int64) throws -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("SELECT file_id FROM file_task_refs WHERE task_id = ? ORDER BY file_id;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, taskID)
        var ids: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            ids.append(columnText(stmt, 0))
        }
        return ids
    }

    public func fileIDsLinkedToItem(_ itemID: String) throws -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("SELECT file_id FROM file_item_refs WHERE item_id = ? ORDER BY file_id;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, itemID)
        var ids: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            ids.append(columnText(stmt, 0))
        }
        return ids
    }

    public func deleteFile(id: String, now: Double = Date().timeIntervalSince1970) throws {
        try inTransaction {
            let stmt = try prepare("DELETE FROM files WHERE id = ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, id)
            try stepDone(stmt)
            try bumpRevisionLocked(now: now)
        }
    }

    private func fetchFileLocked(id: String) throws -> MemoryFile? {
        let stmt = try prepare("SELECT id, owner_task_id, revision, title, content, wire_bytes, created, updated FROM files WHERE id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return readFileRow(stmt)
    }

    private func fetchFileByTitleLocked(_ title: String) throws -> MemoryFile? {
        let stmt = try prepare(
            "SELECT id, owner_task_id, revision, title, content, wire_bytes, created, updated FROM files WHERE lower(trim(title)) = lower(trim(?)) ORDER BY updated DESC LIMIT 1;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, title)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return readFileRow(stmt)
    }

    private func readFileRow(_ stmt: OpaquePointer) -> MemoryFile {
        MemoryFile(
            id: columnText(stmt, 0),
            ownerTaskID: columnOptionalInt64(stmt, 1),
            revision: Int(sqlite3_column_int64(stmt, 2)),
            title: columnText(stmt, 3),
            content: columnText(stmt, 4),
            wireBytes: Int(sqlite3_column_int64(stmt, 5)),
            created: sqlite3_column_double(stmt, 6),
            updated: sqlite3_column_double(stmt, 7)
        )
    }

    private func linkFileToTaskLocked(fileID: String, taskID: Int64) throws {
        let stmt = try prepare("INSERT OR IGNORE INTO file_task_refs (file_id, task_id) VALUES (?, ?);")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, fileID)
        sqlite3_bind_int64(stmt, 2, taskID)
        try stepDone(stmt)
    }

    private func linkFileToItemLocked(fileID: String, itemID: String) throws {
        let stmt = try prepare("INSERT OR IGNORE INTO file_item_refs (file_id, item_id) VALUES (?, ?);")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, fileID)
        bindText(stmt, 2, itemID)
        try stepDone(stmt)
    }

    // MARK: - History Items & Blobs (`history_items`, `history_blobs`)

    @discardableResult
    public func appendHistoryItem(
        kind: HistoryItemKind,
        taskIDs: [Int64] = [],
        text: String? = nil,
        source: String? = nil,
        callID: String? = nil,
        toolName: String? = nil,
        arguments: String? = nil,
        output: String? = nil,
        ok: Bool? = nil,
        frontmostApp: String? = nil,
        durationMs: Double? = nil,
        ttl: TimeInterval? = nil,
        now: Double = Date().timeIntervalSince1970
    ) throws -> HistoryItemRecord {
        try inTransaction {
            let sessNum: Int
            if let active = self.activeSessionNumber {
                sessNum = active
            } else {
                let started = try beginSession(now: now)
                sessNum = started.number
            }

            self.sessionItemSequence += 1
            let itemID = String(format: "session%d/window0/item%06d", sessNum, self.sessionItemSequence)
            let expiresAt = now + (ttl ?? kind.defaultTTL)
            let record = HistoryItemRecord(
                id: itemID,
                kind: kind,
                created: now,
                expiresAt: expiresAt,
                revision: 1,
                taskIDs: taskIDs,
                text: text,
                source: source,
                callID: callID,
                toolName: toolName,
                arguments: arguments,
                output: output,
                ok: ok,
                frontmostApp: frontmostApp,
                durationMs: durationMs
            )

            let jsonStr = try encodeJSON(record)
            let stmt = try prepare(
                """
                INSERT INTO history_items (id, kind, created, expires_at, revision, record)
                VALUES (?, ?, ?, ?, ?, ?);
                """
            )
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, record.id)
            bindText(stmt, 2, record.kind.rawValue)
            sqlite3_bind_double(stmt, 3, record.created)
            sqlite3_bind_double(stmt, 4, record.expiresAt)
            sqlite3_bind_int64(stmt, 5, Int64(record.revision))
            bindText(stmt, 6, jsonStr)
            try stepDone(stmt)

            let actStmt = try prepare("UPDATE history_session SET activity = ? WHERE singleton = 1;")
            defer { sqlite3_finalize(actStmt) }
            sqlite3_bind_double(actStmt, 1, now)
            try stepDone(actStmt)

            try bumpRevisionLocked(now: now)
            return record
        }
    }

    public func getHistoryItem(id: String) throws -> HistoryItemRecord? {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("SELECT record FROM history_items WHERE id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return try decodeJSON(HistoryItemRecord.self, from: columnText(stmt, 0))
    }

    public func recentHistoryItems(kind: HistoryItemKind? = nil, limit: Int = 100) throws -> [HistoryItemRecord] {
        lock.lock()
        defer { lock.unlock() }
        let sql: String
        if kind != nil {
            sql = "SELECT record FROM history_items WHERE kind = ? ORDER BY created DESC, id DESC LIMIT ?;"
        } else {
            sql = "SELECT record FROM history_items ORDER BY created DESC, id DESC LIMIT ?;"
        }
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        if let kind {
            bindText(stmt, 1, kind.rawValue)
            sqlite3_bind_int64(stmt, 2, Int64(max(0, limit)))
        } else {
            sqlite3_bind_int64(stmt, 1, Int64(max(0, limit)))
        }
        var items: [HistoryItemRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let rec = try? decodeJSON(HistoryItemRecord.self, from: columnText(stmt, 0)) {
                items.append(rec)
            }
        }
        return items
    }

    /// Removes all `history_items` whose `expires_at <= now` (cascading to `history_blobs` and `file_item_refs`).
    @discardableResult
    public func purgeExpiredHistory(now: Double = Date().timeIntervalSince1970) throws -> Int {
        try inTransaction {
            let stmt = try prepare("DELETE FROM history_items WHERE expires_at <= ?;")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, now)
            try stepDone(stmt)
            let removed = Int(sqlite3_changes(db))
            self.lastPurgeAt = now
            if removed > 0 {
                try bumpRevisionLocked(now: now)
            }
            return removed
        }
    }

    public func purgeExpiredHistoryIfNeeded(minInterval: TimeInterval = 3600, now: Double = Date().timeIntervalSince1970) throws -> Int {
        lock.lock()
        let shouldPurge = (now - lastPurgeAt) >= minInterval
        lock.unlock()
        guard shouldPurge else { return 0 }
        return try purgeExpiredHistory(now: now)
    }

    @discardableResult
    public func saveHistoryBlob(
        id: String = UUID().uuidString.lowercased(),
        itemID: String,
        mediaType: String,
        data: Data
    ) throws -> HistoryBlob {
        guard !data.isEmpty, data.count <= Self.maxBlobBytes else {
            throw TaskStoreError.invalidInput("Blob size \(data.count) out of allowed range 1...\(Self.maxBlobBytes)")
        }
        return try inTransaction {
            let stmt = try prepare(
                """
                INSERT OR REPLACE INTO history_blobs (id, item_id, media_type, byte_count, data)
                VALUES (?, ?, ?, ?, ?);
                """
            )
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, id)
            bindText(stmt, 2, itemID)
            bindText(stmt, 3, mediaType)
            sqlite3_bind_int64(stmt, 4, Int64(data.count))
            bindBlob(stmt, 5, data)
            try stepDone(stmt)
            return HistoryBlob(id: id, itemID: itemID, mediaType: mediaType, byteCount: data.count, data: data)
        }
    }

    public func blobsForItem(_ itemID: String) throws -> [HistoryBlob] {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("SELECT id, item_id, media_type, byte_count, data FROM history_blobs WHERE item_id = ? ORDER BY id;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, itemID)
        var blobs: [HistoryBlob] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = columnText(stmt, 0)
            let itID = columnText(stmt, 1)
            let mediaType = columnText(stmt, 2)
            let byteCount = Int(sqlite3_column_int64(stmt, 3))
            let data = columnBlob(stmt, 4)
            blobs.append(HistoryBlob(id: id, itemID: itID, mediaType: mediaType, byteCount: byteCount, data: data))
        }
        return blobs
    }

    private func historyItemExistsLocked(id: String) throws -> Bool {
        let stmt = try prepare("SELECT 1 FROM history_items WHERE id = ? LIMIT 1;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    // MARK: - Memory Search & Context Formatting (Bilingual ASCII + CJK + Recency)

    /// Searches `tasks` and `files` by bilingual keyword relevance + recency/`last_accessed`.
    /// Automatically updates `last_accessed = now` on returned tasks when `touchLastAccessed` is true.
    public func searchMemory(
        query: String,
        limit: Int = 5,
        excludeTaskID: Int64? = nil,
        touchLastAccessed: Bool = true,
        now: Double = Date().timeIntervalSince1970
    ) throws -> MemorySearchResult {
        let cappedLimit = max(1, min(20, limit))
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = Self.extractQueryTokens(from: trimmedQuery)
        let hasSubstantiveTokens = tokens.contains(where: { !$0.isStopword })

        return try inTransaction {
            let allTasks = try fetchAllTasksLocked(includeHidden: false)
            let allFiles = try fetchAllFilesLocked()

            var scoredTasks: [ScoredTaskHit] = []
            for task in allTasks {
                if let excludeTaskID, task.id == excludeTaskID { continue }
                let recency = Self.recencyBoost(timestamp: task.lastAccessed, now: now)
                if trimmedQuery.isEmpty {
                    scoredTasks.append(ScoredTaskHit(task: task, score: recency))
                    continue
                }
                let lexical = Self.scoreFields(
                    queryLower: trimmedQuery.lowercased(),
                    tokens: tokens,
                    requireSubstantive: hasSubstantiveTokens,
                    weightedFields: [
                        (task.title, 3.0),
                        (task.appsUsed.joined(separator: " "), 2.5),
                        (task.request, 2.0),
                        (task.summary ?? "", 1.5),
                        (task.contextNotes ?? "", 1.2)
                    ]
                )
                if lexical > 0 {
                    scoredTasks.append(ScoredTaskHit(task: task, score: lexical + recency))
                }
            }

            var scoredFiles: [ScoredFileHit] = []
            for file in allFiles {
                let recency = Self.recencyBoost(timestamp: file.updated, now: now)
                if trimmedQuery.isEmpty {
                    scoredFiles.append(ScoredFileHit(file: file, score: recency))
                    continue
                }
                let lexical = Self.scoreFields(
                    queryLower: trimmedQuery.lowercased(),
                    tokens: tokens,
                    requireSubstantive: hasSubstantiveTokens,
                    weightedFields: [
                        (file.title, 3.5),
                        (file.content, 2.5)
                    ]
                )
                if lexical > 0 {
                    scoredFiles.append(ScoredFileHit(file: file, score: lexical + recency))
                }
            }

            scoredTasks.sort { lhs, rhs in
                if abs(lhs.score - rhs.score) > 1e-6 { return lhs.score > rhs.score }
                if lhs.task.lastAccessed != rhs.task.lastAccessed { return lhs.task.lastAccessed > rhs.task.lastAccessed }
                return lhs.task.id > rhs.task.id
            }
            scoredFiles.sort { lhs, rhs in
                if abs(lhs.score - rhs.score) > 1e-6 { return lhs.score > rhs.score }
                if lhs.file.updated != rhs.file.updated { return lhs.file.updated > rhs.file.updated }
                return lhs.file.id > rhs.file.id
            }

            var topTasks = Array(scoredTasks.prefix(cappedLimit))
            let topFiles = Array(scoredFiles.prefix(cappedLimit))

            if touchLastAccessed && !topTasks.isEmpty {
                for idx in topTasks.indices {
                    var updated = topTasks[idx].task
                    updated.lastAccessed = now
                    try saveTaskRecordLocked(updated, isInsert: false, now: now)
                    topTasks[idx].task = updated
                }
            }

            return MemorySearchResult(query: trimmedQuery, tasks: topTasks, files: topFiles)
        }
    }

    /// Formats a `MemorySearchResult` into a compact, high-signal prompt context block.
    public static func formatMemoryContext(_ result: MemorySearchResult, maxChars: Int = 1400) -> String {
        guard !result.isEmpty else { return "" }
        var lines: [String] = ["[Relevant local memory]"]

        for hit in result.files.prefix(3) {
            let f = hit.file
            let title = f.title.isEmpty ? "Note" : f.title
            let snippet = compactSnippet(f.content, maxChars: 220)
            lines.append("- Note \"\(title)\": \(snippet)")
        }

        for hit in result.tasks.prefix(4) {
            let t = hit.task
            let apps = t.appsUsed.isEmpty ? "" : " (\(t.appsUsed.joined(separator: ", ")))"
            let req = compactSnippet(t.request, maxChars: 110)
            if let summary = t.summary, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let sum = compactSnippet(summary, maxChars: 140)
                lines.append("- Past task #\(t.id)\(apps): \(req) -> \(sum)")
            } else {
                lines.append("- Past task #\(t.id)\(apps): \(req)")
            }
        }

        let joined = lines.joined(separator: "\n")
        if joined.count <= maxChars {
            return joined
        }
        return String(joined.prefix(maxChars - 1)) + "…"
    }

    private func fetchAllFilesLocked() throws -> [MemoryFile] {
        let stmt = try prepare("SELECT id, owner_task_id, revision, title, content, wire_bytes, created, updated FROM files ORDER BY updated DESC;")
        defer { sqlite3_finalize(stmt) }
        var files: [MemoryFile] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            files.append(readFileRow(stmt))
        }
        return files
    }

    // MARK: - Bilingual Tokenization & Scoring Helpers

    internal struct QueryToken: Equatable {
        let text: String
        let weight: Double
        let isStopword: Bool
    }

    private static let englishStopwords: Set<String> = [
        "a", "an", "the", "to", "of", "in", "on", "at", "is", "it", "be", "am", "are",
        "my", "me", "i", "we", "you", "for", "and", "or", "with", "from", "by", "this",
        "that", "please", "can", "could", "would", "help", "send", "message", "open",
        "check", "show", "tell", "about", "what", "how", "do", "does"
    ]

    private static let cjkStopBigrams: Set<String> = [
        "帮我", "一下", "给我", "发条", "发个", "消息", "发送", "这个", "那个",
        "今天", "明天", "昨天", "可以", "请问", "什么", "怎么", "打开", "查看",
        "看看", "一条", "一个", "我们", "你们", "他们", "需要", "麻烦", "现在"
    ]

    private static let cjkStopChars: Set<Character> = Set("的了是在我你他她它这那和与及把被给让向从到对为以要会能想请帮发条个")

    internal static func extractQueryTokens(from query: String) -> [QueryToken] {
        let lowered = query.lowercased()
        var tokens: [QueryToken] = []
        var seen = Set<String>()

        func add(_ text: String, weight: Double, isStopword: Bool) {
            guard !text.isEmpty, seen.insert(text).inserted else { return }
            tokens.append(QueryToken(text: text, weight: weight, isStopword: isStopword))
        }

        // 1. Extract ASCII/Latin/digit words
        var asciiBuf = ""
        // 2. Extract contiguous CJK runs
        var cjkBuf: [Character] = []

        func flushASCII() {
            guard !asciiBuf.isEmpty else { return }
            let word = asciiBuf
            asciiBuf.removeAll(keepingCapacity: true)
            guard word.count >= 2 || word.allSatisfy(\.isNumber) else { return }
            let stop = englishStopwords.contains(word)
            add(word, weight: stop ? 0.35 : 2.2, isStopword: stop)
        }

        func flushCJK() {
            guard !cjkBuf.isEmpty else { return }
            let chars = cjkBuf
            cjkBuf.removeAll(keepingCapacity: true)
            if chars.count == 1 {
                let s = String(chars[0])
                let stop = cjkStopChars.contains(chars[0])
                add(s, weight: stop ? 0.25 : 1.6, isStopword: stop)
                return
            }
            // Full short CJK phrase (2..4 chars)
            if chars.count <= 4 {
                let full = String(chars)
                let stop = cjkStopBigrams.contains(full)
                add(full, weight: stop ? 0.4 : 2.6, isStopword: stop)
            }
            // Overlapping CJK bigrams — critical for extracting names/entities from unspaced Chinese sentences
            // like "给游梦发条消息" -> ["给游", "游梦", "梦发", "发条", "条消", "消息"]
            for i in 0..<(chars.count - 1) {
                let bg = String([chars[i], chars[i + 1]])
                let bothStop = cjkStopChars.contains(chars[i]) && cjkStopChars.contains(chars[i + 1])
                let stop = cjkStopBigrams.contains(bg) || bothStop
                let containsStopEdge = cjkStopChars.contains(chars[i]) || cjkStopChars.contains(chars[i + 1])
                let w: Double
                if stop {
                    w = 0.3
                } else if containsStopEdge {
                    w = 1.1
                } else {
                    w = 2.4
                }
                add(bg, weight: w, isStopword: stop)
            }
            // Overlapping CJK trigrams for 3-character names & terms
            if chars.count >= 3 {
                for i in 0..<(chars.count - 2) {
                    let tg = String([chars[i], chars[i + 1], chars[i + 2]])
                    let allStop = cjkStopChars.contains(chars[i]) && cjkStopChars.contains(chars[i + 1]) && cjkStopChars.contains(chars[i + 2])
                    if !allStop {
                        add(tg, weight: 2.8, isStopword: false)
                    }
                }
            }
        }

        for ch in lowered {
            if isCJK(ch) {
                flushASCII()
                cjkBuf.append(ch)
            } else if ch.isASCII && (ch.isLetter || ch.isNumber) {
                flushCJK()
                asciiBuf.append(ch)
            } else {
                flushASCII()
                flushCJK()
            }
        }
        flushASCII()
        flushCJK()
        return tokens
    }

    private static func isCJK(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        let v = scalar.value
        return (0x4E00...0x9FFF).contains(v)
            || (0x3400...0x4DBF).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || (0x3040...0x30FF).contains(v)
            || (0xAC00...0xD7AF).contains(v)
    }

    private static func scoreFields(
        queryLower: String,
        tokens: [QueryToken],
        requireSubstantive: Bool,
        weightedFields: [(String, Double)]
    ) -> Double {
        var total = 0.0
        var matchedSubstantive = false
        var matchedAny = false

        for (rawField, fieldWeight) in weightedFields {
            let field = rawField.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !field.isEmpty else { continue }

            if queryLower.count >= 2 && field.contains(queryLower) {
                total += 4.5 * fieldWeight
                matchedSubstantive = true
                matchedAny = true
            }

            for tok in tokens {
                if field.contains(tok.text) {
                    total += tok.weight * fieldWeight
                    matchedAny = true
                    if !tok.isStopword {
                        matchedSubstantive = true
                    }
                }
            }
        }

        if !matchedAny { return 0.0 }
        if requireSubstantive && !matchedSubstantive { return 0.0 }
        return total
    }

    private static func recencyBoost(timestamp: Double, now: Double) -> Double {
        let ageDays = max(0.0, (now - timestamp) / 86_400.0)
        return 2.5 / (1.0 + ageDays)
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

    private static func compactSnippet(_ text: String, maxChars: Int) -> String {
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if collapsed.count <= maxChars { return collapsed }
        return String(collapsed.prefix(maxChars - 1)) + "…"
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
        // Support nested calls safely via depth-numbered SAVEPOINTs when already inside an active transaction.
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

    private func bindNullableInt64(_ stmt: OpaquePointer, _ idx: Int32, _ value: Int64?) {
        if let v = value {
            sqlite3_bind_int64(stmt, idx, v)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    private func bindBlob(_ stmt: OpaquePointer, _ idx: Int32, _ data: Data) {
        _ = data.withUnsafeBytes { rawBuf in
            sqlite3_bind_blob(stmt, idx, rawBuf.baseAddress, Int32(data.count), sqliteTransient)
        }
    }

    private func columnText(_ stmt: OpaquePointer, _ idx: Int32) -> String {
        guard let cstr = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: cstr)
    }

    private func columnOptionalText(_ stmt: OpaquePointer, _ idx: Int32) -> String? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL,
              let cstr = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: cstr)
    }

    private func columnOptionalInt64(_ stmt: OpaquePointer, _ idx: Int32) -> Int64? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(stmt, idx)
    }

    private func columnBlob(_ stmt: OpaquePointer, _ idx: Int32) -> Data {
        let count = Int(sqlite3_column_bytes(stmt, idx))
        guard count > 0, let bytes = sqlite3_column_blob(stmt, idx) else { return Data() }
        return Data(bytes: bytes, count: count)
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
