import CoreGraphics
import Foundation
import SQLite3
import XCTest
@testable import CopilotSkydive

// MARK: - Local Mock Realtime Transport for AgentSession + TaskStore Integration Tests

private actor MemoryTestRealtimeTransport: RealtimeTransport {
    struct SentUserText: Sendable {
        let text: String
        let hasJPEG: Bool
        let triggerResponse: Bool
    }

    struct SentToolOutput: Sendable {
        let callID: String
        let outputJSON: String
    }

    var isConnected = false
    var eventHandler: (@Sendable (RealtimeEvent) -> Void)?
    var sentUserTexts: [SentUserText] = []
    var sentScreenAttachments: [String] = []
    var sentToolOutputs: [SentToolOutput] = []
    var createResponseCount = 0
    var cancelResponseCount = 0

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) {
        self.eventHandler = handler
    }

    func connect() async throws { isConnected = true }
    func disconnect() async { isConnected = false }
    func connected() async -> Bool { isConnected }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        sentUserTexts.append(SentUserText(text: text, hasJPEG: attachedJPEG != nil, triggerResponse: triggerResponse))
        if triggerResponse { createResponseCount += 1 }
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {
        sentScreenAttachments.append(caption)
    }

    func sendToolOutput(callID: String, outputJSON: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        sentToolOutputs.append(SentToolOutput(callID: callID, outputJSON: outputJSON))
        if triggerResponse { createResponseCount += 1 }
    }

    func createResponse() async throws { createResponseCount += 1 }
    func cancelResponse() async { cancelResponseCount += 1 }
}

private func makeDummyCapturedFrame() -> CapturedFrame {
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: 8,
        height: 8,
        bitsPerComponent: 8,
        bytesPerRow: 32,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
    let cg = ctx.makeImage()!
    let geom = DisplayGeometry(
        displayID: CGMainDisplayID(),
        originX: 0,
        originY: 0,
        screenWidth: 1440,
        screenHeight: 900,
        imageWidth: 8,
        imageHeight: 8
    )
    return CapturedFrame(
        cgImage: cg,
        jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
        geometry: geom,
        thumbnail: [UInt8](repeating: 0, count: 64),
        capturedAt: CFAbsoluteTimeGetCurrent()
    )
}

// MARK: - TaskStoreTests

final class TaskStoreTests: XCTestCase {

    private func makeTempDBURL(_ name: String = "primary.sqlite3") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("copilot-skydive-taskstore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir.appendingPathComponent(name)
    }

    private func queryRawStrings(dbURL: URL, sql: String) throws -> [String] {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        var rows: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cstr = sqlite3_column_text(stmt, 0) {
                rows.append(String(cString: cstr))
            }
        }
        return rows
    }

    // 1. Schema, indexes, WAL mode, user_version, and SKYDIVE_DB_PATH override
    func testSchemaTablesIndexesWALModeAndConfigOverride() throws {
        let dbURL = try makeTempDBURL()
        let store = try TaskStore(path: dbURL)

        XCTAssertEqual(try store.journalMode().lowercased(), "wal")
        XCTAssertEqual(try store.userVersion(), TaskStore.schemaVersion)
        XCTAssertEqual(try store.foreignKeysEnabled(), true)

        let tables = try store.schemaTableNames()
        let expectedTables: Set<String> = [
            "state",
            "tasks",
            "files",
            "file_task_refs",
            "history_session",
            "history_items",
            "file_item_refs",
            "history_blobs"
        ]
        XCTAssertTrue(expectedTables.isSubset(of: tables), "Missing tables: \(expectedTables.subtracting(tables))")

        let indexes = try store.schemaIndexNames()
        let expectedIndexes: Set<String> = [
            "task_wire_sizes",
            "file_wire_sizes",
            "archive_file_sizes",
            "file_task_refs_by_task",
            "history_by_created",
            "history_retention",
            "archive_history_order",
            "file_item_refs_by_item",
            "blobs_by_item"
        ]
        XCTAssertTrue(expectedIndexes.isSubset(of: indexes), "Missing indexes: \(expectedIndexes.subtracting(indexes))")

        let state = try store.storeState()
        XCTAssertEqual(state.nextTaskID, 1)
        XCTAssertFalse(state.writerEpoch.isEmpty)

        let session = try store.currentSession()
        XCTAssertEqual(session.number, 0)

        // Verify EnvConfig SKYDIVE_DB_PATH overrides defaultURL
        let cfg = EnvConfig(values: ["SKYDIVE_DB_PATH": dbURL.path])
        XCTAssertEqual(TaskStore.defaultURL(config: cfg).path, dbURL.path)
    }

    // 2. Task state machine, plaintext JSON storage, apps_used dedupe, and last_accessed refresh
    func testTaskStateMachinePlaintextJSONAndLastAccessedRefresh() throws {
        let dbURL = try makeTempDBURL()
        let store = try TaskStore(path: dbURL)

        let t0 = 1_700_000_000.0
        let task1 = try store.createTask(
            request: "帮我给游梦发条消息确认会议时间",
            source: .voice,
            state: .queued,
            appsUsed: ["Microsoft Teams"],
            now: t0
        )
        XCTAssertEqual(task1.id, 1)
        XCTAssertEqual(task1.state, .queued)
        XCTAssertNil(task1.activated)
        XCTAssertEqual(task1.lastAccessed, t0)

        // queued -> active -> done
        let active = try store.updateTask(id: task1.id, state: .active, now: t0 + 5)
        XCTAssertEqual(active.state, .active)
        XCTAssertEqual(active.activated, t0 + 5)
        XCTAssertNil(active.deactivated)

        let withApps = try store.recordAppUsed(taskID: task1.id, appName: "microsoft teams", now: t0 + 8)
        XCTAssertEqual(withApps.appsUsed, ["Microsoft Teams"], "Should dedupe apps_used case-insensitively")
        let withSecondApp = try store.recordAppUsed(taskID: task1.id, appName: "Calendar", now: t0 + 9)
        XCTAssertEqual(withSecondApp.appsUsed, ["Microsoft Teams", "Calendar"])

        let done = try store.completeTask(
            id: task1.id,
            state: .done,
            reason: .success,
            summary: "已在 Microsoft Teams 给游梦发送会议确认消息",
            now: t0 + 20
        )
        XCTAssertEqual(done.state, .done)
        XCTAssertEqual(done.reason, .success)
        XCTAssertEqual(done.deactivated, t0 + 20)
        XCTAssertEqual(done.summary, "已在 Microsoft Teams 给游梦发送会议确认消息")

        // Verify raw `tasks.record` column is searchable plaintext JSON
        let rawRecords = try queryRawStrings(dbURL: dbURL, sql: "SELECT record FROM tasks WHERE id = 1;")
        XCTAssertEqual(rawRecords.count, 1)
        XCTAssertTrue(rawRecords[0].contains("Microsoft Teams"))
        XCTAssertTrue(rawRecords[0].contains("游梦"))
        XCTAssertTrue(rawRecords[0].contains("\"apps_used\""))
        XCTAssertTrue(rawRecords[0].contains("\"last_accessed\""))

        // Second task: failed, third task: cancelled
        let task2 = try store.createTask(request: "打开计算器", source: .text, state: .active, now: t0 + 30)
        let failed = try store.completeTask(id: task2.id, state: .failed, reason: .error, summary: "超时", now: t0 + 35)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.reason, .error)

        let task3 = try store.createTask(request: "整理邮件", source: .eval, state: .active, now: t0 + 40)
        let cancelled = try store.completeTask(id: task3.id, state: .cancelled, reason: .interrupted, now: t0 + 42)
        XCTAssertEqual(cancelled.state, .cancelled)
        XCTAssertEqual(cancelled.reason, .interrupted)

        let state = try store.storeState()
        XCTAssertEqual(state.nextTaskID, 4)
        XCTAssertGreaterThan(state.revision, 4)

        // Searching for 游梦 must refresh task1.last_accessed and NOT touch task2/task3
        let searchTime = t0 + 500
        let hits = try store.searchMemory(query: "给游梦发消息", limit: 5, touchLastAccessed: true, now: searchTime)
        XCTAssertEqual(hits.tasks.first?.task.id, task1.id)

        let refreshedTask1 = try XCTUnwrap(try store.getTask(id: task1.id))
        let untouchedTask2 = try XCTUnwrap(try store.getTask(id: task2.id))
        XCTAssertEqual(refreshedTask1.lastAccessed, searchTime, accuracy: 0.001)
        XCTAssertEqual(untouchedTask2.lastAccessed, t0 + 35, accuracy: 0.001)
    }

    // 3. history_session increment, session<N>/window0/itemXXXXXX IDs, and TTL expiration cleanup
    func testHistorySessionIncrementItemFormattingAndTTLPurge() throws {
        let dbURL = try makeTempDBURL()
        let store = try TaskStore(path: dbURL)

        let t0 = 1_700_100_000.0
        let s1 = try store.beginSession(now: t0)
        XCTAssertEqual(s1.number, 1)
        XCTAssertTrue(s1.confirmed)
        XCTAssertEqual(s1.writerPID, Int(getpid()))

        let task = try store.createTask(request: "检查日历", source: .text, now: t0)
        let i1 = try store.appendHistoryItem(kind: .userText, taskIDs: [task.id], text: "检查日历", source: "text", now: t0)
        let i2 = try store.appendHistoryItem(kind: .command, taskIDs: [task.id], callID: "call_1", toolName: "see_screen", arguments: "{}", now: t0 + 1)
        let i3 = try store.appendHistoryItem(kind: .commandResult, taskIDs: [task.id], callID: "call_1", toolName: "see_screen", output: "{\"ok\":true}", ok: true, durationMs: 45, now: t0 + 2)
        let i4 = try store.appendHistoryItem(kind: .assistantReply, taskIDs: [task.id], text: "下午三点有会议", now: t0 + 3)

        XCTAssertEqual(i1.id, "session1/window0/item000001")
        XCTAssertEqual(i2.id, "session1/window0/item000002")
        XCTAssertEqual(i3.id, "session1/window0/item000003")
        XCTAssertEqual(i4.id, "session1/window0/item000004")

        // Verify TTL defaults match original Skydive (30d user_text, 7d command/command_result)
        XCTAssertEqual(i1.expiresAt - i1.created, 30 * 24 * 3600, accuracy: 0.001)
        XCTAssertEqual(i2.expiresAt - i2.created, 7 * 24 * 3600, accuracy: 0.001)
        XCTAssertEqual(i3.expiresAt - i3.created, 7 * 24 * 3600, accuracy: 0.001)

        // Append an item that expires quickly + attach a blob & file_item_ref
        let expiring = try store.appendHistoryItem(
            kind: .command,
            taskIDs: [task.id],
            callID: "call_exp",
            toolName: "see_screen",
            ttl: 60,
            now: t0 + 4
        )
        let blob = try store.saveHistoryBlob(itemID: expiring.id, mediaType: "image/jpeg", data: Data([1, 2, 3, 4]))
        XCTAssertEqual(blob.byteCount, 4)
        let noteFile = try store.saveFile(
            title: "截图笔记",
            content: "与过期命令关联的笔记",
            ownerTaskID: task.id,
            linkedItemIDs: [expiring.id],
            now: t0 + 5
        )
        XCTAssertEqual(try store.blobsForItem(expiring.id).count, 1)
        XCTAssertEqual(try store.fileIDsLinkedToItem(expiring.id), [noteFile.id])

        // Second session bumps number -> 2 and resets item counter to item000001
        let s2 = try store.beginSession(now: t0 + 10)
        XCTAssertEqual(s2.number, 2)
        let i5 = try store.appendHistoryItem(kind: .userText, taskIDs: [task.id], text: "新会话消息", now: t0 + 11)
        XCTAssertEqual(i5.id, "session2/window0/item000001")

        // Purge after expiring.expiresAt (t0 + 64) -> removes only the expiring item, cascades its blob & file_item_refs
        let purged = try store.purgeExpiredHistory(now: t0 + 120)
        XCTAssertEqual(purged, 1)
        XCTAssertEqual(try store.blobsForItem(expiring.id).count, 0)
        XCTAssertEqual(try store.fileIDsLinkedToItem(expiring.id).count, 0)
        XCTAssertNotNil(try store.getFile(id: noteFile.id), "Purging expired history item must NOT delete the file itself")

        let remaining = try store.recentHistoryItems(limit: 20)
        XCTAssertEqual(remaining.count, 5)
        XCTAssertFalse(remaining.contains(where: { $0.id == expiring.id }))

        // Purge at +8 days -> removes 7-day command & command_result items, keeps 30-day user_text & assistant_reply
        let purgedWeek = try store.purgeExpiredHistory(now: t0 + 8 * 24 * 3600)
        XCTAssertEqual(purgedWeek, 2)
        let afterWeek = try store.recentHistoryItems(limit: 20)
        XCTAssertEqual(Set(afterWeek.map(\.kind)), [.userText, .assistantReply])
    }

    // 4. files, file_task_refs, revision upsert, blob constraints, and ON DELETE CASCADE
    func testFilesUpsertRefsBlobValidationAndCascadeDelete() throws {
        let dbURL = try makeTempDBURL()
        let store = try TaskStore(path: dbURL)

        let t0 = 1_700_200_000.0
        _ = try store.beginSession(now: t0)
        let task = try store.createTask(request: "记录项目联系人", source: .text, now: t0)
        let item = try store.appendHistoryItem(kind: .command, taskIDs: [task.id], toolName: "save_memory", now: t0)

        let ownedV1 = try store.saveFile(
            title: "团队联系人",
            content: "游梦 -> Microsoft Teams",
            ownerTaskID: task.id,
            linkedTaskIDs: [task.id],
            linkedItemIDs: [item.id],
            now: t0 + 1
        )
        XCTAssertEqual(ownedV1.revision, 1)
        XCTAssertEqual(ownedV1.ownerTaskID, task.id)

        // Upsert by same title increments revision and keeps same UUID
        let ownedV2 = try store.saveFile(
            title: "团队联系人",
            content: "游梦 -> Microsoft Teams；张三 -> Slack",
            ownerTaskID: task.id,
            now: t0 + 2
        )
        XCTAssertEqual(ownedV2.id, ownedV1.id)
        XCTAssertEqual(ownedV2.revision, 2)
        XCTAssertEqual(ownedV2.content, "游梦 -> Microsoft Teams；张三 -> Slack")

        // Independent file (no owner) linked via file_task_refs
        let sharedFile = try store.saveFile(
            title: "全局偏好",
            content: "默认使用简体中文回复",
            ownerTaskID: nil,
            linkedTaskIDs: [task.id],
            now: t0 + 3
        )
        XCTAssertEqual(Set(try store.fileIDsLinkedToTask(task.id)), [ownedV1.id, sharedFile.id])

        // Empty blob is rejected
        XCTAssertThrowsError(try store.saveHistoryBlob(itemID: item.id, mediaType: "image/png", data: Data()))

        // Deleting task cascades owned file + all file_task_refs for task, while keeping unowned sharedFile
        try store.deleteTask(id: task.id)
        XCTAssertNil(try store.getTask(id: task.id))
        XCTAssertNil(try store.getFile(id: ownedV1.id), "Owned file should cascade delete with owner task")
        XCTAssertNotNil(try store.getFile(id: sharedFile.id), "Unowned file should survive owner task deletion")
        XCTAssertEqual(try store.fileIDsLinkedToTask(task.id).count, 0)
        XCTAssertEqual(try store.fileIDsLinkedToItem(item.id).count, 0)
    }

    // 5. Bilingual Chinese + English keyword + recency/last_accessed ranking
    func testSearchMemoryBilingualKeywordAndRecencyRanking() throws {
        let dbURL = try makeTempDBURL()
        let store = try TaskStore(path: dbURL)

        let now = 1_700_300_000.0
        let tTeams = try store.createTask(
            request: "帮我给游梦发一条消息说今天评审推迟半小时",
            source: .voice,
            state: .done,
            appsUsed: ["Microsoft Teams"],
            summary: "已通过 Microsoft Teams 联系游梦并发送推迟通知",
            now: now - 3600
        )
        let tUnrelated = try store.createTask(
            request: "在 Safari 中搜索东京天气预报",
            source: .text,
            state: .done,
            appsUsed: ["Safari"],
            summary: "明天晴 22 度",
            now: now - 60
        )
        let fContact = try store.saveFile(
            title: "联系人 - 游梦",
            content: "游梦平时在 Microsoft Teams 沟通，负责音频链路",
            ownerTaskID: tTeams.id,
            now: now - 3500
        )

        // Two tasks matching "周报", differing by recency/last_accessed
        let tOldReport = try store.createTask(
            request: "发送周报给团队",
            source: .text,
            state: .done,
            appsUsed: ["Mail"],
            summary: "已发送周报",
            now: now - 25 * 86_400
        )
        let tRecentReport = try store.createTask(
            request: "整理本周周报",
            source: .text,
            state: .done,
            appsUsed: ["Notion"],
            summary: "已完成本周周报草稿",
            now: now - 120
        )

        // Natural Chinese voice query without spaces should recall Teams task & contact file
        let hits = try store.searchMemory(query: "给游梦发条消息", limit: 5, touchLastAccessed: true, now: now)
        XCTAssertEqual(hits.tasks.first?.task.id, tTeams.id)
        XCTAssertFalse(hits.tasks.contains(where: { $0.task.id == tUnrelated.id }))
        XCTAssertEqual(hits.files.first?.file.id, fContact.id)

        let formatted = TaskStore.formatMemoryContext(hits)
        XCTAssertTrue(formatted.contains("游梦"))
        XCTAssertTrue(formatted.contains("Microsoft Teams"))

        // Recency tie-breaker: recent report ranks above 25-day-old report
        let reportHits = try store.searchMemory(query: "周报", limit: 5, touchLastAccessed: false, now: now)
        XCTAssertEqual(reportHits.tasks.count, 2)
        XCTAssertEqual(reportHits.tasks[0].task.id, tRecentReport.id)
        XCTAssertEqual(reportHits.tasks[1].task.id, tOldReport.id)

        // excludeTaskID prevents a newly created task from recalling itself
        let excluded = try store.searchMemory(query: "周报", limit: 5, excludeTaskID: tRecentReport.id, touchLastAccessed: false, now: now)
        XCTAssertEqual(excluded.tasks.map(\.task.id), [tOldReport.id])
    }

    // 6. Reopen persistence across app restarts + AppState.notes hydration
    @MainActor
    func testPersistenceAcrossReopenAndAppStateNotesHydration() throws {
        let dbURL = try makeTempDBURL()
        let t0 = 1_700_400_000.0

        do {
            let store1 = try TaskStore(path: dbURL)
            _ = try store1.beginSession(now: t0)
            let task1 = try store1.createTask(request: "第一条历史任务", source: .text, state: .done, summary: "已完成第一条", now: t0 + 1)
            let task2 = try store1.createTask(request: "第二条历史任务", source: .voice, state: .done, summary: "已完成第二条", now: t0 + 10)
            _ = try store1.saveFile(title: "持久笔记", content: "重启后仍可读取", ownerTaskID: task2.id, now: t0 + 11)
            XCTAssertEqual(task1.id, 1)
            XCTAssertEqual(task2.id, 2)
        }

        // Reopen database in a fresh TaskStore instance (simulating app restart)
        let store2 = try TaskStore(path: dbURL)
        XCTAssertEqual(try store2.storeState().nextTaskID, 3)
        XCTAssertEqual(try store2.currentSession().number, 1)
        XCTAssertEqual(try store2.listFiles().count, 1)

        let state = AppState()
        XCTAssertTrue(state.notes.isEmpty)
        let transport = MemoryTestRealtimeTransport()
        let session = AgentSession(state: state, realtime: transport, taskStore: store2)

        // Starting a fresh AgentSession increments history_session.number and hydrates AppState.notes newest-first
        XCTAssertEqual(try store2.currentSession().number, 2)
        XCTAssertEqual(state.notes.count, 2)
        XCTAssertEqual(state.notes[0].userPrompt, "第二条历史任务")
        XCTAssertEqual(state.notes[0].assistantReply, "已完成第二条")
        XCTAssertEqual(state.notes[1].userPrompt, "第一条历史任务")
        _ = session
    }

    // 7. ToolSchemas exposes search_memory & save_memory and systemPrompt instructs using them
    func testToolSchemasContainsMemoryToolsAndPromptGuidance() {
        let tools = ToolSchemas.realtimeTools()
        let byName = Dictionary(uniqueKeysWithValues: tools.compactMap { dict -> (String, [String: Any])? in
            guard let name = dict["name"] as? String else { return nil }
            return (name, dict)
        })

        let searchTool = byName["search_memory"]
        XCTAssertNotNil(searchTool)
        let searchParams = searchTool?["parameters"] as? [String: Any]
        let searchRequired = searchParams?["required"] as? [String]
        XCTAssertEqual(searchRequired, ["query"])

        let saveTool = byName["save_memory"]
        XCTAssertNotNil(saveTool)
        let saveParams = saveTool?["parameters"] as? [String: Any]
        let saveRequired = saveParams?["required"] as? [String]
        XCTAssertEqual(saveRequired, ["title", "content"])

        let prompt = ToolSchemas.systemPrompt()
        XCTAssertTrue(prompt.contains("search_memory"))
        XCTAssertTrue(prompt.contains("save_memory"))
    }

    // 8. End-to-end AgentSession lifecycle: auto memory injection, tool history, search_memory/save_memory, completion & interrupt
    @MainActor
    func testAgentSessionFullMemoryLifecycleAndTools() async throws {
        let dbURL = try makeTempDBURL()
        let store = try TaskStore(path: dbURL)

        let pastTime = Date().timeIntervalSince1970 - 1800
        let priorTask = try store.createTask(
            request: "给游梦发消息确认语音 SDK 发版时间",
            source: .voice,
            state: .done,
            appsUsed: ["Microsoft Teams"],
            summary: "已在 Microsoft Teams 找到游梦并确认发版时间",
            now: pastTime
        )
        _ = try store.saveFile(
            title: "游梦联系方式",
            content: "游梦在 Microsoft Teams 上活跃",
            ownerTaskID: priorTask.id,
            now: pastTime + 1
        )

        let transport = MemoryTestRealtimeTransport()
        let state = AppState()
        let session = AgentSession(
            state: state,
            realtime: transport,
            taskStore: store,
            captureFrameHook: { _ in makeDummyCapturedFrame() }
        )

        XCTAssertEqual(try store.currentSession().number, 1)
        XCTAssertEqual(state.notes.count, 1)

        // Submit a new text prompt mentioning 游梦 -> auto-injects memory & creates active task
        session.submitTextPrompt("给游梦发条消息说下午两点对齐")
        for _ in 0..<60 {
            let count = await transport.sentUserTexts.count
            if count > 0 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let sentTexts = await transport.sentUserTexts
        XCTAssertEqual(sentTexts.count, 1)
        XCTAssertTrue(sentTexts[0].text.contains("[Frontmost app:"))
        XCTAssertTrue(sentTexts[0].text.contains("[Relevant local memory]"))
        XCTAssertTrue(sentTexts[0].text.contains("游梦"))
        XCTAssertTrue(sentTexts[0].text.contains("Microsoft Teams"))

        let activeID = try XCTUnwrap(session.activeTaskID)
        XCTAssertNotEqual(activeID, priorTask.id)
        let activeTask = try XCTUnwrap(try store.getTask(id: activeID))
        XCTAssertEqual(activeTask.state, .active)
        XCTAssertEqual(activeTask.source, .text)
        XCTAssertNotNil(activeTask.originItemID)

        // Auto-retrieval should have refreshed priorTask.last_accessed
        let refreshedPrior = try XCTUnwrap(try store.getTask(id: priorTask.id))
        XCTAssertGreaterThan(refreshedPrior.lastAccessed, pastTime + 100)

        // Model invokes save_memory and search_memory tools during the active task
        session.dispatchEventForTesting(.functionCall(
            callID: "call_save",
            name: "save_memory",
            argumentsJSON: #"{"title":"会议对齐偏好","content":"与游梦的同步默认用 Microsoft Teams 发起"}"#
        ))
        session.dispatchEventForTesting(.functionCall(
            callID: "call_search",
            name: "search_memory",
            argumentsJSON: #"{"query":"游梦 Teams","limit":5}"#
        ))

        for _ in 0..<100 {
            let outputs = await transport.sentToolOutputs.count
            if outputs >= 2 && !session.isToolRunnerActive { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let outputs = await transport.sentToolOutputs
        XCTAssertEqual(outputs.count, 2)
        XCTAssertEqual(outputs[0].callID, "call_save")
        XCTAssertTrue(outputs[0].outputJSON.contains("\"ok\":true"))
        XCTAssertTrue(outputs[0].outputJSON.contains("file_id"))

        XCTAssertEqual(outputs[1].callID, "call_search")
        XCTAssertTrue(outputs[1].outputJSON.contains("\"ok\":true"))
        XCTAssertTrue(outputs[1].outputJSON.contains("会议对齐偏好"))
        XCTAssertTrue(outputs[1].outputJSON.contains("Microsoft Teams"))

        // Verify file_task_refs links the newly saved file to the active task
        let linkedFiles = try store.fileIDsLinkedToTask(activeID)
        XCTAssertEqual(linkedFiles.count, 1)

        // Response #1 (tool-calling response) completes -> triggers deferred response #2; task stays active
        session.dispatchEventForTesting(.responseDone)
        XCTAssertEqual(session.activeTaskID, activeID, "Task should remain active while follow-up response after tool outputs is running")

        // Response #2 delivers final assistant reply -> task transitions to done with summary + assistant_reply item
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDone("已在 Microsoft Teams 通知游梦下午两点对齐。"))
        session.dispatchEventForTesting(.responseDone)

        XCTAssertNil(session.activeTaskID)
        let finishedTask = try XCTUnwrap(try store.getTask(id: activeID))
        XCTAssertEqual(finishedTask.state, .done)
        XCTAssertEqual(finishedTask.reason, .success)
        XCTAssertNotNil(finishedTask.deactivated)
        XCTAssertEqual(finishedTask.summary, "已在 Microsoft Teams 通知游梦下午两点对齐。")

        // Verify full history item sequence recorded for this task
        let items = try store.recentHistoryItems(limit: 20)
        let kinds = items.map(\.kind)
        XCTAssertTrue(kinds.contains(.userText))
        XCTAssertTrue(kinds.contains(.command))
        XCTAssertTrue(kinds.contains(.commandResult))
        XCTAssertTrue(kinds.contains(.assistantReply))

        // Verify interrupt() marks an active task as cancelled/interrupted
        session.submitTextPrompt("第二个会被中断的任务")
        for _ in 0..<60 {
            if session.activeTaskID != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let interruptedID = try XCTUnwrap(session.activeTaskID)
        session.interrupt()
        XCTAssertNil(session.activeTaskID)
        let interruptedTask = try XCTUnwrap(try store.getTask(id: interruptedID))
        XCTAssertEqual(interruptedTask.state, .cancelled)
        XCTAssertEqual(interruptedTask.reason, .interrupted)
    }

    // 9. Voice turn persistence: speechStopped -> userTranscript(isFinal) -> assistantTextDone -> responseDone
    @MainActor
    func testAgentSessionVoiceTurnPersistenceAndErrorState() async throws {
        let dbURL = try makeTempDBURL()
        let store = try TaskStore(path: dbURL)

        let transport = MemoryTestRealtimeTransport()
        let state = AppState()
        let session = AgentSession(
            state: state,
            realtime: transport,
            taskStore: store,
            captureFrameHook: { _ in makeDummyCapturedFrame() }
        )

        session.dispatchEventForTesting(.speechStopped)
        for _ in 0..<60 {
            if session.activeTaskID != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let voiceTaskID = try XCTUnwrap(session.activeTaskID)
        session.dispatchEventForTesting(.userTranscript("帮我查一下今天的日程", isFinal: true))

        let updatedVoice = try XCTUnwrap(try store.getTask(id: voiceTaskID))
        XCTAssertEqual(updatedVoice.source, .voice)
        XCTAssertEqual(updatedVoice.request, "帮我查一下今天的日程")
        XCTAssertNotNil(updatedVoice.originItemID)

        // Realtime error marks active task as failed/error
        session.dispatchEventForTesting(.error("Simulated transport failure"))
        XCTAssertNil(session.activeTaskID)
        let failedVoice = try XCTUnwrap(try store.getTask(id: voiceTaskID))
        XCTAssertEqual(failedVoice.state, .failed)
        XCTAssertEqual(failedVoice.reason, .error)
        XCTAssertEqual(failedVoice.summary, "Simulated transport failure")
    }
}
