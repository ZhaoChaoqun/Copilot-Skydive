import Foundation

// MARK: - Reasoning Effort & Image Detail

/// Verified `reasoning.effort` values accepted by Azure Foundry `/openai/v1/responses` (`gpt-4.1`).
/// Note: `"minimal"` is intentionally excluded because the live endpoint rejects it with HTTP 400.
public enum ResponsesReasoningEffort: String, Sendable, CaseIterable, Equatable {
    case none = "none"
    case low = "low"
    case medium = "medium"
    case high = "high"
}

/// Image detail level for Responses API `input_image` content parts.
public enum ResponsesImageDetail: String, Sendable, CaseIterable, Equatable {
    case low = "low"
    case high = "high"
    case auto = "auto"
}

// MARK: - Usage Tracking

/// Token usage parsed from `response.completed` (`response.usage`).
public struct ResponsesUsage: Sendable, Equatable {
    public let inputTokens: Int
    public let outputTokens: Int
    public let cachedTokens: Int
    public let reasoningTokens: Int

    public init(
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        cachedTokens: Int = 0,
        reasoningTokens: Int = 0
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedTokens = cachedTokens
        self.reasoningTokens = reasoningTokens
    }

    public var totalTokens: Int { inputTokens + outputTokens }

    public var cacheHitRate: Double {
        guard inputTokens > 0 else { return 0.0 }
        return Double(cachedTokens) / Double(inputTokens)
    }
}

/// Cumulative usage metrics across responses in a `ResponsesClient` session.
public struct ResponsesUsageTotals: Sendable, Equatable {
    public var responseCount: Int
    public var inputTokens: Int
    public var outputTokens: Int
    public var cachedTokens: Int
    public var reasoningTokens: Int
    public var lastUsage: ResponsesUsage?

    public init(
        responseCount: Int = 0,
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        cachedTokens: Int = 0,
        reasoningTokens: Int = 0,
        lastUsage: ResponsesUsage? = nil
    ) {
        self.responseCount = responseCount
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedTokens = cachedTokens
        self.reasoningTokens = reasoningTokens
        self.lastUsage = lastUsage
    }

    public var totalTokens: Int { inputTokens + outputTokens }

    public var cacheHitRate: Double {
        guard inputTokens > 0 else { return 0.0 }
        return Double(cachedTokens) / Double(inputTokens)
    }

    public mutating func record(_ usage: ResponsesUsage) {
        responseCount += 1
        inputTokens += usage.inputTokens
        outputTokens += usage.outputTokens
        cachedTokens += usage.cachedTokens
        reasoningTokens += usage.reasoningTokens
        lastUsage = usage
    }
}

// MARK: - Tool Definition (Sendable wrapper for optional function_call mode)

/// Sendable Responses API function tool definition (`{"type": "function", "name": ..., ...}`).
public struct ResponsesToolDefinition: Sendable, Equatable {
    public let name: String
    private let serializedObject: Data

    public init(rawDictionary: [String: Any]) throws {
        guard JSONSerialization.isValidJSONObject(rawDictionary) else {
            throw ResponsesError.invalidToolDefinition("Tool dictionary is not valid JSON")
        }
        let name = (rawDictionary["name"] as? String) ?? ""
        guard !name.isEmpty else {
            throw ResponsesError.invalidToolDefinition("Tool definition is missing 'name'")
        }
        self.name = name
        self.serializedObject = try JSONSerialization.data(withJSONObject: rawDictionary, options: [.sortedKeys])
    }

    public func toJSONObject() throws -> [String: Any] {
        guard let obj = try JSONSerialization.jsonObject(with: serializedObject, options: []) as? [String: Any] else {
            throw ResponsesError.invalidToolDefinition("Failed to decode tool definition '\(name)'")
        }
        return obj
    }

    public static func fromRealtimeTools(_ rawTools: [[String: Any]] = ToolSchemas.realtimeTools()) -> [ResponsesToolDefinition] {
        rawTools.compactMap { try? ResponsesToolDefinition(rawDictionary: $0) }
    }
}

// MARK: - Errors

public enum ResponsesError: LocalizedError, Equatable {
    case invalidEndpoint(String)
    case invalidToolDefinition(String)
    case httpError(statusCode: Int, message: String)
    case streamProtocolError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint(let raw):
            return "无效的 Responses Responses 端点：\(raw)"
        case .invalidToolDefinition(let msg):
            return "工具定义无效：\(msg)"
        case .httpError(let statusCode, let message):
            return "Responses Responses HTTP \(statusCode): \(message)"
        case .streamProtocolError(let msg):
            return "Responses SSE 流错误：\(msg)"
        }
    }
}

// MARK: - Prompt-Cache-Friendly Sliding Screenshot Window

public enum ResponsesRole: String, Sendable, Equatable {
    case user
    case assistant
}

public enum ResponsesContentPart: Sendable, Equatable {
    case inputText(String)
    case inputImage(jpegBase64: String, detail: ResponsesImageDetail)
    case outputText(String)

    var isImage: Bool {
        if case .inputImage = self { return true }
        return false
    }
}

public enum ResponsesConversationItem: Sendable, Equatable {
    case message(role: ResponsesRole, content: [ResponsesContentPart])
    case functionCall(callID: String, name: String, argumentsJSON: String)
    case functionCallOutput(callID: String, outputJSON: String)
}

/// Manages structured conversation turns for Azure `/openai/v1/responses` with append-only
/// prefix immutability by default (`maxRetainedScreenshots == nil`) so Azure Prompt Cache
/// prefix matching is never invalidated mid-task. Optional sliding pruning activates only when
/// an explicit positive `maxRetainedScreenshots` cap is configured.
public struct ResponsesConversationWindow: Sendable, Equatable {
    public static let prunedScreenshotMarker = "[previous screenshot pruned]"
    public static let defaultMaxRetainedScreenshots: Int? = nil
    public static let minRetainedScreenshots = 1
    public static let maxAllowedRetainedScreenshots = 64
    public static let maxRetainedContextHints = 2

    public private(set) var instructions: String
    public private(set) var promptCacheKey: String
    public let maxRetainedScreenshots: Int?
    public private(set) var items: [ResponsesConversationItem]
    public private(set) var contextHints: [String]
    public private(set) var prunedScreenshotCount: Int

    public init(
        instructions: String = ToolSchemas.systemPrompt(),
        sessionID: String? = nil,
        maxRetainedScreenshots: Int? = ResponsesConversationWindow.defaultMaxRetainedScreenshots
    ) {
        self.instructions = instructions
        self.promptCacheKey = Self.makePromptCacheKey(sessionID: sessionID)
        self.maxRetainedScreenshots = maxRetainedScreenshots.map(Self.clampScreenshotLimit)
        self.items = []
        self.contextHints = []
        self.prunedScreenshotCount = 0
    }

    public static func clampScreenshotLimit(_ value: Int) -> Int {
        min(max(value, minRetainedScreenshots), maxAllowedRetainedScreenshots)
    }

    public static func makePromptCacheKey(sessionID: String? = nil) -> String {
        let raw = (sessionID ?? UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = raw.isEmpty
            ? String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16))
            : raw
        let prefix = "skydive-responses-"
        // OpenAI / Azure Responses API caps prompt_cache_key at 64 characters.
        let maxSuffixLen = max(1, 64 - prefix.count)
        let suffix = cleaned.hasPrefix(prefix) ? String(cleaned.dropFirst(prefix.count)) : cleaned
        return prefix + String(suffix.prefix(maxSuffixLen))
    }

    public var retainedScreenshotCount: Int {
        items.reduce(into: 0) { count, item in
            if case .message(_, let parts) = item {
                count += parts.filter(\.isImage).count
            }
        }
    }

    public mutating func setInstructions(_ newInstructions: String) {
        instructions = newInstructions
    }

    public mutating func resetConversation(rotateCacheKey: Bool = false) {
        items.removeAll()
        contextHints.removeAll()
        prunedScreenshotCount = 0
        if rotateCacheKey {
            promptCacheKey = Self.makePromptCacheKey()
        }
    }

    /// Appends a lightweight L1 context hint, keeping at most the latest 2 hints.
    /// Hints are serialized at the tail of `input` so earlier cached turns remain untouched.
    public mutating func appendContextHint(_ hint: String) {
        let trimmed = hint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        contextHints.append(trimmed)
        while contextHints.count > Self.maxRetainedContextHints {
            contextHints.removeFirst()
        }
    }

    public mutating func appendUserMessage(
        text: String?,
        jpegData: Data? = nil,
        imageDetail: ResponsesImageDetail = .auto
    ) {
        var parts: [ResponsesContentPart] = []
        if let text, !text.isEmpty {
            parts.append(.inputText(text))
        }
        if let jpegData, !jpegData.isEmpty {
            parts.append(.inputImage(jpegBase64: jpegData.base64EncodedString(), detail: imageDetail))
        }
        guard !parts.isEmpty else { return }
        items.append(.message(role: .user, content: parts))
        if jpegData != nil {
            pruneExcessScreenshotsInPlace()
        }
    }

    public mutating func appendScreenAttachment(
        jpegData: Data,
        caption: String,
        detail: ResponsesImageDetail = .auto
    ) {
        guard !jpegData.isEmpty else { return }
        var parts: [ResponsesContentPart] = []
        if !caption.isEmpty {
            parts.append(.inputText(caption))
        }
        parts.append(.inputImage(jpegBase64: jpegData.base64EncodedString(), detail: detail))
        items.append(.message(role: .user, content: parts))
        pruneExcessScreenshotsInPlace()
    }

    public mutating func appendAssistantText(_ text: String) {
        guard !text.isEmpty else { return }
        items.append(.message(role: .assistant, content: [.outputText(text)]))
    }

    public mutating func appendFunctionCall(callID: String, name: String, argumentsJSON: String) {
        guard !callID.isEmpty, !name.isEmpty else { return }
        items.append(.functionCall(callID: callID, name: name, argumentsJSON: argumentsJSON))
    }

    /// Appends a tool output item. Uses Responses API `function_call_output` when a matching
    /// prior `function_call` exists; otherwise records a user text turn so wire/text mode
    /// never triggers HTTP 400 for an unmatched `call_id`.
    public mutating func appendFunctionCallOutput(callID: String, outputJSON: String) {
        let hasMatchingCall = items.contains { item in
            if case .functionCall(let existingID, _, _) = item {
                return existingID == callID
            }
            return false
        }
        if hasMatchingCall {
            items.append(.functionCallOutput(callID: callID, outputJSON: outputJSON))
        } else {
            let label = callID.isEmpty ? "[Tool output]" : "[Tool output \(callID)]"
            items.append(.message(role: .user, content: [.inputText("\(label) \(outputJSON)")]))
        }
    }

    /// Removes items at the specified indices (used to roll back partial assistant/tool-call items
    /// emitted by an aborted in-flight stream without disturbing user or completed items).
    @discardableResult
    public mutating func removeItems(at indices: [Int]) -> Int {
        let uniqueDescending = Set(indices).filter { $0 >= 0 && $0 < items.count }.sorted(by: >)
        for idx in uniqueDescending {
            items.remove(at: idx)
        }
        return uniqueDescending.count
    }

    /// Optional opt-in screenshot pruning: disabled (`maxRetainedScreenshots == nil`) by default
    /// so earlier messages remain byte-identical (append-only) and Azure Prompt Cache never busts mid-task.
    private mutating func pruneExcessScreenshotsInPlace() {
        guard let maxRetained = maxRetainedScreenshots else { return }
        var imageLocations: [(itemIndex: Int, partIndex: Int)] = []
        for (itemIdx, item) in items.enumerated() {
            if case .message(_, let parts) = item {
                for (partIdx, part) in parts.enumerated() where part.isImage {
                    imageLocations.append((itemIdx, partIdx))
                }
            }
        }
        let excess = imageLocations.count - maxRetained
        guard excess > 0 else { return }

        for loc in imageLocations.prefix(excess) {
            if case .message(let role, var parts) = items[loc.itemIndex] {
                parts[loc.partIndex] = .inputText(Self.prunedScreenshotMarker)
                items[loc.itemIndex] = .message(role: role, content: parts)
                prunedScreenshotCount += 1
            }
        }
    }

    /// Serializes conversation items into the Responses API `"input"` JSON array.
    /// Pass `fromItemIndex > 0` to serialize only delta items appended since the last synced
    /// server `previous_response_id`, while still including the latest tail context hints.
    public func serializedInput(fromItemIndex startIndex: Int = 0) -> [[String: Any]] {
        let clampedStart = max(0, min(startIndex, items.count))
        let slice = items[clampedStart...]
        var out: [[String: Any]] = []
        out.reserveCapacity(slice.count + (contextHints.isEmpty ? 0 : 1))

        for item in slice {
            switch item {
            case .message(let role, let parts):
                let serializedParts: [[String: Any]] = parts.map { part in
                    switch part {
                    case .inputText(let text):
                        return [
                            "type": "input_text",
                            "text": text
                        ]
                    case .inputImage(let jpegBase64, let detail):
                        return [
                            "type": "input_image",
                            "image_url": "data:image/jpeg;base64,\(jpegBase64)",
                            "detail": detail.rawValue
                        ]
                    case .outputText(let text):
                        return [
                            "type": "output_text",
                            "text": text
                        ]
                    }
                }
                out.append([
                    "type": "message",
                    "role": role.rawValue,
                    "content": serializedParts
                ])

            case .functionCall(let callID, let name, let argumentsJSON):
                out.append([
                    "type": "function_call",
                    "call_id": callID,
                    "name": name,
                    "arguments": argumentsJSON
                ])

            case .functionCallOutput(let callID, let outputJSON):
                out.append([
                    "type": "function_call_output",
                    "call_id": callID,
                    "output": outputJSON
                ])
            }
        }

        if !contextHints.isEmpty {
            let block = contextHints.map { "[Context] \($0)" }.joined(separator: "\n")
            out.append([
                "type": "message",
                "role": ResponsesRole.user.rawValue,
                "content": [
                    [
                        "type": "input_text",
                        "text": block
                    ]
                ]
            ])
        }

        return out
    }
}

// MARK: - Incremental Zero-Dependency SSE Parser

/// Raw Server-Sent Event frame emitted by `ResponsesSSEParser.feedFrames(_:)`.
public struct ResponsesSSEFrame: Sendable, Equatable {
    public let event: String?
    public let data: String
    public let id: String?

    public init(event: String? = nil, data: String, id: String? = nil) {
        self.event = event
        self.data = data
        self.id = id
    }
}

/// Semantic Responses API streaming event produced by `ResponsesSSEParser`.
public enum ResponsesParsedEvent: Sendable, Equatable {
    case responseCreated(responseID: String?)
    case assistantTextDelta(String)
    case assistantTextDone(String)
    case functionCall(callID: String, name: String, argumentsJSON: String)
    case responseCompleted(usage: ResponsesUsage?)
    case error(String)
    case streamDone

    public func toRealtimeEvent() -> RealtimeEvent? {
        switch self {
        case .responseCreated:
            return .responseCreated
        case .assistantTextDelta(let delta):
            return .assistantTextDelta(delta)
        case .assistantTextDone(let text):
            return .assistantTextDone(text)
        case .functionCall(let callID, let name, let argumentsJSON):
            return .functionCall(callID: callID, name: name, argumentsJSON: argumentsJSON)
        case .responseCompleted:
            return .responseDone
        case .error(let message):
            return .error(message)
        case .streamDone:
            return nil
        }
    }
}

/// Byte-accurate, zero-dependency incremental SSE parser for Azure `/openai/v1/responses`.
///
/// Buffers raw UTF-8 bytes until line boundaries (`\n`, `\r\n`, or `\r`) so arbitrary chunk splits
/// — including multi-byte Chinese/emoji sequences split across TCP packets — decode cleanly without corruption.
public struct ResponsesSSEParser: Sendable {
    private struct PendingFunctionCall: Sendable {
        var itemID: String
        var outputIndex: Int?
        var callID: String
        var name: String
        var arguments: String
        var argumentsCompleted: Bool
    }

    private var byteBuffer: [UInt8] = []
    private var seenFirstLine = false
    private var pendingCR = false

    private var currentEvent: String?
    private var currentID: String?
    private var dataLines: [String] = []

    private var accumulatedText = ""
    private var emittedTextDone = false
    private var emittedResponseCompleted = false
    public private(set) var lastResponseID: String?
    public private(set) var lastResponseWasIncomplete = false
    private var pendingFunctionCalls: [String: PendingFunctionCall] = [:]
    private var pendingFunctionCallOrder: [String] = []
    private var emittedFunctionCallKeys: Set<String> = []

    public init() {}

    /// Feeds raw UTF-8 stream bytes and returns all complete SSE frames parsed so far.
    public mutating func feedFrames(_ chunk: Data) -> [ResponsesSSEFrame] {
        guard !chunk.isEmpty else { return [] }
        var frames: [ResponsesSSEFrame] = []
        for byte in chunk {
            if pendingCR {
                pendingCR = false
                if byte == 0x0A { // \r\n -> single newline already flushed on \r
                    continue
                }
            }
            if byte == 0x0A { // \n
                let line = decodeBufferedLine()
                if let frame = processLine(line) {
                    frames.append(frame)
                }
            } else if byte == 0x0D { // \r
                let line = decodeBufferedLine()
                pendingCR = true
                if let frame = processLine(line) {
                    frames.append(frame)
                }
            } else {
                byteBuffer.append(byte)
            }
        }
        return frames
    }

    /// Flushes any trailing line/event buffered at EOF.
    public mutating func finishFrames() -> [ResponsesSSEFrame] {
        var frames: [ResponsesSSEFrame] = []
        pendingCR = false
        if !byteBuffer.isEmpty {
            let line = decodeBufferedLine()
            if let frame = processLine(line) {
                frames.append(frame)
            }
        }
        if let frame = dispatchCurrentFrame() {
            frames.append(frame)
        }
        return frames
    }

    private mutating func decodeBufferedLine() -> String {
        var line = String(decoding: byteBuffer, as: UTF8.self)
        byteBuffer.removeAll(keepingCapacity: true)
        if !seenFirstLine {
            seenFirstLine = true
            // Strip optional UTF-8 BOM at stream start per WHATWG SSE specification,
            // even if the 3 BOM bytes arrived in separate 1-byte chunks.
            if line.hasPrefix("\u{FEFF}") {
                line.removeFirst()
            }
        }
        return line
    }

    /// Feeds raw UTF-8 stream bytes and returns decoded Responses API semantic events immediately.
    public mutating func feed(_ chunk: Data) -> [ResponsesParsedEvent] {
        let frames = feedFrames(chunk)
        guard !frames.isEmpty else { return [] }
        var events: [ResponsesParsedEvent] = []
        for frame in frames {
            events.append(contentsOf: decodeFrame(frame))
        }
        return events
    }

    /// Flushes EOF frames and decodes any remaining semantic events.
    public mutating func finish() -> [ResponsesParsedEvent] {
        let frames = finishFrames()
        var events: [ResponsesParsedEvent] = []
        for frame in frames {
            events.append(contentsOf: decodeFrame(frame))
        }
        return events
    }

    /// Decodes a single SSE frame into zero or more semantic Responses API events.
    public mutating func decodeFrame(_ frame: ResponsesSSEFrame) -> [ResponsesParsedEvent] {
        let trimmedData = frame.data.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedData.isEmpty {
            return []
        }
        if trimmedData == "[DONE]" {
            return [.streamDone]
        }

        guard let rawData = trimmedData.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: rawData, options: []) as? [String: Any] else {
            if frame.event == "error" {
                return [.error(trimmedData)]
            }
            return []
        }

        let eventType = (json["type"] as? String) ?? frame.event ?? ""

        switch eventType {
        case "response.created":
            let responseObj = json["response"] as? [String: Any]
            let responseID = responseObj?["id"] as? String
            if let responseID, !responseID.isEmpty {
                lastResponseID = responseID
            }
            return [.responseCreated(responseID: responseID)]

        case "response.output_text.delta":
            guard let delta = json["delta"] as? String, !delta.isEmpty else { return [] }
            accumulatedText += delta
            emittedTextDone = false
            return [.assistantTextDelta(delta)]

        case "response.output_text.done":
            let text = (json["text"] as? String) ?? accumulatedText
            accumulatedText = ""
            emittedTextDone = true
            return [.assistantTextDone(text)]

        case "response.output_item.added":
            guard let item = json["item"] as? [String: Any],
                  (item["type"] as? String) == "function_call" else {
                return []
            }
            let outputIndex = json["output_index"] as? Int
            let itemID = (item["id"] as? String) ?? (item["call_id"] as? String) ?? "fc_\(outputIndex ?? pendingFunctionCallOrder.count)"
            let callID = (item["call_id"] as? String) ?? itemID
            let name = (item["name"] as? String) ?? ""
            let initialArgs = (item["arguments"] as? String) ?? ""
            registerOrUpdateFunctionCall(
                key: itemID,
                outputIndex: outputIndex,
                callID: callID,
                name: name,
                arguments: initialArgs,
                appendDelta: false,
                completed: false
            )
            return []

        case "response.function_call_arguments.delta":
            guard let delta = json["delta"] as? String, !delta.isEmpty else { return [] }
            let outputIndex = json["output_index"] as? Int
            let key = resolvePendingFunctionCallKey(
                itemID: json["item_id"] as? String,
                callID: json["call_id"] as? String,
                outputIndex: outputIndex
            )
            registerOrUpdateFunctionCall(
                key: key,
                outputIndex: outputIndex,
                callID: (json["call_id"] as? String) ?? "",
                name: (json["name"] as? String) ?? "",
                arguments: delta,
                appendDelta: true,
                completed: false
            )
            return []

        case "response.function_call_arguments.done":
            let outputIndex = json["output_index"] as? Int
            let key = resolvePendingFunctionCallKey(
                itemID: json["item_id"] as? String,
                callID: json["call_id"] as? String,
                outputIndex: outputIndex
            )
            let args = (json["arguments"] as? String) ?? ""
            registerOrUpdateFunctionCall(
                key: key,
                outputIndex: outputIndex,
                callID: (json["call_id"] as? String) ?? "",
                name: (json["name"] as? String) ?? "",
                arguments: args,
                appendDelta: false,
                completed: true
            )
            return []

        case "response.output_item.done":
            guard let item = json["item"] as? [String: Any] else { return [] }
            let itemType = (item["type"] as? String) ?? ""
            if itemType == "function_call" {
                let outputIndex = json["output_index"] as? Int
                let itemID = (item["id"] as? String) ?? (item["call_id"] as? String)
                let key = resolvePendingFunctionCallKey(
                    itemID: itemID,
                    callID: item["call_id"] as? String,
                    outputIndex: outputIndex
                )
                let existing = pendingFunctionCalls[key]
                let callID = nonEmpty(item["call_id"] as? String)
                    ?? nonEmpty(existing?.callID)
                    ?? nonEmpty(itemID)
                    ?? UUID().uuidString
                let name = nonEmpty(item["name"] as? String) ?? existing?.name ?? ""
                let rawItemArgs = (item["arguments"] as? String) ?? ""
                let args: String
                if !rawItemArgs.isEmpty {
                    args = rawItemArgs
                } else if let existingArgs = existing?.arguments, !existingArgs.isEmpty {
                    args = existingArgs
                } else {
                    args = "{}"
                }

                guard !name.isEmpty else { return [] }
                let dedupKey = callID
                guard !emittedFunctionCallKeys.contains(dedupKey) else { return [] }
                emittedFunctionCallKeys.insert(dedupKey)
                pendingFunctionCalls.removeValue(forKey: key)
                return [.functionCall(callID: callID, name: name, argumentsJSON: args)]
            }
            return []

        case "response.completed", "response.incomplete":
            var events: [ResponsesParsedEvent] = []
            if let responseObj = json["response"] as? [String: Any] {
                if let rid = responseObj["id"] as? String, !rid.isEmpty {
                    lastResponseID = rid
                }
                let status = (responseObj["status"] as? String)?.lowercased()
                lastResponseWasIncomplete = (eventType == "response.incomplete") || (status == "incomplete")
            } else {
                lastResponseWasIncomplete = (eventType == "response.incomplete")
            }

            // Flush any text deltas if the stream omitted `response.output_text.done`.
            if !emittedTextDone && !accumulatedText.isEmpty {
                events.append(.assistantTextDone(accumulatedText))
                accumulatedText = ""
                emittedTextDone = true
            } else if !emittedTextDone,
                      let responseObj = json["response"] as? [String: Any],
                      let fallbackText = Self.extractFallbackOutputText(from: responseObj),
                      !fallbackText.isEmpty {
                events.append(.assistantTextDone(fallbackText))
                emittedTextDone = true
            }

            // Flush any finalized pending function calls if `response.output_item.done` was omitted.
            for key in pendingFunctionCallOrder {
                guard let pending = pendingFunctionCalls[key],
                      pending.argumentsCompleted,
                      !pending.name.isEmpty else {
                    continue
                }
                let callID = nonEmpty(pending.callID) ?? pending.itemID
                guard !emittedFunctionCallKeys.contains(callID) else { continue }
                emittedFunctionCallKeys.insert(callID)
                let args = pending.arguments.isEmpty ? "{}" : pending.arguments
                events.append(.functionCall(callID: callID, name: pending.name, argumentsJSON: args))
            }
            pendingFunctionCalls.removeAll()
            pendingFunctionCallOrder.removeAll()

            let usage = Self.parseUsage(from: json)
            if !emittedResponseCompleted {
                emittedResponseCompleted = true
                events.append(.responseCompleted(usage: usage))
            }
            return events

        case "response.failed":
            let msg = Self.extractErrorMessage(from: json) ?? "Response failed"
            return [.error(msg)]

        case "error":
            let msg = Self.extractErrorMessage(from: json) ?? "Responses API stream error"
            return [.error(msg)]

        default:
            return []
        }
    }

    // MARK: - SSE line framing helpers

    private mutating func processLine(_ line: String) -> ResponsesSSEFrame? {
        if line.isEmpty {
            return dispatchCurrentFrame()
        }
        // Lines beginning with ':' are SSE comments / heartbeats.
        if line.hasPrefix(":") {
            return nil
        }

        let field: String
        let value: String
        if let colonIdx = line.firstIndex(of: ":") {
            field = String(line[..<colonIdx])
            let afterColon = line.index(after: colonIdx)
            if afterColon < line.endIndex && line[afterColon] == " " {
                value = String(line[line.index(after: afterColon)...])
            } else {
                value = String(line[afterColon...])
            }
        } else {
            field = line
            value = ""
        }

        switch field {
        case "event":
            currentEvent = value
        case "data":
            dataLines.append(value)
        case "id":
            if !value.contains("\0") {
                currentID = value
            }
        default:
            break
        }
        return nil
    }

    private mutating func dispatchCurrentFrame() -> ResponsesSSEFrame? {
        defer {
            currentEvent = nil
            dataLines.removeAll(keepingCapacity: true)
        }
        guard !dataLines.isEmpty else { return nil }
        let payload = dataLines.joined(separator: "\n")
        return ResponsesSSEFrame(event: currentEvent, data: payload, id: currentID)
    }

    // MARK: - Function call & JSON extraction helpers

    private func resolvePendingFunctionCallKey(itemID: String?, callID: String?, outputIndex: Int?) -> String {
        if let itemID, !itemID.isEmpty {
            return itemID
        }
        if let outputIndex,
           let matched = pendingFunctionCalls.values.first(where: { $0.outputIndex == outputIndex }) {
            return matched.itemID
        }
        if let callID, !callID.isEmpty {
            if let matched = pendingFunctionCalls.values.first(where: { $0.callID == callID }) {
                return matched.itemID
            }
            return callID
        }
        return "fc_\(outputIndex ?? pendingFunctionCallOrder.count)"
    }

    private mutating func registerOrUpdateFunctionCall(
        key: String,
        outputIndex: Int?,
        callID: String,
        name: String,
        arguments: String,
        appendDelta: Bool,
        completed: Bool
    ) {
        if var existing = pendingFunctionCalls[key] {
            if let outputIndex { existing.outputIndex = outputIndex }
            if !callID.isEmpty { existing.callID = callID }
            if !name.isEmpty { existing.name = name }
            if appendDelta {
                existing.arguments += arguments
            } else if !arguments.isEmpty {
                existing.arguments = arguments
            }
            if completed {
                existing.argumentsCompleted = true
            }
            pendingFunctionCalls[key] = existing
        } else {
            let entry = PendingFunctionCall(
                itemID: key,
                outputIndex: outputIndex,
                callID: callID.isEmpty ? key : callID,
                name: name,
                arguments: arguments,
                argumentsCompleted: completed
            )
            pendingFunctionCalls[key] = entry
            pendingFunctionCallOrder.append(key)
        }
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    public static func parseUsage(from json: [String: Any]) -> ResponsesUsage? {
        let usageObj: [String: Any]?
        if let response = json["response"] as? [String: Any],
           let u = response["usage"] as? [String: Any] {
            usageObj = u
        } else if let u = json["usage"] as? [String: Any] {
            usageObj = u
        } else {
            usageObj = nil
        }
        guard let usageObj else { return nil }

        let inputTokens = (usageObj["input_tokens"] as? NSNumber)?.intValue ?? 0
        let outputTokens = (usageObj["output_tokens"] as? NSNumber)?.intValue ?? 0
        let inputDetails = usageObj["input_tokens_details"] as? [String: Any]
        let outputDetails = usageObj["output_tokens_details"] as? [String: Any]
        let cachedTokens = (inputDetails?["cached_tokens"] as? NSNumber)?.intValue ?? 0
        let reasoningTokens = (outputDetails?["reasoning_tokens"] as? NSNumber)?.intValue ?? 0

        return ResponsesUsage(
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            cachedTokens: cachedTokens,
            reasoningTokens: reasoningTokens
        )
    }

    public static func extractErrorMessage(from json: [String: Any]) -> String? {
        if let response = json["response"] as? [String: Any],
           let err = response["error"] as? [String: Any] {
            let msg = err["message"] as? String
            let code = err["code"] as? String
            if let msg, !msg.isEmpty {
                return code.map { "[\($0)] \(msg)" } ?? msg
            }
        }
        if let err = json["error"] as? [String: Any] {
            let msg = err["message"] as? String
            let code = err["code"] as? String
            if let msg, !msg.isEmpty {
                return code.map { "[\($0)] \(msg)" } ?? msg
            }
        }
        if let msg = json["message"] as? String, !msg.isEmpty {
            return msg
        }
        return nil
    }

    private static func extractFallbackOutputText(from responseObj: [String: Any]) -> String? {
        guard let output = responseObj["output"] as? [[String: Any]] else { return nil }
        var pieces: [String] = []
        for item in output {
            guard (item["type"] as? String) == "message",
                  let content = item["content"] as? [[String: Any]] else {
                continue
            }
            for part in content {
                if (part["type"] as? String) == "output_text",
                   let text = part["text"] as? String, !text.isEmpty {
                    pieces.append(text)
                }
            }
        }
        return pieces.isEmpty ? nil : pieces.joined()
    }
}

// MARK: - Streaming HTTP Transport Abstraction

/// Streaming HTTP response returned by `URLSession` or mocked in deterministic unit tests.
public struct ResponsesHTTPStreamResponse: Sendable {
    public let statusCode: Int
    public let chunks: AsyncThrowingStream<Data, Error>

    public init(statusCode: Int, chunks: AsyncThrowingStream<Data, Error>) {
        self.statusCode = statusCode
        self.chunks = chunks
    }
}

public typealias ResponsesStreamExecutor = @Sendable (URLRequest) async throws -> ResponsesHTTPStreamResponse
public typealias ResponsesPrewarmHandler = @Sendable (URLRequest) async throws -> Int

/// Bridges `URLSessionDataDelegate` callbacks into an `AsyncThrowingStream<Data, Error>`
/// so TCP/HTTP2 SSE chunks stream immediately with clean task cancellation.
private final class ResponsesURLSessionStreamBridge: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private final class StreamEntry {
        var responseContinuation: CheckedContinuation<ResponsesHTTPStreamResponse, Error>?
        var cancelledBeforeStart = false
        let stream: AsyncThrowingStream<Data, Error>
        let streamContinuation: AsyncThrowingStream<Data, Error>.Continuation

        init(
            stream: AsyncThrowingStream<Data, Error>,
            streamContinuation: AsyncThrowingStream<Data, Error>.Continuation
        ) {
            self.stream = stream
            self.streamContinuation = streamContinuation
        }
    }

    private let lock = NSLock()
    private var entries: [Int: StreamEntry] = [:]
    private var urlSession: URLSession?

    override init() {
        super.init()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 300
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.urlSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func execute(_ request: URLRequest) async throws -> ResponsesHTTPStreamResponse {
        try Task.checkCancellation()
        guard let session = currentSession() else {
            throw URLError(.cancelled)
        }

        let dataTask = session.dataTask(with: request)
        var capturedContinuation: AsyncThrowingStream<Data, Error>.Continuation!
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            capturedContinuation = continuation
        }
        let streamContinuation = capturedContinuation!
        streamContinuation.onTermination = { [weak dataTask] _ in
            dataTask?.cancel()
        }

        let entry = StreamEntry(stream: stream, streamContinuation: streamContinuation)
        register(entry: entry, forTaskID: dataTask.taskIdentifier)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<ResponsesHTTPStreamResponse, Error>) in
                let shouldStart = self.attachContinuationAndCheckStart(
                    cont,
                    toTaskID: dataTask.taskIdentifier
                )
                if shouldStart {
                    dataTask.resume()
                } else {
                    cont.resume(throwing: CancellationError())
                    streamContinuation.finish(throwing: CancellationError())
                }
            }
        } onCancel: {
            self.cancelEntry(forTaskID: dataTask.taskIdentifier)
            dataTask.cancel()
        }
    }

    func prewarm(_ request: URLRequest) async throws -> Int {
        try Task.checkCancellation()
        guard let session = currentSession() else {
            throw URLError(.cancelled)
        }
        let (_, response) = try await session.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }

    func invalidate() {
        let session = takeSessionAndClearEntries()
        session?.invalidateAndCancel()
    }

    private func currentSession() -> URLSession? {
        lock.lock()
        defer { lock.unlock() }
        return urlSession
    }

    private func register(entry: StreamEntry, forTaskID id: Int) {
        lock.lock()
        entries[id] = entry
        lock.unlock()
    }

    private func attachContinuationAndCheckStart(
        _ cont: CheckedContinuation<ResponsesHTTPStreamResponse, Error>,
        toTaskID id: Int
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[id], !entry.cancelledBeforeStart else {
            entries.removeValue(forKey: id)
            return false
        }
        entry.responseContinuation = cont
        return true
    }

    private func cancelEntry(forTaskID id: Int) {
        lock.lock()
        entries[id]?.cancelledBeforeStart = true
        lock.unlock()
    }

    private func takeResponseContinuation(forTaskID id: Int) -> (CheckedContinuation<ResponsesHTTPStreamResponse, Error>?, AsyncThrowingStream<Data, Error>?) {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[id] else { return (nil, nil) }
        let cont = entry.responseContinuation
        entry.responseContinuation = nil
        return (cont, entry.stream)
    }

    private func streamContinuation(forTaskID id: Int) -> AsyncThrowingStream<Data, Error>.Continuation? {
        lock.lock()
        defer { lock.unlock() }
        return entries[id]?.streamContinuation
    }

    private func removeEntry(forTaskID id: Int) -> StreamEntry? {
        lock.lock()
        defer { lock.unlock() }
        return entries.removeValue(forKey: id)
    }

    private func takeSessionAndClearEntries() -> URLSession? {
        lock.lock()
        let session = urlSession
        urlSession = nil
        let orphaned = Array(entries.values)
        entries.removeAll()
        lock.unlock()

        for entry in orphaned {
            let cont = entry.responseContinuation
            entry.responseContinuation = nil
            cont?.resume(throwing: URLError(.cancelled))
            entry.streamContinuation.finish(throwing: URLError(.cancelled))
        }
        return session
    }

    // MARK: URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let (cont, stream) = takeResponseContinuation(forTaskID: dataTask.taskIdentifier)
        if let cont, let stream {
            cont.resume(returning: ResponsesHTTPStreamResponse(statusCode: status, chunks: stream))
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        streamContinuation(forTaskID: dataTask.taskIdentifier)?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let entry = removeEntry(forTaskID: task.taskIdentifier) else { return }
        let err = error ?? URLError(.unknown)
        let cont = entry.responseContinuation
        entry.responseContinuation = nil
        if let cont {
            cont.resume(throwing: err)
            entry.streamContinuation.finish(throwing: err)
            return
        }
        if let error {
            entry.streamContinuation.finish(throwing: error)
        } else {
            entry.streamContinuation.finish()
        }
    }
}

// MARK: - ResponsesClient

/// Direct Azure Foundry `gpt-4.1` `/openai/v1/responses` SSE streaming client
/// conforming to `RealtimeTransport` with client-side sliding screenshot Prompt Cache management.
public actor ResponsesClient: RealtimeTransport {
    public static let defaultModel = "gpt-4.1"
    private static let responsesPathSuffix = "/openai/v1/responses"
    private static let openAIV1Suffix = "/openai/v1"

    /// Screenshot pruning is handled client-side in `ResponsesConversationWindow`.
    public nonisolated var supportsItemDelete: Bool { false }

    private let config: EnvConfig
    private let auth: AuthProvider
    private let explicitEndpointURL: URL?
    public let model: String
    private let defaultImageDetail: ResponsesImageDetail
    private let maxOutputTokens: Int?
    private let telemetry: TelemetryLogger
    private let headersProviderOverride: (@Sendable () async throws -> [String: String])?
    private let streamExecutorOverride: ResponsesStreamExecutor?
    private let prewarmHandlerOverride: ResponsesPrewarmHandler?
    private let nowProvider: @Sendable () -> CFAbsoluteTime

    private var conversationWindow: ResponsesConversationWindow
    private var reasoningEffort: ResponsesReasoningEffort
    private var tools: [ResponsesToolDefinition]
    private var usageTotals = ResponsesUsageTotals()
    private var audioSink: (@Sendable (Data) async -> Void)?

    private var eventHandler: (@Sendable (RealtimeEvent) -> Void)?
    private var isConnected = false
    private var streamBridge: ResponsesURLSessionStreamBridge?
    private var activeStreamTask: Task<Void, Error>?
    private var activeStreamGeneration: UInt64 = 0
    private var lastConnectionActivityAt: CFAbsoluteTime?
    private var prewarmTask: Task<Void, Never>?
    private var prewarmRunCount: Int = 0
    private var lastServerResponseID: String?
    private var syncedItemCount: Int = 0
    private var syncedPrunedScreenshotCount: Int = 0
    private var inFlightResponseAppendedIndices: [Int] = []

    public init(
        config: EnvConfig = .shared,
        auth: AuthProvider? = nil,
        endpointURL: URL? = nil,
        model: String? = nil,
        instructions: String? = nil,
        reasoningEffort: ResponsesReasoningEffort = .none,
        maxRetainedScreenshots: Int? = nil,
        defaultImageDetail: ResponsesImageDetail = .auto,
        tools: [ResponsesToolDefinition] = [],
        maxOutputTokens: Int? = nil,
        sessionID: String? = nil,
        telemetry: TelemetryLogger = .shared,
        audioSink: (@Sendable (Data) async -> Void)? = nil,
        headersProviderOverride: (@Sendable () async throws -> [String: String])? = nil,
        streamExecutorOverride: ResponsesStreamExecutor? = nil,
        prewarmHandlerOverride: ResponsesPrewarmHandler? = nil,
        nowProvider: @escaping @Sendable () -> CFAbsoluteTime = { CFAbsoluteTimeGetCurrent() }
    ) {
        self.config = config
        self.auth = auth ?? AuthProvider(config: config)
        self.explicitEndpointURL = endpointURL
        let resolvedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let resolvedModel, !resolvedModel.isEmpty {
            self.model = resolvedModel
        } else if let envModel = config["SKYDIVE_RESPONSES_MODEL"], !envModel.isEmpty {
            self.model = envModel
        } else {
            self.model = Self.defaultModel
        }
        self.reasoningEffort = reasoningEffort
        self.defaultImageDetail = defaultImageDetail
        self.tools = tools
        self.maxOutputTokens = maxOutputTokens
        self.telemetry = telemetry
        self.audioSink = audioSink
        self.headersProviderOverride = headersProviderOverride
        self.streamExecutorOverride = streamExecutorOverride
        self.prewarmHandlerOverride = prewarmHandlerOverride
        self.nowProvider = nowProvider

        let retainedLimit = maxRetainedScreenshots ?? config.responsesMaxRetainedScreenshots
        self.conversationWindow = ResponsesConversationWindow(
            instructions: instructions ?? ToolSchemas.systemPrompt(),
            sessionID: sessionID,
            maxRetainedScreenshots: retainedLimit
        )
    }

    // MARK: - Endpoint Normalization

    /// Resolves and normalizes the target `/openai/v1/responses` URL.
    /// - When `explicitURL` is provided, preserves its host and normalizes the path without double-appending.
    /// - Otherwise resolves from `config.azureEndpoint`, normalizing `.cognitiveservices.azure.com` -> `.openai.azure.com`
    ///   while preserving any other explicit host.
    public static func resolveEndpointURL(config: EnvConfig, explicitURL: URL? = nil) throws -> URL {
        if let explicitURL {
            return try normalizeEndpointURL(explicitURL, normalizeCognitiveServicesHost: false)
        }
        if let rawAzure = config.azureEndpoint, !rawAzure.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return try resolveEndpointURL(from: rawAzure, normalizeCognitiveServicesHost: true)
        }
        if config.openAIApiKey != nil {
            guard let url = URL(string: "https://api.openai.com/v1/responses") else {
                throw AuthError.invalidURL("https://api.openai.com/v1/responses")
            }
            return url
        }
        throw AuthError.missingCredentials
    }

    public static func resolveEndpointURL(
        from rawEndpoint: String,
        normalizeCognitiveServicesHost: Bool = true
    ) throws -> URL {
        let trimmed = rawEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AuthError.invalidURL(rawEndpoint)
        }
        let withScheme: String
        if trimmed.contains("://") {
            withScheme = trimmed
        } else {
            withScheme = "https://\(trimmed)"
        }
        guard let parsed = URL(string: withScheme),
              let host = parsed.host,
              !host.isEmpty else {
            throw AuthError.invalidURL(rawEndpoint)
        }
        return try normalizeEndpointURL(parsed, normalizeCognitiveServicesHost: normalizeCognitiveServicesHost)
    }

    private static func normalizeEndpointURL(_ url: URL, normalizeCognitiveServicesHost: Bool) throws -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let rawHost = components.host,
              !rawHost.isEmpty else {
            throw AuthError.invalidURL(url.absoluteString)
        }

        if components.scheme == nil || components.scheme?.isEmpty == true {
            components.scheme = "https"
        }

        if normalizeCognitiveServicesHost {
            let suffix = ".cognitiveservices.azure.com"
            if rawHost.lowercased().hasSuffix(suffix) {
                let prefix = String(rawHost.dropLast(suffix.count))
                components.host = "\(prefix).openai.azure.com"
            }
        }

        var path = components.path
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        let lowerPath = path.lowercased()
        if path.isEmpty || path == "/" {
            components.path = responsesPathSuffix
        } else if lowerPath.hasSuffix(responsesPathSuffix) || lowerPath.hasSuffix("/responses") {
            components.path = path
        } else if lowerPath.hasSuffix(openAIV1Suffix) {
            components.path = path + "/responses"
        } else {
            components.path = path + responsesPathSuffix
        }

        guard let normalized = components.url else {
            throw AuthError.invalidURL(url.absoluteString)
        }
        return normalized
    }

    // MARK: - Reasoning Effort & Introspection

    /// Recommended effort heuristic: `.none` (fast mode, 0 reasoning tokens) by default;
    /// `.low` when retrying after a failed step or handling multi-step planning.
    public static func recommendedEffort(isRetry: Bool = false, multiStepHint: Bool = false) -> ResponsesReasoningEffort {
        (isRetry || multiStepHint) ? .low : .none
    }

    public nonisolated func recommendedEffort(isRetry: Bool = false, multiStepHint: Bool = false) -> ResponsesReasoningEffort {
        Self.recommendedEffort(isRetry: isRetry, multiStepHint: multiStepHint)
    }

    public func setReasoningEffort(_ effort: ResponsesReasoningEffort) {
        reasoningEffort = effort
    }

    public func currentReasoningEffort() -> ResponsesReasoningEffort {
        reasoningEffort
    }

    public func currentUsageSummary() -> ResponsesUsageTotals {
        usageTotals
    }

    public func setInstructions(_ newInstructions: String) {
        conversationWindow.setInstructions(newInstructions)
        resetServerChain()
    }

    public func setTools(_ newTools: [ResponsesToolDefinition]) {
        tools = newTools
    }

    public func setAudioSink(_ sink: (@Sendable (Data) async -> Void)?) {
        audioSink = sink
    }

    public func resetConversation(rotateCacheKey: Bool = false) {
        conversationWindow.resetConversation(rotateCacheKey: rotateCacheKey)
        inFlightResponseAppendedIndices.removeAll()
        resetServerChain()
    }

    public func currentServerResponseID() -> String? {
        lastServerResponseID
    }

    public func currentSyncedItemCount() -> Int {
        syncedItemCount
    }

    private func resetServerChain() {
        lastServerResponseID = nil
        syncedItemCount = 0
        syncedPrunedScreenshotCount = 0
    }

    private func rollbackInFlightResponseItems() {
        guard !inFlightResponseAppendedIndices.isEmpty else { return }
        let removed = conversationWindow.removeItems(at: inFlightResponseAppendedIndices)
        inFlightResponseAppendedIndices.removeAll()
        if removed > 0, syncedItemCount > conversationWindow.items.count {
            resetServerChain()
        }
    }

    public func currentPromptCacheKey() -> String {
        conversationWindow.promptCacheKey
    }

    public func conversationSnapshot() -> ResponsesConversationWindow {
        conversationWindow
    }

    // MARK: - Request Construction

    public func buildRequestPayload() throws -> [String: Any] {
        try buildRequestPayloadWithChain(forceFullWindow: false).payload
    }

    private func buildRequestPayloadWithChain(
        forceFullWindow: Bool
    ) throws -> (payload: [String: Any], previousResponseID: String?) {
        let appendOnlyIntact = syncedItemCount <= conversationWindow.items.count
            && syncedPrunedScreenshotCount == conversationWindow.prunedScreenshotCount
        var usedPreviousResponseID: String?
        let serializedInput: [[String: Any]]

        if !forceFullWindow,
           let prevID = lastServerResponseID,
           !prevID.isEmpty,
           appendOnlyIntact {
            let delta = conversationWindow.serializedInput(fromItemIndex: syncedItemCount)
            if !delta.isEmpty {
                usedPreviousResponseID = prevID
                serializedInput = delta
            } else {
                serializedInput = conversationWindow.serializedInput()
            }
        } else {
            serializedInput = conversationWindow.serializedInput()
        }

        var payload: [String: Any] = [
            "model": model,
            "instructions": conversationWindow.instructions,
            "input": serializedInput,
            "stream": true,
            "store": true,
            "prompt_cache_key": conversationWindow.promptCacheKey,
            "reasoning": [
                "effort": reasoningEffort.rawValue
            ]
        ]

        if let usedPreviousResponseID {
            payload["previous_response_id"] = usedPreviousResponseID
        }

        if !tools.isEmpty {
            payload["tools"] = try tools.map { try $0.toJSONObject() }
            payload["tool_choice"] = "auto"
        }

        if let maxOutputTokens, maxOutputTokens > 0 {
            payload["max_output_tokens"] = maxOutputTokens
        }

        return (payload, usedPreviousResponseID)
    }

    public func buildURLRequest() async throws -> URLRequest {
        try await buildURLRequestWithChain(forceFullWindow: false).request
    }

    private func buildURLRequestWithChain(
        forceFullWindow: Bool
    ) async throws -> (request: URLRequest, previousResponseID: String?) {
        let endpoint = try Self.resolveEndpointURL(config: config, explicitURL: explicitEndpointURL)
        let authHeaders = try await resolveAuthHeaders()
        let (payload, previousResponseID) = try buildRequestPayloadWithChain(forceFullWindow: forceFullWindow)
        let body = try JSONSerialization.data(withJSONObject: payload, options: [])

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        for (key, value) in authHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = body
        return (request, previousResponseID)
    }

    private func resolveAuthHeaders() async throws -> [String: String] {
        if let override = headersProviderOverride {
            return try await override()
        }
        if config.azureEndpoint != nil || explicitEndpointURL != nil {
            if config.azureEndpoint != nil || config.azureApiKey != nil {
                return try await auth.azureHeaders()
            }
            if let openAIKey = config.openAIApiKey {
                return ["Authorization": "Bearer \(openAIKey)"]
            }
            return try await auth.azureHeaders()
        }
        if let openAIKey = config.openAIApiKey {
            return ["Authorization": "Bearer \(openAIKey)"]
        }
        throw AuthError.missingCredentials
    }

    // MARK: - RealtimeTransport Conformance

    public func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) {
        self.eventHandler = handler
    }

    public func connect() async throws {
        _ = try Self.resolveEndpointURL(config: config, explicitURL: explicitEndpointURL)
        _ = try await resolveAuthHeaders()
        if streamExecutorOverride == nil && streamBridge == nil {
            streamBridge = ResponsesURLSessionStreamBridge()
        }
        isConnected = true
        eventHandler?(.connected(backend: "Azure Responses (\(model))"))
    }

    public func disconnect() async {
        await cancelResponse()
        resetServerChain()
        prewarmTask?.cancel()
        prewarmTask = nil
        lastConnectionActivityAt = nil
        streamBridge?.invalidate()
        streamBridge = nil
        isConnected = false
    }

    public func prewarmExecutionCount() -> Int {
        prewarmRunCount
    }

    /// Prewarms AAD/API auth headers and the pooled HTTP/2 + TLS 1.3 connection on the exact same
    /// `URLSession` instance and `responsesURL` used for streaming `POST /openai/v1/responses`.
    /// Deduplicates concurrent calls, skips when connection activity happened within `maxIdleSeconds`,
    /// and never throws or blocks turns.
    public func prewarmConnection(maxIdleSeconds: TimeInterval = 45) async {
        let now = nowProvider()
        if let last = lastConnectionActivityAt, maxIdleSeconds > 0, (now - last) < maxIdleSeconds {
            return
        }
        if let existing = prewarmTask {
            await existing.value
            return
        }

        let startedAt = nowProvider()
        let task = Task<Void, Never> {
            await self.performPrewarm(startedAt: startedAt)
        }
        prewarmTask = task
        await task.value
    }

    private func ensureStreamBridge() -> ResponsesURLSessionStreamBridge {
        if let existing = streamBridge {
            return existing
        }
        let bridge = ResponsesURLSessionStreamBridge()
        streamBridge = bridge
        return bridge
    }

    private func performPrewarm(startedAt: CFAbsoluteTime) async {
        defer { prewarmTask = nil }
        do {
            let endpoint = try Self.resolveEndpointURL(config: config, explicitURL: explicitEndpointURL)
            let authHeaders = try await resolveAuthHeaders()

            var request = URLRequest(url: endpoint)
            request.httpMethod = "HEAD"
            request.timeoutInterval = 5
            for (key, value) in authHeaders {
                request.setValue(value, forHTTPHeaderField: key)
            }

            let statusCode: Int
            if let override = prewarmHandlerOverride {
                statusCode = try await override(request)
            } else if streamExecutorOverride != nil {
                // Streaming is mocked in tests without a prewarm override: avoid live network traffic
                // and avoid consuming scripted SSE stream responses.
                statusCode = 0
            } else {
                let bridge = ensureStreamBridge()
                statusCode = try await bridge.prewarm(request)
            }

            let finishedAt = nowProvider()
            lastConnectionActivityAt = finishedAt
            prewarmRunCount += 1
            let durationMs = max(0, Int(((finishedAt - startedAt) * 1000.0).rounded()))
            telemetry.logEvent("responses.prewarm_done", fields: [
                "status_code": statusCode,
                "duration_ms": durationMs,
                "host": endpoint.host ?? ""
            ])
        } catch {
            // Never throw or block turns on prewarm failure; keep lastConnectionActivityAt unchanged
            // so a future idle trigger can retry once network/auth recovers.
            let finishedAt = nowProvider()
            let durationMs = max(0, Int(((finishedAt - startedAt) * 1000.0).rounded()))
            telemetry.logEvent("responses.prewarm_failed", fields: [
                "duration_ms": durationMs,
                "error": String(error.localizedDescription.prefix(160))
            ])
        }
    }

    public func connected() async -> Bool {
        isConnected
    }

    public func appendAudioPCM16(_ pcmData: Data) async {
        guard !pcmData.isEmpty, let sink = audioSink else { return }
        await sink(pcmData)
    }

    public func sendContextHint(_ text: String) async throws {
        conversationWindow.appendContextHint(text)
    }

    public func sendUserText(_ text: String, attachedJPEG: Data? = nil, triggerResponse: Bool = true) async throws {
        conversationWindow.appendUserMessage(
            text: text,
            jpegData: attachedJPEG,
            imageDetail: defaultImageDetail
        )
        if triggerResponse {
            try await createResponse()
        }
    }

    public func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {
        conversationWindow.appendScreenAttachment(
            jpegData: jpeg,
            caption: caption,
            detail: defaultImageDetail
        )
    }

    public func sendScreenAttachment(_ jpeg: Data, caption: String, detail: ResponsesImageDetail) async throws {
        conversationWindow.appendScreenAttachment(
            jpegData: jpeg,
            caption: caption,
            detail: detail
        )
    }

    public func sendScreenAttachment(_ jpeg: Data, caption: String, detail: String) async throws {
        let normalized = detail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let resolvedDetail = ResponsesImageDetail(rawValue: normalized) ?? defaultImageDetail
        conversationWindow.appendScreenAttachment(
            jpegData: jpeg,
            caption: caption,
            detail: resolvedDetail
        )
    }

    public func sendScreenAttachment(_ jpeg: Data, caption: String, triggerResponse: Bool) async throws {
        conversationWindow.appendScreenAttachment(
            jpegData: jpeg,
            caption: caption,
            detail: defaultImageDetail
        )
        if triggerResponse {
            try await createResponse()
        }
    }

    public func sendToolOutput(
        callID: String,
        outputJSON: String,
        attachedJPEG: Data? = nil,
        triggerResponse: Bool = true
    ) async throws {
        conversationWindow.appendFunctionCallOutput(callID: callID, outputJSON: outputJSON)
        if let jpeg = attachedJPEG {
            conversationWindow.appendScreenAttachment(
                jpegData: jpeg,
                caption: "[Fresh screenshot attached after tool execution]",
                detail: defaultImageDetail
            )
        }
        if triggerResponse {
            try await createResponse()
        }
    }

    public func cancelResponse() async {
        activeStreamGeneration &+= 1
        activeStreamTask?.cancel()
        activeStreamTask = nil
        rollbackInFlightResponseItems()
    }

    public func createResponse() async throws {
        await cancelResponse()
        let generation = activeStreamGeneration
        let (request, previousResponseID) = try await buildURLRequestWithChain(forceFullWindow: false)
        let executor = resolveStreamExecutor()

        let task = Task<Void, Error> {
            try await self.runStreamingRequest(
                request: request,
                usedPreviousResponseID: previousResponseID,
                allowPreviousResponseIDFallback: true,
                generation: generation,
                executor: executor
            )
        }
        activeStreamTask = task

        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch is CancellationError {
            if activeStreamGeneration == generation {
                rollbackInFlightResponseItems()
            }
            clearActiveTaskIfMatching(generation: generation)
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            if activeStreamGeneration == generation {
                rollbackInFlightResponseItems()
            }
            clearActiveTaskIfMatching(generation: generation)
            return
        }
        clearActiveTaskIfMatching(generation: generation)
    }

    // MARK: - Streaming Execution

    private func resolveStreamExecutor() -> ResponsesStreamExecutor {
        if let override = streamExecutorOverride {
            return override
        }
        let bridge = ensureStreamBridge()
        return { request in
            try await bridge.execute(request)
        }
    }

    private func clearActiveTaskIfMatching(generation: UInt64) {
        if activeStreamGeneration == generation {
            activeStreamTask = nil
        }
    }

    private func runStreamingRequest(
        request: URLRequest,
        usedPreviousResponseID: String?,
        allowPreviousResponseIDFallback: Bool,
        generation: UInt64,
        executor: ResponsesStreamExecutor
    ) async throws {
        let streamResponse: ResponsesHTTPStreamResponse
        do {
            streamResponse = try await executor(request)
        } catch is CancellationError {
            if activeStreamGeneration == generation {
                rollbackInFlightResponseItems()
            }
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            if activeStreamGeneration == generation {
                rollbackInFlightResponseItems()
            }
            return
        } catch {
            if Task.isCancelled || activeStreamGeneration != generation {
                if activeStreamGeneration == generation {
                    rollbackInFlightResponseItems()
                }
                return
            }
            inFlightResponseAppendedIndices.removeAll()
            resetServerChain()
            throw error
        }
        lastConnectionActivityAt = nowProvider()
        guard !Task.isCancelled, activeStreamGeneration == generation else {
            if activeStreamGeneration == generation {
                rollbackInFlightResponseItems()
            }
            return
        }

        guard (200..<300).contains(streamResponse.statusCode) else {
            var errorBody = Data()
            let maxErrorBytes = 16 * 1024
            do {
                for try await chunk in streamResponse.chunks {
                    if Task.isCancelled || activeStreamGeneration != generation {
                        if activeStreamGeneration == generation {
                            rollbackInFlightResponseItems()
                        }
                        return
                    }
                    let remaining = maxErrorBytes - errorBody.count
                    if remaining > 0 {
                        errorBody.append(chunk.prefix(remaining))
                    }
                    if errorBody.count >= maxErrorBytes { break }
                }
            } catch {
                // Keep whatever partial error body we collected.
            }
            let detail = Self.formatHTTPErrorDetail(body: errorBody, statusCode: streamResponse.statusCode)
            if allowPreviousResponseIDFallback,
               let prevID = usedPreviousResponseID,
               Self.isPreviousResponseIDError(
                   statusCode: streamResponse.statusCode,
                   detail: detail,
                   previousResponseID: prevID
               ) {
                inFlightResponseAppendedIndices.removeAll()
                resetServerChain()
                telemetry.logEvent("responses.previous_response_id_fallback", fields: [
                    "status_code": streamResponse.statusCode,
                    "previous_response_id": prevID,
                    "detail": String(detail.prefix(200))
                ])
                let (fallbackRequest, _) = try await buildURLRequestWithChain(forceFullWindow: true)
                guard !Task.isCancelled, activeStreamGeneration == generation else { return }
                try await runStreamingRequest(
                    request: fallbackRequest,
                    usedPreviousResponseID: nil,
                    allowPreviousResponseIDFallback: false,
                    generation: generation,
                    executor: executor
                )
                return
            }
            inFlightResponseAppendedIndices.removeAll()
            resetServerChain()
            let err = ResponsesError.httpError(statusCode: streamResponse.statusCode, message: detail)
            telemetry.logError(err.localizedDescription, context: "ResponsesClient.http")
            eventHandler?(.error(err.localizedDescription))
            throw err
        }

        var parser = ResponsesSSEParser()
        var turnResponseID: String?
        var turnCompletedCleanly = false
        var turnSawError = false
        do {
            for try await chunk in streamResponse.chunks {
                if Task.isCancelled || activeStreamGeneration != generation {
                    if activeStreamGeneration == generation {
                        rollbackInFlightResponseItems()
                    }
                    return
                }
                let events = parser.feed(chunk)
                for event in events {
                    if Task.isCancelled || activeStreamGeneration != generation {
                        if activeStreamGeneration == generation {
                            rollbackInFlightResponseItems()
                        }
                        return
                    }
                    handleParsedEvent(
                        event,
                        parser: parser,
                        turnResponseID: &turnResponseID,
                        turnCompletedCleanly: &turnCompletedCleanly,
                        turnSawError: &turnSawError
                    )
                }
            }
            if Task.isCancelled || activeStreamGeneration != generation {
                if activeStreamGeneration == generation {
                    rollbackInFlightResponseItems()
                }
                return
            }
            for event in parser.finish() {
                if Task.isCancelled || activeStreamGeneration != generation {
                    if activeStreamGeneration == generation {
                        rollbackInFlightResponseItems()
                    }
                    return
                }
                handleParsedEvent(
                    event,
                    parser: parser,
                    turnResponseID: &turnResponseID,
                    turnCompletedCleanly: &turnCompletedCleanly,
                    turnSawError: &turnSawError
                )
            }
            if !turnCompletedCleanly {
                inFlightResponseAppendedIndices.removeAll()
                resetServerChain()
            }
            lastConnectionActivityAt = nowProvider()
        } catch is CancellationError {
            if activeStreamGeneration == generation {
                rollbackInFlightResponseItems()
            }
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            if activeStreamGeneration == generation {
                rollbackInFlightResponseItems()
            }
            return
        } catch {
            if Task.isCancelled || activeStreamGeneration != generation {
                if activeStreamGeneration == generation {
                    rollbackInFlightResponseItems()
                }
                return
            }
            inFlightResponseAppendedIndices.removeAll()
            resetServerChain()
            telemetry.logError(error.localizedDescription, context: "ResponsesClient.stream")
            eventHandler?(.error(error.localizedDescription))
            throw error
        }
    }

    private func handleParsedEvent(
        _ event: ResponsesParsedEvent,
        parser: ResponsesSSEParser,
        turnResponseID: inout String?,
        turnCompletedCleanly: inout Bool,
        turnSawError: inout Bool
    ) {
        switch event {
        case .responseCreated(let responseID):
            if let responseID, !responseID.isEmpty {
                turnResponseID = responseID
            }
            eventHandler?(.responseCreated)

        case .assistantTextDelta(let delta):
            eventHandler?(.assistantTextDelta(delta))

        case .assistantTextDone(let fullText):
            if !fullText.isEmpty {
                let idx = conversationWindow.items.count
                conversationWindow.appendAssistantText(fullText)
                if conversationWindow.items.count > idx {
                    inFlightResponseAppendedIndices.append(idx)
                }
            }
            eventHandler?(.assistantTextDone(fullText))

        case .functionCall(let callID, let name, let argumentsJSON):
            let idx = conversationWindow.items.count
            conversationWindow.appendFunctionCall(
                callID: callID,
                name: name,
                argumentsJSON: argumentsJSON
            )
            if conversationWindow.items.count > idx {
                inFlightResponseAppendedIndices.append(idx)
            }
            eventHandler?(.functionCall(callID: callID, name: name, argumentsJSON: argumentsJSON))

        case .responseCompleted(let usage):
            if let usage {
                usageTotals.record(usage)
                telemetry.logResponsesUsage(
                    model: model,
                    reasoningEffort: reasoningEffort.rawValue,
                    inputTokens: usage.inputTokens,
                    cachedTokens: usage.cachedTokens,
                    outputTokens: usage.outputTokens,
                    reasoningTokens: usage.reasoningTokens
                )
            }
            inFlightResponseAppendedIndices.removeAll()
            let resolvedResponseID = turnResponseID ?? parser.lastResponseID
            if !parser.lastResponseWasIncomplete,
               !turnSawError,
               let rid = resolvedResponseID,
               !rid.isEmpty {
                // Assistant text & function calls from this turn were already recorded above,
                // so advancing `syncedItemCount` here guarantees the next chained turn sends
                // only strictly new user/tool delta items.
                lastServerResponseID = rid
                syncedItemCount = conversationWindow.items.count
                syncedPrunedScreenshotCount = conversationWindow.prunedScreenshotCount
                turnCompletedCleanly = true
            } else {
                resetServerChain()
            }
            eventHandler?(.responseDone)

        case .error(let message):
            turnSawError = true
            inFlightResponseAppendedIndices.removeAll()
            resetServerChain()
            telemetry.logError(message, context: "ResponsesClient.sse")
            eventHandler?(.error(message))

        case .streamDone:
            break
        }
    }

    private static func isPreviousResponseIDError(
        statusCode: Int,
        detail: String,
        previousResponseID: String
    ) -> Bool {
        guard statusCode == 400 || statusCode == 404 else { return false }
        let lower = detail.lowercased()
        if lower.contains("previous_response_id") || lower.contains("previous response") {
            return true
        }
        if !previousResponseID.isEmpty && detail.contains(previousResponseID) {
            return true
        }
        if statusCode == 404 && (lower.contains("not found") || lower.contains("not_found") || lower.contains("expired")) {
            return true
        }
        return false
    }

    private static func formatHTTPErrorDetail(body: Data, statusCode: Int) -> String {
        if let json = try? JSONSerialization.jsonObject(with: body, options: []) as? [String: Any],
           let extracted = ResponsesSSEParser.extractErrorMessage(from: json),
           !extracted.isEmpty {
            return String(extracted.prefix(400))
        }
        if let text = String(data: body, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            return String(text.prefix(400))
        }
        return HTTPURLResponse.localizedString(forStatusCode: statusCode)
    }
}
