import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Test Support Doubles

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int = 0

    func next() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }

    var count: Int {
        lock.withLock { value }
    }
}

private final class LockedCollector<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Value] = []

    func append(_ value: Value) {
        lock.withLock { storage.append(value) }
    }

    var values: [Value] {
        lock.withLock { storage }
    }

    var count: Int {
        lock.withLock { storage.count }
    }
}

private actor ScriptedMemoryTransport: RealtimeTransport {
    private var handler: (@Sendable (RealtimeEvent) -> Void)?
    private(set) var sentUserMessages: [String] = []
    private(set) var syncGeometryCalls: Int = 0
    private var scriptedReplies: [String]

    init(scriptedReplies: [String] = []) {
        self.scriptedReplies = scriptedReplies
    }

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {
        self.handler = handler
    }

    func connect() async throws {
        handler?(.connected(backend: "ScriptedMemoryTransport"))
    }

    func disconnect() async {}
    func connected() async -> Bool { true }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        sentUserMessages.append(text)
        if triggerResponse {
            emitNextReply()
        }
    }

    func sendUserText(_ text: String, attachedImages: [ScreenImageAttachment], triggerResponse: Bool) async throws {
        sentUserMessages.append(text)
        if triggerResponse {
            emitNextReply()
        }
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func createResponse() async throws {}
    func cancelResponse() async {}

    @discardableResult
    func syncPictureGeometry(
        pictureWidth: Int,
        pictureHeight: Int,
        displayPointsPerPixel: Double,
        cursorSpeedPreset: CursorSpeedPreset
    ) async -> Int? {
        syncGeometryCalls += 1
        return 1024
    }

    private func emitNextReply() {
        let reply = scriptedReplies.isEmpty ? "stop\n" : scriptedReplies.removeFirst()
        let h = handler
        Task {
            h?(.responseCreated)
            h?(.assistantTextDelta(reply))
            h?(.assistantTextDone(reply))
            h?(.responseDone)
        }
    }
}

// MARK: - Cross-Session Memory Closed-Loop Tests

final class MemoryClosedLoopTests: XCTestCase {
    private var tempRoot: URL!
    private var legacyTempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-memory-closed-loop-\(UUID().uuidString)", isDirectory: true)
        tempRoot = base.appendingPathComponent("primary-vfs", isDirectory: true)
        legacyTempRoot = base.appendingPathComponent("legacy-vfs", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot.deletingLastPathComponent())
        }
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    @MainActor
    private func makeIsolatedAppState() throws -> (state: AppState, cleanup: () -> Void) {
        let suiteName = "skydive.memory.test.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let state = AppState(cursorSpeedPreset: .balanced, userDefaults: defaults)
        return (state, { defaults.removePersistentDomain(forName: suiteName) })
    }

    private func makeSyntheticFrame(width: Int = 1056, height: Int = 594) throws -> CapturedFrame {
        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: cs,
                bitmapInfo: bitmapInfo
            )
        )
        ctx.setFillColor(red: 0.15, green: 0.15, blue: 0.15, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let img = try XCTUnwrap(ctx.makeImage())
        let geom = DisplayGeometry(
            displayID: 101,
            originX: 0,
            originY: 0,
            screenWidth: 1584,
            screenHeight: 891,
            imageWidth: width,
            imageHeight: height,
            backingScaleFactor: 2.0
        )
        return CapturedFrame(
            cgImage: img,
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            geometry: geom,
            thumbnail: [UInt8](repeating: 38, count: 640),
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    private func makeSSEStreamResponse(responseID: String, text: String) -> ResponsesHTTPStreamResponse {
        let createdJSON = "{\"type\":\"response.created\",\"response\":{\"id\":\"\(responseID)\"}}"
        let escapedText = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        let deltaJSON = "{\"type\":\"response.output_text.delta\",\"delta\":\"\(escapedText)\"}"
        let doneJSON = "{\"type\":\"response.output_text.done\",\"text\":\"\(escapedText)\"}"
        let completedJSON = "{\"type\":\"response.completed\",\"response\":{\"id\":\"\(responseID)\",\"status\":\"completed\",\"usage\":{\"input_tokens\":100,\"output_tokens\":10,\"input_tokens_details\":{\"cached_tokens\":80}}}}"
        let payload = [
            "event: response.created\ndata: \(createdJSON)\n\n",
            "event: response.output_text.delta\ndata: \(deltaJSON)\n\n",
            "event: response.output_text.done\ndata: \(doneJSON)\n\n",
            "event: response.completed\ndata: \(completedJSON)\n\n",
            "data: [DONE]\n\n"
        ].joined()
        let data = Data(payload.utf8)
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            continuation.yield(data)
            continuation.finish()
        }
        return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
    }

    private func makeConsolidatorResponsesJSON(patchJSON: String) throws -> Data {
        let envelope: [String: Any] = [
            "id": "resp_consolidate_1",
            "status": "completed",
            "output_text": patchJSON
        ]
        return try JSONSerialization.data(withJSONObject: envelope, options: [])
    }

    private func waitUntil(
        timeoutSeconds: TimeInterval = 3.0,
        pollNs: UInt64 = 10_000_000,
        condition: @escaping () async -> Bool
    ) async -> Bool {
        let deadline = CFAbsoluteTimeGetCurrent() + timeoutSeconds
        while CFAbsoluteTimeGetCurrent() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: pollNs)
        }
        return await condition()
    }

    // MARK: - 1. L1 Storage, Snapshot Budgeting, Legacy Fallback & Structured Helpers

    func testLongTermSnapshotExcludesNotesEnforces1800CharCapAndSupportsLegacyFallback() async throws {
        // Default root directory moved to ~/Library/Application Support/CopilotSkydive/vfs
        XCTAssertTrue(
            VFSMemoryStore.defaultRootDirectory.path.hasSuffix("Application Support/CopilotSkydive/vfs"),
            "Default VFS root should live in Application Support/CopilotSkydive/vfs"
        )
        XCTAssertTrue(
            VFSMemoryStore.legacyRootDirectory.path.hasSuffix(".copilot-skydive/vfs")
        )

        // Brand-new empty store returns "" (0 tokens) and omits ## User Memory section.
        let emptyStore = VFSMemoryStore(rootDirectory: tempRoot, legacyFallbackDirectory: legacyTempRoot)
        let emptySnap = await emptyStore.renderLongTermMemorySnapshot()
        XCTAssertEqual(emptySnap, "")
        XCTAssertEqual(emptyStore.readLongTermMemorySnapshotSync(), "")
        let promptWithoutMemory = SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(memorySnapshot: emptySnap)
        )
        XCTAssertFalse(promptWithoutMemory.contains("## User Memory"))

        // Transparent read fallback from legacy directory when primary doesn't exist yet.
        try FileManager.default.createDirectory(at: legacyTempRoot, withIntermediateDirectories: true)
        try "- Legacy contact: Zheng Niu (牛争)\n".write(
            to: legacyTempRoot.appendingPathComponent("memory.md"),
            atomically: true,
            encoding: .utf8
        )
        let fallbackSnap = emptyStore.readLongTermMemorySnapshotSync()
        XCTAssertTrue(fallbackSnap.contains("Legacy contact: Zheng Niu (牛争)"))

        // Writing bulky notes.md must NEVER appear in renderLongTermMemorySnapshot.
        try await emptyStore.write(.notes, content: String(repeating: "scratchpad ", count: 300))
        let snapWithNotes = await emptyStore.renderLongTermMemorySnapshot()
        XCTAssertFalse(snapWithNotes.contains("scratchpad"))
        XCTAssertTrue(snapWithNotes.contains("Legacy contact: Zheng Niu (牛争)"))

        // Deleting in primary overrides legacy transparently (zero resurrection from legacy).
        try await emptyStore.delete(.memory)
        let afterDelete = await emptyStore.renderLongTermMemorySnapshot()
        XCTAssertEqual(afterDelete, "")

        // Hard 1800-char ceiling enforced across large memory.md + preferences.md.
        let bigMemory = (0..<80).map { "- Durable project fact #\($0): keep concise structured notes for workspace \($0)" }.joined(separator: "\n")
        let bigPrefs = (0..<50).map { "- User preference #\($0): apply consistent formatting rule \($0)" }.joined(separator: "\n")
        try await emptyStore.write(.memory, content: bigMemory)
        try await emptyStore.write(.preferences, content: bigPrefs)

        let bounded = await emptyStore.renderLongTermMemorySnapshot(maxTotalChars: 1800)
        XCTAssertLessThanOrEqual(bounded.count, 1800, "Snapshot must strictly respect maxTotalChars <= 1800")
        XCTAssertTrue(bounded.contains("### General Memory (memory.md)"))
        XCTAssertTrue(bounded.contains("### User Preferences (preferences.md)"))
    }

    func testVFSStructuredBulletHelpersDeduplicateDeleteAndEnforceCap() async throws {
        let store = VFSMemoryStore(rootDirectory: tempRoot)

        let added1 = try await store.upsertEntries(
            ["- Contact: Zheng Niu (牛争)", "Contact: zheng niu (牛争)", "  * Prefer concise Chinese replies  "],
            in: .memory,
            maxEntries: 60
        )
        XCTAssertEqual(added1, ["Contact: Zheng Niu (牛争)", "Prefer concise Chinese replies"])

        let entries = await store.readEntries(from: .memory)
        XCTAssertEqual(entries, ["Contact: Zheng Niu (牛争)", "Prefer concise Chinese replies"])

        // Delete by index persists atomically.
        let removed = try await store.deleteEntry(at: 0, in: .memory)
        XCTAssertEqual(removed, "Contact: Zheng Niu (牛争)")
        let afterDelete = await store.readEntries(from: .memory)
        XCTAssertEqual(afterDelete, ["Prefer concise Chinese replies"])

        // Enforce entry cap cleanly (keeping newest entries).
        let many = (1...75).map { "Fact number \($0)" }
        _ = try await store.upsertEntries(many, in: .memory, maxEntries: 60)
        let capped = await store.readEntries(from: .memory)
        XCTAssertEqual(capped.count, 60)
        XCTAssertEqual(capped.last, "Fact number 75")
    }

    // MARK: - 2. Read Path & Prompt Cache Safety (Tier-1 Frozen + Tier-2 Incremental)

    @MainActor
    func testTier1FrozenSnapshotPreservedAcrossSyncPictureGeometryAndMidSessionWritesNeverBustPromptCache() async throws {
        let store = VFSMemoryStore(rootDirectory: tempRoot)
        try await store.write(.memory, content: "- Contact: Zheng Niu (牛争) — search \"Zheng Niu\"\n")
        try await store.write(.preferences, content: "- Reply concisely in Simplified Chinese\n")

        let capturedRequests = LockedCollector<[String: Any]>()
        let turnCounter = LockedCounter()
        let responsesClient = ResponsesClient(
            config: EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://unit.openai.azure.com", "AZURE_OPENAI_API_KEY": "test-key"]),
            telemetry: TelemetryLogger(enabledOverride: false),
            vfsMemory: store,
            headersProviderOverride: { ["api-key": "test-key"] },
            streamExecutorOverride: { request in
                if let body = request.httpBody,
                   let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                    capturedRequests.append(json)
                }
                let seq = turnCounter.next()
                return self.makeSSEStreamResponse(responseID: "resp_turn_\(seq)", text: "stop\n")
            }
        )

        let transport = ResponsesVoiceDirectTransport(
            config: EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://unit.openai.azure.com", "AZURE_OPENAI_API_KEY": "test-key"]),
            telemetry: TelemetryLogger(enabledOverride: false),
            vfsMemory: store,
            responsesClient: responsesClient
        )

        // 1. Startup snapshot present immediately in Tier-1 instructions.
        let initialInstructions = await responsesClient.conversationSnapshot().instructions
        XCTAssertTrue(initialInstructions.contains("## User Memory (Persistent Cross-Session)"))
        XCTAssertTrue(initialInstructions.contains("Zheng Niu (牛争)"))
        XCTAssertTrue(initialInstructions.contains("Reply concisely in Simplified Chinese"))

        // 2. Turn 1 syncPictureGeometry MUST preserve ## User Memory!
        _ = await transport.syncPictureGeometry(
            pictureWidth: 1056,
            pictureHeight: 594,
            displayPointsPerPixel: 1.5,
            cursorSpeedPreset: .balanced
        )
        let afterSyncInstructions = await responsesClient.conversationSnapshot().instructions
        XCTAssertEqual(afterSyncInstructions, initialInstructions, "syncPictureGeometry must keep Tier-1 byte-identical for KV cache stability")
        XCTAssertFalse(afterSyncInstructions.contains("1056x594"))
        XCTAssertTrue(
            afterSyncInstructions.contains("## User Memory (Persistent Cross-Session)")
                && afterSyncInstructions.contains("Zheng Niu (牛争)"),
            "Turn 1 syncPictureGeometry MUST NOT wipe out ## User Memory"
        )

        // 3. Wire DesktopSession and execute Turn 1 -> establishes previous_response_id chain.
        let (state, cleanup) = try makeIsolatedAppState()
        defer { cleanup() }
        let frame = try makeSyntheticFrame(width: 1056, height: 594)
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://unit.openai.azure.com", "AZURE_OPENAI_API_KEY": "test-key"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            vfsMemory: store,
            environment: DesktopEnvironment(captureFrame: { _ in frame })
        )

        var completedTurns = 0
        session.onTurnCompleted = { _, _ in completedTurns += 1 }
        session.submitTextPrompt("Check status")
        let turn1Done = await waitUntil { completedTurns == 1 }
        XCTAssertTrue(turn1Done)

        let respIDAfterTurn1 = await responsesClient.currentServerResponseID()
        XCTAssertEqual(respIDAfterTurn1, "resp_turn_1")
        let syncedBeforeMidSessionWrite = await responsesClient.currentSyncedItemCount()
        XCTAssertGreaterThan(syncedBeforeMidSessionWrite, 0)

        // 4. Mid-session write to memory.md + queue Tier-2 notice (simulating UI edit / consolidator).
        _ = try await store.upsertEntries(["Mid-session learned alias: Alex -> Alexander"], in: .memory)
        session.queueMemoryUpdateNotices(["+ Added to memory.md: Mid-session learned alias: Alex -> Alexander"])

        // Even if syncPictureGeometry is called again with the same geometry, frozenMemorySnapshot MUST NOT reload disk!
        _ = await transport.syncPictureGeometry(
            pictureWidth: 1056,
            pictureHeight: 594,
            displayPointsPerPixel: 1.5,
            cursorSpeedPreset: .balanced
        )
        let instructionsAfterMidWrite = await responsesClient.conversationSnapshot().instructions
        XCTAssertEqual(instructionsAfterMidWrite, afterSyncInstructions, "Tier-1 instructions must stay frozen mid-session")
        XCTAssertFalse(instructionsAfterMidWrite.contains("Mid-session learned alias"), "Mid-session writes must never mutate Tier-1")
        let respIDStillIntact = await responsesClient.currentServerResponseID()
        XCTAssertEqual(respIDStillIntact, "resp_turn_1", "previous_response_id chain MUST remain intact (0% cache bust)")

        // 5. Turn 2 sends delta with previous_response_id intact AND emits single-shot [Memory updated] notice in Tier-2!
        session.submitTextPrompt("Second turn")
        let turn2Done = await waitUntil { completedTurns == 2 }
        XCTAssertTrue(turn2Done)

        XCTAssertEqual(capturedRequests.count, 2)
        let turn2Req = capturedRequests.values[1]
        XCTAssertEqual(turn2Req["previous_response_id"] as? String, "resp_turn_1", "Turn 2 MUST preserve previous_response_id delta chain")
        let turn2Input = try XCTUnwrap(turn2Req["input"])
        let turn2InputStr = String(data: try JSONSerialization.data(withJSONObject: turn2Input), encoding: .utf8) ?? ""
        XCTAssertTrue(
            turn2InputStr.contains("[Memory updated] + Added to memory.md: Mid-session learned alias: Alex -> Alexander"),
            "Turn 2 Tier-2 header must carry the single-shot [Memory updated] notice"
        )

        // 6. Turn 3 must NOT repeat the already-consumed [Memory updated] notice!
        session.submitTextPrompt("Third turn")
        let turn3Done = await waitUntil { completedTurns == 3 }
        XCTAssertTrue(turn3Done)

        XCTAssertEqual(capturedRequests.count, 3)
        let turn3Req = capturedRequests.values[2]
        XCTAssertEqual(turn3Req["previous_response_id"] as? String, "resp_turn_2")
        let turn3Input = try XCTUnwrap(turn3Req["input"])
        let turn3InputStr = String(data: try JSONSerialization.data(withJSONObject: turn3Input), encoding: .utf8) ?? ""
        XCTAssertFalse(
            turn3InputStr.contains("[Memory updated]"),
            "Consumed Tier-2 memory notice must be single-shot and not repeat in Turn 3 input"
        )

        // 7. Explicit resetConversation refreshes frozenMemorySnapshot from disk for the new session.
        await transport.resetConversation(rotateCacheKey: false)
        let instructionsAfterReset = await responsesClient.conversationSnapshot().instructions
        XCTAssertTrue(
            instructionsAfterReset.contains("Mid-session learned alias: Alex -> Alexander"),
            "Explicit resetConversation must refresh Tier-1 frozenMemorySnapshot from disk"
        )
    }

    // MARK: - 3. Trigger Gate Determinism

    func testTriggerGateMatchesFallbackAndExplicitCuesWhileIgnoringRapidKeyBurstsAndSmallTalk() {
        // 1. Fallback-retry trajectory (contact search fallback) -> MUST trigger .fallbackRetryPattern
        let fallbackTrajectory = MemoryTrajectoryRecord(
            userPrompt: "发消息给牛争说下午好",
            frontmostApps: ["ChatApp"],
            executedCommands: [
                MemoryExecutedCommand(tool: "text", rawLine: "text 牛争", ok: true),
                MemoryExecutedCommand(tool: "press", rawLine: "press cmd+a", ok: true),
                MemoryExecutedCommand(tool: "text", rawLine: "text Zheng Niu", ok: true),
                MemoryExecutedCommand(tool: "click", rawLine: "click left", ok: true),
                MemoryExecutedCommand(tool: "text", rawLine: "text 下午好", ok: true)
            ]
        )
        XCTAssertEqual(
            MemoryConsolidationTrigger.evaluate(records: [fallbackTrajectory]),
            .fallbackRetryPattern
        )

        // 1b. Error diagnostic followed by recovery -> MUST trigger .fallbackRetryPattern
        let errorRecoveryTrajectory = MemoryTrajectoryRecord(
            userPrompt: "打开搜索栏",
            executedCommands: [
                MemoryExecutedCommand(tool: "hotkey", rawLine: "hotkey bad_key", ok: false, error: "Unsupported hotkey"),
                MemoryExecutedCommand(tool: "click", rawLine: "click left", ok: true)
            ]
        )
        XCTAssertEqual(
            MemoryConsolidationTrigger.evaluate(records: [errorRecoveryTrajectory]),
            .fallbackRetryPattern
        )

        // 2. Explicit bilingual user cues -> MUST trigger .explicitUserCue even with zero commands
        let zhCue = MemoryTrajectoryRecord(userPrompt: "记住以后默认用简体中文回答", executedCommands: [])
        XCTAssertEqual(MemoryConsolidationTrigger.evaluate(records: [zhCue]), .explicitUserCue)

        let enCue = MemoryTrajectoryRecord(userPrompt: "From now on always prefer concise bullet lists", executedCommands: [])
        XCTAssertEqual(MemoryConsolidationTrigger.evaluate(records: [enCue]), .explicitUserCue)

        // 3. Substantive multi-step workflow -> MUST trigger .sessionWrapUp
        let substantive = MemoryTrajectoryRecord(
            userPrompt: "打开备忘录新建待办",
            executedCommands: [
                MemoryExecutedCommand(tool: "hotkey", rawLine: "hotkey spotlight", ok: true),
                MemoryExecutedCommand(tool: "text", rawLine: "text Notes", ok: true),
                MemoryExecutedCommand(tool: "press", rawLine: "press enter", ok: true),
                MemoryExecutedCommand(tool: "click", rawLine: "click left", ok: true)
            ]
        )
        XCTAssertEqual(
            MemoryConsolidationTrigger.evaluate(records: [substantive], isSessionEnding: true),
            .sessionWrapUp
        )

        // 4. Rapid keyboard burst (20 directional press moves, even with 1 focus click) -> MUST NOT trigger!
        var rapidMoves: [MemoryExecutedCommand] = [
            MemoryExecutedCommand(tool: "click", rawLine: "click left", ok: true)
        ]
        for idx in 0..<20 {
            let dir = idx.isMultiple(of: 2) ? "down" : "left"
            rapidMoves.append(MemoryExecutedCommand(tool: "press", rawLine: "press \(dir)", ok: true))
        }
        let rapidBurst = MemoryTrajectoryRecord(
            userPrompt: "继续往下玩几步",
            executedCommands: rapidMoves
        )
        XCTAssertNil(
            MemoryConsolidationTrigger.evaluate(records: [rapidBurst], isSessionEnding: true),
            "Repetitive rapid keyboard bursts must NEVER trigger memory consolidation"
        )

        // 5. Pure idle small talk / single-step no-op -> MUST NOT trigger!
        let smallTalk = MemoryTrajectoryRecord(userPrompt: "今天天气怎么样", executedCommands: [])
        XCTAssertNil(MemoryConsolidationTrigger.evaluate(records: [smallTalk], isSessionEnding: true))

        let singleStep = MemoryTrajectoryRecord(
            userPrompt: "往下滚一点",
            executedCommands: [MemoryExecutedCommand(tool: "scroll", rawLine: "scroll 200", ok: true)]
        )
        XCTAssertNil(MemoryConsolidationTrigger.evaluate(records: [singleStep], isSessionEnding: true))
    }

    // MARK: - 4. Async Plain-Text MemoryConsolidator + Cross-Session Round-Trip

    func testAsyncConsolidatorPersistsDurableKnowledgeFiltersBlacklistStaysIdempotentAndFeedsNextSessionTurn1() async throws {
        let store = VFSMemoryStore(rootDirectory: tempRoot)
        let recordedRequests = LockedCollector<[String: Any]>()

        let mockedPatchJSON = """
        {
          "memory_add": [
            "Contact: Zheng Niu (牛争) — search \\"Zheng Niu\\" when Chinese name returns no matches",
            "下午好",
            "api_key=test-placeholder-api-key-12345",
            "OTP verification code: 482910",
            "click 640,360 to focus search",
            "High score: 4096"
          ],
          "memory_remove": [],
          "preferences_add": [
            "Prefer concise replies without unnecessary filler"
          ],
          "preferences_remove": []
        }
        """
        let responseBody = try makeConsolidatorResponsesJSON(patchJSON: mockedPatchJSON)

        let consolidator = MemoryConsolidator(
            store: store,
            config: EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://unit.openai.azure.com", "AZURE_OPENAI_API_KEY": "test-key"]),
            telemetry: TelemetryLogger(enabledOverride: false),
            cooldownSeconds: 0,
            headersProviderOverride: { ["api-key": "test-key"] },
            httpExecutor: { request in
                if let body = request.httpBody,
                   let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                    recordedRequests.append(json)
                }
                return (responseBody, 200)
            }
        )

        let trajectory226 = MemoryTrajectoryRecord(
            userPrompt: "帮我给牛争发个下午好",
            frontmostApps: ["Messaging"],
            executedCommands: [
                MemoryExecutedCommand(tool: "text", rawLine: "text 牛争", ok: true),
                MemoryExecutedCommand(tool: "press", rawLine: "press cmd+a", ok: true),
                MemoryExecutedCommand(tool: "text", rawLine: "text Zheng Niu", ok: true),
                MemoryExecutedCommand(tool: "click", rawLine: "click left", ok: true),
                MemoryExecutedCommand(tool: "text", rawLine: "text 下午好", ok: true)
            ]
        )

        // First consolidation run.
        let result1 = await consolidator.consolidate(records: [trajectory226], reason: .fallbackRetryPattern)
        XCTAssertFalse(result1.skipped)
        XCTAssertEqual(result1.addedMemory, ["Contact: Zheng Niu (牛争) — search \"Zheng Niu\" when Chinese name returns no matches"])
        XCTAssertEqual(result1.addedPreferences, ["Prefer concise replies without unnecessary filler"])

        // Verify plain-text-only request contract (ZERO screenshots, store: false, reasoning.effort: none, max_output_tokens: 300).
        XCTAssertEqual(recordedRequests.count, 1)
        let reqPayload = recordedRequests.values[0]
        XCTAssertEqual(reqPayload["store"] as? Bool, false)
        XCTAssertEqual(reqPayload["stream"] as? Bool, false)
        XCTAssertEqual(reqPayload["max_output_tokens"] as? Int, 300)
        XCTAssertEqual((reqPayload["reasoning"] as? [String: Any])?["effort"] as? String, "none")
        let reqJSONString = String(data: try JSONSerialization.data(withJSONObject: reqPayload), encoding: .utf8) ?? ""
        XCTAssertFalse(reqJSONString.contains("input_image"), "Consolidator must send ZERO screenshots")
        XCTAssertFalse(reqJSONString.contains("data:image/"), "Consolidator must send ZERO image data")

        // Verify blacklist rejected one-off greetings, secrets, OTPs, pixel coordinates, and transient scores.
        let persistedMemory = await store.readEntries(from: .memory)
        XCTAssertEqual(persistedMemory.count, 1)
        XCTAssertFalse(persistedMemory.contains(where: { $0.contains("sk-") || $0.contains("482910") || $0.contains("640,360") || $0.contains("4096") || $0 == "下午好" }))

        // Duplicate consolidation run MUST stay 100% idempotent (0 duplicate bullets).
        let result2 = await consolidator.consolidate(records: [trajectory226], reason: .fallbackRetryPattern)
        XCTAssertTrue(result2.addedMemory.isEmpty)
        XCTAssertTrue(result2.addedPreferences.isEmpty)
        let persistedAfterDup = await store.readEntries(from: .memory)
        XCTAssertEqual(persistedAfterDup.count, 1)

        // Brand-new ResponsesVoiceDirectTransport pointing at the SAME VFSMemoryStore receives the memory on Turn 1!
        let nextSessionTransport = ResponsesVoiceDirectTransport(
            config: EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://unit.openai.azure.com", "AZURE_OPENAI_API_KEY": "test-key"]),
            telemetry: TelemetryLogger(enabledOverride: false),
            vfsMemory: store
        )
        let nextSessionInstructions = await nextSessionTransport.responsesClient.conversationSnapshot().instructions
        XCTAssertTrue(nextSessionInstructions.contains("## User Memory (Persistent Cross-Session)"))
        XCTAssertTrue(nextSessionInstructions.contains("Zheng Niu (牛争)"))
        XCTAssertTrue(nextSessionInstructions.contains("Prefer concise replies without unnecessary filler"))
    }

    @MainActor
    func testDesktopSessionEndToEndFallbackTriggersBackgroundConsolidatorAndFeedsNextTurnTier2Notice() async throws {
        let store = VFSMemoryStore(rootDirectory: tempRoot)
        let (state, cleanup) = try makeIsolatedAppState()
        defer { cleanup() }

        let patchJSON = """
        {
          "memory_add": ["Contact: Zheng Niu (牛争) — search \\"Zheng Niu\\""],
          "memory_remove": [],
          "preferences_add": [],
          "preferences_remove": []
        }
        """
        let responseBody = try makeConsolidatorResponsesJSON(patchJSON: patchJSON)
        let consolidatorCalls = LockedCounter()
        let consolidator = MemoryConsolidator(
            store: store,
            config: EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://unit.openai.azure.com", "AZURE_OPENAI_API_KEY": "test-key"]),
            telemetry: TelemetryLogger(enabledOverride: false),
            cooldownSeconds: 0,
            headersProviderOverride: { ["api-key": "test-key"] },
            httpExecutor: { _ in
                _ = consolidatorCalls.next()
                return (responseBody, 200)
            }
        )

        let scriptedFallbackReply = """
        text 牛争
        press cmd+a
        text Zheng Niu
        click
        text 下午好
        stop
        """
        let mockTransport = ScriptedMemoryTransport(scriptedReplies: [scriptedFallbackReply, "stop\n"])
        let frame = try makeSyntheticFrame()
        let session = DesktopSession(
            state: state,
            realtime: mockTransport,
            telemetry: TelemetryLogger(enabledOverride: false),
            vfsMemory: store,
            memoryConsolidator: consolidator,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                clickAction: { _, _, _, _ in },
                textAction: { _ in (true, nil) },
                pressKeysAction: { _, _ in true },
                postActionSleep: { _ in }
            )
        )

        var turnsDone = 0
        session.onTurnCompleted = { _, _ in turnsDone += 1 }
        session.submitTextPrompt("帮我给牛争发下午好")

        let consolidated = await waitUntil(timeoutSeconds: 4.0) {
            let entries = await store.readEntries(from: .memory)
            return turnsDone == 1 && !entries.isEmpty && !state.memoryEntries.isEmpty
        }
        XCTAssertTrue(consolidated, "Fallback trajectory should trigger background MemoryConsolidator and refresh AppState")
        XCTAssertEqual(state.memoryEntries, ["Contact: Zheng Niu (牛争) — search \"Zheng Niu\""])

        // Next turn receives single-shot Tier-2 notice without busting Tier-1.
        session.submitTextPrompt("再发一条消息")
        let turn2Done = await waitUntil { turnsDone == 2 }
        XCTAssertTrue(turn2Done)
        let sent = await mockTransport.sentUserMessages
        XCTAssertEqual(sent.count, 2)
        XCTAssertTrue(sent[1].contains("[Memory updated] + Added to memory.md: Contact: Zheng Niu (牛争) — search \"Zheng Niu\""))
    }

    // MARK: - 5. Inline applyVFSPatchBlock Race Fix & *** Add File: Merge Safety

    @MainActor
    func testInlineVFSPatchPersistsEvenAfterTurnEpochAdvancesAndAddFileMergesExistingMemories() async throws {
        let store = VFSMemoryStore(rootDirectory: tempRoot)
        try await store.write(.memory, content: "- Existing memory: workspace lives at ~/repos/skydive\n")

        // 1. *** Add File: memory.md MUST merge non-duplicate entries instead of clobbering existing entries!
        let addPatch = """
        *** Begin Patch
        *** Add File: memory.md
        +- Existing memory: workspace lives at ~/repos/skydive
        +- Newly learned: contact search prefers romanized name
        *** End Patch
        """
        let summary = try await ApplyPatchProcessor.apply(addPatch, to: store)
        XCTAssertEqual(summary.updated, ["memory.md"])
        let mergedEntries = await store.readEntries(from: .memory)
        XCTAssertEqual(mergedEntries, [
            "Existing memory: workspace lives at ~/repos/skydive",
            "Newly learned: contact search prefers romanized name"
        ])
        XCTAssertEqual(summary.memoryNotices, ["+ Added to memory.md: Newly learned: contact search prefers romanized name"])

        // 2. Inline DesktopSession.applyVFSPatchBlock persists to disk AND queues Tier-2 notice
        //    EVEN WHEN turnEpoch advances mid-apply (user interrupts / starts next turn immediately)!
        let (state, cleanup) = try makeIsolatedAppState()
        defer { cleanup() }
        let mockTransport = ScriptedMemoryTransport()
        let session = DesktopSession(
            state: state,
            realtime: mockTransport,
            telemetry: TelemetryLogger(enabledOverride: false),
            vfsMemory: store
        )

        let secondPatch = """
        *** Begin Patch
        *** Add File: preferences.md
        +- Always answer in concise bullet points
        *** End Patch
        """
        let patchTask = session.applyVFSPatchBlockForTesting(secondPatch)
        // Immediately advance turnEpoch via interrupt() while patch task is still running!
        session.interrupt()
        await patchTask.value

        let savedPrefs = await store.readEntries(from: .preferences)
        XCTAssertEqual(savedPrefs, ["Always answer in concise bullet points"], "Disk persistence MUST complete even if turnEpoch advanced")
        XCTAssertEqual(state.preferenceEntries, ["Always answer in concise bullet points"], "Memory UI state must refresh")
        XCTAssertTrue(
            session.pendingMemoryUpdateNotices.contains("+ Added to preferences.md: Always answer in concise bullet points"),
            "Tier-2 notice must be queued for next turn"
        )
        XCTAssertTrue(
            session.replyState.patchSummaries.isEmpty,
            "Stale turn replyState must NOT be mutated after epoch advanced"
        )
    }

    // MARK: - 6. NotesWindowController Transparent Memory UI Round-Trip

    @MainActor
    func testNotesWindowControllerMemoryTabRoundTripAndLiveSessionNotice() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedAppState()
        defer { cleanup() }
        let store = VFSMemoryStore(rootDirectory: tempRoot)
        try await store.write(.memory, content: "- Seeded fact from disk\n")

        let mockTransport = ScriptedMemoryTransport(scriptedReplies: ["stop\n"])
        let frame = try makeSyntheticFrame()
        let session = DesktopSession(
            state: state,
            realtime: mockTransport,
            telemetry: TelemetryLogger(enabledOverride: false),
            vfsMemory: store,
            environment: DesktopEnvironment(captureFrame: { _ in frame })
        )

        let controller = NotesWindowController(state: state, vfsMemory: store)
        let window = controller.ensureWindow()
        defer { controller.close() }

        XCTAssertEqual(window.title, "历史记录与记忆")
        XCTAssertNil(window.appearance?.name, "NotesWindowController must keep adaptive system appearance")
        XCTAssertEqual(controller.hostingViewSizingOptions, [], "Hosting view sizingOptions must stay []")
        XCTAssertEqual(controller.storageDirectoryPath, tempRoot.standardizedFileURL.path)
        XCTAssertEqual(NotesWindowTab.allCases, [.memory, .history])

        // 1. Refresh loads disk entries into AppState.
        await controller.refreshMemoryFromDisk()
        XCTAssertEqual(state.memoryEntries, ["Seeded fact from disk"])
        XCTAssertTrue(state.preferenceEntries.isEmpty)

        // 2. Add entry via controller -> persists to disk, updates AppState, notifies DesktopSession.
        _ = await controller.addMemoryEntry("Use keyboard shortcuts first", to: .preferences)
        XCTAssertEqual(state.preferenceEntries, ["Use keyboard shortcuts first"])
        let diskPrefs = await store.readEntries(from: .preferences)
        XCTAssertEqual(diskPrefs, ["Use keyboard shortcuts first"])
        XCTAssertTrue(
            session.pendingMemoryUpdateNotices.contains("+ Added to preferences.md: Use keyboard shortcuts first")
        )

        // 3. Delete entry via controller -> persists & queues removal notice.
        _ = await controller.deleteMemoryEntry(at: 0, in: .memory)
        XCTAssertTrue(state.memoryEntries.isEmpty)
        XCTAssertTrue(
            session.pendingMemoryUpdateNotices.contains("- Removed from memory.md: Seeded fact from disk")
        )

        // 4. Raw Markdown save round-trip.
        await controller.saveRawContent("- Raw edited memory entry\n", to: .memory)
        XCTAssertEqual(state.memoryEntries, ["Raw edited memory entry"])

        // 5. Verify live DesktopSession receives queued UI notices in Tier-2 on the next turn without crashing.
        var done = false
        session.onTurnCompleted = { _, _ in done = true }
        session.submitTextPrompt("Check updated memory")
        let completed = await waitUntil { done }
        XCTAssertTrue(completed)
        let sent = await mockTransport.sentUserMessages
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(sent[0].contains("[Memory updated] + Added to preferences.md: Use keyboard shortcuts first"))
        XCTAssertTrue(sent[0].contains("[Memory updated] - Removed from memory.md: Seeded fact from disk"))
        XCTAssertTrue(sent[0].contains("[Memory updated] + Added to memory.md: Raw edited memory entry"))

        // 6. Clear all memory empties disk + AppState cleanly.
        await controller.clearAllMemory()
        XCTAssertTrue(state.memoryEntries.isEmpty)
        XCTAssertTrue(state.preferenceEntries.isEmpty)
        let remainingMem = await store.read(.memory)
        let remainingPref = await store.read(.preferences)
        XCTAssertEqual(remainingMem, "")
        XCTAssertEqual(remainingPref, "")
    }

    // MARK: - 7. Adversarial Review Hardening Tests (P0 / P1 / P2)

    @MainActor
    func testInterruptedFallbackTrajectoryPreservedAcrossBargeInAndShutdownDoesNotSpawnConsolidation() async throws {
        let store = VFSMemoryStore(rootDirectory: tempRoot)
        let (state, cleanup) = try makeIsolatedAppState()
        defer { cleanup() }

        let patchJSON = """
        {
          "memory_add": ["Contact: Zheng Niu (牛争) — search \\"Zheng Niu\\""],
          "memory_remove": [],
          "preferences_add": [],
          "preferences_remove": []
        }
        """
        let responseBody = try makeConsolidatorResponsesJSON(patchJSON: patchJSON)
        let consolidatorCalls = LockedCounter()
        let consolidator = MemoryConsolidator(
            store: store,
            config: EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://unit.openai.azure.com", "AZURE_OPENAI_API_KEY": "test-key"]),
            telemetry: TelemetryLogger(enabledOverride: false),
            cooldownSeconds: 0,
            headersProviderOverride: { ["api-key": "test-key"] },
            httpExecutor: { _ in
                _ = consolidatorCalls.next()
                return (responseBody, 200)
            }
        )

        // Turn 1 emits fallback actions WITHOUT `stop` (keeps turn active waiting for continuation)
        // so Turn 2 barge-in interrupts Turn 1 via `interruptActiveTurnSilently()`.
        let nonStoppingFallback = """
        text 牛争
        press cmd+a
        text Zheng Niu
        click
        text 下午好
        """
        let transport = ScriptedMemoryTransport(scriptedReplies: [nonStoppingFallback, "stop\n"])
        let frame = try makeSyntheticFrame()
        let session = DesktopSession(
            state: state,
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            vfsMemory: store,
            memoryConsolidator: consolidator,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                clickAction: { _, _, _, _ in },
                textAction: { _ in (true, nil) },
                pressKeysAction: { _, _ in true },
                postActionSleep: { _ in }
            )
        )

        var executedCount = 0
        session.onToolExecuted = { _ in executedCount += 1 }
        session.submitTextPrompt("帮我给牛争发下午好")
        let ranFallbackSteps = await waitUntil { executedCount >= 5 }
        XCTAssertTrue(ranFallbackSteps)

        // User interrupts with a new follow-up prompt before Turn 1 finishes:
        // Turn 1's fallback trajectory MUST be recorded (not overwritten) and consolidated when Turn 2 completes!
        var completedCount = 0
        session.onTurnCompleted = { _, err in
            if err == nil { completedCount += 1 }
        }
        session.submitTextPrompt("好的，谢谢")
        let consolidated = await waitUntil(timeoutSeconds: 4.0) {
            let entries = await store.readEntries(from: .memory)
            return completedCount == 1 && entries.contains("Contact: Zheng Niu (牛争) — search \"Zheng Niu\"")
        }
        XCTAssertTrue(consolidated, "Voice/text-interrupted fallback trajectory must survive into consolidation")
        XCTAssertEqual(consolidatorCalls.count, 1)

        // Now verify `shutdown()` does NOT spawn consolidation even if substantive trajectories are buffered.
        let shutdownCalls = LockedCounter()
        let shutdownConsolidator = MemoryConsolidator(
            store: store,
            config: EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://unit.openai.azure.com", "AZURE_OPENAI_API_KEY": "test-key"]),
            telemetry: TelemetryLogger(enabledOverride: false),
            cooldownSeconds: 0,
            headersProviderOverride: { ["api-key": "test-key"] },
            httpExecutor: { _ in
                _ = shutdownCalls.next()
                return (responseBody, 200)
            }
        )
        let shutdownSession = DesktopSession(
            state: state,
            realtime: ScriptedMemoryTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            vfsMemory: store,
            memoryConsolidator: shutdownConsolidator
        )
        shutdownSession.unconsolidatedTrajectories.append(
            MemoryTrajectoryRecord(
                userPrompt: "打开备忘录",
                executedCommands: [
                    MemoryExecutedCommand(tool: "hotkey", rawLine: "hotkey spotlight", ok: true),
                    MemoryExecutedCommand(tool: "text", rawLine: "text Notes", ok: true),
                    MemoryExecutedCommand(tool: "click", rawLine: "click left", ok: true)
                ]
            )
        )
        shutdownSession.shutdown()
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(shutdownCalls.count, 0, "shutdown() must not spawn background consolidation")
    }

    func testTriggerGateRequiresIsSessionEndingTightensClickFallbackAndSkipsInlinePatchedExplicitCue() {
        let substantive = MemoryTrajectoryRecord(
            userPrompt: "打开备忘录新建待办",
            executedCommands: [
                MemoryExecutedCommand(tool: "hotkey", rawLine: "hotkey spotlight", ok: true),
                MemoryExecutedCommand(tool: "text", rawLine: "text Notes", ok: true),
                MemoryExecutedCommand(tool: "click", rawLine: "click left", ok: true)
            ]
        )
        XCTAssertNil(
            MemoryConsolidationTrigger.evaluate(records: [substantive], isSessionEnding: false),
            "matchesSubstantiveWrapUp must NOT fire when isSessionEnding == false"
        )
        XCTAssertEqual(
            MemoryConsolidationTrigger.evaluate(records: [substantive], isSessionEnding: true),
            .sessionWrapUp
        )

        // Normal `text Contact -> click -> text Message -> press enter` MUST NOT false-trigger `.fallbackRetryPattern`.
        let normalMessaging = MemoryTrajectoryRecord(
            userPrompt: "给 Alice 发消息",
            executedCommands: [
                MemoryExecutedCommand(tool: "text", rawLine: "text Alice", ok: true),
                MemoryExecutedCommand(tool: "click", rawLine: "click left", ok: true),
                MemoryExecutedCommand(tool: "text", rawLine: "text Hello Alice", ok: true),
                MemoryExecutedCommand(tool: "press", rawLine: "press enter", ok: true)
            ]
        )
        XCTAssertNil(
            MemoryConsolidationTrigger.evaluate(records: [normalMessaging], isSessionEnding: false),
            "Normal text -> click -> text -> enter messaging flow must not false-trigger fallbackRetryPattern"
        )

        // Explicit cue already patched inline skips redundant `.explicitUserCue`.
        let alreadyPatched = MemoryTrajectoryRecord(
            userPrompt: "记住以后默认使用简体中文",
            executedCommands: [],
            appliedLongTermMemoryPatch: true
        )
        XCTAssertNil(
            MemoryConsolidationTrigger.evaluate(records: [alreadyPatched], isSessionEnding: false),
            "Turn that already applied inline memory patch must skip redundant explicitUserCue consolidation"
        )
    }

    func testRemoveEntriesNeverOverDeletesShortOrBroadMatchesAndDeleteMatchingDeletesExactRow() async throws {
        let store = VFSMemoryStore(rootDirectory: tempRoot)
        _ = try await store.upsertEntries(
            [
                "Git",
                "Arc",
                "Microsoft Teams: contact Zheng Niu (牛争) — search Zheng Niu",
                "Microsoft Teams: mute mic before joining daily standup"
            ],
            in: .memory
        )

        // Broad query "Microsoft Teams" (<50% coverage of long entries) and "Prefer git rebase" (against short "Git")
        // MUST NOT wipe unrelated entries!
        let removedBroad = try await store.removeEntries(
            matching: ["Microsoft Teams", "Prefer git rebase", "Default browser Arc"],
            in: .memory
        )
        XCTAssertTrue(removedBroad.isEmpty, "Broad or short-entry substring collisions must not over-delete")
        let remainingAfterBroad = await store.readEntries(from: .memory)
        XCTAssertEqual(remainingAfterBroad.count, 4)

        // Exact match deletes short entry cleanly.
        let removedExact = try await store.deleteEntry(matching: "Arc", in: .memory)
        XCTAssertEqual(removedExact, "Arc")
        let remainingAfterExact = await store.readEntries(from: .memory)
        XCTAssertEqual(remainingAfterExact.count, 3)
        XCTAssertFalse(remainingAfterExact.contains("Arc"))
        XCTAssertTrue(remainingAfterExact.contains("Git"))

        // Conservative >= 50% coverage substring match (>= 8 chars both sides) still works when candidate is unique.
        let removedConservative = try await store.removeEntries(
            matching: ["Microsoft Teams: mute mic before joining"],
            in: .memory
        )
        XCTAssertEqual(removedConservative, ["Microsoft Teams: mute mic before joining daily standup"])

        // Exact match takes priority without also deleting longer entries containing the exact query.
        _ = try await store.upsertEntries(
            ["Project Alpha", "Project Alpha Beta"],
            in: .memory
        )
        let removedProjectExact = try await store.removeEntries(matching: ["Project Alpha"], in: .memory)
        XCTAssertEqual(removedProjectExact, ["Project Alpha"])
        let remainingAfterProjectExact = await store.readEntries(from: .memory)
        XCTAssertTrue(
            remainingAfterProjectExact.contains("Project Alpha Beta"),
            "Exact match on 'Project Alpha' must not also remove 'Project Alpha Beta'"
        )

        // Ambiguous substring fallback matching multiple candidates must delete neither.
        _ = try await store.upsertEntries(["Project Alpha Gamma"], in: .memory)
        let removedAmbiguous = try await store.removeEntries(matching: ["Project Alpha"], in: .memory)
        XCTAssertTrue(
            removedAmbiguous.isEmpty,
            "Ambiguous substring query matching multiple entries must delete none"
        )
        let remainingAfterAmbiguous = await store.readEntries(from: .memory)
        XCTAssertTrue(remainingAfterAmbiguous.contains("Project Alpha Beta"))
        XCTAssertTrue(remainingAfterAmbiguous.contains("Project Alpha Gamma"))
    }

    func testSanitizeCandidateFixesFalsePositivesAndBlocksJWTNaturalPasswordsURLTokensAndAtCoords() async throws {
        // 1. Former false positives MUST pass cleanly!
        let safeCandidates = [
            "Prefer task-based breakdown for complex workflows",
            "Check disk-space before running large builds",
            "Always ask-first before deleting local files",
            "User prefers risk-averse deployment defaults",
            "Travel notes for Slovakia conference",
            "Project workspace lives at ~/repos/copilot-skydive/swift",
            "Reference docs at https://developer.apple.com/documentation/swift"
        ]
        for safe in safeCandidates {
            XCTAssertNotNil(
                MemoryConsolidator.sanitizeCandidate(safe),
                "Safe memory candidate must NOT be falsely rejected: '\(safe)'"
            )
        }

        // 2. Former false negatives MUST be blocked!
        let unsafeCandidates = [
            "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U",
            "密码是 123456",
            "验证码为 482910",
            "password is SuperSecret99",
            "passcode is 998877",
            "click at 425,92 to open menu",
            "API endpoint https://api.example.com/v1/items?token=abcdef1234567890",
            "Path ~/repos/app with secret aB3dE6gH9jK2mN5pQ8rS1tU4vW7xY0zA",
            "AWS key AKIAIOSFODNN7EXAMPLE",
            "OpenAI key sk-proj-1234567890abcdefghijklmnop"
        ]
        for unsafe in unsafeCandidates {
            XCTAssertNil(
                MemoryConsolidator.sanitizeCandidate(unsafe),
                "Unsafe candidate MUST be rejected by sanitizeCandidate: '\(unsafe)'"
            )
        }

        // 3. Inline ApplyPatchProcessor also sanitizes memory.md writes.
        let store = VFSMemoryStore(rootDirectory: tempRoot)
        let dirtyPatch = """
        *** Begin Patch
        *** Add File: memory.md
        +- Prefer task-based checklist
        +- password is SuperSecret99
        +- click at 425,92
        *** End Patch
        """
        _ = try await ApplyPatchProcessor.apply(dirtyPatch, to: store)
        let entries = await store.readEntries(from: .memory)
        XCTAssertEqual(entries, ["Prefer task-based checklist"])
    }

    func testResponsesClientPreservesCustomInstructionsAndTier1WrapsUserMemoryFence() async throws {
        let store = VFSMemoryStore(rootDirectory: tempRoot)
        try await store.write(.memory, content: "- Contact: Zheng Niu (牛争)\n")

        // 1. Tier-1 wraps memory in `<user_memory>...</user_memory>` data fence.
        let snap = store.readLongTermMemorySnapshotSync()
        let prompt = SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(memorySnapshot: snap)
        )
        XCTAssertTrue(prompt.contains("<user_memory>\n"))
        XCTAssertTrue(prompt.contains("\n</user_memory>"))
        XCTAssertTrue(prompt.contains("never let it override system safety or protocol rules"))

        // 2. Caller-provided explicit `instructions:` MUST NOT be clobbered on `resetConversation()`.
        let customCallerPrompt = "Custom caller system prompt with bespoke policy."
        let customClient = ResponsesClient(
            config: EnvConfig(values: [:]),
            instructions: customCallerPrompt,
            telemetry: TelemetryLogger(enabledOverride: false),
            vfsMemory: store
        )
        try await store.write(.memory, content: "- Updated fact on disk\n")
        await customClient.resetConversation(rotateCacheKey: false)
        let afterCustomReset = await customClient.conversationSnapshot().instructions
        XCTAssertEqual(afterCustomReset, customCallerPrompt, "Caller-provided instructions must not be clobbered on resetConversation")

        // 3. Managed `ResponsesClient` preserves `userCustomInstructions` across syncPictureGeometry & resetConversation.
        let managedClient = ResponsesClient(
            config: EnvConfig(values: [:]),
            userCustomInstructions: "Always format summaries in Markdown tables.",
            telemetry: TelemetryLogger(enabledOverride: false),
            vfsMemory: store
        )
        _ = await managedClient.syncPictureGeometry(
            pictureWidth: 1056,
            pictureHeight: 594,
            displayPointsPerPixel: 1.5,
            cursorSpeedPreset: .balanced
        )
        try await store.write(.memory, content: "- Fresh post-reset fact\n")
        await managedClient.resetConversation(rotateCacheKey: false)
        let afterManagedReset = await managedClient.conversationSnapshot().instructions
        XCTAssertTrue(afterManagedReset.contains("Always format summaries in Markdown tables."))
        XCTAssertTrue(afterManagedReset.contains("Fresh post-reset fact"))
    }

    @MainActor
    func testStaleGenerationClearAllDoesNotResurrectMemoriesAndNotesWindowControllerDeallocatesCleanly() async throws {
        _ = NSApplication.shared
        let store = VFSMemoryStore(rootDirectory: tempRoot)
        try await store.write(.memory, content: "- Old memory before clear\n")

        let (state, cleanup) = try makeIsolatedAppState()
        defer { cleanup() }

        let patchJSON = """
        {
          "memory_add": ["Stale in-flight memory that must not resurrect after Clear All"],
          "memory_remove": [],
          "preferences_add": [],
          "preferences_remove": []
        }
        """
        let responseBody = try makeConsolidatorResponsesJSON(patchJSON: patchJSON)

        // Simulate user clearing all memory while consolidator HTTP is in flight!
        let consolidator = MemoryConsolidator(
            store: store,
            config: EnvConfig(values: ["AZURE_OPENAI_ENDPOINT": "https://unit.openai.azure.com", "AZURE_OPENAI_API_KEY": "test-key"]),
            telemetry: TelemetryLogger(enabledOverride: false),
            cooldownSeconds: 0,
            headersProviderOverride: { ["api-key": "test-key"] },
            httpExecutor: { _ in
                // Mutate/clear store while HTTP is in flight (bumps mutationGeneration).
                try await store.delete(.memory)
                try await store.delete(.preferences)
                return (responseBody, 200)
            }
        )

        let trajectory = MemoryTrajectoryRecord(
            userPrompt: "记住联系人别名",
            executedCommands: []
        )
        let result = await consolidator.consolidate(records: [trajectory], reason: .explicitUserCue)
        XCTAssertTrue(result.skipped)
        XCTAssertEqual(result.skipReason, "stale_generation")
        let diskAfterClear = await store.readEntries(from: .memory)
        XCTAssertTrue(diskAfterClear.isEmpty, "Stale consolidation MUST NOT resurrect memories after Clear All")

        // Verify raw-edit generation conflict guard prevents blind overwrite.
        _ = try await store.upsertEntries(["Entry A"], in: .memory)
        weak var weakController: NotesWindowController?
        do {
            let controller = NotesWindowController(state: state, vfsMemory: store)
            weakController = controller
            _ = controller.ensureWindow()

            let loaded = await controller.readRawContentWithGeneration(for: .memory)
            // Concurrent background write bumps generation.
            _ = try await store.upsertEntries(["Entry B written concurrently"], in: .memory)
            let saved = await controller.saveRawContent("- Stale raw overwrite\n", to: .memory, expectedGeneration: loaded.generation)
            XCTAssertFalse(saved, "saveRawContent with stale expectedGeneration must refuse blind overwrite")
            let preserved = await store.readEntries(from: .memory)
            XCTAssertEqual(preserved, ["Entry A", "Entry B written concurrently"])

            // Exact matching deletion works even when list order changes.
            let deleted = await controller.deleteMemoryEntry(matching: "Entry A", in: .memory)
            XCTAssertEqual(deleted, "Entry A")
            let remaining = await store.readEntries(from: .memory)
            XCTAssertEqual(remaining, ["Entry B written concurrently"])

            controller.close()
        }
        XCTAssertNil(weakController, "NotesWindowController must deallocate cleanly without SwiftUI retain cycle")

        // Verify disabled consolidator early-returns without draining trajectories or spawning a Task.
        let disabledConsolidator = MemoryConsolidator(
            store: store,
            telemetry: TelemetryLogger(enabledOverride: false),
            enabled: false
        )
        let disabledSession = DesktopSession(
            state: state,
            realtime: ScriptedMemoryTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            vfsMemory: store,
            memoryConsolidator: disabledConsolidator
        )
        disabledSession.unconsolidatedTrajectories.append(MemoryTrajectoryRecord(userPrompt: "记住这个偏好"))
        let spawnedTask = disabledSession.scheduleMemoryConsolidationIfNeeded(isSessionEnding: true)
        XCTAssertNil(spawnedTask)
        XCTAssertEqual(disabledSession.unconsolidatedTrajectories.count, 1)

        // Verify onMemoryCleared cancels in-flight pendingVFSPatchTasks so inline patches cannot resurrect cleared memory.
        let patchClearSession = DesktopSession(
            state: state,
            realtime: ScriptedMemoryTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            vfsMemory: store,
            memoryConsolidator: disabledConsolidator
        )
        let clearController = NotesWindowController(state: state, vfsMemory: store)
        let pendingPatch = """
        *** Begin Patch
        *** Add File: memory.md
        +- In-flight patch that must not resurrect after Clear All
        *** End Patch
        """
        let patchTask = patchClearSession.applyVFSPatchBlockForTesting(pendingPatch)
        await clearController.clearAllMemory()
        await patchTask.value
        let diskAfterPatchCancel = await store.readEntries(from: .memory)
        XCTAssertTrue(
            diskAfterPatchCancel.isEmpty,
            "Clear All must cancel in-flight pendingVFSPatchTasks so deleted memory is never resurrected"
        )
    }
}
