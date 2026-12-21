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

        case "hover", "move":
            return parseHover(verb: verb, rawLine: cleaned, tailTokens: tailTokens)

        case "type", "type_submit", "type_text":
            return parseType(verb: verb, rawLine: cleaned, tailTokens: tailTokens)

        case "read_clipboard":
            return makeTool(rawLine: cleaned, verb: "read_clipboard", toolName: "read_clipboard", args: [:])

        case "write_clipboard":
            return parseWriteClipboard(rawLine: cleaned, tailTokens: tailTokens)

        case "hotkey", "press", "press_keys":
            return parseHotkey(verb: verb, rawLine: cleaned, tailTokens: tailTokens)

        case "scroll":
            return parseScroll(rawLine: cleaned, tailTokens: tailTokens)

        case "drag":
            return parseDrag(rawLine: cleaned, tailTokens: tailTokens)

        case "open_app":
            return parseOpenApp(rawLine: cleaned, tailTokens: tailTokens)

        case "open_url":
            return parseOpenURL(rawLine: cleaned, tailTokens: tailTokens)

        case "list_windows":
            return parseListWindows(rawLine: cleaned, tailTokens: tailTokens)

        case "focus_window":
            return parseFocusWindow(rawLine: cleaned, tailTokens: tailTokens)

        case "wait":
            return parseWait(rawLine: cleaned, tailTokens: tailTokens)

        case "see_screen":
            return makeTool(rawLine: cleaned, verb: "see_screen", toolName: "see_screen", args: [:])

        case "recall_screen":
            return parseRecallScreen(rawLine: cleaned, tailTokens: tailTokens)

        case "zoom":
            return parseZoom(rawLine: cleaned, tailTokens: tailTokens)

        case "inspect_ui":
            return parseInspectUI(rawLine: cleaned, tailTokens: tailTokens)

        case "read_memory":
            return parseReadMemory(rawLine: cleaned, tailTokens: tailTokens)

        case "patch_memory":
            return parsePatchMemory(rawLine: cleaned, tailTokens: tailTokens)

        case "task_create":
            return parseTaskCreate(rawLine: cleaned, tailTokens: tailTokens)

        case "task_update":
            return parseTaskUpdate(rawLine: cleaned, tailTokens: tailTokens)

        case "task_complete":
            return parseTaskComplete(rawLine: cleaned, tailTokens: tailTokens)

        case "task_list":
            return parseTaskList(rawLine: cleaned, tailTokens: tailTokens)

        case "highlight":
            return parseHighlight(rawLine: cleaned, tailTokens: tailTokens)

        case "draw_shape":
            return parseDrawShape(rawLine: cleaned, tailTokens: tailTokens)

        case "scale_shapes", "resize_shapes", "transform_shapes":
            return parseScaleShapes(verb: verb, rawLine: cleaned, tailTokens: tailTokens)

        case "clear_annotations":
            return makeTool(rawLine: cleaned, verb: "clear_annotations", toolName: "clear_annotations", args: [:])

        case "clear_highlights":
            return makeTool(rawLine: cleaned, verb: "clear_highlights", toolName: "clear_highlights", args: [:])

        case "clear_shapes":
            return makeTool(rawLine: cleaned, verb: "clear_shapes", toolName: "clear_shapes", args: [:])

        case "undo_shape":
            return makeTool(rawLine: cleaned, verb: "undo_shape", toolName: "undo_shape", args: [:])

        case "clear_cards":
            return makeTool(rawLine: cleaned, verb: "clear_cards", toolName: "clear_cards", args: [:])

        case "show_card":
            return parseShowCard(rawLine: cleaned, tailTokens: tailTokens)

        case "style_answer":
            return parseStyleAnswer(rawLine: cleaned, tailTokens: tailTokens)

        case "say":
            return parseSay(rawLine: cleaned, verb: first.text, tailTokens: tailTokens)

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
            "button", "count", "clicks", "mod", "mods", "modifiers", "id", "element_id", "x", "y", "label"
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
        if let rawLabel = parsed.flags["label"], !rawLabel.isEmpty {
            args["label"] = rawLabel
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

    private static func parseHover(verb: String, rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["id", "element_id", "x", "y"])
        var args: [String: Any] = [:]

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
        return makeTool(rawLine: rawLine, verb: verb, toolName: "hover", args: args)
    }

    private static func parseWriteClipboard(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["text"])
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
        return makeTool(rawLine: rawLine, verb: "write_clipboard", toolName: "write_clipboard", args: ["text": text])
    }

    private static func parseListWindows(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["app"])
        var args: [String: Any] = [:]
        if let app = parsed.flags["app"], !app.isEmpty {
            args["app"] = app
        } else if !parsed.positionals.isEmpty {
            let app = parsed.positionals.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if !app.isEmpty {
                args["app"] = app
            }
        }
        return makeTool(rawLine: rawLine, verb: "list_windows", toolName: "list_windows", args: args)
    }

    private static func parseFocusWindow(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["app", "name", "title", "index"])
        var args: [String: Any] = [:]
        if let title = parsed.flags["title"], !title.isEmpty {
            args["title"] = title
        }
        if let rawIndex = parsed.flags["index"], let idx = Int(rawIndex), idx >= 0 {
            args["index"] = idx
        }
        if let explicitApp = parsed.flags["app"] ?? parsed.flags["name"], !explicitApp.isEmpty {
            args["app"] = explicitApp
        } else if !parsed.positionals.isEmpty {
            let appName = parsed.positionals.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if !appName.isEmpty {
                args["app"] = appName
            }
        }
        guard (args["app"] as? String)?.isEmpty == false else { return nil }
        return makeTool(rawLine: rawLine, verb: "focus_window", toolName: "focus_window", args: args)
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
        let parsed = splitFlags(tailTokens, recognizedKeys: ["app", "limit", "mode"])
        var args: [String: Any] = [:]
        if let limit = parsed.flags["limit"].flatMap(Int.init) {
            args["limit"] = max(20, min(180, limit))
        }
        if let mode = parsed.flags["mode"]?.lowercased(), ["auto", "full", "diff"].contains(mode) {
            args["mode"] = mode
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

    private static func parsePatchMemory(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["patch", "file", "path", "content", "text", "mode"])
        var args: [String: Any] = [:]

        if let patch = parsed.flags["patch"], !patch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args["patch"] = patch
            return makeTool(rawLine: rawLine, verb: "patch_memory", toolName: "patch_memory", args: args)
        }

        let file = (parsed.flags["file"] ?? parsed.flags["path"] ?? parsed.positionals.first?.text ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let content: String? = parsed.flags["content"]
            ?? parsed.flags["text"]
            ?? (parsed.positionals.count >= 2 ? parsed.positionals.dropFirst().map(\.text).joined(separator: " ") : nil)

        guard !file.isEmpty, let content else { return nil }
        args["file"] = file
        args["content"] = content
        if let mode = parsed.flags["mode"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           ["append", "replace"].contains(mode) {
            args["mode"] = mode
        }
        return makeTool(rawLine: rawLine, verb: "patch_memory", toolName: "patch_memory", args: args)
    }

    private static func parseTaskCreate(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: [
            "title", "description", "desc", "state", "preempt_current", "preempt", "pending_input_prompt", "prompt"
        ])
        let title = (parsed.flags["title"] ?? parsed.positionals.map(\.text).joined(separator: " "))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }

        var args: [String: Any] = ["title": title]
        if let desc = parsed.flags["description"] ?? parsed.flags["desc"], !desc.isEmpty {
            args["description"] = desc
        }
        if let state = parsed.flags["state"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !state.isEmpty {
            args["state"] = state
        }
        if let rawPreempt = parsed.flags["preempt_current"] ?? parsed.flags["preempt"], let b = parseBool(rawPreempt) {
            args["preempt_current"] = b
        }
        if let pendingPrompt = parsed.flags["pending_input_prompt"] ?? parsed.flags["prompt"], !pendingPrompt.isEmpty {
            args["pending_input_prompt"] = pendingPrompt
        }
        return makeTool(rawLine: rawLine, verb: "task_create", toolName: "task_create", args: args)
    }

    private static func parseTaskUpdate(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: [
            "task_id", "id", "state", "description", "desc", "pending_input_prompt", "prompt", "reason", "preempt_current", "preempt"
        ])
        var args: [String: Any] = [:]

        let rawID = parsed.flags["task_id"] ?? parsed.flags["id"] ?? parsed.positionals.first?.text
        guard let rawID, let taskID = parseTaskID(rawID) else { return nil }
        args["task_id"] = taskID

        if let state = parsed.flags["state"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !state.isEmpty {
            args["state"] = state
        }
        if let desc = parsed.flags["description"] ?? parsed.flags["desc"], !desc.isEmpty {
            args["description"] = desc
        }
        if let pendingPrompt = parsed.flags["pending_input_prompt"] ?? parsed.flags["prompt"], !pendingPrompt.isEmpty {
            args["pending_input_prompt"] = pendingPrompt
        }
        if let reason = parsed.flags["reason"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !reason.isEmpty {
            args["reason"] = reason
        }
        if let rawPreempt = parsed.flags["preempt_current"] ?? parsed.flags["preempt"], let b = parseBool(rawPreempt) {
            args["preempt_current"] = b
        }
        return makeTool(rawLine: rawLine, verb: "task_update", toolName: "task_update", args: args)
    }

    private static func parseTaskComplete(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["task_id", "id", "state", "summary", "reason"])
        var args: [String: Any] = [:]

        var remaining = parsed.positionals
        if let explicitID = parsed.flags["task_id"] ?? parsed.flags["id"], let id = parseTaskID(explicitID) {
            args["task_id"] = id
        } else if let first = remaining.first, !first.wasQuoted, let id = parseTaskID(first.text) {
            args["task_id"] = id
            remaining.removeFirst()
        }

        if let state = parsed.flags["state"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !state.isEmpty {
            args["state"] = state
        } else if let first = remaining.first, !first.wasQuoted,
                  ["done", "failed", "cancelled", "canceled"].contains(first.text.lowercased()) {
            args["state"] = first.text.lowercased() == "canceled" ? "cancelled" : first.text.lowercased()
            remaining.removeFirst()
        }

        if let summary = parsed.flags["summary"], !summary.isEmpty {
            args["summary"] = summary
        } else if !remaining.isEmpty {
            let text = remaining.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                args["summary"] = text
            }
        }

        if let reason = parsed.flags["reason"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !reason.isEmpty {
            args["reason"] = reason
        }
        return makeTool(rawLine: rawLine, verb: "task_complete", toolName: "task_complete", args: args)
    }

    private static func parseDrawShape(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: [
            "shape", "kind", "color", "line_width", "fill", "fill_opacity",
            "coordinate_space", "space", "position", "pos",
            "x", "y", "center_x", "center_y", "radius", "r", "width", "w", "height", "h",
            "x1", "y1", "x2", "y2", "from_x", "from_y", "to_x", "to_y", "start_x", "start_y", "end_x", "end_y",
            "from", "to", "points", "closed", "smooth",
            "label", "caption", "duration", "clear_existing", "clear"
        ])
        var args: [String: Any] = [:]

        var remaining = parsed.positionals
        let rawShape: String?
        if let explicit = parsed.flags["shape"] ?? parsed.flags["kind"], !explicit.isEmpty {
            rawShape = explicit
        } else if let first = remaining.first, !first.wasQuoted, DrawnShapeKind.parse(first.text) != nil {
            rawShape = first.text
            remaining.removeFirst()
        } else {
            rawShape = nil
        }
        if let rawShape {
            args["shape"] = rawShape
        }

        if let color = parsed.flags["color"], !color.isEmpty {
            args["color"] = color
        }
        if let space = parsed.flags["coordinate_space"] ?? parsed.flags["space"], !space.isEmpty {
            args["coordinate_space"] = space
        }
        if let pos = parsed.flags["position"] ?? parsed.flags["pos"], !pos.isEmpty {
            args["position"] = pos
        }
        if let label = parsed.flags["label"] ?? parsed.flags["caption"], !label.isEmpty {
            args["label"] = label
        }
        if let points = parsed.flags["points"], !points.isEmpty {
            args["points"] = points
        }

        let numericKeys: [(String, String)] = [
            ("line_width", "line_width"),
            ("fill_opacity", "fill_opacity"),
            ("duration", "duration"),
            ("x", "x"), ("y", "y"),
            ("center_x", "center_x"), ("center_y", "center_y"),
            ("radius", "radius"), ("r", "radius"),
            ("width", "width"), ("w", "width"),
            ("height", "height"), ("h", "height"),
            ("x1", "x1"), ("y1", "y1"), ("x2", "x2"), ("y2", "y2"),
            ("from_x", "from_x"), ("from_y", "from_y"),
            ("to_x", "to_x"), ("to_y", "to_y"),
            ("start_x", "start_x"), ("start_y", "start_y"),
            ("end_x", "end_x"), ("end_y", "end_y")
        ]
        for (flagKey, argKey) in numericKeys {
            if let rawVal = parsed.flags[flagKey], let num = Double(rawVal), num.isFinite {
                args[argKey] = num
            }
        }

        if let fromRaw = parsed.flags["from"], let p1 = parseCoordPair(fromRaw) {
            args["x1"] = p1.x
            args["y1"] = p1.y
        }
        if let toRaw = parsed.flags["to"], let p2 = parseCoordPair(toRaw) {
            args["x2"] = p2.x
            args["y2"] = p2.y
        }

        if let rawFill = parsed.flags["fill"], let b = parseBool(rawFill) {
            args["fill"] = b
        }
        if let rawClosed = parsed.flags["closed"], let b = parseBool(rawClosed) {
            args["closed"] = b
        }
        if let rawSmooth = parsed.flags["smooth"], let b = parseBool(rawSmooth) {
            args["smooth"] = b
        }
        if let rawClear = parsed.flags["clear_existing"] ?? parsed.flags["clear"], let b = parseBool(rawClear) {
            args["clear_existing"] = b
        }

        // Ergonomic positional coordinates after shape kind.
        if let kind = rawShape.flatMap(DrawnShapeKind.parse), !remaining.isEmpty {
            let nums = remaining.compactMap { tok -> Double? in
                guard !tok.wasQuoted, let v = Double(tok.text), v.isFinite else { return nil }
                return v
            }
            switch kind {
            case .circle:
                if args["x"] == nil && args["y"] == nil && nums.count >= 2 {
                    args["x"] = nums[0]
                    args["y"] = nums[1]
                    if args["radius"] == nil && nums.count >= 3 {
                        args["radius"] = nums[2]
                    }
                }
            case .rect:
                if args["x"] == nil && args["y"] == nil && nums.count >= 4 {
                    args["x"] = nums[0]
                    args["y"] = nums[1]
                    args["width"] = nums[2]
                    args["height"] = nums[3]
                }
            case .arrow, .line:
                if args["x1"] == nil && args["y1"] == nil && nums.count >= 4 {
                    args["x1"] = nums[0]
                    args["y1"] = nums[1]
                    args["x2"] = nums[2]
                    args["y2"] = nums[3]
                }
            case .polyline:
                if args["points"] == nil, let first = remaining.first, first.text.contains(",") {
                    args["points"] = first.text
                }
            }
        }

        let isClearOnly = (args["clear_existing"] as? Bool) == true
        guard args["shape"] != nil || isClearOnly else { return nil }
        return makeTool(rawLine: rawLine, verb: "draw_shape", toolName: "draw_shape", args: args)
    }

    private static func parseScaleNumber(_ raw: String) -> Double? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleaned.hasSuffix("x") || cleaned.hasSuffix("×") {
            cleaned = String(cleaned.dropLast()).trimmingCharacters(in: .whitespaces)
        }
        guard let v = Double(cleaned), v.isFinite else { return nil }
        return v
    }

    private static func parseScaleShapes(verb: String, rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["factor", "scale", "dx", "dy", "x", "y"])
        var args: [String: Any] = [:]

        var remainingNumbers: [Double] = []
        for tok in parsed.positionals {
            if let num = parseScaleNumber(tok.text) {
                remainingNumbers.append(num)
            }
        }

        var factorVal = (parsed.flags["factor"] ?? parsed.flags["scale"]).flatMap(parseScaleNumber)
        var posIdx = 0
        if factorVal == nil, posIdx < remainingNumbers.count {
            factorVal = remainingNumbers[posIdx]
            posIdx += 1
        }

        var dxVal = (parsed.flags["dx"] ?? parsed.flags["x"]).flatMap(Double.init)
        var dyVal = (parsed.flags["dy"] ?? parsed.flags["y"]).flatMap(Double.init)
        if dxVal == nil, posIdx < remainingNumbers.count {
            dxVal = remainingNumbers[posIdx]
            posIdx += 1
        }
        if dyVal == nil, posIdx < remainingNumbers.count {
            dyVal = remainingNumbers[posIdx]
        }

        guard factorVal != nil || dxVal != nil || dyVal != nil else { return nil }
        let clampedFactor = min(ShapeGroupScaler.maxFactor, max(ShapeGroupScaler.minFactor, factorVal ?? 1.0))
        args["factor"] = clampedFactor
        if let dxVal, dxVal.isFinite {
            args["dx"] = dxVal
        }
        if let dyVal, dyVal.isFinite {
            args["dy"] = dyVal
        }
        return makeTool(rawLine: rawLine, verb: verb, toolName: "scale_shapes", args: args)
    }

    private static func parseStyleAnswer(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["color", "size", "scale", "bold", "reset", "text"])
        var args: [String: Any] = [:]

        if let color = parsed.flags["color"], !color.isEmpty {
            args["color"] = color
        }
        if let size = parsed.flags["size"], !size.isEmpty {
            args["size"] = size
        }
        if let scale = parsed.flags["scale"].flatMap(parseScaleNumber), scale > 0 {
            args["scale"] = min(4.0, max(0.25, scale))
        }
        if let bold = parsed.flags["bold"].flatMap(parseBool) {
            args["bold"] = bold
        }
        if let reset = parsed.flags["reset"].flatMap(parseBool) {
            args["reset"] = reset
        }
        if let text = parsed.flags["text"]?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            args["text"] = text.replacingOccurrences(of: "\\n", with: "\n")
        }

        for tok in parsed.positionals {
            if tok.wasQuoted {
                let cleaned = tok.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty, args["text"] == nil {
                    args["text"] = cleaned
                }
                continue
            }
            let lower = tok.text.lowercased()
            if lower == "reset" {
                args["reset"] = true
            } else if lower == "bold" {
                args["bold"] = true
            } else if args["color"] == nil, AnswerStyleResolver.normalizeColor(tok.text).recognized {
                args["color"] = tok.text
            } else if args["size"] == nil, AnswerStyleResolver.parseFontSize(tok.text) != nil {
                args["size"] = tok.text
            }
        }

        guard !args.isEmpty else { return nil }
        return makeTool(rawLine: rawLine, verb: "style_answer", toolName: "style_answer", args: args)
    }

    private static func parseSay(rawLine: String, verb: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let styleKeys: Set<String> = ["color", "size", "scale", "bold", "reset"]
        var trailingFlags: [String: String] = [:]
        var splitIndex = tailTokens.count

        while splitIndex > 0 {
            let tok = tailTokens[splitIndex - 1]
            guard !tok.wasQuoted, let eq = tok.text.firstIndex(of: "=") else { break }
            let key = String(tok.text[..<eq]).lowercased()
            guard styleKeys.contains(key) else { break }
            let value = String(tok.text[tok.text.index(after: eq)...])
            if !value.isEmpty {
                trailingFlags[key] = value
            }
            splitIndex -= 1
        }

        guard !trailingFlags.isEmpty else {
            let text = extractTextPayload(rawLine: rawLine, verb: verb, tailTokens: tailTokens)
            return text.isEmpty ? nil : .say(text)
        }

        let textTokens = Array(tailTokens[..<splitIndex])
        let text: String
        if textTokens.count == 1 && textTokens[0].wasQuoted {
            text = textTokens[0].text.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            text = textTokens
                .map(\.text)
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\\n", with: "\n")
        }

        var args: [String: Any] = [:]
        if !text.isEmpty {
            args["text"] = text
        }
        if let color = trailingFlags["color"] {
            args["color"] = color
        }
        if let size = trailingFlags["size"] {
            args["size"] = size
        }
        if let scale = trailingFlags["scale"].flatMap(parseScaleNumber), scale > 0 {
            args["scale"] = min(4.0, max(0.25, scale))
        }
        if let bold = trailingFlags["bold"].flatMap(parseBool) {
            args["bold"] = bold
        }
        if let reset = trailingFlags["reset"].flatMap(parseBool) {
            args["reset"] = reset
        }
        guard !args.isEmpty else { return nil }
        return makeTool(rawLine: rawLine, verb: "say", toolName: "style_answer", args: args)
    }

    private static func parseTaskID(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("#") {
            return Int(trimmed.dropFirst())
        }
        return Int(trimmed)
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

    private static func parseRecallScreen(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["mode", "filter", "seqs", "last", "start", "end"])
        let pos = parsed.positionals
        var args: [String: Any] = [:]

        // Explicit flag shortcuts
        if let lastFlag = parsed.flags["last"], let secs = ScreenHistoryArchive.parseDurationSeconds(lastFlag) {
            args["mode"] = "last"
            args["seconds"] = secs
            let filter = parsed.flags["filter"] ?? pos.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if !filter.isEmpty { args["filter"] = filter }
            return makeTool(rawLine: rawLine, verb: "recall_screen", toolName: "recall_screen", args: args)
        }
        if let startFlag = parsed.flags["start"], let endFlag = parsed.flags["end"],
           let startNorm = ScreenHistoryArchive.normalizeClockBound(startFlag, isEnd: false),
           let endNorm = ScreenHistoryArchive.normalizeClockBound(endFlag, isEnd: true) {
            args["mode"] = "range"
            args["start"] = startNorm
            args["end"] = endNorm
            let filter = parsed.flags["filter"] ?? pos.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if !filter.isEmpty { args["filter"] = filter }
            return makeTool(rawLine: rawLine, verb: "recall_screen", toolName: "recall_screen", args: args)
        }
        if let seqsFlag = parsed.flags["seqs"] {
            let parsedSeqs = parseRecallSeqTokens(seqsFlag.split(separator: ",").map(String.init))
            if !parsedSeqs.isEmpty {
                args["mode"] = "frames"
                args["seqs"] = parsedSeqs
                return makeTool(rawLine: rawLine, verb: "recall_screen", toolName: "recall_screen", args: args)
            }
        }

        // No positional args -> list all
        guard let first = pos.first else {
            args["mode"] = parsed.flags["mode"] ?? "list"
            if let f = parsed.flags["filter"], !f.isEmpty { args["filter"] = f }
            return makeTool(rawLine: rawLine, verb: "recall_screen", toolName: "recall_screen", args: args)
        }

        let headLower = first.text.lowercased()

        // 1. `recall_screen list [filter...]`
        if !first.wasQuoted && headLower == "list" {
            args["mode"] = "list"
            let filter = parsed.flags["filter"]
                ?? pos.dropFirst().map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if !filter.isEmpty { args["filter"] = filter }
            return makeTool(rawLine: rawLine, verb: "recall_screen", toolName: "recall_screen", args: args)
        }

        // 2. `recall_screen last 10m [filter...]` (also handles `last 10 m [filter...]`)
        if !first.wasQuoted && headLower == "last" {
            guard pos.count >= 2 else { return nil }
            var secs = ScreenHistoryArchive.parseDurationSeconds(pos[1].text)
            var filterStartIdx = 2
            if secs == nil, pos.count >= 3,
               let combined = ScreenHistoryArchive.parseDurationSeconds(pos[1].text + pos[2].text) {
                secs = combined
                filterStartIdx = 3
            }
            guard let resolvedSecs = secs else { return nil }
            args["mode"] = "last"
            args["seconds"] = resolvedSecs
            let filter = parsed.flags["filter"]
                ?? pos.dropFirst(filterStartIdx).map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if !filter.isEmpty { args["filter"] = filter }
            return makeTool(rawLine: rawLine, verb: "recall_screen", toolName: "recall_screen", args: args)
        }

        // 3. `recall_screen HH:MM:SS HH:MM:SS [filter...]` (also accepts `HH:MM HH:MM`)
        if pos.count >= 2,
           let startNorm = ScreenHistoryArchive.normalizeClockBound(pos[0].text, isEnd: false),
           let endNorm = ScreenHistoryArchive.normalizeClockBound(pos[1].text, isEnd: true) {
            args["mode"] = "range"
            args["start"] = startNorm
            args["end"] = endNorm
            let filter = parsed.flags["filter"]
                ?? pos.dropFirst(2).map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if !filter.isEmpty { args["filter"] = filter }
            return makeTool(rawLine: rawLine, verb: "recall_screen", toolName: "recall_screen", args: args)
        }

        // 4. `recall_screen #3 #4 #5` or `recall_screen 3-6` or `recall_screen #3-#6`
        let seqs = parseRecallSeqTokens(pos.map(\.text))
        if !seqs.isEmpty {
            args["mode"] = "frames"
            args["seqs"] = seqs
            return makeTool(rawLine: rawLine, verb: "recall_screen", toolName: "recall_screen", args: args)
        }

        // Fallback: treat unparsed words as `list <filter>` so typos still return a helpful index
        args["mode"] = "list"
        let filter = pos.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if !filter.isEmpty { args["filter"] = filter }
        return makeTool(rawLine: rawLine, verb: "recall_screen", toolName: "recall_screen", args: args)
    }

    /// Parses `#3`, `4`, `3-6`, `#3-#6`, `3,4,5` into sorted unique positive frame numbers.
    private static func parseRecallSeqTokens(_ tokens: [String]) -> [Int] {
        var result: [Int] = []
        var seen = Set<Int>()

        for rawToken in tokens {
            for piece in rawToken.split(separator: ",") {
                let s = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !s.isEmpty else { continue }
                if let dashIdx = s.firstIndex(of: "-"), dashIdx > s.startIndex, dashIdx < s.index(before: s.endIndex) {
                    let leftStr = String(s[..<dashIdx]).trimmingCharacters(in: CharacterSet(charactersIn: "# "))
                    let rightStr = String(s[s.index(after: dashIdx)...]).trimmingCharacters(in: CharacterSet(charactersIn: "# "))
                    guard let lo = Int(leftStr), let hi = Int(rightStr), lo > 0, hi >= lo else { return [] }
                    let clampedHi = min(hi, lo + 200)
                    for n in lo...clampedHi where seen.insert(n).inserted {
                        result.append(n)
                    }
                } else {
                    let cleaned = s.hasPrefix("#") ? String(s.dropFirst()) : s
                    guard let n = Int(cleaned), n > 0 else { return [] }
                    if seen.insert(n).inserted {
                        result.append(n)
                    }
                }
            }
        }
        return result.sorted()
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
    /// Complete set of executor tool names reachable via `SkydiveWireStreamParser`.
    /// Must stay 100% aligned with `AgentSession.supportedToolNames`.
    public static let supportedToolNames: Set<String> = [
        "see_screen", "recall_screen", "zoom", "inspect_ui",
        "click", "hover", "type_text", "press_keys", "scroll", "drag",
        "read_clipboard", "write_clipboard",
        "open_app", "open_url", "list_windows", "focus_window", "wait",
        "show_card", "clear_cards", "style_answer",
        "highlight", "clear_highlights", "clear_annotations",
        "draw_shape", "scale_shapes", "undo_shape", "clear_shapes",
        "read_memory", "patch_memory",
        "task_create", "task_update", "task_complete", "task_list"
    ]

    /// Crisp line-DSL specification covering all 33 executor tools in `.wire` mode.
    public static func wireSystemPromptSection() -> String {
        """
        [SKYDIVE-WIRE v1 PROTOCOL]
        Output ONE command per line — no JSON, no markdown fences, no commentary outside `say`.
        Commands execute immediately as each newline streams.

        VERBS:
        - click 610 420 | click 0.5 0.25 | click #12   (optional: button=right count=2 mod=cmd+shift)
        - double_click <x y|#id> | right_click <x y|#id>
        - hover 610 420 | hover 0.5 0.25 | hover #12   (alias: `move`; moves pointer without clicking to reveal hover menus, tooltips, or hover buttons)
        - type "text" [submit=true] | type_submit "text"
        - read_clipboard   (reads current macOS clipboard text cleanly without typing)
        - write_clipboard "text"   (writes long text, code, or Chinese/Unicode cleanly to macOS clipboard before `hotkey cmd+v`)
        - hotkey cmd+e | press return [repeat=2]
        - scroll dy=400 [dx=0 at=610,420] | scroll 0 400   (dy > 0 scrolls down, dy < 0 scrolls up; dx > 0 right, dx < 0 left)
        - drag x1 y1 x2 y2
        - open_app "Microsoft Teams"   (Fail-Open: if installed=false, switch to a running browser or open web app via open_url)
        - open_url "https://..."
        - list_windows ["App"]   (enumerates visible windows with app name, title, bounds, and frontmost flag)
        - focus_window "App" [title="substring" index=0]   (activates app and raises a specific window)
        - wait 250   (milliseconds; 50–3000)
        - see_screen   (capture a fresh 1600px high-detail full-screen screenshot without acting)
        - recall_screen list [filter] | recall_screen #3 #4 | recall_screen 3-6 | recall_screen last 10m [filter] | recall_screen HH:MM:SS HH:MM:SS [filter]   (zero-disturbance historical screen recall: fetches up to 4 evenly-sampled archived screenshots from earlier in this session without switching apps or moving the mouse)
        - zoom x y w h   (capture a 1600px high-detail cropped ROI around x y w h — normalized 0–1 or image pixels; next click maps directly onto the zoomed image)
        - inspect_ui ["App"]
        - draw_shape circle x y radius [color=red line_width=4 fill_opacity=0.15 label="..." duration=0 clear_existing=false]
        - draw_shape rect x y w h [color=blue ...] | draw_shape arrow x1 y1 x2 y2 [color=cyan ...] | draw_shape line x1 y1 x2 y2 [color=green ...]
        - draw_shape polyline points="0.4,0.5;0.5,0.35;0.6,0.5" [closed=true smooth=true color=pink fill_opacity=0.25 line_width=4 label="..."]   (renders smooth curves with live stroke-by-stroke animation on the desktop ink canvas; use draw_shape whenever asked to draw shapes, curves, diagrams, or artwork on screen — never substitute an emoji reply; prefer uncluttered/open areas of the screen when drawing creative sketches)
        - scale_shapes <factor> [dx=<norm> dy=<norm>]   (aliases: `resize_shapes`, `transform_shapes`; uniformly scales all currently drawn canvas shapes in place around their group center, factor 0.25–4.0, optionally shifting by normalized dx/dy with a brief selection marquee)
        - undo_shape | clear_shapes | highlight #12 | highlight x y w h caption="..." | clear_highlights | clear_annotations
        - show_card title="..." body="..." [badge="INSIGHT"] | clear_cards
        - style_answer [color=red|orange|yellow|amber|green|cyan|blue|purple|pink|white|black|#RRGGBB] [size=small|normal|medium|large|xlarge|12..72] [scale=0.25..4.0] [bold=true|false] [reset=true] [text="..."]   (updates the floating answer pill in place without clearing canvas drawings; preserves existing text and unmodified style attributes)
        - read_memory [notes.md|memory.md|preferences.md]
        - patch_memory file=notes.md content="..." [mode=append|replace] | patch_memory patch="*** Begin Patch\\n...\\n*** End Patch"
        - task_create "标题" [state=active|queued|waiting_input description="..." pending_input_prompt="..." preempt_current=true]
        - task_update <task_id> [state=active|queued|waiting_input description="..." pending_input_prompt="..." reason=...]
        - task_complete [<task_id>] [state=done|failed|cancelled summary="..." reason=...]
        - task_list [include_completed=true]
        - say "面向用户的简短中文回复" [color=... size=... bold=true]   (floating HUD pill only, never spoken; when listing multiple items such as meetings, todos, search results, or steps, use `\n` line breaks and one `- ` bullet per item inside the quotes, e.g. `say "本周三（12月23日）会议：\n- **11:00–11:25** bi-day voice agent dev sync\n- **14:05–15:00** AI Productivity Series - MAI"`)
        - done ["完成总结"]   (FINAL task termination ONLY — NEVER use `done` to end an intermediate action batch)

        RULES:
        - FLOATING HUD & CANVAS OVERLAYS: Your `say` answer pill and `draw_shape` canvas drawings float directly over the user's screen and are excluded from screenshots (the user message includes `[Visible floating answer on screen: ...]` / `[Visible canvas drawings: ...]` when present). When the user says "把这行字变红 / 变大 / 放大 / 换颜色 / 加粗" (recolor, resize, or restyle that displayed text), NEVER ask them to select text in another app — immediately emit `style_answer` (e.g., `style_answer color=red`, `style_answer size=36`, or `style_answer scale=1.8`) + `done` (do NOT emit a redundant `say` unless changing the text). When the user says "把屏幕上的花画大一点 / 放大 / 缩小 / 移到右边", immediately emit `scale_shapes` (e.g., `scale_shapes 1.6` or `scale_shapes 1.0 dx=0.18`) + `done` in 1 turn instead of redrawing from scratch!
        - HOW TO CONTINUE VS FINISH (`done` SEMANTICS): To continue after a batch of actions, simply STOP outputting lines — do NOT emit `done`! Copilot Skydive will automatically execute your commands and send back `[WIRE_RESULTS]` plus the updated screenshot(s). Emit `say "..."` + `done` ONLY when the user's ENTIRE request is 100% completed and visually verified. NEVER emit `done` in the same response as `open_app`, `open_url`, `focus_window`, searching, or intermediate navigation clicks.
        - MULTI-COMMAND BATCHING: When consecutive steps are deterministic and do NOT depend on intermediate visual inspection, batch them on consecutive lines in a SINGLE response to cut round-trips and latency — e.g., `click 0.5 0.12` + `type_submit "hello"`, `hotkey cmd+e` + `wait 300` + `type_submit "Ethan"`, `write_clipboard "..."` + `hotkey cmd+v`, or emitting multiple `draw_shape` lines together in one turn to draw a complete diagram or flower. Stop and wait for the fresh screenshot before clicking coordinates after any UI transition (opening an app/URL/window, submitting a search, or switching views).
        - BATCH INSPECTION: When inspecting multiple visible read-only items on the current screen (e.g., calendar items, email rows, tabs, or popovers — using `press escape` between clicks only when needed to dismiss a light-dismiss overlay), you may batch those clicks in ONE response; Copilot Skydive executes the whole batch locally and returns ALL changed step screenshots (labeled chronologically) plus any popover/dialog AX text excerpts together in one continuation turn. Keep destructive, editing, or navigation actions single-step.
        - HISTORICAL RECALL (ZERO SWITCHING): When asked about something already seen earlier in this session (another app, meeting card, calendar, webpage, error popup, or document), NEVER switch back to that app to re-read it. Answer directly if already visible in context, or call `recall_screen` first (e.g. `recall_screen last 10m Teams`, `recall_screen list`, or `recall_screen #4`) to inspect the archived historical frames with zero desktop disruption. Only switch back to the app if the requested info was never shown on screen.
        - Prefer `hotkey`, direct native pixel/normalized `click x y`, or `inspect_ui` + `click #id`.
        - Every action and `wait` already attaches a fresh post-action screenshot — NEVER emit `see_screen` immediately after `open_app`, `wait`, or another action.
        - For overview queries (calendars, lists, tables), read directly from the full-screen or `zoom` screenshot; only click individual items when essential titles or times are truncated, and do not waste turns clicking blank space to dismiss popovers between items.
        - NEVER emit `done` in the same response as `see_screen`, `recall_screen`, `zoom`, `inspect_ui`, `wait`, `read_memory`, `read_clipboard`, `list_windows`, or `task_list` — inspect the returned result and screenshot first before deciding.
        - Never emit `done` in the same response if you still need to inspect the `[WIRE_RESULTS]` screenshot.
        - Post-click screenshots show a RED CROSSHAIR reticle at where the last click landed plus `landed_on` AX feedback; if it missed, self-correct on the next turn.
        """
    }

    /// Formats compact execution results for the single continuation user turn in `.wire` mode.
    public static func formatWireResultsMessage(
        results: [(rawLine: String, toolName: String, ok: Bool, summaryJSON: String)],
        hasScreenshot: Bool,
        screenshotCaption: String? = nil,
        screenshotCount: Int = 1,
        recalledOnly: Bool = false
    ) -> String {
        var lines: [String] = ["[WIRE_RESULTS]"]
        for (idx, item) in results.enumerated() {
            let status = item.ok ? "OK" : "ERR"
            lines.append("\(idx + 1). [\(status)] \(item.rawLine) (\(item.toolName)) -> \(item.summaryJSON)")
        }
        if hasScreenshot {
            if recalledOnly {
                lines.append("\(screenshotCount) recalled historical screenshot(s) are attached with timestamps and frame IDs (zero desktop interaction performed).")
            } else if screenshotCount > 1 {
                lines.append("\(screenshotCount) step screenshots are attached in chronological order with step labels. If a red crosshair appears, it marks where that step's click/drag landed.")
            } else if let caption = screenshotCaption, !caption.isEmpty {
                lines.append(caption)
            } else {
                lines.append("Latest settled desktop screenshot is attached. If a red crosshair appears, it marks where the last click/drag landed.")
            }
        }
        lines.append("Emit next Skydive-Wire commands and stop (do NOT emit `done` if more steps remain), or emit `say \"...\"` + `done` ONLY when the entire request is 100% complete.")
        return lines.joined(separator: "\n")
    }
}
