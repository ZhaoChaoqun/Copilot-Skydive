import Foundation
import XCTest
@testable import CopilotSkydive

/// Focused cross-branch integration tests covering Worktree D (`GptLiveClient`)
/// × Worktree E (`TieredVisionPipeline` / `PriorityTransportQueue` / `VisionBudgetController`)
/// × Worktree A (`TelemetryLogger` / `SessionReportBuilder`).
final class CrossBranchIntegrationTests: XCTestCase {

    private final class SentPayloadsBox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []

        func append(_ text: String) {
            lock.lock()
            items.append(text)
            lock.unlock()
        }

        func snapshot() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return items
        }

        func decodedJSONs() -> [[String: Any]] {
            snapshot().compactMap { raw in
                guard let data = raw.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return nil
                }
                return obj
            }
        }
    }

    private func makeTestFrame(width: Int = 640, height: Int = 360, jpegBytes: Int = 4096) -> CapturedFrame {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )!
        ctx.setFillColor(red: 0.45, green: 0.45, blue: 0.45, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cgImage = ctx.makeImage()!
        let geometry = DisplayGeometry(
            displayID: 1,
            originX: 0,
            originY: 0,
            screenWidth: 1440,
            screenHeight: 900,
            imageWidth: width,
            imageHeight: height
        )
        return CapturedFrame(
            cgImage: cgImage,
            jpegData: Data(repeating: 0xAB, count: jpegBytes),
            geometry: geometry,
            thumbnail: [UInt8](repeating: 120, count: 32 * 20),
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    // MARK: - 1. Transport capability & backend factory selection

    @MainActor
    func testGptLiveSupportsItemDeleteFalseAndRealtimeClientTrue() {
        let gptConfig = EnvConfig(values: [
            "SKYDIVE_BACKEND": "gptlive",
            "AZURE_FOUNDRY_ENDPOINT": "https://example.services.ai.azure.com/api/projects/demo",
            "AZURE_FOUNDRY_AGENT_NAME": "copilot-skydive-live",
        ])
        let voiceLiveConfig = EnvConfig(values: [
            "SKYDIVE_BACKEND": "voicelive",
        ])

        let gptTransport = AgentSession.makeDefaultTransport(
            config: gptConfig,
            auth: AuthProvider(config: gptConfig)
        )
        let voiceLiveTransport = AgentSession.makeDefaultTransport(
            config: voiceLiveConfig,
            auth: AuthProvider(config: voiceLiveConfig)
        )

        XCTAssertTrue(gptTransport is GptLiveClient)
        XCTAssertFalse(gptTransport.supportsItemDelete, "Native gpt-live does not support conversation.item.delete")
        XCTAssertTrue(voiceLiveTransport is RealtimeClient)
        XCTAssertTrue(voiceLiveTransport.supportsItemDelete, "Voice Live / OpenAI Realtime supports conversation.item.delete")
    }

    // MARK: - 2. L1 zero-image context hint via session.commentary.append

    func testGptLiveSendContextHintEmitsSessionCommentaryAppend() async throws {
        let sent = SentPayloadsBox()
        let client = GptLiveClient(
            silenceHeartbeatEnabled: false,
            outboundSenderOverride: { text in sent.append(text) }
        )

        try await client.sendContextHint("   \n\t  ")
        XCTAssertTrue(sent.snapshot().isEmpty, "Whitespace-only hints must be ignored")

        let hint = "[UI] app=Microsoft Teams | window=Calendar | changed=app,window"
        try await client.sendContextHint(hint)

        let decoded = sent.decodedJSONs()
        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(decoded[0]["type"] as? String, "session.commentary.append")
        XCTAssertEqual(decoded[0]["content"] as? String, hint)
        XCTAssertNotNil(decoded[0]["event_id"] as? String)
        XCTAssertNil(decoded[0]["delegation_id"], "Unscoped steering must omit delegation_id")
    }

    // MARK: - 3. input_image.detail propagation & P0 audio preempting P2 low-res radar

    func testGptLiveSendScreenAttachmentDetailAndP0AudioPreemptsP2Radar() async throws {
        let sent = SentPayloadsBox()
        let queue = PriorityTransportQueue(maxAudioBacklogMs: 60.0)
        let client = GptLiveClient(
            transportQueue: queue,
            silenceHeartbeatEnabled: false,
            outboundSenderOverride: { text in sent.append(text) }
        )

        let fakeJPEG = Data([0xFF, 0xD8, 0xFF, 0xD9])
        try await client.sendScreenAttachment(fakeJPEG, caption: "Radar low", detail: .low)
        try await client.sendScreenAttachment(fakeJPEG, caption: "Sniper high", detail: .high)
        try await client.sendScreenAttachment(fakeJPEG, caption: "Default convenience")

        let decoded = sent.decodedJSONs()
        XCTAssertEqual(decoded.count, 3)

        func extractDetail(_ payload: [String: Any]) -> String? {
            guard let item = payload["item"] as? [String: Any],
                  let content = item["content"] as? [[String: Any]],
                  let img = content.first(where: { ($0["type"] as? String) == "input_image" }) else {
                return nil
            }
            return img["detail"] as? String
        }

        XCTAssertEqual(extractDetail(decoded[0]), "low")
        XCTAssertEqual(extractDetail(decoded[1]), "high")
        XCTAssertEqual(extractDetail(decoded[2]), "high")

        // Under P0 audio congestion, P2 low-res radar must be dropped instead of blocking audio.
        await queue.setAudioCongested(true)
        try await client.sendScreenAttachment(fakeJPEG, caption: "Dropped radar", detail: .low)
        await client.appendAudioPCM16(Data(repeating: 0x11, count: 960))

        let allDecoded = sent.decodedJSONs()
        XCTAssertEqual(allDecoded.count, 4, "Congested P2 low-res radar should be dropped while P0 audio still transmits")
        XCTAssertEqual(allDecoded.last?["type"] as? String, "session.input_audio.append")

        let metrics = await queue.metrics()
        XCTAssertGreaterThanOrEqual(metrics.droppedRadarCount, 1)
        XCTAssertEqual(metrics.lastDropReason, .audioCongested)
        XCTAssertGreaterThanOrEqual(metrics.sentAudioCount, 1)
    }

    // MARK: - 4. TieredVisionPipeline + GptLiveClient idle-only compaction + TelemetryLogger

    func testTieredVisionPipelineWithGptLiveActivatesIdleCompactionAndLogsTelemetry() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-crossbranch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let telemetry = TelemetryLogger(directory: tmpDir, enabledOverride: true)
        let sent = SentPayloadsBox()
        let client = GptLiveClient(
            telemetry: telemetry,
            silenceHeartbeatEnabled: false,
            outboundSenderOverride: { text in sent.append(text) }
        )

        // Simulate service-owned session.started so ws.connect telemetry is recorded.
        await client.injectServerMessageForTesting(#"{"type":"session.started","session":{"id":"sess_cross_1"}}"#)

        let config = EnvConfig(values: [
            "SKYDIVE_BACKEND": "gptlive",
            "COPILOT_VISION_TIERED_ENABLED": "true",
            "COPILOT_VISION_BUDGET_TOKENS": "2000",
            "COPILOT_VISION_MAX_HIGH_FRAMES": "2",
        ])

        final class CompactionCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var snapshots: [VisionBudgetSnapshot] = []
            func record(_ s: VisionBudgetSnapshot) {
                lock.lock()
                snapshots.append(s)
                lock.unlock()
            }
            func all() -> [VisionBudgetSnapshot] {
                lock.lock()
                defer { lock.unlock() }
                return snapshots
            }
        }
        let compactions = CompactionCounter()

        let pipeline = TieredVisionPipeline(
            config: config,
            telemetry: telemetry,
            captureProvider: { _, _, _, _ in nil },
            contextProvider: {
                ScreenContextSnapshot(appName: "Microsoft Teams", windowTitle: "Calendar")
            },
            onCompactionRecommended: { snapshot in
                compactions.record(snapshot)
            }
        )

        // 1) L1 zero-image hint over GptLiveClient -> session.commentary.append
        let sentL1 = await pipeline.emitTextRadarIfChanged(transport: client)
        XCTAssertNotNil(sentL1)

        // 2) While a response is in flight, exceeding compaction threshold defers compaction (never deletes items).
        _ = await pipeline.updateSessionActivity(
            isMidSpeech: false,
            responseInFlight: true,
            toolExecutionInFlight: false,
            supportsItemDelete: client.supportsItemDelete
        )
        let f1 = makeTestFrame()
        _ = await pipeline.recordExternalFrameSent(
            trigger: .explicitSniper,
            tier: .highSniper,
            frame: f1,
            supportsItemDelete: client.supportsItemDelete
        )
        _ = await pipeline.recordExternalFrameSent(
            trigger: .postActionSettled,
            tier: .highSniper,
            frame: f1,
            supportsItemDelete: client.supportsItemDelete
        )
        let busySnap = await pipeline.budgetSnapshot(supportsItemDelete: client.supportsItemDelete)
        XCTAssertTrue(busySnap.compactionPending)
        XCTAssertEqual(compactions.all().count, 0, "Compaction must defer while response is in flight")

        // 3) Transition to idle -> L3 idle-only session compaction fires immediately.
        _ = await pipeline.updateSessionActivity(
            isMidSpeech: false,
            responseInFlight: false,
            toolExecutionInFlight: false,
            supportsItemDelete: client.supportsItemDelete
        )
        XCTAssertEqual(compactions.all().count, 1, "Idle transition on GptLiveClient must trigger L3 compaction")

        // Never emits unsupported conversation.item.delete on native gpt-live.
        let sentTypes = sent.decodedJSONs().compactMap { $0["type"] as? String }
        XCTAssertTrue(sentTypes.contains("session.commentary.append"))
        XCTAssertFalse(sentTypes.contains("conversation.item.delete"))

        // Verify TelemetryLogger captured GptLive WS events into blackbox JSONL.
        await client.disconnect()
        let logURL = try XCTUnwrap(telemetry.fileURL)
        let rawLog = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertTrue(rawLog.contains("\"event\":\"ws.connect\"") || rawLog.contains("ws.connect"), "GptLiveClient must log ws.connect")
        XCTAssertTrue(rawLog.contains("GPT Live"), "ws.connect detail should record GPT Live")
        XCTAssertTrue(rawLog.contains("session.commentary.append"), "GptLiveClient outbound sends must log WS telemetry")
    }
}
