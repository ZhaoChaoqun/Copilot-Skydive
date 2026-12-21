import Foundation

/// A single parsed line from the `Skydive-Wire v1` line-streaming command protocol.
/// Every executable command translates cleanly to an existing Copilot Skydive tool call so
/// OS execution, `CoordinateResolver`, `ActionGate`, `InterruptGuard`, and `TelemetryLogger`
/// are reused with zero duplication.
public enum SkydiveWireCommand: Equatable, Sendable {
    case tool(rawLine: String, verb: String, toolName: String, argumentsJSON: String)
    case say(String)
    case done(summary: String?)

    /// Decodes an executable wire command into the standard `(toolName, args)` tuple.
    public var toolCall: (toolName: String, args: [String: Any])? {
        guard case .tool(_, _, let toolName, let argumentsJSON) = self else { return nil }
        let dict = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8)) as? [String: Any]) ?? [:]
        return (toolName, dict)
    }

    public var isExecutableTool: Bool {
        if case .tool = self { return true }
        return false
    }
}

/// Zero-dependency incremental line-streaming parser for `Skydive-Wire v1`.
/// Emits commands immediately as each `\n` arrives during token streaming (never waits for `response.done`).
public struct SkydiveWireStreamParser: Sendable {
    private var buffer: String = ""
    private var pendingCR: Bool = false

    public init() {}

    /// Feeds an arbitrary token delta (1 char, partial UTF-8 line, or multi-line chunk) and
    /// immediately returns any commands completed by `\n` (or `\r\n` / `\r`).
    public mutating func feed(_ delta: String) -> [SkydiveWireCommand] {
        guard !delta.isEmpty else { return [] }
        var emitted: [SkydiveWireCommand] = []

        for ch in delta {
            if ch == "\r\n" {
                pendingCR = false
                if let cmd = Self.parseLine(buffer) {
                    emitted.append(cmd)
                }
                buffer.removeAll(keepingCapacity: true)
            } else if ch == "\n" {
                if pendingCR {
                    // Second byte of a split CRLF pair; the line was already flushed on \r.
                    pendingCR = false
                    continue
                }
                if let cmd = Self.parseLine(buffer) {
                    emitted.append(cmd)
                }
                buffer.removeAll(keepingCapacity: true)
            } else if ch == "\r" {
                pendingCR = true
                if let cmd = Self.parseLine(buffer) {
                    emitted.append(cmd)
                }
                buffer.removeAll(keepingCapacity: true)
            } else {
                pendingCR = false
                buffer.append(ch)
            }
        }
        return emitted
    }

    /// Flushes any trailing non-newline-terminated line on `response.done`.
    public mutating func finish() -> [SkydiveWireCommand] {
        pendingCR = false
        guard !buffer.isEmpty else { return [] }
        let trailing = buffer
        buffer.removeAll(keepingCapacity: false)
        if let cmd = Self.parseLine(trailing) {
            return [cmd]
        }
        return []
    }

    /// Clears all buffered state between responses or on interrupt/disconnect.
    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
        pendingCR = false
    }

    // MARK: - Single-line parser

    private struct Token {
        let text: String
        let wasQuoted: Bool
    }

    private struct ParsedArgs {
        let positionals: [Token]
        let flags: [String: String]
    }

    /// Parses one complete line into a `SkydiveWireCommand`, or `nil` for blank/fence/comment lines.
    public static func parseLine(_ rawLine: String) -> SkydiveWireCommand? {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Ignore markdown code fence lines (e.g. ```, ```wire, ```dsl) while still parsing lines inside fences.
        if trimmed.hasPrefix("```") {
            return nil
        }

        // Ignore comment lines (`# ...`, `// ...`) without affecting `click #12` (which starts with `click`).
        if trimmed.hasPrefix("#") || trimmed.hasPrefix("//") {
            return nil
        }

        let cleaned = stripLeadingListPrefix(trimmed)
        guard !cleaned.isEmpty else { return nil }
        if cleaned.hasPrefix("```") || cleaned.hasPrefix("#") || cleaned.hasPrefix("//") {
            return nil
        }

        let tokens = tokenize(cleaned)
        guard let first = tokens.first else { return nil }

        // If the line starts with a quoted string, it's prose, not a DSL verb.
        if first.wasQuoted {
            return .say(cleaned)
        }

        let verb = first.text.lowercased()
        let tailTokens = Array(tokens.dropFirst())

        switch verb {
        case "click", "double_click", "right_click", "middle_click":
            return parseClick(verb: verb, rawLine: cleaned, tailTokens: tailTokens)

        case "type", "type_submit":
            return parseType(verb: verb, rawLine: cleaned, tailTokens: tailTokens)

        case "hotkey", "press":
            return parseHotkey(verb: verb, rawLine: cleaned, tailTokens: tailTokens)

        case "scroll":
            return parseScroll(rawLine: cleaned, tailTokens: tailTokens)

        case "drag":
            return parseDrag(rawLine: cleaned, tailTokens: tailTokens)

        case "open_app":
            return parseOpenApp(rawLine: cleaned, tailTokens: tailTokens)

        case "open_url":
            return parseOpenURL(rawLine: cleaned, tailTokens: tailTokens)

        case "wait":
            return parseWait(rawLine: cleaned, tailTokens: tailTokens)

        case "see_screen":
            return makeTool(rawLine: cleaned, verb: "see_screen", toolName: "see_screen", args: [:])

        case "zoom":
            return parseZoom(rawLine: cleaned, tailTokens: tailTokens)

        case "inspect_ui":
            return parseInspectUI(rawLine: cleaned, tailTokens: tailTokens)

        case "read_memory":
            return parseReadMemory(rawLine: cleaned, tailTokens: tailTokens)

        case "task_list":
            return parseTaskList(rawLine: cleaned, tailTokens: tailTokens)

        case "highlight":
            return parseHighlight(rawLine: cleaned, tailTokens: tailTokens)

        case "clear_annotations":
            return makeTool(rawLine: cleaned, verb: "clear_annotations", toolName: "clear_annotations", args: [:])

        case "clear_highlights":
            return makeTool(rawLine: cleaned, verb: "clear_highlights", toolName: "clear_highlights", args: [:])

        case "clear_shapes":
            return makeTool(rawLine: cleaned, verb: "clear_shapes", toolName: "clear_shapes", args: [:])

        case "clear_cards":
            return makeTool(rawLine: cleaned, verb: "clear_cards", toolName: "clear_cards", args: [:])

        case "show_card":
            return parseShowCard(rawLine: cleaned, tailTokens: tailTokens)

        case "say":
            let text = extractTextPayload(rawLine: cleaned, verb: first.text, tailTokens: tailTokens)
            return text.isEmpty ? nil : .say(text)

        case "done":
            let summary = extractTextPayload(rawLine: cleaned, verb: first.text, tailTokens: tailTokens)
            return .done(summary: summary.isEmpty ? nil : summary)

        default:
            // Tolerant fallback: plain-language assistant prose becomes a user-visible `.say(text)`.
            return .say(cleaned)
        }
    }

    // MARK: - Verb translators

    private static func parseClick(verb: String, rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: [
            "button", "count", "clicks", "mod", "mods", "modifiers", "id", "element_id", "x", "y"
        ])
        var args: [String: Any] = [:]

        if verb == "double_click" {
            args["count"] = 2
        } else if verb == "right_click" {
            args["button"] = "right"
        } else if verb == "middle_click" {
            args["button"] = "middle"
        }

        if let rawButton = parsed.flags["button"]?.lowercased(),
           ["left", "right", "middle"].contains(rawButton) {
            args["button"] = rawButton
        }
        if let rawCount = parsed.flags["count"] ?? parsed.flags["clicks"], let count = Int(rawCount) {
            args["count"] = max(1, min(3, count))
        }
        if let rawMods = parsed.flags["mod"] ?? parsed.flags["mods"] ?? parsed.flags["modifiers"] {
            let mods = parseModifierList(rawMods)
            if !mods.isEmpty {
                args["modifiers"] = mods
            }
        }
        if let rawID = parsed.flags["element_id"] ?? parsed.flags["id"], let id = parseElementID(rawID) {
            args["element_id"] = id
        }
        if let rawX = parsed.flags["x"], let rawY = parsed.flags["y"] {
            if let x = Double(rawX), let y = Double(rawY) {
                args["x"] = x
                args["y"] = y
            } else if CoordinateSpec.parse(xToken: rawX, yToken: rawY) != nil {
                args["x"] = rawX
                args["y"] = rawY
            }
        }

        let pos = parsed.positionals
        if args["element_id"] == nil && args["x"] == nil {
            if pos.count == 1, !pos[0].wasQuoted, let id = parseElementID(pos[0].text) {
                args["element_id"] = id
            } else if pos.count == 1, !pos[0].wasQuoted, let pair = parseCoordPair(pos[0].text) {
                args["x"] = pair.x
                args["y"] = pair.y
            } else if pos.count == 2, !pos[0].wasQuoted, !pos[1].wasQuoted {
                if let x = Double(pos[0].text), let y = Double(pos[1].text) {
                    args["x"] = x
                    args["y"] = y
                } else if CoordinateSpec.parse(xToken: pos[0].text, yToken: pos[1].text) != nil {
                    args["x"] = pos[0].text
                    args["y"] = pos[1].text
                }
            }
        }

        guard args["element_id"] != nil || (args["x"] != nil && args["y"] != nil) else {
            return nil
        }
        return makeTool(rawLine: rawLine, verb: verb, toolName: "click", args: args)
    }

    private static func parseType(verb: String, rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["submit", "enter", "text"])
        var submit = (verb == "type_submit")
        if let rawSubmit = parsed.flags["submit"] ?? parsed.flags["enter"], let b = parseBool(rawSubmit) {
            submit = b
        }

        let text: String
        if let explicit = parsed.flags["text"] {
            text = explicit
        } else if parsed.positionals.count == 1 {
            text = parsed.positionals[0].text
        } else if !parsed.positionals.isEmpty {
            text = parsed.positionals.map(\.text).joined(separator: " ")
        } else {
            return nil
        }

        return makeTool(
            rawLine: rawLine,
            verb: verb,
            toolName: "type_text",
            args: ["text": text, "submit": submit]
        )
    }

    private static func parseHotkey(verb: String, rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["keys", "key", "repeat", "count"])
        var args: [String: Any] = [:]

        var keys = parsed.flags["keys"] ?? parsed.flags["key"] ?? ""
        var repeatCount = (parsed.flags["repeat"] ?? parsed.flags["count"]).flatMap(Int.init)

        if keys.isEmpty && !parsed.positionals.isEmpty {
            keys = parsed.positionals[0].text
            if repeatCount == nil, parsed.positionals.count >= 2, let n = Int(parsed.positionals[1].text) {
                repeatCount = n
            }
        }

        let cleanedKeys = keys.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedKeys.isEmpty else { return nil }
        args["keys"] = cleanedKeys
        if let repeatCount, repeatCount > 1 {
            args["repeat"] = max(1, min(10, repeatCount))
        }
        return makeTool(rawLine: rawLine, verb: verb, toolName: "press_keys", args: args)
    }

    private static func parseScroll(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["dx", "dy", "at", "x", "y"])
        var args: [String: Any] = [:]
        var dx: Int? = parsed.flags["dx"].flatMap { Int($0) ?? Double($0).map { Int($0.rounded()) } }
        var dy: Int? = parsed.flags["dy"].flatMap { Int($0) ?? Double($0).map { Int($0.rounded()) } }

        let pos = parsed.positionals
        if dx == nil && dy == nil {
            if pos.count >= 2,
               !pos[0].wasQuoted, !pos[1].wasQuoted,
               let n0 = Double(pos[0].text), let n1 = Double(pos[1].text) {
                dx = Int(n0.rounded())
                dy = Int(n1.rounded())
            } else if pos.count == 1, !pos[0].wasQuoted, let n0 = Double(pos[0].text) {
                dx = 0
                dy = Int(n0.rounded())
            }
        }

        args["dx"] = dx ?? 0
        args["dy"] = dy ?? 320

        if let atRaw = parsed.flags["at"], let pair = parseCoordPair(atRaw) {
            args["x"] = pair.x
            args["y"] = pair.y
        } else if let rawX = parsed.flags["x"], let x = Double(rawX),
                  let rawY = parsed.flags["y"], let y = Double(rawY) {
            args["x"] = x
            args["y"] = y
        }

        return makeTool(rawLine: rawLine, verb: "scroll", toolName: "scroll", args: args)
    }

    private static func parseDrag(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: [
            "from_x", "from_y", "to_x", "to_y", "from", "to"
        ])
        var args: [String: Any] = [:]

        if let fx = parsed.flags["from_x"].flatMap(Double.init),
           let fy = parsed.flags["from_y"].flatMap(Double.init),
           let tx = parsed.flags["to_x"].flatMap(Double.init),
           let ty = parsed.flags["to_y"].flatMap(Double.init) {
            args["from_x"] = fx
            args["from_y"] = fy
            args["to_x"] = tx
            args["to_y"] = ty
        } else if let fromT = parsed.flags["from"],
                  let toT = parsed.flags["to"],
                  let p1 = parseCoordPair(fromT),
                  let p2 = parseCoordPair(toT) {
            args["from_x"] = p1.x
            args["from_y"] = p1.y
            args["to_x"] = p2.x
            args["to_y"] = p2.y
        } else {
            let pos = parsed.positionals
            if pos.count == 4,
               let x1 = Double(pos[0].text), let y1 = Double(pos[1].text),
               let x2 = Double(pos[2].text), let y2 = Double(pos[3].text) {
                args["from_x"] = x1
                args["from_y"] = y1
                args["to_x"] = x2
                args["to_y"] = y2
            } else if pos.count == 2,
                      !pos[0].wasQuoted, !pos[1].wasQuoted,
                      let p1 = parseCoordPair(pos[0].text), let p2 = parseCoordPair(pos[1].text) {
                args["from_x"] = p1.x
                args["from_y"] = p1.y
                args["to_x"] = p2.x
                args["to_y"] = p2.y
            }
        }

        let hasCoords = args["from_x"] != nil && args["from_y"] != nil && args["to_x"] != nil && args["to_y"] != nil
        guard hasCoords else { return nil }
        return makeTool(rawLine: rawLine, verb: "drag", toolName: "drag", args: args)
    }

    private static func parseOpenApp(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["name", "app"])
        let appName = (parsed.flags["name"] ?? parsed.flags["app"] ?? parsed.positionals.map(\.text).joined(separator: " "))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !appName.isEmpty else { return nil }
        return makeTool(rawLine: rawLine, verb: "open_app", toolName: "open_app", args: ["name": appName])
    }

    private static func parseOpenURL(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["url"])
        let url = (parsed.flags["url"] ?? parsed.positionals.first?.text ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return nil }
        return makeTool(rawLine: rawLine, verb: "open_url", toolName: "open_url", args: ["url": url])
    }

    private static func parseWait(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["ms", "seconds", "sec"])
        let seconds: Double
        if let rawMS = parsed.flags["ms"], let ms = Double(rawMS) {
            seconds = ms / 1000.0
        } else if let rawSec = parsed.flags["seconds"] ?? parsed.flags["sec"], let sec = Double(rawSec) {
            seconds = sec
        } else if let rawToken = parsed.positionals.first?.text.lowercased() {
            if rawToken.hasSuffix("ms"), let ms = Double(rawToken.dropLast(2)) {
                seconds = ms / 1000.0
            } else if rawToken.hasSuffix("s"), let sec = Double(rawToken.dropLast()) {
                seconds = sec
            } else if let num = Double(rawToken) {
                // `wait 250` -> 250ms (0.25s); values <= 10 treat as seconds for convenience.
                seconds = num > 10.0 ? (num / 1000.0) : num
            } else {
                seconds = 0.25
            }
        } else {
            seconds = 0.25
        }

        let clamped = ((min(3.0, max(0.05, seconds)) * 1000.0).rounded()) / 1000.0
        return makeTool(rawLine: rawLine, verb: "wait", toolName: "wait", args: ["seconds": clamped])
    }

    private static func parseZoom(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["x", "y", "w", "h", "width", "height"])

        func parseZoomValue(_ raw: String) -> Any? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if trimmed.hasSuffix("%") {
                let numPart = String(trimmed.dropLast()).trimmingCharacters(in: .whitespaces)
                guard let pct = Double(numPart), pct.isFinite, pct >= 0 else { return nil }
                return trimmed
            }
            guard let num = Double(trimmed), num.isFinite, num >= 0 else { return nil }
            return num
        }

        var args: [String: Any] = [:]
        if let rawX = parsed.flags["x"], let xVal = parseZoomValue(rawX),
           let rawY = parsed.flags["y"], let yVal = parseZoomValue(rawY),
           let rawW = parsed.flags["width"] ?? parsed.flags["w"], let wVal = parseZoomValue(rawW),
           let rawH = parsed.flags["height"] ?? parsed.flags["h"], let hVal = parseZoomValue(rawH) {
            args["x"] = xVal
            args["y"] = yVal
            args["width"] = wVal
            args["height"] = hVal
        } else {
            let pos = parsed.positionals
            if pos.count == 4,
               !pos[0].wasQuoted, !pos[1].wasQuoted, !pos[2].wasQuoted, !pos[3].wasQuoted,
               let xVal = parseZoomValue(pos[0].text),
               let yVal = parseZoomValue(pos[1].text),
               let wVal = parseZoomValue(pos[2].text),
               let hVal = parseZoomValue(pos[3].text) {
                args["x"] = xVal
                args["y"] = yVal
                args["width"] = wVal
                args["height"] = hVal
            }
        }

        guard args["x"] != nil, args["y"] != nil, args["width"] != nil, args["height"] != nil else {
            return nil
        }
        return makeTool(rawLine: rawLine, verb: "zoom", toolName: "zoom", args: args)
    }

    private static func parseInspectUI(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["app", "limit"])
        var args: [String: Any] = [:]
        if let limit = parsed.flags["limit"].flatMap(Int.init) {
            args["limit"] = max(20, min(180, limit))
        }
        if let app = parsed.flags["app"], !app.isEmpty {
            args["app"] = app
        } else if !parsed.positionals.isEmpty {
            let first = parsed.positionals[0]
            if !first.wasQuoted, let limit = Int(first.text) {
                args["limit"] = max(20, min(180, limit))
            } else {
                let appName = parsed.positionals.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                if !appName.isEmpty {
                    args["app"] = appName
                }
            }
        }
        return makeTool(rawLine: rawLine, verb: "inspect_ui", toolName: "inspect_ui", args: args)
    }

    private static func parseReadMemory(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["file", "path"])
        var args: [String: Any] = [:]
        if let file = parsed.flags["file"] ?? parsed.flags["path"], !file.isEmpty {
            args["file"] = file
        } else if let first = parsed.positionals.first, !first.text.isEmpty {
            args["file"] = first.text
        }
        return makeTool(rawLine: rawLine, verb: "read_memory", toolName: "read_memory", args: args)
    }

    private static func parseTaskList(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["include_completed", "all"])
        var args: [String: Any] = [:]
        let rawFlag = parsed.flags["include_completed"] ?? parsed.flags["all"] ?? parsed.positionals.first?.text
        if let rawFlag {
            let lower = rawFlag.lowercased()
            if lower == "true" || lower == "1" || lower == "yes" || lower == "all" {
                args["include_completed"] = true
            } else if lower == "false" || lower == "0" || lower == "no" {
                args["include_completed"] = false
            }
        }
        return makeTool(rawLine: rawLine, verb: "task_list", toolName: "task_list", args: args)
    }

    private static func parseHighlight(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["id", "element_id", "x", "y", "width", "height", "caption", "label"])
        var args: [String: Any] = [:]
        if let rawID = parsed.flags["element_id"] ?? parsed.flags["id"], let id = parseElementID(rawID) {
            args["element_id"] = id
        }
        if let x = parsed.flags["x"].flatMap(Double.init),
           let y = parsed.flags["y"].flatMap(Double.init) {
            args["x"] = x
            args["y"] = y
        }
        if let w = parsed.flags["width"].flatMap(Double.init) {
            args["width"] = w
        }
        if let h = parsed.flags["height"].flatMap(Double.init) {
            args["height"] = h
        }
        if let caption = parsed.flags["caption"] ?? parsed.flags["label"], !caption.isEmpty {
            args["caption"] = caption
        }

        let pos = parsed.positionals
        if args["element_id"] == nil && args["x"] == nil, let first = pos.first {
            if !first.wasQuoted, let id = parseElementID(first.text) {
                args["element_id"] = id
                if args["caption"] == nil && pos.count >= 2 {
                    let cap = pos.dropFirst().map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cap.isEmpty {
                        args["caption"] = cap
                    }
                }
            } else if pos.count >= 4,
                      let x = Double(pos[0].text), let y = Double(pos[1].text),
                      let w = Double(pos[2].text), let h = Double(pos[3].text) {
                args["x"] = x
                args["y"] = y
                args["width"] = w
                args["height"] = h
                if args["caption"] == nil && pos.count >= 5 {
                    let cap = pos.dropFirst(4).map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cap.isEmpty {
                        args["caption"] = cap
                    }
                }
            } else if pos.count >= 2,
                      let x = Double(pos[0].text), let y = Double(pos[1].text) {
                args["x"] = x
                args["y"] = y
                if args["caption"] == nil && pos.count >= 3 {
                    let cap = pos.dropFirst(2).map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cap.isEmpty {
                        args["caption"] = cap
                    }
                }
            }
        }

        guard args["element_id"] != nil || (args["x"] != nil && args["y"] != nil) else { return nil }
        return makeTool(rawLine: rawLine, verb: "highlight", toolName: "highlight", args: args)
    }

    private static func parseShowCard(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["title", "body", "badge"])
        var args: [String: Any] = [:]
        if let title = parsed.flags["title"] ?? parsed.positionals.first?.text, !title.isEmpty {
            args["title"] = title
        }
        if let body = parsed.flags["body"] ?? (parsed.positionals.count >= 2 ? parsed.positionals[1].text : nil), !body.isEmpty {
            args["body"] = body
        }
        if let badge = parsed.flags["badge"], !badge.isEmpty {
            args["badge"] = badge
        }
        guard args["title"] != nil || args["body"] != nil else { return nil }
        return makeTool(rawLine: rawLine, verb: "show_card", toolName: "show_card", args: args)
    }

    // MARK: - Tokenization & Helpers

    private static func stripLeadingListPrefix(_ line: String) -> String {
        var s = line
        // Strip leading bullet markers (`- `, `* `, `• `).
        for prefix in ["- ", "* ", "• "] {
            if s.hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        // Strip leading numbered list prefix (`1. `, `2) `, `12. `).
        var idx = s.startIndex
        var digitCount = 0
        while idx < s.endIndex, s[idx].isASCII, s[idx].isNumber {
            digitCount += 1
            idx = s.index(after: idx)
        }
        if digitCount > 0, idx < s.endIndex, (s[idx] == "." || s[idx] == ")") {
            let afterPunct = s.index(after: idx)
            if afterPunct < s.endIndex, s[afterPunct] == " " {
                s = String(s[s.index(after: afterPunct)...]).trimmingCharacters(in: .whitespaces)
            }
        }
        return s
    }

    private static func tokenize(_ line: String) -> [Token] {
        var tokens: [Token] = []
        var idx = line.startIndex

        while idx < line.endIndex {
            // Skip whitespace
            while idx < line.endIndex && line[idx].isWhitespace {
                idx = line.index(after: idx)
            }
            guard idx < line.endIndex else { break }

            if let closing = closingQuote(for: line[idx]) {
                idx = line.index(after: idx)
                let content = readQuotedString(in: line, from: &idx, closing: closing)
                tokens.append(Token(text: content, wasQuoted: true))
                continue
            }

            // Unquoted token (supports key="quoted value" as a single flag token!)
            var current = ""
            while idx < line.endIndex && !line[idx].isWhitespace {
                let ch = line[idx]
                if ch == "=" {
                    current.append(ch)
                    idx = line.index(after: idx)
                    if idx < line.endIndex, let closing = closingQuote(for: line[idx]) {
                        idx = line.index(after: idx)
                        let quotedVal = readQuotedString(in: line, from: &idx, closing: closing)
                        current.append(quotedVal)
                    }
                    continue
                }
                current.append(ch)
                idx = line.index(after: idx)
            }
            if !current.isEmpty {
                tokens.append(Token(text: current, wasQuoted: false))
            }
        }

        return tokens
    }

    private static func closingQuote(for ch: Character) -> Character? {
        switch ch {
        case "\"": return "\""
        case "'": return "'"
        case "\u{201C}": return "\u{201D}" // “ -> ”
        case "\u{2018}": return "\u{2019}" // ‘ -> ’
        default: return nil
        }
    }

    private static func readQuotedString(
        in line: String,
        from idx: inout String.Index,
        closing: Character
    ) -> String {
        var out = ""
        while idx < line.endIndex {
            let ch = line[idx]
            if ch == "\\" {
                let next = line.index(after: idx)
                if next < line.endIndex {
                    let esc = line[next]
                    switch esc {
                    case "n": out.append("\n")
                    case "t": out.append("\t")
                    case "r": out.append("\r")
                    case "\\": out.append("\\")
                    case "\"": out.append("\"")
                    case "'": out.append("'")
                    default: out.append(esc)
                    }
                    idx = line.index(after: next)
                    continue
                }
            }
            if ch == closing || (closing == "\u{201D}" && ch == "\"") || (closing == "\u{2019}" && ch == "'") {
                idx = line.index(after: idx)
                break
            }
            out.append(ch)
            idx = line.index(after: idx)
        }
        return out
    }

    private static func splitFlags(_ tokens: [Token], recognizedKeys: Set<String>) -> ParsedArgs {
        var positionals: [Token] = []
        var flags: [String: String] = [:]

        for tok in tokens {
            if !tok.wasQuoted, let eq = tok.text.firstIndex(of: "=") {
                let key = String(tok.text[..<eq]).lowercased()
                let value = String(tok.text[tok.text.index(after: eq)...])
                if recognizedKeys.contains(key) {
                    flags[key] = value
                    continue
                }
            }
            positionals.append(tok)
        }
        return ParsedArgs(positionals: positionals, flags: flags)
    }

    private static func extractTextPayload(rawLine: String, verb: String, tailTokens: [Token]) -> String {
        if tailTokens.isEmpty { return "" }
        if tailTokens.count == 1 && tailTokens[0].wasQuoted {
            return tailTokens[0].text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if tailTokens.allSatisfy(\.wasQuoted) {
            return tailTokens.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let remainder = rawLine.dropFirst(verb.count).trimmingCharacters(in: .whitespaces)
        return remainder.replacingOccurrences(of: "\\n", with: "\n")
    }

    private static func parseElementID(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("#") {
            return Int(trimmed.dropFirst())
        }
        return nil
    }

    private static func parseCoordPair(_ raw: String) -> (x: Double, y: Double)? {
        let cleaned = raw.trimmingCharacters(in: CharacterSet(charactersIn: "()[] "))
        let parts = cleaned.split(separator: ",")
        guard parts.count == 2,
              let x = Double(parts[0].trimmingCharacters(in: .whitespaces)),
              let y = Double(parts[1].trimmingCharacters(in: .whitespaces)) else {
            return nil
        }
        return (x, y)
    }

    private static func parseModifierList(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0 == "+" || $0 == "," })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }

    private static func parseBool(_ raw: String) -> Bool? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "on": return true
        case "0", "false", "no", "off": return false
        default: return nil
        }
    }

    private static func makeTool(
        rawLine: String,
        verb: String,
        toolName: String,
        args: [String: Any]
    ) -> SkydiveWireCommand {
        let jsonData = (try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys])) ?? Data("{}".utf8)
        let jsonStr = String(data: jsonData, encoding: .utf8) ?? "{}"
        return .tool(rawLine: rawLine, verb: verb, toolName: toolName, argumentsJSON: jsonStr)
    }
}

/// Prompt spec & wire result formatting helpers for `Skydive-Wire v1`.
public enum SkydiveWire {
    /// Crisp ~350-token line-DSL specification replacing the 22-tool JSON schema in `.wire` mode.
    public static func wireSystemPromptSection() -> String {
        """
        [SKYDIVE-WIRE v1 PROTOCOL]
        Output ONE command per line — no JSON, no markdown fences, no commentary outside `say`.
        Commands execute immediately as each newline streams.

        VERBS:
        - click 610 420 | click 0.5 0.25 | click #12   (optional: button=right count=2 mod=cmd+shift)
        - double_click <x y|#id> | right_click <x y|#id>
        - type "text" [submit=true] | type_submit "text"
        - hotkey cmd+e | press return [repeat=2]
        - scroll dy=-400 [dx=0 at=610,420] | scroll 0 -400
        - drag x1 y1 x2 y2
        - open_app "Microsoft Teams"   (Fail-Open: if installed=false, switch to a running browser or open web app via open_url)
        - open_url "https://..."
        - wait 250   (milliseconds; 50–3000)
        - see_screen   (capture a fresh 1600px high-detail full-screen screenshot without acting)
        - zoom x y w h   (capture a 1600px high-detail cropped ROI around x y w h — normalized 0–1 or image pixels; next click maps directly onto the zoomed image)
        - inspect_ui ["App"]
        - highlight #12 | highlight x y w h caption="..." | clear_annotations
        - say "面向用户的简短中文回复"   (HUD text only, never spoken; when listing multiple items such as meetings, todos, search results, or steps, use `\n` line breaks and one `- ` bullet per item inside the quotes, e.g. `say "本周三（12月23日）会议：\n- **11:00–11:25** bi-day voice agent dev sync\n- **14:05–15:00** AI Productivity Series - MAI"`)
        - done ["完成总结"]   (MUST end turn when no more actions are needed)

        RULES:
        - Prefer `hotkey`, direct native pixel/normalized `click x y`, or `inspect_ui` + `click #id`.
        - Every action and `wait` already attaches a fresh post-action screenshot — NEVER emit `see_screen` immediately after `open_app`, `wait`, or another action.
        - For overview queries (calendars, lists, tables), read directly from the full-screen or `zoom` screenshot; only click individual items when essential titles or times are truncated, and do not waste turns clicking blank space to dismiss popovers between items.
        - NEVER emit `done` in the same response as `see_screen`, `zoom`, or `inspect_ui` — inspect the returned result and screenshot first before deciding.
        - Never emit `done` in the same response if you still need to inspect the `[WIRE_RESULTS]` screenshot.
        - Post-click screenshots show a RED CROSSHAIR reticle at where the last click landed plus `landed_on` AX feedback; if it missed, self-correct on the next turn.
        """
    }

    /// Formats compact execution results for the single continuation user turn in `.wire` mode.
    public static func formatWireResultsMessage(
        results: [(rawLine: String, toolName: String, ok: Bool, summaryJSON: String)],
        hasScreenshot: Bool,
        screenshotCaption: String? = nil
    ) -> String {
        var lines: [String] = ["[WIRE_RESULTS]"]
        for (idx, item) in results.enumerated() {
            let status = item.ok ? "OK" : "ERR"
            lines.append("\(idx + 1). [\(status)] \(item.rawLine) (\(item.toolName)) -> \(item.summaryJSON)")
        }
        if hasScreenshot {
            if let caption = screenshotCaption, !caption.isEmpty {
                lines.append(caption)
            } else {
                lines.append("Latest settled desktop screenshot is attached. If a red crosshair appears, it marks where the last click/drag landed.")
            }
        }
        lines.append("Emit next Skydive-Wire commands, or `say \"...\"` + `done` if the task is finished.")
        return lines.joined(separator: "\n")
    }
}
