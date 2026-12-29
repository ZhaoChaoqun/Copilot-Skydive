import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import CopilotSkydive

final class SkydiveWireAndAudioMuteTests: XCTestCase {

    // MARK: - Local Test Helpers

    private struct RecordedUserText: Sendable {
        let text: String
        let attachedJPEG: Data?
        let attachedImages: [ScreenImageAttachment]
        let triggerResponse: Bool
    }

    private actor RecordingMockTransport: RealtimeTransport {
        private var handler: (@Sendable (RealtimeEvent) -> Void)?
        private var isConnected = true
        private(set) var userTexts: [RecordedUserText] = []
        private(set) var createResponseCount: Int = 0
        private(set) var cancelResponseCount: Int = 0

        func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {
            self.handler = handler
        }

        func connect() async throws { isConnected = true }
        func disconnect() async { isConnected = false }
        func connected() async -> Bool { isConnected }
        func appendAudioPCM16(_ pcmData: Data) async {}

        func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
            let images = attachedJPEG.map { [ScreenImageAttachment(jpegData: $0)] } ?? []
            userTexts.append(RecordedUserText(
                text: text,
                attachedJPEG: attachedJPEG,
                attachedImages: images,
                triggerResponse: triggerResponse
            ))
            if triggerResponse { createResponseCount += 1 }
        }

        func sendUserText(_ text: String, attachedImages: [ScreenImageAttachment], triggerResponse: Bool) async throws {
            userTexts.append(RecordedUserText(
                text: text,
                attachedJPEG: attachedImages.last?.jpegData,
                attachedImages: attachedImages,
                triggerResponse: triggerResponse
            ))
            if triggerResponse { createResponseCount += 1 }
        }

        func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
        func createResponse() async throws { createResponseCount += 1 }
        func cancelResponse() async { cancelResponseCount += 1 }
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

    private func strippingRawLine(_ command: SkydiveAppEvent.Command) -> SkydiveAppEvent.Command {
        SkydiveAppEvent.Command(
            kind: command.kind,
            rawLine: nil,
            point: command.point,
            secondaryPoint: command.secondaryPoint,
            points: command.points,
            placement: command.placement,
            style: command.style,
            button: command.button,
            clickCount: command.clickCount,
            moveSpeed: command.moveSpeed,
            scrollDY: command.scrollDY,
            scrollDX: command.scrollDX,
            angleDegrees: command.angleDegrees,
            keyToken: command.keyToken,
            text: command.text,
            hotkeyName: command.hotkeyName,
            durationMs: command.durationMs,
            hardSleep: command.hardSleep,
            ink: command.ink,
            canvasOperation: command.canvasOperation,
            taskID: command.taskID
        )
    }

    // MARK: - 1. EnvConfig Default Backend

    func testEnvConfigDefaultBackendIsResponsesDirect() {
        let defaults = EnvConfig(values: [:])
        XCTAssertEqual(defaults.backend, "responses-direct")
    }

    // MARK: - 3. ReplyStreamParser Streaming, Reset, Code Fences & Incremental Polylines

    func testReplyStreamParserCharByCharImmediateNewlineAndNaturalProsePassthrough() throws {
        var parser = DesktopCommandSyntax.ReplyStreamParser(
            pictureBounds: DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)
        )
        let stream = """
        正在切换日历到周四
        move 440,280 600
        click right
        已经切好了
        """

        var emittedAtIndex: [(Int, DesktopCommandSyntax.StreamItem)] = []
        let chars = Array(stream)
        for (idx, ch) in chars.enumerated() {
            for item in parser.feed(String(ch)) {
                emittedAtIndex.append((idx, item))
            }
        }

        // First 3 newline-terminated lines emit immediately on '\n' well before stream end.
        XCTAssertEqual(emittedAtIndex.count, 3)
        XCTAssertLessThan(emittedAtIndex[0].0, chars.count - 1)
        XCTAssertLessThan(emittedAtIndex[1].0, chars.count - 1)
        XCTAssertLessThan(emittedAtIndex[2].0, chars.count - 1)

        XCTAssertEqual(emittedAtIndex[0].1, .proseLine("正在切换日历到周四"))

        if case .command(let moveCmd) = emittedAtIndex[1].1 {
            XCTAssertEqual(moveCmd.kind, .move)
            XCTAssertEqual(moveCmd.point, SkydiveAppEvent.Point(x: 440, y: 280))
            XCTAssertEqual(moveCmd.moveSpeed, .pointsPerSecond(600))
        } else {
            XCTFail("Expected .command(.move), got \(emittedAtIndex[1].1)")
        }

        if case .command(let clickCmd) = emittedAtIndex[2].1 {
            XCTAssertEqual(clickCmd.kind, .click)
            XCTAssertEqual(clickCmd.button, .right)
            XCTAssertEqual(clickCmd.clickCount, 1)
        } else {
            XCTFail("Expected .command(.click), got \(emittedAtIndex[2].1)")
        }

        // Trailing natural prose without '\n' emits cleanly on finish(), and a second finish() is empty.
        XCTAssertEqual(parser.finish(), [.proseLine("已经切好了")])
        XCTAssertTrue(parser.finish().isEmpty)
    }

    func testReplyStreamParserResetClearsBufferAndStripsCodeFences() throws {
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)
        var parser = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: bounds)

        // Feed partial unterminated line, then reset parser to clear buffered state.
        XCTAssertTrue(parser.feed("move 100,").isEmpty)
        parser = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: bounds)

        let postReset = parser.feed("click left\n")
        XCTAssertEqual(postReset.count, 1)
        if case .command(let cmd) = postReset[0] {
            XCTAssertEqual(cmd.kind, .click)
            XCTAssertEqual(cmd.button, .left)
        } else {
            XCTFail("Expected clean .click after reset, got \(postReset)")
        }

        // Code fence delimiters must be stripped without emitting prose or errors.
        let fenced = """
        ```skydive
        box 40,50,240,150 blue width 3 id demo_box
        ```
        All highlighted.
        """
        let fencedItems = parser.feed(fenced) + parser.finish()
        XCTAssertEqual(fencedItems.count, 2)
        if case .command(let boxCmd) = fencedItems[0] {
            XCTAssertEqual(boxCmd.kind, .box)
            XCTAssertEqual(boxCmd.placement?.id, "demo_box")
            XCTAssertEqual(boxCmd.style?.color, "blue")
            XCTAssertEqual(boxCmd.style?.width, 3)
        } else {
            XCTFail("Expected .box inside code fence, got \(fencedItems[0])")
        }
        XCTAssertEqual(fencedItems[1], .proseLine("All highlighted."))
    }

    func testReplyStreamParserStreamingIncrementalPolylineEmission() throws {
        var parser = DesktopCommandSyntax.ReplyStreamParser(
            pictureBounds: DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)
        )
        let chunks = [
            "polyline 10,10 ",
            "50,40 yellow width 2 id stroke_1\npoly",
            "line 10,10 50,40 90,20 yellow width 2 id stroke_1\n",
            "{\"command\":\"polyline\",\"points\":[{\"x\":10,\"y\":10},{\"x\":50,\"y\":40},{\"x\":90,\"y\":20},{\"x\":130,\"y\":60}],\"color\":\"yellow\",\"width\":2,\"id\":\"stroke_1\"}\n"
        ]

        var emittedCounts: [Int] = []
        for chunk in chunks {
            let items = parser.feed(chunk)
            for item in items {
                guard case .command(let cmd) = item else {
                    XCTFail("Expected incremental polyline command, got \(item)")
                    continue
                }
                XCTAssertEqual(cmd.kind, .polyline)
                XCTAssertEqual(cmd.placement?.id, "stroke_1")
                emittedCounts.append(cmd.points?.count ?? 0)
            }
        }
        XCTAssertTrue(parser.finish().isEmpty)
        XCTAssertEqual(emittedCounts, [2, 3, 4])
    }

    // MARK: - 4. All 31 Canonical Commands Parity (`reply` Line vs `appAction` JSON)

    func testAll31CanonicalCommandsParityBetweenReplyLineAndAppActionJSON() throws {
        XCTAssertEqual(SkydiveAppEvent.Command.Kind.allCases.count, 31)
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)

        let cases: [(kind: SkydiveAppEvent.Command.Kind, line: String, json: String)] = [
            // Pointer / Mouse (4)
            (.move, "move 420,280 balanced", #"{"command":"move","point":{"x":420,"y":280},"speed":"balanced"}"#),
            (.click, "click right 2", #"{"command":"click","button":"right","count":2}"#),
            (.scroll, "scroll -120,40", #"{"command":"scroll","dy":-120,"dx":40}"#),
            (.angle, "angle 45", #"{"command":"angle","angle":45}"#),

            // Keyboard / Text (5)
            (.press, "press cmd+k", #"{"command":"press","key":"cmd+k"}"#),
            (.hold, "hold shift", #"{"command":"hold","key":"shift"}"#),
            (.release, "release", #"{"command":"release"}"#),
            (.text, "text Hello Skydive!", #"{"command":"text","text":"Hello Skydive!"}"#),
            (.hotkey, "hotkey mission_control", #"{"command":"hotkey","name":"mission_control"}"#),

            // Timing / Review / Control (6)
            (.sleep, "sleep 250", #"{"command":"sleep","ms":250}"#),
            (.confirm, "confirm 2000 500,300", #"{"command":"confirm","ms":2000,"point":{"x":500,"y":300}}"#),
            (.confirmCancel, "confirm.cancel", #"{"command":"confirm.cancel"}"#),
            (.inspect, "inspect", #"{"command":"inspect"}"#),
            (.stop, "stop", #"{"command":"stop"}"#),
            (.hangup, "hangup", #"{"command":"hangup"}"#),

            // Vector & Glass Annotations (10)
            (.box, "box 40,50,240,150 red width 2 id b1", #"{"command":"box","x1":40,"y1":50,"x2":240,"y2":150,"color":"red","width":2,"id":"b1"}"#),
            (.rect, "rect 60,70,260,170 blue fill cyan id r1", #"{"command":"rect","x1":60,"y1":70,"x2":260,"y2":170,"color":"blue","fill":"cyan","id":"r1"}"#),
            (.fill, "fill 80,90,280,190 green id f1", #"{"command":"fill","x1":80,"y1":90,"x2":280,"y2":190,"color":"green","id":"f1"}"#),
            (.line, "line 10,20,310,220 orange width 3 id l1", #"{"command":"line","x1":10,"y1":20,"x2":310,"y2":220,"color":"orange","width":3,"id":"l1"}"#),
            (.circle, "circle 300,200,45 purple width 2 id c1", #"{"command":"circle","center":{"x":300,"y":200},"radius":45,"color":"purple","width":2,"id":"c1"}"#),
            (.arc, "arc 300,200,45,0,180 teal width 2 id a1", #"{"command":"arc","center":{"x":300,"y":200},"radius":45,"start":0,"end":180,"color":"teal","width":2,"id":"a1"}"#),
            (.polyline, "polyline 10,10 50,40 90,20 yellow width 2 id p1", #"{"command":"polyline","points":[{"x":10,"y":10},{"x":50,"y":40},{"x":90,"y":20}],"color":"yellow","width":2,"id":"p1"}"#),
            (.platter, "platter 50,60,350,260 tint blue radius 16 id pl1", #"{"command":"platter","x1":50,"y1":60,"x2":350,"y2":260,"tint":"blue","radius":16,"id":"pl1"}"#),
            (.label, "label 100,120 white style headline size 18 emphasized id lb1: Hello label", #"{"command":"label","origin":{"x":100,"y":120},"color":"white","style":"headline","size":18,"emphasized":true,"id":"lb1","text":"Hello label"}"#),
            (.annotationsClear, "annotations.clear", #"{"command":"annotations.clear"}"#),

            // Canvas & Ink (3)
            (.canvas, "canvas open id board_1 title Notes 100,100,500,400", #"{"command":"canvas","operation":"open","id":"board_1","title":"Notes","x1":100,"y1":100,"x2":500,"y2":400}"#),
            (.canvasList, "canvas.list", #"{"command":"canvas.list"}"#),
            (.ink, "ink pen red 4 @800 100,100 160,140", #"{"command":"ink","tool":"pen","gesture":"stroke","color":"red","size":4,"speed":800,"points":[{"x":100,"y":100},{"x":160,"y":140}]}"#),

            // Task Lifecycle (3)
            (.taskActivate, "task.activate task_1", #"{"command":"task.activate","task_id":"task_1"}"#),
            (.taskDismiss, "task.dismiss task_1", #"{"command":"task.dismiss","task_id":"task_1"}"#),
            (.taskFinish, "task.finish task_1", #"{"command":"task.finish","task_id":"task_1"}"#)
        ]

        XCTAssertEqual(cases.count, 31)
        XCTAssertEqual(Set(cases.map(\.kind)), Set(SkydiveAppEvent.Command.Kind.allCases))

        // Hard sleep parity between reply line and appAction JSON.
        let hardLineCmd = try DesktopCommandSyntax.parseCommandLine("sleep 1000 hard", pictureBounds: bounds)
        let hardJSONCmd = try DesktopCommandSyntax.parseAppActionJSON(Data(#"{"command":"sleep","ms":1000,"hard":true}"#.utf8), pictureBounds: bounds)
        XCTAssertEqual(strippingRawLine(hardLineCmd), strippingRawLine(hardJSONCmd))
        XCTAssertTrue(hardLineCmd.hardSleep)

        for entry in cases {
            let lineCmd = try DesktopCommandSyntax.parseCommandLine(entry.line, pictureBounds: bounds)
            let jsonCmd = try DesktopCommandSyntax.parseAppActionJSON(Data(entry.json.utf8), pictureBounds: bounds)
            XCTAssertEqual(lineCmd.kind, entry.kind, "Line kind mismatch for \(entry.kind.rawValue)")
            XCTAssertEqual(jsonCmd.kind, entry.kind, "JSON kind mismatch for \(entry.kind.rawValue)")
            XCTAssertEqual(
                strippingRawLine(lineCmd),
                strippingRawLine(jsonCmd),
                "Parity mismatch between reply line and appAction JSON for \(entry.kind.rawValue)"
            )
        }

        // Verify canonical short line aliases parse identically.
        XCTAssertEqual(try DesktopCommandSyntax.parseCommandLine("clear").kind, .annotationsClear)
        XCTAssertEqual(try DesktopCommandSyntax.parseCommandLine("canvas list").kind, .canvasList)
        XCTAssertEqual(try DesktopCommandSyntax.parseCommandLine("confirm cancel").kind, .confirmCancel)
    }

    // MARK: - 5. Rejection & Non-Recognition of Purged Legacy Extension Verbs

    func testPurgedLegacyExtensionVerbsAreRejectedOrNotRecognized() {
        let canonicalRawValues = Set(SkydiveAppEvent.Command.Kind.allCases.map(\.rawValue))

        // Verbs explicitly listed in `retiredLegacyVerbs` throw `.unsupportedCommand` across all parsers.
        let explicitlyRetired: [(verb: String, line: String)] = [
            ("say", #"say "Hello world""#),
            ("done", #"done "Completed""#),
            ("drag", "drag 100,100 500,400"),
            ("open_app", "open_app Safari"),
            ("open_url", "open_url https://example.com"),
            ("zoom", "zoom 100,100,400,300"),
            ("recall_screen", "recall_screen 1"),
            ("type_text", "type_text hello")
        ]

        var streamParser = DesktopCommandSyntax.ReplyStreamParser()
        for entry in explicitlyRetired {
            XCTAssertFalse(canonicalRawValues.contains(entry.verb))

            XCTAssertThrowsError(try DesktopCommandSyntax.parseReplyLine(entry.line)) { err in
                XCTAssertEqual(err as? DesktopControlError, .unsupportedCommand(entry.verb))
            }
            XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine(entry.line)) { err in
                XCTAssertEqual(err as? DesktopControlError, .unsupportedCommand(entry.verb))
            }
            XCTAssertThrowsError(try DesktopCommandSyntax.parseAppActionObject(["command": entry.verb])) { err in
                XCTAssertEqual(err as? DesktopControlError, .unsupportedCommand(entry.verb))
            }

            let items = streamParser.feed("\(entry.line)\n")
            XCTAssertEqual(items, [.error(line: entry.line, error: .unsupportedCommand(entry.verb))])
        }

        // Legacy extension verbs removed from the DSL are never recognized as commands (prose in reply, rejected in strict/JSON).
        let removedExtensions: [(verb: String, line: String)] = [
            ("draw_shape", "draw_shape rect 10,10,50,50"),
            ("scale_shapes", "scale_shapes 1.5"),
            ("inspect_ui", "inspect_ui")
        ]

        for entry in removedExtensions {
            XCTAssertFalse(canonicalRawValues.contains(entry.verb))

            XCTAssertEqual(try? DesktopCommandSyntax.parseReplyLine(entry.line), .prose(entry.line))
            XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine(entry.line)) { err in
                XCTAssertEqual(err as? DesktopControlError, .expectedSkydiveAppCommand)
            }
            XCTAssertThrowsError(try DesktopCommandSyntax.parseAppActionObject(["command": entry.verb])) { err in
                XCTAssertEqual(err as? DesktopControlError, .unsupportedCommand(entry.verb))
            }
        }
    }

    // MARK: - 6. DesktopSession End-to-End Streaming, Control & Input Guards

    @MainActor
    func testDesktopSessionStreamingNaturalProseWithoutSayOrDone() async throws {
        let transport = RecordingMockTransport()
        let frame = try makeCapturedFrame()
        let cfg = EnvConfig(values: [:])
        let state = AppState()
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameHook: { _ in frame },
            audioStartHook: {},
            postActionSleepHook: { _ in }
        )

        let executedTools = SharedLockedBox<[String]>([])
        let completedReply = SharedLockedBox<(reply: String, error: String?)?>(nil)
        session.onToolExecuted = { record in executedTools.mutate { $0.append(record.name) } }
        session.onTurnCompleted = { reply, error in completedReply.value = (reply, error) }

        session.submitTextPrompt("Summarize this screen")
        let initialSent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(initialSent)

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("The editor window is open.\n"))
        session.dispatchEventForTesting(.assistantTextDelta("All checks are green."))
        session.dispatchEventForTesting(.responseDone)

        let finished = await waitUntil { completedReply.value != nil }
        XCTAssertTrue(finished)

        let result = try XCTUnwrap(completedReply.value)
        XCTAssertNil(result.error)
        XCTAssertEqual(result.reply, "The editor window is open.\nAll checks are green.")
        XCTAssertEqual(state.streamingAnswer, "All checks are green.")
        XCTAssertTrue(executedTools.value.isEmpty)
        let sentCount = await transport.userTexts.count
        XCTAssertEqual(sentCount, 1, "Pure prose turn must complete without continuation or legacy done verb")
    }

    @MainActor
    func testDesktopSessionMidStreamDispatchSkipIntermediateCaptureAndPointerAnnotation() async throws {
        // Direct static check for `move` + `click` / `hold` intermediate capture skipping.
        let moveCmd = SkydiveAppEvent.Command(kind: .move, point: SkydiveAppEvent.Point(x: 220, y: 140))
        let clickCmd = SkydiveAppEvent.Command(kind: .click, button: .left, clickCount: 1)
        let holdCmd = SkydiveAppEvent.Command(kind: .hold, button: .left, keyToken: "left")
        XCTAssertTrue(DesktopSession.shouldSkipIntermediateCapture(current: moveCmd, next: clickCmd))
        XCTAssertTrue(DesktopSession.shouldSkipIntermediateCapture(current: moveCmd, next: holdCmd))
        XCTAssertFalse(DesktopSession.shouldSkipIntermediateCapture(current: moveCmd, next: nil))
        XCTAssertFalse(DesktopSession.shouldSkipIntermediateCapture(current: moveCmd, next: moveCmd))
        XCTAssertFalse(DesktopSession.shouldSkipIntermediateCapture(current: clickCmd, next: clickCmd))

        // End-to-end mid-stream dispatch + post-click pointer crosshair annotation without mutating `postFrame`.
        let preFrame = try makeCapturedFrame(width: 640, height: 400, screenWidth: 1280, screenHeight: 800, r: 255, g: 255, b: 255, thumbByte: 100)
        let postFrame = try makeCapturedFrame(width: 640, height: 400, screenWidth: 1280, screenHeight: 800, r: 255, g: 255, b: 255, thumbByte: 220)
        let postOriginalBytes = Data(postFrame.jpegData)
        let captureCount = SharedLockedBox<Int>(0)
        let records = SharedLockedBox<[ToolExecutionRecord]>([])
        let clickFired = expectation(description: "click executes mid-stream before responseDone")

        let transport = RecordingMockTransport()
        let cfg = EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "1"])
        let session = DesktopSession(
            state: AppState(),
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameHook: { _ in
                var current = 0
                captureCount.mutate { $0 += 1; current = $0 }
                return current == 1 ? preFrame : postFrame
            },
            audioStartHook: {},
            dockCheckHook: { _ in false },
            clickActionHook: { _, _, _, _ in clickFired.fulfill() },
            moveActionHook: { _ in },
            frontmostAppHook: { (name: "Microsoft Teams", bundleID: "com.microsoft.teams2", pid: 4242) },
            activeWindowHook: { _ in CGRect(x: 0, y: 0, width: 1280, height: 800) },
            postActionSleepHook: { _ in }
        )
        session.onToolExecuted = { rec in records.mutate { $0.append(rec) } }

        session.submitTextPrompt("Click the target button")
        let initialSent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(initialSent)

        // Dispatch delta WITHOUT responseDone to prove mid-stream command dispatch.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 220,140\nclick\n"))
        await fulfillment(of: [clickFired], timeout: 3.0)

        let bothLogged = await waitUntil { records.value.count == 2 }
        XCTAssertTrue(bothLogged)
        XCTAssertEqual(records.value.map(\.name), ["move", "click"])
        XCTAssertNil(records.value[0].screenChanged, "Intermediate capture after move before click must be skipped")
        XCTAssertNil(records.value[1].screenChanged, "Default single-frame mode defers final capture to responseDone to prevent SSE races")
        XCTAssertEqual(captureCount.value, 1, "No mid-stream screenshot capture should fire before responseDone")

        session.dispatchEventForTesting(.responseDone)
        let continuationSent = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(continuationSent)
        XCTAssertEqual(captureCount.value, 2, "Exactly one final-frame capture should run after responseDone")

        let continuation = await transport.userTexts[1]
        let outboundJPEG = try XCTUnwrap(continuation.attachedJPEG)
        XCTAssertEqual(postFrame.jpegData, postOriginalBytes, "DesktopSession must NEVER mutate stored frame JPEG")
        XCTAssertEqual(outboundJPEG, postOriginalBytes, "PointerMarkerAnnotator removed (#121): outbound JPEG must remain raw and unannotated")
        XCTAssertTrue(
            continuation.text.contains("Last pointer: click at (220,140) in picture px"),
            "Expected picture-pixel pointer hint in continuation header, got:\n\(continuation.text)"
        )
    }

    @MainActor
    func testDesktopSessionStopAndHangupTerminateTurnAndVoiceSession() async throws {
        let frame = try makeCapturedFrame()
        let cfg = EnvConfig(values: [:])

        // 1. `stop` halts trailing queued commands and suppresses continuation.
        let stopTransport = RecordingMockTransport()
        let stopSession = DesktopSession(
            state: AppState(),
            config: cfg,
            realtime: stopTransport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameHook: { _ in frame },
            audioStartHook: {},
            postActionSleepHook: { _ in }
        )
        let stopTools = SharedLockedBox<[String]>([])
        let stopCompleted = SharedLockedBox<Bool>(false)
        stopSession.onToolExecuted = { rec in stopTools.mutate { $0.append(rec.name) } }
        stopSession.onTurnCompleted = { _, _ in stopCompleted.value = true }

        stopSession.submitTextPrompt("Move then stop")
        let stopInit = await waitUntil { await stopTransport.userTexts.count == 1 }
        XCTAssertTrue(stopInit)

        stopSession.dispatchEventForTesting(.responseCreated)
        stopSession.dispatchEventForTesting(.assistantTextDelta("move 120,100\nstop\nmove 260,200\n"))
        let sawStop = await waitUntil { stopTools.value.contains("stop") }
        XCTAssertTrue(sawStop)
        try await Task.sleep(nanoseconds: 25_000_000)

        stopSession.dispatchEventForTesting(.responseDone)
        let stopDone = await waitUntil { stopCompleted.value }
        XCTAssertTrue(stopDone)
        XCTAssertEqual(stopTools.value, ["move", "stop"], "Commands queued after stop must be discarded")
        let stopSentCount = await stopTransport.userTexts.count
        XCTAssertEqual(stopSentCount, 1, "stop must suppress continuation turn")

        // 2. `hangup` stops the active voice session, drops trailing commands, and ends the turn.
        let hangupTransport = RecordingMockTransport()
        let hangupState = AppState()
        let hangupSession = DesktopSession(
            state: hangupState,
            config: cfg,
            realtime: hangupTransport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameHook: { _ in frame },
            micPermissionHook: { true },
            audioStartHook: {},
            postActionSleepHook: { _ in }
        )
        let hangupTools = SharedLockedBox<[String]>([])
        let hangupCompleted = SharedLockedBox<Bool>(false)
        hangupSession.onToolExecuted = { rec in hangupTools.mutate { $0.append(rec.name) } }
        hangupSession.onTurnCompleted = { _, _ in hangupCompleted.value = true }

        hangupSession.startVoiceSession()
        let voiceStarted = await waitUntil { hangupState.isVoiceActive && hangupState.statusText == "正在聆听…" }
        XCTAssertTrue(voiceStarted)

        hangupSession.submitTextPrompt("Hang up the voice session")
        let hangupInit = await waitUntil { await hangupTransport.userTexts.count == 1 }
        XCTAssertTrue(hangupInit)

        hangupSession.dispatchEventForTesting(.responseCreated)
        hangupSession.dispatchEventForTesting(.assistantTextDelta("move 100,100\nhangup\nclick\n"))
        let voiceStopped = await waitUntil { !hangupState.isVoiceActive && hangupTools.value.contains("hangup") }
        XCTAssertTrue(voiceStopped)

        hangupSession.dispatchEventForTesting(.responseDone)
        let hangupDone = await waitUntil { hangupCompleted.value }
        XCTAssertTrue(hangupDone)
        XCTAssertFalse(hangupState.isVoiceActive)
        XCTAssertEqual(hangupTools.value, ["move", "hangup"], "Commands queued after hangup must be discarded")
        let hangupSentCount = await hangupTransport.userTexts.count
        XCTAssertEqual(hangupSentCount, 1, "hangup must suppress continuation turn")
    }

    @MainActor
    func testDesktopSessionOrthogonalDragHoldMoveReleaseAndHeldKeyConflictRejection() async throws {
        let frame = try makeCapturedFrame(width: 640, height: 400, screenWidth: 1280, screenHeight: 800)
        let transport = RecordingMockTransport()
        let cfg = EnvConfig(values: [:])
        let session = DesktopSession(
            state: AppState(),
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameHook: { _ in frame },
            audioStartHook: {},
            postActionSleepHook: { _ in }
        )

        // Seed display coordinate space via initial turn capture (640x400 -> 1280x800, 2x scale).
        session.submitTextPrompt("Drag and verify held input guards")
        let seeded = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(seeded)

        // 1. Orthogonal drag via `hold left` -> `move` -> `release`.
        _ = try await session.executeCommandForTesting(try DesktopCommandSyntax.parseCommandLine("move 120,100"))
        XCTAssertEqual(session.commandExecutor.state.cursorPosition, CGPoint(x: 240, y: 200))

        _ = try await session.executeCommandForTesting(try DesktopCommandSyntax.parseCommandLine("hold left"))
        XCTAssertEqual(session.commandExecutor.state.heldMouseButtonNames, ["left"])

        _ = try await session.executeCommandForTesting(try DesktopCommandSyntax.parseCommandLine("move 320,240"))
        XCTAssertEqual(session.commandExecutor.state.cursorPosition, CGPoint(x: 640, y: 480))
        XCTAssertEqual(session.commandExecutor.state.heldMouseButtonNames, ["left"], "Left button must remain held across drag move")

        _ = try await session.executeCommandForTesting(try DesktopCommandSyntax.parseCommandLine("release"))
        XCTAssertTrue(session.commandExecutor.state.heldMouseButtonNames.isEmpty)
        XCTAssertFalse(session.commandExecutor.state.hasAnyHeldInput)

        // 2. Strict `release`-first held-key & held-button conflict rejection.
        _ = try await session.executeCommandForTesting(try DesktopCommandSyntax.parseCommandLine("hold shift"))
        do {
            _ = try await session.executeCommandForTesting(try DesktopCommandSyntax.parseCommandLine("press shift"))
            XCTFail("Expected press shift to be rejected while shift is already held")
        } catch let err as DesktopControlError {
            XCTAssertEqual(err, .keyAlreadyHeld("shift"))
        }

        do {
            _ = try await session.executeCommandForTesting(try DesktopCommandSyntax.parseCommandLine("text hello"))
            XCTFail("Expected text to be rejected while shift is held")
        } catch let err as DesktopControlError {
            XCTAssertEqual(err, .useReleaseBeforeText)
        }
        _ = try await session.executeCommandForTesting(try DesktopCommandSyntax.parseCommandLine("release"))

        _ = try await session.executeCommandForTesting(try DesktopCommandSyntax.parseCommandLine("hold left"))
        do {
            _ = try await session.executeCommandForTesting(try DesktopCommandSyntax.parseCommandLine("hold right"))
            XCTFail("Expected second mouse button hold to be rejected")
        } catch let err as DesktopControlError {
            XCTAssertEqual(err, .mouseButtonAlreadyHeld)
        }
        _ = try await session.executeCommandForTesting(try DesktopCommandSyntax.parseCommandLine("release"))

        // 3. Streamed session dispatch enforces held-key conflict rejection (fail-fast aborting trailing
        // queued commands in the same batch) and recovers cleanly after `release` on the next turn.
        let streamedRecords = SharedLockedBox<[ToolExecutionRecord]>([])
        session.onToolExecuted = { rec in streamedRecords.mutate { $0.append(rec) } }

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("hold shift\npress shift\nrelease\npress shift\n"))
        let firstTwo = await waitUntil { streamedRecords.value.count == 2 }
        XCTAssertTrue(firstTwo)
        session.dispatchEventForTesting(.responseDone)
        let continuationAfterError = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(continuationAfterError)

        let batch1Recs = streamedRecords.value
        XCTAssertEqual(batch1Recs.map(\.name), ["hold", "press"], "Fail-fast must abort trailing queued commands after press error")
        XCTAssertTrue(batch1Recs[0].ok)
        XCTAssertFalse(batch1Recs[1].ok, "press shift while shift is held must fail in DesktopSession")
        XCTAssertTrue((batch1Recs[1].error ?? "").lowercased().contains("release"))
        let continuationText = await transport.userTexts[1].text
        XCTAssertTrue(continuationText.contains("Aborted 2 remaining queued command(s)"), "Tier-2 error diagnostics should report fail-fast abort count")

        // Next model turn releases and taps shift cleanly.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("release\npress shift\n"))
        let allFour = await waitUntil { streamedRecords.value.count == 4 }
        XCTAssertTrue(allFour)

        let recs = streamedRecords.value
        XCTAssertEqual(recs.map(\.name), ["hold", "press", "release", "press"])
        XCTAssertTrue(recs[2].ok)
        XCTAssertTrue(recs[3].ok, "press shift must succeed after release")
    }

    // MARK: - 7. ScreenCaptureManager Standard vs High-Detail Quality Tier Sizing

    func testScreenCaptureManagerStandardVsHighDetailQualityTierSizing() {
        XCTAssertEqual(ScreenCaptureManager.defaultMaxWidth, 1280)
        XCTAssertEqual(ScreenCaptureManager.highDetailMaxWidth, 1600)
        XCTAssertEqual(CaptureQualityMode.standard.maxWidth, 1280)
        XCTAssertEqual(CaptureQualityMode.standard.jpegQuality, 0.65, accuracy: 0.001)
        XCTAssertEqual(CaptureQualityMode.highDetail.maxWidth, 1600)
        XCTAssertEqual(CaptureQualityMode.highDetail.jpegQuality, 0.82, accuracy: 0.001)

        // Custom tier respects bounds clamping (min width 320, JPEG quality clamped to [0.3, 1.0]).
        let custom = CaptureQualityMode.custom(maxWidth: 1440, jpegQuality: 0.75)
        XCTAssertEqual(custom.maxWidth, 1440)
        XCTAssertEqual(custom.jpegQuality, 0.75, accuracy: 0.001)
        XCTAssertEqual(CaptureQualityMode.custom(maxWidth: 100, jpegQuality: 0.1).maxWidth, 320)
        XCTAssertEqual(CaptureQualityMode.custom(maxWidth: 100, jpegQuality: 0.1).jpegQuality, 0.3, accuracy: 0.001)
        XCTAssertEqual(CaptureQualityMode.custom(maxWidth: 1920, jpegQuality: 2.0).jpegQuality, 1.0, accuracy: 0.001)

        // Retina 1512x982 @ 2.0x physical (3024x1964): standard caps at 1280w, highDetail caps at 1600w.
        let standardSize = ScreenCaptureManager.computeCapturePixelSize(
            logicalWidth: 1512,
            logicalHeight: 982,
            backingScale: 2.0,
            targetMaxWidth: CaptureQualityMode.standard.maxWidth
        )
        let highDetailSize = ScreenCaptureManager.computeCapturePixelSize(
            logicalWidth: 1512,
            logicalHeight: 982,
            backingScale: 2.0,
            targetMaxWidth: CaptureQualityMode.highDetail.maxWidth
        )
        XCTAssertEqual(standardSize.width, 1280)
        XCTAssertEqual(standardSize.height, 831)
        XCTAssertEqual(highDetailSize.width, 1600)
        XCTAssertEqual(highDetailSize.height, 1039)
        XCTAssertGreaterThan(highDetailSize.width, standardSize.width)
        XCTAssertGreaterThan(highDetailSize.height, standardSize.height)

        // Low-DPI 1024x768 @ 1.0x must never upscale above physical pixels even in highDetail mode.
        let lowDPISize = ScreenCaptureManager.computeCapturePixelSize(
            logicalWidth: 1024,
            logicalHeight: 768,
            backingScale: 1.0,
            targetMaxWidth: CaptureQualityMode.highDetail.maxWidth
        )
        XCTAssertEqual(lowDPISize.width, 1024)
        XCTAssertEqual(lowDPISize.height, 768)

        // Persistent stream reuse requires matching display ID AND confirmed self-exclusion.
        XCTAssertTrue(ScreenCaptureManager.shouldReuseStream(hasStream: true, streamDisplayID: 1, targetDisplayID: 1, streamExcludedSelf: true))
        XCTAssertFalse(ScreenCaptureManager.shouldReuseStream(hasStream: true, streamDisplayID: 1, targetDisplayID: 1, streamExcludedSelf: false))
        XCTAssertFalse(ScreenCaptureManager.shouldReuseStream(hasStream: true, streamDisplayID: 1, targetDisplayID: 2, streamExcludedSelf: true))
        XCTAssertFalse(ScreenCaptureManager.shouldReuseStream(hasStream: false, streamDisplayID: 1, targetDisplayID: 1, streamExcludedSelf: true))
    }

    // MARK: - 8. Pointer Marker Default-Off, Sleep Dedup, Trigger Guards & Picture-Px Hint

    private func makeCapturedFrameWithGeometry(
        displayID: CGDirectDisplayID = 1,
        originX: Double = 0,
        originY: Double = 0,
        screenWidth: Double = 2560,
        screenHeight: Double = 1440,
        imageWidth: Int = 1280,
        imageHeight: Int = 720,
        r: UInt8 = 255,
        g: UInt8 = 255,
        b: UInt8 = 255,
        thumbByte: UInt8 = 200
    ) throws -> CapturedFrame {
        let cg = try makeSolidImage(width: imageWidth, height: imageHeight, r: r, g: g, b: b)
        let jpg = try encodeJPEG(cg)
        let geom = DisplayGeometry(
            displayID: displayID,
            originX: originX,
            originY: originY,
            screenWidth: screenWidth,
            screenHeight: screenHeight,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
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

    @MainActor
    func testDefaultPointerMarkerDisabledPreservesRawJPEGAndEmitsPicturePixelHint() async throws {
        // Non-1.0 ptScale (2.0: 1280x720 picture -> 2560x1440 screen) with non-zero display origin
        // verifies picture-pixel hint uses geometry.toImage without coordinate double-scaling.
        let postFrame = try makeCapturedFrameWithGeometry(
            displayID: 1,
            originX: 100,
            originY: 50,
            screenWidth: 2560,
            screenHeight: 1440,
            imageWidth: 1280,
            imageHeight: 720,
            r: 255,
            g: 255,
            b: 255,
            thumbByte: 200
        )
        let rawOriginalBytes = Data(postFrame.jpegData)
        let transport = RecordingMockTransport()
        let cfg = EnvConfig(values: [:])

        let session = DesktopSession(
            state: AppState(),
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameHook: { _ in postFrame },
            audioStartHook: {},
            clickActionHook: { _, _, _, _ in },
            moveActionHook: { _ in },
            postActionSleepHook: { _ in }
        )

        session.submitTextPrompt("Click and drag on scaled display")
        let initialSent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(initialSent)
        let initialText = await transport.userTexts[0].text
        XCTAssertFalse(initialText.contains("Last pointer:"))

        // Batch 1: move + click -> unannotated raw JPEG + picture-pixel click hint.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 220,140\nclick\n"))
        session.dispatchEventForTesting(.responseDone)
        let cont1Sent = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(cont1Sent)

        let cont1 = await transport.userTexts[1]
        XCTAssertEqual(cont1.attachedJPEG, rawOriginalBytes, "Default pointerMarkerEnabled=false must send raw unannotated JPEG")
        XCTAssertTrue(
            cont1.text.contains("Last pointer: click at (220,140) in picture px"),
            "Expected exact picture-pixel hint in continuation header, got:\n\(cont1.text)"
        )
        XCTAssertFalse(
            cont1.text.contains("Last pointer: click at (540,330)"),
            "Hint must report picture pixels, not screen points"
        )

        // Batch 2: standalone move -> move hint.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 640,360\n"))
        session.dispatchEventForTesting(.responseDone)
        let cont2Sent = await waitUntil { await transport.userTexts.count == 3 }
        XCTAssertTrue(cont2Sent)

        let cont2 = await transport.userTexts[2]
        XCTAssertEqual(cont2.attachedJPEG, rawOriginalBytes)
        XCTAssertTrue(
            cont2.text.contains("Last pointer: move at (640,360) in picture px"),
            "Expected move picture-pixel hint, got:\n\(cont2.text)"
        )

        // Batch 3: mouse button hold (`hold left`, cmd.button != nil) -> hold hint.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("hold left\n"))
        session.dispatchEventForTesting(.responseDone)
        let cont3Sent = await waitUntil { await transport.userTexts.count == 4 }
        XCTAssertTrue(cont3Sent)

        let cont3 = await transport.userTexts[3]
        XCTAssertEqual(cont3.attachedJPEG, rawOriginalBytes)
        XCTAssertTrue(
            cont3.text.contains("Last pointer: hold at (640,360) in picture px"),
            "Expected mouse-button hold picture-pixel hint, got:\n\(cont3.text)"
        )

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("release\nstop\n"))
        session.dispatchEventForTesting(.responseDone)
    }

    @MainActor
    func testOptInPointerMarkerDrawsCrosshairAndPreservesSleepScreenSnapshotDedup() async throws {
        let initialFrame = try makeCapturedFrameWithGeometry(
            displayID: 1,
            screenWidth: 2560,
            screenHeight: 1440,
            imageWidth: 1280,
            imageHeight: 720,
            r: 230,
            g: 230,
            b: 230,
            thumbByte: 100
        )
        let postClickFrame = try makeCapturedFrameWithGeometry(
            displayID: 1,
            screenWidth: 2560,
            screenHeight: 1440,
            imageWidth: 1280,
            imageHeight: 720,
            r: 255,
            g: 255,
            b: 255,
            thumbByte: 200
        )
        let postClickOriginalBytes = Data(postClickFrame.jpegData)
        let captureCount = SharedLockedBox<Int>(0)
        let transport = RecordingMockTransport()
        let cfg = EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "1"])

        let session = DesktopSession(
            state: AppState(),
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameHook: { _ in
                var current = 0
                captureCount.mutate { $0 += 1; current = $0 }
                return current == 1 ? initialFrame : postClickFrame
            },
            audioStartHook: {},
            clickActionHook: { _, _, _, _ in },
            moveActionHook: { _ in },
            postActionSleepHook: { _ in }
        )

        session.submitTextPrompt("Click and wait")
        let initialSent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(initialSent)

        // Batch 1: pointer click keeps raw unannotated JPEG (even if legacy env var is set) AND records SleepScreenSnapshot.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 220,140\nclick\n"))
        session.dispatchEventForTesting(.responseDone)
        let cont1Sent = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(cont1Sent)

        let cont1 = await transport.userTexts[1]
        let outboundJPEG = try XCTUnwrap(cont1.attachedJPEG)
        XCTAssertEqual(outboundJPEG, postClickOriginalBytes, "PointerMarkerAnnotator removed (#121): outbound JPEG must remain unannotated")
        XCTAssertTrue(cont1.text.contains("Last pointer: click at (220,140) in picture px"))

        // Batch 2: sleep-only batch on unchanged screen MUST deduplicate even though Batch 1 JPEG was annotated!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("sleep 1000\n"))
        session.dispatchEventForTesting(.responseDone)
        let cont2Sent = await waitUntil { await transport.userTexts.count == 3 }
        XCTAssertTrue(cont2Sent)

        let cont2 = await transport.userTexts[2]
        XCTAssertTrue(
            cont2.attachedImages.isEmpty,
            "SleepScreenSnapshot dedup must omit redundant JPEG after an annotated pointer turn"
        )
        XCTAssertTrue(
            cont2.text.contains("[Screen unchanged after sleep]"),
            "Expected sleep dedup marker in continuation header, got:\n\(cont2.text)"
        )
        XCTAssertFalse(cont2.text.contains("Last pointer:"), "Sleep-only batch must not emit a stale pointer hint")
    }

    @MainActor
    func testKeyboardHoldDoesNotMarkPointerBatchOrDrawStaleCrosshair() async throws {
        // Direct predicate checks for pointer-marker command classification.
        XCTAssertTrue(DesktopSession.isPointerMarkerCommand(try DesktopCommandSyntax.parseCommandLine("move 100,100")))
        XCTAssertTrue(DesktopSession.isPointerMarkerCommand(try DesktopCommandSyntax.parseCommandLine("click")))
        XCTAssertTrue(DesktopSession.isPointerMarkerCommand(try DesktopCommandSyntax.parseCommandLine("hold left")))
        XCTAssertFalse(DesktopSession.isPointerMarkerCommand(try DesktopCommandSyntax.parseCommandLine("hold cmd")))
        XCTAssertFalse(DesktopSession.isPointerMarkerCommand(try DesktopCommandSyntax.parseCommandLine("hold shift")))

        let frame = try makeCapturedFrameWithGeometry(
            displayID: 1,
            screenWidth: 2560,
            screenHeight: 1440,
            imageWidth: 1280,
            imageHeight: 720,
            r: 255,
            g: 255,
            b: 255,
            thumbByte: 200
        )
        let rawOriginalBytes = Data(frame.jpegData)
        let transport = RecordingMockTransport()
        let cfg = EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "1"])

        let session = DesktopSession(
            state: AppState(),
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            captureFrameHook: { _ in frame },
            audioStartHook: {},
            clickActionHook: { _, _, _, _ in },
            moveActionHook: { _ in },
            postActionSleepHook: { _ in }
        )

        session.submitTextPrompt("Click then hold modifier key")
        let initialSent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(initialSent)

        // Turn 1: establish cached `lastPointerScreenPoint` at picture (220,140).
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 220,140\nclick\n"))
        session.dispatchEventForTesting(.responseDone)
        let cont1Sent = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(cont1Sent)
        XCTAssertNotNil(session.lastPointerScreenPoint)
        let cont1JPEG = await transport.userTexts[1].attachedJPEG
        XCTAssertEqual(cont1JPEG, rawOriginalBytes)
        let cont1Text = await transport.userTexts[1].text
        XCTAssertTrue(cont1Text.contains("Last pointer: click at (220,140) in picture px"))

        // Turn 2: pure keyboard `hold cmd` + `release` must NOT mark pointer batch or draw stale crosshair.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("hold cmd\nrelease\n"))
        session.dispatchEventForTesting(.responseDone)
        let cont2Sent = await waitUntil { await transport.userTexts.count == 3 }
        XCTAssertTrue(cont2Sent)

        let cont2 = await transport.userTexts[2]
        let cont2JPEG = try XCTUnwrap(cont2.attachedJPEG)
        XCTAssertEqual(cont2JPEG, rawOriginalBytes, "Keyboard `hold cmd` must not draw a stale crosshair")
        let decoded = try decodeRGBABytes(fromJPEG: cont2JPEG)
        let redPixels = countMatchingPixels(
            in: decoded,
            around: 220,
            centerY: 140,
            radius: 26,
            predicate: { r, g, b in r > 180 && g < 85 && b < 85 }
        )
        XCTAssertEqual(redPixels, 0, "Expected zero red crosshair pixels after pure keyboard hold")
        XCTAssertFalse(cont2.text.contains("Last pointer:"), "Keyboard `hold cmd` must not emit a Last pointer hint")
    }

    @MainActor
    func testOutOfDisplayPointerIsNotClampedToEdgeDuringCrossDisplayPeek() async throws {
        let mainID = CGMainDisplayID()
        let secondaryID = mainID &+ 200
        let display1Rect = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let display2Rect = CGRect(x: 1512, y: 0, width: 1920, height: 1080)
        let displays = [
            DisplayDescriptor(displayID: mainID, bounds: display1Rect, backingScaleFactor: 2.0, isMain: true, name: "Main"),
            DisplayDescriptor(displayID: secondaryID, bounds: display2Rect, backingScaleFactor: 2.0, isMain: false, name: "External")
        ]

        let frame1 = try makeCapturedFrameWithGeometry(
            displayID: mainID,
            originX: Double(display1Rect.origin.x),
            originY: Double(display1Rect.origin.y),
            screenWidth: Double(display1Rect.width),
            screenHeight: Double(display1Rect.height),
            imageWidth: 1280,
            imageHeight: 831,
            r: 255,
            g: 255,
            b: 255,
            thumbByte: 180
        )
        let frame2 = try makeCapturedFrameWithGeometry(
            displayID: secondaryID,
            originX: Double(display2Rect.origin.x),
            originY: Double(display2Rect.origin.y),
            screenWidth: Double(display2Rect.width),
            screenHeight: Double(display2Rect.height),
            imageWidth: 1280,
            imageHeight: 720,
            r: 255,
            g: 255,
            b: 255,
            thumbByte: 210
        )
        let frame2OriginalBytes = Data(frame2.jpegData)

        let coordinatorBox = SharedLockedBox<MultiDisplayCoordinator?>(nil)
        let physicalDisplayBox = SharedLockedBox<CGDirectDisplayID>(mainID)
        let transport = RecordingMockTransport()
        let state = AppState()
        state.singleDisplayMode = false
        state.followsDisplays = true
        let cfg = EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "1"])
        let eventsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-peek-telemetry-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: eventsURL) }
        let telemetry = TelemetryLogger(
            config: cfg,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )

        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: telemetry,
            actionGate: ActionGate(),
            captureFrameHook: { _ in
                let fence = coordinatorBox.value?.snapshot()
                let targetID = fence?.pendingDisplayID ?? fence?.activeDisplayID ?? mainID
                return targetID == secondaryID ? frame2 : frame1
            },
            audioStartHook: {},
            clickActionHook: { _, _, _, _ in },
            moveActionHook: { pt in
                physicalDisplayBox.value = display2Rect.contains(pt) ? secondaryID : mainID
            },
            postActionSleepHook: { _ in }
        )
        coordinatorBox.value = session.multiDisplayCoordinator
        session.onlineDisplaysProvider = { displays }
        session.physicalCursorDisplayProvider = { physicalDisplayBox.value }

        session.submitTextPrompt("Click Display 1 then peek Display 2")
        let initialSent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(initialSent)

        // Initial capture includes the multi-display thumbnail strip.
        let layout = try XCTUnwrap(session.lastMultiDisplayLayout)
        let thumb2 = try XCTUnwrap(layout.thumbnails.first(where: { $0.displayID == secondaryID }))
        let thumbX = Int(thumb2.slotRect.midX.rounded())
        let thumbY = Int(thumb2.slotRect.midY.rounded())

        // Turn 1: click on Display 1 (sets `lastPointerScreenPoint` on Display 1 AND `hadPointerCommandInBatch = true`),
        // then hover Display 2's bottom thumbnail and click to peek Display 2 in the same batch.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 220,140\nclick\nmove \(thumbX),\(thumbY)\nclick\n"))
        session.dispatchEventForTesting(.responseDone)
        let cont1Sent = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(cont1Sent)
        XCTAssertTrue(state.isPeekingDisplay)

        let ptrOnDisplay1 = try XCTUnwrap(session.lastPointerScreenPoint)
        XCTAssertTrue(display1Rect.contains(ptrOnDisplay1))
        XCTAssertFalse(display2Rect.contains(ptrOnDisplay1))

        // Direct guard check: an out-of-bounds pointer on Display 1 must never produce a clamped Display 2 hint
        // and Display 2's raw JPEG stays unmutated.
        XCTAssertEqual(frame2.jpegData, frame2OriginalBytes)
        XCTAssertNil(
            DesktopSession.formatLastPointerHint(
                action: .click,
                screenPoint: ptrOnDisplay1,
                geometry: frame2.geometry
            ),
            "Out-of-bounds pointer must not produce a Last pointer hint"
        )

        // End-to-end cross-display Peek continuation: Display 2 main view (y in 0..<720) must have
        // zero edge-clamped red crosshair pixels and no out-of-bounds Last pointer hint.
        let cont1 = await transport.userTexts[1]
        let cont1JPEG = try XCTUnwrap(cont1.attachedJPEG)
        let decodedPeek = try decodeRGBABytes(fromJPEG: cont1JPEG)
        var clampedEdgeRedPixels = 0
        for y in 0..<720 {
            for x in 0..<30 {
                let px = pixelRGB(in: decodedPeek, x: x, y: y)
                if px.r > 180 && px.g < 85 && px.b < 85 {
                    clampedEdgeRedPixels += 1
                }
            }
        }
        XCTAssertEqual(clampedEdgeRedPixels, 0, "Cross-display Peek must not clamp Display 1 pointer onto Display 2's left edge")
        XCTAssertFalse(
            cont1.text.contains("Last pointer:"),
            "Cross-display Peek must not emit an out-of-bounds Last pointer hint, got:\n\(cont1.text)"
        )

        // Verify telemetry logged screen coordinates for real Display 1 pointer steps,
        // but NOT for thumbnail hover (`thumbnail_pointer`) or thumbnail peek (`thumbnail_peek`).
        let jsonl = try String(contentsOf: eventsURL, encoding: .utf8)
        let toolCalls: [[String: Any]] = jsonl
            .split(separator: "\n")
            .compactMap { line in
                guard let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (obj["name"] as? String) == "tool.call" else {
                    return nil
                }
                return obj
            }
        XCTAssertEqual(toolCalls.count, 4)
        XCTAssertNotNil(toolCalls[0]["screen_x"], "Real Display 1 move must log screen_x")
        XCTAssertNotNil(toolCalls[1]["screen_x"], "Real Display 1 click must log screen_x")
        XCTAssertNil(toolCalls[2]["screen_x"], "Thumbnail hover must NOT log previous physical cursor screen_x")
        XCTAssertNil(toolCalls[2]["screen_y"], "Thumbnail hover must NOT log previous physical cursor screen_y")
        XCTAssertNil(toolCalls[3]["screen_x"], "Thumbnail peek click must NOT log previous physical cursor screen_x")
        XCTAssertNil(toolCalls[3]["screen_y"], "Thumbnail peek click must NOT log previous physical cursor screen_y")

        // Turn 2: committing a real move inside Display 2's main view DOES emit Display 2 picture-pixel hint
        // while keeping outbound JPEG raw and unannotated (#121).
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 640,360\n"))
        session.dispatchEventForTesting(.responseDone)
        let cont2Sent = await waitUntil { await transport.userTexts.count == 3 }
        XCTAssertTrue(cont2Sent)
        XCTAssertFalse(state.isPeekingDisplay)

        let cont2 = await transport.userTexts[2]
        XCTAssertTrue(
            cont2.text.contains("Last pointer: move at (640,360) in picture px"),
            "Real move committed on Display 2 must emit exact Display 2 picture-pixel hint, got:\n\(cont2.text)"
        )
        let cont2JPEG = try XCTUnwrap(cont2.attachedJPEG)
        let decodedCommit = try decodeRGBABytes(fromJPEG: cont2JPEG)
        let commitRedPixels = countMatchingPixels(
            in: decodedCommit,
            around: 640,
            centerY: 360,
            radius: 26,
            predicate: { r, g, b in r > 180 && g < 85 && b < 85 }
        )
        XCTAssertEqual(commitRedPixels, 0, "PointerMarkerAnnotator removed (#121): Display 2 JPEG must contain zero red crosshair pixels")
    }

    @MainActor
    func testPointerHintEdgeClampingLightweightBatchMetadataAndAtomicCapture() async throws {
        // 1. Edge clamping: x=2559, y=1439 on a 2560x1440 -> 1280x720 display maps to (1279.5, 719.5),
        //    which must clamp to valid pixel indices (1279,719) instead of out-of-bounds (1280,720).
        let scaledGeom = DisplayGeometry(
            displayID: 1,
            originX: 0,
            originY: 0,
            screenWidth: 2560,
            screenHeight: 1440,
            imageWidth: 1280,
            imageHeight: 720,
            backingScaleFactor: 2.0
        )
        XCTAssertEqual(
            DesktopSession.formatLastPointerHint(
                action: .click,
                screenPoint: CGPoint(x: 2559, y: 1439),
                geometry: scaledGeom
            ),
            "click at (1279,719) in picture px"
        )
        XCTAssertEqual(
            DesktopSession.formatLastPointerHint(
                action: .move,
                screenPoint: CGPoint(x: 0, y: 0),
                geometry: scaledGeom
            ),
            "move at (0,0) in picture px"
        )
        XCTAssertNil(
            DesktopSession.formatLastPointerHint(
                action: .click,
                screenPoint: CGPoint(x: 2560, y: 1440),
                geometry: scaledGeom
            )
        )

        let offsetGeom = DisplayGeometry(
            displayID: 2,
            originX: 100,
            originY: 50,
            screenWidth: 2560,
            screenHeight: 1440,
            imageWidth: 1280,
            imageHeight: 720,
            backingScaleFactor: 2.0
        )
        XCTAssertEqual(
            DesktopSession.formatLastPointerHint(
                action: .click,
                screenPoint: CGPoint(x: 100 + 2559, y: 50 + 1439),
                geometry: offsetGeom
            ),
            "click at (1279,719) in picture px"
        )

        // 2. Multi-frame debug mode (`maxBatchScreenshots: 3`, `SKYDIVE_POINTER_MARKER=1`) with
        //    non-hook `commandExecutor` path: lightweight `batchScreenshotMetadata` (no CapturedFrame
        //    retention) preserves picture-px hint, atomic pointer coordinate capture, and sleep dedup.
        let frame = try makeCapturedFrameWithGeometry(
            displayID: 1,
            originX: 0,
            originY: 0,
            screenWidth: 2560,
            screenHeight: 1440,
            imageWidth: 1280,
            imageHeight: 720,
            r: 255,
            g: 255,
            b: 255,
            thumbByte: 200
        )
        let transport = RecordingMockTransport()
        let cfg = EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "1"])
        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            postActionSleep: { _ in }
        )
        let session = DesktopSession(
            state: AppState(),
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            environment: env,
            maxBatchScreenshots: 3
        )

        session.submitTextPrompt("Multi-frame click then sleep")
        let initSent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(initSent)

        // Batch 1: move + click via default CommandExecutor (no move/click hooks) -> captures mid-batch
        // screenshot metadata without retaining CapturedFrame, annotates pointer, and emits exact hint.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 220,140\nclick\n"))
        session.dispatchEventForTesting(.responseDone)
        let cont1Sent = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(cont1Sent)

        let cont1 = await transport.userTexts[1]
        XCTAssertTrue(
            cont1.text.contains("Last pointer: click at (220,140) in picture px"),
            "Atomic pointer capture on CommandExecutor path must emit exact picture-px hint, got:\n\(cont1.text)"
        )
        XCTAssertTrue(session.replyState.batchScreenshotMetadata.isEmpty, "replyState.reset must clear batchScreenshotMetadata")

        // Batch 2: sleep-only batch on unchanged screen still deduplicates using the lightweight SleepScreenSnapshot!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("sleep 1000\n"))
        session.dispatchEventForTesting(.responseDone)
        let cont2Sent = await waitUntil { await transport.userTexts.count == 3 }
        XCTAssertTrue(cont2Sent)

        let cont2 = await transport.userTexts[2]
        XCTAssertTrue(cont2.attachedImages.isEmpty, "Multi-frame lightweight SleepScreenSnapshot must still deduplicate sleep")
        XCTAssertTrue(cont2.text.contains("[Screen unchanged after sleep]"))
    }

    // MARK: - 9. AudioCaptureEngine Mute After Shifted Chunk Slicing

    func testAudioEngineSetMutedAfterChunkSlicingWithLeftoverTailBytesProducesZeroBasedChunksWithoutCrash() throws {
        let engine = AudioCaptureEngine()
        defer { engine.stop() }

        let emittedChunks = SharedLockedBox<[Data]>([])
        engine.onPCMChunk = { chunk in
            emittedChunks.mutate { $0.append(chunk) }
        }

        // 1. Live `processInputBuffer` path: 2,400 samples @ 24 kHz = 4,800 PCM16 bytes
        //    -> emits 2 * 1,920-byte chunks and leaves a 960-byte tail in `pendingPCM`,
        //    then immediately calls `setMuted(true)` while previously emitted chunks remain retained.
        let monoFmt = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)
        )
        let converter = try AudioCaptureEngine.makeCaptureConverter(from: monoFmt)
        let frames: AVAudioFrameCount = 2_400
        let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: monoFmt, frameCapacity: frames))
        buf.frameLength = frames
        let ptr = try XCTUnwrap(buf.floatChannelData?[0])
        for i in 0..<Int(frames) {
            ptr[i] = 0.25 * sinf(2.0 * Float.pi * 440.0 * Float(i) / 24_000.0)
        }

        for _ in 0..<60 {
            engine.processInputBuffer(buf, captureConverter: converter)
            engine.setMuted(true)
            engine.setMuted(false)
        }

        let liveChunks = emittedChunks.value
        XCTAssertEqual(liveChunks.count, 120, "60 cycles * 2 chunks/cycle must emit 120 chunks without crashing")
        for chunk in liveChunks {
            XCTAssertEqual(chunk.count, AudioCaptureEngine.chunkBytes)
            XCTAssertEqual(chunk.startIndex, 0, "Every emitted PCM chunk must be a zero-based Data copy")
        }

        // 2. External PCM16 ingestion path: verify leftover tail bytes are discarded cleanly on `setMuted(true)`
        //    and multi-chunk + cross-callback tail compaction preserves exact byte boundaries.
        emittedChunks.mutate { $0.removeAll() }
        engine.enableExternalFixtureInput { _ in }
        try engine.start()

        var chunkPlusTail = Data(repeating: 0x11, count: AudioCaptureEngine.chunkBytes)
        chunkPlusTail.append(Data(repeating: 0x22, count: 960))
        XCTAssertTrue(engine.ingestExternalPCM16Chunk(chunkPlusTail))
        XCTAssertEqual(emittedChunks.value.count, 1)
        XCTAssertEqual(emittedChunks.value[0].startIndex, 0)
        XCTAssertEqual(emittedChunks.value[0], Data(repeating: 0x11, count: AudioCaptureEngine.chunkBytes))

        // Mute immediately while 960 bytes of 0x22 remain in `pendingPCM` and the emitted 0x11 chunk is still retained.
        engine.setMuted(true)
        XCTAssertTrue(engine.ingestExternalPCM16Chunk(Data(repeating: 0x99, count: AudioCaptureEngine.chunkBytes)))
        XCTAssertEqual(emittedChunks.value.count, 1, "Frames ingested while muted must not emit chunks")

        // Unmute and feed a clean chunk of 0x33 -> must NOT contain stale pre-mute 0x22 tail bytes.
        engine.setMuted(false)
        XCTAssertTrue(engine.ingestExternalPCM16Chunk(Data(repeating: 0x33, count: AudioCaptureEngine.chunkBytes)))
        XCTAssertEqual(emittedChunks.value.count, 2)
        XCTAssertEqual(emittedChunks.value[1].startIndex, 0)
        XCTAssertEqual(emittedChunks.value[1], Data(repeating: 0x33, count: AudioCaptureEngine.chunkBytes))

        // Multi-chunk single callback (3 full chunks + 480-byte tail), followed by completing 1,440 bytes.
        var multi = Data()
        multi.append(Data(repeating: 0x41, count: AudioCaptureEngine.chunkBytes))
        multi.append(Data(repeating: 0x42, count: AudioCaptureEngine.chunkBytes))
        multi.append(Data(repeating: 0x43, count: AudioCaptureEngine.chunkBytes))
        multi.append(Data(repeating: 0x44, count: 480))
        XCTAssertTrue(engine.ingestExternalPCM16Chunk(multi))
        XCTAssertEqual(emittedChunks.value.count, 5)
        XCTAssertEqual(emittedChunks.value[2], Data(repeating: 0x41, count: AudioCaptureEngine.chunkBytes))
        XCTAssertEqual(emittedChunks.value[3], Data(repeating: 0x42, count: AudioCaptureEngine.chunkBytes))
        XCTAssertEqual(emittedChunks.value[4], Data(repeating: 0x43, count: AudioCaptureEngine.chunkBytes))

        XCTAssertTrue(engine.ingestExternalPCM16Chunk(Data(repeating: 0x45, count: AudioCaptureEngine.chunkBytes - 480)))
        XCTAssertEqual(emittedChunks.value.count, 6)
        var expectedCombined = Data(repeating: 0x44, count: 480)
        expectedCombined.append(Data(repeating: 0x45, count: AudioCaptureEngine.chunkBytes - 480))
        XCTAssertEqual(emittedChunks.value[5], expectedCombined)
        XCTAssertTrue(emittedChunks.value.allSatisfy { $0.startIndex == 0 && $0.count == AudioCaptureEngine.chunkBytes })

        // 50 rapid slice-with-tail + mute/unmute stress cycles retaining all emitted chunks.
        for cycle in 0..<50 {
            let b = UInt8(0x50 + (cycle % 32))
            var packet = Data(repeating: b, count: AudioCaptureEngine.chunkBytes)
            packet.append(Data(repeating: 0xEE, count: 640))
            XCTAssertTrue(engine.ingestExternalPCM16Chunk(packet))
            engine.setMuted(true)
            engine.setMuted(false)
        }
        XCTAssertEqual(emittedChunks.value.count, 56)
        XCTAssertTrue(emittedChunks.value.allSatisfy { $0.startIndex == 0 && $0.count == AudioCaptureEngine.chunkBytes })
    }
}
