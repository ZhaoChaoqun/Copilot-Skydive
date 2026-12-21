import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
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

    // MARK: - 5. run_actions × PointerMarkerAnnotator red crosshair on post-batch screenshot

    private actor BatchToolOutputRecorder: RealtimeTransport {
        nonisolated var supportsItemDelete: Bool { true }
        private var isConnected = true
        private(set) var outputs: [(callID: String, outputJSON: String, attachedJPEG: Data?)] = []

        func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {}
        func connect() async throws { isConnected = true }
        func disconnect() async { isConnected = false }
        func connected() async -> Bool { isConnected }
        func appendAudioPCM16(_ pcmData: Data) async {}
        func sendContextHint(_ text: String) async throws {}
        func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {}
        func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
        func sendScreenAttachment(_ jpeg: Data, caption: String, detail: VisionImageDetail) async throws {}
        func sendToolOutput(callID: String, outputJSON: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
            outputs.append((callID: callID, outputJSON: outputJSON, attachedJPEG: attachedJPEG))
        }
        func createResponse() async throws {}
        func cancelResponse() async {}
    }

    private func makeRealJPEGFrame(width: Int = 640, height: Int = 400, screenWidth: Double = 1280, screenHeight: Double = 800, thumbByte: UInt8) throws -> CapturedFrame {
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let pixels = [UInt8](repeating: 255, count: width * height * 4)
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let cgImage = try XCTUnwrap(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return CapturedFrame(
            cgImage: cgImage,
            jpegData: out as Data,
            geometry: DisplayGeometry(
                displayID: 1,
                originX: 0,
                originY: 0,
                screenWidth: screenWidth,
                screenHeight: screenHeight,
                imageWidth: width,
                imageHeight: height
            ),
            thumbnail: [UInt8](repeating: thumbByte, count: 32 * 20),
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    private func countRedCrosshairPixels(inJPEG data: Data, centerX: Int, centerY: Int, radius: Int = 26) throws -> Int {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let cgImage = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let width = cgImage.width
        let height = cgImage.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: bitmapInfo
        ))
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        var count = 0
        for y in max(0, centerY - radius)...min(height - 1, centerY + radius) {
            for x in max(0, centerX - radius)...min(width - 1, centerX + radius) {
                let offset = (y * width + x) * 4
                let r = Int(bytes[offset])
                let g = Int(bytes[offset + 1])
                let b = Int(bytes[offset + 2])
                if r > 180 && g < 85 && b < 85 {
                    count += 1
                }
            }
        }
        return count
    }

    @MainActor
    func testRunActionsClickAnnotatesPostBatchScreenshotWithRedCrosshairWhenEnabled() async throws {
        let clickedPoint = CGPoint(x: 440, y: 280) // maps to image (220, 140) on 1280x800 -> 640x400

        for markerEnabled in [true, false] {
            let postFrame = try makeRealJPEGFrame(thumbByte: 220)
            let rawPostBytes = Data(postFrame.jpegData)
            let transport = BatchToolOutputRecorder()
            let cfg = EnvConfig(values: [
                "SKYDIVE_POINTER_MARKER": markerEnabled ? "1" : "0",
                "SKYDIVE_FAST_PATH": "1",
            ])
            let clickFired = expectation(description: "run_actions click fired (marker=\(markerEnabled))")

            let session = AgentSession(
                state: AppState(),
                config: cfg,
                realtime: transport,
                audio: AudioCaptureEngine(transportProvider: { (.builtIn, .builtIn) }),
                telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
                taskStore: try TaskStore(inMemory: true),
                actionGate: ActionGate(),
                autoSessionRecording: false,
                captureFrameHook: { _ in postFrame },
                audioStartHook: {},
                dockCheckHook: { _ in false },
                clickActionHook: { _, _, _, _ in clickFired.fulfill() },
                groundElementHook: { _, _, _, _, _, _, _, _, _ in
                    GroundedPoint(screenPoint: clickedPoint, bounds: nil, source: "test_grounder")
                },
                frontmostAppHook: { (name: "Microsoft Teams", bundleID: "com.microsoft.teams2", pid: 4242) },
                activeWindowHook: { _ in CGRect(x: 0, y: 0, width: 1280, height: 800) },
                typeTextActionHook: { _, _ in true },
                ensureExternalFocusHook: { false }
            )

            let args: [String: Any] = [
                "reason": "Click input and type greeting",
                "actions": [
                    ["type": "click", "target": "Search box"],
                    ["type": "type_text", "text": "hello", "submit": false],
                ],
            ]
            let argsData = try JSONSerialization.data(withJSONObject: args)
            let argsJSON = String(data: argsData, encoding: .utf8) ?? "{}"

            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.functionCall(callID: "call-batch-click-\(markerEnabled)", name: "run_actions", argumentsJSON: argsJSON))

            await fulfillment(of: [clickFired], timeout: 3.0)
            session.dispatchEventForTesting(.responseDone)

            for _ in 0..<60 {
                if !(await transport.outputs).isEmpty { break }
                try await Task.sleep(nanoseconds: 20_000_000)
            }

            let outputs = await transport.outputs
            let record = try XCTUnwrap(outputs.first)
            let outboundJPEG = try XCTUnwrap(record.attachedJPEG)
            let parsed = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(record.outputJSON.utf8)) as? [String: Any]
            )
            XCTAssertEqual(parsed["ok"] as? Bool, true)
            XCTAssertEqual(parsed["executed_steps"] as? Int, 2)
            // Stored frame bytes must never be mutated in either mode.
            XCTAssertEqual(postFrame.jpegData, rawPostBytes)

            let redPixels = try countRedCrosshairPixels(inJPEG: outboundJPEG, centerX: 220, centerY: 140)
            if markerEnabled {
                XCTAssertEqual(parsed["pointer_marker"] as? String, "red_crosshair_at_(440,280)")
                XCTAssertNotEqual(outboundJPEG, rawPostBytes)
                XCTAssertGreaterThan(redPixels, 80, "Expected red crosshair pixels on run_actions post-batch screenshot")
            } else {
                XCTAssertNil(parsed["pointer_marker"])
                XCTAssertEqual(outboundJPEG, rawPostBytes)
                XCTAssertEqual(redPixels, 0)
            }
        }
    }
}
