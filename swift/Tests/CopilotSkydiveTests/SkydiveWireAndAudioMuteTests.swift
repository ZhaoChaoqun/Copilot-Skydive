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
        let triggerResponse: Bool
    }

    private struct RecordedToolOutput: Sendable {
        let callID: String
        let outputJSON: String
        let attachedJPEG: Data?
        let triggerResponse: Bool
    }

    private actor RecordingMockTransport: RealtimeTransport {
        nonisolated var supportsItemDelete: Bool { true }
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
        func sendContextHint(_ text: String) async throws {}

        func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
            userTexts.append(RecordedUserText(text: text, attachedJPEG: attachedJPEG, triggerResponse: triggerResponse))
        }

        func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
        func sendScreenAttachment(_ jpeg: Data, caption: String, detail: VisionImageDetail) async throws {}

        func sendToolOutput(callID: String, outputJSON: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
            toolOutputs.append(RecordedToolOutput(
                callID: callID,
                outputJSON: outputJSON,
                attachedJPEG: attachedJPEG,
                triggerResponse: triggerResponse
            ))
        }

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

    func testEnvConfigDefaultsAndProtocolAliases() {
        // Default backend is responses-direct -> defaults to .wire
        let defaults = EnvConfig(values: [:])
        XCTAssertEqual(defaults.commandProtocol, .wire)
        XCTAssertTrue(defaults.pointerMarkerEnabled)

        // VoiceLive backend defaults to .functionCall
        let voiceLiveDefaults = EnvConfig(values: ["SKYDIVE_BACKEND": "voicelive"])
        XCTAssertEqual(voiceLiveDefaults.commandProtocol, .functionCall)

        for alias in ["wire", "WIRE", "dsl", "skydive-wire", "skydive_wire"] {
            let cfg = EnvConfig(values: ["SKYDIVE_BACKEND": "voicelive", "SKYDIVE_COMMAND_PROTOCOL": alias])
            XCTAssertEqual(cfg.commandProtocol, .wire, "Expected .wire for alias \(alias)")
        }

        for alias in ["function_call", "fc", "tools", "FUNCTION_CALL", "unknown-value"] {
            let cfg = EnvConfig(values: ["SKYDIVE_COMMAND_PROTOCOL": alias])
            XCTAssertEqual(cfg.commandProtocol, .functionCall, "Expected .functionCall for alias \(alias)")
        }

        XCTAssertFalse(EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]).pointerMarkerEnabled)
        XCTAssertFalse(EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "false"]).pointerMarkerEnabled)
    }

    func testWireStreamParserCharByCharAndImmediateNewlineEmission() throws {
        var parser = SkydiveWireStreamParser()
        let stream = """
        say "正在切到周四"
        click #12
        click 440 280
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

        // First 3 lines terminated by '\n' MUST emit immediately mid-stream before the final line finishes.
        XCTAssertEqual(emittedAtIndex.count, 3)
        XCTAssertEqual(emittedAtIndex[0].1, .say("正在切到周四"))
        XCTAssertLessThan(emittedAtIndex[0].0, chars.count - 1)

        let cmd1 = try XCTUnwrap(emittedAtIndex[1].1.toolCall)
        XCTAssertEqual(cmd1.toolName, "click")
        XCTAssertEqual(cmd1.args["element_id"] as? Int, 12)

        let cmd2 = try XCTUnwrap(emittedAtIndex[2].1.toolCall)
        XCTAssertEqual(cmd2.toolName, "click")
        XCTAssertEqual(cmd2.args["x"] as? Double, 440)
        XCTAssertEqual(cmd2.args["y"] as? Double, 280)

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
            "- click #12\n",
            "1. click 610 420 button=right count=2 mod=cmd+shift\n",
            "double_click 320 240\n",
            "right_click #7\n",
            "type \"你好，\\\"Copilot\\\"\\n第二行\" submit=true\n",
            "type_submit '会议纪要'\n",
            "hotkey cmd+e\n",
            "press return\n",
            "scroll dy=-400 at=500,300\n",
            "scroll 0 -240\n",
            "drag 100 200 400 500\n",
            "open_app \"Microsoft Teams\"\n",
            "open_url \"https://example.com/calendar\"\n",
            "wait 250\n",
            "inspect_ui \"Microsoft Teams\"\n",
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

        XCTAssertEqual(all.count, 20)

        // 0: click #12
        let c0 = try XCTUnwrap(all[0].toolCall)
        XCTAssertEqual(c0.toolName, "click")
        XCTAssertEqual(c0.args["element_id"] as? Int, 12)

        // 1: click 610 420 button=right count=2 mod=cmd+shift
        let c1 = try XCTUnwrap(all[1].toolCall)
        XCTAssertEqual(c1.toolName, "click")
        XCTAssertEqual(c1.args["x"] as? Double, 610)
        XCTAssertEqual(c1.args["y"] as? Double, 420)
        XCTAssertEqual(c1.args["button"] as? String, "right")
        XCTAssertEqual(c1.args["count"] as? Int, 2)
        XCTAssertEqual(c1.args["modifiers"] as? [String], ["cmd", "shift"])

        // 2: double_click 320 240
        let c2 = try XCTUnwrap(all[2].toolCall)
        XCTAssertEqual(c2.toolName, "click")
        XCTAssertEqual(c2.args["x"] as? Double, 320)
        XCTAssertEqual(c2.args["y"] as? Double, 240)
        XCTAssertEqual(c2.args["count"] as? Int, 2)

        // 3: right_click #7
        let c3 = try XCTUnwrap(all[3].toolCall)
        XCTAssertEqual(c3.toolName, "click")
        XCTAssertEqual(c3.args["element_id"] as? Int, 7)
        XCTAssertEqual(c3.args["button"] as? String, "right")

        // 4: type with Chinese, escaped quotes, \n, submit=true
        let c4 = try XCTUnwrap(all[4].toolCall)
        XCTAssertEqual(c4.toolName, "type_text")
        XCTAssertEqual(c4.args["text"] as? String, "你好，\"Copilot\"\n第二行")
        XCTAssertEqual(c4.args["submit"] as? Bool, true)

        // 5: type_submit '会议纪要'
        let c5 = try XCTUnwrap(all[5].toolCall)
        XCTAssertEqual(c5.toolName, "type_text")
        XCTAssertEqual(c5.args["text"] as? String, "会议纪要")
        XCTAssertEqual(c5.args["submit"] as? Bool, true)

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

        // 10: drag
        let c10 = try XCTUnwrap(all[10].toolCall)
        XCTAssertEqual(c10.toolName, "drag")
        XCTAssertEqual(c10.args["from_x"] as? Double, 100)
        XCTAssertEqual(c10.args["from_y"] as? Double, 200)
        XCTAssertEqual(c10.args["to_x"] as? Double, 400)
        XCTAssertEqual(c10.args["to_y"] as? Double, 500)

        // 11 & 12: open_app, open_url
        let c11 = try XCTUnwrap(all[11].toolCall)
        XCTAssertEqual(c11.toolName, "open_app")
        XCTAssertEqual(c11.args["name"] as? String, "Microsoft Teams")

        let c12 = try XCTUnwrap(all[12].toolCall)
        XCTAssertEqual(c12.toolName, "open_url")
        XCTAssertEqual(c12.args["url"] as? String, "https://example.com/calendar")

        // 13: wait 250 -> 0.25s
        let c13 = try XCTUnwrap(all[13].toolCall)
        XCTAssertEqual(c13.toolName, "wait")
        XCTAssertEqual(c13.args["seconds"] as? Double ?? -1, 0.25, accuracy: 0.001)

        // 14: inspect_ui "Microsoft Teams"
        let c14 = try XCTUnwrap(all[14].toolCall)
        XCTAssertEqual(c14.toolName, "inspect_ui")
        XCTAssertEqual(c14.args["app"] as? String, "Microsoft Teams")

        // 15 & 16: highlight & clear_annotations
        let c15 = try XCTUnwrap(all[15].toolCall)
        XCTAssertEqual(c15.toolName, "highlight")
        XCTAssertEqual(c15.args["x"] as? Double, 320)
        XCTAssertEqual(c15.args["y"] as? Double, 240)
        XCTAssertEqual(c15.args["caption"] as? String, "看这里")

        let c16 = try XCTUnwrap(all[16].toolCall)
        XCTAssertEqual(c16.toolName, "clear_annotations")

        // 17 & 18: say & plain-prose fallback
        XCTAssertEqual(all[17], .say("面向用户的简短中文回复"))
        XCTAssertEqual(all[18], .say("这是一句不带动词前缀的自然语言回复。"))

        // 19: bare done
        XCTAssertEqual(all[19], .done(summary: nil))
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

    // MARK: - 2. RealtimeClient.makeSessionUpdatePayload A/B Schema Comparison

    func testSessionUpdatePayloadWireEliminatesToolSchemasAndShrinksPrompt() throws {
        let fcConfig = EnvConfig(values: ["SKYDIVE_COMMAND_PROTOCOL": "function_call"])
        let wireConfig = EnvConfig(values: ["SKYDIVE_COMMAND_PROTOCOL": "wire"])

        let fcPayload = RealtimeClient.makeSessionUpdatePayload(
            config: fcConfig,
            isVoiceLive: true,
            frontmostBundleID: "com.microsoft.teams2",
            frontmostAppName: "Microsoft Teams"
        )
        let wirePayload = RealtimeClient.makeSessionUpdatePayload(
            config: wireConfig,
            isVoiceLive: true,
            frontmostBundleID: "com.microsoft.teams2",
            frontmostAppName: "Microsoft Teams"
        )

        let fcSession = try XCTUnwrap(fcPayload["session"] as? [String: Any])
        let wireSession = try XCTUnwrap(wirePayload["session"] as? [String: Any])

        // Both always keep modalities=["text"].
        XCTAssertEqual(fcSession["modalities"] as? [String], ["text"])
        XCTAssertEqual(wireSession["modalities"] as? [String], ["text"])

        // Function-call mode exposes the slimmed core toolset and tool_choice="auto".
        let fcTools = try XCTUnwrap(fcSession["tools"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(fcTools.count, 12)
        XCTAssertEqual(fcSession["tool_choice"] as? String, "auto")

        // Wire mode sets tools=[] and omits tool_choice, embedding crisp Skydive-Wire DSL spec.
        let wireTools = try XCTUnwrap(wireSession["tools"] as? [[String: Any]])
        XCTAssertTrue(wireTools.isEmpty)
        XCTAssertNil(wireSession["tool_choice"])

        let wireInstructions = try XCTUnwrap(wireSession["instructions"] as? String)
        XCTAssertTrue(wireInstructions.contains("SKYDIVE-WIRE v1 PROTOCOL"))
        XCTAssertTrue(wireInstructions.contains("click #12"))
        XCTAssertTrue(wireInstructions.contains("done"))

        let fcBytes = try JSONSerialization.data(withJSONObject: fcPayload).count
        let wireBytes = try JSONSerialization.data(withJSONObject: wirePayload).count
        let fcChars = RealtimeClient.schemaAndPromptCharCount(
            config: fcConfig,
            frontmostBundleID: "com.microsoft.teams2",
            frontmostAppName: "Microsoft Teams"
        )
        let wireChars = RealtimeClient.schemaAndPromptCharCount(
            config: wireConfig,
            frontmostBundleID: "com.microsoft.teams2",
            frontmostAppName: "Microsoft Teams"
        )

        let wireSpecChars = SkydiveWire.wireSystemPromptSection().count
        print(String(
            format: "[SkydiveWire A/B] tools: fc=%d vs wire=%d | session.update JSON: fc=%dB vs wire=%dB (-%.1f%%) | schema+prompt chars: fc=%d vs wire=%d (-%.1f%%) | wire DSL spec=%d chars",
            fcTools.count,
            wireTools.count,
            fcBytes,
            wireBytes,
            (1.0 - Double(wireBytes) / Double(fcBytes)) * 100.0,
            fcChars,
            wireChars,
            (1.0 - Double(wireChars) / Double(fcChars)) * 100.0,
            wireSpecChars
        ))

        // Wire payload must be substantially smaller than function_call.
        XCTAssertLessThan(wireBytes, fcBytes, "Expected wire payload (\(wireBytes)B) < function_call (\(fcBytes)B)")
        XCTAssertLessThan(wireChars, fcChars, "Expected wire schema+prompt (\(wireChars) chars) < function_call (\(fcChars) chars)")
    }

    // MARK: - 3. AgentSession Skydive-Wire Mid-Stream Dispatch, Continuation & A/B Telemetry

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
        let store = try TaskStore(inMemory: true)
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
            taskStore: store,
            autoSessionRecording: false,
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
        session.dispatchEventForTesting(.assistantTextDelta("click #12\n"))
        await fulfillment(of: [secondToolExecuted], timeout: 2.0)

        // Raw DSL lines must NEVER leak into user-visible `streamingAnswer`, even if `.assistantTextDone` arrives.
        session.dispatchEventForTesting(.assistantTextDone("say \"正在打开 Teams\"\nopen_app \"Microsoft Teams\"\nclick #12\n"))
        XCTAssertEqual(state.streamingAnswer, "正在打开 Teams")
        XCTAssertFalse(state.streamingAnswer.contains("open_app"))
        XCTAssertFalse(state.streamingAnswer.contains("click"))

        // Tool outputs must NOT use function_call `sendToolOutput` in wire mode.
        let fcOutputs = await transport.toolOutputs
        XCTAssertTrue(fcOutputs.isEmpty)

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
        XCTAssertTrue(continuation.text.contains("click"))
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

    @MainActor
    func testABLatencyWireDispatchesEarlierThanFunctionCallDuringMultiLineStream() async throws {
        // Controlled A/B comparison: model streams 2 commands over ~120ms.
        // In `.wire` mode, command #1 dispatches as soon as line 1's '\n' arrives (~20ms).
        // In `.functionCall` mode, the same turn waits until function_call_arguments.done (~120ms).
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-ab-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let wireLogURL = tmpDir.appendingPathComponent("wire.jsonl")
        let fcLogURL = tmpDir.appendingPathComponent("fc.jsonl")

        let wireCfg = EnvConfig(values: ["SKYDIVE_COMMAND_PROTOCOL": "wire"])
        let fcCfg = EnvConfig(values: ["SKYDIVE_COMMAND_PROTOCOL": "function_call"])

        let wireSession = AgentSession(
            state: AppState(),
            config: wireCfg,
            realtime: RecordingMockTransport(),
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: wireCfg, enabledOverride: true, keepTextOverride: true, saveScreenshotsOverride: false, eventsFileURL: wireLogURL),
            taskStore: try TaskStore(inMemory: true),
            autoSessionRecording: false,
            captureFrameHook: { _ in nil },
            testToolHook: { name, _ in ["ok": true, "tool": name] },
            audioStartHook: {}
        )

        let fcSession = AgentSession(
            state: AppState(),
            config: fcCfg,
            realtime: RecordingMockTransport(),
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: fcCfg, enabledOverride: true, keepTextOverride: true, saveScreenshotsOverride: false, eventsFileURL: fcLogURL),
            taskStore: try TaskStore(inMemory: true),
            autoSessionRecording: false,
            captureFrameHook: { _ in nil },
            testToolHook: { name, _ in ["ok": true, "tool": name] },
            audioStartHook: {}
        )

        // Run A: Skydive-Wire streams line 1 at 20ms, line 2 at 120ms.
        wireSession.dispatchEventForTesting(.responseCreated)
        try await Task.sleep(nanoseconds: 20_000_000)
        wireSession.dispatchEventForTesting(.assistantTextDelta("open_app \"Safari\"\n"))
        try await Task.sleep(nanoseconds: 100_000_000)
        wireSession.dispatchEventForTesting(.assistantTextDelta("done\n"))
        wireSession.dispatchEventForTesting(.responseDone)

        // Run B: Function Call streams JSON args for 120ms before emitting functionCall.done.
        fcSession.dispatchEventForTesting(.responseCreated)
        try await Task.sleep(nanoseconds: 120_000_000)
        fcSession.dispatchEventForTesting(.functionCall(callID: "call_1", name: "open_app", argumentsJSON: #"{"name":"Safari"}"#))
        fcSession.dispatchEventForTesting(.responseDone)

        try await Task.sleep(nanoseconds: 50_000_000)

        let wireEvents = try String(contentsOf: wireLogURL, encoding: .utf8)
            .split(separator: "\n")
            .compactMap { try? parseJSONObject(String($0)) }
        let fcEvents = try String(contentsOf: fcLogURL, encoding: .utf8)
            .split(separator: "\n")
            .compactMap { try? parseJSONObject(String($0)) }

        let wireDispatch = try XCTUnwrap(wireEvents.first(where: { ($0["stage"] as? String) == "first_command_dispatch" }))
        let fcDispatch = try XCTUnwrap(fcEvents.first(where: { ($0["stage"] as? String) == "first_command_dispatch" }))

        let wireMs = try XCTUnwrap(wireDispatch["first_command_dispatch_ms"] as? Double)
        let fcMs = try XCTUnwrap(fcDispatch["first_command_dispatch_ms"] as? Double)
        let wireSchemaChars = try XCTUnwrap(wireDispatch["schema_prompt_chars"] as? Int)
        let fcSchemaChars = try XCTUnwrap(fcDispatch["schema_prompt_chars"] as? Int)

        print(String(
            format: "[SkydiveWire A/B] first_command_dispatch_ms: wire=%.1fms vs function_call=%.1fms (lead=%.1fms)",
            wireMs,
            fcMs,
            fcMs - wireMs
        ))

        XCTAssertLessThan(wireMs, fcMs, "Wire mid-stream dispatch (\(wireMs)ms) must beat function_call (\(fcMs)ms)")
        XCTAssertLessThan(wireSchemaChars, fcSchemaChars)
    }

    // MARK: - 4. PointerMarkerAnnotator & Post-Click Self-Calibration Tests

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
    func testAgentSessionClickAnnotatesOutboundJPEGAndIncludesPointerMarkerHintInBothModes() async throws {
        // Verify BOTH function_call AND wire modes annotate the outbound post-click JPEG copy
        // without mutating latestFrame, and include pointer_marker: "red_crosshair_at_(x,y)".
        for mode in [CommandProtocolMode.functionCall, CommandProtocolMode.wire] {
            let preFrame = try makeCapturedFrame(width: 640, height: 400, screenWidth: 1280, screenHeight: 800, r: 255, g: 255, b: 255, thumbByte: 100)
            let postFrame = try makeCapturedFrame(width: 640, height: 400, screenWidth: 1280, screenHeight: 800, r: 255, g: 255, b: 255, thumbByte: 220)
            let postOriginalBytes = Data(postFrame.jpegData)
            let captureCounter = ThreadSafeBox<Int>(0)

            let transport = RecordingMockTransport()
            let cfg = EnvConfig(values: [
                "SKYDIVE_COMMAND_PROTOCOL": mode.rawValue,
                "SKYDIVE_POINTER_MARKER": "1",
            ])
            let clickFired = expectation(description: "click executed in \(mode.rawValue)")

            let session = AgentSession(
                state: AppState(),
                config: cfg,
                realtime: transport,
                audio: AudioCaptureEngine(),
                telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
                taskStore: try TaskStore(inMemory: true),
                actionGate: ActionGate(),
                autoSessionRecording: false,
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
                frontmostAppHook: { (name: "Microsoft Teams", bundleID: "com.microsoft.teams2", pid: 4242) },
                activeWindowHook: { _ in CGRect(x: 0, y: 0, width: 1280, height: 800) }
            )

            session.dispatchEventForTesting(.responseCreated)
            if mode == .functionCall {
                session.dispatchEventForTesting(.functionCall(callID: "call_click_1", name: "click", argumentsJSON: #"{"x":220,"y":140}"#))
            } else {
                session.dispatchEventForTesting(.assistantTextDelta("click 220 140\n"))
            }

            await fulfillment(of: [clickFired], timeout: 3.0)
            session.dispatchEventForTesting(.responseDone)

            // Wait for outbound payload to be recorded on transport.
            for _ in 0..<60 {
                if mode == .functionCall {
                    if !(await transport.toolOutputs).isEmpty { break }
                } else {
                    if !(await transport.userTexts).isEmpty { break }
                }
                try await Task.sleep(nanoseconds: 20_000_000)
            }

            let outboundJPEG: Data
            let outboundText: String
            if mode == .functionCall {
                let outputs = await transport.toolOutputs
                let rec = try XCTUnwrap(outputs.first)
                outboundJPEG = try XCTUnwrap(rec.attachedJPEG)
                outboundText = rec.outputJSON
            } else {
                let texts = await transport.userTexts
                let rec = try XCTUnwrap(texts.first)
                outboundJPEG = try XCTUnwrap(rec.attachedJPEG)
                outboundText = rec.text
            }

            // 1. Outbound result includes exact pointer_marker hint.
            XCTAssertTrue(
                outboundText.contains("red_crosshair_at_(440,280)"),
                "Expected pointer_marker hint in \(mode.rawValue) output: \(outboundText)"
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
            XCTAssertGreaterThan(redPixels, 80, "Expected red crosshair at image (220,140) in \(mode.rawValue) mode")
        }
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
            taskStore: try TaskStore(inMemory: true),
            actionGate: ActionGate(),
            autoSessionRecording: false,
            captureFrameHook: { _ in freshFrame },
            audioStartHook: {},
            frontmostAppHook: { (name: "Microsoft Teams", bundleID: "com.microsoft.teams2", pid: 7777) },
            inspectUIHook: { _, _, _ in
                [UIElementInfo(id: 1, role: "AXButton", label: "Search", value: "", frame: CGRect(x: 120, y: 80, width: 100, height: 32))]
            }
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

        // Response 2: `inspect_ui` + premature `done` in the SAME response.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("inspect_ui\ndone \"提前结束控件\"\n"))
        session.dispatchEventForTesting(.responseDone)

        for _ in 0..<60 {
            if (await transport.userTexts).count >= 2 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let continuationsAfterInspect = await transport.userTexts
        XCTAssertEqual(continuationsAfterInspect.count, 2, "inspect_ui + done must ignore done and dispatch [WIRE_RESULTS] continuation")
        XCTAssertTrue(continuationsAfterInspect[1].text.contains("inspect_ui"))
        XCTAssertNotNil(continuationsAfterInspect[1].attachedJPEG)
        XCTAssertFalse(state.streamingAnswer.contains("提前结束控件"), "Premature done summary must NOT surface to HUD")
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
        XCTAssertTrue(wireSpec.contains("see_screen"))
        XCTAssertTrue(wireSpec.contains("zoom x y w h"))
        XCTAssertTrue(wireSpec.contains("inspect_ui"))
        XCTAssertTrue(wireSpec.contains("NEVER emit `done` in the same response as `see_screen`, `zoom`, `inspect_ui`, `wait`, `read_memory`, or `task_list`"))
        XCTAssertTrue(wireSpec.contains("NEVER emit `see_screen` immediately after `open_app`, `wait`, or another action"))
        XCTAssertTrue(wireSpec.contains("For overview queries (calendars, lists, tables)"))
        XCTAssertTrue(wireSpec.contains("one `- ` bullet per item"))
        XCTAssertTrue(wireSpec.contains("dy > 0 scrolls down, dy < 0 scrolls up"))

        for mode in [CommandProtocolMode.wire, CommandProtocolMode.functionCall] {
            let prompt = ToolSchemas.systemPrompt(protocolMode: mode)
            XCTAssertTrue(prompt.contains("Ethan Zhao / Sheng Zhao / Yulin Li"), "Missing English-directory cue in \(mode.rawValue)")
            XCTAssertTrue(prompt.contains("Zheng Niu"), "Missing given-name-first Pinyin cue in \(mode.rawValue)")
            XCTAssertTrue(prompt.contains("Niu Zheng"), "Missing surname-first retry cue in \(mode.rawValue)")
            XCTAssertTrue(prompt.contains("Zhen Niu"), "Missing homophone expansion cue in \(mode.rawValue)")
        }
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
            taskStore: try TaskStore(inMemory: true),
            actionGate: ActionGate(),
            autoSessionRecording: false,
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
            frontmostAppHook: { ("Safari", "com.apple.Safari", 1010) },
            activeWindowHook: { _ in CGRect(x: 0, y: 0, width: 1600, height: 900) },
            lumaChangedHook: { shouldScreenChange.withLock { $0 } }
        )

        // 1. Initial user turn captures at default 1024px standard mode.
        session.submitTextPrompt("帮我看一下页面")
        for _ in 0..<80 {
            if (await transport.userTexts).count >= 1 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let widthsAfterTurn1 = requestedWidths.withLock { $0 }
        XCTAssertEqual(widthsAfterTurn1, [1024], "Initial user turn must use default 1024px capture")

        // 2. Normal click with screen_changed=true uses default 1024px post-action capture.
        shouldScreenChange.withLock { $0 = true }
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("click 512 288\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<80 {
            if (await transport.userTexts).count >= 2 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(requestedWidths.withLock { $0 }, [1024, 1024], "Normal click post-action must stay at 1024px")

        // 3. `see_screen` explicitly escalates to 1600px high-detail capture.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("see_screen\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<80 {
            if (await transport.userTexts).count >= 3 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(requestedWidths.withLock { $0 }, [1024, 1024, 1600], "see_screen must escalate to 1600px")

        // 4. Click with no_effect (screen_changed=false) escalates retry frame to 1600px.
        shouldScreenChange.withLock { $0 = false }
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("click 512 288\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<80 {
            if (await transport.userTexts).count >= 4 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(requestedWidths.withLock { $0 }, [1024, 1024, 1600, 1600], "Click no_effect retry must escalate to 1600px")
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
            taskStore: try TaskStore(inMemory: true),
            actionGate: ActionGate(),
            autoSessionRecording: false,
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
            frontmostAppHook: { ("Safari", "com.apple.Safari", 1011) },
            activeWindowHook: { _ in CGRect(x: 0, y: 0, width: 1600, height: 900) },
            lumaChangedHook: { true }
        )

        // Seed initial full-screen 1024px frame
        session.submitTextPrompt("放大右上角并点中间")
        for _ in 0..<60 {
            if session.lastCapturedGeometry != nil { break }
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

        // Click at center (0.5, 0.5) of the zoomed ROI image -> MUST land at exact screen (800, 450),
        // or click at (0.25, 0.25) of zoomed ROI -> exact screen (400 + 200, 225 + 112.5) = (600, 337.5)
        // (distinct from full-screen 0.25,0.25 = (400, 225)!).
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("click 0.25 0.25\n"))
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

        // Verify capture widths: Turn 1 (1024) -> zoom (1600) -> post-click (1024)
        XCTAssertEqual(requestedWidths.withLock { $0 }, [1024, 1600, 1024])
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
            taskStore: try TaskStore(inMemory: true),
            actionGate: ActionGate(),
            autoSessionRecording: false,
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

        // Click at center (0.5, 0.5) of second zoomed ROI -> screen (400, 225)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("click 0.5 0.5\n"))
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
        XCTAssertEqual(
            AgentSession.wireObservationTools,
            ["see_screen", "inspect_ui", "zoom", "wait", "read_memory", "task_list"]
        )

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
            taskStore: try TaskStore(inMemory: true),
            actionGate: ActionGate(),
            autoSessionRecording: false,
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

        // 3. task_list + premature done
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("task_list\ndone \"过早结束tasks\"\n"))
        session.dispatchEventForTesting(.responseDone)
        for _ in 0..<60 {
            if (await transport.userTexts).count >= 3 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let afterTasks = await transport.userTexts
        XCTAssertEqual(afterTasks.count, 3, "task_list + done must ignore premature done and dispatch continuation")
        XCTAssertTrue(afterTasks[2].text.contains("task_list"))
        XCTAssertEqual(session.wireIgnoredDoneAfterObservationCount, 3)
    }

    func testWireParserCoversAll24ExecutorToolsAndNewVerbs() throws {
        XCTAssertEqual(AgentSession.supportedToolNames.count, 24)
        XCTAssertEqual(
            SkydiveWire.supportedToolNames,
            AgentSession.supportedToolNames,
            "SkydiveWire.supportedToolNames must stay 100% aligned with AgentSession.supportedToolNames"
        )

        let sampleWireLines: [String: String] = [
            "see_screen": "see_screen",
            "zoom": "zoom 0.25 0.25 0.5 0.5",
            "inspect_ui": "inspect_ui \"Finder\"",
            "click": "click 0.5 0.5",
            "type_text": "type \"hello world\" submit=true",
            "press_keys": "hotkey cmd+k",
            "scroll": "scroll dy=400 dx=0",
            "drag": "drag 0.2 0.2 0.8 0.8",
            "open_app": "open_app \"Safari\"",
            "open_url": "open_url \"https://example.com\"",
            "wait": "wait 250",
            "show_card": "show_card title=\"标题\" body=\"内容\"",
            "clear_cards": "clear_cards",
            "highlight": "highlight #12",
            "clear_highlights": "clear_highlights",
            "clear_annotations": "clear_annotations",
            "draw_shape": "draw_shape circle 0.5 0.5 120 color=red label=\"红圈\"",
            "clear_shapes": "clear_shapes",
            "read_memory": "read_memory notes.md",
            "patch_memory": "patch_memory file=notes.md content=\"记住这条\" mode=append",
            "task_create": "task_create \"核对会议\" state=active description=\"检查周四日历\"",
            "task_update": "task_update 42 state=waiting_input pending_input_prompt=\"需要确认收件人\"",
            "task_complete": "task_complete 42 state=done summary=\"已完成\"",
            "task_list": "task_list include_completed=true"
        ]
        XCTAssertEqual(Set(sampleWireLines.keys), AgentSession.supportedToolNames)

        let wirePrompt = SkydiveWire.wireSystemPromptSection()
        for (expectedTool, wireLine) in sampleWireLines {
            let parsed = SkydiveWireStreamParser.parseLine(wireLine)
            guard case .tool(_, _, let parsedTool, let argsJSON) = parsed else {
                XCTFail("Failed to parse Wire line '\(wireLine)' for tool '\(expectedTool)', got: \(String(describing: parsed))")
                continue
            }
            XCTAssertEqual(parsedTool, expectedTool, "Wire line '\(wireLine)' mapped to wrong tool")
            XCTAssertNotNil(try? parseJSONObject(argsJSON), "Invalid JSON args for '\(wireLine)'")

            // Verify every newly aligned & previously missing verb is explicitly documented in the Wire prompt.
            if ["draw_shape", "clear_shapes", "show_card", "clear_cards", "clear_highlights",
                "read_memory", "patch_memory", "task_create", "task_update", "task_complete", "task_list"].contains(expectedTool) {
                XCTAssertTrue(wirePrompt.contains(expectedTool), "Wire system prompt missing documentation for '\(expectedTool)'")
            }
        }

        // Verify detailed parsing of the 5 newly added Wire verbs.
        if case .tool(_, _, let name, let argsJSON) = SkydiveWireStreamParser.parseLine(
            "draw_shape polyline points=\"0.3,0.6;0.5,0.3;0.7,0.6\" closed=true color=pink fill_opacity=0.25 label=\"花瓣\""
        ) {
            XCTAssertEqual(name, "draw_shape")
            let args = try parseJSONObject(argsJSON)
            XCTAssertEqual(args["shape"] as? String, "polyline")
            XCTAssertEqual(args["points"] as? String, "0.3,0.6;0.5,0.3;0.7,0.6")
            XCTAssertEqual(args["closed"] as? Bool, true)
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

        if case .tool(_, _, let name, let argsJSON) = SkydiveWireStreamParser.parseLine(
            "task_update #7 state=active description=\"继续执行\" preempt_current=true"
        ) {
            XCTAssertEqual(name, "task_update")
            let args = try parseJSONObject(argsJSON)
            XCTAssertEqual((args["task_id"] as? NSNumber)?.intValue, 7)
            XCTAssertEqual(args["state"] as? String, "active")
            XCTAssertEqual(args["preempt_current"] as? Bool, true)
        } else {
            XCTFail("task_update failed to parse")
        }

        if case .tool(_, _, let name, let argsJSON) = SkydiveWireStreamParser.parseLine(
            "task_complete 7 cancelled \"用户取消\""
        ) {
            XCTAssertEqual(name, "task_complete")
            let args = try parseJSONObject(argsJSON)
            XCTAssertEqual((args["task_id"] as? NSNumber)?.intValue, 7)
            XCTAssertEqual(args["state"] as? String, "cancelled")
            XCTAssertEqual(args["summary"] as? String, "用户取消")
        } else {
            XCTFail("task_complete positional syntax failed to parse")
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
            taskStore: try TaskStore(inMemory: true),
            actionGate: ActionGate(),
            autoSessionRecording: false,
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
    }
}
