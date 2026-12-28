import AppKit
import CoreGraphics
import Foundation
import os

/// Dual-format parser and validator for Skydive's 31-command DSL:
/// 1. Line-based `reply` format (streaming and batch)
/// 2. Structured `appAction` JSON (`skydive_v1`) format
public enum DesktopCommandSyntax {
    private static let parserLogger = Logger(subsystem: "com.copilot.skydive", category: "dsl.parser")

    public static let maxTextUTF16Length = 4096
    public static let multilineTextStartToken = "<<END_TEXT"
    public static let multilineTextEndToken = "END_TEXT"
    public static let allowedDrawingIDCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_-")
    public static let allowedTaskIDCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")

    /// Normalized names accepted by `isValidColor` (148 W3C CSS named colors, theme aliases,
    /// Chinese names, and `clear` / `transparent`). Hyphen and underscore forms are accepted
    /// via `SkydiveNamedColors.normalize`, not by listing every spelling here.
    public static let knownColorNames: Set<String> = SkydiveNamedColors.acceptedNames

    /// Legacy Copilot-only verbs explicitly retired in favor of the pure 31-command Skydive DSL.
    public static let retiredLegacyVerbs: Set<String> = [
        "say", "done", "drag", "open_app", "open_url", "recall_screen", "focus_window",
        "list_windows", "zoom", "clipboard", "copy_file_to_clipboard",
        "vfs_read", "vfs_write", "vfs_append", "vfs_delete", "vfs_list",
        "hover", "type_text", "type", "type_submit", "screenshot", "draw",
        "highlight", "pin_card", "erase", "bg_fill", "answer"
    ]

    /// Optional picture bounds (width, height in picture pixels) for strict in-picture validation.
    public struct PictureBounds: Equatable, Sendable {
        public let width: Double
        public let height: Double

        public init(width: Double, height: Double) {
            self.width = max(1.0, width)
            self.height = max(1.0, height)
        }

        public func contains(x: Double, y: Double) -> Bool {
            x.isFinite && y.isFinite && x >= 0.0 && x <= width && y >= 0.0 && y <= height
        }
    }

    // MARK: - Line Classification & Single-Line Command Parser

    public enum ParsedLine: Equatable, Sendable {
        case empty
        case prose(String)
        case command(SkydiveAppEvent.Command)
    }

    /// Parses a single line in `reply` format.
    /// - Returns `.prose(line)` for natural language text that does not begin with a command verb.
    /// - Returns `.command(...)` for valid Skydive commands.
    /// - Throws `DesktopControlError` when a line invokes a known command (or retired legacy verb) with invalid arguments.
    public static func parseReplyLine(
        _ rawLine: String,
        pictureBounds: PictureBounds? = nil
    ) throws -> ParsedLine {
        if rawLine.contains("\n") || rawLine.contains("\r") {
            throw DesktopControlError.invalidLineBreak
        }
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return .empty }

        // Check compact prefix forms without space: moveX,Y / scrollDY[,DX] / sleepMS
        if let compact = try tryParseCompactPrefix(trimmed, pictureBounds: pictureBounds) {
            return .command(compact)
        }

        let (head, rest) = splitFirstToken(trimmed)
        let lowerHead = head.lowercased()

        // Explicit rejection of retired legacy verbs when used as bare commands.
        if retiredLegacyVerbs.contains(lowerHead) {
            throw DesktopControlError.unsupportedCommand(lowerHead)
        }

        // Ordinary Title-Case English prose sentences starting with a command word
        // (e.g. "Click the button below.", "Press enter to continue.", "Click here next. move 400,200")
        // must remain `.prose` rather than throwing a command error or misparsing as `press`.
        if isCapitalizedEnglishWord(head) && !rest.isEmpty {
            if lowerHead == "press" || lowerHead == "hold" {
                if rest.contains(where: { $0.isWhitespace }) {
                    return .prose(trimmed)
                }
            } else if lowerHead == "text" {
                if let last = trimmed.last, ".!?。！？".contains(last), rest.contains(where: { $0.isWhitespace }) {
                    return .prose(trimmed)
                }
            }
        }

        // Dispatch exact 31-command line syntax + direct ink tool verbs.
        do {
            switch lowerHead {
            case "move":
                return .command(try parseMove(rest: rest, rawLine: trimmed, pictureBounds: pictureBounds))
            case "click":
                return .command(try parseClick(rest: rest, rawLine: trimmed, pictureBounds: pictureBounds))
            case "scroll":
                return .command(try parseScroll(rest: rest, rawLine: trimmed))
            case "angle":
                return .command(try parseAngle(rest: rest, rawLine: trimmed))
            case "press":
                return .command(try parsePress(rest: rest, rawLine: trimmed))
            case "hold":
                return .command(try parseHold(rest: rest, rawLine: trimmed))
            case "release":
                return .command(try parseRelease(rest: rest, rawLine: trimmed))
            case "text":
                return .command(try parseText(rawLine: trimmed))
            case "hotkey":
                return .command(try parseHotkey(rest: rest, rawLine: trimmed))
            case "sleep":
                return .command(try parseSleep(rest: rest, rawLine: trimmed))
            case "confirm":
                return .command(try parseConfirm(rest: rest, rawLine: trimmed, pictureBounds: pictureBounds))
            case "confirm.cancel":
                guard rest.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw DesktopControlError.invalidCommandArgument("confirm.cancel takes no arguments.")
                }
                return .command(SkydiveAppEvent.Command(kind: .confirmCancel, rawLine: trimmed))
            case "inspect":
                guard rest.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw DesktopControlError.inspectTakesNoArguments
                }
                return .command(SkydiveAppEvent.Command(kind: .inspect, rawLine: trimmed))
            case "stop":
                guard rest.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw DesktopControlError.invalidCommandArgument("stop takes no arguments.")
                }
                return .command(SkydiveAppEvent.Command(kind: .stop, rawLine: trimmed))
            case "hangup":
                guard rest.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw DesktopControlError.invalidCommandArgument("hangup takes no arguments.")
                }
                return .command(SkydiveAppEvent.Command(kind: .hangup, rawLine: trimmed))
            case "box", "rect", "fill":
                return .command(try parseBoxLike(kindName: lowerHead, rest: rest, rawLine: trimmed, pictureBounds: pictureBounds))
            case "line":
                return .command(try parseLine(rest: rest, rawLine: trimmed, pictureBounds: pictureBounds))
            case "circle":
                return .command(try parseCircle(rest: rest, rawLine: trimmed, pictureBounds: pictureBounds))
            case "arc":
                return .command(try parseArc(rest: rest, rawLine: trimmed, pictureBounds: pictureBounds))
            case "polyline":
                return .command(try parsePolyline(rest: rest, rawLine: trimmed, pictureBounds: pictureBounds))
            case "platter":
                return .command(try parsePlatter(rest: rest, rawLine: trimmed, pictureBounds: pictureBounds))
            case "label":
                return .command(try parseLabel(rest: rest, rawLine: trimmed, pictureBounds: pictureBounds))
            case "clear", "annotations.clear":
                return .command(try parseClear(rest: rest, rawLine: trimmed))
            case "canvas":
                return .command(try parseCanvas(rest: rest, rawLine: trimmed, pictureBounds: pictureBounds))
            case "canvas.list":
                guard rest.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw DesktopControlError.invalidCommandArgument("canvas.list takes no arguments.")
                }
                return .command(SkydiveAppEvent.Command(kind: .canvasList, rawLine: trimmed))
            case "ink":
                return .command(try parseInkPrefixed(rest: rest, rawLine: trimmed, pictureBounds: pictureBounds))
            case "pen", "pen2", "pen3", "pen4", "pen5", "pen6", "pen7", "bg", "eraser", "selection", "text1":
                return .command(try parseInkDirect(toolName: lowerHead, rest: rest, rawLine: trimmed, pictureBounds: pictureBounds))
            case "task.activate":
                return .command(try parseTask(kind: .taskActivate, rest: rest, rawLine: trimmed, requireID: true))
            case "task.dismiss":
                return .command(try parseTask(kind: .taskDismiss, rest: rest, rawLine: trimmed, requireID: true))
            case "task.finish":
                return .command(try parseTask(kind: .taskFinish, rest: rest, rawLine: trimmed, requireID: false))
            default:
                // Any line that looks like a dotted command namespace (e.g. `foo.bar`) is treated as unsupported command.
                // Require letters on both sides of the dot so numbered prose lines like `1. Done` or `1. \`click\`` are never rejected as dotted commands.
                if lowerHead.contains("."),
                   lowerHead.first?.isLetter == true,
                   lowerHead.last?.isLetter == true,
                   lowerHead.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" }) {
                    throw DesktopControlError.unsupportedCommand(lowerHead)
                }
                return .prose(trimmed)
            }
        } catch {
            if isCapitalizedEnglishWord(head) && !rest.isEmpty {
                return .prose(trimmed)
            }
            throw error
        }
    }

    /// Strictly parses a command line, rejecting plain prose with `.expectedSkydiveAppCommand`.
    public static func parseCommandLine(
        _ rawLine: String,
        pictureBounds: PictureBounds? = nil
    ) throws -> SkydiveAppEvent.Command {
        switch try parseReplyLine(rawLine, pictureBounds: pictureBounds) {
        case .command(let cmd):
            return cmd
        case .empty, .prose:
            throw DesktopControlError.expectedSkydiveAppCommand
        }
    }

    // MARK: - Inline Prose + Trailing Command Splitting

    private enum InlineSplitBoundary {
        case cjkSentenceEnding      // 。 ！ ？ ：
        case cjkClausePunctuation   // ；
        case asciiSentenceTerminator // . ! ?
        case asciiClausePunctuation  // : ;
        case whitespaceAfterCJK
    }

    private static let cjkSentenceEndingPunctuation: Set<Character> = ["。", "！", "？", "："]
    private static let cjkClausePunctuation: Set<Character> = ["；"]
    private static let asciiSentenceTerminatorPunctuation: Set<Character> = [".", "!", "?"]
    private static let asciiClausePunctuation: Set<Character> = [":", ";"]

    /// Conservatively detects when a prose line ends with a concatenated canonical Skydive command
    /// after sentence punctuation (`。`, `.`, `!`, `！`, `?`, `？`, `：`, `:`, `;`, `；`) or
    /// whitespace following CJK characters (e.g. `我先打开应用。hotkey spotlight`, `Opening now. move 400,200`,
    /// `Done！stop`), returning the trimmed prose prefix and strictly parsed command with `rawLine` set
    /// to the command suffix alone.
    ///
    /// Returns `nil` for ordinary prose sentences (such as `"Please wait a moment."`,
    /// `"Click the button below."`, `"I will stop after this."`, `"Press enter to continue."`).
    public static func splitInlineProseAndCommand(
        _ rawLine: String,
        pictureBounds: PictureBounds? = nil
    ) -> (prose: String, command: SkydiveAppEvent.Command)? {
        guard !rawLine.contains("\n"), !rawLine.contains("\r") else { return nil }
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        var idx = trimmed.startIndex
        while idx < trimmed.endIndex {
            let ch = trimmed[idx]
            let nextIdx = trimmed.index(after: idx)
            let boundary: InlineSplitBoundary?
            let prefixEnd: String.Index

            if cjkSentenceEndingPunctuation.contains(ch) {
                boundary = .cjkSentenceEnding
                prefixEnd = nextIdx
            } else if cjkClausePunctuation.contains(ch) {
                boundary = .cjkClausePunctuation
                prefixEnd = nextIdx
            } else if asciiSentenceTerminatorPunctuation.contains(ch) {
                boundary = .asciiSentenceTerminator
                prefixEnd = nextIdx
            } else if asciiClausePunctuation.contains(ch) {
                boundary = .asciiClausePunctuation
                prefixEnd = nextIdx
            } else if ch.isWhitespace,
                      idx > trimmed.startIndex,
                      isCJKOrFullwidthCharacter(trimmed[trimmed.index(before: idx)]) {
                boundary = .whitespaceAfterCJK
                prefixEnd = idx
            } else {
                boundary = nil
                prefixEnd = idx
            }

            if let boundary {
                var suffixStart = prefixEnd
                while suffixStart < trimmed.endIndex && trimmed[suffixStart].isWhitespace {
                    suffixStart = trimmed.index(after: suffixStart)
                }
                if suffixStart < trimmed.endIndex {
                    let prosePrefix = String(trimmed[..<prefixEnd]).trimmingCharacters(in: .whitespaces)
                    let commandSuffix = String(trimmed[suffixStart...]).trimmingCharacters(in: .whitespaces)
                    if !prosePrefix.isEmpty,
                       !commandSuffix.isEmpty,
                       let cmd = parseEligibleInlineCommandSuffix(
                           commandSuffix,
                           boundary: boundary,
                           pictureBounds: pictureBounds
                       ) {
                        return (prose: prosePrefix, command: cmd)
                    }
                }
            }

            idx = nextIdx
        }

        return nil
    }

    private static func parseEligibleInlineCommandSuffix(
        _ suffix: String,
        boundary: InlineSplitBoundary,
        pictureBounds: PictureBounds?
    ) -> SkydiveAppEvent.Command? {
        let (head, rest) = splitFirstToken(suffix)
        guard let firstScalar = head.unicodeScalars.first,
              firstScalar.isASCII,
              firstScalar.value >= 97 && firstScalar.value <= 122 else {
            // Canonical Skydive commands always start with a lowercase ASCII verb.
            // Rejecting Title-Case English sentence starts prevents false splits like `"Step 1. Text me."`.
            return nil
        }
        guard !head.unicodeScalars.contains(where: { $0.isASCII && $0.value >= 65 && $0.value <= 90 }) else {
            return nil
        }
        guard let cmd = try? parseCommandLine(suffix, pictureBounds: pictureBounds) else {
            return nil
        }

        switch cmd.kind {
        case .stop, .hangup, .inspect, .release:
            return boundary == .cjkSentenceEnding ? cmd : nil

        case .annotationsClear:
            if head == "annotations.clear" || cmd.placement?.id != nil {
                return cmd
            }
            return boundary == .cjkSentenceEnding ? cmd : nil

        case .click:
            if !rest.isEmpty {
                return cmd
            }
            return boundary == .cjkSentenceEnding ? cmd : nil

        case .sleep:
            // Require explicit numeric duration (`sleep 250` or `sleep250`), never bare `sleep`.
            return (head != "sleep" || !rest.isEmpty) ? cmd : nil

        case .press:
            guard !rest.isEmpty,
                  !rest.contains(where: { $0.isWhitespace }),
                  (try? DesktopText.Layout.parseChord(rest)) != nil else {
                return nil
            }
            return cmd

        case .hold:
            guard !rest.isEmpty,
                  !rest.contains(where: { $0.isWhitespace }),
                  SkydiveAppEvent.MouseButton.parse(rest) != nil || (try? DesktopText.Layout.parseChord(rest)) != nil else {
                return nil
            }
            return cmd

        case .text:
            // Restrict freeform `text` splitting strictly to explicit sentence-ending punctuation
            // (`.cjkSentenceEnding` or `.asciiSentenceTerminator`) so bilingual prose like
            // `"正在检查 text 输入框。"` or `"Checking: text field is empty."` is never falsely split.
            guard !rest.isEmpty,
                  boundary == .cjkSentenceEnding || boundary == .asciiSentenceTerminator else {
                return nil
            }
            return cmd

        case .canvas:
            let (firstArg, _) = splitFirstToken(rest)
            let lowerArg = firstArg.lowercased()
            let isExplicitCanvasSyntax =
                SkydiveAppEvent.CanvasOperation(rawValue: lowerArg) != nil
                || lowerArg == "list"
                || lowerArg == "id"
                || lowerArg == "title"
                || parseCSVNumbers(firstArg, expectedCount: 4) != nil
            return isExplicitCanvasSyntax ? cmd : nil

        case .move, .scroll, .angle, .hotkey, .confirm, .confirmCancel,
             .box, .rect, .fill, .line, .circle, .arc, .polyline, .platter, .label,
             .canvasList, .ink, .taskActivate, .taskDismiss, .taskFinish:
            return cmd
        }
    }

    private static func isCapitalizedEnglishWord(_ token: String) -> Bool {
        let scalars = Array(token.unicodeScalars)
        guard scalars.count >= 2,
              scalars[0].isASCII, scalars[0].value >= 65 && scalars[0].value <= 90 else {
            return false
        }
        return scalars.dropFirst().allSatisfy { $0.isASCII && $0.value >= 97 && $0.value <= 122 }
    }

    private static func isCJKOrFullwidthCharacter(_ ch: Character) -> Bool {
        for scalar in ch.unicodeScalars {
            switch scalar.value {
            case 0x3000...0x303F, // CJK Symbols and Punctuation
                 0x3040...0x30FF, // Hiragana & Katakana
                 0x3400...0x4DBF, // CJK Unified Ideographs Extension A
                 0x4E00...0x9FFF, // CJK Unified Ideographs
                 0xAC00...0xD7AF, // Hangul Syllables
                 0xF900...0xFAFF, // CJK Compatibility Ideographs
                 0xFF00...0xFFEF, // Halfwidth and Fullwidth Forms
                 0x20000...0x2A6DF: // CJK Extension B
                return true
            default:
                continue
            }
        }
        return false
    }

    // MARK: - Compact Prefix Forms (`moveX,Y`, `scrollDY[,DX]`, `sleepMS`)

    private static func tryParseCompactPrefix(
        _ trimmed: String,
        pictureBounds: PictureBounds?
    ) throws -> SkydiveAppEvent.Command? {
        let lower = trimmed.lowercased()

        // `moveX,Y [SPEED]` (no space after `move`, followed by digit, '+', or '-')
        if lower.hasPrefix("move"), trimmed.count > 4 {
            let after = trimmed.index(trimmed.startIndex, offsetBy: 4)
            let nextChar = trimmed[after]
            if nextChar.isNumber || nextChar == "+" || nextChar == "-" {
                return try parseMove(rest: String(trimmed[after...]), rawLine: trimmed, pictureBounds: pictureBounds)
            }
        }

        // `scrollDY` or `scrollDY,DX`
        if lower.hasPrefix("scroll"), trimmed.count > 6 {
            let after = trimmed.index(trimmed.startIndex, offsetBy: 6)
            let nextChar = trimmed[after]
            if nextChar.isNumber || nextChar == "+" || nextChar == "-" {
                return try parseScroll(rest: String(trimmed[after...]), rawLine: trimmed)
            }
        }

        // `sleepMILLISECONDS`
        if lower.hasPrefix("sleep"), trimmed.count > 5 {
            let after = trimmed.index(trimmed.startIndex, offsetBy: 5)
            let nextChar = trimmed[after]
            if nextChar.isNumber || nextChar == "+" || nextChar == "-" || nextChar == "." {
                return try parseSleep(rest: String(trimmed[after...]), rawLine: trimmed)
            }
        }

        return nil
    }

    // MARK: - Pointer & Mouse Parsers

    private static func parseMove(
        rest: String,
        rawLine: String,
        pictureBounds: PictureBounds?
    ) throws -> SkydiveAppEvent.Command {
        let tokens = rest.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty, tokens.count <= 3 else {
            throw DesktopControlError.useMoveSyntax
        }

        let point: SkydiveAppEvent.Point
        let speedToken: String?
        if let directPoint = parsePoint(tokens[0]) {
            guard tokens.count <= 2 else { throw DesktopControlError.useMoveSyntax }
            point = directPoint
            speedToken = tokens.count == 2 ? tokens[1] : nil
        } else if tokens.count >= 2, !tokens[0].contains(","), let spacedPoint = parsePoint("\(tokens[0]),\(tokens[1])") {
            point = spacedPoint
            speedToken = tokens.count == 3 ? tokens[2] : nil
        } else {
            throw DesktopControlError.invalidMoveCoordinates
        }

        if point.isAbsolute, let bounds = pictureBounds, !bounds.contains(x: point.x, y: point.y) {
            throw DesktopControlError.absoluteCoordinatesOutOfPicture
        }

        var speed: SkydiveAppEvent.MoveSpeed? = nil
        if let speedToken {
            speed = try parseMoveSpeed(speedToken)
        }
        return SkydiveAppEvent.Command(kind: .move, rawLine: rawLine, point: point, moveSpeed: speed)
    }

    private static func parseMoveSpeed(_ token: String) throws -> SkydiveAppEvent.MoveSpeed {
        let lower = token.lowercased()
        if let preset = SkydiveAppEvent.CursorSpeedPreset(rawValue: lower) {
            return .preset(preset)
        }
        guard let val = parseFiniteDouble(token), val >= 1.0 else {
            throw DesktopControlError.invalidMoveSpeed
        }
        return .pointsPerSecond(val)
    }

    private static func parseClick(
        rest: String,
        rawLine: String,
        pictureBounds: PictureBounds?
    ) throws -> SkydiveAppEvent.Command {
        let tokens = rest.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if tokens.isEmpty {
            return SkydiveAppEvent.Command(kind: .click, rawLine: rawLine, button: .left, clickCount: 1)
        }

        var button: SkydiveAppEvent.MouseButton = .left
        var clickCount = 1
        var sawButton = false
        var sawCount = false

        for token in tokens {
            let lower = token.lowercased()
            if let b = SkydiveAppEvent.MouseButton.parse(lower) {
                guard !sawButton else { throw DesktopControlError.invalidMouseButton }
                button = b
                sawButton = true
            } else if parsePoint(token) != nil {
                throw DesktopControlError.invalidCommandArgument("click does not take coordinates. Use move X,Y then click [left|right|middle].")
            } else if let count = Int(token), (1...3).contains(count) {
                guard !sawCount else { throw DesktopControlError.invalidMouseButton }
                clickCount = count
                sawCount = true
            } else {
                throw DesktopControlError.invalidMouseButton
            }
        }

        return SkydiveAppEvent.Command(kind: .click, rawLine: rawLine, point: nil, button: button, clickCount: clickCount)
    }

    private static func parseScroll(rest: String, rawLine: String) throws -> SkydiveAppEvent.Command {
        let trimmed = rest.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            throw DesktopControlError.invalidScrollArguments
        }
        // Strictly `scrollDY` or `scrollDY,DX` (vertical first, integer pixels).
        // Also tolerate `scroll DY` or `scroll DY,DX` without ambiguity.
        let parts: [String]
        if trimmed.contains(",") {
            parts = trimmed.split(separator: ",", omittingEmptySubsequences: false).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
        } else {
            parts = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        }
        guard parts.count == 1 || parts.count == 2 else {
            throw DesktopControlError.invalidScrollArguments
        }
        guard let dy = parseStrictInteger(parts[0]) else {
            throw DesktopControlError.invalidScrollArguments
        }
        let dx: Int
        if parts.count == 2 {
            guard let parsedDX = parseStrictInteger(parts[1]) else {
                throw DesktopControlError.invalidScrollArguments
            }
            dx = parsedDX
        } else {
            dx = 0
        }
        return SkydiveAppEvent.Command(kind: .scroll, rawLine: rawLine, scrollDY: dy, scrollDX: dx)
    }

    private static func parseAngle(rest: String, rawLine: String) throws -> SkydiveAppEvent.Command {
        let trimmed = rest.trimmingCharacters(in: .whitespaces)
        guard let deg = parseFiniteDouble(trimmed), deg >= -360.0, deg <= 360.0 else {
            throw DesktopControlError.invalidMouseAngle
        }
        return SkydiveAppEvent.Command(kind: .angle, rawLine: rawLine, angleDegrees: deg)
    }

    // MARK: - Keyboard, Text & Hotkey Parsers

    private static func parsePress(rest: String, rawLine: String) throws -> SkydiveAppEvent.Command {
        let token = rest.trimmingCharacters(in: .whitespaces)
        guard !token.isEmpty else {
            throw DesktopControlError.invalidCommandArgument("Use press KEY or press MOD+KEY.")
        }
        return SkydiveAppEvent.Command(kind: .press, rawLine: rawLine, keyToken: token)
    }

    private static func parseHold(rest: String, rawLine: String) throws -> SkydiveAppEvent.Command {
        let token = rest.trimmingCharacters(in: .whitespaces)
        guard !token.isEmpty, !token.contains(where: { $0.isWhitespace }) else {
            throw DesktopControlError.invalidCommandArgument("Use hold KEY or hold left|right|middle.")
        }
        if let button = SkydiveAppEvent.MouseButton.parse(token) {
            return SkydiveAppEvent.Command(kind: .hold, rawLine: rawLine, button: button, keyToken: button.rawValue)
        }
        return SkydiveAppEvent.Command(kind: .hold, rawLine: rawLine, keyToken: token)
    }

    private static func parseRelease(rest: String, rawLine: String) throws -> SkydiveAppEvent.Command {
        guard rest.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw DesktopControlError.invalidCommandArgument("release takes no arguments.")
        }
        return SkydiveAppEvent.Command(kind: .release, rawLine: rawLine)
    }

    private static func parseText(rawLine: String) throws -> SkydiveAppEvent.Command {
        guard rawLine.count > 5 else {
            throw DesktopControlError.invalidCommandArgument("Use text LITERAL.")
        }
        let idx = rawLine.index(rawLine.startIndex, offsetBy: 4)
        guard rawLine[idx] == " " || rawLine[idx] == "\t" else {
            throw DesktopControlError.invalidCommandArgument("Use text LITERAL.")
        }
        let payload = String(rawLine[rawLine.index(after: idx)...])
        guard !payload.isEmpty else {
            throw DesktopControlError.invalidCommandArgument("Use text LITERAL.")
        }
        if payload.utf16.count > maxTextUTF16Length {
            throw DesktopControlError.oversizedTextCommand
        }
        return SkydiveAppEvent.Command(kind: .text, rawLine: rawLine, text: payload)
    }

    private static func parseHotkey(rest: String, rawLine: String) throws -> SkydiveAppEvent.Command {
        let token = rest.trimmingCharacters(in: .whitespaces)
        guard let hk = SymbolicHotKey.parse(token) else {
            throw DesktopControlError.unsupportedHotkey
        }
        return SkydiveAppEvent.Command(kind: .hotkey, rawLine: rawLine, hotkeyName: hk.rawValue)
    }

    // MARK: - Timing, Confirm & Task Parsers

    private static func parseSleep(rest: String, rawLine: String) throws -> SkydiveAppEvent.Command {
        let tokens = rest.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if tokens.isEmpty {
            return SkydiveAppEvent.Command(kind: .sleep, rawLine: rawLine, durationMs: 0.0, hardSleep: false)
        }
        guard tokens.count <= 2 else {
            throw DesktopControlError.invalidSleepSyntax
        }
        if tokens.count == 1 && tokens[0].lowercased() == "hard" {
            throw DesktopControlError.invalidSleepSyntax
        }
        var hardSleep = false
        if tokens.count == 2 {
            guard tokens[1].lowercased() == "hard" else {
                throw DesktopControlError.invalidSleepSyntax
            }
            hardSleep = true
        }
        guard let ms = parseFiniteDouble(tokens[0]), ms >= 0.0 else {
            throw DesktopControlError.invalidDuration
        }
        return SkydiveAppEvent.Command(kind: .sleep, rawLine: rawLine, durationMs: ms, hardSleep: hardSleep)
    }

    private static func parseConfirm(
        rest: String,
        rawLine: String,
        pictureBounds: PictureBounds?
    ) throws -> SkydiveAppEvent.Command {
        let tokens = rest.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if tokens.count == 1 && tokens[0].lowercased() == "cancel" {
            return SkydiveAppEvent.Command(kind: .confirmCancel, rawLine: rawLine)
        }
        guard tokens.count == 2 else {
            throw DesktopControlError.confirmRequiresPositiveDuration
        }
        guard let ms = parseFiniteDouble(tokens[0]), ms > 0.0 else {
            throw DesktopControlError.confirmRequiresPositiveDuration
        }
        guard let point = parsePoint(tokens[1]), point.isAbsolute else {
            throw DesktopControlError.confirmRequiresAbsoluteCoordinates
        }
        if let bounds = pictureBounds, !bounds.contains(x: point.x, y: point.y) {
            throw DesktopControlError.confirmRequiresAbsoluteCoordinates
        }
        return SkydiveAppEvent.Command(kind: .confirm, rawLine: rawLine, point: point, durationMs: ms)
    }

    private static func parseTask(
        kind: SkydiveAppEvent.Command.Kind,
        rest: String,
        rawLine: String,
        requireID: Bool
    ) throws -> SkydiveAppEvent.Command {
        let trimmed = rest.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            if requireID {
                throw DesktopControlError.invalidTaskID
            }
            return SkydiveAppEvent.Command(kind: kind, rawLine: rawLine, taskID: nil)
        }
        guard isValidTaskID(trimmed) else {
            throw DesktopControlError.invalidTaskID
        }
        return SkydiveAppEvent.Command(kind: kind, rawLine: rawLine, taskID: trimmed)
    }

    // MARK: - Drawing, Platter, Label & Canvas Parsers

    private static func parseBoxLike(
        kindName: String,
        rest: String,
        rawLine: String,
        pictureBounds: PictureBounds?
    ) throws -> SkydiveAppEvent.Command {
        let tokens = rest.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty,
              let coords = parseCSVNumbers(tokens[0], expectedCount: 4) else {
            throw DesktopControlError.drawingSyntax(kind: kindName)
        }
        let (x1, y1, x2, y2) = (coords[0], coords[1], coords[2], coords[3])
        guard x2 > x1 && y2 > y1 else {
            throw DesktopControlError.drawingSyntax(kind: kindName)
        }
        if let bounds = pictureBounds {
            guard bounds.contains(x: x1, y: y1) && bounds.contains(x: x2, y: y2) else {
                throw DesktopControlError.drawingSyntax(kind: kindName)
            }
        }
        let opts = try parseShapeOptions(Array(tokens.dropFirst()), kindName: kindName, allowFill: true)
        let kind: SkydiveAppEvent.Command.Kind = (kindName == "box") ? .box : (kindName == "rect" ? .rect : .fill)
        return SkydiveAppEvent.Command(
            kind: kind,
            rawLine: rawLine,
            placement: SkydiveAppEvent.Placement(
                id: opts.id,
                canvasID: opts.canvasID,
                x1: x1,
                y1: y1,
                x2: x2,
                y2: y2,
                trackFace: opts.trackFace
            ),
            style: SkydiveAppEvent.Style(
                color: opts.color,
                fillColor: opts.fillColor ?? (kind == .fill ? opts.color : nil),
                strokeColor: opts.strokeColor,
                width: opts.width
            )
        )
    }

    private static func parseLine(
        rest: String,
        rawLine: String,
        pictureBounds: PictureBounds?
    ) throws -> SkydiveAppEvent.Command {
        let tokens = rest.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty,
              let coords = parseCSVNumbers(tokens[0], expectedCount: 4) else {
            throw DesktopControlError.drawingSyntax(kind: "line")
        }
        let (x1, y1, x2, y2) = (coords[0], coords[1], coords[2], coords[3])
        guard x1 != x2 || y1 != y2 else {
            throw DesktopControlError.drawingSyntax(kind: "line")
        }
        if let bounds = pictureBounds {
            guard bounds.contains(x: x1, y: y1) && bounds.contains(x: x2, y: y2) else {
                throw DesktopControlError.drawingSyntax(kind: "line")
            }
        }
        let opts = try parseShapeOptions(Array(tokens.dropFirst()), kindName: "line", allowFill: false)
        return SkydiveAppEvent.Command(
            kind: .line,
            rawLine: rawLine,
            placement: SkydiveAppEvent.Placement(
                id: opts.id,
                canvasID: opts.canvasID,
                x1: x1,
                y1: y1,
                x2: x2,
                y2: y2,
                trackFace: opts.trackFace
            ),
            style: SkydiveAppEvent.Style(color: opts.color, strokeColor: opts.strokeColor, width: opts.width)
        )
    }

    private static func parseCircle(
        rest: String,
        rawLine: String,
        pictureBounds: PictureBounds?
    ) throws -> SkydiveAppEvent.Command {
        let tokens = rest.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty,
              let coords = parseCSVNumbers(tokens[0], expectedCount: 3) else {
            throw DesktopControlError.drawingSyntax(kind: "circle")
        }
        let (cx, cy, r) = (coords[0], coords[1], coords[2])
        guard r > 0.0 else {
            throw DesktopControlError.drawingSyntax(kind: "circle")
        }
        if let bounds = pictureBounds {
            guard bounds.contains(x: cx, y: cy) && r <= max(bounds.width, bounds.height) else {
                throw DesktopControlError.drawingSyntax(kind: "circle")
            }
        }
        let opts = try parseShapeOptions(Array(tokens.dropFirst()), kindName: "circle", allowFill: true)
        return SkydiveAppEvent.Command(
            kind: .circle,
            rawLine: rawLine,
            placement: SkydiveAppEvent.Placement(
                id: opts.id,
                canvasID: opts.canvasID,
                centerX: cx,
                centerY: cy,
                radius: r,
                trackFace: opts.trackFace
            ),
            style: SkydiveAppEvent.Style(color: opts.color, fillColor: opts.fillColor, strokeColor: opts.strokeColor, width: opts.width)
        )
    }

    private static func parseArc(
        rest: String,
        rawLine: String,
        pictureBounds: PictureBounds?
    ) throws -> SkydiveAppEvent.Command {
        let tokens = rest.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty,
              let coords = parseCSVNumbers(tokens[0], expectedCount: 5) else {
            throw DesktopControlError.drawingSyntax(kind: "arc")
        }
        let (cx, cy, r, startDeg, endDeg) = (coords[0], coords[1], coords[2], coords[3], coords[4])
        guard r > 0.0 else {
            throw DesktopControlError.drawingSyntax(kind: "arc")
        }
        if let bounds = pictureBounds {
            guard bounds.contains(x: cx, y: cy) else {
                throw DesktopControlError.drawingSyntax(kind: "arc")
            }
        }
        let opts = try parseShapeOptions(Array(tokens.dropFirst()), kindName: "arc", allowFill: false)
        return SkydiveAppEvent.Command(
            kind: .arc,
            rawLine: rawLine,
            placement: SkydiveAppEvent.Placement(
                id: opts.id,
                canvasID: opts.canvasID,
                centerX: cx,
                centerY: cy,
                radius: r,
                startAngle: startDeg,
                endAngle: endDeg,
                trackFace: opts.trackFace
            ),
            style: SkydiveAppEvent.Style(color: opts.color, strokeColor: opts.strokeColor, width: opts.width)
        )
    }

    private static func parsePolyline(
        rest: String,
        rawLine: String,
        pictureBounds: PictureBounds?
    ) throws -> SkydiveAppEvent.Command {
        let tokens = rest.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var pts: [SkydiveAppEvent.Point] = []
        var idx = 0
        while idx < tokens.count, let pt = parsePoint(tokens[idx]), pt.isAbsolute {
            if let bounds = pictureBounds, !bounds.contains(x: pt.x, y: pt.y) {
                throw DesktopControlError.drawingSyntax(kind: "polyline")
            }
            pts.append(pt)
            idx += 1
        }
        guard pts.count >= 2, pts.contains(where: { $0.x != pts[0].x || $0.y != pts[0].y }) else {
            throw DesktopControlError.drawingSyntax(kind: "polyline")
        }
        let opts = try parseShapeOptions(Array(tokens[idx...]), kindName: "polyline", allowFill: true)
        if opts.fillColor != nil {
            guard hasNonZeroPolygonArea(pts) else {
                throw DesktopControlError.invalidCommandArgument(
                    "Filled polyline requires at least 3 non-collinear points. \(DesktopControlError.drawingUsageHint(for: "polyline"))"
                )
            }
        }
        return SkydiveAppEvent.Command(
            kind: .polyline,
            rawLine: rawLine,
            points: pts,
            placement: SkydiveAppEvent.Placement(id: opts.id, canvasID: opts.canvasID, trackFace: opts.trackFace),
            style: SkydiveAppEvent.Style(
                color: opts.color,
                fillColor: opts.fillColor,
                strokeColor: opts.strokeColor,
                width: opts.width
            )
        )
    }

    private static func parsePlatter(
        rest: String,
        rawLine: String,
        pictureBounds: PictureBounds?
    ) throws -> SkydiveAppEvent.Command {
        let tokens = rest.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty,
              let coords = parseCSVNumbers(tokens[0], expectedCount: 4) else {
            throw DesktopControlError.drawingSyntax(kind: "platter")
        }
        let (x1, y1, x2, y2) = (coords[0], coords[1], coords[2], coords[3])
        guard x2 > x1 && y2 > y1 else {
            throw DesktopControlError.drawingSyntax(kind: "platter")
        }
        if let bounds = pictureBounds {
            guard bounds.contains(x: x1, y: y1) && bounds.contains(x: x2, y: y2) else {
                throw DesktopControlError.drawingSyntax(kind: "platter")
            }
        }
        var tint: String? = nil
        var radius: Double? = nil
        var id: String? = nil
        var canvasID: String? = nil
        var i = 1
        while i < tokens.count {
            let key = tokens[i].lowercased()
            switch key {
            case "tint":
                guard i + 1 < tokens.count else {
                    throw DesktopControlError.drawingSyntax(kind: "platter")
                }
                guard isValidColor(tokens[i + 1]) else {
                    throw unknownColorError(tokens[i + 1], role: "tint", kindName: "platter")
                }
                tint = tokens[i + 1]
                i += 2
            case "radius":
                guard i + 1 < tokens.count, let r = parseFiniteDouble(tokens[i + 1]), r >= 0.0 else {
                    throw DesktopControlError.drawingSyntax(kind: "platter")
                }
                radius = r
                i += 2
            case "id":
                guard i + 1 < tokens.count, isValidDrawingID(tokens[i + 1]) else {
                    throw DesktopControlError.drawingSyntax(kind: "platter")
                }
                id = tokens[i + 1]
                i += 2
            case "canvas":
                guard i + 1 < tokens.count, isValidDrawingID(tokens[i + 1]) else {
                    throw DesktopControlError.drawingSyntax(kind: "platter")
                }
                canvasID = tokens[i + 1]
                i += 2
            default:
                throw DesktopControlError.drawingSyntax(kind: "platter")
            }
        }
        return SkydiveAppEvent.Command(
            kind: .platter,
            rawLine: rawLine,
            placement: SkydiveAppEvent.Placement(id: id, canvasID: canvasID, x1: x1, y1: y1, x2: x2, y2: y2),
            style: SkydiveAppEvent.Style(tintColor: tint, cornerRadius: radius)
        )
    }

    private static func parseLabel(
        rest: String,
        rawLine: String,
        pictureBounds: PictureBounds?
    ) throws -> SkydiveAppEvent.Command {
        // Split header and `: TEXT` respecting quoted font names (`font "SF Pro"`).
        guard let colonIdx = findUnquotedColon(in: rest) else {
            throw DesktopControlError.drawingSyntax(kind: "label")
        }
        let header = String(rest[..<colonIdx]).trimmingCharacters(in: .whitespaces)
        let rawTextPayload = String(rest[rest.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
        let textPayload = unescapeSingleLineDisplayText(rawTextPayload)
        guard !textPayload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DesktopControlError.drawingSyntax(kind: "label")
        }

        let tokens = try tokenizeRespectingQuotes(header)
        guard !tokens.isEmpty, let pt = parsePoint(tokens[0]), pt.isAbsolute else {
            throw DesktopControlError.drawingSyntax(kind: "label")
        }
        if let bounds = pictureBounds, !bounds.contains(x: pt.x, y: pt.y) {
            throw DesktopControlError.drawingSyntax(kind: "label")
        }

        var color: String? = nil
        var textStyle: LabelFontStyle? = nil
        var fontSize: Double? = nil
        var fontName: String? = nil
        var emphasized = false
        var id: String? = nil
        var canvasID: String? = nil
        var trackFace = false

        var i = 1
        while i < tokens.count {
            let tok = tokens[i]
            let lower = tok.lowercased()
            switch lower {
            case "style":
                guard i + 1 < tokens.count, let parsed = LabelFontStyle.parse(tokens[i + 1]) else {
                    throw DesktopControlError.drawingSyntax(kind: "label")
                }
                textStyle = parsed
                i += 2
            case "size":
                guard i + 1 < tokens.count, let sz = parseFiniteDouble(tokens[i + 1]), sz > 0.0 else {
                    throw DesktopControlError.drawingSyntax(kind: "label")
                }
                fontSize = sz
                i += 2
            case "font":
                guard i + 1 < tokens.count else {
                    throw DesktopControlError.invalidFontName
                }
                let candidate = tokens[i + 1]
                guard isValidFontName(candidate) else {
                    throw DesktopControlError.invalidFontName
                }
                fontName = candidate
                i += 2
            case "emphasized":
                emphasized = true
                i += 1
            case "id":
                guard i + 1 < tokens.count, isValidDrawingID(tokens[i + 1]) else {
                    throw DesktopControlError.drawingSyntax(kind: "label")
                }
                id = tokens[i + 1]
                i += 2
            case "canvas":
                guard i + 1 < tokens.count, isValidDrawingID(tokens[i + 1]) else {
                    throw DesktopControlError.drawingSyntax(kind: "label")
                }
                canvasID = tokens[i + 1]
                i += 2
            case "track=face":
                trackFace = true
                i += 1
            default:
                if color == nil {
                    guard isValidColor(tok) else {
                        throw unknownColorError(tok, role: nil, kindName: "label")
                    }
                    color = tok
                    i += 1
                } else {
                    throw DesktopControlError.drawingSyntax(kind: "label")
                }
            }
        }

        return SkydiveAppEvent.Command(
            kind: .label,
            rawLine: rawLine,
            point: pt,
            placement: SkydiveAppEvent.Placement(id: id, canvasID: canvasID, trackFace: trackFace),
            style: SkydiveAppEvent.Style(
                color: color,
                textStyle: textStyle,
                fontSize: fontSize,
                fontName: fontName,
                emphasized: emphasized
            ),
            text: textPayload
        )
    }

    private static func parseClear(
        rest: String,
        rawLine: String
    ) throws -> SkydiveAppEvent.Command {
        let trimmed = rest.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            return SkydiveAppEvent.Command(kind: .annotationsClear, rawLine: rawLine)
        }
        let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let first = tokens[0].lowercased()
        if first != "id" && first != "canvas" {
            throw DesktopControlError.clearTakesNoArguments
        }
        var targetID: String? = nil
        var targetCanvasID: String? = nil
        var idx = 0
        while idx < tokens.count {
            let key = tokens[idx].lowercased()
            switch key {
            case "id":
                guard targetID == nil, idx + 1 < tokens.count, isValidDrawingID(tokens[idx + 1]) else {
                    throw DesktopControlError.invalidCommandArgument("Use clear or clear id NAME [canvas CID].")
                }
                targetID = tokens[idx + 1].lowercased()
                idx += 2
            case "canvas":
                guard targetCanvasID == nil, idx + 1 < tokens.count, isValidDrawingID(tokens[idx + 1]) else {
                    throw DesktopControlError.invalidCommandArgument("Use clear or clear id NAME [canvas CID].")
                }
                targetCanvasID = tokens[idx + 1].lowercased()
                idx += 2
            default:
                throw DesktopControlError.invalidCommandArgument("Use clear or clear id NAME [canvas CID].")
            }
        }
        guard let targetID else {
            throw DesktopControlError.invalidCommandArgument("Use clear or clear id NAME [canvas CID].")
        }
        return SkydiveAppEvent.Command(
            kind: .annotationsClear,
            rawLine: rawLine,
            placement: SkydiveAppEvent.Placement(id: targetID, canvasID: targetCanvasID)
        )
    }

    private static func parseCanvas(
        rest: String,
        rawLine: String,
        pictureBounds: PictureBounds?
    ) throws -> SkydiveAppEvent.Command {
        let tokens = try tokenizeCanvasTokens(rest)
        guard !tokens.isEmpty else {
            throw DesktopControlError.invalidCommandArgument("Use canvas open|close|focus|clear|move|resize|rename|list ...")
        }
        let first = tokens[0].value.lowercased()
        if first == "list" && !tokens[0].wasQuoted {
            guard tokens.count == 1 else {
                throw DesktopControlError.invalidCommandArgument("canvas list takes no arguments.")
            }
            return SkydiveAppEvent.Command(kind: .canvasList, rawLine: rawLine)
        }

        // Selective per-drawing canvas clear alias: `canvas <CID> clear id <NAME>`
        // (Preserves `canvas clear id <CID>` as full-canvas clear since `tokens[0] == "clear"`.)
        if tokens.count == 4,
           !tokens[0].wasQuoted,
           SkydiveAppEvent.CanvasOperation(rawValue: first) == nil,
           isValidDrawingID(tokens[0].value),
           tokens[1].value.lowercased() == "clear",
           tokens[2].value.lowercased() == "id",
           isValidDrawingID(tokens[3].value) {
            return SkydiveAppEvent.Command(
                kind: .annotationsClear,
                rawLine: rawLine,
                placement: SkydiveAppEvent.Placement(
                    id: tokens[3].value.lowercased(),
                    canvasID: tokens[0].value.lowercased()
                )
            )
        }

        let op: SkydiveAppEvent.CanvasOperation
        var idx = 1
        if !tokens[0].wasQuoted, let parsedOp = SkydiveAppEvent.CanvasOperation(rawValue: first) {
            op = parsedOp
        } else {
            op = .open
            idx = 0
        }

        var canvasID: String? = nil
        var title: String? = nil
        var x1: Double? = nil
        var y1: Double? = nil
        var x2: Double? = nil
        var y2: Double? = nil

        while idx < tokens.count {
            let entry = tokens[idx]
            let tok = entry.value
            let lower = tok.lowercased()
            if !entry.wasQuoted && lower == "id" {
                guard idx + 1 < tokens.count, isValidDrawingID(tokens[idx + 1].value) else {
                    throw DesktopControlError.invalidCommandArgument("Invalid canvas ID.")
                }
                canvasID = tokens[idx + 1].value
                idx += 2
            } else if !entry.wasQuoted && lower == "title" {
                guard idx + 1 < tokens.count else {
                    throw DesktopControlError.invalidCommandArgument("Missing canvas title.")
                }
                title = tokens[idx + 1].value
                idx += 2
            } else if !entry.wasQuoted, let rect = parseCSVNumbers(tok, expectedCount: 4) {
                guard x1 == nil && y1 == nil && x2 == nil && y2 == nil else {
                    throw DesktopControlError.invalidCommandArgument("Duplicate canvas coordinates '\(tok)'.")
                }
                guard !tok.contains("+"),
                      rect.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1_000_000 }) else {
                    throw DesktopControlError.absoluteCoordinatesOutOfPicture
                }
                if let bounds = pictureBounds {
                    guard bounds.contains(x: rect[0], y: rect[1]),
                          bounds.contains(x: rect[2], y: rect[3]) else {
                        throw DesktopControlError.absoluteCoordinatesOutOfPicture
                    }
                }
                x1 = rect[0]; y1 = rect[1]; x2 = rect[2]; y2 = rect[3]
                idx += 1
            } else if !entry.wasQuoted,
                      (op == .move || op == .open || op == .resize),
                      let pair = parseCSVNumbers(tok, expectedCount: 2) {
                guard x1 == nil && y1 == nil && x2 == nil && y2 == nil else {
                    throw DesktopControlError.invalidCommandArgument("Duplicate canvas coordinates '\(tok)'.")
                }
                guard !tok.contains("+") else {
                    throw DesktopControlError.absoluteCoordinatesOutOfPicture
                }
                if op == .resize {
                    guard pair[0].isFinite, pair[1].isFinite,
                          pair[0] > 0, pair[1] > 0,
                          pair[0] <= 1_000_000, pair[1] <= 1_000_000 else {
                        throw DesktopControlError.absoluteCoordinatesOutOfPicture
                    }
                    if let bounds = pictureBounds {
                        guard pair[0] <= bounds.width, pair[1] <= bounds.height else {
                            throw DesktopControlError.absoluteCoordinatesOutOfPicture
                        }
                    }
                } else {
                    guard pair[0].isFinite, pair[1].isFinite,
                          pair[0] >= 0, pair[1] >= 0,
                          pair[0] <= 1_000_000, pair[1] <= 1_000_000 else {
                        throw DesktopControlError.absoluteCoordinatesOutOfPicture
                    }
                    if let bounds = pictureBounds {
                        guard bounds.contains(x: pair[0], y: pair[1]) else {
                            throw DesktopControlError.absoluteCoordinatesOutOfPicture
                        }
                    }
                }
                x1 = pair[0]; y1 = pair[1]
                idx += 1
            } else if !entry.wasQuoted && looksLikeCoordinateToken(tok) {
                throw DesktopControlError.invalidCommandArgument(
                    "Invalid canvas coordinates '\(tok)'. Use X,Y or X1,Y1,X2,Y2."
                )
            } else if !entry.wasQuoted && canvasID == nil && isValidDrawingID(tok) {
                canvasID = tok
                idx += 1
            } else if op == .move || op == .resize {
                throw DesktopControlError.invalidCommandArgument(
                    "Unexpected canvas \(op.rawValue) argument '\(tok)'. Use canvas \(op.rawValue) id <ID> X,Y or X1,Y1,X2,Y2."
                )
            } else if title == nil {
                title = tok
                idx += 1
            } else {
                throw DesktopControlError.invalidCommandArgument("Unexpected canvas argument '\(tok)'.")
            }
        }

        if (op == .move || op == .resize), (x1 == nil || y1 == nil) {
            throw DesktopControlError.invalidCommandArgument(
                "Use canvas \(op.rawValue) id <ID> X,Y or X1,Y1,X2,Y2."
            )
        }

        return SkydiveAppEvent.Command(
            kind: .canvas,
            rawLine: rawLine,
            placement: SkydiveAppEvent.Placement(canvasID: canvasID, title: title, x1: x1, y1: y1, x2: x2, y2: y2),
            canvasOperation: op
        )
    }

    // MARK: - Ink Parser (11 Tools + All 18 Original Error Diagnostics)

    private static func parseInkPrefixed(
        rest: String,
        rawLine: String,
        pictureBounds: PictureBounds?
    ) throws -> SkydiveAppEvent.Command {
        let (toolTok, afterTool) = splitFirstToken(rest.trimmingCharacters(in: .whitespaces))
        guard !toolTok.isEmpty else {
            throw DesktopControlError.unknownInkTool
        }
        return try parseInkDirect(toolName: toolTok.lowercased(), rest: afterTool, rawLine: rawLine, pictureBounds: pictureBounds)
    }

    private static func parseInkDirect(
        toolName: String,
        rest: String,
        rawLine: String,
        pictureBounds: PictureBounds?
    ) throws -> SkydiveAppEvent.Command {
        guard let tool = SkydiveAppEvent.Ink.Tool(rawValue: toolName) else {
            throw DesktopControlError.unknownInkTool
        }
        let trimmedRest = rest.trimmingCharacters(in: .whitespaces)

        switch tool {
        case .text1:
            return try parseInkText1(rest: trimmedRest, rawLine: rawLine, pictureBounds: pictureBounds)
        case .bg:
            return try parseInkBg(rest: trimmedRest, rawLine: rawLine, pictureBounds: pictureBounds)
        case .selection:
            return try parseInkSelection(rest: trimmedRest, rawLine: rawLine, pictureBounds: pictureBounds)
        case .pen, .pen2, .pen3, .pen4, .pen5, .pen6, .pen7, .eraser:
            return try parseInkPenOrEraser(tool: tool, rest: trimmedRest, rawLine: rawLine, pictureBounds: pictureBounds)
        }
    }

    private static func parseInkText1Header(
        _ header: String,
        pictureBounds: PictureBounds?
    ) throws -> (color: String?, size: Double?, point: SkydiveAppEvent.Point, id: String?, trackFace: Bool) {
        let tokens = header.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var color: String? = nil
        var size: Double? = nil
        var points: [SkydiveAppEvent.Point] = []
        var id: String? = nil
        var trackFace = false

        var i = 0
        while i < tokens.count {
            let tok = tokens[i]
            let lower = tok.lowercased()
            if lower == "id" {
                guard id == nil, i + 1 < tokens.count, isValidDrawingID(tokens[i + 1]) else {
                    throw DesktopControlError.invalidText1Syntax
                }
                id = tokens[i + 1].lowercased()
                i += 2
            } else if lower == "track=face" {
                trackFace = true
                i += 1
            } else if let pt = parsePoint(tok) {
                guard pt.isAbsolute else { throw DesktopControlError.startWithAbsolutePoint }
                points.append(pt)
                i += 1
            } else if let sz = parseFiniteDouble(tok), sz > 0.0 {
                size = sz
                i += 1
            } else if isValidColor(tok) {
                color = tok
                i += 1
            } else {
                throw DesktopControlError.invalidText1Syntax
            }
        }
        guard points.count == 1 else {
            if points.isEmpty { throw DesktopControlError.supplyAtLeastOneDrawingPoint }
            throw DesktopControlError.oneStartingPointPerLabel
        }
        if let bounds = pictureBounds, !bounds.contains(x: points[0].x, y: points[0].y) {
            throw DesktopControlError.absoluteCoordinatesOutOfPicture
        }
        return (color: color, size: size, point: points[0], id: id, trackFace: trackFace)
    }

    /// Unescapes `\n` into a real newline and `\\` into a literal backslash in a single left-to-right scan,
    /// leaving all other backslash sequences (e.g. `C:\foo\bar`, `\t`, `\U`) intact.
    /// When `holdBackTrailingBackslash` is true (streaming partial preview), an unpaired trailing `\` is held
    /// back until the next token arrives so chunked `\n` / `\\` sequences remain prefix-monotonic.
    public static func unescapeSingleLineDisplayText(
        _ raw: String,
        holdBackTrailingBackslash: Bool = false
    ) -> String {
        guard raw.contains("\\") else { return raw }
        var result = String()
        result.reserveCapacity(raw.utf8.count)
        var i = raw.startIndex
        while i < raw.endIndex {
            let ch = raw[i]
            if ch == "\\" {
                let next = raw.index(after: i)
                if next < raw.endIndex {
                    let nextCh = raw[next]
                    if nextCh == "n" {
                        result.append("\n")
                        i = raw.index(after: next)
                        continue
                    } else if nextCh == "\\" {
                        result.append("\\")
                        i = raw.index(after: next)
                        continue
                    }
                } else if holdBackTrailingBackslash {
                    break
                }
            }
            result.append(ch)
            i = raw.index(after: i)
        }
        return result
    }

    private static func parseInkText1(
        rest: String,
        rawLine: String,
        pictureBounds: PictureBounds?
    ) throws -> SkydiveAppEvent.Command {
        guard let colonIdx = rest.firstIndex(of: ":") else {
            throw DesktopControlError.invalidText1Syntax
        }
        let header = String(rest[..<colonIdx]).trimmingCharacters(in: .whitespaces)
        let rawTextPayload = String(rest[rest.index(after: colonIdx)...])
        let textPayload = unescapeSingleLineDisplayText(rawTextPayload)
        guard !textPayload.isEmpty else {
            throw DesktopControlError.invalidText1Syntax
        }

        let parsedHeader = try parseInkText1Header(header, pictureBounds: pictureBounds)
        let ink = SkydiveAppEvent.Ink(
            tool: .text1,
            gesture: .text,
            color: parsedHeader.color,
            size: parsedHeader.size,
            points: [parsedHeader.point],
            text: textPayload,
            id: parsedHeader.id,
            trackFace: parsedHeader.trackFace
        )
        return SkydiveAppEvent.Command(kind: .ink, rawLine: rawLine, ink: ink)
    }

    private static func parseInkBg(
        rest: String,
        rawLine: String,
        pictureBounds: PictureBounds?
    ) throws -> SkydiveAppEvent.Command {
        let tokens = rest.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else {
            throw DesktopControlError.invalidBgAction
        }
        let action = tokens[0].lowercased()
        let args = Array(tokens.dropFirst())

        switch action {
        case "on":
            guard args.count <= 1 else { throw DesktopControlError.invalidBgOn }
            var color: String? = nil
            if args.count == 1 {
                guard isValidColor(args[0]) else { throw DesktopControlError.unexpectedInkColor }
                color = args[0]
            }
            return SkydiveAppEvent.Command(
                kind: .ink,
                rawLine: rawLine,
                ink: SkydiveAppEvent.Ink(tool: .bg, gesture: .on, color: color)
            )
        case "off":
            guard args.isEmpty else { throw DesktopControlError.bgOffTakesNoArguments }
            return SkydiveAppEvent.Command(
                kind: .ink,
                rawLine: rawLine,
                ink: SkydiveAppEvent.Ink(tool: .bg, gesture: .off)
            )
        case "up":
            guard args.isEmpty else { throw DesktopControlError.bgUpTakesNoArguments }
            return SkydiveAppEvent.Command(
                kind: .ink,
                rawLine: rawLine,
                ink: SkydiveAppEvent.Ink(tool: .bg, gesture: .up)
            )
        case "move":
            var speed: Double? = nil
            var points: [SkydiveAppEvent.Point] = []
            for tok in args {
                if tok.hasPrefix("@") {
                    speed = try parseInkSpeed(tok)
                } else if let pt = parsePoint(tok) {
                    points.append(pt)
                } else {
                    throw DesktopControlError.invalidBgMove
                }
            }
            guard !points.isEmpty else { throw DesktopControlError.invalidBgMove }
            if let bounds = pictureBounds {
                for pt in points where pt.isAbsolute && !bounds.contains(x: pt.x, y: pt.y) {
                    throw DesktopControlError.absoluteCoordinatesOutOfPicture
                }
            }
            return SkydiveAppEvent.Command(
                kind: .ink,
                rawLine: rawLine,
                ink: SkydiveAppEvent.Ink(tool: .bg, gesture: .move, speed: speed, points: points)
            )
        case "down":
            var color: String? = nil
            var size: Double? = nil
            var speed: Double? = nil
            var points: [SkydiveAppEvent.Point] = []
            for tok in args {
                if tok.hasPrefix("@") {
                    speed = try parseInkSpeed(tok)
                } else if let pt = parsePoint(tok) {
                    points.append(pt)
                } else if let sz = parseFiniteDouble(tok), sz > 0.0 {
                    size = sz
                } else if isValidColor(tok) {
                    color = tok
                } else {
                    throw DesktopControlError.invalidBgAction
                }
            }
            return SkydiveAppEvent.Command(
                kind: .ink,
                rawLine: rawLine,
                ink: SkydiveAppEvent.Ink(tool: .bg, gesture: .down, color: color, size: size, speed: speed, points: points)
            )
        default:
            throw DesktopControlError.invalidBgAction
        }
    }

    private static func parseInkSelection(
        rest: String,
        rawLine: String,
        pictureBounds: PictureBounds?
    ) throws -> SkydiveAppEvent.Command {
        let tokens = rest.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else {
            throw DesktopControlError.supplyAtLeastOneDrawingPoint
        }
        let first = tokens[0].lowercased()
        switch first {
        case "copy", "cut":
            guard tokens.count == 1 else { throw DesktopControlError.invalidSelectionClipboard }
            let gesture: SkydiveAppEvent.Ink.Gesture = (first == "copy") ? .copy : .cut
            return SkydiveAppEvent.Command(
                kind: .ink,
                rawLine: rawLine,
                ink: SkydiveAppEvent.Ink(tool: .selection, gesture: gesture)
            )
        case "paste":
            guard tokens.count <= 2 else { throw DesktopControlError.invalidSelectionClipboard }
            var pts: [SkydiveAppEvent.Point] = []
            if tokens.count == 2 {
                guard let pt = parsePoint(tokens[1]) else { throw DesktopControlError.invalidSelectionClipboard }
                pts.append(pt)
            }
            return SkydiveAppEvent.Command(
                kind: .ink,
                rawLine: rawLine,
                ink: SkydiveAppEvent.Ink(tool: .selection, gesture: .paste, points: pts)
            )
        case "up":
            guard tokens.count <= 2 else { throw DesktopControlError.invalidUpSyntax }
            var pts: [SkydiveAppEvent.Point] = []
            if tokens.count == 2 {
                guard let pt = parsePoint(tokens[1]) else { throw DesktopControlError.invalidUpSyntax }
                pts.append(pt)
            }
            return SkydiveAppEvent.Command(
                kind: .ink,
                rawLine: rawLine,
                ink: SkydiveAppEvent.Ink(tool: .selection, gesture: .up, points: pts)
            )
        default:
            var gesture: SkydiveAppEvent.Ink.Gesture = .stroke
            var startIndex = 0
            if first == "down" {
                gesture = .down
                startIndex = 1
            } else if first == "move" {
                gesture = .move
                startIndex = 1
            }
            var pts: [SkydiveAppEvent.Point] = []
            for tok in tokens[startIndex...] {
                if tok.hasPrefix("@") || isValidColor(tok) || parseFiniteDouble(tok) != nil {
                    throw DesktopControlError.selectionRejectsAttributes
                }
                guard let pt = parsePoint(tok) else {
                    throw DesktopControlError.invalidSelectionClipboard
                }
                if let bounds = pictureBounds, pt.isAbsolute && !bounds.contains(x: pt.x, y: pt.y) {
                    throw DesktopControlError.absoluteCoordinatesOutOfPicture
                }
                pts.append(pt)
            }
            guard !pts.isEmpty else { throw DesktopControlError.supplyAtLeastOneDrawingPoint }
            if gesture != .move && !pts[0].isAbsolute {
                throw DesktopControlError.startWithAbsolutePoint
            }
            return SkydiveAppEvent.Command(
                kind: .ink,
                rawLine: rawLine,
                ink: SkydiveAppEvent.Ink(tool: .selection, gesture: gesture, points: pts)
            )
        }
    }

    private static func parseInkPenOrEraser(
        tool: SkydiveAppEvent.Ink.Tool,
        rest: String,
        rawLine: String,
        pictureBounds: PictureBounds?
    ) throws -> SkydiveAppEvent.Command {
        if rest.contains(":") {
            throw DesktopControlError.invalidText1Syntax
        }
        let tokens = rest.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else {
            throw DesktopControlError.supplyAtLeastOneDrawingPoint
        }

        var gesture: SkydiveAppEvent.Ink.Gesture = .stroke
        var startIndex = 0
        let firstLower = tokens[0].lowercased()
        switch firstLower {
        case "down":
            gesture = .down; startIndex = 1
        case "move":
            gesture = .move; startIndex = 1
        case "up":
            let argTokens = Array(tokens.dropFirst())
            if tool.isPen {
                // `ink pen up [COLOR] [SIZE] [@SPEED] [X,Y]` — attributes may appear in any
                // order, but only before the optional endpoint. Bare `up` and `up X,Y` stay valid.
                var color: String?
                var size: Double?
                var speed: Double?
                var point: SkydiveAppEvent.Point?
                for tok in argTokens {
                    if point != nil {
                        throw DesktopControlError.invalidUpSyntax
                    }
                    if tok.hasPrefix("@") {
                        guard speed == nil else { throw DesktopControlError.invalidUpSyntax }
                        speed = try parseInkSpeed(tok)
                    } else if let pt = parsePoint(tok) {
                        point = pt
                    } else if let sz = parseFiniteDouble(tok) {
                        guard size == nil, sz > 0.0 else { throw DesktopControlError.invalidUpSyntax }
                        size = sz
                    } else if isValidColor(tok) {
                        guard color == nil else { throw DesktopControlError.invalidUpSyntax }
                        color = tok
                    } else {
                        throw DesktopControlError.unexpectedInkColor
                    }
                }
                var pts: [SkydiveAppEvent.Point] = []
                if let point {
                    pts.append(point)
                }
                return SkydiveAppEvent.Command(
                    kind: .ink,
                    rawLine: rawLine,
                    ink: SkydiveAppEvent.Ink(
                        tool: tool,
                        gesture: .up,
                        color: color,
                        size: size,
                        speed: speed,
                        points: pts
                    )
                )
            }
            var pts: [SkydiveAppEvent.Point] = []
            if argTokens.count > 1 {
                for tok in argTokens where parsePoint(tok) == nil && !tok.hasPrefix("@") && parseFiniteDouble(tok) == nil {
                    if isValidColor(tok) {
                        throw DesktopControlError.unexpectedInkColor
                    }
                }
                throw DesktopControlError.invalidUpSyntax
            }
            if argTokens.count == 1 {
                if let pt = parsePoint(argTokens[0]) {
                    pts.append(pt)
                } else if isValidColor(argTokens[0]) {
                    throw DesktopControlError.unexpectedInkColor
                } else {
                    throw DesktopControlError.invalidUpSyntax
                }
            }
            return SkydiveAppEvent.Command(
                kind: .ink,
                rawLine: rawLine,
                ink: SkydiveAppEvent.Ink(tool: tool, gesture: .up, points: pts)
            )
        default:
            break
        }

        var color: String? = nil
        var size: Double? = nil
        var speed: Double? = nil
        var id: String? = nil
        var trackFace = false
        var points: [SkydiveAppEvent.Point] = []

        var tokIdx = startIndex
        while tokIdx < tokens.count {
            let tok = tokens[tokIdx]
            let lower = tok.lowercased()
            if tool.isPen && lower == "track=face" {
                trackFace = true
                tokIdx += 1
            } else if tool.isPen && lower == "id", tokIdx + 1 < tokens.count, isValidDrawingID(tokens[tokIdx + 1]) {
                id = tokens[tokIdx + 1].lowercased()
                tokIdx += 2
            } else if tok.hasPrefix("@") {
                speed = try parseInkSpeed(tok)
                tokIdx += 1
            } else if let pt = parsePoint(tok) {
                points.append(pt)
                tokIdx += 1
            } else if let sz = parseFiniteDouble(tok), sz > 0.0 {
                size = sz
                tokIdx += 1
            } else if isValidColor(tok) {
                if tool == .eraser {
                    throw DesktopControlError.unexpectedInkColor
                }
                color = tok
                tokIdx += 1
            } else {
                throw DesktopControlError.unexpectedInkColor
            }
        }

        guard !points.isEmpty else {
            throw DesktopControlError.supplyAtLeastOneDrawingPoint
        }
        if gesture != .move && !points[0].isAbsolute {
            throw DesktopControlError.startWithAbsolutePoint
        }
        if let bounds = pictureBounds {
            for pt in points where pt.isAbsolute && !bounds.contains(x: pt.x, y: pt.y) {
                throw DesktopControlError.absoluteCoordinatesOutOfPicture
            }
        }

        return SkydiveAppEvent.Command(
            kind: .ink,
            rawLine: rawLine,
            ink: SkydiveAppEvent.Ink(
                tool: tool,
                gesture: gesture,
                color: color,
                size: size,
                speed: speed,
                points: points,
                id: id,
                trackFace: trackFace
            )
        )
    }

    private static func parseInkSpeed(_ token: String) throws -> Double {
        let num = String(token.dropFirst())
        guard let v = parseFiniteDouble(num), v >= 1.0, v <= 10_000.0 else {
            throw DesktopControlError.invalidInkSpeed
        }
        return v
    }

    // MARK: - `appAction` JSON (`skydive_v1`) Parser

    /// Parses a structured `appAction` JSON dictionary or JSON data payload into a `SkydiveAppEvent.Command`.
    public static func parseAppActionJSON(
        _ data: Data,
        pictureBounds: PictureBounds? = nil
    ) throws -> SkydiveAppEvent.Command {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DesktopControlError.expectedSkydiveAppCommand
        }
        return try parseAppActionObject(obj, pictureBounds: pictureBounds)
    }

    public static func parseAppActionObject(
        _ obj: [String: Any],
        pictureBounds: PictureBounds? = nil
    ) throws -> SkydiveAppEvent.Command {
        guard let rawKind = (obj["command"] as? String) ?? (obj["kind"] as? String) ?? (obj["type"] as? String) else {
            throw DesktopControlError.expectedSkydiveAppCommand
        }
        let lowerKind = rawKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if retiredLegacyVerbs.contains(lowerKind) {
            throw DesktopControlError.unsupportedCommand(lowerKind)
        }
        let kind: SkydiveAppEvent.Command.Kind
        if lowerKind == "clear" {
            kind = .annotationsClear
        } else if let parsedKind = SkydiveAppEvent.Command.Kind(rawValue: lowerKind) {
            kind = parsedKind
        } else {
            throw DesktopControlError.unsupportedCommand(lowerKind)
        }

        func boolTrackFace() -> Bool {
            if let flag = obj["track_face"] as? Bool { return flag }
            if let flag = obj["trackFace"] as? Bool { return flag }
            if let trackStr = obj["track"] as? String,
               trackStr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "face" {
                return true
            }
            return false
        }

        func doubleVal(_ keys: String...) -> Double? {
            for k in keys {
                if let d = obj[k] as? Double, d.isFinite { return d }
                if let i = obj[k] as? Int { return Double(i) }
                if let n = obj[k] as? NSNumber { let d = n.doubleValue; if d.isFinite { return d } }
            }
            return nil
        }

        func intVal(_ keys: String...) -> Int? {
            for k in keys {
                if let i = obj[k] as? Int { return i }
                if let d = obj[k] as? Double, d.isFinite, d.rounded() == d { return Int(d) }
            }
            return nil
        }

        func pointFromDict(_ dict: [String: Any]) -> SkydiveAppEvent.Point? {
            guard let x = (dict["x"] as? Double) ?? (dict["x"] as? Int).map(Double.init),
                  let y = (dict["y"] as? Double) ?? (dict["y"] as? Int).map(Double.init),
                  x.isFinite, y.isFinite else { return nil }
            let rel = (dict["relative"] as? Bool) ?? false
            let relX = (dict["relativeX"] as? Bool) ?? (dict["relative_x"] as? Bool) ?? rel
            let relY = (dict["relativeY"] as? Bool) ?? (dict["relative_y"] as? Bool) ?? rel
            return SkydiveAppEvent.Point(x: x, y: y, relativeX: relX, relativeY: relY)
        }

        func extractPoint(_ key: String) -> SkydiveAppEvent.Point? {
            if let dict = obj[key] as? [String: Any] { return pointFromDict(dict) }
            if let str = obj[key] as? String { return parsePoint(str) }
            return nil
        }

        switch kind {
        case .move:
            let pt = extractPoint("point") ?? extractPoint("to") ?? pointFromDict(obj)
            guard let pt else { throw DesktopControlError.invalidMoveCoordinates }
            if pt.isAbsolute, let bounds = pictureBounds, !bounds.contains(x: pt.x, y: pt.y) {
                throw DesktopControlError.absoluteCoordinatesOutOfPicture
            }
            var speed: SkydiveAppEvent.MoveSpeed? = nil
            if let presetStr = obj["speed"] as? String {
                speed = try parseMoveSpeed(presetStr)
            } else if let spd = doubleVal("speed") {
                guard spd >= 1.0 else { throw DesktopControlError.invalidMoveSpeed }
                speed = .pointsPerSecond(spd)
            }
            return SkydiveAppEvent.Command(kind: .move, point: pt, moveSpeed: speed)

        case .click:
            let buttonStr = (obj["button"] as? String) ?? "left"
            guard let button = SkydiveAppEvent.MouseButton.parse(buttonStr) else {
                throw DesktopControlError.invalidMouseButton
            }
            if extractPoint("point") != nil || pointFromDict(obj) != nil {
                throw DesktopControlError.invalidCommandArgument("click does not take coordinates. Use move X,Y then click [left|right|middle].")
            }
            let count = intVal("count", "clickCount", "click_count") ?? 1
            return SkydiveAppEvent.Command(kind: .click, point: nil, button: button, clickCount: max(1, min(3, count)))

        case .scroll:
            guard let dy = intVal("dy", "deltaY", "vertical") else {
                throw DesktopControlError.invalidScrollArguments
            }
            let dx = intVal("dx", "deltaX", "horizontal") ?? 0
            return SkydiveAppEvent.Command(kind: .scroll, scrollDY: dy, scrollDX: dx)

        case .angle:
            guard let deg = doubleVal("angle", "degrees"), deg >= -360.0, deg <= 360.0 else {
                throw DesktopControlError.invalidMouseAngle
            }
            return SkydiveAppEvent.Command(kind: .angle, angleDegrees: deg)

        case .press:
            guard let key = (obj["key"] as? String) ?? (obj["character"] as? String), !key.isEmpty else {
                throw DesktopControlError.invalidCommandArgument("press requires 'key'.")
            }
            return SkydiveAppEvent.Command(kind: .press, keyToken: key)

        case .hold:
            let token = (obj["button"] as? String) ?? (obj["key"] as? String) ?? ""
            guard !token.isEmpty else {
                throw DesktopControlError.invalidCommandArgument("hold requires 'key' or 'button'.")
            }
            return SkydiveAppEvent.Command(
                kind: .hold,
                button: SkydiveAppEvent.MouseButton.parse(token),
                keyToken: token
            )

        case .release:
            return SkydiveAppEvent.Command(kind: .release)

        case .text:
            guard let text = obj["text"] as? String, !text.isEmpty else {
                throw DesktopControlError.invalidCommandArgument("text requires non-empty 'text'.")
            }
            if text.utf16.count > maxTextUTF16Length {
                throw DesktopControlError.oversizedTextCommand
            }
            return SkydiveAppEvent.Command(kind: .text, text: text)

        case .hotkey:
            let name = (obj["name"] as? String) ?? (obj["hotkey"] as? String) ?? ""
            guard let hk = SymbolicHotKey.parse(name) else {
                throw DesktopControlError.unsupportedHotkey
            }
            return SkydiveAppEvent.Command(kind: .hotkey, hotkeyName: hk.rawValue)

        case .sleep:
            let durationKeys = ["milliseconds", "ms", "duration"]
            let explicitDurationValue: Any? = durationKeys.compactMap { key -> Any? in
                guard let raw = obj[key], !(raw is NSNull) else { return nil }
                return raw
            }.first
            let ms: Double
            if let rawDuration = explicitDurationValue {
                if let nsNum = rawDuration as? NSNumber, CFGetTypeID(nsNum) == CFBooleanGetTypeID() {
                    throw DesktopControlError.invalidDuration
                }
                guard let parsed = doubleVal("milliseconds", "ms", "duration"), parsed >= 0.0 else {
                    throw DesktopControlError.invalidDuration
                }
                ms = parsed
            } else {
                ms = 0.0
            }
            let hardSleep: Bool
            if let rawHard = obj["hard"] {
                guard rawHard is Bool else {
                    throw DesktopControlError.invalidSleepSyntax
                }
                if let nsNum = rawHard as? NSNumber, CFGetTypeID(nsNum) != CFBooleanGetTypeID() {
                    throw DesktopControlError.invalidSleepSyntax
                }
                hardSleep = (rawHard as? Bool) ?? false
            } else {
                hardSleep = false
            }
            return SkydiveAppEvent.Command(kind: .sleep, durationMs: ms, hardSleep: hardSleep)

        case .confirm:
            guard let ms = doubleVal("milliseconds", "ms", "duration"), ms > 0.0 else {
                throw DesktopControlError.confirmRequiresPositiveDuration
            }
            guard let pt = extractPoint("point") ?? pointFromDict(obj), pt.isAbsolute else {
                throw DesktopControlError.confirmRequiresAbsoluteCoordinates
            }
            if let bounds = pictureBounds, !bounds.contains(x: pt.x, y: pt.y) {
                throw DesktopControlError.confirmRequiresAbsoluteCoordinates
            }
            return SkydiveAppEvent.Command(kind: .confirm, point: pt, durationMs: ms)

        case .confirmCancel:
            return SkydiveAppEvent.Command(kind: .confirmCancel)

        case .inspect:
            return SkydiveAppEvent.Command(kind: .inspect)

        case .stop:
            return SkydiveAppEvent.Command(kind: .stop)

        case .hangup:
            return SkydiveAppEvent.Command(kind: .hangup)

        case .box, .rect, .fill, .line, .platter:
            guard let x1 = doubleVal("x1"), let y1 = doubleVal("y1"),
                  let x2 = doubleVal("x2"), let y2 = doubleVal("y2") else {
                throw DesktopControlError.drawingSyntax(kind: kind.rawValue)
            }
            if kind == .line {
                guard x1 != x2 || y1 != y2 else { throw DesktopControlError.drawingSyntax(kind: "line") }
            } else {
                guard x2 > x1 && y2 > y1 else { throw DesktopControlError.drawingSyntax(kind: kind.rawValue) }
            }
            let id = obj["id"] as? String
            if let id, !isValidDrawingID(id) { throw DesktopControlError.drawingSyntax(kind: kind.rawValue) }
            let color = try validateOptionalColor(obj["color"] as? String, role: nil, kindName: kind.rawValue)
            let rawFill = (obj["fill"] as? String) ?? (obj["fillColor"] as? String) ?? (obj["fill_color"] as? String)
            let fill = try validateOptionalColor(rawFill, role: "fill", kindName: kind.rawValue)
            let stroke = try validateOptionalColor(obj["stroke"] as? String, role: "stroke", kindName: kind.rawValue)
            let tint = try validateOptionalColor(obj["tint"] as? String, role: "tint", kindName: kind.rawValue)
            return SkydiveAppEvent.Command(
                kind: kind,
                placement: SkydiveAppEvent.Placement(
                    id: id,
                    canvasID: obj["canvas"] as? String,
                    x1: x1,
                    y1: y1,
                    x2: x2,
                    y2: y2,
                    trackFace: boolTrackFace()
                ),
                style: SkydiveAppEvent.Style(
                    color: color,
                    fillColor: fill ?? (kind == .fill ? color : nil),
                    strokeColor: stroke,
                    tintColor: tint,
                    width: doubleVal("width"),
                    cornerRadius: doubleVal("radius")
                )
            )

        case .circle:
            let center = extractPoint("center")
            guard let cx = center?.x ?? doubleVal("cx", "x"),
                  let cy = center?.y ?? doubleVal("cy", "y"),
                  let r = doubleVal("radius", "r"), r > 0.0 else {
                throw DesktopControlError.drawingSyntax(kind: "circle")
            }
            let color = try validateOptionalColor(obj["color"] as? String, role: nil, kindName: "circle")
            let rawFill = (obj["fill"] as? String) ?? (obj["fillColor"] as? String) ?? (obj["fill_color"] as? String)
            let fill = try validateOptionalColor(rawFill, role: "fill", kindName: "circle")
            let stroke = try validateOptionalColor(obj["stroke"] as? String, role: "stroke", kindName: "circle")
            return SkydiveAppEvent.Command(
                kind: .circle,
                placement: SkydiveAppEvent.Placement(
                    id: obj["id"] as? String,
                    canvasID: obj["canvas"] as? String,
                    centerX: cx,
                    centerY: cy,
                    radius: r,
                    trackFace: boolTrackFace()
                ),
                style: SkydiveAppEvent.Style(color: color, fillColor: fill, strokeColor: stroke, width: doubleVal("width"))
            )

        case .arc:
            let center = extractPoint("center")
            guard let cx = center?.x ?? doubleVal("cx", "x"),
                  let cy = center?.y ?? doubleVal("cy", "y"),
                  let r = doubleVal("radius", "r"), r > 0.0,
                  let s = doubleVal("start", "startAngle", "start_angle"),
                  let e = doubleVal("end", "endAngle", "end_angle") else {
                throw DesktopControlError.drawingSyntax(kind: "arc")
            }
            let color = try validateOptionalColor(obj["color"] as? String, role: nil, kindName: "arc")
            let stroke = try validateOptionalColor(obj["stroke"] as? String, role: "stroke", kindName: "arc")
            return SkydiveAppEvent.Command(
                kind: .arc,
                placement: SkydiveAppEvent.Placement(
                    id: obj["id"] as? String,
                    canvasID: obj["canvas"] as? String,
                    centerX: cx,
                    centerY: cy,
                    radius: r,
                    startAngle: s,
                    endAngle: e,
                    trackFace: boolTrackFace()
                ),
                style: SkydiveAppEvent.Style(color: color, strokeColor: stroke, width: doubleVal("width"))
            )

        case .polyline:
            guard let rawPts = obj["points"] as? [[String: Any]] else {
                throw DesktopControlError.drawingSyntax(kind: "polyline")
            }
            let pts = rawPts.compactMap(pointFromDict)
            guard pts.count >= 2 else { throw DesktopControlError.drawingSyntax(kind: "polyline") }
            if let bounds = pictureBounds {
                for pt in pts where !bounds.contains(x: pt.x, y: pt.y) {
                    throw DesktopControlError.drawingSyntax(kind: "polyline")
                }
            }
            let color = try validateOptionalColor(obj["color"] as? String, role: nil, kindName: "polyline")
            let rawFill = (obj["fill"] as? String) ?? (obj["fillColor"] as? String) ?? (obj["fill_color"] as? String)
            let fill = try validateOptionalColor(rawFill, role: "fill", kindName: "polyline")
            let stroke = try validateOptionalColor(obj["stroke"] as? String, role: "stroke", kindName: "polyline")
            if fill != nil {
                guard hasNonZeroPolygonArea(pts) else {
                    throw DesktopControlError.invalidCommandArgument(
                        "Filled polyline requires at least 3 non-collinear points. \(DesktopControlError.drawingUsageHint(for: "polyline"))"
                    )
                }
            }
            return SkydiveAppEvent.Command(
                kind: .polyline,
                points: pts,
                placement: SkydiveAppEvent.Placement(
                    id: obj["id"] as? String,
                    canvasID: obj["canvas"] as? String,
                    trackFace: boolTrackFace()
                ),
                style: SkydiveAppEvent.Style(
                    color: color,
                    fillColor: fill,
                    strokeColor: stroke,
                    width: doubleVal("width")
                )
            )

        case .label:
            guard let pt = extractPoint("origin") ?? extractPoint("point") ?? pointFromDict(obj),
                  let text = obj["text"] as? String, !text.isEmpty else {
                throw DesktopControlError.drawingSyntax(kind: "label")
            }
            let fontName = obj["font"] as? String
            if let fontName, !isValidFontName(fontName) { throw DesktopControlError.invalidFontName }
            let color = try validateOptionalColor(obj["color"] as? String, role: nil, kindName: "label")
            return SkydiveAppEvent.Command(
                kind: .label,
                point: pt,
                placement: SkydiveAppEvent.Placement(
                    id: obj["id"] as? String,
                    canvasID: obj["canvas"] as? String,
                    trackFace: boolTrackFace()
                ),
                style: SkydiveAppEvent.Style(
                    color: color,
                    textStyle: LabelFontStyle.parse((obj["text_style"] as? String) ?? (obj["style"] as? String)),
                    fontSize: doubleVal("size"),
                    fontName: fontName,
                    emphasized: (obj["emphasized"] as? Bool) ?? false
                ),
                text: text
            )

        case .annotationsClear:
            let clearSyntaxError = DesktopControlError.invalidCommandArgument("Use clear or clear id NAME [canvas CID].")

            let normalizedID: String?
            if let rawVal = obj["id"] {
                guard let str = rawVal as? String else {
                    throw clearSyntaxError
                }
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, isValidDrawingID(trimmed) else {
                    throw clearSyntaxError
                }
                normalizedID = trimmed.lowercased()
            } else {
                normalizedID = nil
            }

            var normalizedCanvas: String? = nil
            for key in ["canvas", "canvas_id", "canvasID"] {
                if let rawVal = obj[key] {
                    guard let str = rawVal as? String else {
                        throw clearSyntaxError
                    }
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, isValidDrawingID(trimmed) else {
                        throw clearSyntaxError
                    }
                    let lower = trimmed.lowercased()
                    if let existing = normalizedCanvas, existing != lower {
                        throw clearSyntaxError
                    }
                    normalizedCanvas = lower
                }
            }

            if normalizedID != nil || normalizedCanvas != nil {
                return SkydiveAppEvent.Command(
                    kind: .annotationsClear,
                    placement: SkydiveAppEvent.Placement(id: normalizedID, canvasID: normalizedCanvas)
                )
            }
            return SkydiveAppEvent.Command(kind: .annotationsClear)

        case .canvas:
            let opStr = (obj["operation"] as? String) ?? (obj["action"] as? String) ?? "open"
            let op = SkydiveAppEvent.CanvasOperation(rawValue: opStr.lowercased()) ?? .open
            var rawCanvasID: String? = nil
            for key in ["id", "canvas", "canvas_id", "canvasID"] {
                if let rawVal = obj[key] {
                    guard let str = rawVal as? String else {
                        throw DesktopControlError.invalidCommandArgument("Invalid canvas ID.")
                    }
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, isValidDrawingID(trimmed) else {
                        throw DesktopControlError.invalidCommandArgument("Invalid canvas ID.")
                    }
                    let lower = trimmed.lowercased()
                    if let existing = rawCanvasID, existing != lower {
                        throw DesktopControlError.invalidCommandArgument("Conflicting canvas IDs.")
                    }
                    rawCanvasID = lower
                }
            }
            let originPt = extractPoint("origin") ?? extractPoint("point")
            if let originPt, !originPt.isAbsolute {
                throw DesktopControlError.absoluteCoordinatesOutOfPicture
            }
            var x1 = doubleVal("x1", "x") ?? originPt?.x
            var y1 = doubleVal("y1", "y") ?? originPt?.y
            var x2 = doubleVal("x2")
            var y2 = doubleVal("y2")
            let widthVal = doubleVal("width", "w")
            let heightVal = doubleVal("height", "h")
            if op == .resize, x1 == nil, y1 == nil, x2 == nil, y2 == nil,
               let w = widthVal, let h = heightVal {
                x1 = w
                y1 = h
            } else if (op == .open || op == .move),
                      let cx1 = x1, let cy1 = y1, x2 == nil, y2 == nil,
                      let w = widthVal, let h = heightVal {
                guard w > 0, h > 0 else {
                    throw DesktopControlError.absoluteCoordinatesOutOfPicture
                }
                x2 = cx1 + w
                y2 = cy1 + h
            }

            let hasAnyCoord = x1 != nil || y1 != nil || x2 != nil || y2 != nil
            if hasAnyCoord {
                if let cx1 = x1, let cy1 = y1, let cx2 = x2, let cy2 = y2 {
                    guard cx1.isFinite, cy1.isFinite, cx2.isFinite, cy2.isFinite,
                          cx1 >= 0, cy1 >= 0, cx2 >= 0, cy2 >= 0,
                          cx1 <= 1_000_000, cy1 <= 1_000_000, cx2 <= 1_000_000, cy2 <= 1_000_000 else {
                        throw DesktopControlError.absoluteCoordinatesOutOfPicture
                    }
                    if let bounds = pictureBounds {
                        guard bounds.contains(x: cx1, y: cy1), bounds.contains(x: cx2, y: cy2) else {
                            throw DesktopControlError.absoluteCoordinatesOutOfPicture
                        }
                    }
                } else if let cx1 = x1, let cy1 = y1, x2 == nil, y2 == nil,
                          (op == .move || op == .open || op == .resize) {
                    if op == .resize {
                        guard cx1.isFinite, cy1.isFinite,
                              cx1 > 0, cy1 > 0,
                              cx1 <= 1_000_000, cy1 <= 1_000_000 else {
                            throw DesktopControlError.absoluteCoordinatesOutOfPicture
                        }
                        if let bounds = pictureBounds {
                            guard cx1 <= bounds.width, cy1 <= bounds.height else {
                                throw DesktopControlError.absoluteCoordinatesOutOfPicture
                            }
                        }
                    } else {
                        guard cx1.isFinite, cy1.isFinite,
                              cx1 >= 0, cy1 >= 0,
                              cx1 <= 1_000_000, cy1 <= 1_000_000 else {
                            throw DesktopControlError.absoluteCoordinatesOutOfPicture
                        }
                        if let bounds = pictureBounds {
                            guard bounds.contains(x: cx1, y: cy1) else {
                                throw DesktopControlError.absoluteCoordinatesOutOfPicture
                            }
                        }
                    }
                } else {
                    throw DesktopControlError.absoluteCoordinatesOutOfPicture
                }
            } else if op == .move || op == .resize {
                throw DesktopControlError.invalidCommandArgument(
                    "Use canvas \(op.rawValue) with x,y or x1,y1,x2,y2 coordinates."
                )
            }
            return SkydiveAppEvent.Command(
                kind: .canvas,
                placement: SkydiveAppEvent.Placement(
                    canvasID: rawCanvasID,
                    title: obj["title"] as? String,
                    x1: x1,
                    y1: y1,
                    x2: x2,
                    y2: y2
                ),
                canvasOperation: op
            )

        case .canvasList:
            return SkydiveAppEvent.Command(kind: .canvasList)

        case .ink:
            guard let toolStr = obj["tool"] as? String,
                  let tool = SkydiveAppEvent.Ink.Tool(rawValue: toolStr.lowercased()) else {
                throw DesktopControlError.unknownInkTool
            }
            let gestureStr = (obj["gesture"] as? String) ?? (obj["phase"] as? String) ?? "stroke"
            let gesture = SkydiveAppEvent.Ink.Gesture(rawValue: gestureStr.lowercased()) ?? .stroke
            let pts = ((obj["points"] as? [[String: Any]]) ?? []).compactMap(pointFromDict)
            let rawID = (obj["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let rawID, !rawID.isEmpty, !isValidDrawingID(rawID) {
                throw DesktopControlError.invalidText1Syntax
            }
            let ink = SkydiveAppEvent.Ink(
                tool: tool,
                gesture: gesture,
                color: obj["color"] as? String,
                size: doubleVal("size"),
                speed: doubleVal("speed"),
                points: pts,
                text: obj["text"] as? String,
                instant: (obj["instant"] as? Bool) ?? false,
                id: rawID,
                trackFace: boolTrackFace()
            )
            return SkydiveAppEvent.Command(kind: .ink, ink: ink)

        case .taskActivate, .taskDismiss, .taskFinish:
            let tid = (obj["task_id"] as? String) ?? (obj["id"] as? String)
            if kind != .taskFinish {
                guard let tid, isValidTaskID(tid) else { throw DesktopControlError.invalidTaskID }
            } else if let tid, !isValidTaskID(tid) {
                throw DesktopControlError.invalidTaskID
            }
            return SkydiveAppEvent.Command(kind: kind, taskID: tid)
        }
    }

    // MARK: - Incremental Partial-Line Classification (`ink text1` & Prose Streaming)

    /// Validated partial `ink text1` (or direct `text1`) preview available as soon as the header
    /// colon `:` arrives, allowing the pill entrance animation and text glyphs to stream before `\n`.
    public struct PartialInkText1Preview: Equatable, Sendable {
        public let color: String?
        public let size: Double?
        public let point: SkydiveAppEvent.Point
        public let text: String
        public let id: String?
        public let trackFace: Bool

        public init(
            color: String?,
            size: Double?,
            point: SkydiveAppEvent.Point,
            text: String,
            id: String? = nil,
            trackFace: Bool = false
        ) {
            self.color = color
            self.size = size
            self.point = point
            self.text = text
            let trimmedID = id?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            self.id = (trimmedID?.isEmpty == false) ? trimmedID : nil
            self.trackFace = trackFace
        }
    }

    public enum PartialLinePreview: Equatable, Sendable {
        case none
        case inkText1(PartialInkText1Preview)
        case prose(String)
    }

    /// All canonical 31-command verbs, `clear` alias, and 11 direct ink tool verbs (lowercase).
    public static let canonicalCommandFirstTokens: Set<String> = [
        "move", "click", "scroll", "angle", "press", "hold", "release", "text", "hotkey", "sleep",
        "confirm", "confirm.cancel", "inspect", "stop", "hangup",
        "box", "rect", "fill", "line", "circle", "arc", "polyline", "platter", "label",
        "clear", "annotations.clear",
        "canvas", "canvas.list",
        "ink",
        "pen", "pen2", "pen3", "pen4", "pen5", "pen6", "pen7", "bg", "eraser", "selection", "text1",
        "task.activate", "task.dismiss", "task.finish"
    ]

    /// All tokens that must never stream as plain prose (canonical commands + direct ink + retired legacy verbs).
    public static let allNonProseFirstTokens: Set<String> =
        canonicalCommandFirstTokens.union(retiredLegacyVerbs)

    /// Parses a partial line for a valid `ink text1 [COLOR] [SIZE] X,Y:[TEXT]` or
    /// `text1 [COLOR] [SIZE] X,Y:[TEXT]` header through `:`.
    /// Returns `nil` for malformed headers, out-of-bounds/relative points, missing colon, or ANY non-`text1` command.
    public static func parsePartialInkText1(
        _ rawPartialLine: String,
        pictureBounds: PictureBounds? = nil
    ) -> PartialInkText1Preview? {
        guard !rawPartialLine.contains("\n"), !rawPartialLine.contains("\r") else { return nil }
        let leadingTrimmed = dropLeadingWhitespace(rawPartialLine)
        guard !leadingTrimmed.isEmpty else { return nil }

        let (head, rest) = splitFirstTokenPreservingTrailing(leadingTrimmed)
        let lowerHead = head.lowercased()

        let text1Rest: String
        if lowerHead == "ink" {
            let (toolTok, afterTool) = splitFirstTokenPreservingTrailing(rest)
            guard toolTok.lowercased() == "text1" else { return nil }
            text1Rest = afterTool
        } else if lowerHead == "text1" {
            text1Rest = rest
        } else {
            return nil
        }

        guard let colonIdx = text1Rest.firstIndex(of: ":") else { return nil }
        let header = String(text1Rest[..<colonIdx]).trimmingCharacters(in: .whitespaces)
        let rawTextPayload = String(text1Rest[text1Rest.index(after: colonIdx)...])
        let textPayload = unescapeSingleLineDisplayText(rawTextPayload, holdBackTrailingBackslash: true)

        guard let parsed = try? parseInkText1Header(header, pictureBounds: pictureBounds) else {
            return nil
        }
        return PartialInkText1Preview(
            color: parsed.color,
            size: parsed.size,
            point: parsed.point,
            text: textPayload,
            id: parsed.id,
            trackFace: parsed.trackFace
        )
    }

    /// Classifies an incomplete (pre-newline) SSE line for safe visual streaming:
    /// - `.inkText1(...)`: ONLY when a complete validated `ink text1` / `text1` header through `:` is present.
    /// - `.prose(...)`: ONLY when definitively plain narration prose (starts with CJK, or first whitespace-delimited
    ///   ASCII token is verified not to be any command verb, compact prefix, dotted namespace, fence, JSON, or `***`),
    ///   with conservative holdback on any trailing lowercase inline command suffix or unclosed-quote segment.
    /// - `.none`: ambiguous ASCII prefixes, any non-`text1` command, patch blocks, code fences, or empty buffers.
    public static func classifyPartialLine(
        _ rawPartialLine: String,
        pictureBounds: PictureBounds? = nil,
        insidePatch: Bool = false,
        insideCodeFence: Bool = false
    ) -> PartialLinePreview {
        guard !insidePatch, !insideCodeFence else { return .none }
        guard !rawPartialLine.contains("\n"), !rawPartialLine.contains("\r") else { return .none }

        let leadingTrimmed = dropLeadingWhitespace(rawPartialLine)
        let trimmed = rawPartialLine.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return .none }

        if let inkPreview = parsePartialInkText1(leadingTrimmed, pictureBounds: pictureBounds) {
            return .inkText1(inkPreview)
        }

        guard let firstChar = trimmed.first else { return .none }

        // Reject lines that could become `*** Begin Patch`, code fences, inline-backtick commands,
        // single-line JSON `appAction`, or bullet/numbered decorated command lines.
        if firstChar == "*" || firstChar == "`" || firstChar == "{" || firstChar == "-" || firstChar == "•" {
            return .none
        }
        if firstChar.isASCII && firstChar.isNumber {
            return .none
        }

        let isDefinitiveProseStart: Bool
        if isCJKOrFullwidthCharacter(firstChar) {
            isDefinitiveProseStart = true
        } else {
            // Buffer incomplete first ASCII token (e.g. "sl", "ink", "mo", "Opening", "foo") until
            // whitespace disambiguates it from command verbs, compact forms, and dotted namespaces.
            guard trimmed.contains(where: { $0.isWhitespace }) else {
                return .none
            }
            let (head, _) = splitFirstToken(trimmed)
            let lowerHead = head.lowercased()
            if allNonProseFirstTokens.contains(lowerHead) {
                return .none
            }
            if isCompactCommandPrefixToken(lowerHead) {
                return .none
            }
            if looksLikeDottedCommandNamespace(lowerHead) {
                return .none
            }
            if lowerHead.hasPrefix("***") || lowerHead.hasPrefix("```") {
                return .none
            }
            isDefinitiveProseStart = true
        }

        guard isDefinitiveProseStart else { return .none }

        let safeProse = stripTrailingAmbiguousInlineCommand(
            trimmed,
            pictureBounds: pictureBounds
        )
        guard !safeProse.isEmpty else { return .none }
        return .prose(safeProse)
    }

    private static func isCompactCommandPrefixToken(_ lowerToken: String) -> Bool {
        if lowerToken.hasPrefix("move"), lowerToken.count > 4 {
            let next = lowerToken[lowerToken.index(lowerToken.startIndex, offsetBy: 4)]
            if next.isNumber || next == "+" || next == "-" { return true }
        }
        if lowerToken.hasPrefix("scroll"), lowerToken.count > 6 {
            let next = lowerToken[lowerToken.index(lowerToken.startIndex, offsetBy: 6)]
            if next.isNumber || next == "+" || next == "-" { return true }
        }
        if lowerToken.hasPrefix("sleep"), lowerToken.count > 5 {
            let next = lowerToken[lowerToken.index(lowerToken.startIndex, offsetBy: 5)]
            if next.isNumber || next == "+" || next == "-" || next == "." { return true }
        }
        return false
    }

    private static func looksLikeDottedCommandNamespace(_ lowerToken: String) -> Bool {
        lowerToken.contains(".")
            && lowerToken.first?.isLetter == true
            && lowerToken.last?.isLetter == true
            && lowerToken.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" })
    }

    /// Holds back any trailing lowercase ASCII command prefix or unclosed-quote segment concatenated
    /// after sentence punctuation or CJK whitespace (e.g. `"我先打开应用。hot"` or
    /// `"我先打开应用。canvas open title \"Note. move 100,200"` -> `"我先打开应用。"`) so inline commands
    /// never flash inside the bottom narration pill before `\n` splits them.
    private static func stripTrailingAmbiguousInlineCommand(
        _ trimmed: String,
        pictureBounds: PictureBounds?
    ) -> String {
        _ = pictureBounds
        var inDoubleQuote = false
        var unclosedQuoteStart: String.Index? = nil
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex {
            let ch = trimmed[idx]
            let nextIdx = trimmed.index(after: idx)

            if ch == "\"" {
                inDoubleQuote.toggle()
                unclosedQuoteStart = inDoubleQuote ? idx : nil
                idx = nextIdx
                continue
            }

            if !inDoubleQuote {
                let prefixEnd: String.Index?
                if cjkSentenceEndingPunctuation.contains(ch)
                    || cjkClausePunctuation.contains(ch)
                    || asciiSentenceTerminatorPunctuation.contains(ch)
                    || asciiClausePunctuation.contains(ch) {
                    prefixEnd = nextIdx
                } else if ch.isWhitespace,
                          idx > trimmed.startIndex,
                          isCJKOrFullwidthCharacter(trimmed[trimmed.index(before: idx)]) {
                    prefixEnd = idx
                } else {
                    prefixEnd = nil
                }

                if let prefixEnd {
                    var suffixStart = prefixEnd
                    while suffixStart < trimmed.endIndex && trimmed[suffixStart].isWhitespace {
                        suffixStart = trimmed.index(after: suffixStart)
                    }
                    if suffixStart < trimmed.endIndex {
                        let suffix = String(trimmed[suffixStart...])
                        if looksLikeTrailingInlineCommandPrefix(suffix) {
                            return String(trimmed[..<prefixEnd]).trimmingCharacters(in: .whitespaces)
                        }
                    }
                }
            }
            idx = nextIdx
        }

        // If the trailing segment has an unclosed quote (`"` count is odd), hold/buffer from the
        // opening quote so partial quoted command payloads never leak into narration preview.
        if inDoubleQuote, let quoteStart = unclosedQuoteStart {
            return String(trimmed[..<quoteStart]).trimmingCharacters(in: .whitespaces)
        }
        return trimmed
    }

    private static func looksLikeTrailingInlineCommandPrefix(_ suffix: String) -> Bool {
        let (head, rest) = splitFirstToken(suffix)
        guard let firstScalar = head.unicodeScalars.first,
              firstScalar.isASCII,
              firstScalar.value >= 97 && firstScalar.value <= 122 else {
            return false
        }
        guard !head.unicodeScalars.contains(where: { $0.isASCII && $0.value >= 65 && $0.value <= 90 }) else {
            return false
        }
        if isCompactCommandPrefixToken(head) {
            return true
        }
        if rest.isEmpty {
            return canonicalCommandFirstTokens.contains(where: { $0.hasPrefix(head) })
        }
        return canonicalCommandFirstTokens.contains(head)
    }

    private static func dropLeadingWhitespace(_ str: String) -> String {
        var idx = str.startIndex
        while idx < str.endIndex, str[idx].isWhitespace {
            idx = str.index(after: idx)
        }
        return String(str[idx...])
    }

    private static func splitFirstTokenPreservingTrailing(_ str: String) -> (String, String) {
        if let idx = str.firstIndex(where: { $0.isWhitespace }) {
            let head = String(str[..<idx])
            let rest = dropLeadingWhitespace(String(str[idx...]))
            return (head, rest)
        }
        return (str, "")
    }

    // MARK: - Streaming Reply Parser (`ReplyStreamParser`)

    public enum StreamItem: Equatable, Sendable {
        case command(SkydiveAppEvent.Command)
        case proseLine(String)
        case patchBlock(String)
        case error(line: String, error: DesktopControlError)
    }

    /// Incremental streaming parser for `reply` format responses supporting:
    /// - Line-by-line 31-command dispatch as tokens arrive
    /// - Natural language prose lines (replacing legacy `say`)
    /// - Explicit delimited multiline text blocks (`text <<END_TEXT` ... `END_TEXT`)
    /// - Minimal 1-line lookahead after single-line `text` to reject leaked multiline Markdown bodies
    /// - Multi-line `*** Begin Patch` ... `*** End Patch` VFS edit blocks
    /// - Code fence stripping (``` blocks) outside multiline text blocks
    public struct ReplyStreamParser: Sendable {
        public var pictureBounds: PictureBounds?
        private var lineBuffer: String = ""
        private var insidePatch: Bool = false
        private var patchLines: [String] = []
        private var insideCodeFence: Bool = false

        private var insideMultilineText: Bool = false
        private var multilineTextOpenerLine: String = ""
        private var multilineTextLines: [String] = []
        private var multilineTextUTF16Count: Int = 0

        private struct PendingSingleLineText: Sendable {
            let rawLine: String
            let command: SkydiveAppEvent.Command
            var sawBlankLine: Bool = false
            var bufferedNarration: String? = nil
        }
        private var pendingSingleLineText: PendingSingleLineText? = nil

        /// Error-locked state entered when a `text` parse failure, malformed/unclosed/oversized
        /// `text <<END_TEXT` block, or single-line `text` multiline spill occurs. While `true`,
        /// all remaining lines in the response are dropped to prevent prose leakage and trailing
        /// mutating/commit commands (e.g. `press cmd+s`) from executing.
        public private(set) var rejectRemainingResponse: Bool = false

        private var hasEmittedCommand: Bool = false
        private var lastEmittedCommandKind: SkydiveAppEvent.Command.Kind? = nil

        private var isAfterTerminalControlCommand: Bool {
            lastEmittedCommandKind == .stop || lastEmittedCommandKind == .hangup
        }

        /// Post-command stray EOS/gibberish lines suppressed from user-facing narration (full raw wire remains in telemetry).
        public private(set) var suppressedPostCommandLines: [String] = []

        public init(pictureBounds: PictureBounds? = nil) {
            self.pictureBounds = pictureBounds
        }

        /// Exposes the current unfinalized partial line buffer (pre-newline).
        public var partialLine: String { lineBuffer }

        /// Classifies the current incomplete line buffer for safe visual streaming (`ink text1` or prose).
        public func currentPartialPreview() -> PartialLinePreview {
            guard !rejectRemainingResponse,
                  !insideMultilineText,
                  pendingSingleLineText == nil else {
                return .none
            }
            let classified = DesktopCommandSyntax.classifyPartialLine(
                lineBuffer,
                pictureBounds: pictureBounds,
                insidePatch: insidePatch,
                insideCodeFence: insideCodeFence
            )
            guard case .prose(let partialProse) = classified else {
                return classified
            }
            if isAfterTerminalControlCommand {
                return .none
            }
            if hasEmittedCommand {
                // Hold back pre-newline prose preview after `sleep` or when a fragment looks like
                // a stray post-command EOS token so gibberish never flashes in NarrationCapsule.
                if lastEmittedCommandKind == .sleep {
                    return .none
                }
                if DesktopCommandSyntax.isLikelyStrayPostCommandGibberish(partialProse, afterSleep: false) {
                    return .none
                }
            }
            return classified
        }

        public mutating func feed(_ delta: String) -> [StreamItem] {
            guard !delta.isEmpty else { return [] }
            if rejectRemainingResponse {
                lineBuffer = ""
                return []
            }
            lineBuffer.append(delta)
            var emitted: [StreamItem] = []

            // Scan `unicodeScalars` rather than `Character` because Swift treats `\r\n` as a
            // single grapheme cluster that never matches `firstIndex(of: "\n")`.
            while let newlineScalarIdx = lineBuffer.unicodeScalars.firstIndex(of: "\n") {
                var line = String(lineBuffer.unicodeScalars[..<newlineScalarIdx])
                if line.unicodeScalars.last == "\r" {
                    line.unicodeScalars.removeLast()
                }
                let nextScalarIdx = lineBuffer.unicodeScalars.index(after: newlineScalarIdx)
                lineBuffer = String(lineBuffer.unicodeScalars[nextScalarIdx...])
                emitted.append(contentsOf: processCompletedLine(line))
                if rejectRemainingResponse {
                    lineBuffer = ""
                    break
                }
            }
            return emitted
        }

        public mutating func finish() -> [StreamItem] {
            if rejectRemainingResponse {
                lineBuffer = ""
                pendingSingleLineText = nil
                resetMultilineTextState()
                return []
            }
            var emitted: [StreamItem] = []
            if !lineBuffer.isEmpty {
                var tail = lineBuffer
                if tail.unicodeScalars.last == "\r" {
                    tail.unicodeScalars.removeLast()
                }
                lineBuffer = ""
                emitted.append(contentsOf: processCompletedLine(tail))
            }
            if rejectRemainingResponse {
                pendingSingleLineText = nil
                resetMultilineTextState()
                return emitted
            }
            if insideMultilineText {
                let opener = multilineTextOpenerLine
                resetMultilineTextState()
                rejectRemainingResponse = true
                emitted.append(
                    .error(
                        line: opener,
                        error: .invalidCommandArgument(
                            "Unterminated text <<END_TEXT block. Close multiline text with a standalone END_TEXT line."
                        )
                    )
                )
                return emitted
            }
            if pendingSingleLineText != nil {
                emitted.append(contentsOf: flushPendingSingleLineText())
            }
            if insidePatch {
                // Unterminated patch block
                let raw = patchLines.joined(separator: "\n")
                patchLines = []
                insidePatch = false
                emitted.append(.patchBlock(raw))
            }
            hasEmittedCommand = false
            lastEmittedCommandKind = nil
            return emitted
        }

        /// Discards any unfinalized partial line or unterminated patch/multiline-text block when a
        /// response ends with `response.incomplete` so truncated half-line commands (e.g. `click right`
        /// cut off as `click`) are never flushed and executed. Returns the trimmed discarded fragment if non-empty.
        @discardableResult
        public mutating func discardIncompleteTrailingBuffer() -> String? {
            let discardedLine = lineBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            let discardedPatch = insidePatch
                ? patchLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            let discardedMultilineText = insideMultilineText
                ? ([multilineTextOpenerLine] + multilineTextLines)
                    .joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            let discardedPendingText = pendingSingleLineText?.rawLine.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            lineBuffer = ""
            insidePatch = false
            patchLines = []
            insideCodeFence = false
            resetMultilineTextState()
            pendingSingleLineText = nil
            rejectRemainingResponse = false
            hasEmittedCommand = false
            lastEmittedCommandKind = nil

            let parts = [discardedPatch, discardedMultilineText, discardedPendingText, discardedLine]
                .filter { !$0.isEmpty }
            return parts.isEmpty ? nil : parts.joined(separator: "\n")
        }

        private mutating func recordEmittedCommand(_ kind: SkydiveAppEvent.Command.Kind) {
            hasEmittedCommand = true
            lastEmittedCommandKind = kind
        }

        private mutating func shouldSuppressPostCommandProse(_ text: String) -> Bool {
            guard hasEmittedCommand else { return false }
            let afterSleep = (lastEmittedCommandKind == .sleep)
            let reason: String
            if isAfterTerminalControlCommand {
                reason = "after_terminal_command"
            } else if DesktopCommandSyntax.isLikelyStrayPostCommandGibberish(text, afterSleep: afterSleep) {
                reason = afterSleep ? "stray_after_sleep" : "stray_after_command"
            } else {
                return false
            }
            suppressedPostCommandLines.append(text)
            let lastCmd = lastEmittedCommandKind?.rawValue ?? "none"
            let charCount = text.trimmingCharacters(in: .whitespacesAndNewlines).count
            DesktopCommandSyntax.parserLogger.debug(
                "Suppressed post-command narration (reason=\(reason, privacy: .public), last_cmd=\(lastCmd, privacy: .public), chars=\(charCount, privacy: .public))"
            )
            return true
        }

        private mutating func resetMultilineTextState() {
            insideMultilineText = false
            multilineTextOpenerLine = ""
            multilineTextLines = []
            multilineTextUTF16Count = 0
        }

        private mutating func flushPendingSingleLineText() -> [StreamItem] {
            guard let pending = pendingSingleLineText else { return [] }
            pendingSingleLineText = nil
            recordEmittedCommand(pending.command.kind)
            var out: [StreamItem] = [.command(pending.command)]
            if let narration = pending.bufferedNarration {
                out.append(.proseLine(narration))
            }
            return out
        }

        private mutating func lockResponse(line: String, error: DesktopControlError) -> [StreamItem] {
            pendingSingleLineText = nil
            resetMultilineTextState()
            rejectRemainingResponse = true
            return [.error(line: line, error: error)]
        }

        private enum MultilineTextOpenerOutcome {
            case valid
            case malformed(String)
        }

        private static func classifyMultilineTextOpener(_ trimmed: String) -> MultilineTextOpenerOutcome? {
            let (head, rest) = splitFirstToken(trimmed)
            let lowerHead = head.lowercased()
            if lowerHead.hasPrefix("text<<") {
                return .malformed(
                    "Use exact text <<END_TEXT on its own line, followed by literal lines and a standalone END_TEXT terminator."
                )
            }
            guard lowerHead == "text" else { return nil }
            let trimmedRest = rest.trimmingCharacters(in: .whitespaces)
            if trimmedRest == DesktopCommandSyntax.multilineTextStartToken {
                return .valid
            }
            if trimmedRest.hasPrefix("<<") {
                return .malformed(
                    "Use exact text <<END_TEXT on its own line, followed by literal lines and a standalone END_TEXT terminator."
                )
            }
            return nil
        }

        /// Column-0 exact `END_TEXT` match (allowing optional trailing spaces/tabs, never leading indentation).
        private static func isStandaloneMultilineTextTerminator(_ rawLine: String) -> Bool {
            var end = rawLine.endIndex
            while end > rawLine.startIndex {
                let prev = rawLine.index(before: end)
                let ch = rawLine[prev]
                if ch == " " || ch == "\t" {
                    end = prev
                } else {
                    break
                }
            }
            return rawLine[..<end] == DesktopCommandSyntax.multilineTextEndToken
        }

        private static func isTextCommandLine(_ trimmed: String) -> Bool {
            let (head, _) = splitFirstToken(trimmed)
            return head.lowercased() == "text"
        }

        private static func isJSONTextCommandObject(_ obj: [String: Any]) -> Bool {
            let rawKind = (obj["command"] as? String) ?? (obj["kind"] as? String) ?? (obj["type"] as? String)
            return rawKind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "text"
        }

        private static func looksLikeAttemptedJSONTextCommand(_ trimmed: String) -> Bool {
            guard trimmed.hasPrefix("{") else { return false }
            let compact = trimmed.filter { $0 != " " && $0 != "\t" }.lowercased()
            return compact.contains("\"command\":")
                || compact.contains("\"kind\":\"text")
                || compact.contains("\"type\":\"text")
        }

        private static func payloadLooksLikeDocumentStart(_ payload: String) -> Bool {
            let trimmed = payload.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return false }
            if trimmed.hasPrefix("#")
                || trimmed.hasPrefix("> ")
                || trimmed.hasPrefix("- ")
                || trimmed.hasPrefix("* ")
                || trimmed.hasPrefix("|")
                || trimmed.hasPrefix("```") {
                return true
            }
            return trimmed.hasSuffix(":") || trimmed.hasSuffix("：") || trimmed.hasSuffix(",")
        }

        /// Allows at most one brief standalone status-narration sentence directly after a plain
        /// single-line `text` command while rejecting headings, bullets, numbered lists, indented
        /// lines, code/JSON/table syntax, colon headers, fragments without terminal punctuation,
        /// long body paragraphs, or any multi-line body.
        private static func isShortStandaloneNarrationCandidate(rawLine: String, trimmed: String) -> Bool {
            guard !trimmed.isEmpty, trimmed.count <= 100 else { return false }
            if let firstRaw = rawLine.first, firstRaw.isWhitespace { return false }
            guard let first = trimmed.first, let last = trimmed.last else { return false }
            if "#-*+•>|`{[".contains(first) { return false }
            if first.isASCII && first.isNumber {
                var idx = trimmed.startIndex
                var digits = 0
                while idx < trimmed.endIndex && digits < 3 && trimmed[idx].isASCII && trimmed[idx].isNumber {
                    idx = trimmed.index(after: idx)
                    digits += 1
                }
                if idx < trimmed.endIndex && (trimmed[idx] == "." || trimmed[idx] == ")") {
                    return false
                }
            }
            if trimmed.contains("**") || trimmed.contains("`") || trimmed.contains("](") {
                return false
            }
            return ".!?。！？".contains(last)
        }

        private static func enrichTextParseError(_ err: DesktopControlError) -> DesktopControlError {
            if case .invalidCommandArgument(let msg) = err, msg == "Use text LITERAL." {
                return .invalidCommandArgument(
                    "Use text LITERAL. For multiline text, use single-line JSON {\"command\":\"text\",\"text\":\"line1\\nline2\"} or a text <<END_TEXT ... END_TEXT block."
                )
            }
            return err
        }

        private static func multilineTextSpillError() -> DesktopControlError {
            .invalidCommandArgument(
                "Multiline text spill rejected after single-line text. For multiline text, use single-line JSON {\"command\":\"text\",\"text\":\"line1\\nline2\"} or a text <<END_TEXT ... END_TEXT block."
            )
        }

        private static func malformedJSONTextError() -> DesktopControlError {
            .invalidCommandArgument(
                "Malformed JSON text command. Use valid single-line JSON {\"command\":\"text\",\"text\":\"line1\\nline2\"} or a text <<END_TEXT ... END_TEXT block."
            )
        }

        private mutating func processCompletedLine(_ rawLine: String) -> [StreamItem] {
            if rejectRemainingResponse {
                return []
            }

            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            // Inside `text <<END_TEXT` ... `END_TEXT`: preserve every line verbatim (indentation,
            // blank lines, code fences, bullets, command-like lines, JSON, patch markers) until
            // a column-0 standalone `END_TEXT` terminator.
            if insideMultilineText {
                if Self.isStandaloneMultilineTextTerminator(rawLine) {
                    let opener = multilineTextOpenerLine
                    let payload = multilineTextLines.joined(separator: "\n")
                    resetMultilineTextState()
                    guard !payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        return lockResponse(
                            line: opener,
                            error: .invalidCommandArgument(
                                "Empty text <<END_TEXT block. Provide non-whitespace text before END_TEXT."
                            )
                        )
                    }
                    recordEmittedCommand(.text)
                    return [.command(SkydiveAppEvent.Command(kind: .text, rawLine: opener, text: payload))]
                }

                let separatorUTF16 = multilineTextLines.isEmpty ? 0 : 1
                let nextUTF16 = multilineTextUTF16Count + separatorUTF16 + rawLine.utf16.count
                if nextUTF16 > DesktopCommandSyntax.maxTextUTF16Length {
                    let opener = multilineTextOpenerLine
                    return lockResponse(line: opener, error: .oversizedTextCommand)
                }
                multilineTextLines.append(rawLine)
                multilineTextUTF16Count = nextUTF16
                return []
            }

            if trimmed.hasPrefix("```") {
                if let pending = pendingSingleLineText {
                    if insideCodeFence && trimmed == "```" {
                        insideCodeFence = false
                        return []
                    }
                    return lockResponse(line: pending.rawLine, error: Self.multilineTextSpillError())
                }
                insideCodeFence.toggle()
                return []
            }

            if insidePatch {
                patchLines.append(rawLine)
                if trimmed == "*** End Patch" {
                    let block = patchLines.joined(separator: "\n")
                    patchLines = []
                    insidePatch = false
                    return [.patchBlock(block)]
                }
                return []
            }

            if trimmed == "*** Begin Patch" {
                let emitted = flushPendingSingleLineText()
                insidePatch = true
                patchLines = [rawLine]
                return emitted
            }

            // Keep `pendingSingleLineText` held across blank lines and mark `sawBlankLine` so
            // `text # Heading\n\nBody` or `text Title\n\nParagraph.` always detects the spill.
            guard !trimmed.isEmpty else {
                pendingSingleLineText?.sawBlankLine = true
                return []
            }

            if let openerOutcome = Self.classifyMultilineTextOpener(trimmed) {
                switch openerOutcome {
                case .valid:
                    let emitted = flushPendingSingleLineText()
                    insideMultilineText = true
                    multilineTextOpenerLine = trimmed
                    multilineTextLines = []
                    multilineTextUTF16Count = 0
                    return emitted
                case .malformed(let message):
                    return lockResponse(line: trimmed, error: .invalidCommandArgument(message))
                }
            }

            // Support JSON single-line `appAction` event inside reply stream if emitted, and
            // fail-closed on truncated or syntactically invalid JSON `text` command lines.
            if trimmed.hasPrefix("{") {
                if trimmed.hasSuffix("}"),
                   let data = trimmed.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   obj["command"] is String || obj["kind"] is String || obj["type"] is String {
                    do {
                        let cmd = try DesktopCommandSyntax.parseAppActionObject(obj, pictureBounds: pictureBounds)
                        var emitted = flushPendingSingleLineText()
                        recordEmittedCommand(cmd.kind)
                        emitted.append(.command(cmd))
                        return emitted
                    } catch let err as DesktopControlError {
                        if let pending = pendingSingleLineText {
                            let line = Self.isJSONTextCommandObject(obj) ? trimmed : pending.rawLine
                            let outErr = Self.isJSONTextCommandObject(obj) ? err : Self.multilineTextSpillError()
                            return lockResponse(line: line, error: outErr)
                        }
                        if Self.isJSONTextCommandObject(obj) {
                            return lockResponse(line: trimmed, error: err)
                        }
                        return [.error(line: trimmed, error: err)]
                    } catch {
                        if let pending = pendingSingleLineText {
                            return lockResponse(line: pending.rawLine, error: Self.multilineTextSpillError())
                        }
                        if Self.isJSONTextCommandObject(obj) {
                            return lockResponse(line: trimmed, error: .invalidCommandArgument(error.localizedDescription))
                        }
                        return [.error(line: trimmed, error: .invalidCommandArgument(error.localizedDescription))]
                    }
                } else if Self.looksLikeAttemptedJSONTextCommand(trimmed) {
                    return lockResponse(line: trimmed, error: Self.malformedJSONTextError())
                }
            }

            do {
                switch try DesktopCommandSyntax.parseReplyLine(rawLine, pictureBounds: pictureBounds) {
                case .empty:
                    return []
                case .command(let cmd):
                    var emitted = flushPendingSingleLineText()
                    if cmd.kind == .text {
                        pendingSingleLineText = PendingSingleLineText(
                            rawLine: cmd.rawLine ?? trimmed,
                            command: cmd
                        )
                        return emitted
                    }
                    recordEmittedCommand(cmd.kind)
                    emitted.append(.command(cmd))
                    return emitted
                case .prose(let text):
                    let allowDecoratedRecovery: Bool
                    if let pending = pendingSingleLineText {
                        let payload = pending.command.text ?? ""
                        allowDecoratedRecovery = !pending.sawBlankLine
                            && !Self.payloadLooksLikeDocumentStart(payload)
                    } else {
                        allowDecoratedRecovery = true
                    }

                    // Check bullet/backtick-recovered canonical commands BEFORE multiline-spill
                    // classification (only when not following a document opener or blank line) so
                    // low-reasoning bullet batches (`text Guide\n- press enter`) remain supported
                    // while Markdown lists under headings (`text # Guide\n\n- press enter`) lock.
                    if allowDecoratedRecovery,
                       let unwrapped = Self.unwrapDecoratedCommandCandidate(trimmed),
                       let parsed = try? DesktopCommandSyntax.parseReplyLine(unwrapped, pictureBounds: pictureBounds),
                       case .command(let cmd) = parsed {
                        var emitted = flushPendingSingleLineText()
                        if cmd.kind == .text {
                            pendingSingleLineText = PendingSingleLineText(
                                rawLine: cmd.rawLine ?? unwrapped,
                                command: cmd
                            )
                            return emitted
                        }
                        recordEmittedCommand(cmd.kind)
                        emitted.append(.command(cmd))
                        return emitted
                    }

                    if var pending = pendingSingleLineText {
                        let payload = pending.command.text ?? ""
                        if !pending.sawBlankLine,
                           pending.bufferedNarration == nil,
                           !Self.payloadLooksLikeDocumentStart(payload),
                           Self.isShortStandaloneNarrationCandidate(rawLine: rawLine, trimmed: trimmed) {
                            pending.bufferedNarration = text
                            pendingSingleLineText = pending
                            return []
                        }
                        return lockResponse(line: pending.rawLine, error: Self.multilineTextSpillError())
                    }

                    // Recover when brief narration and the first canonical command are concatenated
                    // onto the same line without a newline separator (e.g. `我先打开应用。hotkey spotlight`
                    // or `Opening now. move 400,200`).
                    if let split = DesktopCommandSyntax.splitInlineProseAndCommand(
                        text,
                        pictureBounds: pictureBounds
                    ) {
                        recordEmittedCommand(split.command.kind)
                        return [.proseLine(split.prose), .command(split.command)]
                    }
                    if shouldSuppressPostCommandProse(text) {
                        return []
                    }
                    return [.proseLine(text)]
                }
            } catch let err as DesktopControlError {
                if let pending = pendingSingleLineText {
                    if Self.isTextCommandLine(trimmed) {
                        return lockResponse(line: trimmed, error: Self.enrichTextParseError(err))
                    }
                    return lockResponse(line: pending.rawLine, error: Self.multilineTextSpillError())
                }
                if Self.isTextCommandLine(trimmed) {
                    return lockResponse(line: trimmed, error: Self.enrichTextParseError(err))
                }
                return [.error(line: trimmed, error: err)]
            } catch {
                if let pending = pendingSingleLineText {
                    return lockResponse(line: pending.rawLine, error: Self.multilineTextSpillError())
                }
                if Self.isTextCommandLine(trimmed) {
                    return lockResponse(line: trimmed, error: .invalidCommandArgument(error.localizedDescription))
                }
                return [.error(line: trimmed, error: .invalidCommandArgument(error.localizedDescription))]
            }
        }

        /// Strips optional single-line bullet/numbered list prefix (`- `, `* `, `• `, `1. `, `2) `)
        /// and/or balanced inline backticks (`` `...` ``) when present. Returns `nil` if the line
        /// had no such decoration.
        private static func unwrapDecoratedCommandCandidate(_ trimmed: String) -> String? {
            var candidate = trimmed
            var changed = false

            // 1. Optional bullet or short numbered prefix (`- `, `* `, `• `, `1. `, `12) `)
            if candidate.hasPrefix("- ") || candidate.hasPrefix("* ") || candidate.hasPrefix("• ") {
                candidate = String(candidate.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                changed = true
            } else {
                var idx = candidate.startIndex
                var digits = 0
                while idx < candidate.endIndex && digits < 2 && candidate[idx].isASCII && candidate[idx].isNumber {
                    idx = candidate.index(after: idx)
                    digits += 1
                }
                if digits > 0 && idx < candidate.endIndex && (candidate[idx] == "." || candidate[idx] == ")") {
                    let afterPunct = candidate.index(after: idx)
                    if afterPunct < candidate.endIndex && candidate[afterPunct] == " " {
                        candidate = String(candidate[candidate.index(after: afterPunct)...]).trimmingCharacters(in: .whitespaces)
                        changed = true
                    }
                }
            }

            // 2. Optional single-line wrapping backticks (no internal backticks)
            if candidate.count >= 2 && candidate.hasPrefix("`") && candidate.hasSuffix("`") {
                let inner = String(candidate.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                if !inner.isEmpty && !inner.contains("`") {
                    candidate = inner
                    changed = true
                }
            }

            guard changed, !candidate.isEmpty else { return nil }
            return candidate
        }
    }

    /// Detects stray post-command EOS gibberish/artifact lines (e.g. `waswo he`, `ויע`,
    /// `THOOK misava`, `пүтүн`, control/special EOS tokens, or bare punctuation) while preserving
    /// legitimate CJK narration and properly punctuated English/Latin sentences.
    public static func isLikelyStrayPostCommandGibberish(
        _ rawText: String,
        afterSleep: Bool = false
    ) -> Bool {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }

        for scalar in trimmed.unicodeScalars {
            if scalar.value == 0xFFFD { return true }
            if scalar.value < 0x20 || scalar.value == 0x7F { return true }
            if scalar.value >= 0x80 && scalar.value <= 0x9F { return true }
        }

        let lower = trimmed.lowercased()
        if (trimmed.contains("<|") && trimmed.contains("|>"))
            || lower == "</s>" || lower == "<s>"
            || lower == "[end]" || lower == "[/inst]"
            || lower == "<eos>" || lower == "</eos>" {
            return true
        }

        let hasLetterOrDigit = trimmed.unicodeScalars.contains {
            CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0)
        }
        guard hasLetterOrDigit else { return true }

        var hasTerminalPunctuation = false
        if let last = trimmed.last, ".!?。！？…".contains(last) {
            hasTerminalPunctuation = true
        } else if trimmed.count >= 2,
                  let last = trimmed.last,
                  "\"'”’）)".contains(last) {
            let beforeLast = trimmed[trimmed.index(before: trimmed.index(before: trimmed.endIndex))]
            if ".!?。！？…".contains(beforeLast) {
                hasTerminalPunctuation = true
            }
        }

        var cjkCount = 0
        for scalar in trimmed.unicodeScalars {
            if (0x3040...0x30FF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
                || (0x4E00...0x9FFF).contains(scalar.value)
                || (0xAC00...0xD7AF).contains(scalar.value) {
                cjkCount += 1
            }
        }

        let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        for tok in tokens where hasMixedNonCJKLetterScripts(tok) {
            return true
        }

        if cjkCount >= 2 {
            return false
        }
        if cjkCount == 1 {
            return afterSleep && !hasTerminalPunctuation && trimmed.count <= 2
        }

        if !hasTerminalPunctuation {
            if afterSleep {
                if tokens.count <= 3 || trimmed.count <= 16 {
                    return true
                }
                if let firstScalar = trimmed.unicodeScalars.first,
                   CharacterSet.lowercaseLetters.contains(firstScalar) {
                    return true
                }
            } else {
                // After non-sleep commands, preserve clean capitalized short completions
                // (e.g. "Done", "All set", "Opened Teams", "Saved the file") while still
                // suppressing anomalous lowercase/caseless/ALL-CAPS stray EOS fragments.
                let isShortFragment = (tokens.count <= 3 || trimmed.count <= 16)
                if isShortFragment,
                   let firstScalar = trimmed.unicodeScalars.first,
                   !CharacterSet.uppercaseLetters.contains(firstScalar) {
                    return true
                }
                if tokens.count <= 3,
                   let firstTok = tokens.first,
                   firstTok.count >= 4,
                   firstTok.unicodeScalars.allSatisfy({ $0.isASCII && $0.value >= 65 && $0.value <= 90 }) {
                    return true
                }
            }
        }

        return false
    }

    /// Returns `true` when `points` enclose a non-zero signed polygon area via the Shoelace formula
    /// (closing last vertex to first, requiring `|area| > 1e-3`).
    public static func hasNonZeroPolygonArea(_ points: [SkydiveAppEvent.Point]) -> Bool {
        guard points.count >= 3 else { return false }
        var doubledSignedArea = 0.0
        for i in 0..<points.count {
            let a = points[i]
            let b = points[(i + 1) % points.count]
            doubledSignedArea += a.x * b.y - b.x * a.y
        }
        return abs(doubledSignedArea) * 0.5 > 1e-3
    }

    private enum NonCJKLetterScript: Hashable {
        case latin
        case cyrillic
        case hebrew
        case arabic
        case greek
        case devanagari
        case thai
    }

    private static func hasMixedNonCJKLetterScripts(_ token: String) -> Bool {
        var seen: Set<NonCJKLetterScript> = []
        for scalar in token.unicodeScalars {
            let v = scalar.value
            let script: NonCJKLetterScript?
            if (0x0041...0x005A).contains(v)
                || (0x0061...0x007A).contains(v)
                || (0x00C0...0x024F).contains(v)
                || (0x1E00...0x1EFF).contains(v) {
                script = .latin
            } else if (0x0400...0x052F).contains(v) {
                script = .cyrillic
            } else if (0x0590...0x05FF).contains(v) {
                script = .hebrew
            } else if (0x0600...0x06FF).contains(v) || (0x0750...0x077F).contains(v) {
                script = .arabic
            } else if (0x0370...0x03FF).contains(v) {
                script = .greek
            } else if (0x0900...0x097F).contains(v) {
                script = .devanagari
            } else if (0x0E00...0x0E7F).contains(v) {
                script = .thai
            } else {
                script = nil
            }
            if let script {
                seen.insert(script)
                if seen.count >= 2 {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - Shared Helpers & Validators

    private static func unknownColorError(_ token: String, role: String?, kindName: String) -> DesktopControlError {
        let roleSuffix = role.map { " for \($0)" } ?? ""
        return .invalidCommandArgument(
            "Unknown color '\(token)'\(roleSuffix) in \(kindName). Use a CSS color name or #RRGGBB. \(DesktopControlError.drawingUsageHint(for: kindName))"
        )
    }

    private static func validateOptionalColor(_ raw: String?, role: String?, kindName: String) throws -> String? {
        guard let raw else { return nil }
        guard isValidColor(raw) else {
            throw unknownColorError(raw, role: role, kindName: kindName)
        }
        return raw
    }

    private struct ShapeOptions {
        var color: String?
        var fillColor: String?
        var strokeColor: String?
        var width: Double?
        var id: String?
        var canvasID: String?
        var trackFace: Bool = false
    }

    private static func parseShapeOptions(
        _ tokens: [String],
        kindName: String,
        allowFill: Bool
    ) throws -> ShapeOptions {
        var opts = ShapeOptions()
        var i = 0
        while i < tokens.count {
            let tok = tokens[i]
            let lower = tok.lowercased()
            switch lower {
            case "fill":
                guard allowFill, i + 1 < tokens.count else {
                    throw DesktopControlError.drawingSyntax(kind: kindName)
                }
                guard isValidColor(tokens[i + 1]) else {
                    throw unknownColorError(tokens[i + 1], role: "fill", kindName: kindName)
                }
                opts.fillColor = tokens[i + 1]
                i += 2
            case "stroke":
                guard i + 1 < tokens.count else {
                    throw DesktopControlError.drawingSyntax(kind: kindName)
                }
                guard isValidColor(tokens[i + 1]) else {
                    throw unknownColorError(tokens[i + 1], role: "stroke", kindName: kindName)
                }
                opts.strokeColor = tokens[i + 1]
                i += 2
            case "width":
                guard i + 1 < tokens.count, let w = parseFiniteDouble(tokens[i + 1]), w > 0.0 else {
                    throw DesktopControlError.drawingSyntax(kind: kindName)
                }
                opts.width = w
                i += 2
            case "id":
                guard i + 1 < tokens.count, isValidDrawingID(tokens[i + 1]) else {
                    throw DesktopControlError.drawingSyntax(kind: kindName)
                }
                opts.id = tokens[i + 1]
                i += 2
            case "canvas":
                guard i + 1 < tokens.count, isValidDrawingID(tokens[i + 1]) else {
                    throw DesktopControlError.drawingSyntax(kind: kindName)
                }
                opts.canvasID = tokens[i + 1]
                i += 2
            case "track=face":
                opts.trackFace = true
                i += 1
            default:
                if opts.color == nil {
                    guard isValidColor(tok) else {
                        throw unknownColorError(tok, role: nil, kindName: kindName)
                    }
                    opts.color = tok
                    i += 1
                } else {
                    throw DesktopControlError.drawingSyntax(kind: kindName)
                }
            }
        }
        return opts
    }

    public static func isValidDrawingID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 64 else { return false }
        return id.unicodeScalars.allSatisfy { allowedDrawingIDCharacters.contains($0) }
    }

    public static func isValidTaskID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 64 else { return false }
        return id.unicodeScalars.allSatisfy { allowedTaskIDCharacters.contains($0) }
    }

    public static func isValidColor(_ raw: String) -> Bool {
        SkydiveNamedColors.resolve(raw) != nil
    }

    public static func isValidFontName(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= 128 else { return false }
        for scalar in raw.unicodeScalars {
            if scalar == "\"" || scalar == ":" || CharacterSet.controlCharacters.contains(scalar) {
                return false
            }
        }
        return true
    }

    public static func parsePoint(_ raw: String) -> SkydiveAppEvent.Point? {
        let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let sx = String(parts[0]).trimmingCharacters(in: .whitespaces)
        let sy = String(parts[1]).trimmingCharacters(in: .whitespaces)
        guard let x = parseFiniteDouble(sx), let y = parseFiniteDouble(sy) else { return nil }
        let relX = sx.hasPrefix("+") || sx.hasPrefix("-")
        let relY = sy.hasPrefix("+") || sy.hasPrefix("-")
        return SkydiveAppEvent.Point(x: x, y: y, relativeX: relX, relativeY: relY)
    }

    private static func parseCSVNumbers(_ raw: String, expectedCount: Int) -> [Double]? {
        let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == expectedCount else { return nil }
        var out: [Double] = []
        out.reserveCapacity(expectedCount)
        for p in parts {
            guard let v = parseFiniteDouble(String(p).trimmingCharacters(in: .whitespaces)) else { return nil }
            out.append(v)
        }
        return out
    }

    private static func parseFiniteDouble(_ token: String) -> Double? {
        guard !token.isEmpty else { return nil }
        let lower = token.lowercased()
        if lower.contains("nan") || lower.contains("inf") || lower.hasPrefix("0x") || lower.hasPrefix("-0x") || lower.hasPrefix("+0x") {
            return nil
        }
        guard let val = Double(token), val.isFinite else { return nil }
        return val
    }

    private static func parseStrictInteger(_ token: String) -> Int? {
        guard !token.isEmpty else { return nil }
        let trimmed = token.trimmingCharacters(in: .whitespaces)
        guard !trimmed.contains("."), !trimmed.contains("e"), !trimmed.contains("E") else { return nil }
        return Int(trimmed)
    }

    private static func splitFirstToken(_ str: String) -> (String, String) {
        if let idx = str.firstIndex(where: { $0.isWhitespace }) {
            let head = String(str[..<idx])
            let rest = String(str[idx...]).trimmingCharacters(in: .whitespaces)
            return (head, rest)
        }
        return (str, "")
    }

    private static func findUnquotedColon(in str: String) -> String.Index? {
        var inQuotes = false
        var idx = str.startIndex
        while idx < str.endIndex {
            let ch = str[idx]
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch == ":" && !inQuotes {
                return idx
            }
            idx = str.index(after: idx)
        }
        return nil
    }

    private static func looksLikeCoordinateToken(_ tok: String) -> Bool {
        guard tok.contains(",") else { return false }
        let parts = tok.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return false }
        return parts.contains { rawPart in
            let part = rawPart.trimmingCharacters(in: .whitespaces).lowercased()
            if part.isEmpty { return false }
            if part == "nan" || part == "inf" || part == "+inf" || part == "-inf" || part == "infinity" {
                return true
            }
            if parseFiniteDouble(part) != nil { return true }
            if let first = part.first, first.isASCII && first.isNumber { return true }
            if (part.hasPrefix("+") || part.hasPrefix("-")), part.count > 1 {
                let second = part[part.index(after: part.startIndex)]
                if second.isASCII && (second.isNumber || second == ".") { return true }
            }
            return false
        }
    }

    private static func tokenizeCanvasTokens(_ str: String) throws -> [(value: String, wasQuoted: Bool)] {
        var tokens: [(value: String, wasQuoted: Bool)] = []
        var current = ""
        var inQuotes = false
        var sawQuoteInCurrent = false
        var idx = str.startIndex
        while idx < str.endIndex {
            let ch = str[idx]
            if ch == "\"" {
                inQuotes.toggle()
                sawQuoteInCurrent = true
            } else if ch.isWhitespace && !inQuotes {
                if !current.isEmpty || sawQuoteInCurrent {
                    tokens.append((value: current, wasQuoted: sawQuoteInCurrent))
                    current = ""
                    sawQuoteInCurrent = false
                }
            } else {
                current.append(ch)
            }
            idx = str.index(after: idx)
        }
        if inQuotes {
            throw DesktopControlError.invalidCommandArgument("Unterminated quoted string in canvas command.")
        }
        if !current.isEmpty || sawQuoteInCurrent {
            tokens.append((value: current, wasQuoted: sawQuoteInCurrent))
        }
        return tokens
    }

    private static func tokenizeRespectingQuotes(_ str: String) throws -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        var idx = str.startIndex
        while idx < str.endIndex {
            let ch = str[idx]
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch.isWhitespace && !inQuotes {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
            idx = str.index(after: idx)
        }
        if inQuotes {
            throw DesktopControlError.invalidFontName
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }
}
