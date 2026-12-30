import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

private actor WatermarkRequestRecorder {
    private(set) var requests: [URLRequest] = []

    func record(_ request: URLRequest) {
        requests.append(request)
    }

    func count() -> Int {
        requests.count
    }

    func decodedBodies() throws -> [[String: Any]] {
        try requests.map { req in
            let body = try XCTUnwrap(req.httpBody)
            let obj = try JSONSerialization.jsonObject(with: body, options: [])
            return try XCTUnwrap(obj as? [String: Any])
        }
    }
}

private actor WatermarkEventCollector {
    private(set) var events: [RealtimeEvent] = []

    func append(_ event: RealtimeEvent) {
        events.append(event)
    }
}

final class DSLPrimitivesAndWatermarkTests: XCTestCase {

    // MARK: - 1. Watermark Batch Pruning & HTTP 400 Image Limit Auto-Recovery

    func testWatermarkBatchPruningKeeps11IntactThenPrunes12To4AndResetsServerChain() async throws {
        // Part A: Pure ResponsesConversationWindow watermark batch behavior (default maxRetainedScreenshots == nil)
        var window = ResponsesConversationWindow(
            instructions: "STATIC_WATERMARK_PROMPT",
            sessionID: "watermark-test"
        )
        XCTAssertNil(window.maxRetainedScreenshots)
        XCTAssertEqual(window.imageWatermarkThreshold, 12)
        XCTAssertEqual(window.imageWatermarkRetainCount, 4)

        var prefixAtTurn10: Data?
        for i in 1...11 {
            let marker: String? = (i == 1) ? "[custom archive marker #1]" : nil
            let img = ScreenImageAttachment(
                jpegData: Data("frame-\(i)".utf8),
                caption: "Frame \(i)",
                pruneMarker: marker
            )
            window.appendUserMessage(text: "Turn \(i)", images: [img], imageDetail: .auto)
            if i == 10 {
                prefixAtTurn10 = try JSONSerialization.data(
                    withJSONObject: Array(window.serializedInput().prefix(10)),
                    options: [.sortedKeys]
                )
            }
        }

        XCTAssertEqual(window.retainedScreenshotCount, 11, "11 images must stay strictly append-only without pruning")
        XCTAssertEqual(window.prunedScreenshotCount, 0)

        // Prefix items must remain byte-for-byte identical between turns 10 and 11 to preserve Azure Prompt Cache
        let prefixAtTurn11 = try JSONSerialization.data(
            withJSONObject: Array(window.serializedInput().prefix(10)),
            options: [.sortedKeys]
        )
        XCTAssertEqual(prefixAtTurn10, prefixAtTurn11, "Prefix must remain immutable between watermarks")

        // The 12th image triggers batch pruning of the oldest 8, retaining the newest 4.
        let img12 = ScreenImageAttachment(jpegData: Data("frame-12".utf8), caption: "Frame 12")
        window.appendUserMessage(text: "Turn 12", images: [img12], imageDetail: .auto)

        XCTAssertEqual(window.retainedScreenshotCount, 4)
        XCTAssertEqual(window.prunedScreenshotCount, 8)

        let serializedAfterWatermark = window.serializedInput()
        XCTAssertEqual(serializedAfterWatermark.count, 12)

        // Verify item #1 used custom pruneMarker and item #2 used default archivedScreenshotMarker
        let item1Content = try XCTUnwrap(serializedAfterWatermark[0]["content"] as? [[String: Any]])
        XCTAssertEqual(item1Content[2]["type"] as? String, "input_text")
        XCTAssertEqual(item1Content[2]["text"] as? String, "[custom archive marker #1]")

        let item2Content = try XCTUnwrap(serializedAfterWatermark[1]["content"] as? [[String: Any]])
        XCTAssertEqual(item2Content[2]["type"] as? String, "input_text")
        XCTAssertEqual(item2Content[2]["text"] as? String, ResponsesConversationWindow.archivedScreenshotMarker)

        // Only frames 9...12 should survive, in their original positions.
        for (index, item) in serializedAfterWatermark.enumerated() {
            let content = try XCTUnwrap(item["content"] as? [[String: Any]])
            XCTAssertEqual(content[2]["type"] as? String, index < 8 ? "input_text" : "input_image")
            if index >= 8 {
                let frame = Data("frame-\(index + 1)".utf8).base64EncodedString()
                XCTAssertEqual(content[2]["image_url"] as? String, "data:image/jpeg;base64,\(frame)")
            }
        }

        let prefixAfterFirstPrune = try JSONSerialization.data(
            withJSONObject: serializedAfterWatermark,
            options: [.sortedKeys]
        )

        // The next 7 images must leave the post-prune prefix intact.
        for i in 13...19 {
            window.appendScreenAttachment(jpegData: Data("frame-\(i)".utf8), caption: "Frame \(i)")
            XCTAssertEqual(window.retainedScreenshotCount, i - 8)
        }
        XCTAssertEqual(window.retainedScreenshotCount, 11)
        XCTAssertEqual(window.prunedScreenshotCount, 8)
        let prefixBeforeSecondPrune = try JSONSerialization.data(
            withJSONObject: Array(window.serializedInput().prefix(12)),
            options: [.sortedKeys]
        )
        XCTAssertEqual(prefixAfterFirstPrune, prefixBeforeSecondPrune, "Post-prune prefix must stay immutable until the next watermark")

        // The 20th image reaches 12 again, pruning 8 more.
        window.appendScreenAttachment(jpegData: Data("frame-20".utf8), caption: "Frame 20")
        XCTAssertEqual(window.retainedScreenshotCount, 4)
        XCTAssertEqual(window.prunedScreenshotCount, 16)

        // Part B: ResponsesClient synchronously resets server chain & emits telemetry when watermark pruning triggers
        let eventsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-watermark-telemetry-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: eventsURL) }

        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let telemetry = TelemetryLogger(
            config: cfg,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )
        let recorder = WatermarkRequestRecorder()

        let client = ResponsesClient(
            config: cfg,
            instructions: "STATIC_WATERMARK_CLIENT",
            sessionID: "wm-chain",
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "mock-key"] },
            streamExecutorOverride: { request in
                await recorder.record(request)
                let idx = await recorder.count()
                let sse = """
                event: response.created
                data: {"type":"response.created","response":{"id":"resp_wm_\(idx)"}}

                event: response.output_text.done
                data: {"type":"response.output_text.done","text":"ok_\(idx)"}

                event: response.completed
                data: {"type":"response.completed","response":{"id":"resp_wm_\(idx)","status":"completed","usage":{"input_tokens":500,"output_tokens":5}}}

                """
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    cont.yield(Data(sse.utf8))
                    cont.finish()
                }
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )

        // Append 10 images without triggering a response, then establish the chain on image 11.
        for i in 1...10 {
            try await client.sendScreenAttachment(Data("s-\(i)".utf8), caption: "s\(i)")
        }
        try await client.sendUserText("Turn 11", attachedJPEG: Data("s-11".utf8), triggerResponse: true)
        let ridAt11 = await client.currentServerResponseID()
        XCTAssertEqual(ridAt11, "resp_wm_1")
        let snapAt11 = await client.conversationSnapshot()
        XCTAssertEqual(snapAt11.retainedScreenshotCount, 11)
        XCTAssertEqual(snapAt11.prunedScreenshotCount, 0)

        // Adding image 12 must reset the chain immediately, even with triggerResponse: false.
        try await client.sendUserText("Turn 12", attachedJPEG: Data("s-12".utf8), triggerResponse: false)
        let ridAfterWatermark = await client.currentServerResponseID()
        let syncedAfterWatermark = await client.currentSyncedItemCount()
        let snapAt12 = await client.conversationSnapshot()
        XCTAssertNil(ridAfterWatermark, "Watermark batch prune must synchronously reset server chain")
        XCTAssertEqual(syncedAfterWatermark, 0)
        XCTAssertEqual(snapAt12.retainedScreenshotCount, 4)
        XCTAssertEqual(snapAt12.prunedScreenshotCount, 8)

        // Triggering response sends the full pruned window with NO previous_response_id and exactly 4 images
        try await client.createResponse()
        let bodies = try await recorder.decodedBodies()
        XCTAssertEqual(bodies.count, 2)
        XCTAssertNil(bodies[1]["previous_response_id"], "Post-watermark turn must rebuild a fresh server chain")
        let input2 = try XCTUnwrap(bodies[1]["input"] as? [[String: Any]])
        let imageCountInPayload = input2.reduce(into: 0) { acc, item in
            let parts = (item["content"] as? [[String: Any]]) ?? []
            acc += parts.filter { ($0["type"] as? String) == "input_image" }.count
        }
        XCTAssertEqual(imageCountInPayload, 4)
        let freshRID = await client.currentServerResponseID()
        XCTAssertEqual(freshRID, "resp_wm_2")

        // Verify telemetry recorded batch watermark pruning and active_image_count on responses.usage
        telemetry.flush()
        let rawTelemetry = try String(contentsOf: eventsURL, encoding: .utf8)
        let records: [[String: Any]] = rawTelemetry
            .split(separator: "\n")
            .compactMap { line in
                guard let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
                return obj
            }
        let pruneEvent = try XCTUnwrap(records.first(where: { ($0["name"] as? String) == "responses.image_watermark_pruned" }))
        XCTAssertEqual(pruneEvent["pruned_count"] as? Int, 8)
        XCTAssertEqual(pruneEvent["retained_count"] as? Int, 4)
        XCTAssertEqual(pruneEvent["total_pruned"] as? Int, 8)
        XCTAssertEqual(pruneEvent["threshold"] as? Int, 12)
        XCTAssertEqual(pruneEvent["retain_target"] as? Int, 4)
        XCTAssertEqual(pruneEvent["mode"] as? String, "batch_watermark")

        let usageEvents = records.filter { ($0["name"] as? String) == "responses.usage" }
        XCTAssertEqual(usageEvents.count, 2)
        XCTAssertEqual(usageEvents.compactMap { $0["active_image_count"] as? Int }, [11, 4])
    }

    func testConfigurableImageWatermarkEnvAndClamping() async throws {
        let defaultCfg = EnvConfig(values: [:])
        XCTAssertEqual(defaultCfg.responsesImageWatermarkThreshold, 12)
        XCTAssertEqual(defaultCfg.responsesImageWatermarkRetainCount, 4)

        let customCfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key",
            "SKYDIVE_RESPONSES_IMAGE_WATERMARK_THRESHOLD": "10",
            "SKYDIVE_RESPONSES_IMAGE_WATERMARK_RETAIN": "3"
        ])
        XCTAssertEqual(customCfg.responsesImageWatermarkThreshold, 10)
        XCTAssertEqual(customCfg.responsesImageWatermarkRetainCount, 3)

        let client = ResponsesClient(
            config: customCfg,
            instructions: "CUSTOM_WATERMARK",
            sessionID: "wm-custom",
            telemetry: TelemetryLogger(config: customCfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "mock-key"] }
        )

        for i in 1...9 {
            try await client.sendScreenAttachment(Data("c-\(i)".utf8), caption: "c\(i)")
        }
        let snapBefore = await client.conversationSnapshot()
        XCTAssertEqual(snapBefore.imageWatermarkThreshold, 10)
        XCTAssertEqual(snapBefore.imageWatermarkRetainCount, 3)
        XCTAssertEqual(snapBefore.retainedScreenshotCount, 9)
        XCTAssertEqual(snapBefore.prunedScreenshotCount, 0)

        try await client.sendScreenAttachment(Data("c-10".utf8), caption: "c10")
        let snapAfter = await client.conversationSnapshot()
        XCTAssertEqual(snapAfter.retainedScreenshotCount, 3)
        XCTAssertEqual(snapAfter.prunedScreenshotCount, 7)

        // Retain count >= threshold must clamp safely to threshold - 1 so pruning never fires every turn
        let clampedCfg = EnvConfig(values: [
            "SKYDIVE_RESPONSES_IMAGE_WATERMARK_THRESHOLD": "6",
            "SKYDIVE_RESPONSES_IMAGE_WATERMARK_RETAIN": "10"
        ])
        XCTAssertEqual(clampedCfg.responsesImageWatermarkThreshold, 6)
        XCTAssertEqual(clampedCfg.responsesImageWatermarkRetainCount, 5)

        // Invalid / non-positive values fall back cleanly to defaults (12 / 4)
        let invalidCfg = EnvConfig(values: [
            "SKYDIVE_RESPONSES_IMAGE_WATERMARK_THRESHOLD": "1",
            "SKYDIVE_RESPONSES_IMAGE_WATERMARK_RETAIN": "0"
        ])
        XCTAssertEqual(invalidCfg.responsesImageWatermarkThreshold, 12)
        XCTAssertEqual(invalidCfg.responsesImageWatermarkRetainCount, 4)
    }

    func testHTTP400MaximumImagesErrorAutoPrunesTo12AndRetriesOnce() async throws {
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://example-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key",
            // Keep all 21 images until the HTTP 400 so only recovery can trigger pruning.
            "SKYDIVE_RESPONSES_IMAGE_WATERMARK_THRESHOLD": "40"
        ])
        let recorder = WatermarkRequestRecorder()
        let collector = WatermarkEventCollector()

        let client = ResponsesClient(
            config: cfg,
            instructions: "STATIC_IMAGE_RECOVERY",
            sessionID: "img-400-rec",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            headersProviderOverride: { ["api-key": "mock-key"] },
            streamExecutorOverride: { request in
                await recorder.record(request)
                let idx = await recorder.count()
                switch idx {
                case 1:
                    // Turn 1 succeeds and establishes server chain resp_chain_1
                    let sse = """
                    event: response.created
                    data: {"type":"response.created","response":{"id":"resp_chain_1"}}

                    event: response.output_text.done
                    data: {"type":"response.output_text.done","text":"turn1_ok"}

                    event: response.completed
                    data: {"type":"response.completed","response":{"id":"resp_chain_1","status":"completed","usage":{"input_tokens":600,"output_tokens":8}}}

                    """
                    let stream = AsyncThrowingStream<Data, Error> { cont in
                        cont.yield(Data(sse.utf8))
                        cont.finish()
                    }
                    return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)

                case 2:
                    // Turn 2 hits Azure HTTP 400 maximum number of images error
                    let errJSON = #"{"error":{"code":"invalid_request_error","message":"Exceeded Maximum Number of Images (50) allowed in the request."}}"#
                    let stream = AsyncThrowingStream<Data, Error> { cont in
                        cont.yield(Data(errJSON.utf8))
                        cont.finish()
                    }
                    return ResponsesHTTPStreamResponse(statusCode: 400, chunks: stream)

                default:
                    // Automatic 1-shot recovery retry succeeds with HTTP 200
                    let sse = """
                    event: response.created
                    data: {"type":"response.created","response":{"id":"resp_recovered_12"}}

                    event: response.output_text.done
                    data: {"type":"response.output_text.done","text":"recovered_ok"}

                    event: response.completed
                    data: {"type":"response.completed","response":{"id":"resp_recovered_12","status":"completed","usage":{"input_tokens":450,"output_tokens":10}}}

                    """
                    let stream = AsyncThrowingStream<Data, Error> { cont in
                        cont.yield(Data(sse.utf8))
                        cont.finish()
                    }
                    return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
                }
            }
        )

        await client.setEventHandler { event in
            Task { await collector.append(event) }
        }

        // Seed 20 images (below 40 watermark) and establish server chain on Turn 1
        for i in 1...19 {
            try await client.sendScreenAttachment(Data("img-\(i)".utf8), caption: "img \(i)")
        }
        try await client.sendUserText("Turn 1", attachedJPEG: Data("img-20".utf8), triggerResponse: true)
        let rid1 = await client.currentServerResponseID()
        XCTAssertEqual(rid1, "resp_chain_1")
        let beforeRecovery = await client.conversationSnapshot()
        XCTAssertEqual(beforeRecovery.retainedScreenshotCount, 20)
        XCTAssertEqual(beforeRecovery.prunedScreenshotCount, 0)

        // Turn 2 triggers HTTP 400 -> auto prunes down to 12 images, clears previous_response_id, retries seamlessly
        try await client.sendUserText("Turn 2", attachedJPEG: Data("img-21".utf8), triggerResponse: true)

        let bodies = try await recorder.decodedBodies()
        XCTAssertEqual(bodies.count, 3, "Must send Turn 1, initial Turn 2 (400), and exactly one recovered retry")
        XCTAssertEqual(bodies[1]["previous_response_id"] as? String, "resp_chain_1")
        XCTAssertNil(bodies[2]["previous_response_id"], "Recovery retry must drop previous_response_id")

        let retryInput = try XCTUnwrap(bodies[2]["input"] as? [[String: Any]])
        let retryImageCount = retryInput.reduce(into: 0) { acc, item in
            let parts = (item["content"] as? [[String: Any]]) ?? []
            acc += parts.filter { ($0["type"] as? String) == "input_image" }.count
        }
        XCTAssertEqual(retryImageCount, 12, "HTTP 400 recovery must retain exactly 12 most recent images")

        let snap = await client.conversationSnapshot()
        XCTAssertEqual(snap.retainedScreenshotCount, 12)
        XCTAssertEqual(snap.prunedScreenshotCount, 9, "21 total images pruned down to 12 must prune 9")

        let recoveredRID = await client.currentServerResponseID()
        XCTAssertEqual(recoveredRID, "resp_recovered_12")

        try await Task.sleep(nanoseconds: 30_000_000)
        let emittedErrors = await collector.events.compactMap { ev -> String? in
            if case .error(let msg) = ev { return msg }
            return nil
        }
        XCTAssertTrue(emittedErrors.isEmpty, "Transparent HTTP 400 image-limit recovery must not surface an error event")

        // Verify classifier recognizes case-insensitive image limit error only on HTTP 400
        XCTAssertTrue(ResponsesClient.isImageLimitError(
            statusCode: 400,
            detail: "Exceeded maximum number of images (50) allowed in the request."
        ))
        XCTAssertFalse(ResponsesClient.isImageLimitError(
            statusCode: 500,
            detail: "Exceeded maximum number of images (50) allowed in the request."
        ))
    }

    // MARK: - 2. GlassPlatter Synchronized Label Drag & Close Policy

    @MainActor
    func testGlassPlatterMoveAndCloseSynchronizeContainedLabels() {
        let state = AppState()
        let desktop = CGRect(x: 0, y: 0, width: 1000, height: 1000)

        state.glassPlatters.append(GlassPlatter(
            id: "reply_bg",
            screenRect: CGRect(x: 200, y: 200, width: 300, height: 120),
            tint: DrawnShapeColor.parse("black"),
            cornerRadius: 16
        ))
        // Inside platter: (220, 220) -> normalized (0.22, 0.22)
        state.floatingLabels.append(FloatingLabel(
            id: "inside_lbl",
            text: "Inside reply text",
            x: 0.22,
            y: 0.22,
            color: "white",
            fontSize: 16,
            backing: .off,
            anchorTopLeft: true
        ))
        // Outside platter: (800, 800) -> normalized (0.80, 0.80)
        state.floatingLabels.append(FloatingLabel(
            id: "outside_lbl",
            text: "Independent label",
            x: 0.80,
            y: 0.80,
            color: "cyan",
            fontSize: 16,
            backing: .off,
            anchorTopLeft: true
        ))

        // Drag platter by (+100, +50) -> contained label shifts by (+0.10, +0.05); outside label stays put
        state.moveGlassPlatter(id: "reply_bg", toScreenOrigin: CGPoint(x: 300, y: 250), desktopBounds: desktop)
        let movedInside = state.floatingLabels.first(where: { $0.id == "inside_lbl" })
        let untouchedOutside = state.floatingLabels.first(where: { $0.id == "outside_lbl" })
        XCTAssertEqual(movedInside?.x ?? -1, 0.32, accuracy: 0.001)
        XCTAssertEqual(movedInside?.y ?? -1, 0.27, accuracy: 0.001)
        XCTAssertEqual(untouchedOutside?.x ?? -1, 0.80, accuracy: 0.001)
        XCTAssertEqual(untouchedOutside?.y ?? -1, 0.80, accuracy: 0.001)

        // Closing the platter removes contained label while keeping independent outside label
        XCTAssertTrue(state.removeGlassPlatter(id: "reply_bg", desktopBounds: desktop))
        XCTAssertFalse(state.glassPlatters.contains(where: { $0.id == "reply_bg" }))
        XCTAssertFalse(state.floatingLabels.contains(where: { $0.id == "inside_lbl" }))
        XCTAssertTrue(state.floatingLabels.contains(where: { $0.id == "outside_lbl" }))
    }

    // MARK: - 3. ScreenShape Group Move/Scale/Clear & Label Pixel/Normalized Compatibility

    @MainActor
    func testScreenShapeClearMatchingByGroupAndIDDoesNotAffectOtherGroups() {
        let flowerCenter = ScreenShape(
            kind: .circle,
            color: DrawnShapeColor.parse("yellow"),
            lineWidth: 4,
            center: CGPoint(x: 400, y: 360),
            radius: 20,
            rect: CGRect(x: 380, y: 340, width: 40, height: 40),
            group: "flower",
            shapeID: "flower_core"
        )
        let flowerPetal = ScreenShape(
            kind: .polyline,
            color: DrawnShapeColor.parse("pink"),
            lineWidth: 4,
            rect: CGRect(x: 360, y: 300, width: 80, height: 120),
            points: [CGPoint(x: 360, y: 360), CGPoint(x: 400, y: 300), CGPoint(x: 440, y: 360), CGPoint(x: 400, y: 420)],
            closed: true,
            smooth: true,
            group: "flower",
            shapeID: "flower_petal"
        )
        let standaloneCircle = ScreenShape(
            kind: .circle,
            color: DrawnShapeColor.parse("red"),
            lineWidth: 4,
            center: CGPoint(x: 920, y: 360),
            radius: 50,
            rect: CGRect(x: 870, y: 310, width: 100, height: 100),
            group: "badge",
            shapeID: "red_ring"
        )

        let state = AppState()
        state.addShape(flowerCenter)
        state.addShape(flowerPetal)
        state.addShape(standaloneCircle)

        // Precise clearShapes(matching:) by group and by shapeID
        XCTAssertEqual(state.clearShapes(matching: "nonexistent"), 0)
        XCTAssertEqual(state.clearShapes(matching: "flower"), 2)
        XCTAssertEqual(state.drawnShapes.count, 1)
        XCTAssertEqual(state.drawnShapes.first?.shapeID, "red_ring")

        XCTAssertEqual(state.clearShapes(matching: "red_ring"), 1)
        XCTAssertTrue(state.drawnShapes.isEmpty)
    }

    @MainActor
    func testNormalizeLabelCoordinateHandlesPixelAndNormalizedCoordinates() throws {
        let ref1280 = CGSize(width: 1280, height: 720)

        // Pixel coordinates (650, 205) on 1280x720 must normalize to (~0.508, ~0.285), NEVER clamp to (0.98, 0.96)
        let normalized = AppState.normalizeLabelCoordinate(x: 650, y: 205, referenceSize: ref1280)
        XCTAssertEqual(normalized.x, 650.0 / 1280.0, accuracy: 1e-4)
        XCTAssertEqual(normalized.y, 205.0 / 720.0, accuracy: 1e-4)
        XCTAssertEqual(normalized.x, 0.508, accuracy: 0.001)
        XCTAssertEqual(normalized.y, 0.285, accuracy: 0.001)

        // Already-normalized [0..1] coordinates stay preserved verbatim
        let kept = AppState.normalizeLabelCoordinate(x: 0.35, y: 0.22, referenceSize: ref1280)
        XCTAssertEqual(kept.x, 0.35, accuracy: 1e-6)
        XCTAssertEqual(kept.y, 0.22, accuracy: 1e-6)

        // Mixed edge: x=0, y=360 (y > 1 triggers pixel mode for both axes)
        let edgePixel = AppState.normalizeLabelCoordinate(x: 0, y: 360, referenceSize: ref1280)
        XCTAssertEqual(edgePixel.x, 0.02, accuracy: 1e-6)
        XCTAssertEqual(edgePixel.y, 0.50, accuracy: 1e-6)

        // AppState.upsertFloatingLabel uses referenceSize seamlessly
        let state = AppState()
        let saved = try XCTUnwrap(state.upsertFloatingLabel(
            id: "ethan",
            text: "Ethan",
            x: 650,
            y: 205,
            referenceSize: ref1280
        ))
        XCTAssertEqual(saved.x, 650.0 / 1280.0, accuracy: 1e-4)
        XCTAssertEqual(saved.y, 205.0 / 720.0, accuracy: 1e-4)
    }

    // MARK: - 4. SymbolicHotKeys & CommandExecutor Hold/Release Primitives

    func testSymbolicShortcutMappingAndAll34HotKeys() {
        XCTAssertEqual(SymbolicHotKey.allCases.count, 34, "Must expose all 34 macOS Symbolic HotKeys")

        let expectedIDs: [(String, SymbolicHotKey, Int)] = [
            ("show_desktop", .showDesktop, 36),
            ("mission_control", .missionControl, 32),
            ("application_windows", .applicationWindows, 33),
            ("space_left", .spaceLeft, 79),
            ("space_right", .spaceRight, 81),
            ("spotlight", .spotlight, 64),
            ("toggle_dock_autohide", .toggleDockAutohide, 52),
            ("screenshot_region_to_clipboard", .screenshotRegionToClipboard, 31)
        ]

        for (raw, expectedShortcut, expectedID) in expectedIDs {
            let parsed = SymbolicHotKey.parse(raw)
            XCTAssertEqual(parsed, expectedShortcut)
            XCTAssertEqual(parsed?.appleSymbolicHotKeyID, expectedID)
        }
        XCTAssertEqual(SymbolicHotKey.parse("Show-Desktop"), .showDesktop)
        XCTAssertEqual(SymbolicHotKey.parse("application windows"), .applicationWindows)
        XCTAssertNil(SymbolicHotKey.parse("nonexistent_shortcut"))

        // Verify fallback keystroke bindings match standard macOS defaults
        XCTAssertEqual(SymbolicHotKey.spotlight.fallbackKeystroke.keyCode, 49)
        XCTAssertEqual(SymbolicHotKey.spotlight.fallbackKeystroke.flags, .maskCommand)
        XCTAssertEqual(SymbolicHotKey.spaceLeft.fallbackKeystroke.keyCode, 123)
        XCTAssertEqual(SymbolicHotKey.spaceLeft.fallbackKeystroke.flags, .maskControl)
        XCTAssertEqual(SymbolicHotKey.toggleDockAutohide.fallbackKeystroke.keyCode, 2)
        XCTAssertEqual(SymbolicHotKey.toggleDockAutohide.fallbackKeystroke.flags, [.maskAlternate, .maskCommand])
    }

    func testHoldAndReleaseTargetLifecycleAndStrictReleaseFirstGuards() async throws {
        let executor = CommandExecutor(
            settings: DesktopInput.Settings(cursorSpeedPreset: .fast, postEvents: false),
            coordinateSpace: DisplayCoordinateSpace(
                frameWidth: 1280,
                frameHeight: 720,
                screenBounds: CGRect(x: 0, y: 0, width: 1280, height: 720)
            )
        )
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)

        // Hold modifier, mouse button, and regular key
        _ = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("hold shift", pictureBounds: bounds))
        _ = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("hold left", pictureBounds: bounds))
        _ = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("hold space", pictureBounds: bounds))

        let snap = executor.state
        XCTAssertEqual(snap.heldKeys.count, 2)
        XCTAssertEqual(snap.heldButtons.map(\.button), [.left])
        XCTAssertEqual(snap.activeModifierFlags, .maskShift)

        // Strict release-first guards: re-holding mouse button, pressing held key, text, hotkey, confirm all reject
        do {
            _ = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("hold right", pictureBounds: bounds))
            XCTFail("Expected mouseButtonAlreadyHeld")
        } catch let err as DesktopControlError {
            XCTAssertEqual(err, .mouseButtonAlreadyHeld)
        }

        do {
            _ = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("press space", pictureBounds: bounds))
            XCTFail("Expected keyAlreadyHeld")
        } catch let err as DesktopControlError {
            XCTAssertEqual(err.localizedDescription, "space is already held. Use release before tapping it.")
        }

        do {
            _ = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("text hello", pictureBounds: bounds))
            XCTFail("Expected useReleaseBeforeText")
        } catch let err as DesktopControlError {
            XCTAssertEqual(err, .useReleaseBeforeText)
        }

        do {
            _ = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("hotkey spotlight", pictureBounds: bounds))
            XCTFail("Expected useReleaseBeforeHotkey")
        } catch let err as DesktopControlError {
            XCTAssertEqual(err, .useReleaseBeforeHotkey)
        }

        // Unheld key press (`press tab`) succeeds even while other keys are held
        let tabRes = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("press tab", pictureBounds: bounds))
        XCTAssertFalse(tabRes.summary.isEmpty)

        // Atomic `release` clears all held keys, modifiers, and buttons
        let rel = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("release", pictureBounds: bounds))
        XCTAssertTrue(rel.summary.contains("3"))
        XCTAssertFalse(executor.state.hasAnyHeldInput)
        XCTAssertEqual(executor.state.activeModifierFlags, [])

        // Idempotent second release releases 0
        let rel2 = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("release", pictureBounds: bounds))
        XCTAssertTrue(rel2.summary.contains("0"))

        // After release, `press space` and `text hello` succeed cleanly
        _ = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("press space", pictureBounds: bounds))
        _ = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("text hello", pictureBounds: bounds))
    }

    func testClickInheritsHeldModifierFlagsAndMovesSmoothlyWhenHeld() async throws {
        let executor = CommandExecutor(
            settings: DesktopInput.Settings(cursorSpeedPreset: .fast, postEvents: false),
            coordinateSpace: DisplayCoordinateSpace(
                frameWidth: 1280,
                frameHeight: 720,
                screenBounds: CGRect(x: 0, y: 0, width: 1280, height: 720)
            )
        )
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)
        let visited = LockedBox<[CGPoint]>([])
        executor.delegates.onCursorMoved = { pt in visited.withLock { $0.append(pt) } }

        // 1. Unheld move snaps directly to target
        _ = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("move 100,200", pictureBounds: bounds))
        XCTAssertEqual(executor.state.cursorPosition.x, 100, accuracy: 0.5)
        XCTAssertEqual(executor.state.cursorPosition.y, 200, accuracy: 0.5)

        // 2. Orthogonal `hold option` -> `click` preserves held modifier until explicit `release`
        _ = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("hold option", pictureBounds: bounds))
        XCTAssertEqual(executor.state.activeModifierFlags, .maskAlternate)
        _ = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("click left", pictureBounds: bounds))
        XCTAssertEqual(executor.state.activeModifierFlags, .maskAlternate)

        // 3. Held mouse drag (`hold left` -> `move 500,600`) interpolates multiple waypoints
        visited.withLock { $0.removeAll() }
        _ = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("hold left", pictureBounds: bounds))
        _ = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("move 500,600", pictureBounds: bounds))
        let seg1 = visited.withLock { $0 }
        XCTAssertEqual(seg1.count, CursorMovementPlan.defaultDragStepCount)
        XCTAssertEqual(seg1.last?.x ?? -1, 500, accuracy: 0.5)
        XCTAssertEqual(seg1.last?.y ?? -1, 600, accuracy: 0.5)

        // Release all
        _ = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("release", pictureBounds: bounds))
        XCTAssertFalse(executor.state.hasAnyHeldInput)
    }

    @MainActor
    func testSharedBluePointerArrowShapeHotspotAndCloudOrbReuse() {
        let arrowRect = CGRect(x: 0, y: 0, width: 22, height: 26)
        let path = AgentPointerArrowShape().path(in: arrowRect)
        let bounds = path.boundingRect
        XCTAssertEqual(bounds.minX, 0.0, accuracy: 0.01, "Arrow tip hotspot must sit precisely at x=0")
        XCTAssertEqual(bounds.minY, 0.0, accuracy: 0.01, "Arrow tip hotspot must sit precisely at y=0")

        let cursorView = SkydiveBluePointerArrowView(width: 22, height: 26, clickGlowOpacity: 0.5)
        XCTAssertEqual(cursorView.width, 22)
        XCTAssertEqual(cursorView.height, 26)

        let listeningBlossom = BlossomSurfaceView(
            state: BlossomSurfaceState(blossomProgress: 1.0, blossomDiameter: 68, voiceLevel: 0.3, isVoiceActive: true)
        )
        let mutedBlossom = BlossomSurfaceView(
            state: BlossomSurfaceState(blossomProgress: 1.0, blossomDiameter: 68, voiceLevel: 0.0, isVoiceActive: true, isMuted: true)
        )
        let workingBlossom = BlossomSurfaceView(
            state: BlossomSurfaceState(blossomProgress: 1.0, blossomDiameter: 68, voiceLevel: 0.5, isWorking: true)
        )
        XCTAssertEqual(listeningBlossom.state.blossomDiameter, 68)
        XCTAssertEqual(mutedBlossom.state.blossomDiameter, 68)
        XCTAssertEqual(workingBlossom.state.blossomDiameter, 68)
        XCTAssertTrue(mutedBlossom.state.isMuted)

        // Crystal orb PNGs are completely retired; zero PNG assets remain in Sources/CopilotSkydive/Resources.
        let repoResourcesDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/CopilotSkydive/Resources")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: repoResourcesDir.appendingPathComponent("skydive_listening.png").path),
            "skydive_listening.png must be retired"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: repoResourcesDir.appendingPathComponent("skydive_responding.png").path),
            "skydive_responding.png must be retired"
        )
    }

    // MARK: - 5. Original ChatGPT Skydive Canvas: pen/arc/fill/platter/canvas/InkTracking/text1

    @MainActor
    func testFreehandPenCatmullRomAndCanonicalVectorCommands() throws {
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)

        // 1. Canonical 32-command `ink` (`pen`) + Catmull-Rom smooth cubic Bézier path
        let penCmd = try DesktopCommandSyntax.parseCommandLine("pen pink 5 400,300 450,250 520,280 560,340", pictureBounds: bounds)
        XCTAssertEqual(penCmd.kind, .ink)
        XCTAssertEqual(penCmd.ink?.tool, .pen)
        XCTAssertEqual(penCmd.ink?.points.count, 4)

        let penShape = DrawnShape(
            kind: .pen,
            color: DrawnShapeColor.parse("pink"),
            lineWidth: 5.0,
            points: [
                CGPoint(x: 400, y: 300),
                CGPoint(x: 450, y: 250),
                CGPoint(x: 520, y: 280),
                CGPoint(x: 560, y: 340)
            ],
            group: "flower"
        )
        var hasCubicCurve = false
        InkPathBuilder.catmullRomPath(points: penShape.points ?? [], closed: false).forEach { elem in
            if case .curve = elem { hasCubicCurve = true }
        }
        XCTAssertTrue(hasCubicCurve, "Catmull-Rom freehand ink must emit smooth cubic Bézier segments")

        // 2. Direct canonical 32-command shapes: `pen5`, `arc`, `fill`, `box`
        let pen5Cmd = try DesktopCommandSyntax.parseCommandLine("pen5 green 100,500 120,420 140,360", pictureBounds: bounds)
        XCTAssertEqual(pen5Cmd.kind, .ink)
        XCTAssertEqual(pen5Cmd.ink?.tool, .pen5)

        let arcCmd = try DesktopCommandSyntax.parseCommandLine("arc 640,360,90,0,180 orange width 4 id smile", pictureBounds: bounds)
        XCTAssertEqual(arcCmd.kind, .arc)
        XCTAssertEqual(arcCmd.placement?.startAngle ?? -1, 0, accuracy: 0.01)
        XCTAssertEqual(arcCmd.placement?.endAngle ?? -1, 180, accuracy: 0.01)
        XCTAssertEqual(arcCmd.placement?.id, "smile")

        let fillCmd = try DesktopCommandSyntax.parseCommandLine("fill 100,100,300,220 yellow id shade", pictureBounds: bounds)
        XCTAssertEqual(fillCmd.kind, .fill)
        XCTAssertEqual(fillCmd.style?.fillColor, "yellow")
        XCTAssertEqual(fillCmd.placement?.id, "shade")

        let boxCmd = try DesktopCommandSyntax.parseCommandLine("box 200,120,460,260 fill blue stroke white width 3 id cardbox", pictureBounds: bounds)
        XCTAssertEqual(boxCmd.kind, .box)
        XCTAssertEqual(boxCmd.style?.strokeColor, "white")
        XCTAssertEqual(boxCmd.style?.fillColor, "blue")
        XCTAssertEqual(boxCmd.placement?.id, "cardbox")
    }

    @MainActor
    func testWindowAtAttachmentVisibilityInkCloseHitTesterPlatterCanvasAndFreeSayAnchor() async throws {
        // 1. `windowAtAttachment` visibility filtering across app switches
        let state = AppState()
        state.activeExternalAppPID = 1001

        let teamsShape = DrawnShape(
            kind: .circle,
            color: DrawnShapeColor.parse("cyan"),
            center: CGPoint(x: 320, y: 240),
            radius: 40,
            rect: CGRect(x: 280, y: 200, width: 80, height: 80),
            group: "teams_ring",
            attachedAppPID: 1001
        )
        let safariShape = DrawnShape(
            kind: .rect,
            color: DrawnShapeColor.parse("red"),
            rect: CGRect(x: 600, y: 200, width: 120, height: 80),
            group: "safari_box",
            attachedAppPID: 2002
        )
        state.addShape(teamsShape)
        state.addShape(safariShape)
        _ = state.upsertFloatingLabel(id: "t1", text: "Teams Note", x: 0.3, y: 0.2, attachedAppPID: 1001)
        _ = state.upsertGlassPlatter(id: "p1", screenRect: CGRect(x: 100, y: 100, width: 280, height: 140), attachedAppPID: 1001)

        XCTAssertEqual(state.visibleDesktopShapes.map(\.group), ["teams_ring"])
        XCTAssertEqual(state.visibleDesktopLabels.map(\.id), ["t1"])
        XCTAssertEqual(state.visibleDesktopPlatters.map(\.id), ["p1"])

        // Switching active external app to Safari (2002) hides Teams items & reveals Safari items
        state.activeExternalAppPID = 2002
        XCTAssertEqual(state.visibleDesktopShapes.map(\.group), ["safari_box"])
        XCTAssertTrue(state.visibleDesktopLabels.isEmpty)
        XCTAssertTrue(state.visibleDesktopPlatters.isEmpty)

        // Switching back to Teams (1001) restores all Teams items intact
        state.activeExternalAppPID = 1001
        XCTAssertEqual(state.visibleDesktopShapes.map(\.group), ["teams_ring"])
        XCTAssertEqual(state.visibleDesktopLabels.count, 1)
        XCTAssertEqual(state.visibleDesktopPlatters.count, 1)

        // 2. `InkCloseHitTester` hits hovered shape group or label and places close button inside display bounds
        let display = CGRect(x: 0, y: 0, width: 1280, height: 720)
        let hitShape = InkCloseHitTester.hitTest(
            cursorCGPoint: CGPoint(x: 320, y: 240),
            shapes: state.visibleDesktopShapes,
            labels: [],
            displayBounds: display
        )
        if case .shapeGroup(let key, let ids, _) = hitShape {
            XCTAssertEqual(key, "group:teams_ring")
            XCTAssertEqual(ids, [teamsShape.id])
        } else {
            XCTFail("Expected InkCloseHitTester to hit teams_ring shape group")
        }
        let miss = InkCloseHitTester.hitTest(
            cursorCGPoint: CGPoint(x: 1180, y: 680),
            shapes: state.visibleDesktopShapes,
            labels: state.visibleDesktopLabels,
            displayBounds: display
        )
        XCTAssertNil(miss)

        // 3. Canonical `text1` ink parsing
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)
        let text1Cmd = try DesktopCommandSyntax.parseCommandLine("text1 cyan 24 640,180:Score +1", pictureBounds: bounds)
        XCTAssertEqual(text1Cmd.kind, .ink)
        XCTAssertEqual(text1Cmd.ink?.tool, .text1)
        XCTAssertEqual(text1Cmd.ink?.text, "Score +1")
        XCTAssertEqual(text1Cmd.ink?.color, "cyan")
        XCTAssertEqual(text1Cmd.ink?.size ?? -1, 24, accuracy: 0.01)

        // 4. End-to-end `platter`, `canvas open`, `canvas.list` in DesktopSession
        actor CanvasMockTransport: RealtimeTransport {
            var userTexts: [String] = []
            func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {}
            func connected() async -> Bool { true }
            func connect() async throws {}
            func disconnect() async {}
            func appendAudioPCM16(_ pcmData: Data) async {}
            func sendScreenAttachment(_ jpegData: Data, caption: String) async throws {}
            func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
                userTexts.append(text)
            }
            func sendUserText(_ text: String, attachedImages: [ScreenImageAttachment], triggerResponse: Bool) async throws {
                userTexts.append(text)
            }
            func sendToolResult(callID: String, outputJSON: String, triggerResponse: Bool) async throws {}
            func createResponse() async throws {}
            func cancelResponse() async {}
        }
        let transport = CanvasMockTransport()
        let syntheticFrame = makeSharedSyntheticFrame(
            screenRect: CGRect(x: 0, y: 0, width: 1280, height: 720),
            imageWidth: 1280,
            imageHeight: 720
        )
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in syntheticFrame },
                frontmostApp: { ("Safari", "com.apple.Safari", 2002) }
            )
        )
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("""
        platter 120,120,460,300 tint cyan radius 24 id notes_bg
        canvas open id board1 title "草稿板" 200,140,500,360
        白板已建好
        stop
        """))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if state.glassPlatters.contains(where: { $0.id == "notes_bg" }) && !state.streamingAnswer.isEmpty { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertTrue(state.glassPlatters.contains(where: { $0.id == "notes_bg" }))
        XCTAssertEqual(state.streamingAnswer, "白板已建好")
        // Explicit `stop` after platter + canvas open + prose must complete in 1 turn without continuation.
        try await Task.sleep(nanoseconds: 60_000_000)
        let contCountBeforeList = (await transport.userTexts).count
        XCTAssertEqual(contCountBeforeList, 0, "Overlay platter+canvas+prose+stop must finish in 1 turn")

        // `canvas.list` is a read-only observation query and returns open board metadata in continuation
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("canvas.list\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 1 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let listReply = (await transport.userTexts)[0]
        XCTAssertTrue(listReply.contains("board1"), "canvas.list must report open canvas ID: \(listReply)")
        XCTAssertTrue(listReply.contains("200,140,500,360"), "canvas.list must report canvas picture bounds: \(listReply)")
    }

    // MARK: - 6. `move X,Y [SPEED]`, CursorSpeedPreset & Decoupled `click` / `hold`

    private final class LockedBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value
        init(_ value: Value) { self.value = value }
        func withLock<R>(_ body: (inout Value) -> R) -> R {
            lock.lock()
            defer { lock.unlock() }
            return body(&value)
        }
    }

    func testCursorSpeedPresetLogarithmicTimingExplicitLinearSpeedAndPersistence() {
        // 1. `.fast` preset: unheld snaps immediately (0ms), held drag uses 8-step ~48ms interpolation
        let fastUnheld = CursorMovementPlan.plan(distance: 800, isDragging: false, explicitSpeedPtPerSec: nil, preset: .fast)
        XCTAssertTrue(fastUnheld.isImmediate)
        XCTAssertEqual(fastUnheld.durationSeconds, 0.0, accuracy: 1e-9)
        XCTAssertEqual(fastUnheld.steps, 1)

        let fastDrag = CursorMovementPlan.plan(distance: 800, isDragging: true, explicitSpeedPtPerSec: nil, preset: .fast)
        XCTAssertFalse(fastDrag.isImmediate)
        XCTAssertEqual(fastDrag.steps, CursorMovementPlan.defaultDragStepCount)
        XCTAssertEqual(fastDrag.stepDelayUs, CursorMovementPlan.defaultDragStepDelayUs)

        // 2. `.balanced` (1200 pt/s) & `.deliberate` (650 pt/s) logarithmic curve:
        //    duration = (600 / rate) * log2(1 + distance / 600), clamped to [0.04, 1.5]
        let bal600 = CursorMovementPlan.plan(distance: 600, isDragging: false, explicitSpeedPtPerSec: nil, preset: .balanced)
        XCTAssertFalse(bal600.isImmediate)
        // At distance == 600, log2(1 + 1) == 1.0 -> duration = 600 / 1200 = 0.5s -> ~30 steps at 60Hz
        XCTAssertEqual(bal600.durationSeconds, 0.5, accuracy: 1e-4)
        XCTAssertEqual(bal600.steps, 30)

        let delib600 = CursorMovementPlan.plan(distance: 600, isDragging: false, explicitSpeedPtPerSec: nil, preset: .deliberate)
        XCTAssertFalse(delib600.isImmediate)
        // At distance == 600, duration = 600 / 650 = 0.9231s -> ~55 steps at 60Hz
        XCTAssertEqual(delib600.durationSeconds, 600.0 / 650.0, accuracy: 1e-4)
        XCTAssertEqual(delib600.steps, Int(((600.0 / 650.0) * 60.0).rounded()))
        XCTAssertGreaterThan(delib600.durationSeconds, bal600.durationSeconds)

        // Tiny distance clamps at 0.04s floor; huge distance clamps at 1.5s ceiling
        let balTiny = CursorMovementPlan.plan(distance: 2, isDragging: false, explicitSpeedPtPerSec: nil, preset: .balanced)
        XCTAssertEqual(balTiny.durationSeconds, CursorSpeedPreset.minPresetDurationSeconds, accuracy: 1e-6)
        let delibHuge = CursorMovementPlan.plan(distance: 50_000, isDragging: false, explicitSpeedPtPerSec: nil, preset: .deliberate)
        XCTAssertEqual(delibHuge.durationSeconds, CursorSpeedPreset.maxPresetDurationSeconds, accuracy: 1e-6)

        // 3. Explicit `SPEED` override:
        //    - unheld > 6000 pt/s snaps immediately (0ms)
        //    - held drag > 6000 pt/s still runs linear timed drag (minimum clamp 0.016s, >= 2 steps)
        //    - explicit linear `distance / speed` (e.g. 600pt at 600pt/s == 1.0s == 60 steps)
        let snapUnheld = CursorMovementPlan.plan(distance: 600, isDragging: false, explicitSpeedPtPerSec: 6500, preset: .deliberate)
        XCTAssertTrue(snapUnheld.isImmediate)
        XCTAssertEqual(snapUnheld.durationSeconds, 0.0)

        let fastExplicitDrag = CursorMovementPlan.plan(distance: 600, isDragging: true, explicitSpeedPtPerSec: 6500, preset: .fast)
        XCTAssertFalse(fastExplicitDrag.isImmediate, "Drags with explicit speed must remain interpolated, never snap instantaneously")
        XCTAssertGreaterThanOrEqual(fastExplicitDrag.steps, 2)

        let linear600 = CursorMovementPlan.plan(distance: 600, isDragging: false, explicitSpeedPtPerSec: 600, preset: .fast)
        XCTAssertFalse(linear600.isImmediate)
        XCTAssertEqual(linear600.durationSeconds, 1.0, accuracy: 1e-6)
        XCTAssertEqual(linear600.steps, 60)

        let slowClamped = CursorMovementPlan.plan(distance: 600, isDragging: false, explicitSpeedPtPerSec: 1.0, preset: .fast)
        XCTAssertEqual(slowClamped.durationSeconds, CursorSpeedPreset.maxExplicitDurationSeconds, accuracy: 1e-6)
        XCTAssertEqual(slowClamped.steps, 480)

        // 4. UserDefaults persistence (isolated suite) + prompt preset reflection
        let suiteName = "com.copilot.skydive.test.cursorPreset.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(CursorSpeedPreset.loadSaved(defaults: defaults), .fast)
        CursorSpeedPreset.balanced.save(defaults: defaults)
        XCTAssertEqual(CursorSpeedPreset.loadSaved(defaults: defaults), .balanced)
        CursorSpeedPreset.deliberate.save(defaults: defaults)
        XCTAssertEqual(CursorSpeedPreset.loadSaved(defaults: defaults), .deliberate)

        let baselinePrompt = SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(cursorSpeedPreset: .balanced)
        )
        for preset in CursorSpeedPreset.allCases {
            let prompt = SkydiveSystemPrompt.buildSessionPrompt(
                config: SkydiveSystemPrompt.SessionConfiguration(cursorSpeedPreset: preset)
            )
            XCTAssertEqual(prompt, baselinePrompt, "Tier-1 must stay byte-identical across cursor speed presets")
            let header = SkydiveSystemPrompt.buildTurnHeader(
                SkydiveSystemPrompt.TurnState(
                    dateString: "2026-12-30",
                    timeString: "10:00:00",
                    monotonicSeconds: 1.0,
                    frameTimestampSeconds: 1.0,
                    cursorSpeedPreset: preset
                )
            )
            if preset == .balanced {
                XCTAssertFalse(header.contains("Cursor speed:"))
            } else {
                XCTAssertTrue(header.contains("Cursor speed: \(preset.rawValue)"))
            }
        }
    }

    func testMoveTimedInterpolationOnStepCallbacksInterruptReleaseAndClickStateTracker() async throws {
        // 1. Timed `move` interpolation invokes `onCursorMoved` on every waypoint and checks PhysicalInputMonitor
        let esc = DoubleEscapeDetector()
        let monitor = PhysicalInputMonitor(escapeDetector: esc)
        let executor = CommandExecutor(
            settings: DesktopInput.Settings(cursorSpeedPreset: .fast, postEvents: false),
            coordinateSpace: DisplayCoordinateSpace(
                frameWidth: 1280,
                frameHeight: 720,
                screenBounds: CGRect(x: 0, y: 0, width: 1280, height: 720)
            ),
            physicalMonitor: monitor
        )
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)
        _ = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("move 100,100", pictureBounds: bounds))

        let stepPoints = LockedBox<[CGPoint]>([])
        executor.delegates.onCursorMoved = { pt in stepPoints.withLock { $0.append(pt) } }

        _ = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("move 700,100 600", pictureBounds: bounds))
        let steps = stepPoints.withLock { $0 }
        XCTAssertEqual(steps.count, 60, "600pt at 600pt/s = 1.0s at 60Hz -> 60 steps")
        XCTAssertEqual(steps.first?.x ?? -1, 110.0, accuracy: 0.5)
        XCTAssertEqual(steps.last?.x ?? -1, 700.0, accuracy: 0.5)

        // Interrupt mid-drag releases held mouse button atomically
        _ = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("hold left", pictureBounds: bounds))
        esc.recordKeyDown(keyCode: DoubleEscapeDetector.escapeKeyCode, timestamp: 10.0)
        esc.recordKeyDown(keyCode: DoubleEscapeDetector.escapeKeyCode, timestamp: 10.1)
        XCTAssertTrue(esc.isTriggered)
        do {
            _ = try await executor.execute(try DesktopCommandSyntax.parseCommandLine("move 500,100 400", pictureBounds: bounds))
            XCTFail("Expected userInputConflict when DoubleEscape is triggered")
        } catch let err as DesktopControlError {
            if case .userInputConflict = err {} else {
                XCTFail("Unexpected error: \(err)")
            }
        }
        XCTAssertFalse(executor.state.hasHeldButtons, "Interrupted move must atomically release held mouse button")

        // 2. Native macOS double/triple-click state machine (`ClickStateTracker`)
        let clickTracker = ClickStateTracker()
        let pt = CGPoint(x: 420, y: 260)
        let clickStates = [
            clickTracker.nextClickState(button: .left, at: pt, now: 100.0, doubleClickInterval: 0.5),
            clickTracker.nextClickState(button: .left, at: CGPoint(x: 421.5, y: 261.0), now: 100.2, doubleClickInterval: 0.5),
            clickTracker.nextClickState(button: .left, at: pt, now: 100.35, doubleClickInterval: 0.5),
            clickTracker.nextClickState(button: .left, at: pt, now: 100.45, doubleClickInterval: 0.5),
            clickTracker.nextClickState(button: .right, at: pt, now: 100.50, doubleClickInterval: 0.5),
            clickTracker.nextClickState(button: .right, at: CGPoint(x: 430, y: 260), now: 100.60, doubleClickInterval: 0.5),
            clickTracker.nextClickState(button: .right, at: CGPoint(x: 430, y: 260), now: 102.0, doubleClickInterval: 0.5)
        ]
        XCTAssertEqual(clickStates, [1, 2, 3, 1, 1, 1, 1])
    }

    func testStrictCoordinateValidationAndMoveClickHoldWireParsingErrors() throws {
        // 1. `CoordinateResolver.resolveStrict` accepts valid coords and rejects out-of-frame / out-of-display bounds
        let space = DisplayCoordinateSpace(
            frameWidth: 1280,
            frameHeight: 720,
            screenBounds: CGRect(x: 0, y: 0, width: 1280, height: 720)
        )
        let okAbs = CoordinateResolver.resolveStrict(
            CoordinateSpec(x: .pixel(640), y: .pixel(360)),
            in: space
        )
        XCTAssertEqual(try okAbs.get(), CGPoint(x: 640, y: 360))

        let outX = CoordinateResolver.resolveStrict(
            CoordinateSpec(x: .pixel(1400), y: .pixel(300)),
            in: space
        )
        if case .failure(.outOfFrameBounds) = outX {} else {
            XCTFail("Expected outOfFrameBounds for x=1400 on 1280px frame, got \(outX)")
        }

        let outY = CoordinateResolver.resolveStrict(
            CoordinateSpec(x: .pixel(400), y: .pixel(900)),
            in: space
        )
        if case .failure(.outOfFrameBounds) = outY {} else {
            XCTFail("Expected outOfFrameBounds for y=900 on 720px frame, got \(outY)")
        }

        let relOut = CoordinateResolver.resolveStrict(
            CoordinateSpec(x: .relative(-200), y: .relative(0)),
            in: space,
            currentCursor: CGPoint(x: 50, y: 300)
        )
        if case .failure(.outOfDisplayBounds) = relOut {} else {
            XCTFail("Expected outOfDisplayBounds when relative move exits left screen edge, got \(relOut)")
        }

        // 2. `move` valid forms (`X,Y`, `+DX,-DY`, optional trailing `SPEED`)
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)
        let m1 = try DesktopCommandSyntax.parseCommandLine("move 640,360", pictureBounds: bounds)
        XCTAssertEqual(m1.kind, .move)
        XCTAssertEqual(m1.point?.x, 640)
        XCTAssertEqual(m1.point?.y, 360)
        XCTAssertNil(m1.moveSpeed)

        let m2 = try DesktopCommandSyntax.parseCommandLine("move 640,360 850", pictureBounds: bounds)
        XCTAssertEqual(m2.point?.x, 640)
        XCTAssertEqual(m2.point?.y, 360)
        XCTAssertEqual(m2.moveSpeed, .pointsPerSecond(850))

        let m3 = try DesktopCommandSyntax.parseCommandLine("move +40,-20 500", pictureBounds: bounds)
        XCTAssertEqual(m3.point?.x, 40)
        XCTAssertEqual(m3.point?.y, -20)
        XCTAssertEqual(m3.point?.relativeX, true)
        XCTAssertEqual(m3.point?.relativeY, true)
        XCTAssertEqual(m3.moveSpeed, .pointsPerSecond(500))

        // 3. `move` invalid speeds (`0`, `-5`, `0.5`, `NaN`, `inf`, `turbo`) throw explicit DesktopControlError
        for badMove in [
            "move 300,200 0",
            "move 300,200 -5",
            "move 300,200 0.5",
            "move 300,200 NaN",
            "move 300,200 inf",
            "move 300,200 turbo",
        ] {
            XCTAssertThrowsError(
                try DesktopCommandSyntax.parseCommandLine(badMove, pictureBounds: bounds),
                "'\(badMove)' must report an explicit error"
            )
        }

        // 4. `hold` with coordinates throws explicit error
        for badHold in ["hold left 100,200", "hold left x=100 y=200"] {
            XCTAssertThrowsError(
                try DesktopCommandSyntax.parseCommandLine(badHold, pictureBounds: bounds),
                "'\(badHold)' must reject coordinates cleanly"
            )
        }
    }

    @MainActor
    func testDecoupledMoveClickEndToEndErrorsPointerPersistenceBatchSkipAndAntiEarlyStop() async throws {
        actor DecoupledMockTransport: RealtimeTransport {
            var userTexts: [String] = []
            var imageCounts: [Int] = []
            func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {}
            func connected() async -> Bool { true }
            func connect() async throws {}
            func disconnect() async {}
            func appendAudioPCM16(_ pcmData: Data) async {}
            func sendScreenAttachment(_ jpegData: Data, caption: String) async throws {}
            func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
                userTexts.append(text)
                imageCounts.append(attachedJPEG == nil ? 0 : 1)
            }
            func sendUserText(_ text: String, attachedImages: [ScreenImageAttachment], triggerResponse: Bool) async throws {
                userTexts.append(text)
                imageCounts.append(attachedImages.count)
            }
            func sendToolResult(callID: String, outputJSON: String, triggerResponse: Bool) async throws {}
            func createResponse() async throws {}
            func cancelResponse() async {}
        }

        let ctx = CGContext(
            data: nil,
            width: 4,
            height: 4,
            bitsPerComponent: 8,
            bytesPerRow: 16,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let cgImage = ctx.makeImage()!
        let frame = CapturedFrame(
            cgImage: cgImage,
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            geometry: DisplayGeometry(displayID: 1, originX: 0, originY: 0, screenWidth: 1280, screenHeight: 720, imageWidth: 1280, imageHeight: 720),
            thumbnail: [UInt8](repeating: 100, count: 64 * 36),
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
        let transport = DecoupledMockTransport()
        let state = AppState(cursorSpeedPreset: .balanced)
        let recordedMoves = LockedBox<[(CGPoint, Double?)]>([])
        let recordedClicks = LockedBox<[(CGPoint, String)]>([])
        let typedTexts = LockedBox<[String]>([])
        let pressedKeys = LockedBox<[String]>([])
        let captureCount = LockedBox<Int>(0)

        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in
                    captureCount.withLock { $0 += 1 }
                    return frame
                },
                dockCheck: { _ in false },
                clickAction: { pt, button, _, _ in
                    recordedClicks.withLock { $0.append((pt, button)) }
                },
                moveActionWithSpeed: { pt, speed in
                    recordedMoves.withLock { $0.append((pt, speed)) }
                },
                frontmostApp: { ("Notes", "com.apple.Notes", 888) },
                textAction: { text in
                    typedTexts.withLock { $0.append(text) }
                    return (true, nil)
                },
                pressKeysAction: { keys, _ in
                    pressedKeys.withLock { $0.append(keys) }
                    return true
                },
                postActionSleep: { _ in }
            )
        )

        // Seed initial frame (capture #1)
        session.submitTextPrompt("测试移动和点击")
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 1 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        // 1. Invalid commands surface explicit Tier-3 usage errors in continuation feedback
        let errorCases: [String] = [
            "move 1500,300",
            "move 500,300 0",
            "scroll 10.5",
        ]
        for (idx, cmdLine) in errorCases.enumerated() {
            let targetCount = 2 + idx
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("\(cmdLine)\n"))
            session.dispatchEventForTesting(.responseDone)
            for _ in 0..<60 {
                if (await transport.userTexts).count >= targetCount { break }
                try await Task.sleep(nanoseconds: 15_000_000)
            }
            let reply = (await transport.userTexts)[targetCount - 1]
            XCTAssertTrue(
                reply.contains("Command errors:") && reply.contains(cmdLine),
                "Expected error feedback for '\(cmdLine)': \(reply)"
            )
        }
        XCTAssertTrue(recordedClicks.withLock { $0 }.isEmpty)
        XCTAssertTrue(recordedMoves.withLock { $0 }.isEmpty)

        // 2. `move 400,300 600` + `click` + `click` + relative `move +50,-40` + `click right`
        let capturesBeforeDoubleClick = captureCount.withLock { $0 }
        let turnsBeforeDoubleClick = (await transport.userTexts).count
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("""
        move 400,300 600
        click
        click
        move +50,-40
        click right
        """))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= turnsBeforeDoubleClick + 1 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        let moves = recordedMoves.withLock { $0 }
        XCTAssertEqual(moves.count, 2)
        XCTAssertEqual(moves[0].0, CGPoint(x: 400, y: 300))
        XCTAssertEqual(moves[0].1, 600)
        XCTAssertEqual(moves[1].0, CGPoint(x: 450, y: 260))
        XCTAssertNil(moves[1].1)

        let clicks = recordedClicks.withLock { $0 }
        XCTAssertEqual(clicks.count, 3)
        XCTAssertEqual(clicks[0].0, CGPoint(x: 400, y: 300))
        XCTAssertEqual(clicks[0].1, "left")
        XCTAssertEqual(clicks[1].0, CGPoint(x: 400, y: 300))
        XCTAssertEqual(clicks[1].1, "left")
        XCTAssertEqual(clicks[2].0, CGPoint(x: 450, y: 260))
        XCTAssertEqual(clicks[2].1, "right")

        XCTAssertTrue(state.agentCursorVisible)
        XCTAssertEqual(state.agentCursorTarget, CGPoint(x: 450, y: 260))
        // 3 clicks in the batch -> at most 3 captures (never an extra redundant continuation capture)
        XCTAssertLessThanOrEqual(captureCount.withLock { $0 } - capturesBeforeDoubleClick, 3)

        // 3. Explicit terminal batch `move 600,500` + `click` + `text 你好` + `press return` + `stop` + prose finishes cleanly
        let countBeforeSubmit = (await transport.userTexts).count
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("""
        move 600,500
        click
        text 你好
        press return
        已发出
        stop
        """))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if !state.streamingAnswer.isEmpty && !pressedKeys.withLock({ $0 }).isEmpty { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(typedTexts.withLock { $0 }, ["你好"])
        XCTAssertEqual(pressedKeys.withLock { $0 }, ["return"])
        XCTAssertEqual(state.streamingAnswer, "已发出")
        let countAfterSubmit = (await transport.userTexts).count
        XCTAssertEqual(countAfterSubmit, countBeforeSubmit, "move + click + text + press return + stop must finish in 1 turn")
    }
}
