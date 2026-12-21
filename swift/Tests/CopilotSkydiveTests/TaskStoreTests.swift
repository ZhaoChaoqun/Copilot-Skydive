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
        XCTAssertEqual(tables, ["state", "tasks"])

        let indexes = try store.schemaIndexNames()
        XCTAssertTrue(indexes.contains("task_wire_sizes"))

        let state = try store.storeState()
        XCTAssertEqual(state.nextTaskID, 1)
        XCTAssertFalse(state.writerEpoch.isEmpty)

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

        let recent = try store.recentTasks(limit: 10)
        XCTAssertEqual(recent.map(\.id), [task3.id, task2.id, task1.id])

        try store.deleteTask(id: task3.id)
        XCTAssertNil(try store.getTask(id: task3.id))
    }

    // 3. Reopen persistence across app restarts + AppState.notes hydration
    @MainActor
    func testPersistenceAcrossReopenAndAppStateNotesHydration() throws {
        let dbURL = try makeTempDBURL()
        let t0 = 1_700_400_000.0

        do {
            let store1 = try TaskStore(path: dbURL)
            let task1 = try store1.createTask(request: "第一条历史任务", source: .text, state: .done, summary: "已完成第一条", now: t0 + 1)
            let task2 = try store1.createTask(request: "第二条历史任务", source: .voice, state: .done, summary: "已完成第二条", now: t0 + 10)
            XCTAssertEqual(task1.id, 1)
            XCTAssertEqual(task2.id, 2)
        }

        // Reopen database in a fresh TaskStore instance (simulating app restart)
        let store2 = try TaskStore(path: dbURL)
        XCTAssertEqual(try store2.storeState().nextTaskID, 3)

        let state = AppState()
        XCTAssertTrue(state.notes.isEmpty)
        let transport = MemoryTestRealtimeTransport()
        let session = AgentSession(state: state, realtime: transport, taskStore: store2)

        // Starting a fresh AgentSession hydrates AppState.notes newest-first
        XCTAssertEqual(state.notes.count, 2)
        XCTAssertEqual(state.notes[0].userPrompt, "第二条历史任务")
        XCTAssertEqual(state.notes[0].assistantReply, "已完成第二条")
        XCTAssertEqual(state.notes[1].userPrompt, "第一条历史任务")
        _ = session
    }

    // 4. SkydiveWire exposes VFS read_memory & patch_memory (old TaskStore search_memory/save_memory purged)
    func testToolSchemasContainsMemoryToolsAndPromptGuidance() {
        let supported = SkydiveWire.supportedToolNames
        XCTAssertFalse(supported.contains("search_memory"))
        XCTAssertFalse(supported.contains("save_memory"))
        XCTAssertTrue(supported.contains("read_memory"))
        XCTAssertTrue(supported.contains("patch_memory"))

        let prompt = ToolSchemas.systemPrompt()
        XCTAssertTrue(prompt.contains("read_memory"))
        XCTAssertTrue(prompt.contains("patch_memory"))
    }

    // 5. End-to-end AgentSession lifecycle: VFS memory tools, TaskStore active -> done, and interrupt -> cancelled
    @MainActor
    func testAgentSessionFullMemoryLifecycleAndTools() async throws {
        let dbURL = try makeTempDBURL()
        let store = try TaskStore(path: dbURL)
        let vfsDir = dbURL.deletingLastPathComponent().appendingPathComponent("vfs", isDirectory: true)
        let vfs = VFSMemoryStore(rootDirectory: vfsDir)
        try await vfs.write(.memory, content: "游梦平时在 Microsoft Teams 上活跃")

        let pastTime = Date().timeIntervalSince1970 - 1800
        let priorTask = try store.createTask(
            request: "给游梦发消息确认语音 SDK 发版时间",
            source: .voice,
            state: .done,
            appsUsed: ["Microsoft Teams"],
            summary: "已在 Microsoft Teams 找到游梦并确认发版时间",
            now: pastTime
        )

        let transport = MemoryTestRealtimeTransport()
        let state = AppState()
        let session = AgentSession(
            state: state,
            config: EnvConfig(values: [:]),
            realtime: transport,
            taskStore: store,
            vfsMemory: vfs,
            autoSessionRecording: false,
            captureFrameHook: { _ in makeDummyCapturedFrame() }
        )

        XCTAssertEqual(state.notes.count, 1)

        // Submit a new text prompt -> creates active task in TaskStore
        session.submitTextPrompt("给游梦发条消息说下午两点对齐")
        for _ in 0..<60 {
            let count = await transport.sentUserTexts.count
            if count > 0 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let sentTexts = await transport.sentUserTexts
        XCTAssertEqual(sentTexts.count, 1)
        XCTAssertTrue(sentTexts[0].text.contains("[Frontmost app:"))

        let activeID = try XCTUnwrap(session.activeTaskID)
        XCTAssertNotEqual(activeID, priorTask.id)
        let activeTask: TaskRecord = try XCTUnwrap(try store.getTask(id: activeID))
        XCTAssertEqual(activeTask.state, .active)
        XCTAssertEqual(activeTask.source, .text)

        // Model invokes patch_memory and read_memory tools via Skydive-Wire during the active task
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("patch_memory file=preferences.md mode=append content=\"与游梦的同步默认用 Microsoft Teams 发起\"\n"))
        session.dispatchEventForTesting(.assistantTextDelta("read_memory preferences.md\n"))
        session.dispatchEventForTesting(.responseDone)

        for _ in 0..<100 {
            let count = await transport.sentUserTexts.count
            if count >= 2 && !session.isToolRunnerActive { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let textsAfterTools = await transport.sentUserTexts
        XCTAssertEqual(textsAfterTools.count, 2)
        let continuation = textsAfterTools[1].text
        XCTAssertTrue(continuation.hasPrefix("[WIRE_RESULTS]"))
        XCTAssertTrue(continuation.contains("patch_memory"))
        XCTAssertTrue(continuation.contains("read_memory"))
        XCTAssertTrue(continuation.contains("\"ok\":true"))
        XCTAssertTrue(continuation.contains("Microsoft Teams"))
        XCTAssertEqual(session.activeTaskID, activeID, "Task should remain active while continuation runs")

        // Response #2 delivers final assistant reply -> task transitions to done with summary
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("say \"已在 Microsoft Teams 通知游梦下午两点对齐。\"\ndone\n"))
        session.dispatchEventForTesting(.responseDone)

        XCTAssertNil(session.activeTaskID)
        let finishedTask: TaskRecord = try XCTUnwrap(try store.getTask(id: activeID))
        XCTAssertEqual(finishedTask.state, .done)
        XCTAssertEqual(finishedTask.reason, .success)
        XCTAssertNotNil(finishedTask.deactivated)
        XCTAssertEqual(finishedTask.summary, "已在 Microsoft Teams 通知游梦下午两点对齐。")

        // Verify interrupt() marks an active task as cancelled/interrupted
        session.submitTextPrompt("第二个会被中断的任务")
        for _ in 0..<60 {
            if session.activeTaskID != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let interruptedID = try XCTUnwrap(session.activeTaskID)
        session.interrupt()
        XCTAssertNil(session.activeTaskID)
        let interruptedTask: TaskRecord = try XCTUnwrap(try store.getTask(id: interruptedID))
        XCTAssertEqual(interruptedTask.state, .cancelled)
        XCTAssertEqual(interruptedTask.reason, .interrupted)
    }

    // 6. Voice turn persistence: speechStopped -> userTranscript(isFinal) -> error
    @MainActor
    func testAgentSessionVoiceTurnPersistenceAndErrorState() async throws {
        let dbURL = try makeTempDBURL()
        let store = try TaskStore(path: dbURL)

        let transport = MemoryTestRealtimeTransport()
        let state = AppState()
        let session = AgentSession(
            state: state,
            config: EnvConfig(values: [:]),
            realtime: transport,
            taskStore: store,
            autoSessionRecording: false,
            captureFrameHook: { _ in makeDummyCapturedFrame() }
        )

        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.userTranscript("帮我查一下今天的日程", isFinal: true))
        for _ in 0..<60 {
            if session.activeTaskID != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let voiceTaskID = try XCTUnwrap(session.activeTaskID)

        let updatedVoice = try XCTUnwrap(try store.getTask(id: voiceTaskID))
        XCTAssertEqual(updatedVoice.source, .voice)
        XCTAssertEqual(updatedVoice.request, "帮我查一下今天的日程")

        // Realtime error marks active task as failed/error
        session.dispatchEventForTesting(.error("Simulated transport failure"))
        XCTAssertNil(session.activeTaskID)
        let failedVoice = try XCTUnwrap(try store.getTask(id: voiceTaskID))
        XCTAssertEqual(failedVoice.state, .failed)
        XCTAssertEqual(failedVoice.reason, .error)
        XCTAssertEqual(failedVoice.summary, "Simulated transport failure")
    }
}
