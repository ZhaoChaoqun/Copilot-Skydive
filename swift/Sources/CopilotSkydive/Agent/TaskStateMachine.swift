import Foundation

/// Immutable point-in-time view of all non-terminal tasks managed by `TaskStateMachine`.
public struct TaskQueueSnapshot: Equatable, Sendable {
    public let activeTask: TaskRecord?
    public let waitingInputTasks: [TaskRecord]
    public let queuedTasks: [TaskRecord]

    public var isEmpty: Bool {
        activeTask == nil && waitingInputTasks.isEmpty && queuedTasks.isEmpty
    }

    public var openCount: Int {
        (activeTask == nil ? 0 : 1) + waitingInputTasks.count + queuedTasks.count
    }

    public var allOpenTasks: [TaskRecord] {
        var result: [TaskRecord] = []
        if let activeTask {
            result.append(activeTask)
        }
        result.append(contentsOf: waitingInputTasks)
        result.append(contentsOf: queuedTasks)
        return result
    }

    public init(
        activeTask: TaskRecord? = nil,
        waitingInputTasks: [TaskRecord] = [],
        queuedTasks: [TaskRecord] = []
    ) {
        self.activeTask = activeTask
        self.waitingInputTasks = waitingInputTasks
        self.queuedTasks = queuedTasks
    }
}

public struct TaskCreateResult: Equatable, Sendable {
    public let task: TaskRecord
    public let preemptedTask: TaskRecord?
    public let snapshot: TaskQueueSnapshot
}

public struct TaskCompleteResult: Equatable, Sendable {
    public let completedTask: TaskRecord
    public let resumedTask: TaskRecord?
    public let snapshot: TaskQueueSnapshot
}

public struct TaskUpdateResult: Equatable, Sendable {
    public let task: TaskRecord
    public let preemptedTask: TaskRecord?
    public let snapshot: TaskQueueSnapshot
}

/// Pure Swift explicit task state machine backed by `TaskStore` SQLite persistence.
///
/// Guarantees:
/// - At most one `.active` task exists at a time.
/// - Preempting an `.active` task demotes it to `.queued` (`reason: .preempted`) on a LIFO stack
///   rather than destructively cancelling it.
/// - Completing an `.active` task automatically resumes the highest-priority `.queued` task
///   (preempted LIFO stack first, then regular FIFO queued tasks) back to `.active`.
/// - `.waitingInput` tasks represent incomplete user commands (e.g., "send message to Xinran"
///   without message content); they allow non-destructive prep, block premature completion/sending,
///   and are never auto-activated until user content is supplied.
/// - Bystander chitchat never disrupts or overwrites open tasks.
public final class TaskStateMachine: @unchecked Sendable {
    public let store: TaskStore
    private let lock = NSRecursiveLock()

    public init(store: TaskStore) {
        self.store = store
    }

    // MARK: - Queries

    public var activeTask: TaskRecord? {
        lock.lock()
        defer { lock.unlock() }
        return try? store.activeTask()
    }

    public var activeTaskID: Int64? {
        activeTask?.id
    }

    public func snapshot() -> TaskQueueSnapshot {
        lock.lock()
        defer { lock.unlock() }
        let open = (try? store.openTasks()) ?? []
        var active: TaskRecord?
        var waiting: [TaskRecord] = []
        var queued: [TaskRecord] = []
        for task in open {
            switch task.state {
            case .active:
                if active == nil {
                    active = task
                } else {
                    // Defensive: if legacy data somehow has >1 active task, keep the first as active.
                    queued.append(task)
                }
            case .waitingInput:
                waiting.append(task)
            case .queued:
                queued.append(task)
            case .done, .failed, .cancelled:
                break
            }
        }
        return TaskQueueSnapshot(activeTask: active, waitingInputTasks: waiting, queuedTasks: queued)
    }

    public func listTasks(includeCompleted: Bool = false, limit: Int = 30) throws -> [TaskRecord] {
        lock.lock()
        defer { lock.unlock() }
        let open = try store.openTasks()
        guard includeCompleted else {
            return Array(open.prefix(max(1, limit)))
        }
        let openIDs = Set(open.map(\.id))
        let recent = try store.recentTasks(limit: max(limit, open.count + 20))
        let completed = recent.filter { !openIDs.contains($0.id) }
        return Array((open + completed).prefix(max(1, limit)))
    }

    // MARK: - State Transitions

    /// Creates a new task in `.active`, `.queued`, or `.waitingInput`.
    ///
    /// - When `initialState == .active` and another task is already `.active`:
    ///   - `preemptCurrent == true`: demotes the running task to `.queued` (`reason: .preempted`)
    ///     with a monotonic LIFO preemption order, then activates the new task.
    ///   - `preemptCurrent == false`: preserves the single-active invariant by creating the new task
    ///     in `.queued` state without interrupting the active task.
    /// - When `initialState == .queued`: enqueues directly without interrupting the active task.
    /// - When `initialState == .waitingInput`: creates a staged task (`reason: .awaitingUserContent`)
    ///   without disrupting any running or queued tasks.
    @discardableResult
    public func createTask(
        title: String,
        description: String? = nil,
        initialState: TaskState = .active,
        preemptCurrent: Bool = true,
        source: TaskSource = .text,
        appsUsed: [String] = [],
        pendingInputPrompt: String? = nil,
        contextNotes: String? = nil,
        originItemID: String? = nil,
        now: Double = Date().timeIntervalSince1970
    ) throws -> TaskCreateResult {
        guard !initialState.isTerminal else {
            throw TaskStoreError.invalidInput("createTask initialState must be active, queued, or waiting_input (got \(initialState.rawValue))")
        }

        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDesc = description?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveRequest = (trimmedDesc?.isEmpty == false) ? trimmedDesc! : trimmedTitle
        let effectiveTitle = trimmedTitle.isEmpty ? TaskStore.deriveTitle(from: effectiveRequest) : trimmedTitle

        lock.lock()
        defer { lock.unlock() }

        var preempted: TaskRecord?
        var resolvedState = initialState
        var resolvedReason: TaskReason?
        var resolvedPendingPrompt = pendingInputPrompt?.trimmingCharacters(in: .whitespacesAndNewlines)

        switch initialState {
        case .active:
            if let currentActive = try store.activeTask() {
                if preemptCurrent {
                    preempted = try store.enqueueTask(
                        id: currentActive.id,
                        reason: .preempted,
                        now: now
                    )
                    resolvedState = .active
                } else {
                    resolvedState = .queued
                }
            }
        case .queued:
            resolvedState = .queued
        case .waitingInput:
            resolvedState = .waitingInput
            resolvedReason = .awaitingUserContent
            if resolvedPendingPrompt == nil || resolvedPendingPrompt?.isEmpty == true {
                resolvedPendingPrompt = effectiveRequest
            }
        case .done, .failed, .cancelled:
            throw TaskStoreError.invalidInput("Unsupported initialState \(initialState.rawValue)")
        }

        let created = try store.createTask(
            request: effectiveRequest,
            title: effectiveTitle,
            source: source,
            state: resolvedState,
            reason: resolvedReason,
            appsUsed: appsUsed,
            originItemID: originItemID,
            pendingInputPrompt: resolvedState == .waitingInput ? resolvedPendingPrompt : nil,
            contextNotes: contextNotes,
            now: now
        )
        return TaskCreateResult(task: created, preemptedTask: preempted, snapshot: snapshot())
    }

    /// Transitions a task into a terminal state (`.done`, `.failed`, `.cancelled`).
    ///
    /// When `autoResumeQueued == true` and no `.active` task remains after completion,
    /// automatically resumes the top-priority `.queued` task (LIFO preempted stack first,
    /// then FIFO queued backlog) back to `.active` and returns it as `resumedTask`.
    @discardableResult
    public func completeTask(
        id: Int64? = nil,
        state: TaskState = .done,
        reason: TaskReason? = nil,
        summary: String? = nil,
        autoResumeQueued: Bool = true,
        now: Double = Date().timeIntervalSince1970
    ) throws -> TaskCompleteResult {
        guard state.isTerminal else {
            throw TaskStoreError.invalidInput("completeTask requires terminal state done/failed/cancelled (got \(state.rawValue))")
        }

        lock.lock()
        defer { lock.unlock() }

        let targetID: Int64
        if let explicitID = id {
            targetID = explicitID
        } else if let current = try store.activeTask() {
            targetID = current.id
        } else {
            throw TaskStoreError.notFound("no active task to complete")
        }

        let resolvedReason: TaskReason
        if let reason {
            resolvedReason = reason
        } else {
            switch state {
            case .done:
                resolvedReason = .success
            case .failed:
                resolvedReason = .error
            case .cancelled:
                resolvedReason = .userCancelled
            case .queued, .active, .waitingInput:
                resolvedReason = .success
            }
        }

        let completed = try store.updateTask(
            id: targetID,
            state: state,
            reason: resolvedReason,
            summary: summary,
            clearPendingInputPrompt: true,
            clearPreemptedOrder: true,
            now: now
        )

        var resumed: TaskRecord?
        if autoResumeQueued {
            resumed = try store.resumeNextQueuedTask(now: now)
        }

        return TaskCompleteResult(completedTask: completed, resumedTask: resumed, snapshot: snapshot())
    }

    /// Updates an existing non-terminal task: transitions between `waiting_input` / `queued` / `active`,
    /// supplements context notes / description, or updates the `pendingInputPrompt`.
    @discardableResult
    public func updateTask(
        id: Int64,
        title: String? = nil,
        state: TaskState? = nil,
        description: String? = nil,
        pendingInputPrompt: String? = nil,
        reason: TaskReason? = nil,
        preemptCurrent: Bool = true,
        appendContext: Bool = true,
        now: Double = Date().timeIntervalSince1970
    ) throws -> TaskUpdateResult {
        if let state, state.isTerminal {
            throw TaskStoreError.invalidInput("Use completeTask for terminal state \(state.rawValue)")
        }

        lock.lock()
        defer { lock.unlock() }

        guard let existing = try store.getTask(id: id) else {
            throw TaskStoreError.notFound("task \(id)")
        }
        guard !existing.state.isTerminal else {
            throw TaskStoreError.invalidInput("Cannot update terminal task #\(id) in state \(existing.state.rawValue)")
        }

        var preempted: TaskRecord?
        let cleanedDesc = description?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyDesc = (cleanedDesc?.isEmpty == false) ? cleanedDesc : nil

        if let targetState = state {
            switch targetState {
            case .active:
                if let currentActive = try store.activeTask(), currentActive.id != id {
                    if preemptCurrent {
                        preempted = try store.enqueueTask(
                            id: currentActive.id,
                            reason: .preempted,
                            now: now
                        )
                    } else {
                        throw TaskStoreError.invalidInput("Task #\(currentActive.id) is already active and preemptCurrent is false")
                    }
                }
                if existing.state == .waitingInput {
                    var updated = try store.updateWaitingInputTask(
                        id: id,
                        description: nonEmptyDesc,
                        activate: true,
                        reason: reason ?? .resumed,
                        now: now
                    )
                    if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        updated = try store.updateTask(id: id, title: title, now: now)
                    }
                    return TaskUpdateResult(task: updated, preemptedTask: preempted, snapshot: snapshot())
                } else {
                    let updated = try store.updateTask(
                        id: id,
                        title: title,
                        state: .active,
                        reason: reason ?? (existing.state == .queued ? .resumed : nil),
                        clearPendingInputPrompt: true,
                        contextNotes: nonEmptyDesc,
                        appendContextNotes: appendContext,
                        clearPreemptedOrder: true,
                        now: now
                    )
                    return TaskUpdateResult(task: updated, preemptedTask: preempted, snapshot: snapshot())
                }

            case .queued:
                var updated = try store.enqueueTask(
                    id: id,
                    reason: reason ?? .preempted,
                    contextNotes: nonEmptyDesc,
                    appendNotes: appendContext,
                    now: now
                )
                if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    updated = try store.updateTask(id: id, title: title, now: now)
                }
                return TaskUpdateResult(task: updated, preemptedTask: nil, snapshot: snapshot())

            case .waitingInput:
                let resolvedPrompt = pendingInputPrompt?.trimmingCharacters(in: .whitespacesAndNewlines)
                let effectivePrompt: String? = (resolvedPrompt?.isEmpty == false)
                    ? resolvedPrompt
                    : (existing.pendingInputPrompt ?? nonEmptyDesc)
                var updated = try store.updateWaitingInputTask(
                    id: id,
                    description: nonEmptyDesc,
                    pendingInputPrompt: effectivePrompt,
                    activate: false,
                    reason: reason ?? .awaitingUserContent,
                    now: now
                )
                if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    updated = try store.updateTask(id: id, title: title, now: now)
                }
                return TaskUpdateResult(task: updated, preemptedTask: nil, snapshot: snapshot())

            case .done, .failed, .cancelled:
                throw TaskStoreError.invalidInput("Use completeTask for terminal state \(targetState.rawValue)")
            }
        }

        // Metadata / context-only update (keep current state intact)
        let updated = try store.updateTask(
            id: id,
            title: title,
            reason: reason,
            pendingInputPrompt: existing.state == .waitingInput ? pendingInputPrompt : nil,
            contextNotes: nonEmptyDesc,
            appendContextNotes: appendContext,
            now: now
        )
        return TaskUpdateResult(task: updated, preemptedTask: nil, snapshot: snapshot())
    }

    /// Demotes the currently active task (if any) into `.queued` with `reason: .preempted`.
    @discardableResult
    public func demoteActiveTaskToQueued(
        reason: TaskReason = .preempted,
        contextNotes: String? = nil,
        now: Double = Date().timeIntervalSince1970
    ) throws -> TaskRecord? {
        lock.lock()
        defer { lock.unlock() }
        guard let current = try store.activeTask() else { return nil }
        return try store.enqueueTask(id: current.id, reason: reason, contextNotes: contextNotes, now: now)
    }

    /// Cancels all non-terminal tasks (`active`, `waiting_input`, `queued`) without auto-resuming.
    @discardableResult
    public func cancelAllOpenTasks(
        reason: TaskReason = .userCancelled,
        now: Double = Date().timeIntervalSince1970
    ) throws -> [TaskRecord] {
        lock.lock()
        defer { lock.unlock() }
        let open = try store.openTasks()
        var cancelled: [TaskRecord] = []
        for task in open {
            let record = try store.updateTask(
                id: task.id,
                state: .cancelled,
                reason: reason,
                clearPendingInputPrompt: true,
                clearPreemptedOrder: true,
                now: now
            )
            cancelled.append(record)
        }
        return cancelled
    }

    // MARK: - Prompt Snapshot Injection

    /// Generates a compact, structured summary of all open tasks (`active`, `waiting_input`, `queued`)
    /// to inject into every model turn so the model never loses track of paused tasks or prematurely
    /// executes incomplete `waiting_input` commands.
    public func snapshotSummaryForPrompt(maxQueued: Int = 5, maxWaiting: Int = 5) -> String {
        let snap = snapshot()
        guard !snap.isEmpty else { return "" }

        var lines: [String] = ["[Task State Snapshot]"]

        if let active = snap.activeTask {
            var line = "- ACTIVE #\(active.id): \(Self.compact(active.title, maxChars: 72))"
            if active.request != active.title {
                line += " | request: \(Self.compact(active.request, maxChars: 110))"
            }
            if let notes = active.contextNotes, !notes.isEmpty {
                line += " | notes: \(Self.compact(notes, maxChars: 120))"
            }
            if active.reason == .resumed {
                line += " [resumed from queue]"
            }
            lines.append(line)
        } else {
            lines.append("- ACTIVE: none")
        }

        if !snap.waitingInputTasks.isEmpty {
            lines.append("- WAITING_INPUT (\(snap.waitingInputTasks.count)) [DO NOT send/submit/execute irreversible actions until user supplies missing content]:")
            for task in snap.waitingInputTasks.prefix(maxWaiting) {
                let promptHint = task.pendingInputPrompt ?? task.request
                var line = "  • #\(task.id): \(Self.compact(task.title, maxChars: 64)) | awaiting: \(Self.compact(promptHint, maxChars: 100))"
                if let notes = task.contextNotes, !notes.isEmpty {
                    line += " | notes: \(Self.compact(notes, maxChars: 100))"
                }
                lines.append(line)
            }
        }

        if !snap.queuedTasks.isEmpty {
            let nextID = snap.queuedTasks.first.map { "#\($0.id)" } ?? "none"
            lines.append("- QUEUED (\(snap.queuedTasks.count), auto-resume order, next=\(nextID)):")
            for (idx, task) in snap.queuedTasks.prefix(maxQueued).enumerated() {
                let tag = (task.reason == .preempted || task.preemptedOrder != nil) ? "[preempted]" : "[queued]"
                var line = "  \(idx + 1). #\(task.id) \(tag): \(Self.compact(task.title, maxChars: 64))"
                if task.request != task.title {
                    line += " | request: \(Self.compact(task.request, maxChars: 96))"
                }
                if let notes = task.contextNotes, !notes.isEmpty {
                    line += " | notes: \(Self.compact(notes, maxChars: 96))"
                }
                lines.append(line)
            }
            if snap.queuedTasks.count > maxQueued {
                lines.append("  … +\(snap.queuedTasks.count - maxQueued) more queued")
            }
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - Tool Serialization Helper

    public static func serializeTask(_ task: TaskRecord) -> [String: Any] {
        var dict: [String: Any] = [
            "id": task.id,
            "title": task.title,
            "request": task.request,
            "state": task.state.rawValue,
            "source": task.source.rawValue,
            "apps_used": task.appsUsed,
            "created": task.created,
            "changed": task.changed,
        ]
        if let reason = task.reason {
            dict["reason"] = reason.rawValue
        }
        if let summary = task.summary {
            dict["summary"] = summary
        }
        if let pending = task.pendingInputPrompt {
            dict["pending_input_prompt"] = pending
        }
        if let notes = task.contextNotes {
            dict["context_notes"] = notes
        }
        if let order = task.preemptedOrder {
            dict["preempted_order"] = order
        }
        return dict
    }

    public static func serializeSnapshot(_ snap: TaskQueueSnapshot) -> [String: Any] {
        var dict: [String: Any] = [
            "waiting_input_count": snap.waitingInputTasks.count,
            "queued_count": snap.queuedTasks.count,
            "waiting_input_ids": snap.waitingInputTasks.map(\.id),
            "queued_ids": snap.queuedTasks.map(\.id),
        ]
        if let active = snap.activeTask {
            dict["active_task_id"] = active.id
            dict["active_task_title"] = active.title
        }
        return dict
    }

    // MARK: - Explicit Cancellation & Chitchat Isolation Heuristics

    private static let cancelAllPhrases: Set<String> = [
        "取消全部", "全部取消", "取消所有任务", "全部停下", "都取消", "都别做了", "全都算了",
        "cancel all", "cancel all tasks", "stop all", "abort all", "clear all tasks",
    ]

    private static let cancelCurrentPhrases: Set<String> = [
        "取消", "取消吧", "取消任务", "取消这个任务", "取消当前任务", "先取消",
        "算了", "算了吧", "先算了", "不用了", "不用做", "别做了", "别发了", "不要发了",
        "停下", "停下来", "暂停", "停止", "停止吧", "停止任务", "放弃", "撤回",
        "cancel", "cancel it", "cancel that", "cancel task", "cancel this task", "cancel current task",
        "stop", "stop it", "stop that", "abort", "abort task",
        "never mind", "nevermind", "forget it", "forget about it", "don't do it", "dont do it",
    ]

    private static let chitchatPhrases: Set<String> = [
        "嗯", "嗯嗯", "哦", "哦哦", "啊", "哈哈", "哈哈哈", "哈哈哈哈", "呵呵", "嘿嘿",
        "好的", "好吧", "行", "行吧", "谢谢", "谢了", "多谢", "感谢",
        "没事", "没事儿", "没关系", "不用谢", "不客气",
        "你好", "您好", "嗨", "哈喽", "早", "早安", "晚安", "拜拜", "再见",
        "uh", "um", "hmm", "mm", "mhm", "oh", "ah", "haha", "hahaha", "lol",
        "ok", "okay", "thanks", "thank you", "thx", "hi", "hello", "hey", "bye", "goodbye",
    ]

    /// True only when the user explicitly tells the assistant to cancel ALL open tasks.
    public static func isExplicitCancelAllRequest(_ text: String) -> Bool {
        let normalized = normalizeUtterance(text)
        guard !normalized.isEmpty else { return false }
        return cancelAllPhrases.contains(normalized)
    }

    /// True when the utterance is an explicit standalone cancellation instruction
    /// (e.g. "取消", "算了", "停下", "cancel", "never mind"), and NOT a task command that
    /// happens to contain the verb "cancel" (e.g. "取消明天的会议" / "cancel tomorrow's meeting").
    public static func isExplicitCancellationRequest(_ text: String) -> Bool {
        let normalized = normalizeUtterance(text)
        guard !normalized.isEmpty else { return false }
        if cancelAllPhrases.contains(normalized) { return true }
        return cancelCurrentPhrases.contains(normalized)
    }

    /// Conservative check for short bystander fillers or social chitchat (including pure combinations
    /// such as "哈哈谢谢", "嗯，好的", or "ok thanks") that must NEVER overwrite, preempt, or cancel
    /// existing open tasks. Any utterance carrying real task content returns `false`.
    public static func isLikelyChitchatOrBystander(_ text: String) -> Bool {
        let normalized = normalizeUtterance(text)
        guard !normalized.isEmpty else { return false }
        if isExplicitCancellationRequest(normalized) { return false }
        if chitchatPhrases.contains(normalized) { return true }

        // Split on whitespace/punctuation and verify every segment is itself a pure chitchat expression.
        let separators = CharacterSet.whitespacesAndNewlines
            .union(.punctuationCharacters)
            .union(.symbols)
        let parts = normalized
            .components(separatedBy: separators)
            .filter { !$0.isEmpty }
        guard !parts.isEmpty, parts.count <= 4 else { return false }

        let sortedPhrases = chitchatPhrases.sorted { $0.count > $1.count }
        for part in parts {
            if chitchatPhrases.contains(part) { continue }
            // Allow unspaced compound CJK chitchat like "哈哈谢谢" or "嗯好的" (capped to short fillers).
            guard part.count <= 8 else { return false }
            var remaining = part[...]
            var matchedCount = 0
            while !remaining.isEmpty && matchedCount < 4 {
                guard let match = sortedPhrases.first(where: { remaining.hasPrefix($0) }) else {
                    return false
                }
                remaining = remaining.dropFirst(match.count)
                matchedCount += 1
            }
            guard remaining.isEmpty else { return false }
        }
        return true
    }

    private static func normalizeUtterance(_ text: String) -> String {
        let stripped = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.symbols).union(.whitespacesAndNewlines))
        return stripped
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func compact(_ text: String, maxChars: Int) -> String {
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if collapsed.count <= maxChars { return collapsed }
        return String(collapsed.prefix(maxChars - 1)) + "…"
    }
}
