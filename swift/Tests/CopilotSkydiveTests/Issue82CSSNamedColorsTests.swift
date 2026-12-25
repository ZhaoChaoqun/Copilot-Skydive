import Foundation
import XCTest
@testable import CopilotSkydive

final class Issue82CSSNamedColorsTests: XCTestCase {

    func testCSSNamedColorTableHas148ColorsAndRendersExactRGB() {
        XCTAssertEqual(SkydiveNamedColors.cssNamedColorNames.count, SkydiveNamedColors.cssNamedColorCount)
        XCTAssertEqual(Set(SkydiveNamedColors.cssNamedColorNames).count, 148)

        for name in SkydiveNamedColors.cssNamedColorNames {
            let w3c = SkydiveNamedColors.w3cComponents(name)
            let rendered = DrawnShapeColor.parse(name)
            let resolved = SkydiveNamedColors.resolve(name)
            XCTAssertNotNil(w3c, name)
            XCTAssertNotNil(resolved, name)
            XCTAssertTrue(DesktopCommandSyntax.isValidColor(name), name)
            XCTAssertEqual(rendered.red, resolved?.red ?? -1, accuracy: 1e-12, name)
            XCTAssertEqual(rendered.green, resolved?.green ?? -1, accuracy: 1e-12, name)
            XCTAssertEqual(rendered.blue, resolved?.blue ?? -1, accuracy: 1e-12, name)
            XCTAssertEqual(rendered.alpha, resolved?.alpha ?? -1, accuracy: 1e-12, name)
            guard let w3c, let resolved else { continue }
            if SkydiveNamedColors.themePreservedCSSNames.contains(name) {
                XCTAssertEqual(rendered.name, resolved.canonical, name)
            } else {
                XCTAssertEqual(rendered.red, w3c.red, accuracy: 1e-12, name)
                XCTAssertEqual(rendered.green, w3c.green, accuracy: 1e-12, name)
                XCTAssertEqual(rendered.blue, w3c.blue, accuracy: 1e-12, name)
                XCTAssertEqual(rendered.alpha, 1.0, accuracy: 1e-12, name)
                XCTAssertNotEqual(rendered, .defaultCyan, "\(name) must not fall back to cyan")
            }
        }
    }

    func testThemeColorsAndChineseAliasesKeepExistingRGB() {
        let red = DrawnShapeColor.parse("red")
        XCTAssertEqual(red.name, "red")
        XCTAssertEqual(red.red, 1.0, accuracy: 1e-12)
        XCTAssertEqual(red.green, 0.23, accuracy: 1e-12)
        XCTAssertEqual(red.blue, 0.19, accuracy: 1e-12)

        let chinese = DrawnShapeColor.parse("红色")
        XCTAssertEqual(chinese.name, "red")
        XCTAssertEqual(chinese.red, red.red, accuracy: 1e-12)
        XCTAssertEqual(chinese.green, red.green, accuracy: 1e-12)
        XCTAssertEqual(chinese.blue, red.blue, accuracy: 1e-12)
        XCTAssertEqual(DrawnShapeColor.parse("blue").name, "blue")
        XCTAssertEqual(DrawnShapeColor.parse("cyan"), .defaultCyan)
        XCTAssertNotEqual(DrawnShapeColor.parse("pink"), DrawnShapeColor.parse("magenta"))
        XCTAssertEqual(DrawnShapeColor.parse("grey").name, "gray")
        XCTAssertEqual(DrawnShapeColor.parse("gray"), DrawnShapeColor.parse("grey"))
        XCTAssertEqual(DrawnShapeColor.parse("black").red, 0.08, accuracy: 1e-12)
        XCTAssertEqual(DrawnShapeColor.parse("clear").alpha, 0.0, accuracy: 1e-12)
    }

    func testInkText1WhiteStillParses() throws {
        let cmd = try DesktopCommandSyntax.parseCommandLine("ink text1 white 24 400,200:完成")
        XCTAssertEqual(cmd.ink?.tool, .text1)
        XCTAssertEqual(cmd.ink?.color, "white")
        XCTAssertEqual(cmd.ink?.text, "完成")
        XCTAssertEqual(DrawnShapeColor.parse("white").name, "white")
    }

    func testCSSColorNormalizationAndIssue82Commands() throws {
        func assertHex(_ raw: String, _ hex: UInt32, file: StaticString = #filePath, line: UInt = #line) {
            let parsed = DrawnShapeColor.parse(raw)
            XCTAssertEqual(parsed.red, Double((hex >> 16) & 0xFF) / 255.0, accuracy: 1e-12, file: file, line: line)
            XCTAssertEqual(parsed.green, Double((hex >> 8) & 0xFF) / 255.0, accuracy: 1e-12, file: file, line: line)
            XCTAssertEqual(parsed.blue, Double(hex & 0xFF) / 255.0, accuracy: 1e-12, file: file, line: line)
            XCTAssertEqual(parsed.alpha, 1.0, accuracy: 1e-12, file: file, line: line)
        }

        assertHex("lightblue", 0xADD8E6)
        assertHex("Light-Blue", 0xADD8E6)
        assertHex("light_blue", 0xADD8E6)
        assertHex("deeppink", 0xFF1493)
        assertHex("DeepPink", 0xFF1493)
        assertHex("dark_gray", 0xA9A9A9)
        assertHex("dark-grey", 0xA9A9A9)
        XCTAssertEqual(DrawnShapeColor.parse("dark_gray"), DrawnShapeColor.parse("darkgrey"))
        XCTAssertNotEqual(DrawnShapeColor.parse("dark_gray"), DrawnShapeColor.parse("gray"))
        XCTAssertTrue(DesktopCommandSyntax.isValidColor("light-blue"))
        XCTAssertTrue(DesktopCommandSyntax.isValidColor("DARK_GRAY"))
        XCTAssertFalse(DesktopCommandSyntax.isValidColor("notacolor"))

        let normalized = AnswerStyleResolver.normalizeColor("light-blue")
        XCTAssertTrue(normalized.recognized)
        XCTAssertEqual(normalized.canonical, "lightblue")
        XCTAssertEqual(AnswerStyleResolver.backingTone(for: "lightblue"), .darkHighContrast)
        XCTAssertEqual(AnswerStyleResolver.backingTone(for: "midnightblue"), .lightHighContrast)

        // `#RGB`, `#RRGGBB`, `#RRGGBBAA`, and `transparent` parse & render accurately via the shared color table.
        XCTAssertTrue(DesktopCommandSyntax.isValidColor("#f0a"))
        XCTAssertTrue(DesktopCommandSyntax.isValidColor("#FF1493"))
        XCTAssertTrue(DesktopCommandSyntax.isValidColor("#11223380"))
        XCTAssertTrue(DesktopCommandSyntax.isValidColor("transparent"))
        XCTAssertFalse(DesktopCommandSyntax.isValidColor("#1234"))
        XCTAssertFalse(DesktopCommandSyntax.isValidColor("#f-0-a"))

        let shortHex = DrawnShapeColor.parse("#f0a")
        XCTAssertEqual(shortHex.name, "#f0a")
        XCTAssertEqual(shortHex.red, 1.0, accuracy: 1e-12)
        XCTAssertEqual(shortHex.green, 0.0, accuracy: 1e-12)
        XCTAssertEqual(shortHex.blue, 10.0 / 15.0, accuracy: 1e-12)
        XCTAssertEqual(shortHex.alpha, 1.0, accuracy: 1e-12)

        let alphaHex = DrawnShapeColor.parse("#11223380")
        XCTAssertEqual(alphaHex.red, 0x11 / 255.0, accuracy: 1e-12)
        XCTAssertEqual(alphaHex.green, 0x22 / 255.0, accuracy: 1e-12)
        XCTAssertEqual(alphaHex.blue, 0x33 / 255.0, accuracy: 1e-12)
        XCTAssertEqual(alphaHex.alpha, 0x80 / 255.0, accuracy: 1e-12)

        let box = try DesktopCommandSyntax.parseCommandLine(
            "box 240,240,400,320 blue fill lightblue width 2 canvas canvas_1"
        )
        XCTAssertEqual(box.kind, .box)
        XCTAssertEqual(box.style?.color, "blue")
        XCTAssertEqual(box.style?.fillColor, "lightblue")
        XCTAssertEqual(box.style?.width, 2)
        XCTAssertEqual(box.placement?.canvasID, "canvas_1")
        assertHex(try XCTUnwrap(box.style?.fillColor), 0xADD8E6)
        XCTAssertNotEqual(DrawnShapeColor.parse("lightblue"), .defaultCyan)

        let down = try DesktopCommandSyntax.parseCommandLine("ink pen down deeppink 5 528,285")
        XCTAssertEqual(down.ink?.gesture, .down)
        XCTAssertEqual(down.ink?.color, "deeppink")
        XCTAssertEqual(down.ink?.size, 5)
        XCTAssertEqual(down.ink?.points, [SkydiveAppEvent.Point(x: 528, y: 285)])

        let move = try DesktopCommandSyntax.parseCommandLine("ink pen move deeppink 5 540,300")
        XCTAssertEqual(move.ink?.gesture, .move)
        XCTAssertEqual(move.ink?.color, "deeppink")
        XCTAssertEqual(move.ink?.points, [SkydiveAppEvent.Point(x: 540, y: 300)])

        let up = try DesktopCommandSyntax.parseCommandLine("ink pen up deeppink 5 @120 528,285")
        XCTAssertEqual(up.ink?.tool, .pen)
        XCTAssertEqual(up.ink?.gesture, .up)
        XCTAssertEqual(up.ink?.color, "deeppink")
        XCTAssertEqual(up.ink?.size, 5)
        XCTAssertEqual(up.ink?.speed, 120)
        XCTAssertEqual(up.ink?.points, [SkydiveAppEvent.Point(x: 528, y: 285)])
        assertHex(try XCTUnwrap(up.ink?.color), 0xFF1493)

        let hexDown = try DesktopCommandSyntax.parseCommandLine("ink pen down #f0a 5 528,285")
        XCTAssertEqual(hexDown.ink?.color, "#f0a")
        let hyphenMove = try DesktopCommandSyntax.parseCommandLine("ink pen move light-blue 5 540,300")
        XCTAssertEqual(hyphenMove.ink?.color, "light-blue")
        let underscoreUp = try DesktopCommandSyntax.parseCommandLine("ink pen up dark_gray 5 528,285")
        XCTAssertEqual(underscoreUp.ink?.color, "dark_gray")

        let bare = try DesktopCommandSyntax.parseCommandLine("ink pen up")
        XCTAssertEqual(bare.ink?.gesture, .up)
        XCTAssertTrue(bare.ink?.points.isEmpty ?? false)
        XCTAssertNil(bare.ink?.color)

        let pointOnly = try DesktopCommandSyntax.parseCommandLine("ink pen up 528,285")
        XCTAssertEqual(pointOnly.ink?.points, [SkydiveAppEvent.Point(x: 528, y: 285)])

        XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine("ink pen up notacolor 5 528,285")) { error in
            XCTAssertEqual(error as? DesktopControlError, .unexpectedInkColor)
        }
        XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine("ink pen up deeppink 5 528,285 600,300")) { error in
            XCTAssertEqual(error as? DesktopControlError, .invalidUpSyntax)
        }
    }

    func testShouldContinueAfterResponseBoundedStopErrorSelfHealContract() {
        let box = SkydiveAppEvent.Command(kind: .box)
        // Stop + error with budget -> continue once for self-heal.
        XCTAssertTrue(DesktopSession.shouldContinueAfterResponse(
            executedCommands: [box],
            errorDiagnostics: ["Rejected line 'box ...': invalid"],
            visualReplyTexts: [],
            stoppedByControlCommand: true,
            hungUpByControlCommand: false,
            hasActiveTask: false,
            allowStopErrorSelfHeal: true
        ))
        // Stop + error with exhausted budget -> terminate cleanly.
        XCTAssertFalse(DesktopSession.shouldContinueAfterResponse(
            executedCommands: [box],
            errorDiagnostics: ["Rejected line 'box ...': invalid"],
            visualReplyTexts: [],
            stoppedByControlCommand: true,
            hungUpByControlCommand: false,
            hasActiveTask: false,
            allowStopErrorSelfHeal: false
        ))
        // Hangup + error NEVER self-heals.
        XCTAssertFalse(DesktopSession.shouldContinueAfterResponse(
            executedCommands: [box],
            errorDiagnostics: ["Rejected line 'box ...': invalid"],
            visualReplyTexts: [],
            stoppedByControlCommand: false,
            hungUpByControlCommand: true,
            hasActiveTask: false,
            allowStopErrorSelfHeal: true
        ))
        // Clean stop with no errors NEVER self-heals.
        XCTAssertFalse(DesktopSession.shouldContinueAfterResponse(
            executedCommands: [box],
            errorDiagnostics: [],
            visualReplyTexts: [],
            stoppedByControlCommand: true,
            hungUpByControlCommand: false,
            hasActiveTask: false,
            allowStopErrorSelfHeal: true
        ))
    }

    @MainActor
    func testParseErrorFollowedByStopSelfHealsAtMostOncePerTurnAndResetsAcrossTurns() async throws {
        let transport = SharedMockRealtimeTransport()
        let freshFrameCount = SharedLockedBox(0)
        let completed = SharedLockedBox(false)
        let frame = makeSharedSyntheticFrame()
        let env = DesktopEnvironment(
            captureFrame: { fresh in
                if fresh { freshFrameCount.mutate { $0 += 1 } }
                return frame
            },
            frontmostApp: { ("Fixture", "test.fixture", 101) },
            postActionSleep: { _ in }
        )
        let session = DesktopSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env,
            executorSettings: DesktopInput.Settings(postEvents: false)
        )
        session.onTurnCompleted = { _, error in
            XCTAssertNil(error)
            completed.value = true
        }

        func startTurn(_ prompt: String) async {
            completed.value = false
            let before = await transport.userTexts.count
            session.submitTextPrompt(prompt)
            let sent = await waitUntil { await transport.userTexts.count > before }
            XCTAssertTrue(sent, "Expected initial user turn send for '\(prompt)'")
        }

        func sendReply(_ wire: String, expectContinuation: Bool) async throws {
            let before = await transport.userTexts.count
            let freshBefore = freshFrameCount.value
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta(wire + "\n"))
            session.dispatchEventForTesting(.responseDone)
            let settled = await waitUntil {
                if completed.value { return true }
                return await transport.userTexts.count > before
            }
            XCTAssertTrue(settled, "Response did not settle for:\n\(wire)")
            let sent = await transport.userTexts
            XCTAssertEqual(completed.value, !expectContinuation, wire)
            XCTAssertEqual(sent.count, before + (expectContinuation ? 1 : 0), wire)
            if expectContinuation {
                let continuation = try XCTUnwrap(sent.last)
                XCTAssertTrue(continuation.triggerResponse && continuation.hasJPEG)
                XCTAssertGreaterThan(freshFrameCount.value, freshBefore, "Self-heal must capture a fresh frame")
                XCTAssertTrue(continuation.text.contains("Command errors:"), continuation.text)
                XCTAssertTrue(continuation.text.contains("[Self-heal after command errors]"), continuation.text)
                XCTAssertFalse(continuation.text.contains("stop: Stopped."), continuation.text)
            }
        }

        // Turn 1: first parse error + stop self-heals once; repeated parse error + stop terminates cleanly (bounded = 1).
        await startTurn("Draw a light blue box")
        try await sendReply("box 240,240,400,320 blue fill notacolor width 2\nstop", expectContinuation: true)
        try await sendReply("box 240,240,400,320 blue fill stillinvalid width 2\nstop", expectContinuation: false)

        // Turn 2: budget resets on next user turn; self-heals once, then clean stop finishes.
        await startTurn("Draw another box")
        try await sendReply("box 240,240,400,320 blue fill notacolor width 2\nstop", expectContinuation: true)
        try await sendReply("box 240,240,400,320 blue fill lightblue width 2\nstop", expectContinuation: false)

        // Turn 3: hangup + parse error never self-heals.
        await startTurn("Draw and hang up")
        try await sendReply("box 240,240,400,320 blue fill notacolor width 2\nhangup", expectContinuation: false)

        // Turn 4: explicit user cancel never self-heals even with parse error + stop.
        await startTurn("Cancel")
        try await sendReply("box 240,240,400,320 blue fill notacolor width 2\nstop", expectContinuation: false)
    }

    @MainActor
    func testParseFailureLogsOnlyWireParseError() throws {
        let eventsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("issue82-parse-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: eventsURL) }
        let telemetry = TelemetryLogger(
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )
        let state = AppState()
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            telemetry: telemetry,
            environment: DesktopEnvironment(captureFrame: { _ in nil }),
            executorSettings: DesktopInput.Settings(postEvents: false)
        )
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("box 40,40,240,160 fill notacolor id frame\n"))
        telemetry.flush()

        let lines = try String(contentsOf: eventsURL, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        let events: [[String: Any]] = try lines.compactMap { line in
            guard let data = line.data(using: .utf8) else { return nil }
            return try JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        let wireErrors = events.filter { ($0["name"] as? String) == "wire.parse_error" }
        let commandErrors = events.filter { ($0["name"] as? String) == "command_parse_error" }
        XCTAssertEqual(wireErrors.count, 1)
        XCTAssertEqual(commandErrors.count, 0)
        XCTAssertEqual(wireErrors.first?["raw_line"] as? String, "box 40,40,240,160 fill notacolor id frame")
        XCTAssertFalse((wireErrors.first?["error"] as? String)?.isEmpty ?? true)
    }
}
