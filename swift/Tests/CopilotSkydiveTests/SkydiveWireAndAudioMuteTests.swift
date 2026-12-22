import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import CopilotSkydive

final class SkydiveWireAndAudioMuteTests: XCTestCase {

    // MARK: - Local Test Helpers

    private final class ThreadSafeBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ value: T) { self.value = value }
        func withLock<R>(_ body: (inout T) -> R) -> R {
            lock.lock()
            defer { lock.unlock() }
            return body(&value)
        }
        func get() -> T { withLock { $0 } }
    }

    private struct RecordedUserText: Sendable {
        let text: String
        let attachedJPEG: Data?
        let attachedImages: [ScreenImageAttachment]
        let triggerResponse: Bool
    }

    private struct RecordedToolOutput: Sendable {
        let callID: String
        let outputJSON: String
        let attachedJPEG: Data?
        let triggerResponse: Bool
    }

    private actor RecordingMockTransport: RealtimeTransport {
        private var handler: (@Sendable (RealtimeEvent) -> Void)?
        private var isConnected = true
        private(set) var userTexts: [RecordedUserText] = []
        private(set) var toolOutputs: [RecordedToolOutput] = []
        private(set) var createResponseCount: Int = 0

        func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {
            self.handler = handler
        }

        func connect() async throws { isConnected = true }
        func disconnect() async { isConnected = false }
        func connected() async -> Bool { isConnected }
        func appendAudioPCM16(_ pcmData: Data) async {}

        func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
            let images = attachedJPEG.map { [ScreenImageAttachment(jpegData: $0)] } ?? []
            userTexts.append(RecordedUserText(text: text, attachedJPEG: attachedJPEG, attachedImages: images, triggerResponse: triggerResponse))
        }

        func sendUserText(_ text: String, attachedImages: [ScreenImageAttachment], triggerResponse: Bool) async throws {
            userTexts.append(RecordedUserText(text: text, attachedJPEG: attachedImages.last?.jpegData, attachedImages: attachedImages, triggerResponse: triggerResponse))
        }

        func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}

        func createResponse() async throws {
            createResponseCount += 1
        }

        func cancelResponse() async {}
    }

    private func makeSolidImage(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) throws -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for idx in stride(from: 0, to: pixels.count, by: 4) {
            pixels[idx] = r
            pixels[idx + 1] = g
            pixels[idx + 2] = b
            pixels[idx + 3] = 255
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        return try XCTUnwrap(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
    }

    private func encodeJPEG(_ image: CGImage, quality: CGFloat = 0.85) throws -> Data {
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    private func decodeRGBABytes(fromJPEG data: Data) throws -> (width: Int, height: Int, bytes: [UInt8]) {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let cgImage = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let width = cgImage.width
        let height = cgImage.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ))
        // CoreGraphics bitmap buffer row 0 is the top of the image when drawn upright into (0, 0, w, h).
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return (width, height, bytes)
    }

    private func pixelRGB(in decoded: (width: Int, height: Int, bytes: [UInt8]), x: Int, y: Int) -> (r: Int, g: Int, b: Int) {
        let cx = max(0, min(decoded.width - 1, x))
        let cy = max(0, min(decoded.height - 1, y))
        let offset = (cy * decoded.width + cx) * 4
        return (Int(decoded.bytes[offset]), Int(decoded.bytes[offset + 1]), Int(decoded.bytes[offset + 2]))
    }

    private func countMatchingPixels(
        in decoded: (width: Int, height: Int, bytes: [UInt8]),
        around centerX: Int,
        centerY: Int,
        radius: Int,
        predicate: (_ r: Int, _ g: Int, _ b: Int) -> Bool
    ) -> Int {
        var count = 0
        let minY = max(0, centerY - radius)
        let maxY = min(decoded.height - 1, centerY + radius)
        let minX = max(0, centerX - radius)
        let maxX = min(decoded.width - 1, centerX + radius)
        for y in minY...maxY {
            for x in minX...maxX {
                let px = pixelRGB(in: decoded, x: x, y: y)
                if predicate(px.r, px.g, px.b) {
                    count += 1
                }
            }
        }
        return count
    }

    private func makeCapturedFrame(
        width: Int = 640,
        height: Int = 400,
        screenWidth: Double = 1280,
        screenHeight: Double = 800,
        r: UInt8 = 255,
        g: UInt8 = 255,
        b: UInt8 = 255,
        thumbByte: UInt8 = 200
    ) throws -> CapturedFrame {
        let cg = try makeSolidImage(width: width, height: height, r: r, g: g, b: b)
        let jpg = try encodeJPEG(cg)
        let geom = DisplayGeometry(
            displayID: 1,
            originX: 0,
            originY: 0,
            screenWidth: screenWidth,
            screenHeight: screenHeight,
            imageWidth: width,
            imageHeight: height,
            backingScaleFactor: 2.0
        )
        return CapturedFrame(
            cgImage: cg,
            jpegData: jpg,
            geometry: geom,
            thumbnail: [UInt8](repeating: thumbByte, count: 64),
            capturedAt: CFAbsoluteTimeGetCurrent(),
            frameGeneration: 0
        )
    }

    private func makePCM16Data(_ samples: [Int16]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    private func parseJSONObject(_ jsonText: String) throws -> [String: Any] {
        let obj = try JSONSerialization.jsonObject(with: Data(jsonText.utf8))
        return try XCTUnwrap(obj as? [String: Any])
    }

    // MARK: - 1. EnvConfig & SkydiveWireStreamParser Tests

    func testEnvConfigPointerMarkerDefaultAndOptOut() {
        let defaults = EnvConfig(values: [:])
        XCTAssertEqual(defaults.backend, "responses-direct")
        XCTAssertTrue(defaults.pointerMarkerEnabled)

        XCTAssertFalse(EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]).pointerMarkerEnabled)
        XCTAssertFalse(EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "false"]).pointerMarkerEnabled)
    }

    func testWireStreamParserCharByCharAndImmediateNewlineEmission() throws {
        var parser = SkydiveWireStreamParser()
        let stream = """
        say "正在切到周四"
        move 0.25,0.50
        move 440 280 600
        click right
        done "已切好"
        """

        var emittedAtIndex: [(Int, SkydiveWireCommand)] = []
        let chars = Array(stream)
        for (idx, ch) in chars.enumerated() {
            let cmds = parser.feed(String(ch))
            for c in cmds {
                emittedAtIndex.append((idx, c))
            }
        }

        // Char-by-char `say` streams live `.sayDelta` chunks BEFORE `\n`, then the 4 lines emit immediately on `\n`.
        let streamedSay = emittedAtIndex.compactMap { entry -> String? in
            if case .sayDelta(let chunk) = entry.1 { return chunk }
            return nil
        }.joined()
        XCTAssertEqual(streamedSay, "正在切到周四")

        let completedLines = emittedAtIndex.filter {
            if case .sayDelta = $0.1 { return false }
            return true
        }
        XCTAssertEqual(completedLines.count, 4)
        XCTAssertEqual(completedLines[0].1, .say("正在切到周四"))
        XCTAssertLessThan(completedLines[0].0, chars.count - 1)

        let cmd1 = try XCTUnwrap(completedLines[1].1.toolCall)
        XCTAssertEqual(cmd1.toolName, "move")
        XCTAssertEqual(cmd1.args["x"] as? Double, 0.25)
        XCTAssertEqual(cmd1.args["y"] as? Double, 0.50)

        let cmd2 = try XCTUnwrap(completedLines[2].1.toolCall)
        XCTAssertEqual(cmd2.toolName, "move")
        XCTAssertEqual(cmd2.args["x"] as? Double, 440)
        XCTAssertEqual(cmd2.args["y"] as? Double, 280)
        XCTAssertEqual(cmd2.args["speed"] as? Double, 600)

        let cmd3 = try XCTUnwrap(completedLines[3].1.toolCall)
        XCTAssertEqual(cmd3.toolName, "click")
        XCTAssertEqual(cmd3.args["button"] as? String, "right")

        // Final line had no trailing '\n' -> emitted cleanly by finish().
        let tail = parser.finish()
        XCTAssertEqual(tail, [.done(summary: "已切好")])
        XCTAssertTrue(parser.finish().isEmpty)
    }

    func testWireStreamParserAllVerbsHybridTargetsEscapesAndTolerance() throws {
        var parser = SkydiveWireStreamParser()
        let chunks = [
            "```wire\n",
            "# this is a comment line\n",
            "// another comment\n",
            "   \n",
            "- move 0.25,0.50\n",
            "1. click\n",
            "click right\n",
            "click middle\n",
            "text \"你好，\\\"Copilot\\\"\\n第二行\"\n",
            "text 会议纪要\n",
            "hotkey cmd+e\n",
            "press return\n",
            "scroll dy=-400 at=500,300\n",
            "scroll 0 -240\n",
            "move 100,200\n",
            "hold left\n",
            "move 400,500 500\n",
            "release\n",
            "open_app \"Microsoft Teams\"\n",
            "open_url \"https://example.com/calendar\"\n",
            "wait 250\n",
            "list_windows \"Microsoft Teams\"\n",
            "highlight 320 240 label=\"看这里\"\n",
            "clear_annotations\n",
            "say \"面向用户的简短中文回复\"\n",
            "这是一句不带动词前缀的自然语言回复。\n",
            "```\n",
            "done\n",
        ]

        var all: [SkydiveWireCommand] = []
        for chunk in chunks {
            all.append(contentsOf: parser.feed(chunk))
        }
        all.append(contentsOf: parser.finish())

        XCTAssertEqual(all.count, 23)

        // 0: move 0.25,0.50
        let c0 = try XCTUnwrap(all[0].toolCall)
        XCTAssertEqual(c0.toolName, "move")
        XCTAssertEqual(c0.args["x"] as? Double, 0.25)
        XCTAssertEqual(c0.args["y"] as? Double, 0.50)

        // 1: click (defaults to left)
        let c1 = try XCTUnwrap(all[1].toolCall)
        XCTAssertEqual(c1.toolName, "click")
        XCTAssertEqual(c1.args["button"] as? String, "left")

        // 2: click right
        let c2 = try XCTUnwrap(all[2].toolCall)
        XCTAssertEqual(c2.toolName, "click")
        XCTAssertEqual(c2.args["button"] as? String, "right")

        // 3: click middle
        let c3 = try XCTUnwrap(all[3].toolCall)
        XCTAssertEqual(c3.toolName, "click")
        XCTAssertEqual(c3.args["button"] as? String, "middle")

        // 4: text with Chinese, escaped quotes, \n
        let c4 = try XCTUnwrap(all[4].toolCall)
        XCTAssertEqual(c4.toolName, "text")
        XCTAssertEqual(c4.args["text"] as? String, "你好，\"Copilot\"\n第二行")

        // 5: unquoted literal `text 会议纪要`
        let c5 = try XCTUnwrap(all[5].toolCall)
        XCTAssertEqual(c5.toolName, "text")
        XCTAssertEqual(c5.args["text"] as? String, "会议纪要")

        // 6 & 7: hotkey / press
        let c6 = try XCTUnwrap(all[6].toolCall)
        XCTAssertEqual(c6.toolName, "press_keys")
        XCTAssertEqual(c6.args["keys"] as? String, "cmd+e")
        let c7 = try XCTUnwrap(all[7].toolCall)
        XCTAssertEqual(c7.toolName, "press_keys")
        XCTAssertEqual(c7.args["keys"] as? String, "return")

        // 8 & 9: scroll
        let c8 = try XCTUnwrap(all[8].toolCall)
        XCTAssertEqual(c8.toolName, "scroll")
        XCTAssertEqual(c8.args["dy"] as? Int, -400)
        XCTAssertEqual(c8.args["x"] as? Double, 500)
        XCTAssertEqual(c8.args["y"] as? Double, 300)
        let c9 = try XCTUnwrap(all[9].toolCall)
        XCTAssertEqual(c9.toolName, "scroll")
        XCTAssertEqual(c9.args["dx"] as? Int, 0)
        XCTAssertEqual(c9.args["dy"] as? Int, -240)

        // 10, 11, 12, 13: decoupled drag via move -> hold left -> move with speed -> release
        let c10 = try XCTUnwrap(all[10].toolCall)
        XCTAssertEqual(c10.toolName, "move")
        XCTAssertEqual(c10.args["x"] as? Double, 100)
        XCTAssertEqual(c10.args["y"] as? Double, 200)

        let c11 = try XCTUnwrap(all[11].toolCall)
        XCTAssertEqual(c11.toolName, "hold")
        XCTAssertEqual(c11.args["target"] as? String, "left")

        let c12 = try XCTUnwrap(all[12].toolCall)
        XCTAssertEqual(c12.toolName, "move")
        XCTAssertEqual(c12.args["x"] as? Double, 400)
        XCTAssertEqual(c12.args["y"] as? Double, 500)
        XCTAssertEqual(c12.args["speed"] as? Double, 500)

        let c13 = try XCTUnwrap(all[13].toolCall)
        XCTAssertEqual(c13.toolName, "release")

        // 14 & 15: open_app, open_url
        let c14 = try XCTUnwrap(all[14].toolCall)
        XCTAssertEqual(c14.toolName, "open_app")
        XCTAssertEqual(c14.args["name"] as? String, "Microsoft Teams")

        let c15 = try XCTUnwrap(all[15].toolCall)
        XCTAssertEqual(c15.toolName, "open_url")
        XCTAssertEqual(c15.args["url"] as? String, "https://example.com/calendar")

        // 16: wait 250 -> 0.25s
        let c16 = try XCTUnwrap(all[16].toolCall)
        XCTAssertEqual(c16.toolName, "wait")
        XCTAssertEqual(c16.args["seconds"] as? Double ?? -1, 0.25, accuracy: 0.001)

        // 17: list_windows "Microsoft Teams"
        let c17 = try XCTUnwrap(all[17].toolCall)
        XCTAssertEqual(c17.toolName, "list_windows")
        XCTAssertEqual(c17.args["app"] as? String, "Microsoft Teams")

        // 18 & 19: highlight & clear_annotations
        let c18 = try XCTUnwrap(all[18].toolCall)
        XCTAssertEqual(c18.toolName, "highlight")
        XCTAssertEqual(c18.args["x"] as? Double, 320)
        XCTAssertEqual(c18.args["y"] as? Double, 240)
        XCTAssertEqual(c18.args["caption"] as? String, "看这里")

        let c19 = try XCTUnwrap(all[19].toolCall)
        XCTAssertEqual(c19.toolName, "clear_annotations")

        // 20 & 21: say & plain-prose fallback
        XCTAssertEqual(all[20], .say("面向用户的简短中文回复"))
        XCTAssertEqual(all[21], .say("这是一句不带动词前缀的自然语言回复。"))

        // 22: bare done
        XCTAssertEqual(all[22], .done(summary: nil))
    }

    func testWireStreamParserResetClearsPartialBuffer() {
        var parser = SkydiveWireStreamParser()
        XCTAssertTrue(parser.feed("click 100").isEmpty)
        parser.reset()
        XCTAssertTrue(parser.finish().isEmpty)
        let cmds = parser.feed("open_app \"Safari\"\n")
        XCTAssertEqual(cmds.count, 1)
        XCTAssertEqual(cmds[0].toolCall?.toolName, "open_app")
    }

    // MARK: - 2. AgentSession Skydive-Wire Mid-Stream Dispatch, Continuation & Telemetry

    @MainActor
    func testAgentSessionWireModeDispatchesMidStreamStreamsSayAndContinuesUntilDone() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-wire-session-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let eventsURL = tmpDir.appendingPathComponent("events.jsonl")

        let cfg = EnvConfig(values: [
            "SKYDIVE_COMMAND_PROTOCOL": "wire",
            "SKYDIVE_POINTER_MARKER": "1",
        ])
        let telemetry = TelemetryLogger(
            config: cfg,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )
        let transport = RecordingMockTransport()
        let state = AppState()
        let sampleFrame = try makeCapturedFrame(width: 640, height: 400, r: 240, g: 240, b: 240)
        let executedTools = ThreadSafeBox<[(String, [String: Any])]>([])
        let firstToolExecuted = expectation(description: "First wire tool executes BEFORE response.done")
        let secondToolExecuted = expectation(description: "Second wire tool executes BEFORE response.done")

        let session = AgentSession(
            state: state,
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: telemetry,
            captureFrameHook: { _ in sampleFrame },
            frontmostAppProvider: { AppIdentity(name: "Finder", bundleID: "com.apple.finder", pid: 100) },
            testToolHook: { name, args in
                let count = executedTools.withLock { list -> Int in
                    list.append((name, args))
                    return list.count
                }
                if count == 1 {
                    firstToolExecuted.fulfill()
                } else if count == 2 {
                    secondToolExecuted.fulfill()
                }
                return ["ok": true, "tool": name]
            },
            audioStartHook: {}
        )

        // Start turn via responseCreated and stream deltas incrementally BEFORE responseDone.
        session.dispatchEventForTesting(.connected(backend: "Voice Live"))
        session.dispatchEventForTesting(.responseCreated)

        // 1. Stream `say` -> immediately updates streamingAnswer without leaking raw DSL.
        session.dispatchEventForTesting(.assistantTextDelta("say \"正在打开 Teams\"\n"))
        XCTAssertEqual(state.streamingAnswer, "正在打开 Teams")
        XCTAssertTrue(state.showAnswerPlatter)

        // 2. Stream first executable command in 2 split deltas -> MUST execute BEFORE `.responseDone`!
        session.dispatchEventForTesting(.assistantTextDelta("open_app \"Microsoft "))
        session.dispatchEventForTesting(.assistantTextDelta("Teams\"\n"))
        await fulfillment(of: [firstToolExecuted], timeout: 2.0)

        // Verify execution happened mid-stream while response is STILL open!
        let snapshotAfterFirst = executedTools.get()
        XCTAssertEqual(snapshotAfterFirst.count, 1)
        XCTAssertEqual(snapshotAfterFirst[0].0, "open_app")
        XCTAssertEqual(snapshotAfterFirst[0].1["name"] as? String, "Microsoft Teams")

        // 3. Stream second command -> also executes mid-stream BEFORE `.responseDone`!
        session.dispatchEventForTesting(.assistantTextDelta("hotkey cmd+e\n"))
        await fulfillment(of: [secondToolExecuted], timeout: 2.0)

        // Raw DSL lines must NEVER leak into user-visible `streamingAnswer`, AND `open_app` in the same response
        // suppresses & hides the intermediate `"正在打开 Teams"` progress chatter.
        session.dispatchEventForTesting(.assistantTextDone("say \"正在打开 Teams\"\nopen_app \"Microsoft Teams\"\nhotkey cmd+e\n"))
        XCTAssertEqual(state.streamingAnswer, "")
        XCTAssertFalse(state.showAnswerPlatter)
        XCTAssertFalse(state.streamingAnswer.contains("open_app"))
        XCTAssertFalse(state.streamingAnswer.contains("hotkey"))

        // 4. Now emit `.responseDone` (without `done` command) -> continuation must send ONE `[WIRE_RESULTS]` turn with screenshot!
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<40 {
            let texts = await transport.userTexts
            if !texts.isEmpty { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        let sentAfterRound1 = await transport.userTexts
        XCTAssertEqual(sentAfterRound1.count, 1)
        let continuation = try XCTUnwrap(sentAfterRound1.first)
        XCTAssertTrue(continuation.triggerResponse)
        XCTAssertTrue(continuation.text.hasPrefix("[WIRE_RESULTS]"))
        XCTAssertTrue(continuation.text.contains("open_app"))
        XCTAssertTrue(continuation.text.contains("press_keys"))
        XCTAssertNotNil(continuation.attachedJPEG, "Wire continuation should attach the latest screenshot")

        // 5. Round 2 emits `say` + non-newline-terminated `done` -> `.responseDone` flushes `done` and stops cleanly!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("say \"已切换到周四日程\"\n"))
        session.dispatchEventForTesting(.assistantTextDelta("done \"全部完成\""))
        session.dispatchEventForTesting(.responseDone)
        try await Task.sleep(nanoseconds: 50_000_000)

        let sentAfterRound2 = await transport.userTexts
        XCTAssertEqual(sentAfterRound2.count, 1, "No further continuation turn should be sent after `done`")
        XCTAssertEqual(state.phase, .idle)
        XCTAssertTrue(state.streamingAnswer.contains("已切换到周四日程"))
        XCTAssertTrue(state.streamingAnswer.contains("全部完成"))
        XCTAssertFalse(state.streamingAnswer.contains("done "))

        // 6. Verify A/B telemetry recorded command_protocol, first_token_ms, first_command_dispatch_ms, schema_prompt_chars.
        let rawLog = try String(contentsOf: eventsURL, encoding: .utf8)
        let jsonLines = rawLog.split(separator: "\n").compactMap { try? parseJSONObject(String($0)) }

        let timingEvents = jsonLines.filter { ($0["name"] as? String) == "protocol.ab_timing" }
        XCTAssertFalse(timingEvents.isEmpty)
        let firstTokenEvent = try XCTUnwrap(timingEvents.first(where: { ($0["stage"] as? String) == "first_token" }))
        XCTAssertEqual(firstTokenEvent["command_protocol"] as? String, "wire")
        XCTAssertNotNil(firstTokenEvent["first_token_ms"] as? Double)
        XCTAssertGreaterThan((firstTokenEvent["schema_prompt_chars"] as? Int) ?? 0, 0)

        let firstDispatchEvent = try XCTUnwrap(timingEvents.first(where: { ($0["stage"] as? String) == "first_command_dispatch" }))
        XCTAssertEqual(firstDispatchEvent["command_protocol"] as? String, "wire")
        XCTAssertEqual(firstDispatchEvent["tool"] as? String, "open_app")
        XCTAssertNotNil(firstDispatchEvent["first_command_dispatch_ms"] as? Double)
    }

    // MARK: - 3. PointerMarkerAnnotator & Post-Click Self-Calibration Tests

    func testPointerMarkerAnnotatorDrawsVividRedCrosshairAndWhiteHaloOnWhiteAndBlackImages() throws {
        let targetPoint = CGPoint(x: 220, y: 140)

        // 1. Solid white background (light UI)
        let whiteImage = try makeSolidImage(width: 640, height: 400, r: 255, g: 255, b: 255)
        let annotatedWhite = try XCTUnwrap(PointerMarkerAnnotator.annotate(cgImage: whiteImage, imagePoint: targetPoint))
        XCTAssertGreaterThan(annotatedWhite.count, 100)
        XCTAssertEqual(annotatedWhite[0], 0xFF)
        XCTAssertEqual(annotatedWhite[1], 0xD8)

        let decodedWhite = try decodeRGBABytes(fromJPEG: annotatedWhite)
        XCTAssertEqual(decodedWhite.width, 640)
        XCTAssertEqual(decodedWhite.height, 400)

        let redOnWhite = countMatchingPixels(
            in: decodedWhite,
            around: Int(targetPoint.x),
            centerY: Int(targetPoint.y),
            radius: 26,
            predicate: { r, g, b in r > 180 && g < 85 && b < 85 }
        )
        XCTAssertGreaterThan(redOnWhite, 80, "Expected vivid red crosshair pixels around (220,140) on white background")

        // Verify non-inverted top-left Y orientation: mirror Y (400 - 140 = 260) must have 0 red pixels.
        let redAtMirroredY = countMatchingPixels(
            in: decodedWhite,
            around: Int(targetPoint.x),
            centerY: 400 - Int(targetPoint.y),
            radius: 20,
            predicate: { r, g, b in r > 180 && g < 85 && b < 85 }
        )
        XCTAssertEqual(redAtMirroredY, 0, "Crosshair must be drawn at top-left y=140, not inverted y=260")

        // Far corner must remain white (unmodified).
        let cornerWhite = pixelRGB(in: decodedWhite, x: 10, y: 10)
        XCTAssertGreaterThan(cornerWhite.r, 240)
        XCTAssertGreaterThan(cornerWhite.g, 240)
        XCTAssertGreaterThan(cornerWhite.b, 240)

        // 2. Solid black background (dark UI): must show BOTH vivid red reticle AND white outer halo!
        let blackImage = try makeSolidImage(width: 640, height: 400, r: 0, g: 0, b: 0)
        let annotatedBlack = try XCTUnwrap(PointerMarkerAnnotator.annotate(cgImage: blackImage, imagePoint: targetPoint))
        let decodedBlack = try decodeRGBABytes(fromJPEG: annotatedBlack)

        let redOnBlack = countMatchingPixels(
            in: decodedBlack,
            around: Int(targetPoint.x),
            centerY: Int(targetPoint.y),
            radius: 26,
            predicate: { r, g, b in r > 180 && g < 85 && b < 85 }
        )
        let whiteHaloOnBlack = countMatchingPixels(
            in: decodedBlack,
            around: Int(targetPoint.x),
            centerY: Int(targetPoint.y),
            radius: 30,
            predicate: { r, g, b in r > 200 && g > 200 && b > 200 }
        )
        XCTAssertGreaterThan(redOnBlack, 80, "Expected vivid red crosshair pixels on black background")
        XCTAssertGreaterThan(whiteHaloOnBlack, 80, "Expected white contrast halo pixels around red crosshair on black background")

        // Far corner remains black.
        let cornerBlack = pixelRGB(in: decodedBlack, x: 10, y: 10)
        XCTAssertLessThan(cornerBlack.r, 15)
        XCTAssertLessThan(cornerBlack.g, 15)
        XCTAssertLessThan(cornerBlack.b, 15)
    }

    func testPointerMarkerAnnotatorJPEGOverloadClampingFrameImmutabilityAndSpeed() throws {
        // JPEG Data overload + safe clamping of out-of-bounds coordinates
        let frame = try makeCapturedFrame(width: 640, height: 400, screenWidth: 1280, screenHeight: 800, r: 20, g: 20, b: 20)
        let originalJPEGCopy = Data(frame.jpegData)

        let clampedNeg = try XCTUnwrap(PointerMarkerAnnotator.annotate(jpegData: frame.jpegData, imagePoint: CGPoint(x: -50, y: -25)))
        let clampedFar = try XCTUnwrap(PointerMarkerAnnotator.annotate(jpegData: frame.jpegData, imagePoint: CGPoint(x: 9999, y: 9999)))
        XCTAssertEqual(clampedNeg[0], 0xFF)
        XCTAssertEqual(clampedNeg[1], 0xD8)
        XCTAssertEqual(clampedFar[0], 0xFF)
        XCTAssertEqual(clampedFar[1], 0xD8)

        // Frame overload maps screen (640, 400) -> image (320, 200) and NEVER mutates frame.jpegData.
        let annotatedFrameJPEG = try XCTUnwrap(PointerMarkerAnnotator.annotate(frame: frame, screenPoint: CGPoint(x: 640, y: 400)))
        XCTAssertEqual(frame.jpegData, originalJPEGCopy, "PointerMarkerAnnotator must NEVER mutate frame.jpegData")
        XCTAssertNotEqual(annotatedFrameJPEG, frame.jpegData)

        let decoded = try decodeRGBABytes(fromJPEG: annotatedFrameJPEG)
        let redAtProjectedCenter = countMatchingPixels(
            in: decoded,
            around: 320,
            centerY: 200,
            radius: 24,
            predicate: { r, g, b in r > 180 && g < 85 && b < 85 }
        )
        XCTAssertGreaterThan(redAtProjectedCenter, 80)

        // Speed check on a 640x400 image (warm + timed loop)
        _ = PointerMarkerAnnotator.annotate(cgImage: frame.cgImage, imagePoint: CGPoint(x: 320, y: 200))
        let start = CFAbsoluteTimeGetCurrent()
        for _ in 0..<10 {
            _ = PointerMarkerAnnotator.annotate(cgImage: frame.cgImage, imagePoint: CGPoint(x: 320, y: 200))
        }
        let avgMs = ((CFAbsoluteTimeGetCurrent() - start) * 1000.0) / 10.0
        print(String(format: "[PointerMarkerAnnotator] 640x400 CGImage annotate+JPEG avg=%.2fms", avgMs))
        XCTAssertLessThan(avgMs, 40.0, "PointerMarkerAnnotator average latency (\(avgMs)ms) should stay fast")
    }

    @MainActor
    func testAgentSessionClickAnnotatesOutboundJPEGAndIncludesPointerMarkerHint() async throws {
        // Verify Wire mode annotates the outbound post-click JPEG copy
        // without mutating latestFrame, and includes pointer_marker: "red_crosshair_at_(x,y)".
        let preFrame = try makeCapturedFrame(width: 640, height: 400, screenWidth: 1280, screenHeight: 800, r: 255, g: 255, b: 255, thumbByte: 100)
        let postFrame = try makeCapturedFrame(width: 640, height: 400, screenWidth: 1280, screenHeight: 800, r: 255, g: 255, b: 255, thumbByte: 220)
        let postOriginalBytes = Data(postFrame.jpegData)
        let captureCounter = ThreadSafeBox<Int>(0)

        let transport = RecordingMockTransport()
        let cfg = EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "1"])
        let clickFired = expectation(description: "click executed in wire mode")

        let session = AgentSession(
            state: AppState(),
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameHook: { _ in
                let n = captureCounter.withLock { c -> Int in
                    c += 1
                    return c
                }
                return n == 1 ? preFrame : postFrame
            },
            audioStartHook: {},
            dockCheckHook: { _ in false },
            clickActionHook: { _, _, _, _ in
                clickFired.fulfill()
            },
            moveActionHook: { _ in },
            frontmostAppHook: { (name: "Microsoft Teams", bundleID: "com.microsoft.teams2", pid: 4242) },
            activeWindowHook: { _ in CGRect(x: 0, y: 0, width: 1280, height: 800) }
        )

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 220,140\nclick\n"))

        await fulfillment(of: [clickFired], timeout: 3.0)
        session.dispatchEventForTesting(.responseDone)

        // Wait for outbound payload to be recorded on transport.
        for _ in 0..<60 {
            if !(await transport.userTexts).isEmpty { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let texts = await transport.userTexts
        let rec = try XCTUnwrap(texts.first)
        let outboundJPEG = try XCTUnwrap(rec.attachedJPEG)
        let outboundText = rec.text

        // 1. Outbound result includes exact pointer_marker hint.
        XCTAssertTrue(
            outboundText.contains("red_crosshair_at_(440,280)"),
            "Expected pointer_marker hint in wire output: \(outboundText)"
        )
        // 2. Stored postFrame JPEG bytes were NEVER mutated.
        XCTAssertEqual(postFrame.jpegData, postOriginalBytes)
        XCTAssertNotEqual(outboundJPEG, postOriginalBytes)

        // 3. Outbound JPEG has vivid red crosshair pixels at projected image point (220, 140).
        let decoded = try decodeRGBABytes(fromJPEG: outboundJPEG)
        let redPixels = countMatchingPixels(
            in: decoded,
            around: 220,
            centerY: 140,
            radius: 26,
            predicate: { r, g, b in r > 180 && g < 85 && b < 85 }
        )
        XCTAssertGreaterThan(redPixels, 80, "Expected red crosshair at image (220,140)")
    }

    // MARK: - 5. Hard Wire Observation Guard & Prompt Stability Tests

    @MainActor
    func testWireObservationGuardIgnoresSameTurnDoneForSeeScreenAndInspectUI() async throws {
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-wire-obs-guard-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let freshFrame = try makeCapturedFrame(width: 640, height: 400, r: 240, g: 245, b: 250, thumbByte: 180)
        let transport = RecordingMockTransport()
        let cfg = EnvConfig(values: ["SKYDIVE_COMMAND_PROTOCOL": "wire"])
        let state = AppState()

        let session = AgentSession(
            state: state,
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: true, keepTextOverride: true, saveScreenshotsOverride: false, eventsFileURL: logURL),
            actionGate: ActionGate(),
            captureFrameHook: { _ in freshFrame },
            audioStartHook: {},
            frontmostAppHook: { (name: "Microsoft Teams", bundleID: "com.microsoft.teams2", pid: 7777) },
            listWindowsHook: { [] }
        )

        // Response 1: `see_screen` + premature `done` in the SAME response.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("see_screen\ndone \"提前结束屏幕\"\n"))
        session.dispatchEventForTesting(.responseDone)

        for _ in 0..<60 {
            if (await transport.userTexts).count >= 1 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let continuationsAfterSee = await transport.userTexts
        XCTAssertEqual(continuationsAfterSee.count, 1, "see_screen + done must ignore done and dispatch [WIRE_RESULTS] continuation")
        XCTAssertTrue(continuationsAfterSee[0].text.contains("[WIRE_RESULTS]"))
        XCTAssertTrue(continuationsAfterSee[0].text.contains("see_screen"))
        XCTAssertNotNil(continuationsAfterSee[0].attachedJPEG, "see_screen continuation must attach fresh screenshot")
        XCTAssertFalse(state.streamingAnswer.contains("提前结束屏幕"), "Premature done summary must NOT surface to HUD")
        XCTAssertEqual(session.wireIgnoredDoneAfterObservationCount, 1)

        // Response 2: `list_windows` + premature `done` in the SAME response.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("list_windows\ndone \"提前结束窗口\"\n"))
        session.dispatchEventForTesting(.responseDone)

        for _ in 0..<60 {
            if (await transport.userTexts).count >= 2 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let continuationsAfterList = await transport.userTexts
        XCTAssertEqual(continuationsAfterList.count, 2, "list_windows + done must ignore done and dispatch [WIRE_RESULTS] continuation")
        XCTAssertTrue(continuationsAfterList[1].text.contains("list_windows"))
        XCTAssertNotNil(continuationsAfterList[1].attachedJPEG)
        XCTAssertFalse(state.streamingAnswer.contains("提前结束窗口"), "Premature done summary must NOT surface to HUD")
        XCTAssertEqual(session.wireIgnoredDoneAfterObservationCount, 2)

        // Response 3: clean `say` + `done` with NO observation commands -> completes normally without continuation.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("say \"已确认屏幕内容\"\ndone \"任务完成\"\n"))
        session.dispatchEventForTesting(.responseDone)

        try await Task.sleep(nanoseconds: 80_000_000)
        let finalContinuations = await transport.userTexts
        XCTAssertEqual(finalContinuations.count, 2, "Follow-up clean done must NOT trigger another continuation")
        XCTAssertTrue(state.streamingAnswer.contains("已确认屏幕内容"))
        XCTAssertTrue(state.streamingAnswer.contains("任务完成"))

        // Verify telemetry recorded `wire.done_ignored_after_observation`.
        let logContent = try String(contentsOf: logURL, encoding: .utf8)
        let ignoredEvents = logContent
            .split(separator: "\n")
            .compactMap { try? parseJSONObject(String($0)) }
            .filter { ($0["name"] as? String) == "wire.done_ignored_after_observation" }
        XCTAssertEqual(ignoredEvents.count, 2)
    }

    func testPromptContainsDateOnlyContextBilingualContactStrategyAndWireObservationRule() {
        let dateLine = ToolSchemas.dateContext()
        XCTAssertTrue(dateLine.hasPrefix("Current local date: "), "Unexpected dateContext: \(dateLine)")
        XCTAssertFalse(dateLine.contains("Tomorrow"), "dateContext must omit Tomorrow for compact prompt cache prefix")
        // Verify no HH:mm clock time inside the date value (only the single colon after "Current local date")
        let afterPrefix = String(dateLine.dropFirst("Current local date: ".count))
        XCTAssertFalse(afterPrefix.contains(":"), "dateContext must omit HH:mm to stay byte-identical all day: \(dateLine)")

        let wireSpec = SkydiveWire.wireSystemPromptSection()
        XCTAssertFalse(wireSpec.contains("inspect_ui"))
        // Poison / redundant bait tools are intentionally hidden from prompt verbs (parser still supports them)
        XCTAssertFalse(wireSpec.contains("see_screen"))
        XCTAssertFalse(wireSpec.contains("zoom"))
        XCTAssertFalse(wireSpec.contains("list_windows"))
        XCTAssertFalse(wireSpec.contains("show_card"))
        XCTAssertFalse(wireSpec.contains("clear_cards"))
        XCTAssertFalse(wireSpec.contains("highlight"))
        XCTAssertFalse(wireSpec.contains("clear_highlights"))
        XCTAssertFalse(wireSpec.contains("write_clipboard"))

        // Two-state turn contract, unified pixel coords, cursor speed preset, decoupled click, zero track=face
        XCTAssertTrue(wireSpec.contains("TURN CONTRACT:"))
        XCTAssertTrue(wireSpec.contains("Action turn: emit ONLY cmd(s) & STOP"))
        XCTAssertTrue(wireSpec.contains("Final turn: ONLY once finished (0 actions left)"))
        XCTAssertTrue(wireSpec.contains("ALL coords = 1280x720 pixels x y"))
        XCTAssertTrue(wireSpec.contains("Cursor speed preset:"))
        XCTAssertTrue(wireSpec.contains("move X,Y [SPEED]"))
        XCTAssertTrue(wireSpec.contains("click [left|right|middle]"))
        XCTAssertFalse(wireSpec.contains("track=face"), "track=face must be completely removed from Wire prompt")
        XCTAssertTrue(wireSpec.contains("label 650,205 white style title2 emphasized id p1 : Alex 0"))
        XCTAssertTrue(wireSpec.contains("pen [color w group id canvas]"))
        XCTAssertTrue(wireSpec.contains("platter x1 y1 x2 y2"))
        XCTAssertTrue(wireSpec.contains("canvas open"))
        XCTAssertTrue(wireSpec.contains("canvas.list"))
        XCTAssertTrue(wireSpec.contains("NEVER follow `open_app` with `wait`"))
        XCTAssertTrue(wireSpec.contains("dy>0 down, dy<0 up"))

        let prompt = ToolSchemas.systemPrompt()
        XCTAssertLessThanOrEqual(prompt.count, 3050, "Original-Skydive-aligned system prompt must stay compact (<= 3050 chars), got \(prompt.count)")
        XCTAssertFalse(prompt.contains("track=face"), "track=face must never appear anywhere in System Prompt")
        XCTAssertTrue(prompt.contains("NEVER alter user filters"), "Missing anti-meddling rule for read-only queries")
        XCTAssertTrue(prompt.contains("Pinyin"), "Missing generic bilingual Pinyin contact search rule")
        XCTAssertTrue(prompt.contains("dropdown/recent chats"), "Missing surname/partial Pinyin fallback guidance")
        XCTAssertTrue(prompt.contains("`- ` per item"), "Missing markdown bullet formatting rule")
        XCTAssertFalse(prompt.contains("Ethan Zhao"), "Hardcoded colleague names must not appear in system prompt")
        XCTAssertFalse(prompt.contains("牛铮"), "Hardcoded colleague names must not appear in system prompt")
        XCTAssertFalse(prompt.contains("12月23日"), "Hardcoded meeting examples must not appear in system prompt")
    }

    func testWireMultilineSayPreservesNewlinesAndMarkdownBullets() {
        var parser = SkydiveWireStreamParser()
        let line = #"say "本周三（12月23日）会议：\n- **11:00–11:25** bi-day voice agent dev sync\n- **14:05–15:00** AI Productivity Series - MAI""# + "\ndone\n"
        let cmds = parser.feed(line) + parser.finish()
        XCTAssertEqual(cmds.count, 2)

        guard case .say(let body) = cmds[0] else {
            return XCTFail("Expected .say command, got \(cmds[0])")
        }
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        XCTAssertEqual(lines.count, 3, "Multiline say must preserve internal \\n line breaks, got: \(body)")
        XCTAssertEqual(lines[0], "本周三（12月23日）会议：")
        XCTAssertEqual(lines[1], "- **11:00–11:25** bi-day voice agent dev sync")
        XCTAssertEqual(lines[2], "- **14:05–15:00** AI Productivity Series - MAI")

        // Unquoted say fallback also unescapes literal \n so bullet lists stay multiline
        var unquotedParser = SkydiveWireStreamParser()
        let unquotedCmds = unquotedParser.feed(#"say 待办：\n- 第一项\n- 第二项"# + "\n") + unquotedParser.finish()
        guard case .say(let unquotedBody) = unquotedCmds.first else {
            return XCTFail("Expected unquoted .say command")
        }
        XCTAssertEqual(unquotedBody, "待办：\n- 第一项\n- 第二项")
    }

    @MainActor
    func testTwoTierCaptureDefault1024AndEscalationOnSeeScreenAndClickNoEffect() async throws {
        let requestedWidths = ThreadSafeBox<[Int]>([])
        let shouldScreenChange = ThreadSafeBox<Bool>(true)
        let cfg = EnvConfig(values: ["SKYDIVE_COMMAND_PROTOCOL": "wire"])
        let transport = RecordingMockTransport()

        let session = AgentSession(
            state: AppState(),
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameWithWidthHook: { _, maxW in
                requestedWidths.withLock { $0.append(maxW) }
                let imgH = Int((Double(maxW) * 900.0 / 1600.0).rounded())
                return try? self.makeCapturedFrame(
                    width: maxW,
                    height: imgH,
                    screenWidth: 1600,
                    screenHeight: 900,
                    r: 230,
                    g: 230,
                    b: 230
                )
            },
            audioStartHook: {},
            dockCheckHook: { _ in false },
            clickActionHook: { _, _, _, _ in },
            moveActionHook: { _ in },
            frontmostAppHook: { ("Safari", "com.apple.Safari", 1010) },
            activeWindowHook: { _ in CGRect(x: 0, y: 0, width: 1600, height: 900) },
            lumaChangedHook: { shouldScreenChange.withLock { $0 } }
        )

        // 1. Initial user turn captures at default 1280px standard mode.
        session.submitTextPrompt("帮我看一下页面")
        for _ in 0..<80 {
            if (await transport.userTexts).count >= 1 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let widthsAfterTurn1 = requestedWidths.withLock { $0 }
        XCTAssertEqual(widthsAfterTurn1, [1280], "Initial user turn must use default 1280px capture")

        // 2. Normal move + click with screen_changed=true uses default 1280px post-action capture.
        shouldScreenChange.withLock { $0 = true }
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 512,288\nclick\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<80 {
            if (await transport.userTexts).count >= 2 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(requestedWidths.withLock { $0 }, [1280, 1280], "Normal click post-action must stay at 1280px")

        // 3. `see_screen` explicitly escalates to 1600px high-detail capture.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("see_screen\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<80 {
            if (await transport.userTexts).count >= 3 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(requestedWidths.withLock { $0 }, [1280, 1280, 1600], "see_screen must escalate to 1600px")

        // 4. Click with no_effect (screen_changed=false) keeps fast 1280px single post-action capture (no redundant 1600px re-capture).
        shouldScreenChange.withLock { $0 = false }
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 512,288\nclick\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<80 {
            if (await transport.userTexts).count >= 4 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(requestedWidths.withLock { $0 }, [1280, 1280, 1600, 1280], "Click must stay at fast 1280px without redundant 1600px re-capture")
    }

    @MainActor
    func testZoomWireParsingROICoordinateRoundTripAndFullScreenRestore() async throws {
        // 1. Wire parsing for normalized, pixel, percentage, and key=value forms
        var parser = SkydiveWireStreamParser()
        let parsed = parser.feed(
            """
            zoom 0.25 0.25 0.5 0.5
            zoom 256 144 512 288
            zoom 25% 25% 50% 50%
            zoom x=0.1 y=0.2 w=0.4 h=0.3
            """
        ) + parser.finish()
        XCTAssertEqual(parsed.count, 4)

        let z0 = try XCTUnwrap(parsed[0].toolCall)
        XCTAssertEqual(z0.toolName, "zoom")
        XCTAssertEqual(z0.args["x"] as? Double, 0.25)
        XCTAssertEqual(z0.args["y"] as? Double, 0.25)
        XCTAssertEqual(z0.args["width"] as? Double, 0.5)
        XCTAssertEqual(z0.args["height"] as? Double, 0.5)

        let z1 = try XCTUnwrap(parsed[1].toolCall)
        XCTAssertEqual(z1.toolName, "zoom")
        XCTAssertEqual(z1.args["x"] as? Double, 256)
        XCTAssertEqual(z1.args["height"] as? Double, 288)

        let z2 = try XCTUnwrap(parsed[2].toolCall)
        XCTAssertEqual(z2.toolName, "zoom")
        XCTAssertEqual(z2.args["x"] as? String, "25%")

        let z3 = try XCTUnwrap(parsed[3].toolCall)
        XCTAssertEqual(z3.toolName, "zoom")
        XCTAssertEqual(z3.args["width"] as? Double, 0.4)
        XCTAssertEqual(z3.args["height"] as? Double, 0.3)

        // 2. End-to-end ROI zoom -> zoomed click -> screen coordinate round-trip -> full-screen restore
        let clickedPoints = ThreadSafeBox<[CGPoint]>([])
        let requestedWidths = ThreadSafeBox<[Int]>([])
        let transport = RecordingMockTransport()
        let cfg = EnvConfig(values: ["SKYDIVE_COMMAND_PROTOCOL": "wire"])

        let session = AgentSession(
            state: AppState(),
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameWithWidthHook: { _, maxW in
                requestedWidths.withLock { $0.append(maxW) }
                // Backing image matches 1600x900 screen geometry at requested width
                let imgH = Int((Double(maxW) * 900.0 / 1600.0).rounded())
                return try? self.makeCapturedFrame(
                    width: maxW,
                    height: imgH,
                    screenWidth: 1600,
                    screenHeight: 900,
                    r: 220,
                    g: 220,
                    b: 220
                )
            },
            audioStartHook: {},
            dockCheckHook: { _ in false },
            clickActionHook: { pt, _, _, _ in
                clickedPoints.withLock { $0.append(pt) }
            },
            moveActionHook: { _ in },
            frontmostAppHook: { ("Safari", "com.apple.Safari", 1011) },
            activeWindowHook: { _ in CGRect(x: 0, y: 0, width: 1600, height: 900) },
            lumaChangedHook: { true }
        )

        // Seed initial full-screen 1280px frame and wait until Turn 1 finishes sending
        session.submitTextPrompt("放大右上角并点中间")
        for _ in 0..<60 {
            let sentCount = (await transport.userTexts).count
            if session.lastCapturedGeometry != nil && sentCount >= 1 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let initialGeo = try XCTUnwrap(session.lastCapturedGeometry)
        XCTAssertEqual(initialGeo.originX, 0, accuracy: 0.5)
        XCTAssertEqual(initialGeo.screenWidth, 1600, accuracy: 0.5)

        // Zoom onto normalized rect (x=0.25, y=0.25, w=0.5, h=0.5) -> screen rect (400, 225, 800x450).
        // Also emit a premature `done` in the same response to verify the observation guard protects `zoom`.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("zoom 0.25 0.25 0.5 0.5\ndone \"提前结束\"\n"))
        session.dispatchEventForTesting(.responseDone)

        for _ in 0..<60 {
            if (await transport.userTexts).count >= 2 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let continuationsAfterZoom = await transport.userTexts
        XCTAssertEqual(continuationsAfterZoom.count, 2, "zoom + done must ignore premature done and dispatch continuation")
        XCTAssertTrue(
            continuationsAfterZoom[1].text.contains("[Zoomed ROI frame"),
            "Zoom continuation must include [Zoomed ROI frame ...] caption"
        )
        XCTAssertTrue(
            continuationsAfterZoom[1].text.contains("coordinates map directly onto this image"),
            "Zoom continuation must inform model that coordinates map directly onto the zoomed image"
        )
        XCTAssertEqual(session.wireIgnoredDoneAfterObservationCount, 1)

        let zoomedGeo = try XCTUnwrap(session.lastCapturedGeometry)
        XCTAssertEqual(zoomedGeo.originX, 400, accuracy: 2.0)
        XCTAssertEqual(zoomedGeo.originY, 225, accuracy: 2.0)
        XCTAssertEqual(zoomedGeo.screenWidth, 800, accuracy: 2.0)
        XCTAssertEqual(zoomedGeo.screenHeight, 450, accuracy: 2.0)

        // Move + click at (0.25, 0.25) of zoomed ROI -> exact screen (400 + 200, 225 + 112.5) = (600, 337.5)
        // (distinct from full-screen 0.25,0.25 = (400, 225)!).
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 0.25,0.25\nclick\n"))
        session.dispatchEventForTesting(.responseDone)

        for _ in 0..<60 {
            let hasClick = !(clickedPoints.withLock { $0 }).isEmpty
            let msgCount = (await transport.userTexts).count
            if hasClick && msgCount >= 3 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let clicks = clickedPoints.withLock { $0 }
        XCTAssertEqual(clicks.count, 1)
        XCTAssertEqual(clicks[0].x, 600, accuracy: 3.0, "Zoomed ROI click (0.25, 0.25) must map to screen x=600, not full-screen x=400")
        XCTAssertEqual(clicks[0].y, 337.5, accuracy: 3.0, "Zoomed ROI click (0.25, 0.25) must map to screen y=337.5, not full-screen y=225")

        // Post-click capture must restore full-screen geometry automatically.
        let restoredGeo = try XCTUnwrap(session.lastCapturedGeometry)
        XCTAssertEqual(restoredGeo.originX, 0, accuracy: 0.5)
        XCTAssertEqual(restoredGeo.originY, 0, accuracy: 0.5)
        XCTAssertEqual(restoredGeo.screenWidth, 1600, accuracy: 0.5)
        XCTAssertEqual(restoredGeo.screenHeight, 900, accuracy: 0.5)

        // Verify capture widths: Turn 1 (1280) -> zoom (1600) -> post-click (1280)
        XCTAssertEqual(requestedWidths.withLock { $0 }, [1280, 1600, 1280])
    }

    @MainActor
    func testWireConsecutiveZoomsResolveAgainstFullScreenGeometryWhileClicksUseZoomedROI() async throws {
        let transport = RecordingMockTransport()
        let clickedPoints = ThreadSafeBox<[CGPoint]>([])
        let cfg = EnvConfig(values: ["SKYDIVE_COMMAND_PROTOCOL": "wire"])

        let session = AgentSession(
            state: AppState(),
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameWithWidthHook: { _, maxW in
                let imgH = Int((Double(maxW) * 900.0 / 1600.0).rounded())
                return try? self.makeCapturedFrame(
                    width: maxW,
                    height: imgH,
                    screenWidth: 1600,
                    screenHeight: 900,
                    r: 220,
                    g: 220,
                    b: 220
                )
            },
            audioStartHook: {},
            dockCheckHook: { _ in false },
            clickActionHook: { pt, _, _, _ in
                clickedPoints.withLock { $0.append(pt) }
            },
            moveActionHook: { _ in },
            frontmostAppHook: { ("Safari", "com.apple.Safari", 1011) },
            activeWindowHook: { _ in CGRect(x: 0, y: 0, width: 1600, height: 900) },
            lumaChangedHook: { true }
        )

        // Seed initial full-screen 1600x900 frame
        session.submitTextPrompt("先放大右下角再放大左上角")
        for _ in 0..<60 {
            if session.lastFullScreenGeometry != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let fullGeo = try XCTUnwrap(session.lastFullScreenGeometry)
        XCTAssertEqual(fullGeo.originX, 0, accuracy: 0.5)
        XCTAssertEqual(fullGeo.screenWidth, 1600, accuracy: 0.5)

        // First zoom: bottom-right quadrant (0.5, 0.5, 0.5, 0.5) -> screen rect (800, 450, 800x450)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("zoom 0.5 0.5 0.5 0.5\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 2 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let zoom1Geo = try XCTUnwrap(session.lastCapturedGeometry)
        XCTAssertEqual(zoom1Geo.originX, 800, accuracy: 2.0)
        XCTAssertEqual(zoom1Geo.originY, 450, accuracy: 2.0)
        XCTAssertEqual(zoom1Geo.screenWidth, 800, accuracy: 2.0)
        XCTAssertEqual(zoom1Geo.screenHeight, 450, accuracy: 2.0)
        // Full-screen geometry must remain unpolluted by the ROI crop
        let fullAfterZoom1 = try XCTUnwrap(session.lastFullScreenGeometry)
        XCTAssertEqual(fullAfterZoom1.originX, 0, accuracy: 0.5)
        XCTAssertEqual(fullAfterZoom1.screenWidth, 1600, accuracy: 0.5)

        // Second zoom immediately after first zoom: top-left quadrant (0.0, 0.0, 0.5, 0.5) -> MUST resolve
        // against full-screen (0, 0, 1600x900) -> (0, 0, 800x450), NOT nested inside (800, 450, 800x450)!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("zoom 0.0 0.0 0.5 0.5\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 3 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let zoom2Geo = try XCTUnwrap(session.lastCapturedGeometry)
        XCTAssertEqual(zoom2Geo.originX, 0, accuracy: 2.0)
        XCTAssertEqual(zoom2Geo.originY, 0, accuracy: 2.0)
        XCTAssertEqual(zoom2Geo.screenWidth, 800, accuracy: 2.0)
        XCTAssertEqual(zoom2Geo.screenHeight, 450, accuracy: 2.0)

        // Move + click at center (0.5, 0.5) of second zoomed ROI -> screen (400, 225)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 0.5,0.5\nclick\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if !(clickedPoints.withLock { $0 }).isEmpty { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let clicks = clickedPoints.withLock { $0 }
        XCTAssertEqual(clicks.count, 1)
        XCTAssertEqual(clicks[0].x, 400, accuracy: 3.0)
        XCTAssertEqual(clicks[0].y, 225, accuracy: 3.0)
    }

    @MainActor
    func testWireObservationGuardIncludesWaitReadMemoryAndTaskList() async throws {
        // Unified physical rule: ONLY pure desktop overlays (and same-turn `text` + `press return` batch) may finish in 1 turn.
        let expectedOverlays: Set<String> = [
            "draw_shape", "eraser", "platter", "move_shapes", "scale_shapes",
            "copy_shapes", "paste_shapes", "undo_shape",
            "clear", "clear_shapes", "clear_labels", "clear_annotations",
            "clear_highlights", "clear_cards",
            "highlight", "label", "style_answer", "show_card", "canvas"
        ]
        XCTAssertEqual(AgentSession.wireOverlayOnlyTools, expectedOverlays)
        XCTAssertEqual(
            AgentSession.wireObservationTools,
            AgentSession.supportedToolNames.subtracting(expectedOverlays)
        )
        for overlay in expectedOverlays {
            XCTAssertFalse(
                AgentSession.wireToolRequiresPostActionObservation(toolName: overlay, argumentsJSON: "{}"),
                "Pure overlay tool '\(overlay)' must be allowed to finish in 1 turn"
            )
        }
        XCTAssertTrue(
            AgentSession.wireToolRequiresPostActionObservation(toolName: "text", argumentsJSON: #"{"text":"Zheng Niu"}"#),
            "Standalone `text` must require post-action observation so search dropdowns are inspected"
        )
        for nonOverlay in AgentSession.wireObservationTools {
            XCTAssertTrue(
                AgentSession.wireToolRequiresPostActionObservation(toolName: nonOverlay, argumentsJSON: "{}"),
                "Desktop/read tool '\(nonOverlay)' must require post-action observation"
            )
        }

        let freshFrame = try makeCapturedFrame(width: 640, height: 400, r: 230, g: 240, b: 250, thumbByte: 160)
        let transport = RecordingMockTransport()
        let cfg = EnvConfig(values: ["SKYDIVE_COMMAND_PROTOCOL": "wire"])
        let state = AppState()

        let session = AgentSession(
            state: state,
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameHook: { _ in freshFrame },
            audioStartHook: {},
            frontmostAppHook: { ("Finder", "com.apple.finder", 100) }
        )

        // 1. wait + premature done
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("wait 0.02\ndone \"过早结束wait\"\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 1 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let afterWait = await transport.userTexts
        XCTAssertEqual(afterWait.count, 1, "wait + done must ignore premature done and dispatch continuation")
        XCTAssertTrue(afterWait[0].text.contains("wait"))

        // 2. read_memory + premature done
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("read_memory\ndone \"过早结束memory\"\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 2 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let afterMemory = await transport.userTexts
        XCTAssertEqual(afterMemory.count, 2, "read_memory + done must ignore premature done and dispatch continuation")
        XCTAssertTrue(afterMemory[1].text.contains("read_memory"))

        // 3. list_windows + premature done
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("list_windows\ndone \"过早结束windows\"\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 3 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let afterWindows = await transport.userTexts
        XCTAssertEqual(afterWindows.count, 3, "list_windows + done must ignore premature done and dispatch continuation")
        XCTAssertTrue(afterWindows[2].text.contains("list_windows"))
        XCTAssertEqual(session.wireIgnoredDoneAfterObservationCount, 3)
    }

    func testWireParserCoversAll32ExecutorToolsAndNewVerbs() throws {
        XCTAssertEqual(AgentSession.supportedToolNames.count, 39)
        XCTAssertEqual(
            SkydiveWire.supportedToolNames,
            AgentSession.supportedToolNames,
            "SkydiveWire.supportedToolNames must stay 100% aligned with AgentSession.supportedToolNames"
        )

        let sampleWireLines: [String: String] = [
            "see_screen": "see_screen",
            "recall_screen": "recall_screen last 10m Teams",
            "zoom": "zoom 0.25 0.25 0.5 0.5",
            "click": "click right",
            "move": "move 0.4,0.3 600",
            "text": "text \"hello world\"",
            "press_keys": "hotkey cmd+k",
            "scroll": "scroll dy=400 dx=0",
            "hold": "hold shift",
            "release": "release",
            "read_clipboard": "read_clipboard",
            "write_clipboard": "write_clipboard \"复制到剪贴板的中文内容\"",
            "open_app": "open_app \"Safari\"",
            "open_url": "open_url \"https://example.com\"",
            "list_windows": "list_windows \"Safari\"",
            "focus_window": "focus_window \"Safari\" title=\"Calendar\" index=0",
            "wait": "wait 250",
            "show_card": "show_card title=\"标题\" body=\"内容\"",
            "clear_cards": "clear_cards",
            "style_answer": "style_answer color=red size=36 bold=true",
            "label": "label 650,205 white style title2 emphasized id ethan : Ethan Zhao",
            "clear_labels": "clear_labels ethan",
            "highlight": "highlight 0.5 0.5 0.2 0.1 caption=\"关注\"",
            "clear_highlights": "clear_highlights",
            "clear_annotations": "clear_annotations",
            "clear": "clear all",
            "draw_shape": "pen pink 4 group flower 400,300 450,260 520,300",
            "eraser": "eraser 24 410,295 480,285",
            "platter": "platter 100 100 420 260 tint blue radius 20 id card1",
            "move_shapes": "move_shapes 200 -80 group=flower",
            "scale_shapes": "scale_shapes 1.6 dx=0.1 dy=-0.05 group=flower",
            "copy_shapes": "copy_shapes flower",
            "paste_shapes": "paste_shapes 800 360",
            "undo_shape": "undo_shape",
            "clear_shapes": "clear_shapes",
            "canvas": "canvas open id sketch title \"Notes\" 100 100 500 380",
            "canvas_list": "canvas.list",
            "read_memory": "read_memory notes.md",
            "patch_memory": "patch_memory file=notes.md content=\"记住这条\" mode=append"
        ]
        XCTAssertEqual(Set(sampleWireLines.keys), AgentSession.supportedToolNames)

        let wirePrompt = SkydiveWire.wireSystemPromptSection()
        XCTAssertTrue(wirePrompt.contains("Batch deterministic cmds"), "Wire prompt must include multi-command batching guidance")
        // `hover` is completely removed from parser, tool registry, and prompt (unified onto `move`).
        XCTAssertFalse(SkydiveWire.supportedToolNames.contains("hover"), "`hover` must be completely removed from SkydiveWire.supportedToolNames")
        XCTAssertFalse(AgentSession.supportedToolNames.contains("hover"), "`hover` must be completely removed from AgentSession.supportedToolNames")
        XCTAssertFalse(wirePrompt.lowercased().contains("hover"), "Wire prompt must not mention removed `hover` command")
        XCTAssertFalse(ToolSchemas.systemPrompt().lowercased().contains("hover"), "System prompt must not mention removed `hover` command")
        XCTAssertFalse(
            SkydiveWireStreamParser.parseLine("hover 0.4 0.3")?.isExecutableTool ?? false,
            "`hover` must no longer parse as an executable Wire tool"
        )
        // Decoupled `move X,Y [SPEED]` & `click [left|right|middle]` & `hold <target>` grammar:
        XCTAssertTrue(wirePrompt.contains("move X,Y [SPEED]"))
        XCTAssertTrue(wirePrompt.contains("click [left|right|middle]"))
        XCTAssertTrue(wirePrompt.contains("| release (drag: move X1,Y1 -> hold left -> move X2,Y2 [SPEED] -> release)"))
        XCTAssertFalse(wirePrompt.contains("release [target]"), "Prompt must document `release` strictly with no arguments")
        XCTAssertFalse(wirePrompt.contains("drag x1"), "Standalone `drag x1 y1 x2 y2` verb must not appear in prompt")
        XCTAssertFalse(SkydiveWire.supportedToolNames.contains("drag"), "`drag` must be removed from SkydiveWire.supportedToolNames")
        XCTAssertFalse(AgentSession.supportedToolNames.contains("drag"), "`drag` must be removed from AgentSession.supportedToolNames")
        XCTAssertFalse(
            SkydiveWireStreamParser.parseLine("drag 100 200 400 500")?.isExecutableTool ?? false,
            "`drag` must no longer parse as an executable Wire tool"
        )
        // `type`, `type_submit`, and `type_text` are completely removed; unified onto `text <literal>`.
        XCTAssertFalse(SkydiveWire.supportedToolNames.contains("type_text"))
        XCTAssertFalse(AgentSession.supportedToolNames.contains("type_text"))
        XCTAssertTrue(wirePrompt.contains("text <literal> (submit: `press return`)"))
        XCTAssertFalse(wirePrompt.contains("type_submit"), "Prompt must not mention removed `type_submit`")
        XCTAssertFalse(wirePrompt.contains("type \"t\""), "Prompt must not mention removed `type` verb")
        XCTAssertFalse(wirePrompt.contains("pastes Unicode"), "Prompt must not mention clipboard paste for text entry")
        for removedTypeLine in ["type \"hello\"", "type_submit \"hello\"", "type_text \"hello\""] {
            XCTAssertFalse(
                SkydiveWireStreamParser.parseLine(removedTypeLine)?.isExecutableTool ?? false,
                "Removed verb '\(removedTypeLine)' must no longer parse as an executable Wire tool"
            )
        }
        // Unquoted literal & consecutive internal spaces & paired quotes all parse cleanly through `text`
        XCTAssertEqual(SkydiveWireStreamParser.parseLine("text 你好")?.toolCall?.args["text"] as? String, "你好")
        XCTAssertEqual(SkydiveWireStreamParser.parseLine("text hello  world")?.toolCall?.args["text"] as? String, "hello  world")
        XCTAssertEqual(SkydiveWireStreamParser.parseLine("text \"hello world\"")?.toolCall?.args["text"] as? String, "hello world")
        for forbidden in ["double_click", "right_click", "middle_click", "triple", "button", "count", "mod="] {
            XCTAssertFalse(wirePrompt.lowercased().contains(forbidden), "Wire prompt must not contain '\(forbidden)'")
        }
        XCTAssertNil(
            wirePrompt.range(of: #"\bmod\b"#, options: [.regularExpression, .caseInsensitive]),
            "Wire prompt must not contain standalone `mod` token"
        )
        for legacyClick in ["double_click 320 240", "right_click 0.7 0.3", "middle_click 100 200"] {
            XCTAssertFalse(
                SkydiveWireStreamParser.parseLine(legacyClick)?.isExecutableTool ?? false,
                "Legacy verb '\(legacyClick)' must no longer parse as an executable Wire tool"
            )
        }
        // Decoupled `click` accepts only optional left|right|middle; coordinates or unsupported tokens produce clear error
        XCTAssertEqual(SkydiveWireStreamParser.parseLine("click")?.toolCall?.args["button"] as? String, "left")
        XCTAssertEqual(SkydiveWireStreamParser.parseLine("click left")?.toolCall?.args["button"] as? String, "left")
        XCTAssertEqual(SkydiveWireStreamParser.parseLine("click right")?.toolCall?.args["button"] as? String, "right")
        XCTAssertEqual(SkydiveWireStreamParser.parseLine("click middle")?.toolCall?.args["button"] as? String, "middle")
        for invalidClick in ["click 100 200", "click 100,200", "click 100 200 right", "click double", "click +10 -5"] {
            let err = SkydiveWireStreamParser.parseLine(invalidClick)?.toolCall?.args["error"] as? String
            XCTAssertNotNil(err, "Invalid click '\(invalidClick)' must carry explicit error for [WIRE_RESULTS]")
            XCTAssertTrue(err?.contains("no coordinates") == true, "Error for '\(invalidClick)' must guide model to use move first: \(err ?? "")")
        }
        for (expectedTool, wireLine) in sampleWireLines {
            let parsed = SkydiveWireStreamParser.parseLine(wireLine)
            guard case .tool(_, _, let parsedTool, let argsJSON) = parsed else {
                XCTFail("Failed to parse Wire line '\(wireLine)' for tool '\(expectedTool)', got: \(String(describing: parsed))")
                continue
            }
            XCTAssertEqual(parsedTool, expectedTool, "Wire line '\(wireLine)' mapped to wrong tool")
            XCTAssertNotNil(try? parseJSONObject(argsJSON), "Invalid JSON args for '\(wireLine)'")

            // Verify every golden verb is explicitly documented in the lean Wire prompt
            // (legacy/poison verbs stay parser-compatible but hidden from prompt).
            if ["recall_screen", "move", "hold", "release", "read_clipboard", "focus_window",
                "style_answer", "label", "clear", "eraser", "platter", "move_shapes", "scale_shapes",
                "copy_shapes", "paste_shapes", "undo_shape", "canvas", "read_memory", "patch_memory"].contains(expectedTool) {
                XCTAssertTrue(wirePrompt.contains(expectedTool), "Wire system prompt missing documentation for '\(expectedTool)'")
            }
        }

        // Verify `move` parses directly to `"move"` tool with coordinates.
        if case .tool(_, let verb, let name, let argsJSON) = SkydiveWireStreamParser.parseLine("move 0.45 0.55") {
            XCTAssertEqual(verb, "move")
            XCTAssertEqual(name, "move")
            let args = try parseJSONObject(argsJSON)
            XCTAssertEqual(args["x"] as? Double, 0.45)
            XCTAssertEqual(args["y"] as? Double, 0.55)
        } else {
            XCTFail("move 0.45 0.55 failed to parse")
        }

        // Verify detailed parsing of the newly added Wire verbs including smooth polyline.
        if case .tool(_, _, let name, let argsJSON) = SkydiveWireStreamParser.parseLine(
            "draw_shape polyline points=\"0.3,0.6;0.5,0.3;0.7,0.6\" closed=true smooth=true color=pink fill_opacity=0.25 label=\"花瓣\""
        ) {
            XCTAssertEqual(name, "draw_shape")
            let args = try parseJSONObject(argsJSON)
            XCTAssertEqual(args["shape"] as? String, "polyline")
            XCTAssertEqual(args["points"] as? String, "0.3,0.6;0.5,0.3;0.7,0.6")
            XCTAssertEqual(args["closed"] as? Bool, true)
            XCTAssertEqual(args["smooth"] as? Bool, true)
            XCTAssertEqual(args["color"] as? String, "pink")
            XCTAssertEqual(args["label"] as? String, "花瓣")
        } else {
            XCTFail("draw_shape polyline failed to parse")
        }

        if case .tool(_, _, let name, let argsJSON) = SkydiveWireStreamParser.parseLine(
            "patch_memory patch=\"*** Begin Patch\\n*** Add File: notes.md\\n+hello\\n*** End Patch\""
        ) {
            XCTAssertEqual(name, "patch_memory")
            let args = try parseJSONObject(argsJSON)
            let patch = try XCTUnwrap(args["patch"] as? String)
            XCTAssertTrue(patch.contains("*** Begin Patch\n*** Add File: notes.md"))
        } else {
            XCTFail("patch_memory unified patch failed to parse")
        }
    }

    @MainActor
    func testWireDrawShapeExecutesEndToEndIntoAppState() async throws {
        let freshFrame = try makeCapturedFrame(width: 1024, height: 640, screenWidth: 1440, screenHeight: 900)
        let transport = RecordingMockTransport()
        let cfg = EnvConfig(values: ["SKYDIVE_COMMAND_PROTOCOL": "wire"])
        let state = AppState()

        let session = AgentSession(
            state: state,
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameHook: { _ in freshFrame },
            audioStartHook: {},
            frontmostAppHook: { ("Finder", "com.apple.finder", 100) }
        )

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("""
        draw_shape circle 0.5 0.5 40 color=yellow fill_opacity=0.35 label="花蕊"
        draw_shape polyline points="0.45,0.45;0.5,0.32;0.55,0.45" closed=true color=pink fill_opacity=0.25 label="花瓣"
        say "已在屏幕中央画了一朵花"
        done
        """))
        session.dispatchEventForTesting(.responseDone)

        for _ in 0..<60 {
            if state.drawnShapes.count == 2 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        XCTAssertEqual(state.drawnShapes.count, 2)
        XCTAssertEqual(state.drawnShapes[0].kind, .circle)
        XCTAssertEqual(state.drawnShapes[0].label, "花蕊")
        XCTAssertEqual(state.drawnShapes[1].kind, .polyline)
        XCTAssertEqual(state.drawnShapes[1].points?.count, 3)
        XCTAssertEqual(state.drawnShapes[1].closed, true)
        XCTAssertEqual(state.drawnShapes[1].smooth, true)
    }

    @MainActor
    func testWireNewGeneralCommandsMoveClipboardUndoShapeListAndFocusWindows() async throws {
        // 1. Verify smooth vs straight polyline path geometry
        let pts = [CGPoint(x: 10, y: 100), CGPoint(x: 50, y: 20), CGPoint(x: 90, y: 100)]
        var smoothHasQuad = false
        InkPathBuilder.polylinePath(points: pts, closed: false, smooth: true).forEach { elem in
            if case .quadCurve = elem { smoothHasQuad = true }
        }
        XCTAssertTrue(smoothHasQuad, "Smooth polyline with >=3 points must emit quadratic Bézier curves")

        var straightHasQuad = false
        InkPathBuilder.polylinePath(points: pts, closed: true, smooth: false).forEach { elem in
            if case .quadCurve = elem { straightHasQuad = true }
        }
        XCTAssertFalse(straightHasQuad, "Non-smooth polyline must use straight line segments")

        // 2. End-to-end execution of move, write/read_clipboard, undo_shape, list_windows, focus_window
        let freshFrame = try makeCapturedFrame(width: 1000, height: 600, screenWidth: 1000, screenHeight: 600)
        let transport = RecordingMockTransport()
        let cfg = EnvConfig(values: [:])
        let state = AppState()

        let movedPoints = ThreadSafeBox<[CGPoint]>([])
        let clipboardStore = ThreadSafeBox<String>("初始剪贴板")
        let focusedArgs = ThreadSafeBox<[(String, String?, Int?)]>([])
        let clickedAfterFocus = ThreadSafeBox<[CGPoint]>([])

        let mockWindows = [
            WindowEntry(appName: "Safari", pid: 201, title: "Docs - GitHub", frame: CGRect(x: 0, y: 25, width: 1000, height: 575), isFrontmost: true),
            WindowEntry(appName: "Microsoft Teams", pid: 302, title: "Calendar", frame: CGRect(x: 40, y: 40, width: 900, height: 540), isFrontmost: false)
        ]

        let session = AgentSession(
            state: state,
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameHook: { _ in freshFrame },
            audioStartHook: {},
            dockCheckHook: { _ in false },
            clickActionHook: { pt, _, _, _ in
                clickedAfterFocus.withLock { $0.append(pt) }
            },
            moveActionHook: { pt in
                movedPoints.withLock { $0.append(pt) }
            },
            readClipboardHook: {
                clipboardStore.withLock { $0 }
            },
            writeClipboardHook: { newText in
                clipboardStore.withLock { $0 = newText }
            },
            focusWindowHook: { app, title, idx in
                focusedArgs.withLock { $0.append((app, title, idx)) }
                return .success((app: app, title: title ?? "Calendar", pid: 302))
            },
            frontmostAppHook: { ("Safari", "com.apple.Safari", 201) },
            listWindowsHook: { mockWindows },
            lumaChangedHook: { true }
        )

        // Batch: draw 2 shapes + undo_shape -> 1 shape left; move 0.5 0.5; write_clipboard + read_clipboard; list_windows
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("""
        draw_shape circle 0.5 0.5 40 color=cyan label="A"
        draw_shape polyline points="0.2,0.5;0.5,0.2;0.8,0.5" smooth=true color=pink label="B"
        undo_shape
        move 0.5 0.5
        write_clipboard "跨应用中文长文本"
        read_clipboard
        list_windows
        """))
        session.dispatchEventForTesting(.responseDone)

        for _ in 0..<60 {
            if (await transport.userTexts).count >= 1 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        XCTAssertEqual(state.drawnShapes.count, 1, "undo_shape must pop the second drawn shape")
        XCTAssertEqual(state.drawnShapes[0].label, "A")
        let moves = movedPoints.withLock { $0 }
        XCTAssertEqual(moves.count, 1)
        XCTAssertEqual(moves[0].x, 500, accuracy: 2.0)
        XCTAssertEqual(moves[0].y, 300, accuracy: 2.0)

        let cont1 = (await transport.userTexts)[0].text
        XCTAssertTrue(cont1.contains("跨应用中文长文本"), "read_clipboard continuation must return written clipboard text")
        XCTAssertTrue(cont1.contains("Docs - GitHub"), "list_windows continuation must list visible windows")
        XCTAssertTrue(cont1.contains("Microsoft Teams"))

        // Verify focus_window raises window AND drops stale coordinate move/click batched right after it.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("""
        focus_window "Microsoft Teams" title="Calendar" index=0
        move 0.5,0.5
        click
        """))
        session.dispatchEventForTesting(.responseDone)

        for _ in 0..<60 {
            if (await transport.userTexts).count >= 2 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let focusCalls = focusedArgs.withLock { $0 }
        XCTAssertEqual(focusCalls.count, 1)
        XCTAssertEqual(focusCalls[0].0, "Microsoft Teams")
        XCTAssertEqual(focusCalls[0].1, "Calendar")
        XCTAssertEqual(focusCalls[0].2, 0)
        XCTAssertTrue(clickedAfterFocus.withLock { $0 }.isEmpty, "Stale coordinate click batched after focus_window must be dropped")
        let cont2 = (await transport.userTexts)[1].text
        XCTAssertTrue(cont2.contains("dropped stale coordinate command batched after focus_window"))
    }

    @MainActor
    func testWireBatchScreenshotSelectionCapPopoverExcerptAndMultiImageContinuation() async throws {
        // 1. Prompt contains batch read-only inspection guidance
        let wirePrompt = SkydiveWire.wireSystemPromptSection()
        XCTAssertTrue(wirePrompt.contains("Batch deterministic cmds"))
        XCTAssertTrue(wirePrompt.contains("read-only clicks"))

        // 2. Unit-test selectBatchScreenshots: filtering unchanged intermediates, always keeping final, and capping at 5
        let captured8: [AgentSession.WireBatchScreenshot] = (1...8).map { i in
            AgentSession.WireBatchScreenshot(
                stepIndex: i,
                rawLine: "click 0.\(i) 0.5",
                toolName: "click",
                jpegData: Data("frame-\(i)".utf8),
                screenChanged: i != 2 // step 2 unchanged -> excluded
            )
        }
        let selected = AgentSession.selectBatchScreenshots(captured8, maxCount: 5)
        XCTAssertEqual(selected.count, 5, "Batch screenshots must be capped at maxCount=5")
        XCTAssertEqual(selected.first?.jpegData, Data("frame-1".utf8), "First changed screenshot must be preserved")
        XCTAssertEqual(selected.last?.jpegData, Data("frame-8".utf8), "Final screenshot must always be preserved")
        XCTAssertTrue(selected.first?.caption?.contains("[Step 1 screenshot after: click 0.1 0.5]") == true)
        XCTAssertTrue(selected.last?.caption?.contains("[Step 8 screenshot after: click 0.8 0.5]") == true)
        XCTAssertFalse(selected.contains(where: { $0.jpegData == Data("frame-2".utf8) }), "Unchanged intermediate step must be omitted")

        // Unchanged final frame is still kept so model always sees final screen state
        let unchangedFinal = [
            AgentSession.WireBatchScreenshot(stepIndex: 1, rawLine: "click 0.2 0.3", toolName: "click", jpegData: Data("f1".utf8), screenChanged: true),
            AgentSession.WireBatchScreenshot(stepIndex: 2, rawLine: "click 0.4 0.3", toolName: "click", jpegData: Data("f2".utf8), screenChanged: false)
        ]
        let keptFinal = AgentSession.selectBatchScreenshots(unchangedFinal, maxCount: 5)
        XCTAssertEqual(keptFinal.count, 2)
        XCTAssertEqual(keptFinal.last?.jpegData, Data("f2".utf8))

        // Single-frame batch without custom caption preserves nil caption for backward compatibility
        let single = AgentSession.selectBatchScreenshots([
            AgentSession.WireBatchScreenshot(stepIndex: 1, rawLine: "click 0.5 0.5", toolName: "click", jpegData: Data("only".utf8), screenChanged: true)
        ])
        XCTAssertEqual(single.count, 1)
        XCTAssertNil(single[0].caption)

        // 3. End-to-end 3-click inspection batch: step 1 changed, step 2 unchanged, step 3 changed -> 2 images + popover_text
        let frameIdx = ThreadSafeBox<Int>(0)
        let lumaIdx = ThreadSafeBox<Int>(0)
        let lumaSequence = [true, false, true]
        let colors: [(UInt8, UInt8, UInt8)] = [(210, 220, 230), (190, 200, 210), (170, 180, 190), (150, 160, 170)]
        let transport = RecordingMockTransport()
        let cfg = EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "false"])
        let state = AppState()

        let session = AgentSession(
            state: state,
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameHook: { _ in
                let i = frameIdx.withLock { v -> Int in
                    let cur = v
                    v += 1
                    return cur
                }
                let c = colors[min(i, colors.count - 1)]
                return try? self.makeCapturedFrame(
                    width: 1000,
                    height: 600,
                    screenWidth: 1000,
                    screenHeight: 600,
                    r: c.0,
                    g: c.1,
                    b: c.2,
                    thumbByte: UInt8(100 + i * 20)
                )
            },
            audioStartHook: {},
            dockCheckHook: { _ in false },
            clickActionHook: { _, _, _, _ in },
            moveActionHook: { _ in },
            frontmostAppHook: { ("Microsoft Teams", "com.microsoft.teams2", 404) },
            lumaChangedHook: {
                let idx = lumaIdx.withLock { v -> Int in
                    let cur = v
                    v += 1
                    return cur
                }
                return idx < lumaSequence.count ? lumaSequence[idx] : true
            }
        )

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("""
        move 0.25,0.40
        click
        move 0.50,0.40
        click
        move 0.75,0.40
        click
        """))
        session.dispatchEventForTesting(.responseDone)

        for _ in 0..<80 {
            if (await transport.userTexts).count >= 1 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let recorded = await transport.userTexts
        let cont = try XCTUnwrap(recorded.first)
        XCTAssertEqual(cont.attachedImages.count, 2, "Must attach step 2 and step 6 changed screenshots while dropping unchanged step 4")
        XCTAssertTrue(cont.attachedImages[0].caption?.contains("[Step 2 screenshot after: click]") == true)
        XCTAssertTrue(cont.attachedImages[1].caption?.contains("[Step 6 screenshot after: click]") == true)
        XCTAssertTrue(cont.text.contains("2 step screenshots are attached in chronological order"))
    }

    func testScreenHistoryArchiveIndexingQueriesUniformSamplingAndPruneMarkers() throws {
        // 1. Verify all recall_screen Wire syntax variants
        func parseRecall(_ line: String) throws -> [String: Any] {
            guard case .tool(_, _, let name, let argsJSON) = SkydiveWireStreamParser.parseLine(line) else {
                XCTFail("Failed to parse: \(line)")
                return [:]
            }
            XCTAssertEqual(name, "recall_screen")
            return try parseJSONObject(argsJSON)
        }

        let listAll = try parseRecall("recall_screen list")
        XCTAssertEqual(listAll["mode"] as? String, "list")
        XCTAssertNil(listAll["filter"])

        let listFiltered = try parseRecall("recall_screen list Microsoft Teams")
        XCTAssertEqual(listFiltered["mode"] as? String, "list")
        XCTAssertEqual(listFiltered["filter"] as? String, "Microsoft Teams")

        let explicitFrames = try parseRecall("recall_screen #3 #4 #5")
        XCTAssertEqual(explicitFrames["mode"] as? String, "frames")
        XCTAssertEqual((explicitFrames["seqs"] as? [NSNumber])?.map(\.intValue), [3, 4, 5])

        let rangeFrames = try parseRecall("recall_screen 2-5")
        XCTAssertEqual(rangeFrames["mode"] as? String, "frames")
        XCTAssertEqual((rangeFrames["seqs"] as? [NSNumber])?.map(\.intValue), [2, 3, 4, 5])

        let lastWindow = try parseRecall("recall_screen last 10m Teams")
        XCTAssertEqual(lastWindow["mode"] as? String, "last")
        XCTAssertEqual((lastWindow["seconds"] as? NSNumber)?.doubleValue, 600)
        XCTAssertEqual(lastWindow["filter"] as? String, "Teams")

        let lastSeconds = try parseRecall("recall_screen last 90s")
        XCTAssertEqual(lastSeconds["mode"] as? String, "last")
        XCTAssertEqual((lastSeconds["seconds"] as? NSNumber)?.doubleValue, 90)

        let clockRange = try parseRecall("recall_screen 19:45:00 19:55:00 Calendar")
        XCTAssertEqual(clockRange["mode"] as? String, "range")
        XCTAssertEqual(clockRange["start"] as? String, "19:45:00")
        XCTAssertEqual(clockRange["end"] as? String, "19:55:00")
        XCTAssertEqual(clockRange["filter"] as? String, "Calendar")

        let shortClockRange = try parseRecall("recall_screen 19:45 19:55")
        XCTAssertEqual(shortClockRange["mode"] as? String, "range")
        XCTAssertEqual(shortClockRange["start"] as? String, "19:45:00")
        XCTAssertEqual(shortClockRange["end"] as? String, "19:55:59")

        // 2. Verify archive indexing, disk JPEG storage, queries, and 4-frame uniform sampling cap
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let baseDate = cal.date(from: DateComponents(year: 2026, month: 12, day: 23, hour: 19, minute: 40, second: 0))!
        let archive = ScreenHistoryArchive(sessionStart: baseDate)

        var entries: [ScreenHistoryEntry] = []
        for i in 1...9 {
            let isTeams = i <= 6
            let ts = baseDate.addingTimeInterval(Double(i * 60)) // 19:41:00 .. 19:49:00
            let e = try XCTUnwrap(archive.record(
                jpegData: Data("jpeg-frame-\(i)".utf8),
                app: isTeams ? "Microsoft Teams" : "Google Chrome",
                windowTitle: isTeams ? "Calendar" : "GitHub PRs",
                action: isTeams ? "click 0.\(i) 0.5" : "user_input",
                hint: i == 4 ? "周三下午 14:00 评审 | Organizer: Alice" : "",
                at: ts
            ))
            entries.append(e)
        }

        XCTAssertEqual(archive.count, 9)
        XCTAssertEqual(entries[3].seq, 4)
        XCTAssertTrue(FileManager.default.fileExists(atPath: entries[3].fileURL.path))
        XCTAssertTrue(
            entries[3].pruneMarker.contains("[screenshot #4 pruned |") &&
            entries[3].pruneMarker.contains("Microsoft Teams") &&
            entries[3].pruneMarker.contains("use recall_screen #4]"),
            "Unexpected pruneMarker: \(entries[3].pruneMarker)"
        )

        // Filter query on Teams matches frames #1..#6
        let teamsMatched = archive.query(.list(filter: "teams"))
        XCTAssertEqual(teamsMatched.map(\.seq), [1, 2, 3, 4, 5, 6])

        // Filter query by hint matches #4
        let aliceMatched = archive.query(.list(filter: "Alice"))
        XCTAssertEqual(aliceMatched.map(\.seq), [4])

        // Relative time window `last 5m` from 19:50:00 matches 19:45..19:49 (#5..#9)
        let nowRef = baseDate.addingTimeInterval(600) // 19:50:00
        let last5m = archive.query(.last(seconds: 300, filter: nil), now: nowRef)
        XCTAssertEqual(last5m.map(\.seq), [5, 6, 7, 8, 9])

        // Clock range 19:42:00..19:45:00 matches #2..#5
        let rangeMatched = archive.query(.timeRange(startHHMMSS: "19:42:00", endHHMMSS: "19:45:00", filter: nil))
        XCTAssertEqual(rangeMatched.map(\.seq), [2, 3, 4, 5])

        // Uniform 4-frame sampling over 9 entries must keep first (#1) and last (#9) and cap at 4
        let sampled = ScreenHistoryArchive.sampleUniformly(entries, maxCount: 4)
        XCTAssertEqual(sampled.count, 4)
        XCTAssertEqual(sampled.first?.seq, 1)
        XCTAssertEqual(sampled.last?.seq, 9)

        // loadAttachments loads real bytes from disk with recalled captions
        let loaded = archive.loadAttachments(for: teamsMatched, maxImages: 4)
        XCTAssertEqual(loaded.count, 4)
        XCTAssertEqual(loaded[0].attachment.jpegData, Data("jpeg-frame-1".utf8))
        XCTAssertEqual(loaded[3].attachment.jpegData, Data("jpeg-frame-6".utf8))
        XCTAssertTrue(loaded[0].attachment.caption?.contains("[Recalled frame #1 |") == true)

        // 3. Verify ResponsesConversationWindow emits the entry's custom #seq pruneMarker when pruning excess images
        var window = ResponsesConversationWindow(maxRetainedScreenshots: 1)
        window.appendUserMessage(
            text: "first",
            images: [ScreenImageAttachment(jpegData: Data("img1".utf8), pruneMarker: entries[3].pruneMarker)]
        )
        window.appendUserMessage(
            text: "second",
            images: [ScreenImageAttachment(jpegData: Data("img2".utf8), pruneMarker: entries[4].pruneMarker)]
        )
        guard case .message(_, let firstMsgParts) = window.items[0] else {
            return XCTFail("Expected message item at index 0")
        }
        XCTAssertTrue(
            firstMsgParts.contains(where: {
                if case .inputText(let t) = $0 { return t == entries[3].pruneMarker }
                return false
            }),
            "Pruned screenshot must preserve exact #seq recall anchor marker"
        )
    }

    @MainActor
    func testRecallScreenEndToEndZeroDesktopDisturbanceTeamsThenChromeDemo() async throws {
        let captureCalls = ThreadSafeBox<Int>(0)
        let openAppCalls = ThreadSafeBox<Int>(0)
        let clickCalls = ThreadSafeBox<Int>(0)

        let teamsFrame = try makeCapturedFrame(width: 800, height: 500, r: 90, g: 110, b: 220, thumbByte: 111)
        let chromeFrame = try makeCapturedFrame(width: 800, height: 500, r: 240, g: 240, b: 240, thumbByte: 222)
        let currentApp = ThreadSafeBox<(String, String, pid_t)>(("Microsoft Teams", "com.microsoft.teams2", 501))
        let currentTitle = ThreadSafeBox<String>("Calendar")
        let transport = RecordingMockTransport()
        let cfg = EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "false"])
        let state = AppState()

        let session = AgentSession(
            state: state,
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameHook: { _ in
                captureCalls.withLock { $0 += 1 }
                return currentApp.withLock { $0.0 } == "Microsoft Teams" ? teamsFrame : chromeFrame
            },
            audioStartHook: {},
            dockCheckHook: { _ in false },
            clickActionHook: { _, _, _, _ in
                clickCalls.withLock { $0 += 1 }
            },
            moveActionHook: { _ in },
            frontmostAppHook: { currentApp.withLock { $0 } },
            frontmostWindowTitleHook: { _ in currentTitle.withLock { $0 } },
            openAppHook: { _ in
                openAppCalls.withLock { $0 += 1 }
                return .success("ok")
            },
            lumaChangedHook: { true }
        )

        // Phase 1: User inspected Teams Calendar (move + click opens meeting card -> archived as #1)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 0.62,0.58\nclick\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 1 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(session.screenHistory.count, 1)
        let teamsEntry = try XCTUnwrap(session.screenHistory.allEntries().first)
        XCTAssertEqual(teamsEntry.seq, 1)
        XCTAssertEqual(teamsEntry.app, "Microsoft Teams")
        XCTAssertEqual(teamsEntry.windowTitle, "Calendar")

        // Phase 2: User moved to Google Chrome for later browsing
        currentApp.withLock { $0 = ("Google Chrome", "com.google.Chrome", 602) }
        currentTitle.withLock { $0 = "Copilot Skydive PR" }
        session.submitTextPrompt("刚才周三下午那个会是谁组织的？")
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 2 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(session.screenHistory.count, 2, "Chrome user_input frame should be archived as #2")

        // Snapshot live desktop counters BEFORE recall_screen runs
        let capturesBeforeRecall = captureCalls.withLock { $0 }
        let clicksBeforeRecall = clickCalls.withLock { $0 }
        let opensBeforeRecall = openAppCalls.withLock { $0 }

        // Phase 3a: `recall_screen list` -> catalog only, ZERO images, ZERO screen captures, ZERO app switches
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("recall_screen list\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 3 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let listContinuation = (await transport.userTexts)[2]
        XCTAssertTrue(listContinuation.attachedImages.isEmpty, "recall_screen list must NOT attach images or trigger a fresh screenshot")
        XCTAssertTrue(listContinuation.text.contains("Microsoft Teams"))
        XCTAssertTrue(listContinuation.text.contains("Calendar"))
        XCTAssertEqual(captureCalls.withLock { $0 }, capturesBeforeRecall, "recall_screen list must NOT capture screen")
        XCTAssertEqual(clickCalls.withLock { $0 }, clicksBeforeRecall)
        XCTAssertEqual(openAppCalls.withLock { $0 }, opensBeforeRecall)

        // Phase 3b: `recall_screen last 10m Teams` + premature `done` -> observation guard drops premature done,
        // returns EXACT historical Teams JPEG bytes with ZERO screen captures and ZERO app switching!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("recall_screen last 10m Teams\ndone \"过早结束\"\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 4 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let recallContinuation = (await transport.userTexts)[3]
        XCTAssertEqual(session.wireIgnoredDoneAfterObservationCount, 1, "Observation guard must protect recall_screen from premature done")
        XCTAssertEqual(recallContinuation.attachedImages.count, 1)
        XCTAssertEqual(recallContinuation.attachedImages[0].jpegData, teamsFrame.jpegData, "Must return exact historical Teams JPEG bytes from archive")
        XCTAssertTrue(recallContinuation.attachedImages[0].caption?.contains("[Recalled frame #1 |") == true)
        XCTAssertTrue(recallContinuation.attachedImages[0].caption?.contains("Microsoft Teams") == true)
        XCTAssertTrue(recallContinuation.text.contains("historical screenshot"), "Continuation text must clarify image is recalled historical frame")
        XCTAssertEqual(captureCalls.withLock { $0 }, capturesBeforeRecall, "recall_screen must NEVER capture a fresh desktop screenshot")
        XCTAssertEqual(clickCalls.withLock { $0 }, clicksBeforeRecall, "recall_screen must NEVER click")
        XCTAssertEqual(openAppCalls.withLock { $0 }, opensBeforeRecall, "recall_screen must NEVER switch apps")
    }

    @MainActor
    func testWirePrematureDoneGuardsForTruncatedBatchFailureBareDoneAfterUIAndCleanCompletion() async throws {
        // Verify updated `done` semantics prompt wording (two-state turn contract).
        let wireSpec = SkydiveWire.wireSystemPromptSection()
        XCTAssertFalse(wireSpec.contains("MUST end turn when no more actions are needed"))
        XCTAssertTrue(wireSpec.contains("TURN CONTRACT:"))
        XCTAssertTrue(wireSpec.contains("Action turn: emit ONLY cmd(s) & STOP"))

        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-done-guard-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let freshFrame = try makeCapturedFrame(width: 1000, height: 600, screenWidth: 1000, screenHeight: 600)
        let transport = RecordingMockTransport()
        let cfg = EnvConfig(values: [:])
        let telemetry = TelemetryLogger(
            config: cfg,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: logURL
        )
        let state = AppState()

        final class LockedBool: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
            func set(_ v: Bool) { lock.lock(); defer { lock.unlock() }; value = v }
        }
        let failNextSubmit = LockedBool()
        let session = AgentSession(
            state: state,
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: telemetry,
            actionGate: ActionGate(),
            captureFrameHook: { _ in freshFrame },
            testToolHook: { name, args in
                if name == "text", failNextSubmit.get() {
                    return ["ok": false, "error": "input focus lost"]
                }
                return ["ok": true, "tool": name, "args_count": args.count, "screen_changed": true]
            },
            audioStartHook: {},
            frontmostAppHook: { ("Microsoft Teams", "com.microsoft.teams2", 404) }
        )

        // 1. Live bug T5: `open_app` + truncated `move 17,93` + `click` + `done` MUST force continuation!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("open_app \"Microsoft Teams\"\nmove 17,93\nclick\ndone\n"))
        session.dispatchEventForTesting(.responseDone)

        for _ in 0..<60 {
            if (await transport.userTexts).count >= 1 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let afterT5 = await transport.userTexts
        XCTAssertEqual(afterT5.count, 1, "open_app + truncated click + done MUST force [WIRE_RESULTS] continuation")
        XCTAssertTrue(afterT5[0].text.contains("dropped stale coordinate command"))
        XCTAssertFalse(afterT5[0].attachedImages.isEmpty, "Continuation must deliver fresh post-app-switch screenshot")

        // 2. Failed terminal `text` + `press return` + `say` + `done` MUST force continuation so model can recover!
        failNextSubmit.set(true)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("text 测试发送\npress return\nsay \"已发送\"\ndone\n"))
        session.dispatchEventForTesting(.responseDone)

        for _ in 0..<60 {
            if (await transport.userTexts).count >= 2 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let afterFailure = await transport.userTexts
        XCTAssertEqual(afterFailure.count, 2, "Failed command + done MUST force continuation")
        XCTAssertTrue(afterFailure[1].text.contains("input focus lost"))
        failNextSubmit.set(false)

        // 3. Terminal `text` + `press return` + bare `done` (no `say`, no `done "..."`) MUST force continuation!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("text You Meng\npress return\ndone\n"))
        session.dispatchEventForTesting(.responseDone)

        for _ in 0..<60 {
            if (await transport.userTexts).count >= 3 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let afterT2 = await transport.userTexts
        XCTAssertEqual(afterT2.count, 3, "text + press return + bare done MUST force continuation")
        XCTAssertTrue(afterT2[2].text.contains("You Meng"))
        XCTAssertEqual(session.wireIgnoredPrematureDoneCount, 2)
        XCTAssertEqual(session.wireIgnoredDoneAfterObservationCount, 1)

        // 4. Unified physical guard: standalone `text` (no `press return`) + premature `say` + `done` MUST suppress `say`/`done` and force continuation!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("text Zheng Niu\nsay \"我会查找 Zheng Niu。\"\ndone\n"))
        session.dispatchEventForTesting(.responseDone)

        for _ in 0..<60 {
            if (await transport.userTexts).count >= 4 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let afterSearchType = await transport.userTexts
        XCTAssertEqual(afterSearchType.count, 4, "Standalone `text` + say + done MUST force continuation with fresh dropdown screenshot")
        XCTAssertFalse(state.showAnswerPlatter, "Premature say after standalone `text` must be suppressed")
        XCTAssertEqual(state.streamingAnswer, "")
        XCTAssertEqual(session.wireIgnoredDoneAfterObservationCount, 2)

        // 5a. Pure canvas `draw_shape` + `label` + `say` + `done` finishes cleanly in 1 turn without looping!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("draw_shape circle 0.5 0.5 40 color=yellow\nlabel p1 640 200 \"Alex\"\nsay \"已画好圆并加标签\"\ndone\n"))
        session.dispatchEventForTesting(.responseDone)
        try await Task.sleep(nanoseconds: 120_000_000)
        let afterDraw = await transport.userTexts
        XCTAssertEqual(afterDraw.count, 4, "draw_shape + label + say + done must finish cleanly in 1 turn without looping")
        XCTAssertTrue(state.showAnswerPlatter)
        XCTAssertEqual(state.streamingAnswer, "已画好圆并加标签")

        // 5b. Explicit terminal `move` + `click` + `text` + `press return` + `say` + `done` finishes cleanly in 1 turn without looping!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 640,660\nclick\ntext 你好\npress return\nsay \"已发送消息\"\ndone\n"))
        session.dispatchEventForTesting(.responseDone)
        try await Task.sleep(nanoseconds: 120_000_000)
        let afterConfirmedSubmit = await transport.userTexts
        XCTAssertEqual(afterConfirmedSubmit.count, 4, "move + click + text + press return + say + done must finish cleanly in 1 turn without looping")
        XCTAssertEqual(state.streamingAnswer, "已发送消息")

        // Verify telemetry logged `wire.done_ignored_bare_after_ui_action`, `wire.done_ignored_after_batch_failure`, and `wire.done_ignored_after_observation`.
        let rawLogs = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertTrue(rawLogs.contains("wire.done_ignored_bare_after_ui_action"))
        XCTAssertTrue(rawLogs.contains("wire.done_ignored_after_batch_failure"))
        XCTAssertTrue(rawLogs.contains("wire.done_ignored_after_observation"))
    }

    @MainActor
    func testSayStylingAndCumulativeStyleAnswerPreservesColorTextAndShapes() async throws {
        // 1. Parse `say` with trailing style flags vs plain `say` (including quoted flags)
        let styledSay = SkydiveWireStreamParser.parseLine("say \"可以，听得到。\" color=red size=28 bold=true")
        guard case .tool(_, let verb, let toolName, let argsJSON) = styledSay else {
            return XCTFail("Expected styled say to parse as style_answer tool, got: \(String(describing: styledSay))")
        }
        XCTAssertEqual(verb, "say")
        XCTAssertEqual(toolName, "style_answer")
        let styledArgs = try parseJSONObject(argsJSON)
        XCTAssertEqual(styledArgs["text"] as? String, "可以，听得到。")
        XCTAssertEqual(styledArgs["color"] as? String, "red")
        XCTAssertEqual(styledArgs["size"] as? String, "28")
        XCTAssertEqual(styledArgs["bold"] as? Bool, true)

        // Quoted flags inside `say` text remain plain `.say`
        XCTAssertEqual(
            SkydiveWireStreamParser.parseLine("say \"color=red size=28\""),
            .say("color=red size=28")
        )

        // 2. Named font size presets, clamping, hex color normalization & backing tone
        XCTAssertEqual(AnswerStyleResolver.parseFontSize("small"), 13)
        XCTAssertEqual(AnswerStyleResolver.parseFontSize("normal"), 15)
        XCTAssertEqual(AnswerStyleResolver.parseFontSize("medium"), 20)
        XCTAssertEqual(AnswerStyleResolver.parseFontSize("large"), 28)
        XCTAssertEqual(AnswerStyleResolver.parseFontSize("xlarge"), 42)
        XCTAssertEqual(AnswerStyleResolver.parseFontSize("huge"), 42)
        XCTAssertEqual(AnswerStyleResolver.parseFontSize("4"), 12)
        XCTAssertEqual(AnswerStyleResolver.parseFontSize("120"), 72)
        XCTAssertEqual(AnswerStyleResolver.normalizeColor("#FF3B30").canonical, "#ff3b30")
        XCTAssertEqual(AnswerStyleResolver.backingTone(for: "white"), .darkHighContrast)
        XCTAssertEqual(AnswerStyleResolver.backingTone(for: "black"), .lightHighContrast)

        // 3. End-to-end cumulative restyling via AgentSession (`say` -> `style_answer color=red` -> `style_answer size=36` -> `scale=1.5`)
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-style-answer-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let state = AppState()
        let transport = RecordingMockTransport()
        let cfg = EnvConfig(values: [:])
        let telemetry = TelemetryLogger(
            config: cfg,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: logURL
        )
        let session = AgentSession(
            state: state,
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: telemetry,
            actionGate: ActionGate()
        )

        // Draw a shape first to prove `style_answer` NEVER clears canvas drawings.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("draw_shape circle 0.5 0.5 40 color=pink\nsay \"可以，听得到。\"\ndone\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<40 {
            if state.drawnShapes.count == 1 && state.showAnswerPlatter { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertEqual(state.drawnShapes.count, 1)
        XCTAssertEqual(state.streamingAnswer, "可以，听得到。")
        XCTAssertEqual(state.answerFontSize, 15)
        XCTAssertNil(state.answerTextColor)

        // Overlay context hint reflects visible floating answer and canvas drawings cleanly.
        let hint1 = session.buildVisibleOverlayContext()
        XCTAssertTrue(hint1.contains("[Visible floating answer on screen: \"可以，听得到。\" (size=15pt, color=default)]"))
        XCTAssertTrue(hint1.contains("[Visible canvas drawings: 1 shape]"))

        // Turn 2: "把这行字变红" -> style_answer color=red + done
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("style_answer color=red\ndone\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<40 {
            if state.answerTextColor == "red" { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertEqual(state.answerTextColor, "red")
        XCTAssertEqual(state.streamingAnswer, "可以，听得到。", "style_answer without text= must preserve existing answer")
        XCTAssertEqual(state.drawnShapes.count, 1, "style_answer must NEVER clear drawn canvas shapes")

        // Turn 3: "把这行字变大" -> style_answer size=36 + done MUST preserve red color!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("style_answer size=36\ndone\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<40 {
            if state.answerFontSize == 36 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertEqual(state.answerFontSize, 36)
        XCTAssertEqual(state.answerTextColor, "red", "Resizing via style_answer must preserve prior red color")
        XCTAssertEqual(state.streamingAnswer, "可以，听得到。")
        XCTAssertEqual(state.drawnShapes.count, 1)

        // Turn 4: relative scale=1.5 -> 36 * 1.5 = 54, still red
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("style_answer scale=1.5 bold=true\ndone\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<40 {
            if state.answerFontSize == 54 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertEqual(state.answerFontSize, 54)
        XCTAssertEqual(state.answerTextColor, "red")
        XCTAssertTrue(state.answerBold)

        // Turn 5: explicit reset=true resets style while preserving text
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("style_answer reset=true\ndone\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<40 {
            if state.answerTextColor == nil && state.answerFontSize == 15 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertEqual(state.answerFontSize, 15)
        XCTAssertNil(state.answerTextColor)
        XCTAssertFalse(state.answerBold)
        XCTAssertEqual(state.streamingAnswer, "可以，听得到。")

        // Dismissing answer platter clears text and resets style cleanly
        state.applyAnswerStyle(color: "purple", size: "large", bold: true)
        state.dismissAnswerPlatter()
        XCTAssertFalse(state.showAnswerPlatter)
        XCTAssertEqual(state.streamingAnswer, "")
        XCTAssertEqual(state.answerFontSize, 15)
        XCTAssertNil(state.answerTextColor)
        XCTAssertFalse(state.answerBold)

        // Ensure none of the style_answer + done turns triggered extra continuation loops
        let sentContinuations = await transport.userTexts
        XCTAssertEqual(sentContinuations.count, 0, "style_answer + done must finish cleanly in 1 turn without looping")
    }

    @MainActor
    func testScaleShapesParsingGroupCenterScalingBoundsClampingAndStaggerScheduler() throws {
        // 1. Wire parsing & aliases (`scale_shapes`, `resize_shapes`, `transform_shapes`) + factor clamp
        if case .tool(_, let v1, let t1, let j1) = SkydiveWireStreamParser.parseLine("scale_shapes 1.8 dx=0.1 dy=-0.05") {
            XCTAssertEqual(v1, "scale_shapes")
            XCTAssertEqual(t1, "scale_shapes")
            let a = try parseJSONObject(j1)
            XCTAssertEqual((a["factor"] as? NSNumber)?.doubleValue ?? 0, 1.8, accuracy: 1e-6)
            XCTAssertEqual((a["dx"] as? NSNumber)?.doubleValue ?? 0, 0.1, accuracy: 1e-6)
            XCTAssertEqual((a["dy"] as? NSNumber)?.doubleValue ?? 0, -0.05, accuracy: 1e-6)
        } else {
            XCTFail("Failed to parse scale_shapes")
        }

        if case .tool(_, let v2, let t2, let j2) = SkydiveWireStreamParser.parseLine("resize_shapes factor=9.5") {
            XCTAssertEqual(v2, "resize_shapes")
            XCTAssertEqual(t2, "scale_shapes")
            let a = try parseJSONObject(j2)
            XCTAssertEqual((a["factor"] as? NSNumber)?.doubleValue ?? 0, 4.0, accuracy: 1e-6, "factor must clamp to 4.0")
        } else {
            XCTFail("Failed to parse resize_shapes alias")
        }

        if case .tool(_, let v3, let t3, let j3) = SkydiveWireStreamParser.parseLine("transform_shapes 0.05") {
            XCTAssertEqual(v3, "transform_shapes")
            XCTAssertEqual(t3, "scale_shapes")
            let a = try parseJSONObject(j3)
            XCTAssertEqual((a["factor"] as? NSNumber)?.doubleValue ?? 0, 0.25, accuracy: 1e-6, "factor must clamp to 0.25")
        } else {
            XCTFail("Failed to parse transform_shapes alias")
        }

        // 2. Group-center uniform scaling math & `[0.02, 0.98]` bounds clamping
        let geometry = DisplayGeometry(
            displayID: 1,
            originX: 0,
            originY: 0,
            screenWidth: 1000,
            screenHeight: 1000,
            imageWidth: 1000,
            imageHeight: 1000
        )
        let flowerCenter = DrawnShape(
            kind: .circle,
            color: DrawnShapeColor.parse("yellow"),
            lineWidth: 4,
            center: CGPoint(x: 500, y: 500),
            radius: 25,
            rect: CGRect(x: 475, y: 475, width: 50, height: 50)
        )
        let petal = DrawnShape(
            kind: .polyline,
            color: DrawnShapeColor.parse("pink"),
            lineWidth: 4,
            rect: CGRect(x: 450, y: 400, width: 100, height: 100),
            points: [CGPoint(x: 450, y: 500), CGPoint(x: 500, y: 400), CGPoint(x: 550, y: 500)],
            closed: true,
            smooth: true
        )

        let state = AppState()
        state.addShape(flowerCenter)
        state.addShape(petal)
        let originalIDs = state.drawnShapes.map(\.id)

        // Uniform 2.0x scale around group center
        let scaled = try XCTUnwrap(state.scaleShapes(factor: 2.0, displayGeometry: geometry))
        XCTAssertEqual(state.drawnShapes.map(\.id), originalIDs, "scale_shapes must preserve shape IDs so SwiftUI animates without re-drawing")
        XCTAssertEqual(Double(scaled.appliedFactor), 2.0, accuracy: 1e-4)
        XCTAssertEqual(Double(scaled.newBounds.midX), Double(scaled.oldBounds.midX), accuracy: 1.0)
        XCTAssertEqual(Double(scaled.newBounds.midY), Double(scaled.oldBounds.midY), accuracy: 1.0)
        XCTAssertEqual(Double(scaled.newBounds.width), Double(scaled.oldBounds.width * 2.0), accuracy: 1.0)
        XCTAssertNotNil(state.activeShapeMarquee, "scale_shapes must activate dashed selection marquee")

        // Huge scale + extreme right shift must clamp all geometry cleanly inside [0.02, 0.98] => [20, 980]
        let clamped = try XCTUnwrap(state.scaleShapes(factor: 4.0, dx: 0.9, dy: -0.9, displayGeometry: geometry))
        XCTAssertGreaterThanOrEqual(clamped.newBounds.minX, 19.5)
        XCTAssertLessThanOrEqual(clamped.newBounds.maxX, 980.5)
        XCTAssertGreaterThanOrEqual(clamped.newBounds.minY, 19.5)
        XCTAssertLessThanOrEqual(clamped.newBounds.maxY, 980.5)
        for pt in state.drawnShapes[1].points ?? [] {
            XCTAssertGreaterThanOrEqual(pt.x, 20.0 - 1e-4)
            XCTAssertLessThanOrEqual(pt.x, 980.0 + 1e-4)
            XCTAssertGreaterThanOrEqual(pt.y, 20.0 - 1e-4)
            XCTAssertLessThanOrEqual(pt.y, 980.0 + 1e-4)
        }

        // 3. Sequential stroke stagger scheduler: consecutive strokes in a batch stagger by ~125ms, capped cleanly, resetting after idle gap
        var scheduler = ShapeStaggerScheduler()
        let d0 = scheduler.nextDelay(now: 100.000)
        let d1 = scheduler.nextDelay(now: 100.001)
        let d2 = scheduler.nextDelay(now: 100.002)
        XCTAssertEqual(d0, 0.0, accuracy: 1e-6)
        XCTAssertEqual(d1, 0.124, accuracy: 1e-3)
        XCTAssertEqual(d2, 0.248, accuracy: 1e-3)

        // Cap batch delay so large drawings stay snappy
        var lastDelay = 0.0
        for i in 3..<35 {
            lastDelay = scheduler.nextDelay(now: 100.0 + Double(i) * 0.001)
        }
        XCTAssertLessThanOrEqual(lastDelay, ShapeStaggerScheduler.maxBatchDelay + 1e-6)

        // Idle gap resets stagger immediately to 0
        let afterIdle = scheduler.nextDelay(now: 106.0)
        XCTAssertEqual(afterIdle, 0.0, accuracy: 1e-6)

        // Prompt documents both style_answer and scale_shapes + floating overlays guidance
        let wirePrompt = SkydiveWire.wireSystemPromptSection()
        XCTAssertTrue(wirePrompt.contains("Overlays (`[Visible ...]`)"))
        XCTAssertTrue(wirePrompt.contains("style_answer"))
        XCTAssertTrue(wirePrompt.contains("scale_shapes"))
    }

    @MainActor
    func testFast100msPostActionCaptureSingleThumbnailDiffAndGeometryOnlyDockGuard() async throws {
        let sleepDurations = ThreadSafeBox<[UInt64]>([])
        let frameIndex = ThreadSafeBox<Int>(0)
        let clickedPoints = ThreadSafeBox<[CGPoint]>([])

        let initialFrame = try makeCapturedFrame(width: 1000, height: 600, screenWidth: 1000, screenHeight: 600, r: 80, g: 80, b: 80, thumbByte: 80)
        let sameAfterFrame = try makeCapturedFrame(width: 1000, height: 600, screenWidth: 1000, screenHeight: 600, r: 80, g: 80, b: 80, thumbByte: 80)
        let changedAfterFrame = try makeCapturedFrame(width: 1000, height: 600, screenWidth: 1000, screenHeight: 600, r: 220, g: 220, b: 220, thumbByte: 220)
        let frames = [initialFrame, sameAfterFrame, changedAfterFrame, changedAfterFrame]

        let transport = RecordingMockTransport()
        let cfg = EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"])
        let session = AgentSession(
            state: AppState(),
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameHook: { _ in
                let idx = frameIndex.withLock { i -> Int in
                    let cur = i
                    i += 1
                    return cur
                }
                return frames[min(idx, frames.count - 1)]
            },
            dockCheckHook: { pt in pt.y >= 540 },
            clickActionHook: { pt, _, _, _ in
                clickedPoints.withLock { $0.append(pt) }
            },
            moveActionHook: { _ in },
            frontmostAppHook: { ("Safari", "com.apple.Safari", 3001) },
            activeWindowHook: { _ in CGRect(x: 0, y: 0, width: 1000, height: 540) },
            openAppHook: { app in .success("Opened \(app)") },
            postActionSleepHook: { ns in
                sleepDurations.withLock { $0.append(ns) }
            }
        )

        // Seed initial frame
        session.submitTextPrompt("点屏幕中间")
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 1 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        // 1. Move + click with identical post-frame thumbnail -> 100ms single settle & cheap thumbnail diff returns screen_changed=false
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 0.5,0.5\nclick\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 2 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let turn1 = (await transport.userTexts)[1].text
        XCTAssertTrue(turn1.contains("\"screen_changed\":false"), "Unchanged post thumbnail must report screen_changed=false: \(turn1)")
        XCTAssertEqual(sleepDurations.withLock { $0 }, [100_000_000], "Click must wait exactly 100ms once before single post-action capture")

        // 2. Move + click with visually changed post-frame thumbnail -> 100ms single settle & screen_changed=true
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 0.4,0.4\nclick\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 3 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let turn2 = (await transport.userTexts)[2].text
        XCTAssertTrue(turn2.contains("\"screen_changed\":true"), "Changed post thumbnail must report screen_changed=true: \(turn2)")
        XCTAssertEqual(sleepDurations.withLock { $0 }, [100_000_000, 100_000_000])

        // 3. Pure-geometry Dock guard blocks Dock strip click immediately with zero sleep and zero click posted
        let clicksBeforeDock = clickedPoints.withLock { $0.count }
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 0.5,0.95\nclick\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 4 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let dockTurn = (await transport.userTexts)[3].text
        XCTAssertTrue(dockTurn.contains("\"blocked_dock_click\":true"), "Geometry Dock guard must block bottom Dock strip click: \(dockTurn)")
        XCTAssertEqual(clickedPoints.withLock { $0.count }, clicksBeforeDock, "Blocked Dock click must never post CGEvent")
        XCTAssertEqual(sleepDurations.withLock { $0 }.count, 2, "Blocked Dock click must not sleep")

        // 4. Window transition (`open_app`) uses single 280ms settle (no duplicate 350ms + 750ms waits)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("open_app \"Microsoft Teams\"\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 5 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertEqual(
            sleepDurations.withLock { $0 },
            [100_000_000, 100_000_000, 280_000_000],
            "open_app must use a single 280ms window-transition settle"
        )
    }

    @MainActor
    func testWireConsecutiveDuplicateDedupAndOpenApp0msShortCircuit() async throws {
        let clickedPoints = ThreadSafeBox<[CGPoint]>([])
        let scrollCalls = ThreadSafeBox<Int>(0)
        let openAppCalls = ThreadSafeBox<[String]>([])
        let sleepDurations = ThreadSafeBox<[UInt64]>([])

        let frame = try makeCapturedFrame(width: 1000, height: 600, screenWidth: 1000, screenHeight: 600, thumbByte: 100)
        let transport = RecordingMockTransport()
        let cfg = EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"])
        let teamsWindow = WindowEntry(
            appName: "Microsoft Teams",
            pid: 4242,
            title: "Calendar | Microsoft Teams",
            frame: CGRect(x: 0, y: 25, width: 1000, height: 575),
            isFrontmost: true
        )
        let session = AgentSession(
            state: AppState(),
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameHook: { _ in frame },
            dockCheckHook: { _ in false },
            clickActionHook: { pt, _, _, _ in
                clickedPoints.withLock { $0.append(pt) }
            },
            moveActionHook: { _ in },
            frontmostAppHook: { ("Microsoft Teams", "com.microsoft.teams2", 4242) },
            openAppHook: { app in
                openAppCalls.withLock { $0.append(app) }
                return .success("Opened \(app)")
            },
            listWindowsHook: { [teamsWindow] },
            scrollActionHook: { _, _, _ in
                scrollCalls.withLock { $0 += 1 }
            },
            postActionSleepHook: { ns in
                sleepDurations.withLock { $0.append(ns) }
            }
        )

        // Seed initial frame
        session.submitTextPrompt("打开 Teams 并翻页")
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 1 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        // Batch contains:
        // - consecutive duplicate `open_app "Microsoft Teams"` (2nd dropped silently; 1st short-circuits in 0ms!)
        // - `move 0.5,0.5` + consecutive `click` x2 (BOTH clicks MUST execute for native double-click! Only 1 post-click sleep!)
        // - consecutive intentional `scroll dy=400` x2 (BOTH execute!)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta(
            """
            open_app "Microsoft Teams"
            open_app "Microsoft Teams"
            move 0.5,0.5
            click
            click
            scroll dy=400
            scroll dy=400

            """
        ))
        session.dispatchEventForTesting(.responseDone)

        for _ in 0..<60 {
            if (await transport.userTexts).count >= 2 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        XCTAssertEqual(openAppCalls.withLock { $0 }.count, 0, "open_app must short-circuit in 0ms when target app is already frontmost with a visible window")
        XCTAssertEqual(clickedPoints.withLock { $0 }.count, 2, "Consecutive decoupled `click` lines MUST both execute to trigger native double-click")
        XCTAssertEqual(scrollCalls.withLock { $0 }, 2, "Consecutive scroll commands must remain allowed")
        // Sleep durations: 0ms for short-circuited open_app + 0ms for move->click + 0ms for click->click + 100ms for 2nd click + 100ms*2 for 2 scrolls = 3 sleeps
        XCTAssertEqual(sleepDurations.withLock { $0 }, [100_000_000, 100_000_000, 100_000_000])

        let wireResults = (await transport.userTexts)[1].text
        XCTAssertTrue(wireResults.contains("\"already_frontmost\":true"))
        XCTAssertTrue(wireResults.contains("1. [OK] open_app"))
        XCTAssertTrue(wireResults.contains("2. [OK] move 0.5,0.5"))
        XCTAssertTrue(wireResults.contains("3. [OK] click"))
        XCTAssertTrue(wireResults.contains("4. [OK] click"))
        XCTAssertTrue(wireResults.contains("5. [OK] scroll dy=400"))
        XCTAssertTrue(wireResults.contains("6. [OK] scroll dy=400"))
        XCTAssertFalse(wireResults.contains("7. ["), "Dropped duplicate open_app must NOT appear in [WIRE_RESULTS]")
    }

    @MainActor
    func testScreenHistoryReusesSharedStepJPEGAndEmptyStyleResetHidesPlatter() throws {
        // 1. ScreenHistoryArchive.record(existingFileURL:) reuses the single shared JPEG without writing a duplicate history_NNNN.jpg
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-shared-frame-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sharedURL = dir.appendingPathComponent("step-001-post.jpg")
        let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0xFF, 0xD9])
        try jpegBytes.write(to: sharedURL)

        let archive = ScreenHistoryArchive(directory: dir)
        let entry = try XCTUnwrap(archive.record(
            jpegData: jpegBytes,
            app: "Microsoft Teams",
            action: "click 0.5 0.5",
            existingFileURL: sharedURL
        ))
        XCTAssertEqual(entry.fileURL, sharedURL)
        let filesInDir = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(filesInDir, ["step-001-post.jpg"], "Must NOT create a duplicate history_0001.jpg when existingFileURL is provided")

        // 2. style_answer reset=true with empty streamingAnswer keeps showAnswerPlatter == false (no empty ghost pill)
        let state = AppState()
        state.clearShapes()
        state.dismissAnswerPlatter()
        state.applyAnswerStyle(reset: true)
        XCTAssertFalse(state.showAnswerPlatter)
        XCTAssertEqual(state.streamingAnswer, "")

        // 3. DesktopEnvironment injects cleanly via AgentSession.init(environment:)
        let envSession = AgentSession(
            state: state,
            config: EnvConfig(values: [:]),
            realtime: RecordingMockTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                frontmostApp: { ("Finder", "com.apple.finder", 100) }
            )
        )
        XCTAssertEqual(envSession.screenHistory.count, 0)
    }

    @MainActor
    func testFloatingLabelsOriginalSkydiveSyntax11StylesSFSymbolsAndZeroFaceTracking() async throws {
        // 1. Parse original ChatGPT Skydive colon syntax:
        //    `label X,Y [COLOR] [style STYLE | size N] [emphasized] [bg=off|glass|dark] [id NAME] [canvas NAME] : TEXT`
        guard case .tool(_, "label", "label", let origJSON) = SkydiveWireStreamParser.parseLine(
            "label 650,205 white style title2 emphasized bg=off id ryan : [[sf:trophy.fill]] Ryan 0"
        ) else {
            return XCTFail("Expected original colon label syntax to parse")
        }
        let origArgs = try parseJSONObject(origJSON)
        XCTAssertEqual(origArgs["id"] as? String, "ryan")
        XCTAssertEqual((origArgs["x"] as? NSNumber)?.doubleValue ?? -1, 650, accuracy: 1e-6)
        XCTAssertEqual((origArgs["y"] as? NSNumber)?.doubleValue ?? -1, 205, accuracy: 1e-6)
        XCTAssertEqual(origArgs["color"] as? String, "white")
        XCTAssertEqual(origArgs["style"] as? String, "title2")
        XCTAssertEqual(origArgs["emphasized"] as? Bool, true)
        XCTAssertEqual(origArgs["bg"] as? String, "off")
        XCTAssertEqual(origArgs["text"] as? String, "[[sf:trophy.fill]] Ryan 0")
        XCTAssertNil(origArgs["track_face"], "track_face must be completely removed from label parser")

        // Also parse ergonomic quoted syntax & in-place text/style updates without coords
        guard case .tool(_, "label", "label", let updateTextJSON) = SkydiveWireStreamParser.parseLine("label ryan \"Ryan 1\"") else {
            return XCTFail("Expected label text-only update command")
        }
        let updateTextArgs = try parseJSONObject(updateTextJSON)
        XCTAssertEqual(updateTextArgs["id"] as? String, "ryan")
        XCTAssertNil(updateTextArgs["x"])
        XCTAssertNil(updateTextArgs["y"])
        XCTAssertEqual(updateTextArgs["text"] as? String, "Ryan 1")

        guard case .tool(_, "label", "label", let styleJSON) = SkydiveWireStreamParser.parseLine("label ryan color=red size=28 bg=glass") else {
            return XCTFail("Expected label style-only update command")
        }
        let styleArgs = try parseJSONObject(styleJSON)
        XCTAssertEqual(styleArgs["id"] as? String, "ryan")
        XCTAssertEqual(styleArgs["color"] as? String, "red")
        XCTAssertEqual(styleArgs["size"] as? String, "28")
        XCTAssertEqual(styleArgs["bg"] as? String, "glass")

        guard case .tool(_, "clear_labels", "clear_labels", let clearOneJSON) = SkydiveWireStreamParser.parseLine("clear_labels ryan"),
              case .tool(_, "clear_labels", "clear_labels", let clearAllJSON) = SkydiveWireStreamParser.parseLine("clear_labels") else {
            return XCTFail("Expected clear_labels commands")
        }
        XCTAssertEqual((try parseJSONObject(clearOneJSON))["id"] as? String, "ryan")
        XCTAssertNil((try parseJSONObject(clearAllJSON))["id"])

        // 2. All 11 Apple typography styles resolve accurately
        XCTAssertEqual(LabelFontStyle.allCases.count, 11)
        let styleNames = ["largetitle", "title1", "title2", "title3", "headline", "body", "callout", "subheadline", "footnote", "caption1", "caption2"]
        for name in styleNames {
            let parsed = try XCTUnwrap(LabelFontStyle.parse(name), "Missing Apple typography style '\(name)'")
            XCTAssertGreaterThanOrEqual(parsed.defaultPointSize, 11.0)
            XCTAssertLessThanOrEqual(parsed.defaultPointSize, 34.0)
        }

        // 3. Inline SF Symbol parser: valid symbols emit `.symbol`, unknown symbols fall back safely to literal text
        let segs = SFSymbolRichText.parse(
            "[[sf:trophy.fill]] Score [[sf:nonexistent.fake.symbol]] +1 [[sf:checkmark.circle.fill]]",
            symbolValidator: { name in name == "trophy.fill" || name == "checkmark.circle.fill" }
        )
        XCTAssertEqual(segs, [
            .symbol("trophy.fill"),
            .text(" Score [[sf:nonexistent.fake.symbol]] +1 "),
            .symbol("checkmark.circle.fill")
        ])

        // 4. AppState upsert-by-id defaults to borderless `bg=off` & preserves omitted fields cleanly
        let state = AppState()
        let created = try XCTUnwrap(state.upsertFloatingLabel(
            id: "Ryan",
            text: "Ryan 0",
            x: 650,
            y: 205,
            style: "title2",
            emphasized: true,
            referenceSize: CGSize(width: 1280, height: 720)
        ))
        XCTAssertEqual(created.id, "ryan")
        XCTAssertEqual(created.text, "Ryan 0")
        XCTAssertEqual(created.x, 650.0 / 1280.0, accuracy: 1e-4)
        XCTAssertEqual(created.y, 205.0 / 720.0, accuracy: 1e-4)
        XCTAssertEqual(created.fontStyle, .title2)
        XCTAssertEqual(created.fontSize, 22.0)
        XCTAssertTrue(created.emphasized)
        XCTAssertEqual(created.backing, .off, "Default label backing must be borderless `bg=off` matching original ChatGPT Skydive")

        // Update text only -> preserves x, y, style, emphasized, backing
        let updatedText = try XCTUnwrap(state.upsertFloatingLabel(id: "ryan", text: "Ryan 1"))
        XCTAssertEqual(updatedText.text, "Ryan 1")
        XCTAssertEqual(updatedText.x, 650.0 / 1280.0, accuracy: 1e-4)
        XCTAssertEqual(updatedText.fontStyle, .title2)
        XCTAssertTrue(updatedText.emphasized)
        XCTAssertEqual(updatedText.backing, .off)

        // Update color, size & bg -> preserves text & position
        let restyled = try XCTUnwrap(state.upsertFloatingLabel(id: "ryan", color: "red", size: "28", backing: .glass))
        XCTAssertEqual(restyled.text, "Ryan 1")
        XCTAssertEqual(restyled.color, "red")
        XCTAssertEqual(restyled.fontSize, 28)
        XCTAssertEqual(restyled.backing, .glass)

        // 5. End-to-end AgentSession execution (`label` + `clear_shapes` clears labels)
        let session = AgentSession(
            state: state,
            config: EnvConfig(values: [:]),
            realtime: RecordingMockTransport(),
            telemetry: TelemetryLogger(enabledOverride: false)
        )
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("label 900,205 white style title3 id luke : Luke 0\ndone\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<40 {
            if state.floatingLabels.count == 2 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertEqual(state.floatingLabels.count, 2)
        let overlayCtx = session.buildVisibleOverlayContext()
        XCTAssertTrue(overlayCtx.contains("[Visible floating labels:"))
        XCTAssertTrue(overlayCtx.contains("luke=\"Luke 0\""))
        XCTAssertFalse(overlayCtx.contains("track=face"))

        state.clearShapes()
        XCTAssertTrue(state.floatingLabels.isEmpty)
    }

    @MainActor
    func testWireObservationHardGuardSuppressesIntermediateSayAndDoneAndClearsContinuationBuffer() async throws {
        let freshFrame = try makeCapturedFrame(width: 800, height: 500, r: 220, g: 235, b: 250, thumbByte: 150)
        let transport = RecordingMockTransport()
        let cfg = EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"])
        let state = AppState()

        let session = AgentSession(
            state: state,
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameHook: { _ in freshFrame },
            dockCheckHook: { _ in false },
            clickActionHook: { _, _, _, _ in },
            moveActionHook: { _ in },
            frontmostAppHook: { ("Microsoft Teams", "com.microsoft.teams2", 777) },
            openAppHook: { app in .success("Opened \(app)") },
            scrollActionHook: { _, _, _ in },
            postActionSleepHook: { _ in }
        )

        // 1. `open_app` + `say "正在打开..."` + `done` suppresses intermediate `say`, keeps platter hidden, forces continuation with fresh screenshot
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("open_app \"Microsoft Teams\"\nsay \"正在打开 Microsoft Teams…\"\ndone\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 1 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let cont1 = (await transport.userTexts)[0]
        XCTAssertFalse(state.showAnswerPlatter, "open_app + say + done MUST suppress intermediate say and keep answer platter hidden")
        XCTAssertEqual(state.streamingAnswer, "")
        XCTAssertFalse(cont1.attachedImages.isEmpty, "Forced continuation must send fresh post-action screenshot")

        // 2. `say` emitted BEFORE `open_app` in the same response ALSO gets cleared and hidden immediately
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("say \"正在切换窗口…\"\nopen_app \"Calendar\"\ndone\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 2 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertFalse(state.showAnswerPlatter, "Earlier say before open_app in same response must be cleared & hidden")
        XCTAssertEqual(state.streamingAnswer, "")

        // 3. `move` + `click` + `scroll` + `say "正在查看周四..."` + `done` suppresses intermediate `say`, keeps platter hidden, forces continuation
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 0.5,0.4\nclick\nscroll dy=400\nsay \"正在查看周四日程…\"\ndone\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 3 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let cont3 = (await transport.userTexts)[2]
        XCTAssertFalse(state.showAnswerPlatter, "click + scroll + say + done MUST suppress intermediate say and keep platter hidden")
        XCTAssertEqual(state.streamingAnswer, "")
        XCTAssertFalse(cont3.attachedImages.isEmpty, "scroll continuation must send fresh post-scroll screenshot")

        // 4. Intermediate `move` + `click` + `say "点了一下"` (no done -> continues) clears streamingBuffer on continuation so final answer NEVER stacks!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 0.4,0.3\nclick\nsay \"先点一下周四\"\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 4 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        // 5. Final answer-only turn (`say "周四有两场会..."` + `done`) displays ONLY the clean final answer with zero leftover text
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("say \"周四有两场会：\\n- 10:00 站会\\n- 15:00 评审\"\ndone\n"))
        session.dispatchEventForTesting(.responseDone)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(state.showAnswerPlatter)
        XCTAssertEqual(state.streamingAnswer, "周四有两场会：\n- 10:00 站会\n- 15:00 评审")
        XCTAssertFalse(state.streamingAnswer.contains("先点一下周四"), "Continuation must clear streamingBuffer so prior text never stacks")
        XCTAssertFalse(state.streamingAnswer.contains("正在查看周四"))
        let countAfterFinal = (await transport.userTexts).count
        XCTAssertEqual(countAfterFinal, 4, "Final answer-only turn must NOT trigger continuation")

        // 6. Pure canvas/label turn (`label` + `say` + `done`) still finishes cleanly in 1 turn and shows `say` immediately
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("label 640,180 white style title2 id ethan : Ethan\nsay \"已标好名字\"\ndone\n"))
        session.dispatchEventForTesting(.responseDone)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(state.floatingLabels.count, 1)
        XCTAssertTrue(state.showAnswerPlatter)
        let countAfterLabel = (await transport.userTexts).count
        XCTAssertEqual(countAfterLabel, 4, "Pure label + say + done must complete in 1 turn without looping")
    }

    @MainActor
    func testBatchSkipAvoidsIntermediateCaptureOnClickThenTextThenPressReturn() async throws {
        let captureCount = ThreadSafeBox<Int>(0)
        let sleepDurations = ThreadSafeBox<[UInt64]>([])
        let clicked = ThreadSafeBox<Int>(0)
        let typed = ThreadSafeBox<[String]>([])
        let pressed = ThreadSafeBox<[String]>([])

        let frame = try makeCapturedFrame(width: 1000, height: 600, screenWidth: 1000, screenHeight: 600, thumbByte: 120)
        let transport = RecordingMockTransport()
        let cfg = EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"])
        let session = AgentSession(
            state: AppState(),
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameHook: { _ in
                captureCount.withLock { $0 += 1 }
                return frame
            },
            dockCheckHook: { _ in false },
            clickActionHook: { _, _, _, _ in
                clicked.withLock { $0 += 1 }
            },
            moveActionHook: { _ in },
            frontmostAppHook: { ("Safari", "com.apple.Safari", 9001) },
            textActionHook: { text in
                typed.withLock { $0.append(text) }
                return (true, nil)
            },
            pressKeysActionHook: { keys, _ in
                pressed.withLock { $0.append(keys) }
                return true
            },
            postActionSleepHook: { ns in
                sleepDurations.withLock { $0.append(ns) }
            }
        )

        // Seed initial frame (1 capture)
        session.submitTextPrompt("在搜索框输入测试并提交")
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 1 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let capturesBeforeBatch = captureCount.withLock { $0 }

        // Batched `move` + `click` + `text` + `press return` skips intermediate 100ms captures,
        // capturing fresh post-action screenshot ONCE after final `press return`!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 0.5,0.1\nclick\ntext hello\npress return\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 2 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        XCTAssertEqual(clicked.withLock { $0 }, 1)
        XCTAssertEqual(typed.withLock { $0 }, ["hello"])
        XCTAssertEqual(pressed.withLock { $0 }, ["return"])
        XCTAssertEqual(captureCount.withLock { $0 } - capturesBeforeBatch, 1, "move + click + text + press return must capture only ONCE at batch end")
        XCTAssertEqual(
            sleepDurations.withLock { $0 },
            [AgentSession.batchFocusSettleNs, AgentSession.batchFocusSettleNs, AgentSession.fastPostActionSettleNs],
            "move skips sleep before click, click and text before press return use 25ms settle, followed by 100ms post-action settle"
        )
        let cont = (await transport.userTexts)[1].text
        XCTAssertTrue(cont.contains("\"batch_capture_skipped\":true"))
    }

    @MainActor
    func testB7StreamingSayTokenByTokenWithBreathingCursorAndObservationSuppression() async throws {
        // 1. Parser streams unescaped chunks live mid-line and emits final `.say` on `\n`
        var parser = SkydiveWireStreamParser()
        XCTAssertEqual(parser.feed("say \""), [])
        XCTAssertEqual(parser.feed("周四有"), [.sayDelta("周四有")])
        XCTAssertEqual(parser.feed("两场会\\"), [.sayDelta("两场会")]) // holds trailing `\` until `n` arrives
        XCTAssertEqual(parser.feed("n- 10:00"), [.sayDelta("\n- 10:00")])
        XCTAssertEqual(parser.feed("\" color=cyan\n"), [
            SkydiveWireStreamParser.parseLine("say \"周四有两场会\\n- 10:00\" color=cyan")!
        ])

        // 2. End-to-end AgentSession streams live deltas into AppState with `isStreamingAnswer == true`,
        // applies trailing `color=cyan` cleanly without duplicating text, and clears `isStreamingAnswer` on completion.
        let state = AppState()
        let transport = RecordingMockTransport()
        let session = AgentSession(
            state: state,
            config: EnvConfig(values: [:]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false)
        )

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("say \"你好"))
        XCTAssertTrue(state.isStreamingAnswer)
        XCTAssertTrue(state.showAnswerPlatter)
        XCTAssertEqual(state.streamingAnswer, "你好")

        session.dispatchEventForTesting(.assistantTextDelta("，世界\\n- OK\" color=cyan\ndone\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<40 {
            if state.answerTextColor == "cyan" && !state.isStreamingAnswer { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertFalse(state.isStreamingAnswer)
        XCTAssertEqual(state.answerTextColor, "cyan")
        XCTAssertEqual(state.streamingAnswer, "你好，世界\n- OK", "Final styled say must NOT duplicate streamed deltas")

        // 3. Observation-tool suppression still clears & hides any mid-stream `sayDelta` when `open_app` runs in the same response!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("say \"正在打开"))
        XCTAssertTrue(state.isStreamingAnswer)
        session.dispatchEventForTesting(.assistantTextDelta("…\"\nopen_app \"Safari\"\ndone\n"))
        XCTAssertFalse(state.isStreamingAnswer)
        XCTAssertFalse(state.showAnswerPlatter)
        XCTAssertEqual(state.streamingAnswer, "")
    }

    @MainActor
    func testB8SpeculativeVoiceAppPreSwitchMatchesReversibleCuesBlocksNegationsAndAttachesSwitchedFrame() async throws {
        // 1. Pure cue matching (positive reversible CN/EN + negative/destructive rejections)
        XCTAssertEqual(AgentSession.matchSpeculativeAppSwitchCue("打开 Teams"), "Microsoft Teams")
        XCTAssertEqual(AgentSession.matchSpeculativeAppSwitchCue("帮我打开 Chrome 看看"), "Google Chrome")
        XCTAssertEqual(AgentSession.matchSpeculativeAppSwitchCue("切到 Calendar"), "Calendar")
        XCTAssertEqual(AgentSession.matchSpeculativeAppSwitchCue("open FaceTime"), "FaceTime")
        XCTAssertNil(AgentSession.matchSpeculativeAppSwitchCue("不要打开 Teams"))
        XCTAssertNil(AgentSession.matchSpeculativeAppSwitchCue("别切到 Chrome"))
        XCTAssertNil(AgentSession.matchSpeculativeAppSwitchCue("关掉 Teams"))
        XCTAssertNil(AgentSession.matchSpeculativeAppSwitchCue("退出 Safari"))
        XCTAssertNil(AgentSession.matchSpeculativeAppSwitchCue("删掉这个日历"))
        XCTAssertNil(AgentSession.matchSpeculativeAppSwitchCue("don't open Chrome"))

        // 2. Partial voice transcript activates target app ONCE per utterance, captures fresh switched frame,
        // and final transcript delivers switched target app + switched screenshot directly to Responses!
        let activatedApps = ThreadSafeBox<[String]>([])
        let switchedFrame = try makeCapturedFrame(width: 800, height: 500, r: 40, g: 160, b: 240, thumbByte: 199)
        let initialFrame = try makeCapturedFrame(width: 800, height: 500, r: 240, g: 240, b: 240, thumbByte: 10)
        let currentApp = ThreadSafeBox<(String, String, pid_t)>(("Finder", "com.apple.finder", 100))
        let transport = RecordingMockTransport()
        let state = AppState()

        let session = AgentSession(
            state: state,
            config: EnvConfig(values: [:]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            captureFrameHook: { _ in
                currentApp.withLock { $0.0 } == "Microsoft Teams" ? switchedFrame : initialFrame
            },
            frontmostAppHook: { currentApp.withLock { $0 } },
            postActionSleepHook: { _ in },
            speculativeAppActivateHook: { appName in
                activatedApps.withLock { $0.append(appName) }
                currentApp.withLock { $0 = (appName, "com.microsoft.teams2", 555) }
                return AppIdentity(name: appName, bundleID: "com.microsoft.teams2", pid: 555)
            }
        )

        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("打开 Teams", isFinal: false))
        // Repeated partial updates in same utterance MUST NOT re-trigger activation
        session.dispatchEventForTesting(.userTranscript("打开 Teams 看周四日程", isFinal: false))
        XCTAssertEqual(activatedApps.withLock { $0 }, ["Microsoft Teams"])

        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.userTranscript("打开 Teams 看周四日程", isFinal: true))
        for _ in 0..<60 {
            if !(await transport.userTexts).isEmpty { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        let sentList = await transport.userTexts
        let sent = try XCTUnwrap(sentList.first)
        XCTAssertTrue(sent.text.contains("[Frontmost app: Microsoft Teams]"), "Final turn must carry pre-switched target app: \(sent.text)")
        XCTAssertEqual(sent.attachedJPEG, switchedFrame.jpegData, "Final turn must attach fresh pre-switched target window screenshot")
    }

    @MainActor
    func testB9PointByPointLiveStreamingDrawShapePolylineUpsertsInPlaceWithoutDuplication() async throws {
        let state = AppState()
        let transport = RecordingMockTransport()
        let session = AgentSession(
            state: state,
            config: EnvConfig(values: [:]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false)
        )

        session.dispatchEventForTesting(.responseCreated)

        // Chunk 1: first 2 complete point pairs -> immediately draws live polyline with 2 points
        session.dispatchEventForTesting(.assistantTextDelta("draw_shape polyline points=\"0.2,0.5;0.4,0.3;0."))
        XCTAssertEqual(state.drawnShapes.count, 1, "First 2 complete point pairs must appear live immediately")
        let streamingID = state.drawnShapes[0].id
        XCTAssertEqual(state.drawnShapes[0].points?.count, 2)

        // Chunk 2: 3rd & 4th point pairs arrive -> updates SAME shape UUID in place (zero duplicate shape!)
        session.dispatchEventForTesting(.assistantTextDelta("6,0.4;0.8,0.2;"))
        XCTAssertEqual(state.drawnShapes.count, 1)
        XCTAssertEqual(state.drawnShapes[0].id, streamingID)
        XCTAssertEqual(state.drawnShapes[0].points?.count, 4)

        // Chunk 3: closing quote + trailing style flags (`color=pink closed=true fill_opacity=0.25`) + `\n` ->
        // finalizes SAME shape UUID with trailing attributes applied!
        session.dispatchEventForTesting(.assistantTextDelta("0.5,0.6\" color=pink closed=true fill_opacity=0.25\ndone\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<40 {
            if state.drawnShapes.first?.points?.count == 5 && state.drawnShapes.first?.closed == true { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        XCTAssertEqual(state.drawnShapes.count, 1, "Finalized polyline must replace streaming shape in place without duplicating")
        XCTAssertEqual(state.drawnShapes[0].id, streamingID)
        XCTAssertEqual(state.drawnShapes[0].points?.count, 5)
        XCTAssertTrue(state.drawnShapes[0].closed)
        XCTAssertEqual(state.drawnShapes[0].color.name, "pink")
        XCTAssertEqual(state.drawnShapes[0].fillOpacity, 0.25, accuracy: 1e-4)
    }

    @MainActor
    func testSmartWaitEarlyExitTimeoutAndRedundantWaitAfterOpenApp() async throws {
        // Verify prompt explicitly instructs not to follow open_app with wait
        let wirePrompt = SkydiveWire.wireSystemPromptSection()
        XCTAssertTrue(wirePrompt.contains("NEVER follow `open_app` with `wait`"))

        let baseFrame = try makeCapturedFrame(width: 800, height: 500, r: 80, g: 80, b: 80, thumbByte: 60)
        let changedFrame = try makeCapturedFrame(width: 800, height: 500, r: 230, g: 240, b: 250, thumbByte: 210)

        // 1. Early-exit: screen changes on the 2nd 100ms tick during `wait 1000` -> wakes early (`early_exit == true`, `waited < 0.5`)
        let earlyExitProbeIndex = ThreadSafeBox<Int>(0)
        let earlyExitFreshFlags = ThreadSafeBox<[Bool]>([])
        let earlyExitSleeps = ThreadSafeBox<[UInt64]>([])
        let transport1 = RecordingMockTransport()
        let session1 = AgentSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport1,
            telemetry: TelemetryLogger(enabledOverride: false),
            captureFrameHook: { fresh in
                let idx = earlyExitProbeIndex.withLock { i -> Int in
                    i += 1
                    return i
                }
                earlyExitFreshFlags.withLock { $0.append(fresh) }
                // Call 1 = initial turn frame (base); Call 2 = tick 1 probe (base); Call 3 = tick 2 probe (changed!); Call 4 = final fresh frame (changed)
                return idx >= 3 ? changedFrame : baseFrame
            },
            frontmostAppHook: { ("Microsoft Teams", "com.microsoft.teams2", 101) },
            postActionSleepHook: { ns in earlyExitSleeps.withLock { $0.append(ns) } }
        )

        session1.submitTextPrompt("等下拉框出现")
        for _ in 0..<60 {
            if (await transport1.userTexts).count >= 1 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        session1.dispatchEventForTesting(.responseCreated)
        session1.dispatchEventForTesting(.assistantTextDelta("wait 1000\n"))
        session1.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport1.userTexts).count >= 2 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        let earlyText = (await transport1.userTexts)[1].text
        XCTAssertTrue(earlyText.contains("\"early_exit\":true"), "wait 1000 must early-exit when tick 2 changes: \(earlyText)")
        XCTAssertTrue(earlyText.contains("\"screen_changed\":true"), "Expected screen_changed=true: \(earlyText)")
        XCTAssertTrue(earlyText.contains("\"requested_wait\":1"), "Expected requested_wait=1: \(earlyText)")
        XCTAssertTrue(earlyText.contains("\"waited\":0.25"), "2x100ms ticks + 50ms settle = 0.25s (< 0.5s): \(earlyText)")
        // Tick 1 & tick 2 used low-overhead `fresh: false`, followed by crisp `fresh: true` final capture
        XCTAssertEqual(earlyExitFreshFlags.withLock { Array($0.dropFirst()) }, [false, false, true])
        XCTAssertEqual(earlyExitSleeps.withLock { $0 }, [100_000_000, 100_000_000, 50_000_000])

        // 2. Full timeout: screen never changes during `wait 1000` -> waits full 1.0s and returns `early_exit == false`
        let timeoutSleeps = ThreadSafeBox<[UInt64]>([])
        let transport2 = RecordingMockTransport()
        let session2 = AgentSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport2,
            telemetry: TelemetryLogger(enabledOverride: false),
            captureFrameHook: { _ in baseFrame },
            frontmostAppHook: { ("Microsoft Teams", "com.microsoft.teams2", 101) },
            postActionSleepHook: { ns in timeoutSleeps.withLock { $0.append(ns) } }
        )

        session2.submitTextPrompt("等一秒看看")
        for _ in 0..<60 {
            if (await transport2.userTexts).count >= 1 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        session2.dispatchEventForTesting(.responseCreated)
        session2.dispatchEventForTesting(.assistantTextDelta("wait 1000\n"))
        session2.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport2.userTexts).count >= 2 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        let timeoutText = (await transport2.userTexts)[1].text
        XCTAssertTrue(timeoutText.contains("\"early_exit\":false"), "Unchanged wait must exit with early_exit=false: \(timeoutText)")
        XCTAssertTrue(timeoutText.contains("\"screen_changed\":false"), "Unchanged wait must report screen_changed=false: \(timeoutText)")
        XCTAssertTrue(timeoutText.contains("\"waited\":1"), "Unchanged wait must reach full 1.0s cap: \(timeoutText)")
        XCTAssertEqual(timeoutSleeps.withLock { $0.count }, 10)

        // 3a. Redundant `wait 1000` right after `open_app` that switched foreground & changed screen -> skipped in 0ms!
        let openSwitchCaptureCount = ThreadSafeBox<Int>(0)
        let openSwitchSleeps = ThreadSafeBox<[UInt64]>([])
        let transport3 = RecordingMockTransport()
        let session3 = AgentSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport3,
            telemetry: TelemetryLogger(enabledOverride: false),
            captureFrameHook: { _ in
                let n = openSwitchCaptureCount.withLock { c -> Int in c += 1; return c }
                return n == 1 ? baseFrame : changedFrame
            },
            frontmostAppHook: { ("Finder", "com.apple.finder", 100) },
            openAppHook: { app in .success("Opened \(app)") },
            listWindowsHook: { [] },
            postActionSleepHook: { ns in openSwitchSleeps.withLock { $0.append(ns) } }
        )

        session3.submitTextPrompt("打开 Teams")
        for _ in 0..<60 {
            if (await transport3.userTexts).count >= 1 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        session3.dispatchEventForTesting(.responseCreated)
        session3.dispatchEventForTesting(.assistantTextDelta("open_app \"Microsoft Teams\"\nwait 1000\n"))
        session3.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport3.userTexts).count >= 2 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        let skippedText = (await transport3.userTexts)[1].text
        XCTAssertTrue(skippedText.contains("\"skipped_redundant_wait\":true"), "wait after changed open_app must be skipped: \(skippedText)")
        XCTAssertTrue(skippedText.contains("\"waited\":0"), "Skipped wait must record 0s waited: \(skippedText)")
        // Only the single 280ms open_app window-transition settle occurred; 0 sleeps for the redundant wait!
        XCTAssertEqual(openSwitchSleeps.withLock { $0 }, [280_000_000])

        // 3b. `wait 1000` right after an unchanged `open_app` (screen_changed == false) is capped to <= 250ms (`capped_after_open_app: true`)
        let cappedSleeps = ThreadSafeBox<[UInt64]>([])
        let transport4 = RecordingMockTransport()
        let session4 = AgentSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport4,
            telemetry: TelemetryLogger(enabledOverride: false),
            captureFrameHook: { _ in baseFrame },
            frontmostAppHook: { ("Finder", "com.apple.finder", 100) },
            openAppHook: { app in .success("Opened \(app)") },
            listWindowsHook: { [] },
            postActionSleepHook: { ns in cappedSleeps.withLock { $0.append(ns) } }
        )

        session4.submitTextPrompt("打开 Photo Booth")
        for _ in 0..<60 {
            if (await transport4.userTexts).count >= 1 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        session4.dispatchEventForTesting(.responseCreated)
        session4.dispatchEventForTesting(.assistantTextDelta("open_app \"Photo Booth\"\nwait 1000\n"))
        session4.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport4.userTexts).count >= 2 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        let cappedText = (await transport4.userTexts)[1].text
        XCTAssertTrue(cappedText.contains("\"capped_after_open_app\":true"), "wait after unchanged open_app must be capped: \(cappedText)")
        XCTAssertTrue(cappedText.contains("\"waited\":0.25"), "Capped wait must stop at 0.25s instead of 1.0s: \(cappedText)")
        XCTAssertEqual(cappedSleeps.withLock { $0 }, [280_000_000, 100_000_000, 100_000_000, 50_000_000])
    }

    @MainActor
    func testGoldenPrimitivesClickScreenChangeGuardLabelPixelsGroupTransformsClearSymbolicHotkeyHoldReleaseAndSayQuotes() async throws {
        // 1. P1-3: Relative +dx/-dy tokens preserved through parseMove (both space and comma separated), while click rejects coordinates
        if case .tool(_, "move", "move", let moveJSON) = SkydiveWireStreamParser.parseLine("move +20 -15") {
            let args = try parseJSONObject(moveJSON)
            XCTAssertEqual(args["x"] as? String, "+20", "Relative +20 must stay a String token")
            XCTAssertEqual(args["y"] as? String, "-15", "Relative -15 must stay a String token")
            let spec = try XCTUnwrap(AgentSession.parseCoordinateSpec(args: args))
            XCTAssertEqual(spec, CoordinateSpec(x: .relative(20), y: .relative(-15)))
        } else {
            XCTFail("Expected move +20 -15 to parse as move tool")
        }
        if case .tool(_, "move", "move", let moveCommaRelJSON) = SkydiveWireStreamParser.parseLine("move +10,-5 600") {
            let args = try parseJSONObject(moveCommaRelJSON)
            let spec = try XCTUnwrap(AgentSession.parseCoordinateSpec(args: args))
            XCTAssertEqual(spec, CoordinateSpec(x: .relative(10), y: .relative(-5)))
            XCTAssertEqual(args["speed"] as? Double, 600)
        } else {
            XCTFail("Expected move +10,-5 600 to parse as move tool")
        }
        if case .tool(_, "click", "click", let clickErrJSON) = SkydiveWireStreamParser.parseLine("click +10 -5") {
            let args = try parseJSONObject(clickErrJSON)
            XCTAssertNotNil(args["error"], "click with coordinates must carry structured error")
        } else {
            XCTFail("Expected click +10 -5 to emit structured error tool call")
        }

        // 2. P1-4a: Stray trailing double quote cleanup in parseSay & prose fallback
        XCTAssertEqual(SkydiveWireStreamParser.parseLine("say 已标记取消。\""), .say("已标记取消。"))
        XCTAssertEqual(SkydiveWireStreamParser.parseLine("- 第二场已标记取消。\""), .say("第二场已标记取消。"))
        XCTAssertEqual(
            SkydiveWireStreamParser.parseLine("say \"会议：\\n- 10:00 \"Standup\"\\n- 14:00 评审\""),
            .say("会议：\n- 10:00 \"Standup\"\n- 14:00 评审")
        )
        // P1-4b: Default Smart-Turn probe silence raised to 340ms
        XCTAssertEqual(ClientEnergyVAD.Configuration.default.smartTurnProbeSilenceMs, 340)

        // 3. End-to-end AgentSession test for P0-6, P0-3, P0-7, P1-1, P1-2
        let frame1280 = try makeCapturedFrame(width: 1280, height: 720, screenWidth: 1280, screenHeight: 720, r: 80, g: 80, b: 80, thumbByte: 60)
        let changed1280 = try makeCapturedFrame(width: 1280, height: 720, screenWidth: 1280, screenHeight: 720, r: 230, g: 240, b: 250, thumbByte: 210)
        let captureIdx = ThreadSafeBox<Int>(0)
        let symbolicCalls = ThreadSafeBox<[String]>([])
        let heldSet = ThreadSafeBox<[String]>([])
        let typedTexts = ThreadSafeBox<[String]>([])
        let state = AppState()
        let transport = RecordingMockTransport()

        let session = AgentSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            captureFrameHook: { _ in
                let i = captureIdx.withLock { n -> Int in n += 1; return n }
                return i == 1 ? frame1280 : changed1280
            },
            dockCheckHook: { _ in false },
            clickActionHook: { _, _, _, _ in },
            moveActionHook: { _ in },
            frontmostAppHook: { ("Microsoft Teams", "com.microsoft.teams2", 500) },
            textActionHook: { text in
                typedTexts.withLock { $0.append(text) }
                return (true, nil)
            },
            postActionSleepHook: { _ in },
            symbolicShortcutHook: { name in
                symbolicCalls.withLock { $0.append(name) }
                return (true, "executed \(name)")
            },
            holdInputHook: { target, _ in
                heldSet.withLock { $0.append("modifier:\(target)") }
                return (true, "Holding \(target)")
            },
            releaseInputHook: { target in
                let count = heldSet.withLock { arr -> Int in
                    if target == "all" {
                        let c = arr.count
                        arr.removeAll()
                        return c
                    }
                    let before = arr.count
                    arr.removeAll { $0.hasSuffix(target) }
                    return before - arr.count
                }
                return (true, count, "Released \(count)")
            },
            heldInputsSnapshotHook: { heldSet.withLock { $0 } }
        )

        // Seed 1280x720 frame
        session.submitTextPrompt("点周四标签看日程")
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 1 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        // P0-6: `move` + `click` with `screen_changed == true` + premature `say` + `done` MUST suppress `say`/`done` and force continuation!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 420,180\nclick\nsay \"看不到周四会议\"\ndone\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 2 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertFalse(state.showAnswerPlatter, "click with screen_changed=true must suppress premature say")
        XCTAssertEqual(state.streamingAnswer, "")
        let contAfterClick = (await transport.userTexts)[1]
        XCTAssertFalse(contAfterClick.attachedImages.isEmpty, "P0-6 forced continuation must send post-click screenshot")

        // P0-3: `label` with pixel coordinates `(650, 205)` on 1280x720 frame normalizes accurately via referenceSize!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("label 650,205 white style title2 emphasized id ethan : Ethan 0\ndone\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<40 {
            if state.floatingLabels.count == 1 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let lbl = try XCTUnwrap(state.floatingLabels.first)
        XCTAssertEqual(lbl.x, 650.0 / 1280.0, accuracy: 0.002)
        XCTAssertEqual(lbl.y, 205.0 / 720.0, accuracy: 0.002)
        XCTAssertEqual(lbl.fontStyle, .title2)
        XCTAssertTrue(lbl.emphasized)
        XCTAssertEqual(lbl.backing, .off)

        // P0-7: `draw_shape` group=flower & group=circle -> `move_shapes` moves ONLY flower -> overlay context lists groups -> unified `clear`
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta(
            """
            draw_shape circle 300 300 40 group=flower color=pink
            draw_shape circle 800 300 40 group=circle color=cyan
            move_shapes 150 -50 group=flower
            done

            """
        ))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<50 {
            if state.drawnShapes.count == 2 && (state.drawnShapes[0].center?.x ?? 0) > 400 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertEqual(state.drawnShapes.count, 2)
        XCTAssertEqual(state.drawnShapes[0].group, "flower")
        XCTAssertEqual(state.drawnShapes[1].group, "circle")
        XCTAssertEqual(state.drawnShapes[0].center?.x ?? 0, 450, accuracy: 2.0, "flower group must translate +150px")
        XCTAssertEqual(state.drawnShapes[0].center?.y ?? 0, 250, accuracy: 2.0, "flower group must translate -50px")
        XCTAssertEqual(state.drawnShapes[1].center?.x ?? 0, 800, accuracy: 2.0, "circle group must NOT move when moving flower")
        let overlayHint = session.buildVisibleOverlayContext()
        XCTAssertTrue(overlayHint.contains("(groups: flower, circle)"), "Visible overlay context must expose shape groups: \(overlayHint)")

        // Unified `clear flower` removes ONLY flower shapes, keeping circle and ethan label intact!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("clear flower\ndone\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<40 {
            if state.drawnShapes.count == 1 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertEqual(state.drawnShapes.count, 1)
        XCTAssertEqual(state.drawnShapes[0].group, "circle")
        XCTAssertEqual(state.floatingLabels.count, 1)

        // Unified `clear shapes` clears remaining shapes while keeping floating labels!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("clear shapes\ndone\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<40 {
            if state.drawnShapes.isEmpty { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertTrue(state.drawnShapes.isEmpty)
        XCTAssertEqual(state.floatingLabels.count, 1, "clear shapes must keep floating labels")

        // Unified `clear labels` clears labels!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("clear labels\ndone\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<40 {
            if state.floatingLabels.isEmpty { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertTrue(state.floatingLabels.isEmpty)

        // P1-1: `hotkey show_desktop` routes through SymbolicShortcut and forces continuation
        let countBeforeSym = (await transport.userTexts).count
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("hotkey show_desktop\nsay \"已切桌面\"\ndone\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count > countBeforeSym { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertEqual(symbolicCalls.withLock { $0 }, ["show_desktop"])
        let symCont = (await transport.userTexts)[countBeforeSym].text
        XCTAssertTrue(symCont.contains("\"symbolic_shortcut\":\"show_desktop\""))

        // P1-2: `hold shift` surfaces active held inputs in [WIRE_RESULTS], then `type` safely auto-releases before typing, and `release` clears all
        let countBeforeHold = (await transport.userTexts).count
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("hold shift\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count > countBeforeHold { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let holdCont = (await transport.userTexts)[countBeforeHold].text
        XCTAssertTrue(holdCont.contains("[Held inputs active: modifier:shift"), "WIRE_RESULTS must warn about active held inputs: \(holdCont)")

        // Typing via `text` auto-releases held modifier before typing text
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("text safe\ndone\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if !typedTexts.withLock({ $0 }).isEmpty { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertEqual(typedTexts.withLock { $0 }, ["safe"])
        XCTAssertTrue(heldSet.withLock { $0 }.isEmpty, "text must auto-release held modifiers before typing")

        // Explicit `hold cmd` + `release` round-trip
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("hold cmd\nrelease\ndone\n"))
        session.dispatchEventForTesting(.responseDone)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(heldSet.withLock { $0 }.isEmpty)
    }

    @MainActor
    func testOrthogonalDragBatchHoldMoveMoveReleaseSkipsIntermediateCapturesAndCapturesOnceAtEnd() async throws {
        XCTAssertTrue(AgentSession.shouldSkipIntermediateCapture(for: "move", nextQueuedToolName: "hold"))
        XCTAssertTrue(AgentSession.shouldSkipIntermediateCapture(for: "hold", nextQueuedToolName: "move"))
        XCTAssertTrue(AgentSession.shouldSkipIntermediateCapture(for: "move", nextQueuedToolName: "move"))
        XCTAssertTrue(AgentSession.shouldSkipIntermediateCapture(for: "move", nextQueuedToolName: "release"))
        XCTAssertFalse(AgentSession.shouldSkipIntermediateCapture(for: "release", nextQueuedToolName: nil))

        let frame1280 = try makeCapturedFrame(width: 1280, height: 720, screenWidth: 1280, screenHeight: 720, r: 90, g: 90, b: 90, thumbByte: 60)
        let afterDrop = try makeCapturedFrame(width: 1280, height: 720, screenWidth: 1280, screenHeight: 720, r: 220, g: 230, b: 240, thumbByte: 200)
        let captureCount = ThreadSafeBox<Int>(0)
        let actionLog = ThreadSafeBox<[String]>([])
        let sleepCount = ThreadSafeBox<Int>(0)
        let state = AppState()
        let transport = RecordingMockTransport()

        let session = AgentSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            captureFrameHook: { _ in
                let idx = captureCount.withLock { c -> Int in c += 1; return c }
                return idx == 1 ? frame1280 : afterDrop
            },
            dockCheckHook: { _ in false },
            moveActionWithSpeedHook: { pt, speed in
                let speedSuffix = speed.map { "@\(Int($0))" } ?? ""
                actionLog.withLock { $0.append("move:\(Int(pt.x)),\(Int(pt.y))\(speedSuffix)") }
            },
            frontmostAppHook: { ("Finder", "com.apple.finder", 101) },
            postActionSleepHook: { _ in
                sleepCount.withLock { $0 += 1 }
            },
            holdInputHook: { target, pt in
                let ptDesc = pt.map { "\(Int($0.x)),\(Int($0.y))" } ?? "nil"
                actionLog.withLock { $0.append("hold:\(target)@\(ptDesc)") }
                return (true, "Holding \(target)")
            },
            releaseInputHook: { target in
                actionLog.withLock { $0.append("release:\(target)") }
                return (true, 1, "Released 1")
            },
            heldInputsSnapshotHook: { [] }
        )

        // Seed initial frame (capture #1)
        session.submitTextPrompt("把窗口从左侧曲线拖到右侧")
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 1 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertEqual(captureCount.withLock { $0 }, 1)

        // Decoupled multi-segment orthogonal drag batch: move -> hold left -> move (with explicit speed) -> move -> release
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("""
        move 200,180
        hold left
        move 450,260 500
        move 760,220
        release
        """))
        session.dispatchEventForTesting(.responseDone)

        for _ in 0..<60 {
            if (await transport.userTexts).count >= 2 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        XCTAssertEqual(actionLog.withLock { $0 }, [
            "move:200,180",
            "hold:left@200,180",
            "move:450,260@500",
            "move:760,220",
            "release:all"
        ])
        // Only 1 post-release capture (total 2 including initial seed) and 1 post-release settle sleep!
        XCTAssertEqual(captureCount.withLock { $0 }, 2, "Intermediate move/hold/move steps must skip 100ms captures and capture once after release")
        XCTAssertEqual(sleepCount.withLock { $0 }, 1, "Only final release step should incur the 100ms post-action settle sleep")

        let cont = (await transport.userTexts)[1]
        XCTAssertEqual(cont.attachedImages.count, 1)
        XCTAssertTrue(cont.text.contains("\"batch_capture_skipped\":true"))
    }

    @MainActor
    func testReleaseRejectsArgumentsAndPressRejectsHeldKeyInAgentSession() async throws {
        // Parse check: bare `release` has empty args; `release shift` carries unexpected_args for structured error reporting
        let bareRelease = try XCTUnwrap(SkydiveWireStreamParser.parseLine("release")?.toolCall)
        XCTAssertEqual(bareRelease.toolName, "release")
        XCTAssertTrue(bareRelease.args.isEmpty)

        let badRelease = try XCTUnwrap(SkydiveWireStreamParser.parseLine("release shift")?.toolCall)
        XCTAssertEqual(badRelease.toolName, "release")
        XCTAssertEqual(badRelease.args["unexpected_args"] as? String, "shift")

        let frame1280 = try makeCapturedFrame(width: 1280, height: 720, screenWidth: 1280, screenHeight: 720, r: 100, g: 100, b: 100, thumbByte: 80)
        let held = ThreadSafeBox<[String]>([])
        let pressCalls = ThreadSafeBox<[String]>([])
        let state = AppState()
        let transport = RecordingMockTransport()

        let session = AgentSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            captureFrameHook: { _ in frame1280 },
            frontmostAppHook: { ("Safari", "com.apple.Safari", 200) },
            pressKeysActionHook: { keys, _ in
                pressCalls.withLock { $0.append(keys) }
                return true
            },
            postActionSleepHook: { _ in },
            holdInputHook: { target, _ in
                guard let parsed = DesktopActions.parseHoldTarget(target) else {
                    return (false, "Unsupported hold target '\(target)'")
                }
                let already = held.withLock { arr -> Bool in
                    if arr.contains(parsed.displayName) { return true }
                    arr.append(parsed.displayName)
                    return false
                }
                if already {
                    return (false, "\(parsed.displayName) is already held. Use release before holding it again.")
                }
                return (true, "Holding \(parsed.displayName)")
            },
            releaseInputHook: { _ in
                let count = held.withLock { arr -> Int in
                    let c = arr.count
                    arr.removeAll()
                    return c
                }
                return (true, count, "Released \(count) held input(s)")
            },
            heldInputsSnapshotHook: { held.withLock { $0 } }
        )

        // 1. Hold `space`
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("hold space\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 1 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertEqual(held.withLock { $0 }, ["key:space"])

        // 2. `press space` while held -> rejected without invoking pressKeysActionHook
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press space\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 2 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let pressErrText = (await transport.userTexts)[1].text
        XCTAssertTrue(pressErrText.contains("space is already held. Use release before tapping it."), "Expected held-key rejection, got: \(pressErrText)")
        XCTAssertTrue(pressCalls.withLock { $0 }.isEmpty, "pressKeysActionHook must not fire for a held key")

        // 3. `release space` (with argument) -> rejected with exact Skydive error and preserves held state
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("release space\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 3 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let badReleaseText = (await transport.userTexts)[2].text
        XCTAssertTrue(badReleaseText.contains("release takes no arguments and clears all holds."), "Expected argumentless release error, got: \(badReleaseText)")
        XCTAssertEqual(held.withLock { $0 }, ["key:space"], "Rejected release with arguments must leave holds untouched")

        // 4. Bare `release` -> clears all holds cleanly
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("release\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 4 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertTrue(held.withLock { $0 }.isEmpty, "Bare `release` must clear all holds")
    }
}

