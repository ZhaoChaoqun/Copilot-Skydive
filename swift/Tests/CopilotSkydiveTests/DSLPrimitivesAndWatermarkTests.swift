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

    func testWatermarkBatchPruningKeeps39IntactThenPrunes25To15AndResetsServerChain() async throws {
        // Part A: Pure TerraConversationWindow watermark batch behavior (default maxRetainedScreenshots == nil)
        var window = TerraConversationWindow(
            instructions: "STATIC_WATERMARK_PROMPT",
            sessionID: "watermark-test"
        )
        XCTAssertNil(window.maxRetainedScreenshots)

        for i in 1...39 {
            let marker: String? = (i == 1) ? "[custom archive marker #1]" : nil
            let img = ScreenImageAttachment(
                jpegData: Data("frame-\(i)".utf8),
                caption: "Frame \(i)",
                pruneMarker: marker
            )
            window.appendUserMessage(text: "Turn \(i)", images: [img], imageDetail: .auto)
        }

        XCTAssertEqual(window.retainedScreenshotCount, 39, "39 images must stay strictly append-only without pruning")
        XCTAssertEqual(window.prunedScreenshotCount, 0)

        let prefixBeforeWatermark = try JSONSerialization.data(
            withJSONObject: Array(window.serializedInput().prefix(1)),
            options: [.sortedKeys]
        )
        XCTAssertFalse(prefixBeforeWatermark.isEmpty)

        // Appending the 40th image crosses imageWatermarkThreshold (40) -> batch-prune oldest 25, retain latest 15
        let img40 = ScreenImageAttachment(jpegData: Data("frame-40".utf8), caption: "Frame 40")
        window.appendUserMessage(text: "Turn 40", images: [img40], imageDetail: .auto)

        XCTAssertEqual(window.retainedScreenshotCount, 15, "Crossing 40 images must retain exactly 15 newest screenshots")
        XCTAssertEqual(window.prunedScreenshotCount, 25, "Crossing 40 images must prune exactly 25 oldest screenshots")

        let serializedAfterWatermark = window.serializedInput()
        XCTAssertEqual(serializedAfterWatermark.count, 40)

        // Verify item #1 used custom pruneMarker and item #2 used default archivedScreenshotMarker
        let item1Content = try XCTUnwrap(serializedAfterWatermark[0]["content"] as? [[String: Any]])
        XCTAssertEqual(item1Content[2]["type"] as? String, "input_text")
        XCTAssertEqual(item1Content[2]["text"] as? String, "[custom archive marker #1]")

        let item2Content = try XCTUnwrap(serializedAfterWatermark[1]["content"] as? [[String: Any]])
        XCTAssertEqual(item2Content[2]["type"] as? String, "input_text")
        XCTAssertEqual(item2Content[2]["text"] as? String, TerraConversationWindow.archivedScreenshotMarker)

        // Item #25 (index 24) pruned; item #26 (index 25) through #40 (index 39) retained as input_image
        let item25Content = try XCTUnwrap(serializedAfterWatermark[24]["content"] as? [[String: Any]])
        XCTAssertEqual(item25Content[2]["type"] as? String, "input_text")
        let item26Content = try XCTUnwrap(serializedAfterWatermark[25]["content"] as? [[String: Any]])
        XCTAssertEqual(item26Content[2]["type"] as? String, "input_image")

        // Next 24 images (retained 16..39) must NOT prune again
        for i in 41...64 {
            window.appendScreenAttachment(jpegData: Data("frame-\(i)".utf8), caption: "Frame \(i)")
        }
        XCTAssertEqual(window.retainedScreenshotCount, 39)
        XCTAssertEqual(window.prunedScreenshotCount, 25)

        // 65th image hits 40 retained again -> batch-prunes another 25 down to 15
        window.appendScreenAttachment(jpegData: Data("frame-65".utf8), caption: "Frame 65")
        XCTAssertEqual(window.retainedScreenshotCount, 15)
        XCTAssertEqual(window.prunedScreenshotCount, 50)

        // Part B: TerraResponsesClient synchronously resets server chain when watermark pruning triggers
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://voice-live-tip-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let recorder = WatermarkRequestRecorder()

        let client = TerraResponsesClient(
            config: cfg,
            instructions: "STATIC_WATERMARK_CLIENT",
            sessionID: "wm-chain",
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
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
                return TerraHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )

        // Append 38 images without triggering response, then 39th image establishes server chain resp_wm_1
        for i in 1...38 {
            try await client.sendScreenAttachment(Data("s-\(i)".utf8), caption: "s\(i)")
        }
        try await client.sendUserText("Turn 39", attachedJPEG: Data("s-39".utf8), triggerResponse: true)
        let ridAt39 = await client.currentServerResponseID()
        XCTAssertEqual(ridAt39, "resp_wm_1")
        let snapAt39 = await client.conversationSnapshot()
        XCTAssertEqual(snapAt39.retainedScreenshotCount, 39)
        XCTAssertEqual(snapAt39.prunedScreenshotCount, 0)

        // Adding 40th image (even with triggerResponse: false) triggers watermark prune & resets server chain immediately
        try await client.sendUserText("Turn 40", attachedJPEG: Data("s-40".utf8), triggerResponse: false)
        let ridAfterWatermark = await client.currentServerResponseID()
        let syncedAfterWatermark = await client.currentSyncedItemCount()
        let snapAt40 = await client.conversationSnapshot()
        XCTAssertNil(ridAfterWatermark, "Watermark batch prune must synchronously reset server chain")
        XCTAssertEqual(syncedAfterWatermark, 0)
        XCTAssertEqual(snapAt40.retainedScreenshotCount, 15)
        XCTAssertEqual(snapAt40.prunedScreenshotCount, 25)

        // Triggering response sends the full pruned window with NO previous_response_id and exactly 15 images
        try await client.createResponse()
        let bodies = try await recorder.decodedBodies()
        XCTAssertEqual(bodies.count, 2)
        XCTAssertNil(bodies[1]["previous_response_id"], "Post-watermark turn must rebuild a fresh server chain")
        let input2 = try XCTUnwrap(bodies[1]["input"] as? [[String: Any]])
        let imageCountInPayload = input2.reduce(into: 0) { acc, item in
            let parts = (item["content"] as? [[String: Any]]) ?? []
            acc += parts.filter { ($0["type"] as? String) == "input_image" }.count
        }
        XCTAssertEqual(imageCountInPayload, 15)
        let freshRID = await client.currentServerResponseID()
        XCTAssertEqual(freshRID, "resp_wm_2")
    }

    func testHTTP400MaximumImagesErrorAutoPrunesTo12AndRetriesOnce() async throws {
        let cfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://voice-live-tip-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "mock-key"
        ])
        let recorder = WatermarkRequestRecorder()
        let collector = WatermarkEventCollector()

        let client = TerraResponsesClient(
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
                    return TerraHTTPStreamResponse(statusCode: 200, chunks: stream)

                case 2:
                    // Turn 2 hits Azure HTTP 400 maximum number of images error
                    let errJSON = #"{"error":{"code":"invalid_request_error","message":"Exceeded Maximum Number of Images (50) allowed in the request."}}"#
                    let stream = AsyncThrowingStream<Data, Error> { cont in
                        cont.yield(Data(errJSON.utf8))
                        cont.finish()
                    }
                    return TerraHTTPStreamResponse(statusCode: 400, chunks: stream)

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
                    return TerraHTTPStreamResponse(statusCode: 200, chunks: stream)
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
        XCTAssertTrue(TerraResponsesClient.isImageLimitError(
            statusCode: 400,
            detail: "Exceeded maximum number of images (50) allowed in the request."
        ))
        XCTAssertFalse(TerraResponsesClient.isImageLimitError(
            statusCode: 500,
            detail: "Exceeded maximum number of images (50) allowed in the request."
        ))
    }

    // MARK: - 2. AnswerPlatter Fit-Content Width, Bottom Anchor & Auto-Dismiss Policy

    func testAnswerPlatterFitContentShortTextShrinksLongTextWrapsAndBottomAnchorGrowsUpward() {
        let shortDone = AnswerPlatterLayout.measureSize(text: "Done.", fontSize: 15.0, bold: false, isStreaming: false)
        XCTAssertGreaterThanOrEqual(shortDone.width, 76)
        XCTAssertLessThanOrEqual(shortDone.width, 115, "Short text 'Done.' must render as a compact ~85-110pt pill, got \(shortDone.width)")
        XCTAssertTrue(shortDone.isSingleLine)
        XCTAssertFalse(shortDone.needsScroll)
        XCTAssertEqual(shortDone.cornerRadius, min(shortDone.height * 0.5, 22), accuracy: 0.5)

        let medium = AnswerPlatterLayout.measureSize(
            text: "已为你找到今天下午 3 点产品同步会，准备材料已置顶。",
            fontSize: 15.0
        )
        XCTAssertGreaterThan(medium.width, shortDone.width)
        XCTAssertLessThanOrEqual(medium.width, AnswerPlatterLayout.maxWidth)

        let longText = (1...35).map { "\($0). 14:00 跨团队架构评审会议 — 确认客户端与服务端接口契约细节及性能指标" }.joined(separator: "\n")
        let longMeasured = AnswerPlatterLayout.measureSize(text: longText, fontSize: 15.0)
        XCTAssertLessThanOrEqual(longMeasured.width, AnswerPlatterLayout.maxWidth)
        XCTAssertEqual(longMeasured.height, AnswerPlatterLayout.maxHeight, accuracy: 0.5)
        XCTAssertTrue(longMeasured.needsScroll)
        XCTAssertFalse(longMeasured.isSingleLine)

        // Bottom subtitle zone: horizontally centered, ~96pt above visibleFrame.minY, bottom fixed growing upward
        let visible = CGRect(x: 0, y: 40, width: 1512, height: 904)
        let shortFrame = AnswerPlatterLayout.computePanelFrame(
            contentSize: CGSize(width: shortDone.width, height: shortDone.height),
            visibleFrame: visible
        )
        let tallFrame = AnswerPlatterLayout.computePanelFrame(
            contentSize: CGSize(width: 460, height: 180),
            visibleFrame: visible
        )
        XCTAssertEqual(shortFrame.midX, visible.midX, accuracy: 1.0)
        XCTAssertEqual(tallFrame.midX, visible.midX, accuracy: 1.0)
        XCTAssertEqual(shortFrame.minY, tallFrame.minY, accuracy: 0.5, "Bottom edge must stay anchored while growing upward")
        XCTAssertGreaterThan(tallFrame.maxY, shortFrame.maxY)
        let capsuleBottomAboveDock = (shortFrame.minY + 32) - visible.minY
        XCTAssertGreaterThanOrEqual(capsuleBottomAboveDock, 88)
        XCTAssertLessThanOrEqual(capsuleBottomAboveDock, 104)
    }

    func testAnswerPlatterAutoDismissDurationFormulaAndWindowSwitchPolicy() {
        // Formula: min(14.0, max(4.0, 0.065 * Double(text.count)))
        XCTAssertEqual(AnswerPlatterLayout.autoDismissHoldDuration(for: "Done."), 4.0, accuracy: 1e-6)
        XCTAssertEqual(AnswerPlatterLayout.autoDismissHoldDuration(for: String(repeating: "a", count: 100)), 6.5, accuracy: 1e-6)
        XCTAssertEqual(AnswerPlatterLayout.autoDismissHoldDuration(for: String(repeating: "字", count: 180)), 11.7, accuracy: 1e-6)
        XCTAssertEqual(AnswerPlatterLayout.autoDismissHoldDuration(for: String(repeating: "x", count: 300)), 14.0, accuracy: 1e-6)

        let tracker = ExternalAppTracker(ownPID: 999, ownBundleID: "com.copilot.skydive")

        // Different external app while visible & finished streaming & not hovering -> auto-hide
        XCTAssertTrue(AnswerPlatterLayout.shouldAutoHideOnAppActivation(
            activatedPID: 200,
            activatedBundleID: "com.apple.Safari",
            activatedName: "Safari",
            anchorExternalPID: 100,
            isPlatterVisible: true,
            isStreamingAnswer: false,
            isHoveringPlatter: false,
            isDemoMode: false,
            selfTracker: tracker
        ))

        // Same external app -> stay visible
        XCTAssertFalse(AnswerPlatterLayout.shouldAutoHideOnAppActivation(
            activatedPID: 100,
            activatedBundleID: "com.microsoft.teams2",
            activatedName: "Microsoft Teams",
            anchorExternalPID: 100,
            isPlatterVisible: true,
            isStreamingAnswer: false,
            isHoveringPlatter: false,
            isDemoMode: false,
            selfTracker: tracker
        ))

        // Streaming in progress or hovering -> stay visible
        XCTAssertFalse(AnswerPlatterLayout.shouldAutoHideOnAppActivation(
            activatedPID: 200,
            activatedBundleID: "com.apple.Safari",
            activatedName: "Safari",
            anchorExternalPID: 100,
            isPlatterVisible: true,
            isStreamingAnswer: true,
            isHoveringPlatter: false,
            isDemoMode: false,
            selfTracker: tracker
        ))
        XCTAssertFalse(AnswerPlatterLayout.shouldAutoHideOnAppActivation(
            activatedPID: 200,
            activatedBundleID: "com.apple.Safari",
            activatedName: "Safari",
            anchorExternalPID: 100,
            isPlatterVisible: true,
            isStreamingAnswer: false,
            isHoveringPlatter: true,
            isDemoMode: false,
            selfTracker: tracker
        ))

        // Self app activation -> stay visible
        XCTAssertFalse(AnswerPlatterLayout.shouldAutoHideOnAppActivation(
            activatedPID: 999,
            activatedBundleID: "com.copilot.skydive",
            activatedName: "Copilot Skydive",
            anchorExternalPID: 100,
            isPlatterVisible: true,
            isStreamingAnswer: false,
            isHoveringPlatter: false,
            isDemoMode: false,
            selfTracker: tracker
        ))
    }

    // MARK: - 3. ScreenShape Group Move/Scale/Clear & Label Pixel/Normalized Compatibility

    @MainActor
    func testScreenShapeGroupMoveScaleAndClearDoNotAffectOtherGroups() throws {
        let geometry = DisplayGeometry(
            displayID: 1,
            originX: 0,
            originY: 0,
            screenWidth: 1280,
            screenHeight: 720,
            imageWidth: 1280,
            imageHeight: 720
        )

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

        // 1. Move only group "flower" by (+120, -40) pixels -> standaloneCircle must not move
        let movedCount = state.moveShapes(dx: 120, dy: -40, group: "flower", displayGeometry: geometry)
        XCTAssertEqual(movedCount, 2)
        XCTAssertEqual(state.drawnShapes[0].center?.x ?? -1, 520, accuracy: 0.5)
        XCTAssertEqual(state.drawnShapes[0].center?.y ?? -1, 320, accuracy: 0.5)
        XCTAssertEqual(state.drawnShapes[0].radius ?? -1, 20, accuracy: 0.1)
        XCTAssertEqual(state.drawnShapes[2].center?.x ?? -1, 920, accuracy: 1e-6, "Non-matching group must remain completely untouched")
        XCTAssertEqual(state.drawnShapes[2].center?.y ?? -1, 360, accuracy: 1e-6)
        XCTAssertEqual(state.activeShapeMarquee?.targetShapeIDs, Set([flowerCenter.id, flowerPetal.id]))

        // 2. Scale only group "flower" by 2.0x around its OWN local centroid (520, 320) -> standaloneCircle untouched
        let scaleFactor: CGFloat = 2.0
        let scaled = try XCTUnwrap(state.scaleShapes(factor: scaleFactor, dx: 0, dy: 0, group: "flower", displayGeometry: geometry))
        XCTAssertEqual(scaled.shapes.count, 2)
        XCTAssertEqual(Double(scaled.appliedFactor), 2.0, accuracy: 1e-4)
        XCTAssertEqual(Double(scaled.newBounds.midX), 520, accuracy: 1.0, "Group scale must anchor on group's own local centroid")
        XCTAssertEqual(Double(scaled.newBounds.midY), 320, accuracy: 1.0)
        XCTAssertEqual(state.drawnShapes[0].radius ?? -1, 40, accuracy: 0.5)
        XCTAssertEqual(state.drawnShapes[0].group, "flower")
        XCTAssertEqual(state.drawnShapes[0].shapeID, "flower_core")

        // Verify standaloneCircle was completely untouched by scaling "flower"
        XCTAssertEqual(state.drawnShapes[2].center?.x ?? -1, 920, accuracy: 1e-6)
        XCTAssertEqual(state.drawnShapes[2].center?.y ?? -1, 360, accuracy: 1e-6)
        XCTAssertEqual(state.drawnShapes[2].radius ?? -1, 50, accuracy: 1e-6)

        // 3. Precise clearShapes(matching:) by group and by shapeID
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

    // MARK: - 4. DesktopActions Symbolic Shortcuts & Hold/Release Primitives

    func testSymbolicShortcutMappingPlistResolutionAndShowDesktopFilter() {
        let expectedIDs: [(String, DesktopActions.SymbolicShortcut, Int)] = [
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
            let parsed = DesktopActions.SymbolicShortcut.parse(raw)
            XCTAssertEqual(parsed, expectedShortcut)
            XCTAssertEqual(parsed?.hotKeyID, expectedID)
        }
        XCTAssertEqual(DesktopActions.SymbolicShortcut.parse("Show-Desktop"), .showDesktop)
        XCTAssertEqual(DesktopActions.SymbolicShortcut.parse("app_windows"), .applicationWindows)
        XCTAssertEqual(DesktopActions.SymbolicShortcut.parse("prev_space"), .spaceLeft)
        XCTAssertEqual(DesktopActions.SymbolicShortcut.parse("next_space"), .spaceRight)
        XCTAssertNil(DesktopActions.SymbolicShortcut.parse("nonexistent_shortcut"))

        // Real macOS AppleSymbolicHotKeys plist shape resolution
        let mockPlist: [String: Any] = [
            "36": [
                "enabled": false,
                "value": ["type": "standard", "parameters": [65535, 103, 8388608]]
            ],
            "64": [
                "enabled": true,
                "value": ["type": "standard", "parameters": [65535, 49, 1048576]]
            ],
            "79": [
                "enabled": true
            ]
        ]

        let disabledDesktop = DesktopActions.SymbolicShortcut.resolveBinding(for: .showDesktop, plistHotKeys: mockPlist)
        XCTAssertFalse(disabledDesktop.enabled)
        XCTAssertEqual(disabledDesktop.keyCode, 103)
        XCTAssertEqual(disabledDesktop.flags, .maskSecondaryFn)
        XCTAssertEqual(disabledDesktop.source, "plist")

        let customSpotlight = DesktopActions.SymbolicShortcut.resolveBinding(for: .spotlight, plistHotKeys: mockPlist)
        XCTAssertTrue(customSpotlight.enabled)
        XCTAssertEqual(customSpotlight.keyCode, 49)
        XCTAssertEqual(customSpotlight.flags, .maskCommand)
        XCTAssertEqual(customSpotlight.source, "plist")

        let enabledSpaceLeft = DesktopActions.SymbolicShortcut.resolveBinding(for: .spaceLeft, plistHotKeys: mockPlist)
        XCTAssertTrue(enabledSpaceLeft.enabled)
        XCTAssertEqual(enabledSpaceLeft.keyCode, 123)
        XCTAssertEqual(enabledSpaceLeft.flags, .maskControl)
        XCTAssertEqual(enabledSpaceLeft.source, "default")

        let defaultDock = DesktopActions.SymbolicShortcut.resolveBinding(for: .toggleDockAutohide, plistHotKeys: mockPlist)
        XCTAssertTrue(defaultDock.enabled)
        XCTAssertEqual(defaultDock.keyCode, 2)
        XCTAssertEqual(defaultDock.flags, [.maskCommand, .maskAlternate])

        // show_desktop fallback app filter: hides regular apps only, never self or Finder or accessory helpers
        let tracker = ExternalAppTracker(ownPID: 100, ownBundleID: "com.copilot.skydive")
        let candidates: [RunningAppCandidate] = [
            RunningAppCandidate(pid: 100, localizedName: "Copilot Skydive", bundleIdentifier: "com.copilot.skydive", activationPolicy: .regular),
            RunningAppCandidate(pid: 101, localizedName: "Finder", bundleIdentifier: "com.apple.finder", activationPolicy: .regular),
            RunningAppCandidate(pid: 102, localizedName: "Safari", bundleIdentifier: "com.apple.Safari", activationPolicy: .regular),
            RunningAppCandidate(pid: 103, localizedName: "Notes", bundleIdentifier: "com.apple.Notes", activationPolicy: .regular),
            RunningAppCandidate(pid: 104, localizedName: "Helper", bundleIdentifier: "com.example.helper", activationPolicy: .accessory),
            RunningAppCandidate(pid: 105, localizedName: "Exited", bundleIdentifier: "com.example.exited", activationPolicy: .regular, isTerminated: true)
        ]
        let toHide = DesktopActions.selectAppsToHideForShowDesktop(from: candidates, selfTracker: tracker)
        XCTAssertEqual(toHide.map(\.localizedName), ["Safari", "Notes"])
    }

    func testHoldAndReleaseTargetParsingAndAtomicRegistryLifecycle() {
        // Mouse buttons
        XCTAssertEqual(DesktopActions.parseHoldTarget("left"), .mouseButton(.left))
        XCTAssertEqual(DesktopActions.parseHoldTarget("right"), .mouseButton(.right))
        XCTAssertEqual(DesktopActions.parseHoldTarget("middle"), .mouseButton(.middle))
        XCTAssertEqual(DesktopActions.parseHoldTarget("lmb"), .mouseButton(.left))

        // Modifiers
        XCTAssertEqual(
            DesktopActions.parseHoldTarget("shift"),
            .modifier(keyCode: 56, flagRawValue: CGEventFlags.maskShift.rawValue, name: "shift")
        )
        XCTAssertEqual(
            DesktopActions.parseHoldTarget("cmd"),
            .modifier(keyCode: 55, flagRawValue: CGEventFlags.maskCommand.rawValue, name: "cmd")
        )
        XCTAssertEqual(
            DesktopActions.parseHoldTarget("option"),
            .modifier(keyCode: 58, flagRawValue: CGEventFlags.maskAlternate.rawValue, name: "opt")
        )
        XCTAssertEqual(
            DesktopActions.parseHoldTarget("ctrl"),
            .modifier(keyCode: 59, flagRawValue: CGEventFlags.maskControl.rawValue, name: "ctrl")
        )

        // Common keys and explicit arrow keys
        XCTAssertEqual(DesktopActions.parseHoldTarget("space"), .key(keyCode: 49, name: "space"))
        XCTAssertEqual(DesktopActions.parseHoldTarget("a"), .key(keyCode: 0, name: "a"))
        XCTAssertEqual(DesktopActions.parseHoldTarget("left_arrow"), .key(keyCode: 123, name: "left"))
        XCTAssertEqual(DesktopActions.parseHoldTarget("key:left"), .key(keyCode: 123, name: "left"))
        XCTAssertNil(DesktopActions.parseHoldTarget("totally_unknown_input"))

        // Isolated hold -> release -> releaseAllHeldInputs lifecycle (no live CGEvents posted)
        let registry = DesktopActions.HeldInputRegistry()
        let tracker = L2InputTracker()

        let h1 = DesktopActions.holdInput(target: "shift", inputTracker: tracker, registry: registry, postEvents: false)
        let h2 = DesktopActions.holdInput(target: "left", at: CGPoint(x: 320, y: 240), inputTracker: tracker, registry: registry, postEvents: false)
        let h3 = DesktopActions.holdInput(target: "space", inputTracker: tracker, registry: registry, postEvents: false)
        let bad = DesktopActions.holdInput(target: "unknown_btn", inputTracker: tracker, registry: registry, postEvents: false)

        XCTAssertTrue(h1.ok)
        XCTAssertTrue(h2.ok)
        XCTAssertTrue(h3.ok)
        XCTAssertFalse(bad.ok)
        XCTAssertEqual(registry.snapshot().count, 3)
        XCTAssertEqual(registry.heldMouseButton(), .left)
        XCTAssertEqual(registry.activeModifierFlags(), .maskShift)

        let relSpace = DesktopActions.releaseInput(target: "space", inputTracker: tracker, registry: registry, postEvents: false)
        XCTAssertTrue(relSpace.ok)
        XCTAssertEqual(relSpace.releasedCount, 1)
        XCTAssertEqual(registry.snapshot().count, 2)

        let releasedRest = DesktopActions.releaseAllHeldInputs(inputTracker: tracker, registry: registry, postEvents: false)
        XCTAssertEqual(releasedRest, 2)
        XCTAssertTrue(registry.snapshot().isEmpty)
        XCTAssertNil(registry.heldMouseButton())
        XCTAssertEqual(registry.activeModifierFlags(), [])

        // Idempotent second release returns 0
        XCTAssertEqual(DesktopActions.releaseAllHeldInputs(inputTracker: tracker, registry: registry, postEvents: false), 0)
    }

    func testClickInheritsHeldModifierFlagsAndClampsCountToTwo() {
        let registry = DesktopActions.HeldInputRegistry()
        let tracker = L2InputTracker()

        // Orthogonal `hold opt` -> `click x y` -> `release` must carry .maskAlternate without clearing held state.
        let held = DesktopActions.holdInput(target: "opt", inputTracker: tracker, registry: registry, postEvents: false)
        XCTAssertTrue(held.ok)
        XCTAssertEqual(DesktopActions.effectiveClickModifierFlags(registry: registry), .maskAlternate)

        var observed: [(clickState: Int, downFlags: CGEventFlags, upFlags: CGEventFlags)] = []
        let ok = DesktopActions.click(
            at: CGPoint(x: 420, y: 260),
            button: "left",
            count: 3, // Must clamp to 2 (no triple click)
            modifiers: [],
            pacing: .fast,
            inputTracker: tracker,
            registry: registry,
            postEvents: false,
            eventObserver: { clickState, downFlags, upFlags in
                observed.append((clickState, downFlags, upFlags))
            }
        )
        XCTAssertTrue(ok)
        XCTAssertEqual(observed.count, 2, "Click count must clamp to 1...2")
        XCTAssertEqual(observed.map(\.clickState), [1, 2])
        for entry in observed {
            XCTAssertTrue(entry.downFlags.contains(.maskAlternate), "click down CGEvent must inherit held .maskAlternate")
            XCTAssertTrue(entry.upFlags.contains(.maskAlternate), "click up CGEvent must inherit held .maskAlternate")
        }
        // Registry must still hold `opt` intact until explicit `release`.
        XCTAssertEqual(registry.activeModifierFlags(), .maskAlternate)
        XCTAssertEqual(DesktopActions.releaseAllHeldInputs(inputTracker: tracker, registry: registry, postEvents: false), 1)
        XCTAssertEqual(registry.activeModifierFlags(), [])
    }

    func testMoveInterpolates8StepsWhenMouseHeldAndMovesDirectlyWhenUnheld() {
        let registry = DesktopActions.HeldInputRegistry()
        let tracker = L2InputTracker()

        // 1. Unheld move: single instant .mouseMoved directly to target (0 interpolation steps)
        var unheldEvents: [(type: CGEventType, point: CGPoint, flags: CGEventFlags)] = []
        let okUnheld = DesktopActions.move(
            to: CGPoint(x: 320, y: 240),
            inputTracker: tracker,
            registry: registry,
            postEvents: false,
            eventObserver: { t, pt, flags in unheldEvents.append((t, pt, flags)) }
        )
        XCTAssertTrue(okUnheld)
        XCTAssertEqual(unheldEvents.count, 1)
        XCTAssertEqual(unheldEvents[0].type, .mouseMoved)
        XCTAssertEqual(unheldEvents[0].point.x, 320, accuracy: 0.01)
        XCTAssertEqual(unheldEvents[0].point.y, 240, accuracy: 0.01)

        // 2. Held mouse + modifier (`hold shift` + `hold left 100 200` -> `move 500 600` -> `move 660 440`):
        //    8 linearly interpolated .leftMouseDragged waypoints per segment, inheriting .maskShift
        XCTAssertTrue(DesktopActions.holdInput(target: "shift", inputTracker: tracker, registry: registry, postEvents: false).ok)
        XCTAssertTrue(DesktopActions.holdInput(target: "left", at: CGPoint(x: 100, y: 200), inputTracker: tracker, registry: registry, postEvents: false).ok)
        XCTAssertEqual(registry.currentMousePosition(), CGPoint(x: 100, y: 200))

        var seg1Events: [(type: CGEventType, point: CGPoint, flags: CGEventFlags)] = []
        XCTAssertTrue(DesktopActions.move(
            to: CGPoint(x: 500, y: 600),
            inputTracker: tracker,
            registry: registry,
            postEvents: false,
            eventObserver: { t, pt, flags in seg1Events.append((t, pt, flags)) }
        ))
        XCTAssertEqual(seg1Events.count, DesktopActions.dragStepCount)
        XCTAssertEqual(seg1Events.first?.type, .leftMouseDragged)
        XCTAssertEqual(seg1Events.first?.point.x ?? -1, 150, accuracy: 0.01)
        XCTAssertEqual(seg1Events.first?.point.y ?? -1, 250, accuracy: 0.01)
        XCTAssertEqual(seg1Events.last?.point.x ?? -1, 500, accuracy: 0.01)
        XCTAssertEqual(seg1Events.last?.point.y ?? -1, 600, accuracy: 0.01)
        XCTAssertTrue(seg1Events.allSatisfy { $0.type == .leftMouseDragged && $0.flags.contains(.maskShift) })
        XCTAssertEqual(registry.currentMousePosition(), CGPoint(x: 500, y: 600))

        // Multi-segment curve: second `move` starts seamlessly from (500, 600)
        var seg2Events: [(type: CGEventType, point: CGPoint, flags: CGEventFlags)] = []
        XCTAssertTrue(DesktopActions.move(
            to: CGPoint(x: 660, y: 440),
            inputTracker: tracker,
            registry: registry,
            postEvents: false,
            eventObserver: { t, pt, flags in seg2Events.append((t, pt, flags)) }
        ))
        XCTAssertEqual(seg2Events.count, DesktopActions.dragStepCount)
        XCTAssertEqual(seg2Events.first?.point.x ?? -1, 520, accuracy: 0.01)
        XCTAssertEqual(seg2Events.first?.point.y ?? -1, 580, accuracy: 0.01)
        XCTAssertEqual(seg2Events.last?.point.x ?? -1, 660, accuracy: 0.01)
        XCTAssertEqual(seg2Events.last?.point.y ?? -1, 440, accuracy: 0.01)

        XCTAssertEqual(DesktopActions.releaseAllHeldInputs(inputTracker: tracker, registry: registry, postEvents: false), 2)
    }

    func testHoldReentryGuardsAndPressConflictRejection() {
        let registry = DesktopActions.HeldInputRegistry()
        let tracker = L2InputTracker()
        var emittedTargets: [DesktopActions.HeldInputTarget] = []

        // 1. Hold left mouse button once -> ok; duplicate `hold left` or switching to `hold right` while held -> rejected, 0 extra events
        let holdLeft1 = DesktopActions.holdInput(
            target: "left",
            at: CGPoint(x: 100, y: 120),
            inputTracker: tracker,
            registry: registry,
            postEvents: false,
            eventObserver: { emittedTargets.append($0) }
        )
        XCTAssertTrue(holdLeft1.ok)
        XCTAssertEqual(emittedTargets.count, 1)

        let holdLeft2 = DesktopActions.holdInput(
            target: "left",
            at: CGPoint(x: 100, y: 120),
            inputTracker: tracker,
            registry: registry,
            postEvents: false,
            eventObserver: { emittedTargets.append($0) }
        )
        XCTAssertFalse(holdLeft2.ok)
        XCTAssertEqual(holdLeft2.detail, "Mouse button is already held.")
        XCTAssertEqual(emittedTargets.count, 1, "Re-entrant mouse hold must not emit duplicate mouseDown")

        let holdRightWhileLeftHeld = DesktopActions.holdInput(
            target: "right",
            inputTracker: tracker,
            registry: registry,
            postEvents: false,
            eventObserver: { emittedTargets.append($0) }
        )
        XCTAssertFalse(holdRightWhileLeftHeld.ok)
        XCTAssertEqual(holdRightWhileLeftHeld.detail, "Mouse button is already held.")
        XCTAssertEqual(emittedTargets.count, 1)

        // 2. Duplicate modifier (`hold shift`) & duplicate key (`hold space`) -> rejected with exact guidance, 0 extra events
        let holdShift1 = DesktopActions.holdInput(
            target: "shift",
            inputTracker: tracker,
            registry: registry,
            postEvents: false,
            eventObserver: { emittedTargets.append($0) }
        )
        XCTAssertTrue(holdShift1.ok)
        let holdShift2 = DesktopActions.holdInput(
            target: "shift",
            inputTracker: tracker,
            registry: registry,
            postEvents: false,
            eventObserver: { emittedTargets.append($0) }
        )
        XCTAssertFalse(holdShift2.ok)
        XCTAssertEqual(holdShift2.detail, "modifier:shift is already held. Use release before holding it again.")
        XCTAssertEqual(emittedTargets.count, 2)

        let holdSpace1 = DesktopActions.holdInput(
            target: "space",
            inputTracker: tracker,
            registry: registry,
            postEvents: false,
            eventObserver: { emittedTargets.append($0) }
        )
        XCTAssertTrue(holdSpace1.ok)
        let holdSpace2 = DesktopActions.holdInput(
            target: "space",
            inputTracker: tracker,
            registry: registry,
            postEvents: false,
            eventObserver: { emittedTargets.append($0) }
        )
        XCTAssertFalse(holdSpace2.ok)
        XCTAssertEqual(holdSpace2.detail, "key:space is already held. Use release before holding it again.")
        XCTAssertEqual(emittedTargets.count, 3)

        // 3. Tapping a held key (`press space` / `press shift`) is rejected; tapping an unheld key (`press tab`) succeeds
        XCTAssertEqual(
            DesktopActions.validatePressKeysAgainstHeldInputs("space", registry: registry),
            "space is already held. Use release before tapping it."
        )
        XCTAssertEqual(
            DesktopActions.validatePressKeysAgainstHeldInputs("shift", registry: registry),
            "shift is already held. Use release before tapping it."
        )
        XCTAssertFalse(DesktopActions.pressKeys("space", inputTracker: tracker, registry: registry, postEvents: false))
        XCTAssertNil(DesktopActions.validatePressKeysAgainstHeldInputs("tab", registry: registry))
        XCTAssertTrue(DesktopActions.pressKeys("tab", inputTracker: tracker, registry: registry, postEvents: false))

        // 4. `releaseAllHeldInputs` clears all 3 holds cleanly, allowing fresh holds afterwards
        XCTAssertEqual(DesktopActions.releaseAllHeldInputs(inputTracker: tracker, registry: registry, postEvents: false), 3)
        XCTAssertTrue(DesktopActions.pressKeys("space", inputTracker: tracker, registry: registry, postEvents: false))
    }

    func testShowDesktopPrioritizesCoreDockSPIAndFallsBackToPublicAppKit() {
        defer {
            DesktopActions.ShowDesktopHooks.shared.spiOverride = nil
            DesktopActions.ShowDesktopHooks.shared.fallbackOverride = nil
        }

        // 1. SPI primary path succeeds: receives "com.apple.showdesktop.awake" and NEVER triggers fallback
        var receivedNotifications: [String] = []
        var fallbackCalls = 0
        DesktopActions.ShowDesktopHooks.shared.spiOverride = { notif in
            receivedNotifications.append(notif)
            return true
        }
        DesktopActions.ShowDesktopHooks.shared.fallbackOverride = {
            fallbackCalls += 1
            return (activatedFinder: true, hiddenCount: 99)
        }

        let spiResult = DesktopActions.executeSymbolicShortcut("show_desktop")
        XCTAssertTrue(spiResult.ok)
        XCTAssertEqual(receivedNotifications, ["com.apple.showdesktop.awake"])
        XCTAssertEqual(fallbackCalls, 0, "Public AppKit fallback must not run when CoreDockSendNotification succeeds")
        XCTAssertTrue(spiResult.detail.contains("CoreDockSendNotification"))

        // 2. SPI symbol unavailable -> gracefully degrades to public AppKit fallback (activate Finder + hide regular apps)
        DesktopActions.ShowDesktopHooks.shared.spiOverride = { notif in
            receivedNotifications.append(notif)
            return false
        }
        DesktopActions.ShowDesktopHooks.shared.fallbackOverride = {
            fallbackCalls += 1
            return (activatedFinder: true, hiddenCount: 3)
        }

        let fallbackResult = DesktopActions.executeSymbolicShortcut("show_desktop")
        XCTAssertTrue(fallbackResult.ok)
        XCTAssertEqual(receivedNotifications, ["com.apple.showdesktop.awake", "com.apple.showdesktop.awake"])
        XCTAssertEqual(fallbackCalls, 1)
        XCTAssertTrue(fallbackResult.detail.contains("AppKit fallback"))
        XCTAssertTrue(fallbackResult.detail.contains("finder_activated=true"))
        XCTAssertTrue(fallbackResult.detail.contains("hidden=3"))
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

        let listeningOrb = SkydiveCloudOrbView(isWorking: false, isMuted: false, audioLevel: 0.3, size: 68)
        let workingOrb = SkydiveCloudOrbView(isWorking: true, isMuted: false, audioLevel: 0.5, size: 68)
        XCTAssertEqual(listeningOrb.size, 68)
        XCTAssertEqual(workingOrb.size, 68)
    }

    // MARK: - 5. Original ChatGPT Skydive Canvas: pen/eraser/arc/fill/platter/copy+paste/canvas/InkTracking/text1

    @MainActor
    func testFreehandPenStreamingCatmullRomEraserVectorArcFillAndCopyPaste() throws {
        let geo = DisplayGeometry(displayID: 1, originX: 0, originY: 0, screenWidth: 1280, screenHeight: 720, imageWidth: 1280, imageHeight: 720)

        // 1. Live streaming `pen` points delta before newline
        var parser = SkydiveWireStreamParser()
        let d1 = parser.feed("pen pink 5 group flower 400,300 450,250 ")
        XCTAssertEqual(d1.count, 1)
        if case .polylinePointsDelta(_, let kind, let pts, let col, let lw, _, _, _, let grp, _, _) = d1[0] {
            XCTAssertEqual(kind, .pen)
            XCTAssertEqual(pts, "400,300;450,250")
            XCTAssertEqual(col, "pink")
            XCTAssertEqual(lw ?? -1, 5.0, accuracy: 0.01)
            XCTAssertEqual(grp, "flower")
        } else {
            XCTFail("Expected live .polylinePointsDelta for streaming pen stroke")
        }
        let d2 = parser.feed("520,280 560,340\n")
        XCTAssertEqual(d2.count, 1)
        let penTool = try XCTUnwrap(d2[0].toolCall)
        XCTAssertEqual(penTool.toolName, "draw_shape")
        let penShape = try ShapeGeometryResolver.resolve(args: penTool.args, geometry: geo).get()
        XCTAssertEqual(penShape.kind, .pen)
        XCTAssertEqual(penShape.points?.count, 4)

        // Catmull-Rom path uses cubic Bézier curves for 3+ points
        var hasCubicCurve = false
        InkPathBuilder.catmullRomPath(points: penShape.points ?? [], closed: false).forEach { elem in
            if case .curve = elem { hasCubicCurve = true }
        }
        XCTAssertTrue(hasCubicCurve, "Catmull-Rom freehand ink must emit smooth cubic Bézier segments")

        // 2. Direct short verbs: `pen5`, `arc`, `box`, `fill`, `circle`, `line`, `arrow`
        let pen5Call = try XCTUnwrap(SkydiveWireStreamParser.parseLine("pen5 green 100,500 120,420 140,360")?.toolCall)
        let pen5Shape = try ShapeGeometryResolver.resolve(args: pen5Call.args, geometry: geo).get()
        XCTAssertEqual(pen5Shape.kind, .pen)
        XCTAssertEqual(pen5Shape.lineWidth, 6.0, accuracy: 0.01)

        let arcCall = try XCTUnwrap(SkydiveWireStreamParser.parseLine("arc 640 360 90 0 180 orange width 4 id smile")?.toolCall)
        let arcShape = try ShapeGeometryResolver.resolve(args: arcCall.args, geometry: geo).get()
        XCTAssertEqual(arcShape.kind, .arc)
        XCTAssertEqual(arcShape.startAngle ?? -1, 0, accuracy: 0.01)
        XCTAssertEqual(arcShape.endAngle ?? -1, 180, accuracy: 0.01)
        XCTAssertEqual(arcShape.shapeID, "smile")

        let fillCall = try XCTUnwrap(SkydiveWireStreamParser.parseLine("fill 100,100,300,220 yellow id shade")?.toolCall)
        let fillShape = try ShapeGeometryResolver.resolve(args: fillCall.args, geometry: geo).get()
        XCTAssertEqual(fillShape.kind, .rect)
        XCTAssertFalse(fillShape.hasStroke, "Pure `fill` rect with no explicit stroke should omit hard border")
        XCTAssertEqual(fillShape.fillColor?.name, "yellow")

        let boxCall = try XCTUnwrap(SkydiveWireStreamParser.parseLine("box 200,120,460,260 fill blue stroke white width 3 id cardbox")?.toolCall)
        let boxShape = try ShapeGeometryResolver.resolve(args: boxCall.args, geometry: geo).get()
        XCTAssertEqual(boxShape.kind, .rect)
        XCTAssertTrue(boxShape.hasStroke)
        XCTAssertEqual(boxShape.color.name, "white")
        XCTAssertEqual(boxShape.fillColor?.name, "blue")

        // 3. Path-based `eraser` erases intersecting `.pen` stroke while leaving non-intersecting strokes intact
        let state = AppState()
        state.addShape(penShape)
        state.addShape(pen5Shape)
        XCTAssertEqual(state.drawnShapes.count, 2)

        let erased = state.erasePenStrokes(alongPath: [CGPoint(x: 420, y: 270), CGPoint(x: 490, y: 270)], width: 30)
        XCTAssertEqual(erased, 1, "Eraser path intersecting flower stroke must erase only that stroke")
        XCTAssertEqual(state.drawnShapes.count, 1)
        XCTAssertEqual(state.drawnShapes[0].color.name, "green")

        // 4. `copy_shapes` & `paste_shapes` duplicates selection to new center & group
        state.addShape(penShape)
        XCTAssertEqual(state.copyShapes(matching: "flower"), 1)
        let pasted = state.pasteShapes(at: CGPoint(x: 920, y: 300), targetGroup: "flower2", displayGeometry: geo)
        XCTAssertEqual(pasted.count, 1)
        XCTAssertEqual(pasted[0].group, "flower2")
        XCTAssertEqual(pasted[0].screenBounds.midX, 920, accuracy: 2.0)
        XCTAssertNotNil(state.activeShapeMarquee)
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

        // 3. `say at=x,y bg=glass` & `text1` parsing + custom center anchor placement
        let sayAtCall = try XCTUnwrap(SkydiveWireStreamParser.parseLine("say \"看右上角\" at=980,140 color=yellow bg=glass")?.toolCall)
        XCTAssertEqual(sayAtCall.toolName, "style_answer")
        XCTAssertEqual((sayAtCall.args["at_x"] as? NSNumber)?.doubleValue ?? -1, 980, accuracy: 0.01)
        XCTAssertEqual((sayAtCall.args["at_y"] as? NSNumber)?.doubleValue ?? -1, 140, accuracy: 0.01)
        XCTAssertEqual(sayAtCall.args["bg"] as? String, "glass")

        let text1Call = try XCTUnwrap(SkydiveWireStreamParser.parseLine("text1 cyan 24 640,180:Score +1")?.toolCall)
        XCTAssertEqual(text1Call.toolName, "style_answer")
        XCTAssertEqual(text1Call.args["text"] as? String, "Score +1")
        XCTAssertEqual(text1Call.args["color"] as? String, "cyan")
        XCTAssertEqual(text1Call.args["size"] as? String, "24")
        XCTAssertEqual((text1Call.args["at_x"] as? NSNumber)?.doubleValue ?? -1, 640, accuracy: 0.01)
        XCTAssertEqual((text1Call.args["at_y"] as? NSNumber)?.doubleValue ?? -1, 180, accuracy: 0.01)

        let visible = CGRect(x: 0, y: 40, width: 1512, height: 904)
        let customFrame = AnswerPlatterLayout.computePanelFrame(
            contentSize: CGSize(width: 220, height: 48),
            visibleFrame: visible,
            customCenterAnchorAppKit: CGPoint(x: 1100, y: 760)
        )
        XCTAssertEqual(customFrame.midX, 1100, accuracy: 2.0, "Custom at=x,y must anchor horizontally to requested point")

        // 4. End-to-end `platter`, `canvas open`, `canvas.list`, `canvas close` in AgentSession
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
        let session = AgentSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            frontmostAppHook: { ("Safari", "com.apple.Safari", 2002) }
        )
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("""
        platter 120 120 460 300 tint cyan radius 24 id notes_bg
        canvas open id board1 title "草稿板" 200 140 500 360
        pen red 4 canvas board1 40,40 120,80 200,50
        label 120,30 white style headline canvas board1 id b_title : Draft
        say "白板已建好" at=900,180 bg=glass
        done
        """))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if state.floatingCanvases.count == 1 && !state.shapes(forCanvas: "board1").isEmpty && state.showAnswerPlatter { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertTrue(state.glassPlatters.contains(where: { $0.id == "notes_bg" }))
        XCTAssertEqual(state.floatingCanvases.map(\.id), ["board1"])
        XCTAssertEqual(state.shapes(forCanvas: "board1").count, 1)
        XCTAssertEqual(state.labels(forCanvas: "board1").count, 1)
        XCTAssertEqual(state.answerBackingStyle, .glass)
        XCTAssertNotNil(state.answerCustomAnchor)
        // Overlay-only turn must complete in 1 turn without continuation!
        try await Task.sleep(nanoseconds: 60_000_000)
        let contCountBeforeList = (await transport.userTexts).count
        XCTAssertEqual(contCountBeforeList, 0, "Overlay platter+canvas+pen+label+say+done must finish in 1 turn")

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
        XCTAssertEqual(fastDrag.steps, DesktopActions.dragStepCount)
        XCTAssertEqual(fastDrag.stepDelayUs, DesktopActions.dragStepDelayUs)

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

        for preset in CursorSpeedPreset.allCases {
            let prompt = ToolSchemas.systemPrompt(cursorSpeedPreset: preset)
            XCTAssertTrue(prompt.contains("Cursor speed preset: \(preset.rawValue)."))
        }
    }

    func testMoveTimedInterpolationOnStepCallbacksInterruptReleaseAndClickStateTracker() {
        // 1. Timed `move` interpolation invokes `onStep` on every waypoint and checks InterruptGuard on every step
        let registry = DesktopActions.HeldInputRegistry()
        let tracker = L2InputTracker()
        let stepPoints = LockedBox<[CGPoint]>([])
        var observedTypes: [CGEventType] = []

        let ok = DesktopActions.move(
            to: CGPoint(x: 700, y: 100),
            from: CGPoint(x: 100, y: 100),
            speedPtPerSec: 600,
            preset: .fast,
            inputTracker: tracker,
            registry: registry,
            postEvents: false,
            onStep: { pt in stepPoints.withLock { $0.append(pt) } },
            eventObserver: { t, _, _ in observedTypes.append(t) }
        )
        XCTAssertTrue(ok)
        let steps = stepPoints.withLock { $0 }
        XCTAssertEqual(steps.count, 60, "600pt at 600pt/s = 1.0s at 60Hz -> 60 steps")
        XCTAssertEqual(observedTypes.count, 60)
        XCTAssertTrue(observedTypes.allSatisfy { $0 == .mouseMoved })
        XCTAssertEqual(steps.first?.x ?? -1, 110.0, accuracy: 0.5)
        XCTAssertEqual(steps.last?.x ?? -1, 700.0, accuracy: 0.01)

        // Interrupt mid-drag releases held mouse button atomically
        XCTAssertTrue(DesktopActions.holdInput(target: "left", at: CGPoint(x: 100, y: 100), inputTracker: tracker, registry: registry, postEvents: false).ok)
        let esc = DoubleEscapeDetector()
        esc.recordKeyDown(keyCode: DoubleEscapeDetector.escapeKeyCode, timestamp: 10.0)
        esc.recordKeyDown(keyCode: DoubleEscapeDetector.escapeKeyCode, timestamp: 10.1)
        XCTAssertTrue(esc.isTriggered)
        let guardObj = InterruptGuard(escapeDetector: esc)
        let interruptedOK = DesktopActions.move(
            to: CGPoint(x: 500, y: 100),
            from: CGPoint(x: 100, y: 100),
            speedPtPerSec: 400,
            preset: .fast,
            guard: guardObj,
            inputTracker: tracker,
            registry: registry,
            postEvents: false
        )
        XCTAssertFalse(interruptedOK)
        XCTAssertNil(registry.heldMouseButton(), "Interrupted move must atomically release held mouse button")

        // 2. Native macOS double/triple-click state machine (`ClickStateTracker` + `DesktopActions.click`)
        let clickTracker = ClickStateTracker()
        let pt = CGPoint(x: 420, y: 260)
        var clickStates: [Int] = []

        XCTAssertTrue(DesktopActions.click(
            at: pt, button: "left", count: 1, inputTracker: tracker, registry: registry,
            clickTracker: clickTracker, now: 100.0, doubleClickInterval: 0.5, postEvents: false,
            eventObserver: { s, _, _ in clickStates.append(s) }
        ))
        // 2nd click within 0.2s & 2pt -> native clickState == 2 (double-click!)
        XCTAssertTrue(DesktopActions.click(
            at: CGPoint(x: 421.5, y: 261.0), button: "left", count: 1, inputTracker: tracker, registry: registry,
            clickTracker: clickTracker, now: 100.2, doubleClickInterval: 0.5, postEvents: false,
            eventObserver: { s, _, _ in clickStates.append(s) }
        ))
        // 3rd click within 0.15s -> native clickState == 3 (triple-click!)
        XCTAssertTrue(DesktopActions.click(
            at: pt, button: "left", count: 1, inputTracker: tracker, registry: registry,
            clickTracker: clickTracker, now: 100.35, doubleClickInterval: 0.5, postEvents: false,
            eventObserver: { s, _, _ in clickStates.append(s) }
        ))
        // 4th click wraps cleanly back to 1
        XCTAssertTrue(DesktopActions.click(
            at: pt, button: "left", count: 1, inputTracker: tracker, registry: registry,
            clickTracker: clickTracker, now: 100.45, doubleClickInterval: 0.5, postEvents: false,
            eventObserver: { s, _, _ in clickStates.append(s) }
        ))
        // Different button resets to 1; moved > 4pt resets to 1; expired interval resets to 1
        XCTAssertTrue(DesktopActions.click(
            at: pt, button: "right", count: 1, inputTracker: tracker, registry: registry,
            clickTracker: clickTracker, now: 100.50, doubleClickInterval: 0.5, postEvents: false,
            eventObserver: { s, _, _ in clickStates.append(s) }
        ))
        XCTAssertTrue(DesktopActions.click(
            at: CGPoint(x: 430, y: 260), button: "right", count: 1, inputTracker: tracker, registry: registry,
            clickTracker: clickTracker, now: 100.60, doubleClickInterval: 0.5, postEvents: false,
            eventObserver: { s, _, _ in clickStates.append(s) }
        ))
        XCTAssertTrue(DesktopActions.click(
            at: CGPoint(x: 430, y: 260), button: "right", count: 1, inputTracker: tracker, registry: registry,
            clickTracker: clickTracker, now: 102.0, doubleClickInterval: 0.5, postEvents: false,
            eventObserver: { s, _, _ in clickStates.append(s) }
        ))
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

        // 2. `move` valid forms (`X,Y`, `X Y`, `+DX,-DY`, `+DX +DY`, optional trailing `SPEED`)
        let m1 = try XCTUnwrap(SkydiveWireStreamParser.parseLine("move 640,360")?.toolCall)
        XCTAssertEqual(m1.toolName, "move")
        XCTAssertEqual(m1.args["x"] as? Double, 640)
        XCTAssertEqual(m1.args["y"] as? Double, 360)
        XCTAssertNil(m1.args["speed"])

        let m2 = try XCTUnwrap(SkydiveWireStreamParser.parseLine("move 640 360 850")?.toolCall)
        XCTAssertEqual(m2.args["x"] as? Double, 640)
        XCTAssertEqual(m2.args["y"] as? Double, 360)
        XCTAssertEqual(m2.args["speed"] as? Double, 850)

        let m3 = try XCTUnwrap(SkydiveWireStreamParser.parseLine("move +40,-20 500")?.toolCall)
        XCTAssertEqual(m3.args["x"] as? String, "+40")
        XCTAssertEqual(m3.args["y"] as? String, "-20")
        XCTAssertEqual(m3.args["speed"] as? Double, 500)

        let m4 = try XCTUnwrap(SkydiveWireStreamParser.parseLine("move -10 +30")?.toolCall)
        XCTAssertEqual(m4.args["x"] as? String, "-10")
        XCTAssertEqual(m4.args["y"] as? String, "+30")

        // 3. `move` invalid speeds (`0`, `-5`, `0.5`, `NaN`, `inf`, `fast`) return structured error args
        for badMove in [
            "move 300,200 0",
            "move 300,200 -5",
            "move 300,200 0.5",
            "move 300,200 NaN",
            "move 300,200 inf",
            "move 300,200 turbo",
        ] {
            let call = try XCTUnwrap(SkydiveWireStreamParser.parseLine(badMove)?.toolCall)
            XCTAssertEqual(call.toolName, "move")
            let err = call.args["error"] as? String
            XCTAssertNotNil(err, "'\(badMove)' must report an explicit error")
            XCTAssertTrue(err?.contains("speed") == true, "Error for '\(badMove)' should mention speed: \(err ?? "")")
        }

        // 4. `hold` with coordinates returns structured error args
        for badHold in ["hold left 100 200", "hold left x=100 y=200"] {
            let call = try XCTUnwrap(SkydiveWireStreamParser.parseLine(badHold)?.toolCall)
            XCTAssertEqual(call.toolName, "hold")
            XCTAssertNotNil(call.args["error"] as? String, "'\(badHold)' must reject coordinates cleanly")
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

        let session = AgentSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            captureFrameHook: { _ in
                captureCount.withLock { $0 += 1 }
                return frame
            },
            dockCheckHook: { _ in false },
            clickActionHook: { pt, button, _, _ in
                recordedClicks.withLock { $0.append((pt, button)) }
            },
            moveActionWithSpeedHook: { pt, speed in
                recordedMoves.withLock { $0.append((pt, speed)) }
            },
            frontmostAppHook: { ("Notes", "com.apple.Notes", 888) },
            textActionHook: { text in
                typedTexts.withLock { $0.append(text) }
                return (true, nil)
            },
            pressKeysActionHook: { keys, _ in
                pressedKeys.withLock { $0.append(keys) }
                return true
            },
            postActionSleepHook: { _ in }
        )

        // Seed initial frame (capture #1)
        session.submitTextPrompt("测试移动和点击")
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 1 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        // 1. Each invalid command (`click 100 200`, `move 1500,300`, `move 500,300 0`, `hold left 100 200`)
        //    surfaces its explicit [ERR] message cleanly in [WIRE_RESULTS] without dropping or crashing!
        let errorCases: [(cmd: String, expectedSubstring: String)] = [
            ("click 100 200", "no coordinates"),
            ("move 1500,300", "outside captured frame bounds"),
            ("move 500,300 0", "speed"),
            ("hold left 100 200", "no coordinates"),
        ]
        for (idx, item) in errorCases.enumerated() {
            let targetCount = 2 + idx
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta("\(item.cmd)\n"))
            session.dispatchEventForTesting(.responseDone)
            for _ in 0..<60 {
                if (await transport.userTexts).count >= targetCount { break }
                try await Task.sleep(nanoseconds: 15_000_000)
            }
            let reply = (await transport.userTexts)[targetCount - 1]
            XCTAssertTrue(
                reply.contains("[ERR] \(item.cmd)") && reply.contains(item.expectedSubstring),
                "Expected [ERR] for '\(item.cmd)' containing '\(item.expectedSubstring)': \(reply)"
            )
        }
        XCTAssertTrue(recordedClicks.withLock { $0 }.isEmpty)
        XCTAssertTrue(recordedMoves.withLock { $0 }.isEmpty)

        // 2. `move 400,300 600` + `click` + `click` (double-click!) + relative `move +50,-40` + `click right`:
        //    - pointer stays at (400,300) for both clicks (no cursor restore!)
        //    - relative move starts from (400,300) -> (450,260), then `click right` lands at (450,260)
        //    - AgentCursorPanel stays visible at (450,260)
        //    - intermediate captures skipped between `move -> click`, `click -> click`, and `move -> click`
        let capturesBeforeDoubleClick = captureCount.withLock { $0 }
        let turnsBeforeDoubleClick = (await transport.userTexts).count
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("""
        move 400,300 600
        click
        click
        move +50,-40
        click right
        say "提前说"
        done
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
        // Captures: only 2nd `click` (before `move`) and final `click right` captured = 2 captures for 5 commands!
        XCTAssertEqual(captureCount.withLock { $0 } - capturesBeforeDoubleClick, 2)
        // Premature `say`/`done` after `move` + `click` (without `text` + `press return`) MUST be suppressed!
        XCTAssertFalse(state.showAnswerPlatter)
        XCTAssertEqual(state.streamingAnswer, "")

        // 3. Explicit terminal submit batch `move 600,500` + `click` + `text 你好` + `press return` + `say` + `done`
        //    completes cleanly in 1 turn with ZERO extra continuation!
        let countBeforeSubmit = (await transport.userTexts).count
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("""
        move 600,500
        click
        text 你好
        press return
        say "已发出"
        done
        """))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if state.showAnswerPlatter && !pressedKeys.withLock({ $0 }).isEmpty { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(typedTexts.withLock { $0 }, ["你好"])
        XCTAssertEqual(pressedKeys.withLock { $0 }, ["return"])
        XCTAssertTrue(state.showAnswerPlatter)
        XCTAssertEqual(state.streamingAnswer, "已发出")
        let countAfterSubmit = (await transport.userTexts).count
        XCTAssertEqual(countAfterSubmit, countBeforeSubmit, "move + click + text + press return + say + done must finish in 1 turn")
    }
}
