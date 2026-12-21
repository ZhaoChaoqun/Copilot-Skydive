import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Isolated Mock Transport for Task State Machine Tests

private actor StateMachineMockTransport: RealtimeTransport {
    struct SentText: Sendable {
        let text: String
        let triggerResponse: Bool
    }

    struct SentToolOutput: Sendable {
        let callID: String
        let outputJSON: String
    }

    var isConnected = false
    var eventHandler: (@Sendable (RealtimeEvent) -> Void)?
    var sentUserTexts: [SentText] = []
    var sentScreenCaptions: [String] = []
    var sentToolOutputs: [SentToolOutput] = []
    var createResponseCount = 0
    var cancelResponseCount = 0

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) {
        eventHandler = handler
    }

    func connect() async throws { isConnected = true }
    func disconnect() async { isConnected = false }
    func connected() async -> Bool { isConnected }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        sentUserTexts.append(SentText(text: text, triggerResponse: triggerResponse))
        if triggerResponse { createResponseCount += 1 }
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {
        sentScreenCaptions.append(caption)
    }

    func sendToolOutput(callID: String, outputJSON: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        sentToolOutputs.append(SentToolOutput(callID: callID, outputJSON: outputJSON))
        if triggerResponse { createResponseCount += 1 }
    }

    func createResponse() async throws { createResponseCount += 1 }
    func cancelResponse() async { cancelResponseCount += 1 }
}

private func makeStateMachineTestFrame() -> CapturedFrame {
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
    ctx.setFillColor(red: 0.15, green: 0.35, blue: 0.75, alpha: 1.0)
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
        thumbnail: [],
        capturedAt: CFAbsoluteTimeGetCurrent()
    )
}

final class TaskStateMachineTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("copilot-skydive-sm-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func makeStore(name: String = "primary.sqlite3") throws -> (TaskStore, URL) {
        let dbURL = tempDir.appendingPathComponent(name)
        let store = try TaskStore(path: dbURL)
        return (store, dbURL)
    }

    private func parseJSONObject(_ json: String) throws -> [String: Any] {
        let data = try XCTUnwrap(json.data(using: .utf8))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: 1. Classic Preemption & Auto-Resume (Task #66 -> #67 -> #66)

    func testClassicPreemptionDemotesActiveToQueuedAndAutoResumesOnCompletion() throws {
        let (store, _) = try makeStore()
        let sm = TaskStateMachine(store: store)

        let resA = try sm.createTask(
            title: "整理 Q3 发布清单",
            description: "在 Notes 里整理 Q3 发布清单并核对版本号",
            initialState: .active,
            preemptCurrent: true,
            now: 1000
        )
        XCTAssertEqual(resA.task.state, .active)
        XCTAssertNil(resA.preemptedTask)
        XCTAssertEqual(sm.activeTaskID, resA.task.id)

        // Task B preempts Task A
        let resB = try sm.createTask(
            title: "查明天上午十点会议",
            description: "切到 Teams 日历确认明天十点有没有冲突",
            initialState: .active,
            preemptCurrent: true,
            now: 1010
        )
        XCTAssertEqual(resB.task.state, .active)
        XCTAssertEqual(resB.preemptedTask?.id, resA.task.id)
        XCTAssertEqual(resB.preemptedTask?.state, .queued)
        XCTAssertEqual(resB.preemptedTask?.reason, .preempted)
        XCTAssertNotNil(resB.preemptedTask?.preemptedOrder)
        XCTAssertEqual(sm.activeTaskID, resB.task.id)
        XCTAssertEqual(resB.snapshot.queuedTasks.map(\.id), [resA.task.id])

        // Completing Task B automatically resumes Task A to active
        let completeB = try sm.completeTask(
            id: resB.task.id,
            state: .done,
            summary: "明天上午十点无冲突",
            now: 1020
        )
        XCTAssertEqual(completeB.completedTask.state, .done)
        XCTAssertEqual(completeB.completedTask.reason, .success)
        XCTAssertEqual(completeB.resumedTask?.id, resA.task.id)
        XCTAssertEqual(completeB.resumedTask?.state, .active)
        XCTAssertEqual(completeB.resumedTask?.reason, .resumed)
        XCTAssertEqual(sm.activeTaskID, resA.task.id)
        XCTAssertTrue(completeB.snapshot.queuedTasks.isEmpty)

        // Creating with preemptCurrent=false while A is active enqueues without interrupting A
        let resD = try sm.createTask(
            title: "稍后清理下载目录",
            initialState: .active,
            preemptCurrent: false,
            now: 1025
        )
        XCTAssertEqual(resD.task.state, .queued)
        XCTAssertNil(resD.preemptedTask)
        XCTAssertEqual(sm.activeTaskID, resA.task.id)

        // Completing A now promotes regular FIFO queued D
        let completeA = try sm.completeTask(id: resA.task.id, state: .done, summary: "清单完成", now: 1030)
        XCTAssertEqual(completeA.resumedTask?.id, resD.task.id)
        XCTAssertEqual(sm.activeTaskID, resD.task.id)
    }

    // MARK: 2. Multi-Level Nested Preemption (A -> B -> C resumes C -> B -> A)

    func testNestedMultiLevelPreemptionResumesInLIFOOrderBeforeFIFOBacklog() throws {
        let (store, _) = try makeStore()
        let sm = TaskStateMachine(store: store)

        let taskA = try sm.createTask(title: "任务 A", initialState: .active, preemptCurrent: true, now: 2000).task
        let backlog1 = try sm.createTask(title: "后台排队任务 1", initialState: .queued, now: 2001).task
        let backlog2 = try sm.createTask(title: "后台排队任务 2", initialState: .queued, now: 2002).task
        let taskB = try sm.createTask(title: "任务 B（插队 A）", initialState: .active, preemptCurrent: true, now: 2003).task
        let taskC = try sm.createTask(title: "任务 C（插队 B）", initialState: .active, preemptCurrent: true, now: 2004).task

        // Active is C; queued priority order must be [B, A, backlog1, backlog2]
        let snap1 = sm.snapshot()
        XCTAssertEqual(snap1.activeTask?.id, taskC.id)
        XCTAssertEqual(snap1.queuedTasks.map(\.id), [taskB.id, taskA.id, backlog1.id, backlog2.id])

        // Finish C -> resumes B
        let afterC = try sm.completeTask(id: taskC.id, state: .done, now: 2010)
        XCTAssertEqual(afterC.resumedTask?.id, taskB.id)
        XCTAssertEqual(afterC.snapshot.activeTask?.id, taskB.id)
        XCTAssertEqual(afterC.snapshot.queuedTasks.map(\.id), [taskA.id, backlog1.id, backlog2.id])

        // Finish B -> resumes A
        let afterB = try sm.completeTask(id: taskB.id, state: .done, now: 2020)
        XCTAssertEqual(afterB.resumedTask?.id, taskA.id)
        XCTAssertEqual(afterB.snapshot.activeTask?.id, taskA.id)
        XCTAssertEqual(afterB.snapshot.queuedTasks.map(\.id), [backlog1.id, backlog2.id])

        // Finish A -> resumes FIFO backlog1, then backlog2
        let afterA = try sm.completeTask(id: taskA.id, state: .done, now: 2030)
        XCTAssertEqual(afterA.resumedTask?.id, backlog1.id)
        let afterBacklog1 = try sm.completeTask(id: backlog1.id, state: .done, now: 2040)
        XCTAssertEqual(afterBacklog1.resumedTask?.id, backlog2.id)
        let afterBacklog2 = try sm.completeTask(id: backlog2.id, state: .done, now: 2050)
        XCTAssertNil(afterBacklog2.resumedTask)
        XCTAssertTrue(afterBacklog2.snapshot.isEmpty)
    }

    // MARK: 3. `waiting_input` Staging & Completion Lifecycle (Task #69)

    func testWaitingInputStagingBlocksAutoActivationUntilUserSuppliesContent() throws {
        let (store, _) = try makeStore()
        let sm = TaskStateMachine(store: store)

        // Create incomplete send-message task in waiting_input
        let staged = try sm.createTask(
            title: "给 Xinran 发消息",
            description: "用户说要给 Xinran 发消息，但尚未说出正文",
            initialState: .waitingInput,
            pendingInputPrompt: "等待用户说出要发送给 Xinran 的具体消息内容",
            now: 3000
        )
        XCTAssertEqual(staged.task.state, .waitingInput)
        XCTAssertEqual(staged.task.reason, .awaitingUserContent)
        XCTAssertEqual(staged.task.pendingInputPrompt, "等待用户说出要发送给 Xinran 的具体消息内容")
        XCTAssertNil(sm.activeTask)
        XCTAssertEqual(staged.snapshot.waitingInputTasks.map(\.id), [staged.task.id])

        // Record non-destructive preparation note while remaining in waiting_input
        let prepped = try sm.updateTask(
            id: staged.task.id,
            state: .waitingInput,
            description: "已打开 Microsoft Teams 并定位到 Xinran 的聊天输入框（未发送）",
            now: 3005
        )
        XCTAssertEqual(prepped.task.state, .waitingInput)
        XCTAssertTrue(prepped.task.contextNotes?.contains("未发送") == true)

        // An unrelated active task completing MUST NOT auto-activate waiting_input task
        let quick = try sm.createTask(title: "查天气", initialState: .active, now: 3010).task
        let doneQuick = try sm.completeTask(id: quick.id, state: .done, summary: "晴 22°C", now: 3015)
        XCTAssertNil(doneQuick.resumedTask)
        XCTAssertNil(sm.activeTask)
        XCTAssertEqual(sm.snapshot().waitingInputTasks.map(\.id), [staged.task.id])

        // User finally supplies message body -> transition waiting_input -> active
        let activated = try sm.updateTask(
            id: staged.task.id,
            state: .active,
            description: "消息正文：下午三点我们在三楼会议室过一下方案",
            now: 3020
        )
        XCTAssertEqual(activated.task.state, .active)
        XCTAssertEqual(activated.task.reason, .resumed)
        XCTAssertNil(activated.task.pendingInputPrompt)
        XCTAssertTrue(activated.task.request.contains("下午三点我们在三楼会议室过一下方案"))
        XCTAssertTrue(activated.task.contextNotes?.contains("已打开 Microsoft Teams") == true)
        XCTAssertTrue(activated.task.contextNotes?.contains("下午三点我们在三楼会议室过一下方案") == true)
        XCTAssertTrue(activated.snapshot.waitingInputTasks.isEmpty)
        XCTAssertEqual(sm.activeTaskID, staged.task.id)

        // Complete task as done
        let finished = try sm.completeTask(
            id: staged.task.id,
            state: .done,
            summary: "已向 Xinran 发送会议室提醒消息",
            now: 3030
        )
        XCTAssertEqual(finished.completedTask.state, .done)
        XCTAssertEqual(finished.completedTask.summary, "已向 Xinran 发送会议室提醒消息")
        XCTAssertTrue(finished.snapshot.isEmpty)
    }

    // MARK: 4. Explicit Cancellation vs Preemption Retention + Chitchat Isolation

    @MainActor
    func testExplicitCancellationVsPreemptionRetentionAndChitchatIsolation() async throws {
        // Heuristic sanity checks: real commands containing "取消" / "cancel" must NOT be misclassified
        XCTAssertTrue(TaskStateMachine.isExplicitCancellationRequest("取消"))
        XCTAssertTrue(TaskStateMachine.isExplicitCancellationRequest("算了！"))
        XCTAssertTrue(TaskStateMachine.isExplicitCancellationRequest("停下"))
        XCTAssertTrue(TaskStateMachine.isExplicitCancellationRequest("Cancel it"))
        XCTAssertTrue(TaskStateMachine.isExplicitCancelAllRequest("取消全部"))
        XCTAssertFalse(TaskStateMachine.isExplicitCancellationRequest("取消明天的产品评审会"))
        XCTAssertFalse(TaskStateMachine.isExplicitCancellationRequest("cancel tomorrow's standup meeting"))
        XCTAssertTrue(TaskStateMachine.isLikelyChitchatOrBystander("哈哈哈"))
        XCTAssertTrue(TaskStateMachine.isLikelyChitchatOrBystander("谢谢！"))
        XCTAssertTrue(TaskStateMachine.isLikelyChitchatOrBystander("哈哈谢谢"))
        XCTAssertTrue(TaskStateMachine.isLikelyChitchatOrBystander("ok, thanks!"))
        XCTAssertFalse(TaskStateMachine.isLikelyChitchatOrBystander("好的，帮我打开日历"))
        XCTAssertFalse(TaskStateMachine.isLikelyChitchatOrBystander("thanks, now open Safari"))
        XCTAssertFalse(TaskStateMachine.isLikelyChitchatOrBystander("告诉她五分钟后到"))

        let (store, _) = try makeStore()
        let transport = StateMachineMockTransport()
        let state = AppState()
        let session = AgentSession(
            state: state,
            realtime: transport,
            taskStore: store,
            captureFrameHook: { _ in makeStateMachineTestFrame() },
            frontmostAppHook: { ("Microsoft Teams", "com.microsoft.teams2", 42) }
        )

        // Turn 1: start Task A (kept in-flight without responseDone)
        session.submitTextPrompt("帮我整理本周架构评审纪要")
        try await waitUntil { await transport.sentUserTexts.count == 1 }
        let taskAID = try XCTUnwrap(session.activeTaskID)

        // Turn 2: new task arrives mid-flight -> MUST preempt Task A to queued (NOT cancel!)
        session.submitTextPrompt("先帮我查一下明天上午十点有没有会")
        try await waitUntil { await transport.sentUserTexts.count == 2 }
        let taskBID = try XCTUnwrap(session.activeTaskID)
        XCTAssertNotEqual(taskAID, taskBID)

        let storedAWhilePreempted = try XCTUnwrap(try store.getTask(id: taskAID))
        XCTAssertEqual(storedAWhilePreempted.state, .queued, "Preempting mid-task must queue Task A rather than cancelling it")
        XCTAssertEqual(storedAWhilePreempted.reason, .preempted)

        // Verify Task State Snapshot was injected into Turn 2's prompt
        let sent2 = await transport.sentUserTexts[1].text
        XCTAssertTrue(sent2.contains("[Task State Snapshot]"))
        XCTAssertTrue(sent2.contains("ACTIVE #\(taskBID)"))
        XCTAssertTrue(sent2.contains("#\(taskAID) [preempted]"))

        // Turn 2 finishes -> Task B done & Task A automatically resumes to active!
        session.dispatchEventForTesting(.assistantTextDone("明天上午十点空闲"))
        session.dispatchEventForTesting(.responseDone)

        let storedB = try XCTUnwrap(try store.getTask(id: taskBID))
        let storedAResumed = try XCTUnwrap(try store.getTask(id: taskAID))
        XCTAssertEqual(storedB.state, .done)
        XCTAssertEqual(storedAResumed.state, .active)
        XCTAssertEqual(storedAResumed.reason, .resumed)
        XCTAssertEqual(session.activeTaskID, taskAID)
        XCTAssertEqual(state.activeTask?.id, taskAID)
        XCTAssertTrue(state.queuedTasks.isEmpty)

        // Stage a waiting_input task alongside active Task A
        let waitingTask = try session.taskStateMachine.createTask(
            title: "给 Xinran 发消息",
            initialState: .waitingInput,
            pendingInputPrompt: "等待正文"
        ).task

        // Turn 3: bystander chitchat MUST NOT preempt, cancel, or create junk tasks
        let taskCountBeforeChitchat = try store.recentTasks(limit: 50).count
        session.submitTextPrompt("哈哈谢谢")
        try await waitUntil { await transport.sentUserTexts.count == 3 }
        session.dispatchEventForTesting(.assistantTextDone("不客气"))
        session.dispatchEventForTesting(.responseDone)

        XCTAssertEqual(try store.recentTasks(limit: 50).count, taskCountBeforeChitchat, "Chitchat must not create a new task")
        XCTAssertEqual(try store.getTask(id: taskAID)?.state, .active, "Chitchat must preserve active task")
        XCTAssertEqual(try store.getTask(id: waitingTask.id)?.state, .waitingInput, "Chitchat must preserve waiting_input task")

        // Turn 4: explicit cancellation cancels Task A with user_cancelled (without touching waiting_input unless targeted)
        session.submitTextPrompt("算了")
        try await waitUntil { await transport.sentUserTexts.count == 4 }
        session.dispatchEventForTesting(.assistantTextDone("好的，已取消当前任务"))
        session.dispatchEventForTesting(.responseDone)

        let storedACancelled = try XCTUnwrap(try store.getTask(id: taskAID))
        XCTAssertEqual(storedACancelled.state, .cancelled)
        XCTAssertEqual(storedACancelled.reason, .userCancelled)
        XCTAssertNil(session.activeTaskID)
        XCTAssertEqual(try store.getTask(id: waitingTask.id)?.state, .waitingInput)
        // Ensure no bogus task was created for "算了"
        XCTAssertEqual(try store.recentTasks(limit: 50).count, taskCountBeforeChitchat)
    }

    // MARK: 5. Model Tool Calls (`task_create`/`task_update`/`task_complete`/`task_list`) + SQLite Reopen Persistence

    @MainActor
    func testModelTaskToolsDriveStateMachineSyncUIAndPersistAcrossSQLiteReopen() async throws {
        // Verify schemas and system prompt declare all 4 tools & rules
        let toolNames = Set(ToolSchemas.realtimeTools().compactMap { $0["name"] as? String })
        XCTAssertTrue(toolNames.contains("task_create"))
        XCTAssertTrue(toolNames.contains("task_update"))
        XCTAssertTrue(toolNames.contains("task_complete"))
        XCTAssertTrue(toolNames.contains("task_list"))

        let prompt = ToolSchemas.systemPrompt()
        XCTAssertTrue(prompt.contains("task_create"))
        XCTAssertTrue(prompt.contains("task_update"))
        XCTAssertTrue(prompt.contains("task_complete"))
        XCTAssertTrue(prompt.contains("task_list"))
        XCTAssertTrue(prompt.contains("waiting_input"))

        let (store, dbURL) = try makeStore()
        let transport = StateMachineMockTransport()
        let state = AppState()
        let session = AgentSession(
            state: state,
            realtime: transport,
            taskStore: store,
            captureFrameHook: { _ in makeStateMachineTestFrame() },
            frontmostAppHook: { ("Microsoft Teams", "com.microsoft.teams2", 42) }
        )

        // 1. Model calls task_create for Task A (active)
        session.dispatchEventForTesting(.functionCall(
            callID: "tc_create_a",
            name: "task_create",
            argumentsJSON: #"{"title":"撰写周报","description":"汇总本周研发进展","state":"active"}"#
        ))
        try await waitUntil { await transport.sentToolOutputs.count == 1 }
        let outA = try parseJSONObject(await transport.sentToolOutputs[0].outputJSON)
        XCTAssertEqual(outA["ok"] as? Bool, true)
        let taskADict = try XCTUnwrap(outA["task"] as? [String: Any])
        let taskAID = try XCTUnwrap((taskADict["id"] as? NSNumber)?.int64Value)
        XCTAssertEqual(taskADict["state"] as? String, "active")
        XCTAssertEqual(state.activeTask?.id, taskAID)

        // 2. Model calls task_create for Task B (active, preempt_current=true) -> A becomes queued
        session.dispatchEventForTesting(.functionCall(
            callID: "tc_create_b",
            name: "task_create",
            argumentsJSON: #"{"title":"确认下午会议室","description":"查看 Teams 会议室预约","state":"active","preempt_current":true}"#
        ))
        try await waitUntil { await transport.sentToolOutputs.count == 2 }
        let outB = try parseJSONObject(await transport.sentToolOutputs[1].outputJSON)
        XCTAssertEqual(outB["ok"] as? Bool, true)
        let taskBDict = try XCTUnwrap(outB["task"] as? [String: Any])
        let taskBID = try XCTUnwrap((taskBDict["id"] as? NSNumber)?.int64Value)
        let preemptedDict = try XCTUnwrap(outB["preempted_task"] as? [String: Any])
        XCTAssertEqual((preemptedDict["id"] as? NSNumber)?.int64Value, taskAID)
        XCTAssertEqual(preemptedDict["state"] as? String, "queued")
        XCTAssertEqual(state.activeTask?.id, taskBID)
        XCTAssertEqual(state.queuedTasks.map(\.id), [taskAID])
        XCTAssertTrue(state.taskStatusSummary.contains("排队 1"))

        // 3. Model calls task_create for Task C (waiting_input)
        session.dispatchEventForTesting(.functionCall(
            callID: "tc_create_c",
            name: "task_create",
            argumentsJSON: #"{"title":"给 Xinran 发消息","description":"等待正文","state":"waiting_input","pending_input_prompt":"等待用户说出消息正文"}"#
        ))
        try await waitUntil { await transport.sentToolOutputs.count == 3 }
        let outC = try parseJSONObject(await transport.sentToolOutputs[2].outputJSON)
        let taskCDict = try XCTUnwrap(outC["task"] as? [String: Any])
        let taskCID = try XCTUnwrap((taskCDict["id"] as? NSNumber)?.int64Value)
        XCTAssertEqual(taskCDict["state"] as? String, "waiting_input")
        XCTAssertEqual(state.waitingInputTasks.map(\.id), [taskCID])

        // 4. Model calls task_list(include_completed: false) -> sees all 3 open tasks
        session.dispatchEventForTesting(.functionCall(
            callID: "tc_list_open",
            name: "task_list",
            argumentsJSON: #"{"include_completed":false}"#
        ))
        try await waitUntil { await transport.sentToolOutputs.count == 4 }
        let outList = try parseJSONObject(await transport.sentToolOutputs[3].outputJSON)
        XCTAssertEqual(outList["ok"] as? Bool, true)
        XCTAssertEqual((outList["count"] as? NSNumber)?.intValue, 3)

        // 5. Model calls task_complete for Task B -> returns resumed_task = Task A and updates AppState
        session.dispatchEventForTesting(.functionCall(
            callID: "tc_complete_b",
            name: "task_complete",
            argumentsJSON: #"{"task_id":\#(taskBID),"state":"done","summary":"会议室已确认在 B302"}"#
        ))
        try await waitUntil { await transport.sentToolOutputs.count == 5 }
        let outCompleteB = try parseJSONObject(await transport.sentToolOutputs[4].outputJSON)
        XCTAssertEqual(outCompleteB["ok"] as? Bool, true)
        let resumedDict = try XCTUnwrap(outCompleteB["resumed_task"] as? [String: Any])
        XCTAssertEqual((resumedDict["id"] as? NSNumber)?.int64Value, taskAID)
        XCTAssertEqual(resumedDict["state"] as? String, "active")
        XCTAssertEqual(resumedDict["reason"] as? String, "resumed")
        XCTAssertNotNil(outCompleteB["resumed_message"] as? String)
        XCTAssertEqual(session.activeTaskID, taskAID)
        XCTAssertEqual(state.activeTask?.id, taskAID)
        XCTAssertTrue(state.queuedTasks.isEmpty)

        // End of model turn: because task tools were invoked, resumed Task A and waiting_input Task C MUST remain open!
        session.dispatchEventForTesting(.assistantTextDone("会议室已确认，下面继续撰写周报。"))
        session.dispatchEventForTesting(.responseDone)
        XCTAssertEqual(try store.getTask(id: taskAID)?.state, .active)
        XCTAssertEqual(try store.getTask(id: taskCID)?.state, .waitingInput)

        // 6. User supplies Xinran message body -> model calls task_update on C to active (preempts A) then task_complete on C (re-resumes A!)
        session.dispatchEventForTesting(.functionCall(
            callID: "tc_update_c",
            name: "task_update",
            argumentsJSON: #"{"task_id":\#(taskCID),"state":"active","description":"正文：明天上午十点准时评审"}"#
        ))
        try await waitUntil { await transport.sentToolOutputs.count == 6 }
        let outUpdateC = try parseJSONObject(await transport.sentToolOutputs[5].outputJSON)
        XCTAssertEqual(outUpdateC["ok"] as? Bool, true)
        XCTAssertEqual((outUpdateC["task"] as? [String: Any])?["state"] as? String, "active")
        XCTAssertEqual(((outUpdateC["preempted_task"] as? [String: Any])?["id"] as? NSNumber)?.int64Value, taskAID)

        session.dispatchEventForTesting(.functionCall(
            callID: "tc_complete_c",
            name: "task_complete",
            argumentsJSON: #"{"task_id":\#(taskCID),"state":"done","summary":"已向 Xinran 发送评审时间提醒"}"#
        ))
        try await waitUntil { await transport.sentToolOutputs.count == 7 }
        let outCompleteC = try parseJSONObject(await transport.sentToolOutputs[6].outputJSON)
        XCTAssertEqual(((outCompleteC["resumed_task"] as? [String: Any])?["id"] as? NSNumber)?.int64Value, taskAID)

        // 7. Reopen SQLite from disk and verify complete persistence across restart
        let reopenedStore = try TaskStore(path: dbURL)
        let reopenedSM = TaskStateMachine(store: reopenedStore)
        let persistedSnap = reopenedSM.snapshot()
        XCTAssertEqual(persistedSnap.activeTask?.id, taskAID)
        XCTAssertEqual(persistedSnap.activeTask?.reason, .resumed)
        XCTAssertTrue(persistedSnap.waitingInputTasks.isEmpty)
        XCTAssertTrue(persistedSnap.queuedTasks.isEmpty)

        let persistedB = try XCTUnwrap(try reopenedStore.getTask(id: taskBID))
        XCTAssertEqual(persistedB.state, .done)
        XCTAssertEqual(persistedB.summary, "会议室已确认在 B302")

        let persistedC = try XCTUnwrap(try reopenedStore.getTask(id: taskCID))
        XCTAssertEqual(persistedC.state, .done)
        XCTAssertEqual(persistedC.summary, "已向 Xinran 发送评审时间提醒")
        XCTAssertTrue(persistedC.request.contains("明天上午十点准时评审"))
        XCTAssertTrue(persistedC.contextNotes?.contains("明天上午十点准时评审") == true)

        let allWithCompleted = try reopenedSM.listTasks(includeCompleted: true)
        XCTAssertEqual(allWithCompleted.count, 3)
    }

    // MARK: 6. `snapshotSummaryForPrompt()` Output Formatting

    func testSnapshotSummaryForPromptFormatsActiveWaitingAndQueuedCleanly() throws {
        let (store, _) = try makeStore()
        let sm = TaskStateMachine(store: store)

        // Empty store returns empty string (no wasted prompt tokens)
        XCTAssertEqual(sm.snapshotSummaryForPrompt(), "")

        let tA = try sm.createTask(
            title: "整理发布说明",
            description: "收集 v2.4 PR 变更并生成发布说明",
            initialState: .active,
            now: 4000
        ).task
        let tQueueRegular = try sm.createTask(
            title: "清理测试截图",
            description: "删除 /tmp 下的临时截图",
            initialState: .queued,
            now: 4001
        ).task
        let tWait = try sm.createTask(
            title: "给 Xinran 发消息",
            description: "发消息给 Xinran",
            initialState: .waitingInput,
            pendingInputPrompt: "缺少消息正文，切勿提前发送",
            contextNotes: "已定位到 Teams 聊天窗口",
            now: 4002
        ).task
        let tB = try sm.createTask(
            title: "核对明日日程",
            description: "检查明天上午日程冲突",
            initialState: .active,
            preemptCurrent: true,
            now: 4003
        ).task

        let summary = sm.snapshotSummaryForPrompt()
        XCTAssertTrue(summary.hasPrefix("[Task State Snapshot]"))
        XCTAssertTrue(summary.contains("- ACTIVE #\(tB.id): 核对明日日程"))
        XCTAssertTrue(summary.contains("- WAITING_INPUT (1)"))
        XCTAssertTrue(summary.contains("DO NOT send/submit/execute irreversible actions"))
        XCTAssertTrue(summary.contains("#\(tWait.id): 给 Xinran 发消息"))
        XCTAssertTrue(summary.contains("awaiting: 缺少消息正文，切勿提前发送"))
        XCTAssertTrue(summary.contains("notes: 已定位到 Teams 聊天窗口"))
        XCTAssertTrue(summary.contains("- QUEUED (2, auto-resume order, next=#\(tA.id)):"))
        XCTAssertTrue(summary.contains("1. #\(tA.id) [preempted]: 整理发布说明"))
        XCTAssertTrue(summary.contains("2. #\(tQueueRegular.id) [queued]: 清理测试截图"))

        // Verify preempted task appears strictly before regular queued task in the rendered text
        let rangePreempted = try XCTUnwrap(summary.range(of: "#\(tA.id) [preempted]"))
        let rangeRegular = try XCTUnwrap(summary.range(of: "#\(tQueueRegular.id) [queued]"))
        XCTAssertLessThan(rangePreempted.lowerBound, rangeRegular.lowerBound)
    }

    // MARK: - Async Wait Helper

    @MainActor
    private func waitUntil(
        timeoutSeconds: TimeInterval = 3.0,
        condition: @escaping () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTFail("Timed out waiting for async condition after \(timeoutSeconds)s")
    }
}
