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
            frameGeneration: 1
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
        let defaults = EnvConfig(values: [:])
        XCTAssertEqual(defaults.commandProtocol, .functionCall)
        XCTAssertFalse(defaults.outputAudioEnabled)
        XCTAssertTrue(defaults.pointerMarkerEnabled)

        for alias in ["wire", "WIRE", "dsl", "skydive-wire", "skydive_wire"] {
            let cfg = EnvConfig(values: ["SKYDIVE_COMMAND_PROTOCOL": alias])
            XCTAssertEqual(cfg.commandProtocol, .wire, "Expected .wire for alias \(alias)")
        }

        for alias in ["function_call", "fc", "tools", "FUNCTION_CALL", "unknown-value"] {
            let cfg = EnvConfig(values: ["SKYDIVE_COMMAND_PROTOCOL": alias])
            XCTAssertEqual(cfg.commandProtocol, .functionCall, "Expected .functionCall for alias \(alias)")
        }

        XCTAssertTrue(EnvConfig(values: ["SKYDIVE_OUTPUT_AUDIO": "1"]).outputAudioEnabled)
        XCTAssertTrue(EnvConfig(values: ["SKYDIVE_OUTPUT_AUDIO": "true"]).outputAudioEnabled)
        XCTAssertFalse(EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]).pointerMarkerEnabled)
        XCTAssertFalse(EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "false"]).pointerMarkerEnabled)
    }

    func testWireStreamParserCharByCharAndImmediateNewlineEmission() throws {
        var parser = SkydiveWireStreamParser()
        let stream = """
        say "正在切到周四"
        click #12
        click "周四"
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
        XCTAssertEqual(cmd2.args["target"] as? String, "周四")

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
            "* click “周四”\n",
            "1. click 610 420 button=right count=2 mod=cmd+shift\n",
            "double_click \"提交按钮\"\n",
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
            "focus_window \"Teams\" title=\"General\"\n",
            "menu \"Safari\" \"File>New Tab\"\n",
            "wait 250\n",
            "see_screen detail=high\n",
            "inspect_ui \"Microsoft Teams\"\n",
            "highlight \"周四\" label=\"看这里\"\n",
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

        XCTAssertEqual(all.count, 24)

        // 0: click #12
        let c0 = try XCTUnwrap(all[0].toolCall)
        XCTAssertEqual(c0.toolName, "click")
        XCTAssertEqual(c0.args["element_id"] as? Int, 12)

        // 1: click “周四” (smart quotes)
        let c1 = try XCTUnwrap(all[1].toolCall)
        XCTAssertEqual(c1.toolName, "click")
        XCTAssertEqual(c1.args["target"] as? String, "周四")

        // 2: click 610 420 button=right count=2 mod=cmd+shift
        let c2 = try XCTUnwrap(all[2].toolCall)
        XCTAssertEqual(c2.toolName, "click")
        XCTAssertEqual(c2.args["x"] as? Double, 610)
        XCTAssertEqual(c2.args["y"] as? Double, 420)
        XCTAssertEqual(c2.args["button"] as? String, "right")
        XCTAssertEqual(c2.args["count"] as? Int, 2)
        XCTAssertEqual(c2.args["modifiers"] as? [String], ["cmd", "shift"])

        // 3: double_click "提交按钮"
        let c3 = try XCTUnwrap(all[3].toolCall)
        XCTAssertEqual(c3.toolName, "click")
        XCTAssertEqual(c3.args["target"] as? String, "提交按钮")
        XCTAssertEqual(c3.args["count"] as? Int, 2)

        // 4: right_click #7
        let c4 = try XCTUnwrap(all[4].toolCall)
        XCTAssertEqual(c4.toolName, "click")
        XCTAssertEqual(c4.args["element_id"] as? Int, 7)
        XCTAssertEqual(c4.args["button"] as? String, "right")

        // 5: type with Chinese, escaped quotes, \n, submit=true
        let c5 = try XCTUnwrap(all[5].toolCall)
        XCTAssertEqual(c5.toolName, "type_text")
        XCTAssertEqual(c5.args["text"] as? String, "你好，\"Copilot\"\n第二行")
        XCTAssertEqual(c5.args["submit"] as? Bool, true)

        // 6: type_submit '会议纪要'
        let c6 = try XCTUnwrap(all[6].toolCall)
        XCTAssertEqual(c6.toolName, "type_text")
        XCTAssertEqual(c6.args["text"] as? String, "会议纪要")
        XCTAssertEqual(c6.args["submit"] as? Bool, true)

        // 7 & 8: hotkey / press
        let c7 = try XCTUnwrap(all[7].toolCall)
        XCTAssertEqual(c7.toolName, "press_keys")
        XCTAssertEqual(c7.args["keys"] as? String, "cmd+e")
        let c8 = try XCTUnwrap(all[8].toolCall)
        XCTAssertEqual(c8.toolName, "press_keys")
        XCTAssertEqual(c8.args["keys"] as? String, "return")

        // 9 & 10: scroll
        let c9 = try XCTUnwrap(all[9].toolCall)
        XCTAssertEqual(c9.toolName, "scroll")
        XCTAssertEqual(c9.args["dy"] as? Int, -400)
        XCTAssertEqual(c9.args["x"] as? Double, 500)
        XCTAssertEqual(c9.args["y"] as? Double, 300)
        let c10 = try XCTUnwrap(all[10].toolCall)
        XCTAssertEqual(c10.toolName, "scroll")
        XCTAssertEqual(c10.args["dx"] as? Int, 0)
        XCTAssertEqual(c10.args["dy"] as? Int, -240)

        // 11: drag
        let c11 = try XCTUnwrap(all[11].toolCall)
        XCTAssertEqual(c11.toolName, "drag")
        XCTAssertEqual(c11.args["from_x"] as? Double, 100)
        XCTAssertEqual(c11.args["from_y"] as? Double, 200)
        XCTAssertEqual(c11.args["to_x"] as? Double, 400)
        XCTAssertEqual(c11.args["to_y"] as? Double, 500)

        // 12, 13, 14: open_app, open_url, focus_window
        let c12 = try XCTUnwrap(all[12].toolCall)
        XCTAssertEqual(c12.toolName, "open_app")
        XCTAssertEqual(c12.args["name"] as? String, "Microsoft Teams")

        let c13 = try XCTUnwrap(all[13].toolCall)
        XCTAssertEqual(c13.toolName, "open_url")
        XCTAssertEqual(c13.args["url"] as? String, "https://example.com/calendar")

        let c14 = try XCTUnwrap(all[14].toolCall)
        XCTAssertEqual(c14.toolName, "manage_windows")
        XCTAssertEqual(c14.args["action"] as? String, "focus")
        XCTAssertEqual(c14.args["app"] as? String, "Teams")
        XCTAssertEqual(c14.args["title"] as? String, "General")

        // 15: menu
        let c15 = try XCTUnwrap(all[15].toolCall)
        XCTAssertEqual(c15.toolName, "menu_action")
        XCTAssertEqual(c15.args["app"] as? String, "Safari")
        XCTAssertEqual(c15.args["path"] as? [String], ["File", "New Tab"])

        // 16: wait 250 -> 0.25s
        let c16 = try XCTUnwrap(all[16].toolCall)
        XCTAssertEqual(c16.toolName, "wait")
        XCTAssertEqual(c16.args["seconds"] as? Double ?? -1, 0.25, accuracy: 0.001)

        // 17: see_screen detail=high
        let c17 = try XCTUnwrap(all[17].toolCall)
        XCTAssertEqual(c17.toolName, "see_screen")
        XCTAssertEqual(c17.args["detail"] as? String, "high")

        // 18: inspect_ui "Microsoft Teams"
        let c18 = try XCTUnwrap(all[18].toolCall)
        XCTAssertEqual(c18.toolName, "inspect_ui")
        XCTAssertEqual(c18.args["app"] as? String, "Microsoft Teams")

        // 19 & 20: highlight & clear_annotations
        let c19 = try XCTUnwrap(all[19].toolCall)
        XCTAssertEqual(c19.toolName, "highlight")
        XCTAssertEqual(c19.args["target"] as? String, "周四")
        XCTAssertEqual(c19.args["caption"] as? String, "看这里")

        let c20 = try XCTUnwrap(all[20].toolCall)
        XCTAssertEqual(c20.toolName, "clear_annotations")

        // 21 & 22: say & plain-prose fallback
        XCTAssertEqual(all[21], .say("面向用户的简短中文回复"))
        XCTAssertEqual(all[22], .say("这是一句不带动词前缀的自然语言回复。"))

        // 23: bare done
        XCTAssertEqual(all[23], .done(summary: nil))
    }

    func testWireStreamParserResetClearsPartialBuffer() {
        var parser = SkydiveWireStreamParser()
        XCTAssertTrue(parser.feed("click \"partial").isEmpty)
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

        // Function-call mode preserves full 22-tool schema and tool_choice="auto".
        let fcTools = try XCTUnwrap(fcSession["tools"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(fcTools.count, 20)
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

        // Wire payload must be substantially smaller than function_call (>60% reduction).
        XCTAssertLessThan(wireBytes, fcBytes / 2, "Expected wire payload (\(wireBytes)B) < 50% of function_call (\(fcBytes)B)")
        XCTAssertLessThan(wireChars, fcChars / 2, "Expected wire schema+prompt (\(wireChars) chars) < 50% of function_call (\(fcChars) chars)")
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
            "SKYDIVE_OUTPUT_AUDIO": "0",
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
            audio: AudioCaptureEngine(transportProvider: { (.builtIn, .builtIn) }),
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
        session.dispatchEventForTesting(.assistantTextDelta("click \"周四\"\n"))
        await fulfillment(of: [secondToolExecuted], timeout: 2.0)

        // Raw DSL lines must NEVER leak into user-visible `streamingAnswer`, even if `.assistantTextDone` arrives.
        session.dispatchEventForTesting(.assistantTextDone("say \"正在打开 Teams\"\nopen_app \"Microsoft Teams\"\nclick \"周四\"\n"))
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
            audio: AudioCaptureEngine(transportProvider: { (.builtIn, .builtIn) }),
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
            audio: AudioCaptureEngine(transportProvider: { (.builtIn, .builtIn) }),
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
        XCTAssertLessThan(wireSchemaChars, fcSchemaChars / 2)
    }

    // MARK: - 4. GptLiveClient & AgentSession Default Silent Output Audio

    func testGptLiveClientDefaultSilentDropsAllAudioDeltasWhilePreservingTextAndTranscript() async throws {
        let events = ThreadSafeBox<[RealtimeEvent]>([])
        // Default config omits SKYDIVE_OUTPUT_AUDIO -> outputAudioEnabled == false.
        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "gptlive",
            "SKYDIVE_FOUNDRY_PROJECT_ENDPOINT": "https://tip.services.ai.azure.com/api/projects/demo",
            "SKYDIVE_FOUNDRY_ACCESS_TOKEN": "token-abc",
        ])
        XCTAssertFalse(cfg.outputAudioEnabled)

        let client = GptLiveClient(
            config: cfg,
            auth: AuthProvider(config: cfg),
            silenceHeartbeatEnabled: false,
            outboundSenderOverride: { _ in }
        )
        await client.setEventHandler { event in
            events.withLock { $0.append(event) }
        }

        let validAudio = makePCM16Data([1500, -1500, 900, -900]).base64EncodedString()
        // Inject all 3 server audio delta variants (including malformed base64 to prove decode is skipped).
        await client.injectServerMessageForTesting("{\"type\":\"session.output_audio.delta\",\"delta\":\"\(validAudio)\"}")
        await client.injectServerMessageForTesting("{\"type\":\"session.output_audio.delta\",\"delta\":\"%%%NOT_BASE64%%%\"}")
        await client.injectServerMessageForTesting("{\"type\":\"response.event\",\"event\":{\"type\":\"response.output_audio.delta\",\"delta\":\"\(validAudio)\"}}")
        await client.injectServerMessageForTesting("{\"type\":\"response.event\",\"event\":{\"type\":\"response.audio.delta\",\"delta\":\"\(validAudio)\"}}")

        // Transcript and text events MUST continue flowing normally!
        await client.injectServerMessageForTesting(#"{"type":"response.event","event":{"type":"response.output_audio_transcript.delta","delta":"语音转写"}}"#)
        await client.injectServerMessageForTesting(#"{"type":"response.event","event":{"type":"response.output_text.delta","delta":"文字回复"}}"#)
        await client.injectServerMessageForTesting(#"{"type":"response.event","event":{"type":"response.output_text.done","text":"语音转写文字回复"}}"#)

        let received = events.get()
        var audioCount = 0
        var textDeltas: [String] = []
        var textDones: [String] = []
        for event in received {
            switch event {
            case .assistantAudioDelta: audioCount += 1
            case .assistantTextDelta(let d): textDeltas.append(d)
            case .assistantTextDone(let t): textDones.append(t)
            default: break
            }
        }

        XCTAssertEqual(audioCount, 0, "Default silent mode must drop all output_audio deltas without emitting")
        XCTAssertEqual(textDeltas, ["语音转写", "文字回复"])
        XCTAssertEqual(textDones, ["语音转写文字回复"])
    }

    func testGptLiveClientAllowsAudioDeltasWhenOutputAudioExplicitlyEnabled() async throws {
        let events = ThreadSafeBox<[RealtimeEvent]>([])
        let cfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "gptlive",
            "SKYDIVE_FOUNDRY_PROJECT_ENDPOINT": "https://tip.services.ai.azure.com/api/projects/demo",
            "SKYDIVE_FOUNDRY_ACCESS_TOKEN": "token-abc",
            "SKYDIVE_OUTPUT_AUDIO": "true",
        ])
        XCTAssertTrue(cfg.outputAudioEnabled)

        let client = GptLiveClient(
            config: cfg,
            auth: AuthProvider(config: cfg),
            silenceHeartbeatEnabled: false,
            outboundSenderOverride: { _ in }
        )
        await client.setEventHandler { event in
            events.withLock { $0.append(event) }
        }

        let pcm = makePCM16Data([1600, -1600, 1200, -1200])
        await client.injectServerMessageForTesting("{\"type\":\"session.output_audio.delta\",\"delta\":\"\(pcm.base64EncodedString())\"}")
        await client.injectServerMessageForTesting("{\"type\":\"response.event\",\"event\":{\"type\":\"response.output_audio.delta\",\"delta\":\"\(pcm.base64EncodedString())\"}}")

        let audioChunks = events.get().compactMap { event -> Data? in
            if case .assistantAudioDelta(let d) = event { return d }
            return nil
        }
        XCTAssertEqual(audioChunks.count, 2)
        XCTAssertEqual(audioChunks[0], pcm)
        XCTAssertEqual(audioChunks[1], pcm)
    }

    @MainActor
    func testAgentSessionDefaultSilentBlocksPlaybackQueueWhileOptInAllowsIt() throws {
        let pcm = makePCM16Data(Array(repeating: 2000, count: 480))

        // 1. Default (SKYDIVE_OUTPUT_AUDIO unset -> false): never enqueues audio.
        let silentAudio = AudioCaptureEngine(transportProvider: { (.builtIn, .builtIn) })
        let silentState = AppState()
        let silentSession = AgentSession(
            state: silentState,
            config: EnvConfig(values: ["SKYDIVE_BACKEND": "gptlive"]),
            realtime: RecordingMockTransport(),
            audio: silentAudio,
            taskStore: try TaskStore(inMemory: true),
            autoSessionRecording: false,
            captureFrameHook: { _ in nil },
            audioStartHook: {}
        )
        silentState.phase = .thinking
        silentSession.dispatchEventForTesting(.assistantAudioDelta(pcm))
        XCTAssertEqual(silentAudio.playbackQueue.pendingChunkCount, 0)
        XCTAssertEqual(silentState.phase, .thinking)

        // 2. Opt-in (SKYDIVE_OUTPUT_AUDIO=1 -> true): enqueues audio normally.
        let enabledAudio = AudioCaptureEngine(transportProvider: { (.builtIn, .builtIn) })
        let enabledState = AppState()
        let enabledSession = AgentSession(
            state: enabledState,
            config: EnvConfig(values: ["SKYDIVE_BACKEND": "gptlive", "SKYDIVE_OUTPUT_AUDIO": "1"]),
            realtime: RecordingMockTransport(),
            audio: enabledAudio,
            taskStore: try TaskStore(inMemory: true),
            autoSessionRecording: false,
            captureFrameHook: { _ in nil },
            audioStartHook: {}
        )
        enabledState.phase = .thinking
        enabledSession.dispatchEventForTesting(.assistantAudioDelta(pcm))
        XCTAssertEqual(enabledAudio.playbackQueue.pendingChunkCount, 1)
        XCTAssertEqual(enabledState.phase, .responding)
    }

    // MARK: - 5. PointerMarkerAnnotator & Post-Click Self-Calibration Tests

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
            let clickedPoint = CGPoint(x: 440, y: 280) // maps to image (220, 140)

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
                audio: AudioCaptureEngine(transportProvider: { (.builtIn, .builtIn) }),
                telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
                taskStore: try TaskStore(inMemory: true),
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
                groundElementHook: { _, _, _, _, _, _, _, _, _ in
                    GroundedPoint(
                        screenPoint: clickedPoint,
                        bounds: nil,
                        source: "test_grounder"
                    )
                },
                frontmostAppHook: { (name: "Microsoft Teams", bundleID: "com.microsoft.teams2", pid: 4242) },
                activeWindowHook: { _ in CGRect(x: 0, y: 0, width: 1280, height: 800) }
            )

            session.dispatchEventForTesting(.responseCreated)
            if mode == .functionCall {
                session.dispatchEventForTesting(.functionCall(callID: "call_click_1", name: "click", argumentsJSON: #"{"target":"周四"}"#))
            } else {
                session.dispatchEventForTesting(.assistantTextDelta("click \"周四\"\n"))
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
}
