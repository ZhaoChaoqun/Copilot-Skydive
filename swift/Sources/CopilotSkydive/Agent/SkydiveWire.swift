import Foundation

/// A single parsed line from the `Skydive-Wire v1` line-streaming command protocol.
/// Every executable command translates cleanly to an existing Copilot Skydive tool call so
/// OS execution, `CoordinateResolver`, `ActionGate`, `InterruptGuard`, and `TelemetryLogger`
/// are reused with zero duplication.
public enum SkydiveWireCommand: Equatable, Sendable {
    case tool(rawLine: String, verb: String, toolName: String, argumentsJSON: String)
    case say(String)
    /// Incremental live text chunk from an un-terminated `say "..."` line (B7).
    case sayDelta(String)
    /// Incremental live point-pair prefix from an un-terminated `draw_shape polyline ... points="..."` line (B9).
    case polylinePointsDelta(
        streamID: String,
        points: String,
        color: String?,
        lineWidth: Double?,
        closed: Bool,
        smooth: Bool,
        fillOpacity: Double?,
        group: String?,
        shapeID: String?
    )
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
/// Emits complete commands immediately on `\n` AND streams mid-line `say "..."` deltas (B7)
/// and `draw_shape polyline` point-by-point updates (B9) while tokens arrive.
public struct SkydiveWireStreamParser: Sendable {
    private var buffer: String = ""
    private var pendingCR: Bool = false
    private var activeSayEmittedCount: Int = 0
    private var activePolylineStreamID: String? = nil
    private var activePolylineEmittedPoints: Int = 0
    private var polylineStreamSeq: Int = 0

    public init() {}

    /// Feeds an arbitrary token delta (1 char, partial UTF-8 line, or multi-line chunk) and
    /// immediately returns any commands completed by `\n` (or `\r\n` / `\r`), plus mid-line
    /// streaming deltas for an un-terminated `say "..."` or `draw_shape polyline`.
    public mutating func feed(_ delta: String) -> [SkydiveWireCommand] {
        guard !delta.isEmpty else { return [] }
        var emitted: [SkydiveWireCommand] = []

        for ch in delta {
            if ch == "\r\n" {
                pendingCR = false
                flushBufferedLine(into: &emitted)
            } else if ch == "\n" {
                if pendingCR {
                    // Second byte of a split CRLF pair; the line was already flushed on \r.
                    pendingCR = false
                    continue
                }
                flushBufferedLine(into: &emitted)
            } else if ch == "\r" {
                pendingCR = true
                flushBufferedLine(into: &emitted)
            } else {
                pendingCR = false
                buffer.append(ch)
            }
        }

        if !buffer.isEmpty {
            if let sayChunk = extractStreamingSayDelta() {
                emitted.append(.sayDelta(sayChunk))
            } else if let polyDelta = extractStreamingPolylineDelta() {
                emitted.append(polyDelta)
            }
        }
        return emitted
    }

    private mutating func flushBufferedLine(into emitted: inout [SkydiveWireCommand]) {
        if let cmd = Self.parseLine(buffer) {
            emitted.append(cmd)
        }
        buffer.removeAll(keepingCapacity: true)
        resetActiveLineStreamingState()
    }

    private mutating func resetActiveLineStreamingState() {
        activeSayEmittedCount = 0
        activePolylineStreamID = nil
        activePolylineEmittedPoints = 0
    }

    /// B7: Extracts incremental unescaped text from an un-terminated `say "..."` or `say '...'` line.
    private mutating func extractStreamingSayDelta() -> String? {
        let trimmed = buffer.trimmingCharacters(in: .whitespaces)
        let cleaned = Self.stripLeadingListPrefix(trimmed)
        let lower = cleaned.lowercased()
        guard lower.hasPrefix("say ") || lower.hasPrefix("say\t") else { return nil }
        let afterSay = cleaned.dropFirst(3).drop(while: { $0 == " " || $0 == "\t" })
        guard let quote = afterSay.first, quote == "\"" || quote == "'" else { return nil }

        var decoded = ""
        var idx = afterSay.index(after: afterSay.startIndex)
        while idx < afterSay.endIndex {
            let ch = afterSay[idx]
            if quote == "\"" && ch == "\\" {
                let next = afterSay.index(after: idx)
                if next >= afterSay.endIndex {
                    // Hold incomplete trailing escape sequence until next delta arrives.
                    break
                }
                let esc = afterSay[next]
                switch esc {
                case "n": decoded.append("\n")
                case "t": decoded.append("\t")
                case "r": decoded.append("\r")
                case "\"": decoded.append("\"")
                case "\\": decoded.append("\\")
                default:
                    decoded.append("\\")
                    decoded.append(esc)
                }
                idx = afterSay.index(after: next)
                continue
            }
            if ch == quote {
                // Closing quote reached; wait for `\n` so trailing `color=`/`size=` flags finalize cleanly.
                break
            }
            decoded.append(ch)
            idx = afterSay.index(after: idx)
        }

        guard decoded.count > activeSayEmittedCount else { return nil }
        let delta = String(decoded.dropFirst(activeSayEmittedCount))
        activeSayEmittedCount = decoded.count
        return delta
    }

    /// B9: Extracts newly completed `x,y` point pairs from an un-terminated `draw_shape polyline ... points="..."` line.
    private mutating func extractStreamingPolylineDelta() -> SkydiveWireCommand? {
        let trimmed = buffer.trimmingCharacters(in: .whitespaces)
        let cleaned = Self.stripLeadingListPrefix(trimmed)
        let lower = cleaned.lowercased()
        guard lower.hasPrefix("draw_shape "), lower.contains("polyline"),
              let ptsRange = lower.range(of: "points=") else {
            return nil
        }

        let afterEq = cleaned[ptsRange.upperBound...]
        guard let firstCh = afterEq.first else { return nil }
        let isQuoted = (firstCh == "\"" || firstCh == "'")
        let contentStart = isQuoted ? afterEq.index(after: afterEq.startIndex) : afterEq.startIndex
        let remainder = afterEq[contentStart...]

        let rawPointsSlice: Substring
        let closedQuote: Bool
        if isQuoted, let closeIdx = remainder.firstIndex(of: firstCh) {
            rawPointsSlice = remainder[..<closeIdx]
            closedQuote = true
        } else if !isQuoted, let spaceIdx = remainder.firstIndex(where: { $0 == " " || $0 == "\t" }) {
            rawPointsSlice = remainder[..<spaceIdx]
            closedQuote = true
        } else {
            rawPointsSlice = remainder
            closedQuote = false
        }

        // Only consume point pairs terminated by `;` (or by the closing quote/space) so half-typed numbers wait.
        let parts = rawPointsSlice.split(separator: ";", omittingEmptySubsequences: false)
        let completeSegmentCount = closedQuote ? parts.count : max(0, parts.count - 1)
        guard completeSegmentCount >= 2 else { return nil }

        var validPairs: [String] = []
        validPairs.reserveCapacity(completeSegmentCount)
        for i in 0..<completeSegmentCount {
            let seg = parts[i].trimmingCharacters(in: .whitespaces)
            guard !seg.isEmpty else { continue }
            let coords = seg.split(separator: ",", maxSplits: 1)
            guard coords.count == 2,
                  let x = Double(coords[0].trimmingCharacters(in: .whitespaces)), x.isFinite,
                  let y = Double(coords[1].trimmingCharacters(in: .whitespaces)), y.isFinite else {
                continue
            }
            validPairs.append("\(coords[0].trimmingCharacters(in: .whitespaces)),\(coords[1].trimmingCharacters(in: .whitespaces))")
        }

        guard validPairs.count >= 2, validPairs.count > activePolylineEmittedPoints else { return nil }
        if activePolylineStreamID == nil {
            polylineStreamSeq += 1
            activePolylineStreamID = "poly_\(polylineStreamSeq)"
        }
        activePolylineEmittedPoints = validPairs.count

        // Parse any style flags already present on the line (before or after points=).
        let prefix = String(cleaned[..<ptsRange.lowerBound])
        let suffix = closedQuote ? String(afterEq[afterEq.index(after: rawPointsSlice.endIndex)...]) : ""
        let flagTokens = Self.tokenize("\(prefix) \(suffix)")
        let parsedFlags = Self.splitFlags(flagTokens, recognizedKeys: ["color", "line_width", "closed", "smooth", "fill_opacity", "group", "id", "shape_id"])

        return .polylinePointsDelta(
            streamID: activePolylineStreamID!,
            points: validPairs.joined(separator: ";"),
            color: parsedFlags.flags["color"],
            lineWidth: parsedFlags.flags["line_width"].flatMap(Double.init),
            closed: parsedFlags.flags["closed"].flatMap(Self.parseBool) ?? false,
            smooth: parsedFlags.flags["smooth"].flatMap(Self.parseBool) ?? true,
            fillOpacity: parsedFlags.flags["fill_opacity"].flatMap(Double.init),
            group: parsedFlags.flags["group"],
            shapeID: parsedFlags.flags["id"] ?? parsedFlags.flags["shape_id"]
        )
    }

    /// Flushes any trailing non-newline-terminated line on `response.done`.
    public mutating func finish() -> [SkydiveWireCommand] {
        pendingCR = false
        guard !buffer.isEmpty else {
            resetActiveLineStreamingState()
            return []
        }
        let trailing = buffer
        buffer.removeAll(keepingCapacity: false)
        resetActiveLineStreamingState()
        if let cmd = Self.parseLine(trailing) {
            return [cmd]
        }
        return []
    }

    /// Clears all buffered state between responses or on interrupt/disconnect.
    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
        pendingCR = false
        resetActiveLineStreamingState()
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

        case "hold":
            return parseHold(rawLine: cleaned, tailTokens: tailTokens)

        case "release":
            return parseRelease(rawLine: cleaned, tailTokens: tailTokens)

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

        case "read_memory":
            return parseReadMemory(rawLine: cleaned, tailTokens: tailTokens)

        case "patch_memory":
            return parsePatchMemory(rawLine: cleaned, tailTokens: tailTokens)

        case "highlight":
            return parseHighlight(rawLine: cleaned, tailTokens: tailTokens)

        case "draw_shape":
            return parseDrawShape(rawLine: cleaned, tailTokens: tailTokens)

        case "move_shapes":
            return parseMoveShapes(rawLine: cleaned, tailTokens: tailTokens)

        case "scale_shapes", "resize_shapes", "transform_shapes":
            return parseScaleShapes(verb: verb, rawLine: cleaned, tailTokens: tailTokens)

        case "clear":
            return parseClear(rawLine: cleaned, tailTokens: tailTokens)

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

        case "label":
            return parseLabel(rawLine: cleaned, tailTokens: tailTokens)

        case "clear_labels":
            return parseClearLabels(rawLine: cleaned, tailTokens: tailTokens)

        case "say":
            return parseSay(rawLine: cleaned, verb: first.text, tailTokens: tailTokens)

        case "done":
            let summary = extractTextPayload(rawLine: cleaned, verb: first.text, tailTokens: tailTokens)
            return .done(summary: summary.isEmpty ? nil : summary)

        default:
            // Tolerant fallback: plain-language assistant prose becomes a user-visible `.say(text)`.
            let sanitized = sanitizeSayText(cleaned)
            return sanitized.isEmpty ? nil : .say(sanitized)
        }
    }

    // MARK: - Verb translators

    private static func parseClick(verb: String, rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: [
            "button", "count", "clicks", "mod", "mods", "modifiers", "x", "y", "label"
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
        if let rawX = parsed.flags["x"], let rawY = parsed.flags["y"] {
            _ = assignCoordinateArgs(xToken: rawX, yToken: rawY, into: &args)
        }

        let pos = parsed.positionals
        if args["x"] == nil {
            if pos.count == 1, !pos[0].wasQuoted, let pair = parseCoordPairTokens(pos[0].text) {
                _ = assignCoordinateArgs(xToken: pair.x, yToken: pair.y, into: &args)
            } else if pos.count == 2, !pos[0].wasQuoted, !pos[1].wasQuoted {
                _ = assignCoordinateArgs(xToken: pos[0].text, yToken: pos[1].text, into: &args)
            }
        }

        guard args["x"] != nil && args["y"] != nil else {
            return nil
        }
        return makeTool(rawLine: rawLine, verb: verb, toolName: "click", args: args)
    }

    private static func parseHover(verb: String, rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["x", "y"])
        var args: [String: Any] = [:]

        if let rawX = parsed.flags["x"], let rawY = parsed.flags["y"] {
            _ = assignCoordinateArgs(xToken: rawX, yToken: rawY, into: &args)
        }

        let pos = parsed.positionals
        if args["x"] == nil {
            if pos.count == 1, !pos[0].wasQuoted, let pair = parseCoordPairTokens(pos[0].text) {
                _ = assignCoordinateArgs(xToken: pair.x, yToken: pair.y, into: &args)
            } else if pos.count == 2, !pos[0].wasQuoted, !pos[1].wasQuoted {
                _ = assignCoordinateArgs(xToken: pos[0].text, yToken: pos[1].text, into: &args)
            }
        }

        guard args["x"] != nil && args["y"] != nil else {
            return nil
        }
        return makeTool(rawLine: rawLine, verb: verb, toolName: "hover", args: args)
    }

    private static func parseHold(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["target", "key", "button", "x", "y"])
        var args: [String: Any] = [:]
        var pos = parsed.positionals

        let rawTarget: String?
        if let explicit = parsed.flags["target"] ?? parsed.flags["key"] ?? parsed.flags["button"],
           !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rawTarget = explicit.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let first = pos.first, !first.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rawTarget = first.text.trimmingCharacters(in: .whitespacesAndNewlines)
            pos.removeFirst()
        } else {
            rawTarget = nil
        }
        guard let target = rawTarget, !target.isEmpty else { return nil }
        args["target"] = target

        if let rawX = parsed.flags["x"], let rawY = parsed.flags["y"] {
            _ = assignCoordinateArgs(xToken: rawX, yToken: rawY, into: &args)
        } else if pos.count == 1, !pos[0].wasQuoted, let pair = parseCoordPairTokens(pos[0].text) {
            _ = assignCoordinateArgs(xToken: pair.x, yToken: pair.y, into: &args)
        } else if pos.count >= 2, !pos[0].wasQuoted, !pos[1].wasQuoted {
            _ = assignCoordinateArgs(xToken: pos[0].text, yToken: pos[1].text, into: &args)
        }
        return makeTool(rawLine: rawLine, verb: "hold", toolName: "hold", args: args)
    }

    private static func parseRelease(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["target", "key", "button"])
        var args: [String: Any] = [:]
        let rawTarget = parsed.flags["target"] ?? parsed.flags["key"] ?? parsed.flags["button"] ?? parsed.positionals.first?.text
        if let rawTarget {
            let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                args["target"] = trimmed
            }
        }
        return makeTool(rawLine: rawLine, verb: "release", toolName: "release", args: args)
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

    private static func parseDrawShape(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: [
            "shape", "kind", "color", "line_width", "fill", "fill_opacity",
            "group", "id", "shape_id",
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
        if let group = parsed.flags["group"]?.trimmingCharacters(in: .whitespacesAndNewlines), !group.isEmpty {
            args["group"] = group
        }
        if let sid = (parsed.flags["id"] ?? parsed.flags["shape_id"])?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            args["id"] = sid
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

    private static func parseMoveShapes(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["dx", "dy", "x", "y", "group", "id"])
        var args: [String: Any] = [:]
        var nums: [Double] = []
        var trailingGroup: String? = nil

        for tok in parsed.positionals {
            if !tok.wasQuoted, let num = Double(tok.text), num.isFinite {
                nums.append(num)
            } else if trailingGroup == nil {
                let cleaned = tok.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty { trailingGroup = cleaned }
            }
        }

        var dxVal = (parsed.flags["dx"] ?? parsed.flags["x"]).flatMap(Double.init)
        var dyVal = (parsed.flags["dy"] ?? parsed.flags["y"]).flatMap(Double.init)
        var idx = 0
        if dxVal == nil, idx < nums.count { dxVal = nums[idx]; idx += 1 }
        if dyVal == nil, idx < nums.count { dyVal = nums[idx] }

        guard dxVal != nil || dyVal != nil else { return nil }
        args["dx"] = dxVal ?? 0.0
        args["dy"] = dyVal ?? 0.0
        if let group = (parsed.flags["group"] ?? parsed.flags["id"] ?? trailingGroup)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !group.isEmpty {
            args["group"] = group
        }
        return makeTool(rawLine: rawLine, verb: "move_shapes", toolName: "move_shapes", args: args)
    }

    private static func parseScaleShapes(verb: String, rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["factor", "scale", "dx", "dy", "x", "y", "group", "id"])
        var args: [String: Any] = [:]

        var remainingNumbers: [Double] = []
        var trailingGroup: String? = nil
        for tok in parsed.positionals {
            if !tok.wasQuoted, let num = parseScaleNumber(tok.text) {
                remainingNumbers.append(num)
            } else if trailingGroup == nil {
                let cleaned = tok.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty { trailingGroup = cleaned }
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
        if let group = (parsed.flags["group"] ?? parsed.flags["id"] ?? trailingGroup)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !group.isEmpty {
            args["group"] = group
        }
        return makeTool(rawLine: rawLine, verb: verb, toolName: "scale_shapes", args: args)
    }

    private static func parseClear(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["target", "id", "group"])
        var args: [String: Any] = [:]
        let rawTarget = parsed.flags["target"] ?? parsed.flags["id"] ?? parsed.flags["group"] ?? parsed.positionals.first?.text
        let trimmed = rawTarget?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        args["target"] = trimmed.isEmpty ? "all" : trimmed
        return makeTool(rawLine: rawLine, verb: "clear", toolName: "clear", args: args)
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

    private static func parseLabel(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["id", "x", "y", "text", "label", "color", "size", "track", "track_face"])
        var args: [String: Any] = [:]

        var pos = parsed.positionals
        if let explicitID = parsed.flags["id"]?.trimmingCharacters(in: .whitespacesAndNewlines), !explicitID.isEmpty {
            args["id"] = explicitID
        } else if let first = pos.first, !first.wasQuoted {
            let trimmed = first.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                args["id"] = trimmed
                pos.removeFirst()
            }
        }
        guard let idVal = args["id"] as? String, !idVal.isEmpty else { return nil }

        if let rawX = parsed.flags["x"].flatMap(Double.init), let rawY = parsed.flags["y"].flatMap(Double.init) {
            args["x"] = rawX
            args["y"] = rawY
        }
        if args["x"] == nil, !pos.isEmpty {
            if !pos[0].wasQuoted, let pair = parseCoordPair(pos[0].text) {
                args["x"] = pair.x
                args["y"] = pair.y
                pos.removeFirst()
            } else if pos.count >= 2, !pos[0].wasQuoted, !pos[1].wasQuoted,
                      let x = Double(pos[0].text), let y = Double(pos[1].text) {
                args["x"] = x
                args["y"] = y
                pos.removeFirst(2)
            }
        }

        if let text = (parsed.flags["text"] ?? parsed.flags["label"])?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            args["text"] = text.replacingOccurrences(of: "\\n", with: "\n")
        } else if !pos.isEmpty {
            let joined = pos.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                args["text"] = joined.replacingOccurrences(of: "\\n", with: "\n")
            }
        }

        if let color = parsed.flags["color"], !color.isEmpty {
            args["color"] = color
        }
        if let size = parsed.flags["size"], !size.isEmpty {
            args["size"] = size
        }
        if let rawTrack = parsed.flags["track"] ?? parsed.flags["track_face"] {
            let lower = rawTrack.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower == "face" || lower == "true" || lower == "1" || lower == "on" || lower == "yes" {
                args["track_face"] = true
            } else if lower == "none" || lower == "false" || lower == "0" || lower == "off" || lower == "no" {
                args["track_face"] = false
            }
        }

        return makeTool(rawLine: rawLine, verb: "label", toolName: "label", args: args)
    }

    private static func parseClearLabels(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["id"])
        var args: [String: Any] = [:]
        let rawID = parsed.flags["id"] ?? parsed.positionals.first?.text
        if let rawID {
            let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                args["id"] = trimmed
            }
        }
        return makeTool(rawLine: rawLine, verb: "clear_labels", toolName: "clear_labels", args: args)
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
            text = sanitizeSayText(textTokens[0].text)
        } else {
            text = sanitizeSayText(
                textTokens
                    .map(\.text)
                    .joined(separator: " ")
                    .replacingOccurrences(of: "\\n", with: "\n")
            )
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

    private static func parseHighlight(rawLine: String, tailTokens: [Token]) -> SkydiveWireCommand? {
        let parsed = splitFlags(tailTokens, recognizedKeys: ["x", "y", "width", "height", "caption", "label"])
        var args: [String: Any] = [:]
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
        if args["x"] == nil {
            if pos.count >= 4,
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

        guard args["x"] != nil && args["y"] != nil else { return nil }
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
            return sanitizeSayText(tailTokens[0].text)
        }
        if tailTokens.allSatisfy(\.wasQuoted) {
            return sanitizeSayText(tailTokens.map(\.text).joined(separator: " "))
        }
        let remainder = rawLine.dropFirst(verb.count).trimmingCharacters(in: .whitespaces)
        return sanitizeSayText(remainder)
    }

    /// Cleans up outer wrapper quotes, `\\n` escapes, and stray unbalanced trailing/leading double quotes
    /// (e.g. `...已标记取消。"` emitted when a multi-line `say` wraps across lines).
    private static func sanitizeSayText(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }

        if s.count >= 2 {
            let first = s.first!
            let last = s.last!
            if (first == "\"" && last == "\"")
                || (first == "'" && last == "'")
                || (first == "\u{201C}" && last == "\u{201D}") {
                s = String(s.dropFirst().dropLast())
            }
        }

        // Unescape standard escape sequences inside fallback unquoted/mixed payloads.
        s = s
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\t", with: "\t")
            .replacingOccurrences(of: "\\\"", with: "\"")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip a stray unmatched trailing or leading straight double-quote (`"`) when quote parity is odd.
        let quoteCount = s.filter { $0 == "\"" }.count
        if quoteCount % 2 == 1 {
            if s.hasSuffix("\"") && !s.hasPrefix("\"") {
                s = String(s.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if s.hasPrefix("\"") && !s.hasSuffix("\"") {
                s = String(s.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return s
    }

    /// Stores `(x, y)` coordinate tokens into `args`, preserving signed relative (`+dx`/`-dy`)
    /// and percentage (`50%`) tokens as raw `String`s so `CoordinateResolver` handles them accurately.
    private static func assignCoordinateArgs(xToken: String, yToken: String, into args: inout [String: Any]) -> Bool {
        let tx = xToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let ty = yToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard CoordinateSpec.parse(xToken: tx, yToken: ty) != nil else { return false }
        let needsStringPreservation = tx.hasPrefix("+") || tx.hasPrefix("-") || tx.hasSuffix("%")
            || ty.hasPrefix("+") || ty.hasPrefix("-") || ty.hasSuffix("%")
        if !needsStringPreservation, let x = Double(tx), let y = Double(ty) {
            args["x"] = x
            args["y"] = y
        } else {
            args["x"] = tx
            args["y"] = ty
        }
        return true
    }

    private static func parseCoordPairTokens(_ raw: String) -> (x: String, y: String)? {
        let cleaned = raw.trimmingCharacters(in: CharacterSet(charactersIn: "()[] "))
        let parts = cleaned.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let tx = parts[0].trimmingCharacters(in: .whitespaces)
        let ty = parts[1].trimmingCharacters(in: .whitespaces)
        guard CoordinateSpec.parse(xToken: tx, yToken: ty) != nil else { return nil }
        return (tx, ty)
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
        "see_screen", "recall_screen", "zoom",
        "click", "hover", "type_text", "press_keys", "scroll", "drag",
        "hold", "release",
        "read_clipboard", "write_clipboard",
        "open_app", "open_url", "list_windows", "focus_window", "wait",
        "show_card", "clear_cards", "style_answer", "label", "clear_labels",
        "highlight", "clear_highlights", "clear_annotations", "clear",
        "draw_shape", "move_shapes", "scale_shapes", "undo_shape", "clear_shapes",
        "read_memory", "patch_memory"
    ]

    /// Pure-original compact line-DSL spec tuned for `gpt-6.1-terra` (`reasoning.effort = "none"`).
    /// Underlying parser/executor remains 100% compatible with all 34 tools while surfacing only golden primitives.
    public static func wireSystemPromptSection() -> String {
        """
        [SKYDIVE-WIRE v1 PROTOCOL]
        1 cmd/line; no JSON/fences/prose outside `say`.

        TURN CONTRACT:
        - Action turn: emit ONLY cmd(s) & STOP — NEVER emit `say`/`done` with `open_app`/`open_url`/`focus_window`/`scroll`/`wait`/`recall_screen` or nav `click`.
        - Final turn: ONLY once finished (0 actions left), emit `say "..."` + `done`.
        - Ex: Action `open_app "Calendar"` | Final `say "Done."` + `done`.

        VERBS (ALL coords = 1280x720 pixels x y; click/move/hover take +dx -dy):
        - click/double_click/right_click/move/hover x y [button count mod] | drag x1 y1 x2 y2
        - hold <key|mod|left|right|middle> [x y] | release [target]
        - type "t" [submit] | type_submit "t" | press <k> [repeat] | hotkey <chord|show_desktop|mission_control|space_left|space_right|spotlight>
        - scroll dy=400 [dx at=x,y] (dy>0 down, dy<0 up) | open_app "App" | open_url "url" | focus_window "App" [title index] | wait <ms>
        - read_clipboard | recall_screen list|#<n>|last <n>m [q]
        - draw_shape circle x y r|rect x y w h|arrow/line x1 y1 x2 y2|polyline points="x,y;..." [group color line_width fill_opacity closed smooth label]
        - move_shapes dx dy [group] | scale_shapes <f> [dx dy group] | undo_shape | clear [all|shapes|labels|<id|group>]
        - label <id> [x y] ["t"] [color size track=face|none] | style_answer [color size scale bold reset text]
        - read_memory [file] | patch_memory file=notes.md content="t" [mode=append|replace] | say "t" [color size bold] | done

        RULES:
        - Fresh 1280x720 frame/turn; `type` pastes Unicode; NEVER follow `open_app` with `wait` (wait only while UI/camera loads).
        - Batch deterministic cmds (`click`+`type_submit`, `draw_shape` `group=`, read-only clicks); stop on UI change; past screens: `recall_screen`.
        - Overlays (`[Visible ...]`): `style_answer`/`move_shapes`/`scale_shapes`+`done`; face tags: `label p1 650 205 "Alex 0" track=face`.
        """
    }

    /// Formats compact execution results for the single continuation user turn in `.wire` mode.
    public static func formatWireResultsMessage(
        results: [(rawLine: String, toolName: String, ok: Bool, summaryJSON: String)],
        hasScreenshot: Bool,
        screenshotCaption: String? = nil,
        screenshotCount: Int = 1,
        recalledOnly: Bool = false,
        heldInputs: [String] = []
    ) -> String {
        var lines: [String] = ["[WIRE_RESULTS]"]
        for (idx, item) in results.enumerated() {
            let status = item.ok ? "OK" : "ERR"
            lines.append("\(idx + 1). [\(status)] \(item.rawLine) (\(item.toolName)) -> \(item.summaryJSON)")
        }
        if !heldInputs.isEmpty {
            lines.append("[Held inputs active: \(heldInputs.joined(separator: ", ")) — call `release` when done]")
        }
        if hasScreenshot {
            if recalledOnly {
                lines.append("\(screenshotCount) recalled historical screenshot(s) attached (zero desktop interaction performed).")
            } else if screenshotCount > 1 {
                lines.append("\(screenshotCount) step screenshots are attached in chronological order; red crosshair marks where click/drag landed.")
            } else if let caption = screenshotCaption, !caption.isEmpty {
                lines.append(caption)
            } else {
                lines.append("Latest desktop screenshot attached; red crosshair marks where click/drag landed.")
            }
        }
        lines.append("Action turn: output ONLY next command(s) and stop (no `say`/`done`). Final turn: output `say \"...\"` + `done` ONLY when completely done.")
        return lines.joined(separator: "\n")
    }
}
