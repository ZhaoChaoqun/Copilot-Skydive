import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

final class Protocol32AndSystemPromptTests: XCTestCase {

    // MARK: - Helpers

    private let defaultBounds = DesktopCommandSyntax.PictureBounds(width: 1440, height: 900)

    private func makeHeadlessExecutor(
        target: DesktopInput.Target = .localMac,
        settings: DesktopInput.Settings = DesktopInput.Settings(
            cursorSpeedPreset: .fast,
            clickPacing: .fast,
            symbolicHotkeysEnabled: true,
            localModelCursorEnabled: true,
            postEvents: false
        ),
        delegates: CommandExecutor.Delegates = CommandExecutor.Delegates()
    ) -> CommandExecutor {
        PhysicalInputMonitor.shared.reset()
        var safeDelegates = delegates
        if safeDelegates.checkSecureInput == nil {
            safeDelegates.checkSecureInput = { false }
        }
        if safeDelegates.sleepAsync == nil {
            safeDelegates.sleepAsync = { _ in }
        }
        let noopPeriodGuard = PeriodSubstitutionGuard(
            readEnabled: { false },
            writeEnabled: { _ in }
        )
        return CommandExecutor(
            target: target,
            settings: settings,
            coordinateSpace: DisplayCoordinateSpace(
                frameWidth: 1440,
                frameHeight: 900,
                screenBounds: CGRect(x: 0, y: 0, width: 1440, height: 900)
            ),
            periodGuard: noopPeriodGuard,
            delegates: safeDelegates
        )
    }

    // MARK: - 1. All 31 Command Kinds in `reply` Line Syntax

    func testAll31CommandsParsedInReplySyntax() throws {
        XCTAssertEqual(SkydiveAppEvent.Command.Kind.allCases.count, 31)

        let replySamples: [(String, SkydiveAppEvent.Command.Kind)] = [
            // Pointer & Mouse (4)
            ("move 320,240 600", .move),
            ("click right 2", .click),
            ("scroll -120,40", .scroll),
            ("angle -45.5", .angle),

            // Keyboard, Text & Hotkeys (5)
            ("press cmd+shift+left_bracket", .press),
            ("hold shift", .hold),
            ("release", .release),
            ("text Hello Skydive 👋", .text),
            ("hotkey mission_control", .hotkey),

            // Timing, Review, Inspection & Session Control (6)
            ("sleep 250", .sleep),
            ("confirm 3000 720,450", .confirm),
            ("confirm.cancel", .confirmCancel),
            ("inspect", .inspect),
            ("stop", .stop),
            ("hangup", .hangup),

            // Vector & Glass Annotations (10)
            ("box 10,20,300,200 red width 3 id hero_box", .box),
            ("rect 40,50,240,180 stroke #00aaff width 2 id r1", .rect),
            ("fill 50,60,200,160 fill #ffcc0088 id f1", .fill),
            ("line 10,10,400,300 green width 4 id l1", .line),
            ("circle 500,400,60 blue fill #0000ff33 width 2 id c1", .circle),
            ("arc 500,400,80,0,180 orange width 3 id a1", .arc),
            ("polyline 10,10 100,80 200,40 purple width 2 id poly_1", .polyline),
            ("platter 100,100,500,300 tint #ffffffaa radius 16 id card_1", .platter),
            ("label 120,140 white style title2 font \"Helvetica\" emphasized id lbl_1 : Click [[sf:hand.tap]] here", .label),
            ("annotations.clear", .annotationsClear),

            // Canvas & Ink (3)
            ("canvas open id board_1 title \"Whiteboard\" 100,100,800,600", .canvas),
            ("canvas.list", .canvasList),
            ("ink pen red 4 @500 100,100 200,180", .ink),

            // Task Lifecycle (3)
            ("task.activate task_1", .taskActivate),
            ("task.dismiss task_2", .taskDismiss),
            ("task.finish task_1", .taskFinish),
        ]

        var seenKinds = Set<SkydiveAppEvent.Command.Kind>()
        var parsedByKind: [SkydiveAppEvent.Command.Kind: SkydiveAppEvent.Command] = [:]

        for (line, expectedKind) in replySamples {
            let cmd = try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: defaultBounds)
            XCTAssertEqual(cmd.kind, expectedKind, "Mismatch for line: \(line)")
            seenKinds.insert(cmd.kind)
            parsedByKind[cmd.kind] = cmd
        }

        XCTAssertEqual(seenKinds, Set(SkydiveAppEvent.Command.Kind.allCases))

        // Spot-check parsed payloads
        XCTAssertEqual(parsedByKind[.move]?.point, SkydiveAppEvent.Point(x: 320, y: 240))
        XCTAssertEqual(parsedByKind[.move]?.moveSpeed, .pointsPerSecond(600))
        XCTAssertEqual(parsedByKind[.click]?.button, .right)
        XCTAssertEqual(parsedByKind[.click]?.clickCount, 2)
        XCTAssertEqual(parsedByKind[.scroll]?.scrollDY, -120)
        XCTAssertEqual(parsedByKind[.scroll]?.scrollDX, 40)
        XCTAssertEqual(parsedByKind[.angle]?.angleDegrees, -45.5)
        XCTAssertEqual(parsedByKind[.text]?.text, "Hello Skydive 👋")
        XCTAssertEqual(parsedByKind[.hotkey]?.hotkeyName, "mission_control")
        XCTAssertEqual(parsedByKind[.confirm]?.durationMs, 3000)
        XCTAssertEqual(parsedByKind[.arc]?.placement?.startAngle, 0)
        XCTAssertEqual(parsedByKind[.arc]?.placement?.endAngle, 180)
        XCTAssertEqual(parsedByKind[.label]?.style?.textStyle, .title2)
        XCTAssertEqual(parsedByKind[.label]?.style?.emphasized, true)
        XCTAssertEqual(parsedByKind[.label]?.style?.fontName, "Helvetica")
        XCTAssertEqual(parsedByKind[.label]?.text, "Click [[sf:hand.tap]] here")
        XCTAssertEqual(parsedByKind[.ink]?.ink?.tool, .pen)
        XCTAssertEqual(parsedByKind[.ink]?.ink?.speed, 500)
        XCTAssertEqual(parsedByKind[.taskActivate]?.taskID, "task_1")

        // Verify compact forms & alias forms
        let compactMove = try DesktopCommandSyntax.parseCommandLine("move+20,-15 balanced", pictureBounds: defaultBounds)
        XCTAssertEqual(compactMove.kind, .move)
        XCTAssertEqual(compactMove.point, SkydiveAppEvent.Point(x: 20, y: -15, relativeX: true, relativeY: true))
        XCTAssertEqual(compactMove.moveSpeed, .preset(.balanced))

        let compactScroll = try DesktopCommandSyntax.parseCommandLine("scroll-80,12")
        XCTAssertEqual(compactScroll.scrollDY, -80)
        XCTAssertEqual(compactScroll.scrollDX, 12)

        let compactSleep = try DesktopCommandSyntax.parseCommandLine("sleep450")
        XCTAssertEqual(compactSleep.durationMs, 450)

        let clearAlias = try DesktopCommandSyntax.parseCommandLine("clear")
        XCTAssertEqual(clearAlias.kind, .annotationsClear)

        let confirmCancelAlias = try DesktopCommandSyntax.parseCommandLine("confirm cancel")
        XCTAssertEqual(confirmCancelAlias.kind, .confirmCancel)

        let canvasListAlias = try DesktopCommandSyntax.parseCommandLine("canvas list")
        XCTAssertEqual(canvasListAlias.kind, .canvasList)

        // Direct ink tool verbs without `ink ` prefix
        let directPen = try DesktopCommandSyntax.parseCommandLine("pen2 blue 3 50,50 120,90", pictureBounds: defaultBounds)
        XCTAssertEqual(directPen.kind, .ink)
        XCTAssertEqual(directPen.ink?.tool, .pen2)
    }

    // MARK: - 2. All 31 Command Kinds in `appAction` JSON (`skydive_v1`)

    func testAll31CommandsParsedInAppActionJSON() throws {
        let jsonObjects: [([String: Any], SkydiveAppEvent.Command.Kind)] = [
            (["command": "move", "point": ["x": 200, "y": 150], "speed": "deliberate"], .move),
            (["command": "click", "button": "middle", "count": 2], .click),
            (["command": "scroll", "dy": -60, "dx": 15], .scroll),
            (["command": "angle", "degrees": 90], .angle),

            (["command": "press", "key": "cmd+c"], .press),
            (["command": "hold", "button": "left"], .hold),
            (["command": "release"], .release),
            (["command": "text", "text": "Literal JSON text"], .text),
            (["command": "hotkey", "name": "spotlight"], .hotkey),

            (["command": "sleep", "milliseconds": 150], .sleep),
            (["command": "confirm", "milliseconds": 2000, "point": ["x": 500, "y": 400]], .confirm),
            (["command": "confirm.cancel"], .confirmCancel),
            (["command": "inspect"], .inspect),
            (["command": "stop"], .stop),
            (["command": "hangup"], .hangup),

            (["command": "box", "x1": 10, "y1": 10, "x2": 100, "y2": 80, "color": "red", "id": "b1"], .box),
            (["command": "rect", "x1": 20, "y1": 20, "x2": 120, "y2": 90, "stroke": "blue", "width": 2], .rect),
            (["command": "fill", "x1": 30, "y1": 30, "x2": 130, "y2": 100, "fill": "#00ff0088"], .fill),
            (["command": "line", "x1": 0, "y1": 0, "x2": 200, "y2": 150, "stroke": "green"], .line),
            (["command": "circle", "cx": 400, "cy": 300, "r": 50, "color": "yellow"], .circle),
            (["command": "arc", "cx": 400, "cy": 300, "r": 60, "start": 0, "end": 270, "stroke": "cyan"], .arc),
            (["command": "polyline", "points": [["x": 10, "y": 10], ["x": 90, "y": 40], ["x": 150, "y": 90]], "stroke": "white"], .polyline),
            (["command": "platter", "x1": 80, "y1": 80, "x2": 480, "y2": 260, "tint": "#111111cc", "radius": 18], .platter),
            (["command": "label", "origin": ["x": 100, "y": 120], "text": "Hello", "text_style": "headline", "emphasized": true], .label),
            (["command": "annotations.clear"], .annotationsClear),

            (["command": "canvas", "operation": "open", "id": "notes_board", "title": "Scratch", "x1": 100, "y1": 100, "x2": 700, "y2": 500], .canvas),
            (["command": "canvas.list"], .canvasList),
            (["command": "ink", "tool": "pen3", "gesture": "stroke", "color": "red", "size": 3, "speed": 600, "points": [["x": 10, "y": 10], ["x": 50, "y": 50]]], .ink),

            (["command": "task.activate", "task_id": "task_alpha"], .taskActivate),
            (["command": "task.dismiss", "task_id": "task_beta"], .taskDismiss),
            (["command": "task.finish", "task_id": "task_alpha"], .taskFinish),
        ]

        var seenKinds = Set<SkydiveAppEvent.Command.Kind>()
        for (obj, expectedKind) in jsonObjects {
            let data = try JSONSerialization.data(withJSONObject: obj, options: [])
            let cmd = try DesktopCommandSyntax.parseAppActionJSON(data, pictureBounds: defaultBounds)
            XCTAssertEqual(cmd.kind, expectedKind, "JSON mismatch for \(expectedKind.rawValue)")
            seenKinds.insert(cmd.kind)
        }

        XCTAssertEqual(seenKinds, Set(SkydiveAppEvent.Command.Kind.allCases))
    }

    func testRetiredLegacyVerbsRejectedAndProsePreserved() throws {
        for legacy in ["say", "done", "open_app", "vfs_read", "type_text", "hover", "highlight"] {
            XCTAssertThrowsError(try DesktopCommandSyntax.parseReplyLine("\(legacy) something")) { error in
                XCTAssertEqual(error as? DesktopControlError, .unsupportedCommand(legacy))
            }
        }

        let prose = try DesktopCommandSyntax.parseReplyLine("I will now click the Save button.")
        XCTAssertEqual(prose, .prose("I will now click the Save button."))

        let empty = try DesktopCommandSyntax.parseReplyLine("   ")
        XCTAssertEqual(empty, .empty)

        XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine("Just natural language")) { error in
            XCTAssertEqual(error as? DesktopControlError, .expectedSkydiveAppCommand)
        }
    }

    func testReplyStreamParserHandlesCommandsProseAndPatchBlocks() {
        var parser = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: defaultBounds)
        let chunk1 = "I am checking the UI.\nmove 100,"
        let chunk2 = "200\n*** Begin Patch\n*** Update File: notes.md\n@@\n-a\n+b\n*** End Patch\nstop\n"

        var items = parser.feed(chunk1)
        items.append(contentsOf: parser.feed(chunk2))

        XCTAssertEqual(items.count, 4)
        XCTAssertEqual(items[0], .proseLine("I am checking the UI."))
        if case .command(let cmd) = items[1] {
            XCTAssertEqual(cmd.kind, .move)
            XCTAssertEqual(cmd.point, SkydiveAppEvent.Point(x: 100, y: 200))
        } else {
            XCTFail("Expected move command at index 1")
        }
        if case .patchBlock(let patch) = items[2] {
            XCTAssertTrue(patch.hasPrefix("*** Begin Patch"))
            XCTAssertTrue(patch.hasSuffix("*** End Patch"))
        } else {
            XCTFail("Expected patchBlock at index 2")
        }
        if case .command(let stopCmd) = items[3] {
            XCTAssertEqual(stopCmd.kind, .stop)
        } else {
            XCTFail("Expected stop command at index 3")
        }
    }

    // MARK: - 3. Tier 3 Exact Verbatim `DesktopControlError` Usage Hints

    func testTier3ExactVerbatimErrorStrings() {
        let cases: [(DesktopControlError, String)] = [
            (.useMoveSyntax, "Use move X,Y [SPEED]."),
            (.invalidMoveCoordinates, "Use moveX,Y with two finite coordinates. Absolute coordinates must be within the picture."),
            (.absoluteCoordinatesOutOfPicture, "Absolute mouse coordinates must be within the picture. Use + or - in move for relative offsets."),
            (.invalidMoveSpeed, "Move speed must be finite and at least 1 desktop point per second."),
            (.invalidMouseButton, "Choose left, right, or middle for a mouse button."),
            (.invalidScrollArguments, "Use scrollDY or scrollDY,DX with integer pixels."),
            (.invalidMouseAngle, "Mouse angle must be between -360 and 360 degrees."),
            (.mouseAngleRequiresLocalCursor, "Mouse angle requires a local model cursor."),
            (.keyAlreadyHeld("shift"), "shift is already held. Use release before tapping it."),
            (.useReleaseBeforeText, "Use release before text when any keys or modifiers are held."),
            (.useReleaseBeforeHotkey, "Use release before a symbolic hotkey when keys or mouse buttons are held."),
            (.useReleaseBeforeConfirm, "Use release before confirm."),
            (.oversizedTextCommand, "Oversized text command."),
            (.invalidSleepSyntax, "Use sleep or sleep MILLISECONDS [hard]."),
            (.invalidDuration, "Duration must be a finite, non-negative number of milliseconds."),
            (.confirmRequiresPositiveDuration, "Use confirm MILLISECONDS X,Y with a positive duration."),
            (.confirmRequiresAbsoluteCoordinates, "Use confirm MILLISECONDS X,Y with absolute picture coordinates."),
            (.reviewPending, "A review is pending. Click or press a key when ready, or use confirm cancel to dismiss it."),
            (.clearTakesNoArguments, "Use clear or clear id NAME [canvas CID]."),
            (.inspectTakesNoArguments, "inspect takes no arguments."),
            (.invalidTaskID, "Invalid task ID."),
            (.invalidFontName, "Use an installed font family or PostScript name without quotes, colons, or control characters."),
            (.ambiguousDrawingIDAcrossCanvases("tag1"), "tag1 is ambiguous across canvases. Use unique drawing IDs."),
            (.ambiguousDrawingIDDesktopAndCanvas("tag1"), "tag1 exists on both the desktop and a canvas. Use unique drawing IDs."),
        ]

        for (err, expected) in cases {
            XCTAssertEqual(err.errorDescription, expected, "Mismatch for \(err)")
            XCTAssertEqual(SkydiveSystemPrompt.errorUsageHint(for: err), expected)
        }
    }

    func testParserTriggersExactTier3Errors() {
        XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine("scroll 12.5")) {
            XCTAssertEqual($0 as? DesktopControlError, .invalidScrollArguments)
        }
        XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine("sleep 100 200")) {
            XCTAssertEqual($0 as? DesktopControlError, .invalidSleepSyntax)
        }
        XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine("sleep hard")) {
            XCTAssertEqual($0 as? DesktopControlError, .invalidSleepSyntax)
        }
        XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine("sleep -5")) {
            XCTAssertEqual($0 as? DesktopControlError, .invalidDuration)
        }
        XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine("angle 361")) {
            XCTAssertEqual($0 as? DesktopControlError, .invalidMouseAngle)
        }
        XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine("angle -361")) {
            XCTAssertEqual($0 as? DesktopControlError, .invalidMouseAngle)
        }
        XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine("inspect now")) {
            XCTAssertEqual($0 as? DesktopControlError, .inspectTakesNoArguments)
        }
        XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine("clear all")) {
            XCTAssertEqual($0 as? DesktopControlError, .clearTakesNoArguments)
        }
        XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine("move 2000,100", pictureBounds: defaultBounds)) {
            XCTAssertEqual($0 as? DesktopControlError, .absoluteCoordinatesOutOfPicture)
        }
        XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine("move 100,100 0.5", pictureBounds: defaultBounds)) {
            XCTAssertEqual($0 as? DesktopControlError, .invalidMoveSpeed)
        }
        let oversized = "text " + String(repeating: "a", count: DesktopCommandSyntax.maxTextUTF16Length + 1)
        XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine(oversized)) {
            XCTAssertEqual($0 as? DesktopControlError, .oversizedTextCommand)
        }
        XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine("confirm 0 100,100", pictureBounds: defaultBounds)) {
            XCTAssertEqual($0 as? DesktopControlError, .confirmRequiresPositiveDuration)
        }
        XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine("confirm 1000 +10,+10", pictureBounds: defaultBounds)) {
            XCTAssertEqual($0 as? DesktopControlError, .confirmRequiresAbsoluteCoordinates)
        }
    }

    // MARK: - 4. Tier 1 `SkydiveSystemPrompt.buildSessionPrompt` Dynamic Scaling

    func testTier1SessionPromptDynamicPixelPointScalingAndContent() {
        let retinaConfig = SkydiveSystemPrompt.SessionConfiguration(
            commandFormat: .reply,
            cursorSpeedPreset: .balanced,
            displayPointsPerPixel: 0.5,
            pictureWidth: 2880,
            pictureHeight: 1800,
            defaultStrokeWidthPoints: 2.0,
            platterPaddingPoints: 14.0,
            composerGapPoints: 16.0,
            isLocalMac: true,
            symbolicHotkeysEnabled: true,
            defaultSaveFolder: "~/Documents/SkydiveExports",
            userCustomInstructions: "Always confirm destructive clicks."
        )
        let retinaPrompt = SkydiveSystemPrompt.buildSessionPrompt(config: retinaConfig)

        // Tier-1 is strictly immutable across display geometry, scale, and cursor speed presets (KV cache safe).
        XCTAssertTrue(retinaPrompt.contains("Final visual answers (no TTS): default to `ink text1"))
        XCTAssertTrue(retinaPrompt.contains("auto-fading bottom narration capsule"))
        XCTAssertTrue(retinaPrompt.contains("ink text1 black"))
        XCTAssertTrue(retinaPrompt.contains("ink text1 white"))
        XCTAssertTrue(retinaPrompt.contains("largetitle=26/32pt"))
        XCTAssertTrue(retinaPrompt.contains("title1=22/26pt"))
        XCTAssertTrue(retinaPrompt.contains("body=13/16pt"))
        XCTAssertTrue(retinaPrompt.contains("caption2=10/13pt"))
        XCTAssertFalse(retinaPrompt.contains("2880x1800"), "Dynamic display dimensions must live in Tier-2, never Tier-1")
        // Spotlight fallback & raw-command contract
        XCTAssertTrue(retinaPrompt.contains("hotkey spotlight"))
        XCTAssertTrue(retinaPrompt.contains("NEVER wrap commands in backticks"))

        // All 11 label styles present
        for style in LabelFontStyle.allCases {
            XCTAssertTrue(retinaPrompt.contains("\(style.rawValue)="), "Missing label style \(style.rawValue)")
        }

        // All 34 Symbolic HotKeys present
        for hk in SymbolicHotKey.allCases {
            XCTAssertTrue(retinaPrompt.contains(hk.rawValue), "Missing hotkey \(hk.rawValue)")
        }

        // Default save folder, local Mac drag guidance, fenced custom instructions
        XCTAssertTrue(retinaPrompt.contains("Default save folder: ~/Documents/SkydiveExports"))
        XCTAssertTrue(retinaPrompt.contains("Skydive interpolates the path."))
        XCTAssertTrue(retinaPrompt.contains("## User instructions\n"))
        XCTAssertTrue(retinaPrompt.contains("<user_instructions>\nAlways confirm destructive clicks.\n</user_instructions>"))

        // appAction format + non-local Mac + disabled hotkeys
        let standardConfig = SkydiveSystemPrompt.SessionConfiguration(
            commandFormat: .appAction,
            cursorSpeedPreset: .deliberate,
            displayPointsPerPixel: 1.0,
            pictureWidth: 1440,
            pictureHeight: 900,
            isLocalMac: false,
            symbolicHotkeysEnabled: false
        )
        let standardPrompt = SkydiveSystemPrompt.buildSessionPrompt(config: standardConfig)
        XCTAssertTrue(standardPrompt.contains("largetitle=26/32pt"))
        XCTAssertTrue(standardPrompt.contains("Output contract (`appAction` / `skydive_v1`):"))
        XCTAssertTrue(standardPrompt.contains("enabled: no"))
        XCTAssertFalse(standardPrompt.contains("Skydive interpolates the path."))

        // Cursor speed preset & display geometry belong in Tier-2, NOT Tier-1
        let fastPrompt = SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(cursorSpeedPreset: .fast)
        )
        let balancedPrompt = SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(cursorSpeedPreset: .balanced)
        )
        XCTAssertEqual(fastPrompt, balancedPrompt, "Tier-1 prompt must remain byte-identical across cursor speed presets")

        let deliberateHeader = SkydiveSystemPrompt.buildTurnHeader(
            SkydiveSystemPrompt.TurnState(
                dateString: "2026-12-30",
                timeString: "10:00:00",
                monotonicSeconds: 10.0,
                frameTimestampSeconds: 9.9,
                pictureWidth: 2880,
                pictureHeight: 1800,
                displayPointsPerPixel: 0.5,
                cursorSpeedPreset: .deliberate
            )
        )
        XCTAssertTrue(deliberateHeader.contains("Picture: 2880x1800 px (points_per_pixel: 0.5, default_text1_px: 40)"))
        XCTAssertTrue(deliberateHeader.contains("Cursor speed: deliberate"))
        let fastDefaultHeader = SkydiveSystemPrompt.buildTurnHeader(
            SkydiveSystemPrompt.TurnState(
                dateString: "2026-12-30",
                timeString: "10:00:00",
                monotonicSeconds: 10.0,
                frameTimestampSeconds: 9.9,
                cursorSpeedPreset: .fast
            )
        )
        XCTAssertFalse(fastDefaultHeader.contains("Cursor speed:"), "Default `.fast` preset should be omitted from Tier-2")
    }

    func testTier1TreatsVisibleDrawingsAsFeedbackRatherThanClickTargets() {
        for format in [SkydiveSystemPrompt.CommandFormat.reply, .appAction] {
            let prompt = SkydiveSystemPrompt.buildSessionPrompt(config: .init(commandFormat: format))
            XCTAssertTrue(prompt.contains("Floating canvases and committed desktop drawings (including answers) are visible in screenshots"))
            XCTAssertTrue(prompt.contains("avoid duplicates"))
            XCTAssertTrue(prompt.contains("Never click your own decorations or labels"))
            XCTAssertTrue(prompt.contains("Never click your Canvas title bar, close (×) button, or trash (clear) button"))
            XCTAssertTrue(prompt.contains("Use `canvas close`, `canvas clear`, or `canvas move` instead"))
            XCTAssertFalse(prompt.localizedCaseInsensitiveContains("Canvas is invisible in screenshots"))
        }
    }

    func testTier1SessionPromptIncludesAppAgnosticPinyinContactSearchFallback() {
        let expectedRule = #"After an observed zero-match search for a person or contact by a Chinese/non-Latin name, retry with romanized Pinyin (e.g., "Given Family" or "Family Given")."#
        let expectedDockRule = "Dock-first app launch: when launching or switching to an app that is not frontmost and whose icon is clearly visible on the Dock, click its Dock icon directly in 1 step"
        let disallowedAppNames = ["Teams", "Slack", "Outlook", "WeChat", "Messages", "WhatsApp"]

        for format in [SkydiveSystemPrompt.CommandFormat.reply, .appAction] {
            let prompt = SkydiveSystemPrompt.buildSessionPrompt(
                config: SkydiveSystemPrompt.SessionConfiguration(commandFormat: format)
            )
            XCTAssertTrue(
                prompt.contains(expectedRule),
                "Expected Pinyin contact search fallback rule in \(format.rawValue) Tier-1 session prompt"
            )
            let occurrences = prompt.components(separatedBy: expectedRule).count - 1
            XCTAssertEqual(occurrences, 1, "Fallback rule should appear once without duplication in \(format.rawValue) prompt")

            XCTAssertTrue(
                prompt.contains(expectedDockRule),
                "Expected Dock-first app launch preference in \(format.rawValue) Tier-1 session prompt"
            )
            let dockOccurrences = prompt.components(separatedBy: expectedDockRule).count - 1
            XCTAssertEqual(dockOccurrences, 1, "Dock-first rule should appear once without duplication in \(format.rawValue) prompt")

            for appName in disallowedAppNames {
                XCTAssertFalse(
                    prompt.localizedCaseInsensitiveContains(appName),
                    "Tier-1 session prompt (\(format.rawValue)) should remain app-agnostic and not hardcode \(appName)"
                )
            }
        }
    }

    func testTier1TransitionsEndTheBatchWithoutEndingTheTask() throws {
        for format in [SkydiveSystemPrompt.CommandFormat.reply, .appAction] {
            let prompt = SkydiveSystemPrompt.buildSessionPrompt(config: .init(commandFormat: format))
            let start = try XCTUnwrap(prompt.range(of: "## Examples\n"))
            let guidance = prompt[..<start.lowerBound]
            XCTAssertTrue(guidance.contains("waiting does not verify success"))
            XCTAssertTrue(guidance.contains("try another appropriate route"))
            XCTAssertTrue(guidance.contains("clears a non-empty query; a second closes Spotlight"))
            XCTAssertTrue(guidance.contains("clears an already-focused Spotlight query box, and otherwise toggles Spotlight"))
            XCTAssertFalse(guidance.contains("sleep 800"), "Generic mandatory sleep 800 nudge must be absent from \(format.rawValue)")
            switch format {
            case .reply:
                XCTAssertTrue(guidance.contains("NEVER pair trailing `sleep` with `stop`"))
                XCTAssertTrue(guidance.contains("one `press esc`"))
                XCTAssertTrue(guidance.contains("`hotkey spotlight` clears an already-focused Spotlight query box"))
            case .appAction:
                XCTAssertTrue(guidance.contains(#"omit `{"command":"stop"}` until you see the result"#))
                XCTAssertTrue(guidance.contains(#"`{"command":"press","key":"esc"}`"#))
                XCTAssertTrue(guidance.contains(#"`{"command":"hotkey","name":"spotlight"}`"#))
                for lineCommand in ["`sleep 800`", "`press esc`", "`hotkey spotlight`"] {
                    XCTAssertFalse(guidance.contains(lineCommand))
                }
            }

            let end = try XCTUnwrap(prompt.range(of: "\n\n## Cursor motion"))
            let examples = String(prompt[start.upperBound..<end.lowerBound]).components(separatedBy: "\n\n")
            if format == .appAction {
                let batches = try examples.map { example in
                    try example.split(separator: "\n").dropFirst().map { line in
                        try DesktopCommandSyntax.parseAppActionJSON(Data(line.utf8), pictureBounds: defaultBounds)
                    }
                }
                let openEnded = batches.filter { !$0.contains(where: { $0.kind == .stop }) && !$0.contains(where: { $0.hardSleep }) }
                XCTAssertEqual(openEnded.compactMap { $0.last?.kind }, [.click, .click, .text])
                XCTAssertTrue(batches.contains { $0.map(\.kind) == [.press, .stop] })
                continue
            }
            for transition in ["click", "text SearchTerm"] {
                XCTAssertTrue(
                    examples.contains { example in
                        guard !example.contains("\nstop") else { return false }
                        let commandLines = example.split(separator: "\n").dropFirst().compactMap { rawLine -> String? in
                            let line = String(rawLine)
                            guard let parsed = try? DesktopCommandSyntax.parseReplyLine(line, pictureBounds: defaultBounds),
                                  case .command = parsed else {
                                return nil
                            }
                            return line
                        }
                        return commandLines.last == transition
                    },
                    "Missing open-ended \(transition) example for \(format.rawValue)"
                )
            }
            XCTAssertFalse(examples.contains { $0.contains("sleep 800") })
            XCTAssertTrue(examples.contains { $0.hasSuffix("\npress up\nstop") })
        }
    }

    // MARK: - 5. Tier 2 `SkydiveSystemPrompt.buildTurnHeader`

    func testTier2TurnHeaderFormattingAllFieldsAndEmptyHeldState() {
        let minimal = SkydiveSystemPrompt.TurnState(
            dateString: "2026-12-22",
            timeString: "10:15:30",
            monotonicSeconds: 42.125,
            frameTimestampSeconds: 42.080
        )
        let minimalHeader = SkydiveSystemPrompt.buildTurnHeader(minimal)
        XCTAssertTrue(minimalHeader.contains("Date: 2026-12-22"))
        XCTAssertTrue(minimalHeader.contains("Time: 10:15:30"))
        XCTAssertTrue(minimalHeader.contains("Monotonic time: 42.125"))
        XCTAssertTrue(minimalHeader.contains("Frame time: 42.080"))
        XCTAssertTrue(minimalHeader.contains("Held inputs: none"))
        XCTAssertFalse(minimalHeader.contains("Round-trip time:"))
        XCTAssertFalse(minimalHeader.contains("Dismissed annotation."))

        let rich = SkydiveSystemPrompt.TurnState(
            dateString: "2026-12-22",
            timeString: "10:16:00",
            monotonicSeconds: 100.5,
            frameTimestampSeconds: 100.42,
            roundTripSeconds: 0.345,
            heldModifiers: ["cmd", "shift"],
            heldKeys: ["a"],
            heldMouseButtons: ["left"],
            confirmedCommands: ["move 200,300", "click left"],
            focusedContextSummary: "App: Safari | AXTextField \"Search\"",
            activeTaskSummary: "task_1 (in_progress): Book flight",
            displayChangeNotice: "Switched to external 4K display",
            pendingReviewSummary: "Confirm at (500, 400) for 3000ms",
            dismissedAnnotationNotice: true
        )
        let richHeader = SkydiveSystemPrompt.buildTurnHeader(rich)
        XCTAssertTrue(richHeader.contains("Monotonic time: 100.500"))
        XCTAssertTrue(richHeader.contains("Frame time: 100.420"))
        XCTAssertTrue(richHeader.contains("Round-trip time: 0.345s"))
        XCTAssertTrue(richHeader.contains("Held inputs: modifiers=[cmd,shift] keys=[a] mouse=[left]"))
        XCTAssertTrue(richHeader.contains("Confirmed commands: move 200,300; click left"))
        XCTAssertTrue(richHeader.contains("Dismissed annotation."))
        XCTAssertTrue(richHeader.contains("Display: Switched to external 4K display"))
        XCTAssertTrue(richHeader.contains("Review: Confirm at (500, 400) for 3000ms"))
        XCTAssertTrue(richHeader.contains("Active task: task_1 (in_progress): Book flight"))
        XCTAssertTrue(richHeader.contains("Focused UI:\nApp: Safari | AXTextField \"Search\""))
        XCTAssertFalse(richHeader.contains("Composer rect:"))
    }

    func testComposerRectProjectionAndTier2HeaderInjection() {
        // 1. Strip transparent shadow margins (padX=24, padTop=16, padBottom=24) and convert AppKit -> CG top-left
        let primaryHeight: CGFloat = 982
        let padX = ComposerPanelController.Metrics.padX
        let padTop = ComposerPanelController.Metrics.padTop
        let padBottom = ComposerPanelController.Metrics.padBottom
        // AppKit panel frame at top-center of 1512x982 screen:
        // Visible content should be x=600, w=312, cgTop=38, h=48 => AppKit maxY = 982 - 38 = 944 => panel maxY = 944 + padTop
        let panelFrame = CGRect(
            x: 600 - padX,
            y: (944 + padTop) - (48 + padTop + padBottom),
            width: 312 + padX * 2,
            height: 48 + padTop + padBottom
        )
        let cgRect = ComposerPanelController.visibleContentRectCG(
            panelFrame: panelFrame,
            primaryScreenHeight: primaryHeight
        )
        XCTAssertNotNil(cgRect)
        XCTAssertEqual(cgRect!.minX, 600, accuracy: 0.01)
        XCTAssertEqual(cgRect!.minY, 38, accuracy: 0.01)
        XCTAssertEqual(cgRect!.width, 312, accuracy: 0.01)
        XCTAssertEqual(cgRect!.height, 48, accuracy: 0.01)

        // 2. Project CG screen rect onto Retina/scaled picture pixels (1512x982 -> 1280x831)
        let mainGeom = DisplayGeometry(
            displayID: 1,
            originX: 0,
            originY: 0,
            screenWidth: 1512,
            screenHeight: 982,
            imageWidth: 1280,
            imageHeight: 831,
            backingScaleFactor: 2.0
        )
        let projected = mainGeom.projectToImageRect(cgRect!)
        XCTAssertNotNil(projected)
        XCTAssertEqual(projected!.minX, (600.0 / 1512.0) * 1280.0, accuracy: 0.1)
        XCTAssertEqual(projected!.minY, (38.0 / 982.0) * 831.0, accuracy: 0.1)
        XCTAssertEqual(projected!.maxX, (912.0 / 1512.0) * 1280.0, accuracy: 0.1)
        XCTAssertEqual(projected!.maxY, (86.0 / 982.0) * 831.0, accuracy: 0.1)

        // 3. Multi-monitor guard: HUD on main display must NOT be emitted for a secondary display frame
        let secondaryGeom = DisplayGeometry(
            displayID: 2,
            originX: 1512,
            originY: 0,
            screenWidth: 1920,
            screenHeight: 1080,
            imageWidth: 1280,
            imageHeight: 720,
            backingScaleFactor: 1.0
        )
        XCTAssertNil(secondaryGeom.projectToImageRect(cgRect!))

        // 4. Tier 2 turn header emits exact integer picture-pixel Composer rect
        let turn = SkydiveSystemPrompt.TurnState(
            dateString: "2026-12-22",
            timeString: "10:20:00",
            monotonicSeconds: 10.0,
            frameTimestampSeconds: 9.95,
            pictureWidth: 1280,
            pictureHeight: 831,
            displayPointsPerPixel: 1512.0 / 1280.0,
            composerPictureRect: projected
        )
        let header = SkydiveSystemPrompt.buildTurnHeader(turn)
        XCTAssertTrue(header.contains("Composer rect: 508,32,772,73 (hidden from screenshot; keep ink text1/platters/labels clear + composer gap)"))
    }

    // MARK: - 6. All 34 SymbolicHotKey Cases & DesktopText Key/Unicode Coverage

    func testAll34SymbolicHotKeys() {
        XCTAssertEqual(SymbolicHotKey.allCases.count, 34)

        var appleIDs = Set<Int>()
        for hk in SymbolicHotKey.allCases {
            appleIDs.insert(hk.appleSymbolicHotKeyID)
            // Parse round-trip with spaces, hyphens, and uppercase
            let hyphenated = hk.rawValue.replacingOccurrences(of: "_", with: "-").uppercased()
            XCTAssertEqual(SymbolicHotKey.parse(hyphenated), hk)
            let spaced = "  " + hk.rawValue.replacingOccurrences(of: "_", with: " ") + "  "
            XCTAssertEqual(SymbolicHotKey.parse(spaced), hk)
            // Verify fallback keystroke is well-formed
            let fb = hk.fallbackKeystroke
            XCTAssertLessThanOrEqual(fb.keyCode, 126)
        }
        XCTAssertEqual(appleIDs.count, 34, "All 34 SymbolicHotKeys must have distinct Apple IDs")
        XCTAssertNil(SymbolicHotKey.parse("nonexistent_hotkey"))
    }

    func testDesktopTextNamedPunctuationStandaloneModifiersAndUnicodeHelpers() throws {
        let expectedPunctuation: [(String, CGKeyCode)] = [
            ("equal", 24),
            ("minus", 27),
            ("left_bracket", 33),
            ("right_bracket", 30),
            ("apostrophe", 39),
            ("semicolon", 41),
            ("backslash", 42),
            ("comma", 43),
            ("slash", 44),
            ("period", 47),
            ("grave", 50),
        ]
        for (name, expectedCode) in expectedPunctuation {
            let resolved = try XCTUnwrap(DesktopText.Layout.resolveKey(name), "Failed to resolve \(name)")
            XCTAssertEqual(resolved.keyCode, expectedCode, "Wrong keyCode for \(name)")
            XCTAssertFalse(resolved.isModifier)
            let chord = try DesktopText.Layout.parseChord("cmd+\(name)")
            XCTAssertEqual(chord.key?.keyCode, expectedCode)
            XCTAssertEqual(chord.modifierFlags, [.maskCommand])
        }

        let expectedModifiers: [(String, CGKeyCode, CGEventFlags)] = [
            ("cmd", 55, .maskCommand),
            ("right_cmd", 54, .maskCommand),
            ("shift", 56, .maskShift),
            ("right_shift", 60, .maskShift),
            ("option", 58, .maskAlternate),
            ("right_option", 61, .maskAlternate),
            ("ctrl", 59, .maskControl),
            ("right_ctrl", 62, .maskControl),
            ("fn", 63, .maskSecondaryFn),
        ]
        for (name, expectedCode, expectedFlag) in expectedModifiers {
            let resolved = try XCTUnwrap(DesktopText.Layout.resolveModifier(name), "Failed to resolve modifier \(name)")
            XCTAssertEqual(resolved.keyCode, expectedCode)
            XCTAssertEqual(resolved.modifierFlag, expectedFlag)
            XCTAssertTrue(resolved.isModifier)

            let standaloneChord = try DesktopText.Layout.parseChord(name)
            XCTAssertNil(standaloneChord.key)
            XCTAssertEqual(standaloneChord.standaloneModifier?.keyCode, expectedCode)
            XCTAssertEqual(standaloneChord.modifierFlags, expectedFlag)
        }

        // Surrogate-pair safe UTF-16 chunking (emoji uses 2 UTF-16 units)
        let emojiText = "A🚀B🚀C"
        let chunks = DesktopText.chunkUTF16(emojiText, maxUnitsPerChunk: 2)
        let reconstructed = chunks.map { String(utf16CodeUnits: $0, count: $0.count) }.joined()
        XCTAssertEqual(reconstructed, emojiText)
        for chunk in chunks {
            if let last = chunk.last {
                XCTAssertFalse((0xD800...0xDBFF).contains(last), "Chunk must never end on a lone high surrogate")
            }
        }

        // TypeText tokenization
        let tokens = DesktopText.tokenizeTypeText("Line1\r\nLine2\tEnd")
        XCTAssertEqual(tokens, [.text("Line1"), .returnKey, .text("Line2"), .tabKey, .text("End")])

        // PeriodSubstitutionGuard disables when enabled and restores on exit
        final class PrefState: @unchecked Sendable {
            private let lock = NSLock()
            var prefValue = true
            var writeLog: [Bool] = []
            func read() -> Bool { lock.withLock { prefValue } }
            func write(_ newVal: Bool) {
                lock.withLock {
                    prefValue = newVal
                    writeLog.append(newVal)
                }
            }
            func snapshotLog() -> [Bool] { lock.withLock { writeLog } }
        }
        let prefState = PrefState()
        let guardObj = PeriodSubstitutionGuard(
            readEnabled: { prefState.read() },
            writeEnabled: { prefState.write($0) }
        )
        let duringBody = guardObj.withDisabled { prefState.read() }
        XCTAssertFalse(duringBody)
        XCTAssertTrue(prefState.read())
        XCTAssertEqual(prefState.snapshotLog(), [false, true])
    }

    // MARK: - 7. Strict `release`-First Held Input Guards in `CommandExecutor` (`postEvents: false`)

    func testCommandExecutorStrictReleaseFirstGuards() async throws {
        let executor = makeHeadlessExecutor()

        // Hold `shift` modifier
        _ = try await executor.execute(SkydiveAppEvent.Command(kind: .hold, keyToken: "shift"))
        XCTAssertEqual(executor.state.heldModifierNames, ["shift"])
        XCTAssertTrue(executor.state.hasHeldKeysOrModifiers)

        // Tapping a held key (`press shift`) must fail with `.keyAlreadyHeld`
        do {
            _ = try await executor.execute(SkydiveAppEvent.Command(kind: .press, keyToken: "shift"))
            XCTFail("Expected keyAlreadyHeld")
        } catch let err as DesktopControlError {
            XCTAssertEqual(err, .keyAlreadyHeld("shift"))
        }

        // Holding an already-held key must also fail with `.keyAlreadyHeld`
        do {
            _ = try await executor.execute(SkydiveAppEvent.Command(kind: .hold, keyToken: "shift"))
            XCTFail("Expected keyAlreadyHeld")
        } catch let err as DesktopControlError {
            XCTAssertEqual(err, .keyAlreadyHeld("shift"))
        }

        // `text` while any key/modifier is held -> `.useReleaseBeforeText`
        do {
            _ = try await executor.execute(SkydiveAppEvent.Command(kind: .text, text: "hello"))
            XCTFail("Expected useReleaseBeforeText")
        } catch let err as DesktopControlError {
            XCTAssertEqual(err, .useReleaseBeforeText)
        }

        // `hotkey` while any input is held -> `.useReleaseBeforeHotkey`
        do {
            _ = try await executor.execute(SkydiveAppEvent.Command(kind: .hotkey, hotkeyName: "show_desktop"))
            XCTFail("Expected useReleaseBeforeHotkey")
        } catch let err as DesktopControlError {
            XCTAssertEqual(err, .useReleaseBeforeHotkey)
        }

        // `confirm` while any input is held -> `.useReleaseBeforeConfirm`
        do {
            _ = try await executor.execute(
                SkydiveAppEvent.Command(
                    kind: .confirm,
                    point: SkydiveAppEvent.Point(x: 300, y: 200),
                    durationMs: 1500
                )
            )
            XCTFail("Expected useReleaseBeforeConfirm")
        } catch let err as DesktopControlError {
            XCTAssertEqual(err, .useReleaseBeforeConfirm)
        }

        // Hold mouse button left, then attempt holding right -> `.mouseButtonAlreadyHeld`
        _ = try await executor.execute(SkydiveAppEvent.Command(kind: .hold, button: .left, keyToken: "left"))
        XCTAssertEqual(executor.state.heldMouseButtonNames, ["left"])
        do {
            _ = try await executor.execute(SkydiveAppEvent.Command(kind: .hold, button: .right, keyToken: "right"))
            XCTFail("Expected mouseButtonAlreadyHeld")
        } catch let err as DesktopControlError {
            XCTAssertEqual(err, .mouseButtonAlreadyHeld)
        }

        // `release` clears all held inputs
        let releaseResult = try await executor.execute(SkydiveAppEvent.Command(kind: .release))
        XCTAssertEqual(releaseResult.summary, "Released 2 held input(s).")
        XCTAssertFalse(executor.state.hasAnyHeldInput)

        // After release, `press`, `text`, `hotkey`, and `confirm` all succeed cleanly (headless)
        _ = try await executor.execute(SkydiveAppEvent.Command(kind: .press, keyToken: "shift"))
        let textRes = try await executor.execute(SkydiveAppEvent.Command(kind: .text, text: "Skydive!"))
        XCTAssertEqual(textRes.summary, "Typed 8 character(s).")
        let hkRes = try await executor.execute(SkydiveAppEvent.Command(kind: .hotkey, hotkeyName: "show_desktop"))
        XCTAssertEqual(hkRes.summary, "Simulated hotkey show_desktop.")
        let confirmRes = try await executor.execute(
            SkydiveAppEvent.Command(
                kind: .confirm,
                point: SkydiveAppEvent.Point(x: 300, y: 200),
                durationMs: 1500
            )
        )
        XCTAssertTrue(confirmRes.summary.contains("300"))
    }

    func testCommandExecutorMouseHeldBlocksHotkeyAndConfirmEvenWithoutKeys() async throws {
        let executor = makeHeadlessExecutor()
        _ = try await executor.execute(SkydiveAppEvent.Command(kind: .hold, button: .left, keyToken: "left"))

        do {
            _ = try await executor.execute(SkydiveAppEvent.Command(kind: .hotkey, hotkeyName: "show_desktop"))
            XCTFail("Expected useReleaseBeforeHotkey")
        } catch let err as DesktopControlError {
            XCTAssertEqual(err, .useReleaseBeforeHotkey)
        }

        do {
            _ = try await executor.execute(
                SkydiveAppEvent.Command(
                    kind: .confirm,
                    point: SkydiveAppEvent.Point(x: 100, y: 100),
                    durationMs: 1000
                )
            )
            XCTFail("Expected useReleaseBeforeConfirm")
        } catch let err as DesktopControlError {
            XCTAssertEqual(err, .useReleaseBeforeConfirm)
        }

        _ = try await executor.execute(SkydiveAppEvent.Command(kind: .release))
        XCTAssertFalse(executor.state.hasAnyHeldInput)
    }

    func testPointerAccelerationProfileAndCursorMovementPlanCalibration() throws {
        // Fast preset: unheld snaps instantly; dragging uses 8-step interpolation
        let fastUnheld = CursorMovementPlan.plan(distance: 600, isDragging: false, explicitSpeedPtPerSec: nil, preset: .fast)
        XCTAssertTrue(fastUnheld.isImmediate)
        XCTAssertEqual(fastUnheld.durationSeconds, 0.0, accuracy: 1e-9)

        let fastDrag = CursorMovementPlan.plan(distance: 600, isDragging: true, explicitSpeedPtPerSec: nil, preset: .fast)
        XCTAssertFalse(fastDrag.isImmediate)
        XCTAssertEqual(fastDrag.steps, CursorMovementPlan.defaultDragStepCount)

        // Balanced preset at calibration distance 600pt: (600 / 1200) * log2(2) = 0.5s
        let balanced = PointerAccelerationProfile(defaultPreset: .balanced)
        let balancedDur = try balanced.durationSeconds(distancePoints: 600, requestedSpeed: nil)
        XCTAssertEqual(balancedDur, 0.5, accuracy: 1e-6)

        // Deliberate preset at calibration distance 600pt: (600 / 650) * log2(2) ~= 0.923077s
        let deliberate = PointerAccelerationProfile(defaultPreset: .deliberate)
        let deliberateDur = try deliberate.durationSeconds(distancePoints: 600, requestedSpeed: nil)
        XCTAssertEqual(deliberateDur, 600.0 / 650.0, accuracy: 1e-6)

        // Explicit linear speed: 400pt at 800 pt/s = 0.5s; >6000 pt/s unheld snaps immediately
        let explicitDur = try balanced.durationSeconds(distancePoints: 400, requestedSpeed: .pointsPerSecond(800))
        XCTAssertEqual(explicitDur, 0.5, accuracy: 1e-6)
        let hyperDur = try balanced.durationSeconds(distancePoints: 400, requestedSpeed: .pointsPerSecond(7000))
        XCTAssertEqual(hyperDur, 0.0, accuracy: 1e-9)

        // Reject invalid speed < 1 and excessive distance > 20,000pt
        XCTAssertThrowsError(try balanced.durationSeconds(distancePoints: 200, requestedSpeed: .pointsPerSecond(0.5))) {
            XCTAssertEqual($0 as? DesktopControlError, .invalidMoveSpeed)
        }
        XCTAssertThrowsError(try balanced.durationSeconds(distancePoints: 25_000, requestedSpeed: nil)) {
            XCTAssertEqual($0 as? DesktopControlError, .mouseMoveTooLarge)
        }
    }

    // MARK: - 8. P0 Regression Fixes & Telemetry Blind-Spot Coverage

    func testLightweightMarkdownUnwrappingAndProseSafetyInReplyStreamParser() {
        var parser = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: defaultBounds)
        let items = parser.feed("""
        ```
        - `move 640,360`
        1. `click`
        • hotkey spotlight
        ```
        I clicked the button at `move 640,360` for you.
        """) + parser.finish()

        let commands = items.compactMap { item -> SkydiveAppEvent.Command? in
            if case .command(let cmd) = item { return cmd }
            return nil
        }
        let prose = items.compactMap { item -> String? in
            if case .proseLine(let line) = item { return line }
            return nil
        }
        XCTAssertEqual(commands.map(\.kind), [.move, .click, .hotkey])
        XCTAssertEqual(commands[0].point?.x, 640)
        XCTAssertEqual(commands[0].point?.y, 360)
        XCTAssertEqual(commands[2].hotkeyName, "spotlight")
        XCTAssertEqual(prose, ["I clicked the button at `move 640,360` for you."])
    }

    @MainActor
    func testDesktopSessionDoesNotDoubleExecuteOnAssistantTextDoneAfterDelta() async throws {
        actor NoopTransport: RealtimeTransport {
            func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {}
            func connected() async -> Bool { true }
            func connect() async throws {}
            func disconnect() async {}
            func appendAudioPCM16(_ pcmData: Data) async {}
            func sendScreenAttachment(_ jpegData: Data, caption: String) async throws {}
            func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {}
            func sendUserText(_ text: String, attachedImages: [ScreenImageAttachment], triggerResponse: Bool) async throws {}
            func sendToolResult(callID: String, outputJSON: String, triggerResponse: Bool) async throws {}
            func createResponse() async throws {}
            func cancelResponse() async {}
        }

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var moves: [CGPoint] = []
            var clicks: [CGPoint] = []
            func addMove(_ pt: CGPoint) { lock.lock(); moves.append(pt); lock.unlock() }
            func addClick(_ pt: CGPoint) { lock.lock(); clicks.append(pt); lock.unlock() }
        }

        let counter = Counter()
        let state = AppState()
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: NoopTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            clickActionHook: { pt, _, _, _ in counter.addClick(pt) },
            moveActionHook: { pt in counter.addMove(pt) },
            frontmostAppHook: { ("Notes", "com.apple.Notes", 101) },
            postActionSleepHook: { _ in }
        )

        let rawWire = "move 320,240\nclick\nstop\n"
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta(rawWire))
        // Immediately follow with `.assistantTextDone(rawWire)` (exact ResponsesClient SSE sequence)
        session.dispatchEventForTesting(.assistantTextDone(rawWire))
        session.dispatchEventForTesting(.responseDone)

        for _ in 0..<40 {
            if !counter.clicks.isEmpty { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        try await Task.sleep(nanoseconds: 60_000_000)

        XCTAssertEqual(counter.moves.count, 1, "assistantTextDone must NEVER re-parse when assistantTextDelta already ran")
        XCTAssertEqual(counter.clicks.count, 1, "click must execute exactly once")
    }

    @MainActor
    func testTelemetryLogsRawWireParseErrorAndToolCallArgsWithKeepTextRedaction() async throws {
        func readEvents(at url: URL) throws -> [[String: Any]] {
            let text = try String(contentsOf: url, encoding: .utf8)
            return text.split(separator: "\n").compactMap { line in
                guard let data = line.data(using: .utf8) else { return nil }
                return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            }
        }

        // 1. keepText == true -> records verbatim raw wire, parse errors, and tool.call raw_line + args + screen_x/y
        let urlKeep = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-telemetry-keep-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: urlKeep) }
        let loggerKeep = TelemetryLogger(
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: urlKeep
        )
        loggerKeep.newTurn(source: "text", prompt: "open notes", frontmostApp: "Finder")
        loggerKeep.logAssistantRawWire("move 640,360\nclick\n")
        loggerKeep.logWireParseError(rawLine: "scroll 10.5", error: "Use scrollDY or scrollDY,DX with integer pixels.")
        loggerKeep.logToolCall(
            step: 1,
            tool: "move",
            ok: true,
            durationMs: 12.3,
            frontmostApp: "Finder",
            screenChanged: false,
            rawLine: "move 640,360",
            argsJSON: #"{"kind":"move","x":640,"y":360}"#,
            screenPoint: CGPoint(x: 640.0, y: 360.0)
        )
        loggerKeep.flush()

        let eventsKeep = try readEvents(at: urlKeep)
        let rawWireEvt = try XCTUnwrap(eventsKeep.first(where: { ($0["name"] as? String) == "assistant.raw_wire" }))
        XCTAssertEqual(rawWireEvt["raw"] as? String, "move 640,360\nclick\n")
        XCTAssertEqual(rawWireEvt["chars"] as? Int, 19)

        let parseErrEvt = try XCTUnwrap(eventsKeep.first(where: { ($0["name"] as? String) == "wire.parse_error" }))
        XCTAssertEqual(parseErrEvt["raw_line"] as? String, "scroll 10.5")
        XCTAssertEqual(parseErrEvt["error"] as? String, "Use scrollDY or scrollDY,DX with integer pixels.")

        let toolEvt = try XCTUnwrap(eventsKeep.first(where: { ($0["name"] as? String) == "tool.call" }))
        XCTAssertEqual(toolEvt["raw_line"] as? String, "move 640,360")
        XCTAssertEqual(toolEvt["args"] as? String, #"{"kind":"move","x":640,"y":360}"#)
        XCTAssertEqual(toolEvt["screen_x"] as? Double ?? -1, 640.0, accuracy: 0.01)
        XCTAssertEqual(toolEvt["screen_y"] as? Double ?? -1, 360.0, accuracy: 0.01)

        // 2. keepText == false -> redacts text payloads while preserving numeric metadata & screen coords
        let urlRedact = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-telemetry-redact-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: urlRedact) }
        let loggerRedact = TelemetryLogger(
            enabledOverride: true,
            keepTextOverride: false,
            saveScreenshotsOverride: false,
            eventsFileURL: urlRedact
        )
        loggerRedact.logAssistantRawWire("text secret-password\n")
        loggerRedact.logWireParseError(rawLine: "move bad", error: "Invalid move")
        loggerRedact.logToolCall(
            step: 2,
            tool: "text",
            ok: true,
            durationMs: 5.0,
            rawLine: "text secret-password",
            argsJSON: #"{"kind":"text","text":"secret-password"}"#,
            screenPoint: CGPoint(x: 100, y: 200)
        )
        loggerRedact.flush()

        let eventsRedact = try readEvents(at: urlRedact)
        let rawRedact = try XCTUnwrap(eventsRedact.first(where: { ($0["name"] as? String) == "assistant.raw_wire" }))
        XCTAssertTrue((rawRedact["raw"] as? String)?.hasPrefix("<redacted:") == true)
        XCTAssertFalse((rawRedact["raw"] as? String)?.contains("secret-password") == true)

        let parseRedact = try XCTUnwrap(eventsRedact.first(where: { ($0["name"] as? String) == "wire.parse_error" }))
        XCTAssertTrue((parseRedact["raw_line"] as? String)?.hasPrefix("<redacted:") == true)

        let toolRedact = try XCTUnwrap(eventsRedact.first(where: { ($0["name"] as? String) == "tool.call" }))
        XCTAssertTrue((toolRedact["raw_line"] as? String)?.hasPrefix("<redacted:") == true)
        XCTAssertTrue((toolRedact["args"] as? String)?.hasPrefix("<redacted:") == true)
        XCTAssertEqual(toolRedact["screen_x"] as? Double ?? -1, 100.0, accuracy: 0.01)
        XCTAssertEqual(toolRedact["screen_y"] as? Double ?? -1, 200.0, accuracy: 0.01)
    }

    // MARK: - 9. Redundant `drag` Command Removal & Orthogonal `hold` + `move` + `release`

    func testDragCommandRejectedWithActionableGuidanceInLineJSONAndStream() throws {
        XCTAssertTrue(DesktopCommandSyntax.retiredLegacyVerbs.contains("drag"))
        XCTAssertFalse(SkydiveAppEvent.Command.Kind.allCases.map(\.rawValue).contains("drag"))

        let assertDragRejection: (Error) -> Void = { error in
            XCTAssertEqual(error as? DesktopControlError, .unsupportedCommand("drag"))
            let message = (error as? DesktopControlError).map(SkydiveSystemPrompt.errorUsageHint(for:)) ?? error.localizedDescription
            XCTAssertTrue(message.contains("move"), "Drag error should guide to move: \(message)")
            XCTAssertTrue(message.contains("hold"), "Drag error should guide to hold: \(message)")
            XCTAssertTrue(message.contains("release"), "Drag error should guide to release: \(message)")
        }

        // Line syntax (both parseReplyLine and parseCommandLine must reject, never silently treat as prose)
        for line in ["drag 100,100 500,400", "drag 100,100 500,400 left 800", "DRAG 10,20 30,40"] {
            XCTAssertThrowsError(try DesktopCommandSyntax.parseReplyLine(line, pictureBounds: defaultBounds), "Expected rejection for '\(line)'", assertDragRejection)
            XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: defaultBounds), "Expected rejection for '\(line)'", assertDragRejection)
        }

        // `appAction` JSON syntax
        let dragJSONString = #"{"command":"drag","from":{"x":100,"y":100},"to":{"x":500,"y":400},"button":"left","speed":600}"#
        XCTAssertThrowsError(
            try DesktopCommandSyntax.parseAppActionJSON(Data(dragJSONString.utf8), pictureBounds: defaultBounds),
            "Expected JSON rejection for drag",
            assertDragRejection
        )
        XCTAssertThrowsError(
            try DesktopCommandSyntax.parseAppActionObject(["command": "drag", "from": ["x": 100, "y": 100], "to": ["x": 500, "y": 400]], pictureBounds: defaultBounds),
            "Expected object rejection for drag",
            assertDragRejection
        )

        // ReplyStreamParser must emit `.error` (never `.proseLine`) for both line and single-line JSON `drag`
        var parser = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: defaultBounds)
        let lineItems = parser.feed("drag 100,100 500,400\n")
        XCTAssertEqual(lineItems, [.error(line: "drag 100,100 500,400", error: .unsupportedCommand("drag"))])

        let jsonItems = parser.feed("\(dragJSONString)\n")
        XCTAssertEqual(jsonItems, [.error(line: dragJSONString, error: .unsupportedCommand("drag"))])
    }

    func testSystemPromptOmitsDragCommandAndRetainsOrthogonalDragGuidance() {
        let localReplyPrompt = SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(commandFormat: .reply, isLocalMac: true)
        )
        XCTAssertTrue(localReplyPrompt.contains("31-command desktop protocol"))
        XCTAssertTrue(localReplyPrompt.contains("## 31 Desktop Commands"))
        XCTAssertTrue(localReplyPrompt.contains("Pointer (4):"))
        XCTAssertFalse(localReplyPrompt.contains("drag X1,Y1"))
        XCTAssertFalse(localReplyPrompt.contains("wait MONOTONIC_SEC"))
        XCTAssertTrue(localReplyPrompt.contains("sleep [MS] [hard]"))
        XCTAssertTrue(localReplyPrompt.contains("sleep 1000 hard"))
        XCTAssertTrue(localReplyPrompt.contains("For a straight drag, hold the mouse button, send one timed move to the destination such as `move X,Y 600`, then release."))

        let appActionPrompt = SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(commandFormat: .appAction, isLocalMac: false)
        )
        XCTAssertTrue(appActionPrompt.contains("31 canonical command kinds"))
        XCTAssertFalse(appActionPrompt.contains("drag X1,Y1"))
        XCTAssertFalse(appActionPrompt.contains("wait MONOTONIC_SEC"))
        XCTAssertTrue(appActionPrompt.contains("For a drag, hold the mouse button, move along the path to the destination, then release."))
    }

    func testOrthogonalDragMoveHoldTimedMoveReleaseEndToEnd() async throws {
        final class WaypointRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var points: [CGPoint] = []
            func append(_ pt: CGPoint) { lock.lock(); points.append(pt); lock.unlock() }
            func snapshotAndReset() -> [CGPoint] {
                lock.lock()
                defer { lock.unlock() }
                let copy = points
                points.removeAll()
                return copy
            }
        }

        let recorder = WaypointRecorder()
        var delegates = CommandExecutor.Delegates()
        delegates.onCursorMoved = { pt in recorder.append(pt) }
        let executor = makeHeadlessExecutor(delegates: delegates)

        var parser = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: defaultBounds)
        let items = parser.feed("""
        move 100,100
        hold left
        move 500,400 600
        release
        """) + parser.finish()
        let commands = items.compactMap { item -> SkydiveAppEvent.Command? in
            if case .command(let cmd) = item { return cmd }
            return nil
        }
        XCTAssertEqual(commands.map(\.kind), [.move, .hold, .move, .release])

        // 1. Unheld initial move snaps directly to start point
        _ = try await executor.execute(commands[0])
        let startWaypoints = recorder.snapshotAndReset()
        XCTAssertEqual(startWaypoints, [CGPoint(x: 100, y: 100)])
        XCTAssertEqual(executor.state.cursorPosition, CGPoint(x: 100, y: 100))

        // 2. `hold left` presses and tracks the left mouse button
        _ = try await executor.execute(commands[1])
        XCTAssertEqual(executor.state.heldMouseButtonNames, ["left"])

        // 3. Timed `move 500,400 600` while held interpolates smoothly to the destination
        _ = try await executor.execute(commands[2])
        let dragWaypoints = recorder.snapshotAndReset()
        XCTAssertGreaterThan(dragWaypoints.count, 1, "Timed drag move must interpolate across multiple waypoints")
        XCTAssertEqual(dragWaypoints.last?.x ?? -1, 500, accuracy: 0.01)
        XCTAssertEqual(dragWaypoints.last?.y ?? -1, 400, accuracy: 0.01)
        XCTAssertEqual(executor.state.heldMouseButtonNames, ["left"], "Mouse button must stay held until release")
        XCTAssertEqual(executor.state.cursorPosition.x, 500, accuracy: 0.01)
        XCTAssertEqual(executor.state.cursorPosition.y, 400, accuracy: 0.01)

        // 4. `release` atomically clears held mouse button
        let rel = try await executor.execute(commands[3])
        XCTAssertEqual(rel.summary, "Released 1 held input(s).")
        XCTAssertFalse(executor.state.hasAnyHeldInput)

        // 5. Omitted-speed drag under `.fast` preset still uses default multi-step drag interpolation
        _ = try await executor.execute(SkydiveAppEvent.Command(kind: .hold, button: .left, keyToken: "left"))
        _ = try await executor.execute(SkydiveAppEvent.Command(kind: .move, point: SkydiveAppEvent.Point(x: 200, y: 200)))
        let fastDragWaypoints = recorder.snapshotAndReset()
        XCTAssertEqual(fastDragWaypoints.count, CursorMovementPlan.defaultDragStepCount)
        XCTAssertEqual(fastDragWaypoints.last?.x ?? -1, 200, accuracy: 0.01)
        XCTAssertEqual(fastDragWaypoints.last?.y ?? -1, 200, accuracy: 0.01)
        _ = try await executor.execute(SkydiveAppEvent.Command(kind: .release))
        XCTAssertFalse(executor.state.hasAnyHeldInput)
    }

    @MainActor
    func testProtocolABTimingEmitsSkydive31() async throws {
        actor RecordingTransport: RealtimeTransport {
            private(set) var sentCount = 0
            func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {}
            func connected() async -> Bool { true }
            func connect() async throws {}
            func disconnect() async {}
            func appendAudioPCM16(_ pcmData: Data) async {}
            func sendScreenAttachment(_ jpegData: Data, caption: String) async throws {}
            func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
                sentCount += 1
            }
            func sendUserText(_ text: String, attachedImages: [ScreenImageAttachment], triggerResponse: Bool) async throws {
                sentCount += 1
            }
            func sendToolResult(callID: String, outputJSON: String, triggerResponse: Bool) async throws {}
            func createResponse() async throws {}
            func cancelResponse() async {}
        }

        let eventsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-ab-timing-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: eventsURL) }

        let transport = RecordingTransport()
        let telemetry = TelemetryLogger(
            enabledOverride: true,
            keepTextOverride: false,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )
        final class MoveFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var moved = false
            func mark() { lock.withLock { moved = true } }
            func isMarked() -> Bool { lock.withLock { moved } }
        }

        let moveFlag = MoveFlag()
        let session = DesktopSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: telemetry,
            captureFrameHook: { _ in nil },
            moveActionHook: { _ in moveFlag.mark() },
            frontmostAppHook: { ("Notes", "com.apple.Notes", 101) },
            postActionSleepHook: { _ in }
        )

        session.submitTextPrompt("move cursor")
        for _ in 0..<40 {
            if await transport.sentCount >= 1 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let sentCount = await transport.sentCount
        XCTAssertEqual(sentCount, 1)

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 120,140\nstop\n"))
        session.dispatchEventForTesting(.responseDone)

        for _ in 0..<40 {
            if moveFlag.isMarked() && !session.isCommandRunnerActive { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertTrue(moveFlag.isMarked())
        telemetry.flush()

        let text = try String(contentsOf: eventsURL, encoding: .utf8)
        let timingEvents: [[String: Any]] = text.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  (obj["name"] as? String) == "protocol.ab_timing" else {
                return nil
            }
            return obj
        }

        let stages = Set(timingEvents.compactMap { $0["stage"] as? String })
        XCTAssertEqual(stages, ["first_token", "first_command_dispatch"])
        for evt in timingEvents {
            XCTAssertEqual(evt["command_protocol"] as? String, "skydive_31")
        }
    }

    // MARK: - 10. Explicit `sleep <ms> [hard]`, Clean `wait` Removal & `sleep.executed` Telemetry

    func testSleepHardParsingAndWaitCleanRemoval() throws {
        XCTAssertEqual(SkydiveAppEvent.Command.Kind.allCases.count, 31)
        XCTAssertNil(SkydiveAppEvent.Command.Kind(rawValue: "wait"))
        XCTAssertFalse(DesktopCommandSyntax.retiredLegacyVerbs.contains("wait"))

        // `wait` falls through cleanly to `.prose` in reply mode (no legacy error), and fails in strict/JSON modes.
        XCTAssertEqual(try DesktopCommandSyntax.parseReplyLine("wait 123.4"), .prose("wait 123.4"))
        XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine("wait 123.4")) {
            XCTAssertEqual($0 as? DesktopControlError, .expectedSkydiveAppCommand)
        }
        XCTAssertThrowsError(try DesktopCommandSyntax.parseAppActionObject(["command": "wait", "timestamp": 123.4])) {
            XCTAssertEqual($0 as? DesktopControlError, .unsupportedCommand("wait"))
        }

        // Valid `sleep` forms: bare, soft, compact, spaced hard, compact hard, case-insensitive, JSON.
        let bare = try DesktopCommandSyntax.parseCommandLine("sleep")
        XCTAssertEqual(bare.durationMs, 0.0)
        XCTAssertFalse(bare.hardSleep)

        let soft = try DesktopCommandSyntax.parseCommandLine("sleep 1000")
        XCTAssertEqual(soft.durationMs, 1000.0)
        XCTAssertFalse(soft.hardSleep)

        let hard = try DesktopCommandSyntax.parseCommandLine("sleep 1000 hard")
        XCTAssertEqual(hard.durationMs, 1000.0)
        XCTAssertTrue(hard.hardSleep)

        let hardUpper = try DesktopCommandSyntax.parseCommandLine("sleep 750 HARD")
        XCTAssertEqual(hardUpper.durationMs, 750.0)
        XCTAssertTrue(hardUpper.hardSleep)

        let compactHard = try DesktopCommandSyntax.parseCommandLine("sleep1000 hard")
        XCTAssertEqual(compactHard.durationMs, 1000.0)
        XCTAssertTrue(compactHard.hardSleep)

        let jsonSoft = try DesktopCommandSyntax.parseAppActionJSON(Data(#"{"command":"sleep","ms":1000}"#.utf8))
        XCTAssertEqual(jsonSoft.durationMs, 1000.0)
        XCTAssertFalse(jsonSoft.hardSleep)

        let jsonHard = try DesktopCommandSyntax.parseAppActionJSON(Data(#"{"command":"sleep","ms":1000,"hard":true}"#.utf8))
        XCTAssertEqual(jsonHard.durationMs, 1000.0)
        XCTAssertTrue(jsonHard.hardSleep)

        // Invalid `sleep` forms rejected cleanly.
        for invalid in ["sleep hard", "sleep 1000 foo", "sleep 1000 hard extra"] {
            XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine(invalid), "Expected invalidSleepSyntax for '\(invalid)'") {
                XCTAssertEqual($0 as? DesktopControlError, .invalidSleepSyntax)
            }
        }
        XCTAssertThrowsError(try DesktopCommandSyntax.parseCommandLine("sleep -10 hard")) {
            XCTAssertEqual($0 as? DesktopControlError, .invalidDuration)
        }
        XCTAssertThrowsError(try DesktopCommandSyntax.parseAppActionJSON(Data(#"{"command":"sleep","ms":1000,"hard":"yes"}"#.utf8))) {
            XCTAssertEqual($0 as? DesktopControlError, .invalidSleepSyntax)
        }
        XCTAssertThrowsError(try DesktopCommandSyntax.parseAppActionJSON(Data(#"{"command":"sleep","ms":1000,"hard":1}"#.utf8))) {
            XCTAssertEqual($0 as? DesktopControlError, .invalidSleepSyntax)
        }
        for badDurationJSON in [
            #"{"command":"sleep","ms":"1000"}"#,
            #"{"command":"sleep","milliseconds":"bad"}"#,
            #"{"command":"sleep","ms":true}"#
        ] {
            XCTAssertThrowsError(
                try DesktopCommandSyntax.parseAppActionJSON(Data(badDurationJSON.utf8)),
                "Expected invalidDuration for \(badDurationJSON)"
            ) {
                XCTAssertEqual($0 as? DesktopControlError, .invalidDuration)
            }
        }

        // System prompt documents `sleep 1000 hard` and anti-false-completion rule.
        for format in [SkydiveSystemPrompt.CommandFormat.reply, .appAction] {
            let prompt = SkydiveSystemPrompt.buildSessionPrompt(
                config: SkydiveSystemPrompt.SessionConfiguration(commandFormat: format)
            )
            XCTAssertTrue(prompt.contains("Never claim a send, submit, or save action succeeded unless you actually executed that action"))
            XCTAssertTrue(prompt.contains("sleep MS hard"))
            if format == .reply {
                XCTAssertTrue(prompt.contains("sleep 1000 hard"))
            } else {
                XCTAssertTrue(prompt.contains(#"{"command":"sleep","milliseconds":1000,"hard":true}"#))
            }
        }
    }

    @MainActor
    func testSleepHardBypassesEarlyExitWaitDetectorWhileSoftSleepUsesItAndEmitsTelemetry() async throws {
        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            private var pidCount = 0
            private var thumbCount = 0
            func nextPID() -> pid_t {
                lock.withLock {
                    pidCount += 1
                    // Return baseline PID 100 on initial sample, then switched PID 200 on polls.
                    return pidCount == 1 ? 100 : 200
                }
            }
            func nextThumb() -> [UInt8] {
                lock.withLock {
                    thumbCount += 1
                    // Baseline dark frame, then settled bright frames (2 quiet polls trigger EarlyExitWaitDetector).
                    return thumbCount == 1
                        ? [UInt8](repeating: 20, count: 640)
                        : [UInt8](repeating: 140, count: 640)
                }
            }
            func counts() -> (pid: Int, thumb: Int) {
                lock.withLock { (pidCount, thumbCount) }
            }
            func reset() {
                lock.withLock {
                    pidCount = 0
                    thumbCount = 0
                }
            }
        }

        let eventsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-sleep-telemetry-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: eventsURL) }

        let telemetry = TelemetryLogger(
            enabledOverride: true,
            keepTextOverride: false,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )
        let probe = CounterBox()
        let env = DesktopEnvironment(
            frontmostAppProvider: { AppIdentity(name: "App", bundleID: "com.test.app", pid: probe.nextPID()) },
            streamThumbnail: { probe.nextThumb() }
        )
        let session = DesktopSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            telemetry: telemetry,
            environment: env
        )

        // 1. Soft `sleep 1000` (>= 500ms) invokes EarlyExitWaitDetector and exits early.
        _ = try await session.executeCommandForTesting(
            SkydiveAppEvent.Command(kind: .sleep, durationMs: 1000, hardSleep: false)
        )
        let softCounts = probe.counts()
        XCTAssertGreaterThanOrEqual(softCounts.pid, 2, "Soft sleep >= 500ms must poll EarlyExitWaitDetector")
        XCTAssertGreaterThanOrEqual(softCounts.thumb, 2, "Soft sleep >= 500ms must poll live thumbnails")

        // 2. Hard `sleep 550 hard` (>= 500ms) MUST bypass EarlyExitWaitDetector completely and sleep full duration.
        probe.reset()
        let hardStart = CFAbsoluteTimeGetCurrent()
        _ = try await session.executeCommandForTesting(
            SkydiveAppEvent.Command(kind: .sleep, durationMs: 550, hardSleep: true)
        )
        let hardElapsedMs = (CFAbsoluteTimeGetCurrent() - hardStart) * 1000.0
        let hardCounts = probe.counts()
        XCTAssertEqual(hardCounts.pid, 0, "Hard sleep must NEVER invoke EarlyExitWaitDetector PID polling")
        XCTAssertEqual(hardCounts.thumb, 0, "Hard sleep must NEVER invoke EarlyExitWaitDetector thumbnail polling")
        XCTAssertGreaterThanOrEqual(hardElapsedMs, 500.0, "Hard sleep must wait the full requested duration")

        // 3. Soft micro-sleep (`< 500ms`) runs effective hard literal sleep without EarlyExitWaitDetector.
        probe.reset()
        _ = try await session.executeCommandForTesting(
            SkydiveAppEvent.Command(kind: .sleep, durationMs: 60, hardSleep: false)
        )
        XCTAssertEqual(probe.counts().pid, 0)
        XCTAssertEqual(probe.counts().thumb, 0)

        // 4. Hard sleep remains immediately interruptible (< 150ms) when turnEpoch advances via interrupt().
        let cancelledTask = Task {
            try await session.executeCommandForTesting(
                SkydiveAppEvent.Command(kind: .sleep, durationMs: 2000, hardSleep: true)
            )
        }
        try? await Task.sleep(nanoseconds: 35_000_000)
        let interruptAt = CFAbsoluteTimeGetCurrent()
        session.interrupt()
        _ = try await cancelledTask.value
        let wakeLatencyMs = (CFAbsoluteTimeGetCurrent() - interruptAt) * 1000.0
        XCTAssertLessThan(wakeLatencyMs, 150.0, "Hard sleep must still wake immediately on interrupt()")

        telemetry.flush()
        let raw = try String(contentsOf: eventsURL, encoding: .utf8)
        let sleepEvents: [[String: Any]] = raw.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  (obj["name"] as? String) == "sleep.executed" else {
                return nil
            }
            return obj
        }
        XCTAssertEqual(sleepEvents.count, 4, "Expected 4 sleep.executed telemetry events")

        // Event 0: soft 1000ms early exit
        XCTAssertEqual(sleepEvents[0]["requested_mode"] as? String, "soft")
        XCTAssertEqual(sleepEvents[0]["effective_mode"] as? String, "soft")
        XCTAssertEqual(sleepEvents[0]["requested_ms"] as? Int, 1000)
        XCTAssertEqual(sleepEvents[0]["early_exited"] as? Bool, true)
        XCTAssertEqual(sleepEvents[0]["exit_reason"] as? String, "early_exit")
        XCTAssertLessThan(sleepEvents[0]["actual_ms"] as? Int ?? 1000, 850)
        XCTAssertGreaterThan(sleepEvents[0]["saved_ms"] as? Int ?? 0, 150)

        // Event 1: hard 550ms full completion
        XCTAssertEqual(sleepEvents[1]["requested_mode"] as? String, "hard")
        XCTAssertEqual(sleepEvents[1]["effective_mode"] as? String, "hard")
        XCTAssertEqual(sleepEvents[1]["requested_ms"] as? Int, 550)
        XCTAssertEqual(sleepEvents[1]["early_exited"] as? Bool, false)
        XCTAssertEqual(sleepEvents[1]["exit_reason"] as? String, "completed")
        XCTAssertGreaterThanOrEqual(sleepEvents[1]["actual_ms"] as? Int ?? 0, 500)
        XCTAssertGreaterThanOrEqual(sleepEvents[1]["saved_ms"] as? Int ?? -1, 0)

        // Event 2: soft 60ms -> effective_mode hard (< 500ms)
        XCTAssertEqual(sleepEvents[2]["requested_mode"] as? String, "soft")
        XCTAssertEqual(sleepEvents[2]["effective_mode"] as? String, "hard")
        XCTAssertEqual(sleepEvents[2]["requested_ms"] as? Int, 60)
        XCTAssertEqual(sleepEvents[2]["early_exited"] as? Bool, false)
        XCTAssertEqual(sleepEvents[2]["exit_reason"] as? String, "completed")

        // Event 3: hard 2000ms cancelled via interrupt()
        XCTAssertEqual(sleepEvents[3]["requested_mode"] as? String, "hard")
        XCTAssertEqual(sleepEvents[3]["effective_mode"] as? String, "hard")
        XCTAssertEqual(sleepEvents[3]["requested_ms"] as? Int, 2000)
        XCTAssertEqual(sleepEvents[3]["early_exited"] as? Bool, false)
        XCTAssertEqual(sleepEvents[3]["exit_reason"] as? String, "cancelled")
    }

    @MainActor
    func testFailActiveTurnCancelsPendingCommandsAndBumpsEpochMidHardSleep() async throws {
        let pressedKeys = SharedLockedBox<[String]>([])
        let env = DesktopEnvironment(
            captureFrame: { _ in nil },
            pressKeysAction: { key, _ in
                pressedKeys.mutate { $0.append(key) }
                return true
            }
        )
        let session = DesktopSession(
            state: AppState(),
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: env
        )

        let epochBefore = session.turnEpoch
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("sleep 2000 hard\npress enter\n"))

        // Wait until the command runner has started executing `sleep 2000 hard`.
        var runnerStarted = false
        for _ in 0..<40 {
            if session.isCommandRunnerActive {
                runnerStarted = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(runnerStarted)

        let failAt = CFAbsoluteTimeGetCurrent()
        session.dispatchEventForTesting(.error("Simulated response.failed mid-sleep"))

        XCTAssertGreaterThan(session.turnEpoch, epochBefore, "failActiveTurn() must bump turnEpoch")
        XCTAssertTrue(session.pendingCommands.isEmpty, "failActiveTurn() must clear queued pendingCommands")

        var runnerStopped = false
        for _ in 0..<40 {
            if !session.isCommandRunnerActive {
                runnerStopped = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let wakeLatencyMs = (CFAbsoluteTimeGetCurrent() - failAt) * 1000.0
        XCTAssertTrue(runnerStopped, "failActiveTurn() must cancel commandRunnerTask immediately")
        XCTAssertLessThan(wakeLatencyMs, 200.0, "In-flight hard sleep must abort immediately on response.failed")
        XCTAssertTrue(pressedKeys.value.isEmpty, "Queued 'press enter' after failed hard sleep must never fire")
    }

    // MARK: - 11. `SKYDIVE_REPLY_ACTION_ORDER` Configuration & Prompt Contract

    func testEnvConfigReplyActionOrderParsingAndSafeFallback() {
        // Default when unset or blank
        XCTAssertEqual(EnvConfig(values: [:]).replyActionOrder, .actionBeforeReply)
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_REPLY_ACTION_ORDER": ""]).replyActionOrder, .actionBeforeReply)
        XCTAssertEqual(EnvConfig(values: ["SKYDIVE_REPLY_ACTION_ORDER": "   \t\n  "]).replyActionOrder, .actionBeforeReply)

        // All Reply-Before-Action aliases (case & whitespace tolerant)
        for raw in [
            "reply_before_action",
            "reply-before-action",
            "reply_first",
            "reply-first",
            "reply",
            "  REPLY_BEFORE_ACTION  ",
            "Reply-First"
        ] {
            XCTAssertEqual(
                EnvConfig(values: ["SKYDIVE_REPLY_ACTION_ORDER": raw]).replyActionOrder,
                .replyBeforeAction,
                "Expected .replyBeforeAction for '\(raw)'"
            )
        }

        // All Action-Before-Reply aliases
        for raw in [
            "action_before_reply",
            "action-before-reply",
            "action_first",
            "action-first",
            "action",
            "  ACTION-BEFORE-REPLY "
        ] {
            XCTAssertEqual(
                EnvConfig(values: ["SKYDIVE_REPLY_ACTION_ORDER": raw]).replyActionOrder,
                .actionBeforeReply,
                "Expected .actionBeforeReply for '\(raw)'"
            )
        }

        // Unrecognized values safely fall back to default `.actionBeforeReply`
        for unknown in ["invalid", "both", "1", "true", "narration"] {
            XCTAssertEqual(
                EnvConfig(values: ["SKYDIVE_REPLY_ACTION_ORDER": unknown]).replyActionOrder,
                .actionBeforeReply,
                "Expected safe fallback .actionBeforeReply for '\(unknown)'"
            )
        }
    }

    func testSystemPromptSwitchesReplyActionOrderWhilePreservingRT22AndDockFirst() throws {
        // Realistic non-1.0 ptScale (1280x720 picture -> 2560x1440 screen, ppp = 2.0)
        let actionFirstPrompt = SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(
                commandFormat: .reply,
                displayPointsPerPixel: 2.0,
                pictureWidth: 1280,
                pictureHeight: 720,
                replyActionOrder: .actionBeforeReply
            )
        )
        let defaultPrompt = SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(
                commandFormat: .reply,
                displayPointsPerPixel: 2.0,
                pictureWidth: 1280,
                pictureHeight: 720
            )
        )
        XCTAssertEqual(actionFirstPrompt, defaultPrompt, "Default replyActionOrder must be .actionBeforeReply")

        let replyFirstPrompt = SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(
                commandFormat: .reply,
                displayPointsPerPixel: 2.0,
                pictureWidth: 1280,
                pictureHeight: 720,
                replyActionOrder: .replyBeforeAction
            )
        )

        // Action-Before-Reply bullet & 1-step Dock click example (no Spotlight, no trailing narration)
        XCTAssertTrue(actionFirstPrompt.contains("- Action-first & brief progress narration:"))
        XCTAssertTrue(actionFirstPrompt.contains("NEVER emit natural-language narration before the first action command"))
        XCTAssertTrue(actionFirstPrompt.contains("Launch a visible Dock app (1-step Dock click — no `stop`):\nmove 312,571\nclick"))
        XCTAssertFalse(actionFirstPrompt.contains("- Brief progress narration: put any brief natural-language progress narration"))
        XCTAssertFalse(actionFirstPrompt.contains("Opening the app."))

        // Reply-Before-Action bullet & pre-action Dock click example
        XCTAssertTrue(replyFirstPrompt.contains(#"- Brief progress narration: put any brief natural-language progress narration on its own separate line followed by a newline (`\n`) before the first command (e.g., `Checking the window.`) — it streams into the auto-fading bottom narration capsule. NEVER place a command on the same line as narration; keep it to one short sentence, never multi-paragraph prose."#))
        XCTAssertTrue(replyFirstPrompt.contains("Launch a visible Dock app (1-step Dock click — no `stop`):\nOpening the app.\nmove 312,571\nclick"))
        XCTAssertFalse(replyFirstPrompt.contains("- Action-first & brief progress narration:"))

        // Both modes MUST retain PR #167 RT22 multiline `ink text1` and PR #173 Dock-first guidance
        let rt22Rule = "emit ONE `ink text1` command for BOTH single-line and multi-line visual answers"
        let rt22Example = "Multi-line reply or list (one `ink text1` with escaped `\\n`):"
        let dockFirstRule = "Dock-first app launch: when launching or switching to an app that is not frontmost and whose icon is clearly visible on the Dock, click its Dock icon directly in 1 step"
        for prompt in [actionFirstPrompt, replyFirstPrompt] {
            XCTAssertTrue(prompt.contains(rt22Rule))
            XCTAssertTrue(prompt.contains(rt22Example))
            XCTAssertTrue(prompt.contains(dockFirstRule))
            for disallowed in ["Teams", "Slack", "Outlook", "WeChat", "Messages", "WhatsApp"] {
                XCTAssertFalse(prompt.localizedCaseInsensitiveContains(disallowed))
            }
        }

        // Verify all lines in `## Examples` parse cleanly in `.replyBeforeAction` mode too
        let examplesStart = try XCTUnwrap(replyFirstPrompt.range(of: "## Examples\n"))
        let cursorStart = try XCTUnwrap(replyFirstPrompt.range(of: "\n\n## Cursor motion"))
        let examplesBody = String(replyFirstPrompt[examplesStart.upperBound..<cursorStart.lowerBound])
        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)
        for rawLine in examplesBody.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasSuffix(":") else { continue }
            let parsed = try DesktopCommandSyntax.parseReplyLine(line, pictureBounds: bounds)
            if line == "Opening the app." {
                XCTAssertEqual(parsed, .prose("Opening the app."))
            } else if case .command = parsed {
                // valid command
            } else {
                XCTFail("Unexpected non-command line in replyBeforeAction examples: \(line)")
            }
        }
    }

    @MainActor
    func testSessionStartTelemetryRecordsReplyActionOrder() async throws {
        let eventsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-session-start-order-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: eventsURL) }

        let cfg = EnvConfig(values: [
            "SKYDIVE_REPLY_ACTION_ORDER": "reply_before_action",
            "SKYDIVE_RESPONSES_MODEL": "gpt-4.1"
        ])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: eventsURL)
        let session = DesktopSession(
            state: AppState(),
            config: cfg,
            telemetry: telemetry,
            captureFrameHook: { _ in nil }
        )

        let expectedChars = SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(replyActionOrder: .replyBeforeAction)
        ).count
        XCTAssertEqual(session.lastSyncedSystemPromptChars, expectedChars)

        session.dispatchEventForTesting(.connected(backend: "Responses Direct (gpt-4.1)"))
        telemetry.flush()

        let raw = try String(contentsOf: eventsURL, encoding: .utf8)
        let records: [[String: Any]] = raw.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        let sessionStart = try XCTUnwrap(records.first { ($0["name"] as? String) == "session.start" })
        XCTAssertEqual(sessionStart["reply_action_order"] as? String, "reply_before_action")
    }
}
