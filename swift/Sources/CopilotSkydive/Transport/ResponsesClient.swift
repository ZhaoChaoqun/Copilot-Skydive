import CryptoKit
import Foundation
import os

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

// MARK: - Errors

public enum ResponsesError: LocalizedError, Equatable {
    case invalidEndpoint(String)
    case httpError(statusCode: Int, message: String)
    case streamProtocolError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint(let raw):
            return "无效的 Responses Responses 端点：\(raw)"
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
    case inputImage(jpegBase64: String, detail: ResponsesImageDetail, pruneMarker: String? = nil)
    case outputText(String)

    var isImage: Bool {
        if case .inputImage = self { return true }
        return false
    }

    var imagePruneMarker: String? {
        if case .inputImage(_, _, let marker) = self { return marker }
        return nil
    }
}

public enum ResponsesConversationItem: Sendable, Equatable {
    case message(role: ResponsesRole, content: [ResponsesContentPart])
}

/// Manages structured conversation turns for Azure `/openai/v1/responses` with append-only
/// prefix immutability by default (`maxRetainedScreenshots == nil`) so Azure Prompt Cache
/// prefix matching stays warm across turns, combined with Watermark Batch Pruning
/// (`imageWatermarkThreshold = 12`, retaining `4`) to cap visual token growth and TTFT while
/// staying well below Azure's 50-image chain limit. Optional per-turn sliding pruning activates
/// when an explicit positive `maxRetainedScreenshots` cap is configured.
public struct ResponsesConversationWindow: Sendable, Equatable {
    public static let prunedScreenshotMarker = "[previous screenshot pruned]"
    public static let archivedScreenshotMarker = "[previous screenshot archived]"
    public static let defaultMaxRetainedScreenshots: Int? = nil
    public static let imageWatermarkThreshold = 12
    public static let imageWatermarkRetainCount = 4
    public static let imageLimitRecoveryRetainCount = 12
    public static let minRetainedScreenshots = 1
    public static let maxAllowedRetainedScreenshots = 64
    /// High-watermark batch pruning for conversation text items so unbounded long-running sessions
    /// (e.g. `SKYDIVE_MAX_CONTINUATION_TURNS=0`) cannot exceed model context limits while keeping
    /// the prefix immutable between watermarks to preserve Azure Prompt Cache.
    public static let itemWatermarkThreshold = 160
    public static let itemWatermarkRetainTailCount = 80

    public private(set) var instructions: String
    public private(set) var promptCacheKey: String
    public let maxRetainedScreenshots: Int?
    public let imageWatermarkThreshold: Int
    public let imageWatermarkRetainCount: Int
    public private(set) var items: [ResponsesConversationItem]
    public private(set) var prunedScreenshotCount: Int
    public private(set) var prunedItemCount: Int

    public init(
        instructions: String = SkydiveSystemPrompt.buildSessionPrompt(),
        sessionID: String? = nil,
        maxRetainedScreenshots: Int? = ResponsesConversationWindow.defaultMaxRetainedScreenshots,
        imageWatermarkThreshold: Int = ResponsesConversationWindow.imageWatermarkThreshold,
        imageWatermarkRetainCount: Int = ResponsesConversationWindow.imageWatermarkRetainCount
    ) {
        self.instructions = instructions
        self.promptCacheKey = Self.makePromptCacheKey(sessionID: sessionID)
        self.maxRetainedScreenshots = maxRetainedScreenshots.map(Self.clampScreenshotLimit)
        let clampedThreshold = Self.clampWatermarkThreshold(imageWatermarkThreshold)
        self.imageWatermarkThreshold = clampedThreshold
        self.imageWatermarkRetainCount = Self.clampWatermarkRetainCount(
            imageWatermarkRetainCount,
            threshold: clampedThreshold
        )
        self.items = []
        self.prunedScreenshotCount = 0
        self.prunedItemCount = 0
    }

    public static func clampScreenshotLimit(_ value: Int) -> Int {
        min(max(value, minRetainedScreenshots), maxAllowedRetainedScreenshots)
    }

    public static func clampWatermarkThreshold(_ value: Int) -> Int {
        min(max(value, 2), maxAllowedRetainedScreenshots)
    }

    public static func clampWatermarkRetainCount(_ value: Int, threshold: Int) -> Int {
        let clampedThreshold = clampWatermarkThreshold(threshold)
        return min(max(value, minRetainedScreenshots), clampedThreshold - 1)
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
        prunedScreenshotCount = 0
        prunedItemCount = 0
        if rotateCacheKey {
            promptCacheKey = Self.makePromptCacheKey()
        }
    }

    public mutating func appendUserMessage(
        text: String?,
        jpegData: Data? = nil,
        imageDetail: ResponsesImageDetail = .auto
    ) {
        let images: [ScreenImageAttachment]
        if let jpegData, !jpegData.isEmpty {
            images = [ScreenImageAttachment(jpegData: jpegData)]
        } else {
            images = []
        }
        appendUserMessage(text: text, images: images, imageDetail: imageDetail)
    }

    /// Appends ONE `user` message carrying optional text plus zero or more
    /// `(caption, jpegData)` attachments, preserving append-only prompt cache prefix.
    ///
    /// Visual KV prefix-cache invariant: when all attached images are uncaptioned (such as initial
    /// user turns `t001-r01`, speculative turns, and single-frame continuations), `input_image`
    /// part(s) are placed BEFORE dynamic `input_text` (`Date`, `Time`, `Monotonic`, `User request`)
    /// so the prefix up through `input_image` is byte-for-byte identical between out-of-band
    /// speech-start visual KV warmup and the real user turn. Multi-step captioned batch turns retain
    /// leading text followed by paired `(caption, input_image)` parts in chronological order.
    public mutating func appendUserMessage(
        text: String?,
        images: [ScreenImageAttachment],
        imageDetail: ResponsesImageDetail = .auto
    ) {
        var parts: [ResponsesContentPart] = []
        let nonEmptyImages = images.filter { !$0.jpegData.isEmpty }
        let hasAnyCaption = nonEmptyImages.contains { img in
            guard let caption = img.caption?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                return false
            }
            return !caption.isEmpty
        }

        if !nonEmptyImages.isEmpty && !hasAnyCaption {
            for img in nonEmptyImages {
                parts.append(.inputImage(
                    jpegBase64: img.jpegData.base64EncodedString(),
                    detail: imageDetail,
                    pruneMarker: img.pruneMarker
                ))
            }
            if let text, !text.isEmpty {
                parts.append(.inputText(text))
            }
        } else {
            if let text, !text.isEmpty {
                parts.append(.inputText(text))
            }
            for img in nonEmptyImages {
                if let caption = img.caption?.trimmingCharacters(in: .whitespacesAndNewlines), !caption.isEmpty {
                    parts.append(.inputText(caption))
                }
                parts.append(.inputImage(
                    jpegBase64: img.jpegData.base64EncodedString(),
                    detail: imageDetail,
                    pruneMarker: img.pruneMarker
                ))
            }
        }
        guard !parts.isEmpty else { return }
        items.append(.message(role: .user, content: parts))
        pruneExcessItemsInPlace()
        if !nonEmptyImages.isEmpty {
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
        pruneExcessItemsInPlace()
        pruneExcessScreenshotsInPlace()
    }

    public mutating func appendAssistantText(_ text: String) {
        guard !text.isEmpty else { return }
        items.append(.message(role: .assistant, content: [.outputText(text)]))
    }

    /// Removes items at the specified indices (used to roll back partial assistant items
    /// emitted by an aborted in-flight stream without disturbing user or completed items).
    @discardableResult
    public mutating func removeItems(at indices: [Int]) -> Int {
        let uniqueDescending = Set(indices).filter { $0 >= 0 && $0 < items.count }.sorted(by: >)
        for idx in uniqueDescending {
            items.remove(at: idx)
        }
        return uniqueDescending.count
    }

    /// Forces pruning of the oldest screenshots so at most `maxRetained` most recent images remain.
    /// Each pruned image is replaced in-place with its custom `pruneMarker` if present, otherwise `defaultMarker`.
    /// Returns the number of screenshots pruned in this call.
    @discardableResult
    public mutating func pruneScreenshotsToRetain(
        _ maxRetained: Int,
        defaultMarker: String = ResponsesConversationWindow.archivedScreenshotMarker
    ) -> Int {
        let targetRetained = max(0, maxRetained)
        var imageLocations: [(itemIndex: Int, partIndex: Int)] = []
        for (itemIdx, item) in items.enumerated() {
            if case .message(_, let parts) = item {
                for (partIdx, part) in parts.enumerated() where part.isImage {
                    imageLocations.append((itemIdx, partIdx))
                }
            }
        }
        let excess = imageLocations.count - targetRetained
        guard excess > 0 else { return 0 }

        for loc in imageLocations.prefix(excess) {
            if case .message(let role, var parts) = items[loc.itemIndex] {
                let marker = parts[loc.partIndex].imagePruneMarker ?? defaultMarker
                parts[loc.partIndex] = .inputText(marker)
                items[loc.itemIndex] = .message(role: role, content: parts)
                prunedScreenshotCount += 1
            }
        }
        return excess
    }

    /// Automatic screenshot pruning policy:
    /// - When an explicit `maxRetainedScreenshots` cap is configured, slides per-turn to that cap.
    /// - In default mode (`maxRetainedScreenshots == nil`), stays strictly append-only until the window
    ///   reaches `imageWatermarkThreshold` (default `12` images), then batch-prunes the oldest images down to
    ///   `imageWatermarkRetainCount` (default `4` images) so KV Prompt Cache only refreshes once every `8` images.
    @discardableResult
    private mutating func pruneExcessScreenshotsInPlace() -> Int {
        if let maxRetained = maxRetainedScreenshots {
            return pruneScreenshotsToRetain(maxRetained, defaultMarker: Self.prunedScreenshotMarker)
        }
        guard retainedScreenshotCount >= imageWatermarkThreshold else { return 0 }
        return pruneScreenshotsToRetain(
            imageWatermarkRetainCount,
            defaultMarker: Self.archivedScreenshotMarker
        )
    }

    /// High-watermark batch pruning of older conversation items to keep unbounded sessions within context limits
    /// while preserving the initial user goal item and the latest `itemWatermarkRetainTailCount` items.
    @discardableResult
    public mutating func pruneExcessItemsInPlace(
        threshold: Int = ResponsesConversationWindow.itemWatermarkThreshold,
        retainTailCount: Int = ResponsesConversationWindow.itemWatermarkRetainTailCount
    ) -> Int {
        let effectiveThreshold = max(4, threshold)
        let effectiveTail = max(1, min(retainTailCount, effectiveThreshold - 2))
        guard items.count >= effectiveThreshold,
              let head = items.first else {
            return 0
        }
        let droppedCount = items.count - 1 - effectiveTail
        guard droppedCount > 0 else { return 0 }
        let tail = Array(items.suffix(effectiveTail))
        let summaryMarker = ResponsesConversationItem.message(
            role: .user,
            content: [.inputText("[earlier \(droppedCount) conversation items archived to stay within context window]")]
        )
        items = [head, summaryMarker] + tail
        prunedItemCount += droppedCount
        return droppedCount
    }

    /// Serializes conversation items into the Responses API `"input"` JSON array.
    /// Pass `fromItemIndex > 0` to serialize only delta items appended since the last synced
    /// server `previous_response_id`, while still including the latest tail context hints.
    public func serializedInput(fromItemIndex startIndex: Int = 0) -> [[String: Any]] {
        let clampedStart = max(0, min(startIndex, items.count))
        let slice = items[clampedStart...]
        var out: [[String: Any]] = []
        out.reserveCapacity(slice.count)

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
                    case .inputImage(let jpegBase64, let detail, _):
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
            }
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
    case assistantRefusalDelta(String)
    case assistantRefusalDone(String)
    case responseCompleted(
        usage: ResponsesUsage?,
        metadata: ResponseTerminalMetadata = ResponseTerminalMetadata(outcome: .completed, responseStatus: "completed")
    )
    case responseIncomplete(
        usage: ResponsesUsage?,
        metadata: ResponseTerminalMetadata = ResponseTerminalMetadata(outcome: .incompleteUnknown(reason: nil), responseStatus: "incomplete")
    )
    case error(String, metadata: ResponseTerminalMetadata? = nil)
    case streamDone

    fileprivate var hasAssistantOutput: Bool {
        switch self {
        case .assistantTextDelta(let text),
             .assistantTextDone(let text),
             .assistantRefusalDelta(let text),
             .assistantRefusalDone(let text):
            return !text.isEmpty
        default:
            return false
        }
    }
}

/// Usage presence breakdown parsed from Azure `/openai/v1/responses` terminal payloads so
/// missing `usage`, empty/malformed `usage: {}`, and explicit `0/0` usage are never conflated.
public struct ResponsesParsedUsageInfo: Sendable, Equatable {
    public let usagePresent: Bool
    public let inputTokensPresent: Bool
    public let outputTokensPresent: Bool
    public let inputTokens: Int?
    public let outputTokens: Int?
    public let cachedTokens: Int?
    public let reasoningTokens: Int?
    public let usage: ResponsesUsage?

    public init(
        usagePresent: Bool = false,
        inputTokensPresent: Bool = false,
        outputTokensPresent: Bool = false,
        inputTokens: Int? = nil,
        outputTokens: Int? = nil,
        cachedTokens: Int? = nil,
        reasoningTokens: Int? = nil,
        usage: ResponsesUsage? = nil
    ) {
        self.usagePresent = usagePresent
        self.inputTokensPresent = inputTokensPresent
        self.outputTokensPresent = outputTokensPresent
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedTokens = cachedTokens
        self.reasoningTokens = reasoningTokens
        self.usage = usage
    }
}

/// Byte-accurate, zero-dependency incremental SSE parser for Azure `/openai/v1/responses`.
///
/// Buffers raw UTF-8 bytes until line boundaries (`\n`, `\r\n`, or `\r`) so arbitrary chunk splits
/// — including multi-byte Chinese/emoji sequences split across TCP packets — decode cleanly without corruption.
public struct ResponsesSSEParser: Sendable {
    private var byteBuffer: [UInt8] = []
    private var seenFirstLine = false
    private var pendingCR = false

    private var currentEvent: String?
    private var currentID: String?
    private var dataLines: [String] = []

    private var accumulatedText = ""
    private var emittedTextDone = false
    private var accumulatedRefusalText = ""
    private var emittedRefusalDone = false
    private var emittedResponseCompleted = false
    private var deltaCount = 0
    private var firstDeltaChars = 0
    private var totalTextChars = 0
    private var refusalChars = 0
    private var hasRefusalContent = false
    public private(set) var lastResponseID: String?
    public private(set) var lastResponseWasIncomplete = false
    public private(set) var lastTerminalMetadata = ResponseTerminalMetadata()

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
            deltaCount += 1
            if deltaCount == 1 {
                firstDeltaChars = delta.count
            }
            totalTextChars += delta.count
            accumulatedText += delta
            emittedTextDone = false
            return [.assistantTextDelta(delta)]

        case "response.output_text.done":
            let text = (json["text"] as? String) ?? accumulatedText
            if deltaCount == 0 && !text.isEmpty {
                totalTextChars = max(totalTextChars, text.count)
            }
            accumulatedText = ""
            emittedTextDone = true
            return [.assistantTextDone(text)]

        case "response.refusal.delta":
            guard let delta = json["delta"] as? String, !delta.isEmpty else { return [] }
            hasRefusalContent = true
            accumulatedRefusalText += delta
            refusalChars += delta.count
            emittedRefusalDone = false
            return [.assistantRefusalDelta(delta)]

        case "response.refusal.done":
            let refusal = (json["refusal"] as? String)
                ?? (json["text"] as? String)
                ?? accumulatedRefusalText
            hasRefusalContent = true
            if refusalChars == 0 && !refusal.isEmpty {
                refusalChars = refusal.count
            }
            accumulatedRefusalText = ""
            emittedRefusalDone = true
            return [.assistantRefusalDone(refusal)]

        case "response.completed", "response.incomplete":
            var events: [ResponsesParsedEvent] = []
            let responseObj = json["response"] as? [String: Any]
            if let rid = responseObj?["id"] as? String, !rid.isEmpty {
                lastResponseID = rid
            }
            let responseStatus = (responseObj?["status"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            lastResponseWasIncomplete = (eventType == "response.incomplete") || (responseStatus == "incomplete")

            let incompleteReason = Self.extractIncompleteReason(from: json, responseObj: responseObj)
            let contentFilters = Self.parseContentFilters(from: json, responseObj: responseObj)
            let outputInspection = Self.inspectOutputContent(from: responseObj)
            if outputInspection.hasRefusal {
                hasRefusalContent = true
                if let fallbackRefusal = outputInspection.fallbackRefusalText, !fallbackRefusal.isEmpty {
                    refusalChars = max(refusalChars, fallbackRefusal.count)
                }
            }
            if let fallbackOutput = outputInspection.fallbackOutputText, !fallbackOutput.isEmpty, deltaCount == 0 {
                totalTextChars = max(totalTextChars, fallbackOutput.count)
            }

            let usageInfo = Self.parseUsageInfo(from: json)
            let outcome = Self.classifyOutcome(
                isIncomplete: lastResponseWasIncomplete,
                incompleteReason: incompleteReason,
                contentFilters: contentFilters,
                hasRefusalContent: hasRefusalContent
            )

            // Emit refusal done strictly via refusal channel (never into text/DSL).
            if !emittedRefusalDone {
                if !accumulatedRefusalText.isEmpty {
                    events.append(.assistantRefusalDone(accumulatedRefusalText))
                    accumulatedRefusalText = ""
                    emittedRefusalDone = true
                } else if let fallbackRefusal = outputInspection.fallbackRefusalText, !fallbackRefusal.isEmpty {
                    events.append(.assistantRefusalDone(fallbackRefusal))
                    emittedRefusalDone = true
                }
            }

            // Flush any text deltas if the stream omitted `response.output_text.done`,
            // while refusing to inject fallback refusal/filtered text into assistant text output.
            if !emittedTextDone && !accumulatedText.isEmpty {
                if !outcome.isFilteredOrRefused {
                    events.append(.assistantTextDone(accumulatedText))
                }
                accumulatedText = ""
                emittedTextDone = true
            } else if !emittedTextDone,
                      !outcome.isFilteredOrRefused,
                      let fallbackText = outputInspection.fallbackOutputText,
                      !fallbackText.isEmpty {
                events.append(.assistantTextDone(fallbackText))
                emittedTextDone = true
            }

            let terminalMeta = ResponseTerminalMetadata(
                outcome: outcome,
                responseID: lastResponseID,
                responseStatus: responseStatus ?? (lastResponseWasIncomplete ? "incomplete" : "completed"),
                incompleteReason: incompleteReason,
                contentFilters: contentFilters,
                outputContentTypes: outputInspection.contentTypes,
                hasRefusalContent: hasRefusalContent,
                usagePresent: usageInfo.usagePresent,
                inputTokensPresent: usageInfo.inputTokensPresent,
                outputTokensPresent: usageInfo.outputTokensPresent,
                inputTokens: usageInfo.inputTokens,
                outputTokens: usageInfo.outputTokens,
                cachedTokens: usageInfo.cachedTokens,
                reasoningTokens: usageInfo.reasoningTokens,
                firstDeltaChars: firstDeltaChars,
                deltaCount: deltaCount,
                totalTextChars: totalTextChars,
                refusalChars: refusalChars
            )
            lastTerminalMetadata = terminalMeta

            if !emittedResponseCompleted {
                emittedResponseCompleted = true
                if lastResponseWasIncomplete {
                    events.append(.responseIncomplete(usage: usageInfo.usage, metadata: terminalMeta))
                } else {
                    events.append(.responseCompleted(usage: usageInfo.usage, metadata: terminalMeta))
                }
            }
            return events

        case "response.failed":
            let responseObj = json["response"] as? [String: Any]
            if let rid = responseObj?["id"] as? String, !rid.isEmpty {
                lastResponseID = rid
            }
            let msg = Self.extractErrorMessage(from: json) ?? "Response failed"
            let incompleteReason = Self.extractIncompleteReason(from: json, responseObj: responseObj)
            let contentFilters = Self.parseContentFilters(from: json, responseObj: responseObj)
            let usageInfo = Self.parseUsageInfo(from: json)
            let filterReason = Self.extractContentFilterErrorReason(
                from: json,
                responseObj: responseObj,
                incompleteReason: incompleteReason,
                contentFilters: contentFilters
            )
            let outcome: ResponseOutcome = filterReason.map { .filtered(reason: $0) } ?? .failed(message: msg)
            let terminalMeta = ResponseTerminalMetadata(
                outcome: outcome,
                responseID: lastResponseID,
                responseStatus: (responseObj?["status"] as? String)?.lowercased() ?? "failed",
                incompleteReason: incompleteReason ?? filterReason,
                contentFilters: contentFilters,
                hasRefusalContent: hasRefusalContent,
                usagePresent: usageInfo.usagePresent,
                inputTokensPresent: usageInfo.inputTokensPresent,
                outputTokensPresent: usageInfo.outputTokensPresent,
                inputTokens: usageInfo.inputTokens,
                outputTokens: usageInfo.outputTokens,
                cachedTokens: usageInfo.cachedTokens,
                reasoningTokens: usageInfo.reasoningTokens,
                firstDeltaChars: firstDeltaChars,
                deltaCount: deltaCount,
                totalTextChars: totalTextChars,
                refusalChars: refusalChars
            )
            lastTerminalMetadata = terminalMeta
            return [.error(msg, metadata: terminalMeta)]

        case "error":
            let msg = Self.extractErrorMessage(from: json) ?? "Responses API stream error"
            let contentFilters = Self.parseContentFilters(from: json, responseObj: nil)
            if let filterReason = Self.extractContentFilterErrorReason(
                from: json,
                responseObj: nil,
                incompleteReason: nil,
                contentFilters: contentFilters
            ) {
                let terminalMeta = ResponseTerminalMetadata(
                    outcome: .filtered(reason: filterReason),
                    responseID: lastResponseID,
                    responseStatus: "failed",
                    incompleteReason: filterReason,
                    contentFilters: contentFilters,
                    hasRefusalContent: hasRefusalContent,
                    firstDeltaChars: firstDeltaChars,
                    deltaCount: deltaCount,
                    totalTextChars: totalTextChars,
                    refusalChars: refusalChars
                )
                lastTerminalMetadata = terminalMeta
                return [.error(msg, metadata: terminalMeta)]
            }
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

    // MARK: - JSON extraction helpers

    private static func parseStrictInt(_ raw: Any?) -> Int? {
        guard let raw else { return nil }
        // Guard pure Swift Bool literals via exact metatype check (`is Bool` must NEVER be used here
        // because Objective-C `__NSCFNumber(0)` / `__NSCFNumber(1)` from JSONSerialization bridge to Bool).
        if type(of: raw) == Bool.self {
            return nil
        }
        if let num = raw as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return nil
            }
            let doubleVal = num.doubleValue
            guard doubleVal.isFinite, doubleVal == floor(doubleVal) else { return nil }
            return num.intValue
        }
        return nil
    }

    public static func parseUsageInfo(from json: [String: Any]) -> ResponsesParsedUsageInfo {
        let usageObj: [String: Any]?
        if let response = json["response"] as? [String: Any],
           let u = response["usage"] as? [String: Any] {
            usageObj = u
        } else if let u = json["usage"] as? [String: Any] {
            usageObj = u
        } else {
            usageObj = nil
        }
        guard let usageObj else {
            return ResponsesParsedUsageInfo(usagePresent: false)
        }

        let inputTokens = parseStrictInt(usageObj["input_tokens"])
        let outputTokens = parseStrictInt(usageObj["output_tokens"])
        let inputDetails = usageObj["input_tokens_details"] as? [String: Any]
        let outputDetails = usageObj["output_tokens_details"] as? [String: Any]
        let cachedTokens = parseStrictInt(inputDetails?["cached_tokens"])
        let reasoningTokens = parseStrictInt(outputDetails?["reasoning_tokens"])

        let hasAnyValidCount = (inputTokens != nil || outputTokens != nil)
        let usage: ResponsesUsage? = hasAnyValidCount
            ? ResponsesUsage(
                inputTokens: inputTokens ?? 0,
                outputTokens: outputTokens ?? 0,
                cachedTokens: cachedTokens ?? 0,
                reasoningTokens: reasoningTokens ?? 0
            )
            : nil

        return ResponsesParsedUsageInfo(
            usagePresent: true,
            inputTokensPresent: inputTokens != nil,
            outputTokensPresent: outputTokens != nil,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            cachedTokens: cachedTokens,
            reasoningTokens: reasoningTokens,
            usage: usage
        )
    }

    public static func parseUsage(from json: [String: Any]) -> ResponsesUsage? {
        parseUsageInfo(from: json).usage
    }

    private static func extractIncompleteReason(
        from json: [String: Any],
        responseObj: [String: Any]?
    ) -> String? {
        let nested = (responseObj?["incomplete_details"] as? [String: Any])?["reason"] as? String
        let top = (json["incomplete_details"] as? [String: Any])?["reason"] as? String
        let raw = (nested ?? top)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return (raw?.isEmpty == false) ? raw : nil
    }

    /// Parses redacted Azure `content_filters` metadata without ever retaining raw text snippets.
    public static func parseContentFilters(
        from json: [String: Any],
        responseObj: [String: Any]? = nil
    ) -> [ResponseContentFilterSummary] {
        var summaries: [ResponseContentFilterSummary] = []

        func appendFromValue(_ rawValue: Any?) {
            if let array = rawValue as? [[String: Any]] {
                for entry in array {
                    if let summary = parseSingleContentFilterDict(entry) {
                        summaries.append(summary)
                    }
                }
            } else if let dict = rawValue as? [String: Any] {
                if let summary = parseSingleContentFilterDict(dict) {
                    summaries.append(summary)
                }
            }
        }

        appendFromValue(responseObj?["content_filters"])
        if summaries.isEmpty {
            appendFromValue(json["content_filters"])
        }
        if let output = responseObj?["output"] as? [[String: Any]] {
            for item in output {
                appendFromValue(item["content_filters"])
            }
        }
        let errorDicts = [
            (responseObj?["error"] as? [String: Any]),
            (json["error"] as? [String: Any]),
        ].compactMap { $0 }
        for errDict in errorDicts {
            appendFromValue(errDict["content_filters"])
            if let inner = errDict["innererror"] as? [String: Any] {
                appendFromValue(inner["content_filter_result"])
                appendFromValue(inner["content_filter_results"])
                appendFromValue(inner["content_filters"])
            }
        }
        return summaries
    }

    private static func parseSingleContentFilterDict(_ dict: [String: Any]) -> ResponseContentFilterSummary? {
        let blocked = dict["blocked"] as? Bool
        let sourceType = (dict["source_type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        var filteredCategories = Set<String>()
        var detectedCategories = Set<String>()

        func collectCategories(from container: [String: Any]) {
            for (key, value) in container {
                if key == "blocked" || key == "source_type" || key == "text" || key == "snippet" {
                    continue
                }
                if let catDict = value as? [String: Any] {
                    // Strictly distinguish enforcement (`filtered == true || blocked == true`)
                    // from diagnostic-only annotation (`detected == true, filtered == false`).
                    let isFiltered = (catDict["filtered"] as? Bool) == true
                        || (catDict["blocked"] as? Bool) == true
                    if isFiltered {
                        filteredCategories.insert(key)
                    }
                    if (catDict["detected"] as? Bool) == true {
                        detectedCategories.insert(key)
                    }
                }
            }
        }

        if let nested = dict["content_filter_results"] as? [String: Any] {
            collectCategories(from: nested)
        }
        if let nestedSingle = dict["content_filter_result"] as? [String: Any] {
            collectCategories(from: nestedSingle)
        }
        if let results = dict["results"] as? [String: Any] {
            collectCategories(from: results)
        }
        collectCategories(from: dict)

        let cleanSource = (sourceType?.isEmpty == false) ? sourceType : nil
        guard blocked != nil || cleanSource != nil || !filteredCategories.isEmpty || !detectedCategories.isEmpty else {
            return nil
        }
        return ResponseContentFilterSummary(
            blocked: blocked,
            sourceType: cleanSource,
            filteredCategories: filteredCategories.sorted(),
            detectedCategories: detectedCategories.sorted()
        )
    }

    /// Detects explicit Azure safety / content-filter enforcement inside `response.failed` or HTTP 400 error JSON.
    public static func extractContentFilterErrorReason(
        from json: [String: Any],
        responseObj: [String: Any]? = nil,
        incompleteReason: String? = nil,
        contentFilters: [ResponseContentFilterSummary] = []
    ) -> String? {
        if let reason = incompleteReason, reason == "content_filter" || reason.contains("content_filter") {
            return reason
        }
        if let enforced = contentFilters.first(where: \.isFilteredOrBlocked) {
            return enforced.filteredCategories.first ?? enforced.sourceType ?? "content_filter"
        }
        let candidates = [
            responseObj?["error"] as? [String: Any],
            json["error"] as? [String: Any],
            json
        ].compactMap { $0 }
        for err in candidates {
            if let code = (err["code"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !code.isEmpty {
                let lower = code.lowercased()
                if lower == "content_filter" || lower.contains("content_filter") || lower == "responsibleaipolicyviolation" {
                    return lower == "responsibleaipolicyviolation" ? "content_filter" : lower
                }
            }
            if let inner = err["innererror"] as? [String: Any],
               let innerCode = (inner["code"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !innerCode.isEmpty {
                let lower = innerCode.lowercased()
                if lower == "responsibleaipolicyviolation" || lower.contains("content_filter") {
                    return "content_filter"
                }
            }
        }
        return nil
    }

    private struct OutputContentInspection {
        let contentTypes: [String]
        let hasRefusal: Bool
        let fallbackOutputText: String?
        let fallbackRefusalText: String?
    }

    private static func inspectOutputContent(from responseObj: [String: Any]?) -> OutputContentInspection {
        guard let output = responseObj?["output"] as? [[String: Any]] else {
            return OutputContentInspection(
                contentTypes: [],
                hasRefusal: false,
                fallbackOutputText: nil,
                fallbackRefusalText: nil
            )
        }
        var contentTypes: [String] = []
        var textPieces: [String] = []
        var refusalPieces: [String] = []
        var hasRefusal = false
        for item in output {
            let itemType = item["type"] as? String
            if let content = item["content"] as? [[String: Any]] {
                for part in content {
                    guard let partType = (part["type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !partType.isEmpty else {
                        continue
                    }
                    contentTypes.append(partType)
                    if partType == "output_text", itemType == "message",
                       let text = part["text"] as? String, !text.isEmpty {
                        textPieces.append(text)
                    } else if partType == "refusal" {
                        hasRefusal = true
                        let refText = (part["refusal"] as? String) ?? (part["text"] as? String)
                        if let refText, !refText.isEmpty {
                            refusalPieces.append(refText)
                        }
                    }
                }
            } else if let itemType, !itemType.isEmpty {
                contentTypes.append(itemType)
            }
        }
        return OutputContentInspection(
            contentTypes: contentTypes,
            hasRefusal: hasRefusal,
            fallbackOutputText: textPieces.isEmpty ? nil : textPieces.joined(),
            fallbackRefusalText: refusalPieces.isEmpty ? nil : refusalPieces.joined()
        )
    }

    public static func classifyOutcome(
        isIncomplete: Bool,
        incompleteReason: String?,
        contentFilters: [ResponseContentFilterSummary],
        hasRefusalContent: Bool
    ) -> ResponseOutcome {
        if let reason = incompleteReason, reason == "content_filter" || reason.contains("content_filter") {
            return .filtered(reason: reason)
        }
        if let filteredEntry = contentFilters.first(where: \.isFilteredOrBlocked) {
            let detail = incompleteReason
                ?? filteredEntry.filteredCategories.first
                ?? filteredEntry.sourceType
                ?? "content_filter"
            return .filtered(reason: detail)
        }
        if hasRefusalContent {
            return .refused(reason: incompleteReason ?? "model_refusal")
        }
        if isIncomplete {
            if incompleteReason == "max_output_tokens" {
                return .outputLimit
            }
            return .incompleteUnknown(reason: incompleteReason)
        }
        return .completed
    }

    public static func extractErrorMessage(from json: [String: Any]) -> String? {
        let nested = (json["response"] as? [String: Any])?["error"] as? [String: Any]
        for error in [nested, json["error"] as? [String: Any], json].compactMap({ $0 }) {
            let code = error["code"] as? String
            if let message = error["message"] as? String, !message.isEmpty {
                return code.map { "[\($0)] \(message)" } ?? message
            }
            if let code, ResponsesRateLimitGate.isRateLimit(code) { return "[\(code)] Too many requests" }
        }
        return nil
    }
}

// MARK: - Streaming HTTP Transport Abstraction

/// Streaming HTTP response returned by `URLSession` or mocked in deterministic unit tests.
public struct ResponsesHTTPStreamResponse: Sendable {
    public let statusCode: Int
    public let chunks: AsyncThrowingStream<Data, Error>
    public let retryAfter: TimeInterval?
    public let requestID: String?

    public init(
        statusCode: Int,
        chunks: AsyncThrowingStream<Data, Error>,
        retryAfter: TimeInterval? = nil,
        requestID: String? = nil
    ) {
        self.statusCode = statusCode
        self.chunks = chunks
        self.retryAfter = retryAfter
        self.requestID = requestID
    }

    /// Case-insensitive Azure / APIM request-ID extraction (`apim-request-id` > `x-request-id` > `x-ms-request-id`).
    public static func extractRequestID(from response: HTTPURLResponse?) -> String? {
        guard let response else { return nil }
        for header in ["apim-request-id", "x-request-id", "x-ms-request-id"] {
            if let raw = response.value(forHTTPHeaderField: header)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty {
                return raw
            }
        }
        return nil
    }
}

public typealias ResponsesStreamExecutor = @Sendable (URLRequest) async throws -> ResponsesHTTPStreamResponse
public typealias ResponsesPrewarmHandler = @Sendable (URLRequest) async throws -> Int
public typealias ResponsesKVWarmupExecutor = @Sendable (URLRequest) async throws -> (data: Data, statusCode: Int)

/// Explicit outcome of `ResponsesClient.prewarmKVCache(maxIdleSeconds:)` so callers can decide
/// whether falling through to TCP/TLS `HEAD` connection prewarm is appropriate.
public enum ResponsesKVWarmupOutcome: String, Sendable, Equatable {
    case warmed
    case skippedDisabled = "disabled"
    case skippedXCTest = "xctest_disabled"
    case skippedCooldown = "already_warm"
    case skippedFlickerCooldown = "flicker_cooldown"
    case rateLimited = "rate_limit_cooldown"
    case skippedRealTurnCompleted = "real_turn_completed"
    case skippedActiveTurn = "active_turn"
    case coalescedInFlight = "in_flight"
    case cancelled
    case disconnected
    case failed

    /// Returns `false` when KV warmup already warmed the shared `URLSession` (`.warmed`) or aborted
    /// because a real turn is active/preparing, the warmup was cancelled, or the client was explicitly
    /// disconnected — in which case callers must NOT fall through to a `HEAD` connection prewarm.
    public var shouldAllowConnectionPrewarmFallback: Bool {
        switch self {
        case .warmed, .skippedActiveTurn, .cancelled, .disconnected, .rateLimited:
            return false
        case .skippedDisabled, .skippedXCTest, .skippedCooldown, .skippedFlickerCooldown,
             .skippedRealTurnCompleted, .coalescedInFlight, .failed:
            return true
        }
    }
}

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

    func executeNonStreaming(_ request: URLRequest) async throws -> (data: Data, statusCode: Int, retryAfter: TimeInterval?) {
        try Task.checkCancellation()
        guard let session = currentSession() else {
            throw URLError(.cancelled)
        }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (data, status, ResponsesRateLimitGate.retryAfter(response as? HTTPURLResponse))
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
        let httpResponse = response as? HTTPURLResponse
        let status = httpResponse?.statusCode ?? 0
        let (cont, stream) = takeResponseContinuation(forTaskID: dataTask.taskIdentifier)
        if let cont, let stream {
            cont.resume(returning: ResponsesHTTPStreamResponse(
                statusCode: status,
                chunks: stream,
                retryAfter: ResponsesRateLimitGate.retryAfter(httpResponse),
                requestID: ResponsesHTTPStreamResponse.extractRequestID(from: httpResponse)
            ))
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
    public static let defaultKVWarmupMaxIdleSeconds: TimeInterval = 240
    public static let defaultVisualKVWarmupDedupSeconds: TimeInterval = 30
    public static let defaultVisualKVWarmupMinIntervalSeconds: TimeInterval = 3
    public static let kvWarmupMaxOutputTokens: Int = 16
    public static let kvWarmupProbeText: String = "Reply with ok."
    private static let responsesPathSuffix = "/openai/v1/responses"
    private static let openAIV1Suffix = "/openai/v1"

    private struct KVWarmupPrefixKey: Hashable, Sendable {
        let instructionsHash: String
        let promptCacheKey: String
        let reasoningEffort: String
    }

    private struct VisualKVWarmupScope: Hashable, Sendable {
        let prefixKey: KVWarmupPrefixKey
        let conversationStateVersion: UInt64
    }

    private struct VisualKVWarmupKey: Hashable, Sendable {
        let prefixKey: KVWarmupPrefixKey
        let previousResponseID: String?
        let conversationStateVersion: UInt64
        let imageDetail: ResponsesImageDetail
        let frameHash: String
    }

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
    private let kvWarmupExecutorOverride: ResponsesKVWarmupExecutor?
    private let nowProvider: @Sendable () -> CFAbsoluteTime

    private let _rateLimitGate: ResponsesRateLimitGate
    public nonisolated var rateLimitGate: ResponsesRateLimitGate? { _rateLimitGate }
    private let retrySleep: @Sendable (TimeInterval) async throws -> Void
    private nonisolated let activeImageCount = OSAllocatedUnfairLock(initialState: 0)
    private var conversationWindow: ResponsesConversationWindow {
        didSet {
            let count = conversationWindow.retainedScreenshotCount
            activeImageCount.withLock { $0 = count }
        }
    }
    private let managesSystemPrompt: Bool
    private let userCustomInstructions: String?
    private var frozenMemorySnapshot: String?
    private let memorySnapshotLoader: (@Sendable () -> String?)?
    private var lastSyncedPictureWidth: Int?
    private var lastSyncedPictureHeight: Int?
    private var lastSyncedPointsPerPixel: Double?
    private var lastSyncedCursorSpeedPreset: CursorSpeedPreset = CursorSpeedPreset.loadSaved()
    private var reasoningEffort: ResponsesReasoningEffort
    private var usageTotals = ResponsesUsageTotals()
    private var audioSink: (@Sendable (Data) async -> Void)?

    private final class AtomicGenerationCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var current: UInt64 = 0

        func next() -> UInt64 {
            lock.lock()
            current &+= 1
            if current == 0 { current = 1 }
            let value = current
            lock.unlock()
            return value
        }
    }

    private var versionedEventHandler: (@Sendable (RealtimeEvent, UInt64?) -> Void)?
    private var isConnected = false
    private var isExplicitlyDisconnected = false
    private var isPreparingResponse = false
    private var streamBridge: ResponsesURLSessionStreamBridge?
    private var activeStreamTask: Task<Void, Error>?
    private let generationCounter = AtomicGenerationCounter()
    private var activeStreamGeneration: UInt64 = 0
    private var retriedRateLimitGeneration: UInt64?
    private var rateLimitedGeneration: UInt64?
    private var lastConnectionActivityAt: CFAbsoluteTime?
    private var prewarmTask: Task<Void, Never>?
    private var prewarmGeneration: UInt64 = 0
    private var prewarmWaiters: Set<UUID> = []
    private var prewarmRunCount: Int = 0
    private var kvWarmupTask: Task<ResponsesKVWarmupOutcome, Never>?
    private var kvWarmupInFlightPrefix: KVWarmupPrefixKey?
    private var kvWarmupGeneration: UInt64 = 0
    private struct PromotedSpeculativeRollbackSnapshot: Sendable {
        let id: UUID
        let promotedGeneration: UInt64
        var postPromoteVersion: UInt64
        let window: ResponsesConversationWindow
        let lastServerResponseID: String?
        let syncedItemCount: Int
        let syncedPrunedScreenshotCount: Int
        let syncedPrunedItemCount: Int
        let committedItemCount: Int
        let usageTotals: ResponsesUsageTotals
        let completedRealTurnInConversation: Bool
        let completedRealTurnPrefixes: Set<KVWarmupPrefixKey>
        let prePrunePrefix: (window: ResponsesConversationWindow, responseID: String)?
    }

    private struct RequestDiagnosticContext: Sendable {
        let usedPreviousResponseID: Bool
        let transmittedImageCount: Int
    }

    private final class SpeculativeEntry {
        let id: UUID
        let userText: String
        let attachedImages: [ScreenImageAttachment]
        let baseVersion: UInt64
        let turnPrefixKey: KVWarmupPrefixKey
        let requestContext: RequestDiagnosticContext
        let utteranceID: String?
        let attempt: SpeculativeAttemptState
        var task: Task<Void, Never>?

        var isDiscarded: Bool = false
        var isPromoted: Bool = false
        var promotedGeneration: UInt64?

        var receivedResponseCreated: Bool = false
        var emittedOutput = false
        var responseID: String?
        var httpStatusCode: Int?
        var requestID: String?
        var bufferedDeltas: [String] = []
        var fullAssistantTextIfNoDeltas: String?
        var finalAssistantTextForWindow: String?
        var usage: ResponsesUsage?
        var terminalMetadata: ResponseTerminalMetadata?
        var isCompleted: Bool = false
        var isIncomplete: Bool = false
        var sawError: Bool = false
        var errorMessage: String?

        init(
            id: UUID = UUID(),
            userText: String,
            attachedImages: [ScreenImageAttachment],
            baseVersion: UInt64,
            turnPrefixKey: KVWarmupPrefixKey,
            requestContext: RequestDiagnosticContext,
            utteranceID: String? = nil,
            attempt: SpeculativeAttemptState = SpeculativeAttemptState()
        ) {
            self.id = id
            self.userText = userText
            self.attachedImages = attachedImages
            self.baseVersion = baseVersion
            self.turnPrefixKey = turnPrefixKey
            self.requestContext = requestContext
            self.utteranceID = utteranceID
            self.attempt = attempt
        }
    }

    private var kvWarmupWaiters: Set<UUID> = []
    private var kvWarmupLastWarmedAt: [KVWarmupPrefixKey: CFAbsoluteTime] = [:]
    private var kvWarmupCompletedRealTurnPrefixes: Set<KVWarmupPrefixKey> = []
    private var kvWarmupRunCount: Int = 0
    private var visualKVWarmupTask: Task<ResponsesKVWarmupOutcome, Never>?
    private var visualKVWarmupInFlightKey: VisualKVWarmupKey?
    private var visualKVWarmupGeneration: UInt64 = 0
    private var visualKVWarmupWaiters: Set<UUID> = []
    private var visualKVWarmupLastWarmedAt: [VisualKVWarmupKey: CFAbsoluteTime] = [:]
    private var visualKVWarmupLastAttempt: (scope: VisualKVWarmupScope, startedAt: CFAbsoluteTime)?
    private var visualKVWarmupRunCount: Int = 0
    private var completedRealTurnInConversation = false
    private var lastServerResponseID: String?
    private var prePrunePrefix: (window: ResponsesConversationWindow, responseID: String)?
    private var syncedItemCount: Int = 0
    private var committedItemCount: Int = 0
    private var syncedPrunedScreenshotCount: Int = 0
    private var syncedPrunedItemCount: Int = 0
    private struct UncommittedIncompleteGeneration: Sendable {
        let generation: UInt64
        let stateVersion: UInt64
        let appendedIndices: [Int]
        let priorSyncedItemCount: Int
        let prePrunePrefix: (window: ResponsesConversationWindow, responseID: String)?
    }

    private var pendingIncompleteRollback: UncommittedIncompleteGeneration? = nil
    private var inFlightResponseAppendedIndices: [Int] = []
    private var conversationStateVersion: UInt64 = 0
    private var activeSpeculativeEntry: SpeculativeEntry?
    private var activePromotedSpeculativeID: UUID?

    private final class PromotedSpeculativeUsageGate: @unchecked Sendable {
        enum CompletionAction {
            case logNormal
            case buffered
            case logAdopted(turn: Int, round: Int, callID: String)
            case logAborted
        }

        private enum State {
            case awaitingAdoption(
                bufferedUsage: SpeculativeUsageSnapshot?,
                rollback: PromotedSpeculativeRollbackSnapshot?
            )
            case adopted(turn: Int, round: Int, callID: String)
            case aborted
        }

        private let lock = NSLock()
        private var states: [UInt64: State] = [:]

        func markAwaitingAdoption(
            generation: UInt64,
            rollback: PromotedSpeculativeRollbackSnapshot
        ) {
            lock.withLock {
                if states.count >= 32, let oldest = states.keys.min() {
                    states.removeValue(forKey: oldest)
                }
                states[generation] = .awaitingAdoption(bufferedUsage: nil, rollback: rollback)
            }
        }

        /// Keeps an awaiting rollback snapshot's `postPromoteVersion` aligned when THIS exact
        /// promoted generation performs its own terminal history rollback before adoption is confirmed/aborted.
        func updateAwaitingRollbackVersion(generation: UInt64, newVersion: UInt64) {
            lock.withLock {
                guard case .awaitingAdoption(let buffered, var rollback) = states[generation],
                      rollback != nil else {
                    return
                }
                rollback?.postPromoteVersion = newVersion
                states[generation] = .awaitingAdoption(bufferedUsage: buffered, rollback: rollback)
            }
        }

        func resolveOnCompletion(generation: UInt64, usage: SpeculativeUsageSnapshot) -> CompletionAction {
            lock.withLock {
                guard let current = states[generation] else {
                    return .logNormal
                }
                switch current {
                case .awaitingAdoption(_, let rollback):
                    states[generation] = .awaitingAdoption(bufferedUsage: usage, rollback: rollback)
                    return .buffered
                case .adopted(let turn, let round, let callID):
                    states.removeValue(forKey: generation)
                    return .logAdopted(turn: turn, round: round, callID: callID)
                case .aborted:
                    states.removeValue(forKey: generation)
                    return .logAborted
                }
            }
        }

        /// Transitions `.awaitingAdoption -> .adopted` (immediately releasing the rollback snapshot!).
        func bindAdopted(generation: UInt64, turn: Int, round: Int, callID: String) -> SpeculativeUsageSnapshot? {
            lock.withLock {
                guard let current = states[generation] else {
                    return nil
                }
                switch current {
                case .awaitingAdoption(let buffered, _):
                    if let buffered {
                        states.removeValue(forKey: generation)
                        return buffered
                    }
                    states[generation] = .adopted(turn: turn, round: round, callID: callID)
                    return nil
                case .adopted, .aborted:
                    return nil
                }
            }
        }

        func abortAdoption(
            generation: UInt64?,
            id: UUID? = nil
        ) -> (bufferedUsage: SpeculativeUsageSnapshot?, rollback: PromotedSpeculativeRollbackSnapshot?) {
            lock.withLock {
                let key = generation ?? id.flatMap { targetID in
                    states.first { if case .awaitingAdoption(_, let r) = $0.value { return r?.id == targetID }; return false }?.key
                }
                guard let key, case .awaitingAdoption(let buffered, let rollback) = states[key] else {
                    return (nil, nil)
                }
                if let id, rollback?.id != id { return (nil, nil) }
                states[key] = .aborted
                return (buffered, rollback)
            }
        }

        var hasAwaitingRollback: Bool {
            lock.withLock {
                states.values.contains {
                    if case .awaitingAdoption(_, let rollback) = $0, rollback != nil { return true }
                    return false
                }
            }
        }

        func abortAllAwaitingRollbacks() -> (
            bufferedUsages: [SpeculativeUsageSnapshot],
            latestRollback: PromotedSpeculativeRollbackSnapshot?
        ) {
            lock.withLock {
                var usages: [SpeculativeUsageSnapshot] = []
                var latestRollback: PromotedSpeculativeRollbackSnapshot? = nil
                for (gen, state) in states {
                    if case .awaitingAdoption(let buffered, let rollback) = state {
                        states[gen] = .aborted
                        if let buffered { usages.append(buffered) }
                        if let rollback,
                           latestRollback == nil || rollback.promotedGeneration > latestRollback!.promotedGeneration {
                            latestRollback = rollback
                        }
                    }
                }
                return (usages, latestRollback)
            }
        }

        func clearIfUnbuffered(generation: UInt64) {
            lock.withLock {
                if case .awaitingAdoption = states[generation] { return }
                states.removeValue(forKey: generation)
            }
        }
    }

    private let promotedUsageGate = PromotedSpeculativeUsageGate()

    deinit {
        activeStreamTask?.cancel()
        activeSpeculativeEntry?.task?.cancel()
        prewarmTask?.cancel()
        kvWarmupTask?.cancel()
        visualKVWarmupTask?.cancel()
    }

    private nonisolated static func normalizeMemorySnapshot(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private nonisolated static func sha256Hex(_ text: String) -> String {
        sha256Hex(Data(text.utf8))
    }

    private nonisolated static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public init(
        config: EnvConfig = .shared,
        auth: AuthProvider? = nil,
        endpointURL: URL? = nil,
        model: String? = nil,
        instructions: String? = nil,
        userCustomInstructions: String? = nil,
        reasoningEffort: ResponsesReasoningEffort = .none,
        maxRetainedScreenshots: Int? = nil,
        imageWatermarkThreshold: Int? = nil,
        imageWatermarkRetainCount: Int? = nil,
        defaultImageDetail: ResponsesImageDetail? = nil,
        maxOutputTokens: Int? = nil,
        sessionID: String? = nil,
        telemetry: TelemetryLogger = .shared,
        vfsMemory: VFSMemoryStore? = nil,
        memorySnapshot: String? = nil,
        audioSink: (@Sendable (Data) async -> Void)? = nil,
        headersProviderOverride: (@Sendable () async throws -> [String: String])? = nil,
        streamExecutorOverride: ResponsesStreamExecutor? = nil,
        prewarmHandlerOverride: ResponsesPrewarmHandler? = nil,
        kvWarmupExecutorOverride: ResponsesKVWarmupExecutor? = nil,
        rateLimitGate: ResponsesRateLimitGate? = nil,
        retrySleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        },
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
        self.defaultImageDetail = defaultImageDetail ?? config.responsesImageDetail
        self.maxOutputTokens = maxOutputTokens.flatMap { $0 > 0 ? $0 : nil } ?? config.responsesMaxOutputTokens
        self._rateLimitGate = ResponsesRateLimitGate.resolveDefault(rateLimitGate)
        self.retrySleep = retrySleep
        self.telemetry = telemetry
        self.audioSink = audioSink
        self.headersProviderOverride = headersProviderOverride
        self.streamExecutorOverride = streamExecutorOverride
        self.prewarmHandlerOverride = prewarmHandlerOverride
        self.kvWarmupExecutorOverride = kvWarmupExecutorOverride
        self.nowProvider = nowProvider

        let resolvedLoader: (@Sendable () -> String?)?
        let resolvedSnapshot: String?
        if let memorySnapshot {
            resolvedSnapshot = Self.normalizeMemorySnapshot(memorySnapshot)
            if let vfsMemory {
                resolvedLoader = { Self.normalizeMemorySnapshot(vfsMemory.readLongTermMemorySnapshotSync()) }
            } else {
                resolvedLoader = nil
            }
        } else if let vfsMemory {
            let loader: @Sendable () -> String? = {
                Self.normalizeMemorySnapshot(vfsMemory.readLongTermMemorySnapshotSync())
            }
            resolvedSnapshot = loader()
            resolvedLoader = loader
        } else if NSClassFromString("XCTestCase") == nil {
            let loader: @Sendable () -> String? = {
                Self.normalizeMemorySnapshot(VFSMemoryStore.readLongTermMemorySnapshotSync())
            }
            resolvedSnapshot = loader()
            resolvedLoader = loader
        } else {
            resolvedSnapshot = nil
            resolvedLoader = nil
        }
        self.managesSystemPrompt = (instructions == nil)
        self.userCustomInstructions = userCustomInstructions
        self.frozenMemorySnapshot = resolvedSnapshot
        self.memorySnapshotLoader = resolvedLoader

        let retainedLimit = maxRetainedScreenshots ?? config.responsesMaxRetainedScreenshots
        let resolvedWatermarkThreshold = imageWatermarkThreshold ?? config.responsesImageWatermarkThreshold
        let resolvedWatermarkRetainCount = imageWatermarkRetainCount ?? config.responsesImageWatermarkRetainCount
        let initialInstructions = instructions ?? SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(
                userCustomInstructions: userCustomInstructions,
                memorySnapshot: resolvedSnapshot,
                replyActionOrder: config.replyActionOrder
            )
        )
        self.conversationWindow = ResponsesConversationWindow(
            instructions: initialInstructions,
            sessionID: sessionID,
            maxRetainedScreenshots: retainedLimit,
            imageWatermarkThreshold: resolvedWatermarkThreshold,
            imageWatermarkRetainCount: resolvedWatermarkRetainCount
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

    /// Always returns `.none` to keep `reasoning.effort` locked across the entire session.
    /// Dynamically toggling `reasoning.effort` (e.g. `.none` -> `.low` -> `.none`) mid-session
    /// invalidates Azure's server-side KV Prompt Cache to 0%, adding +600–1,500 ms per turn.
    public static func recommendedEffort(isRetry: Bool = false, multiStepHint: Bool = false) -> ResponsesReasoningEffort {
        _ = isRetry
        _ = multiStepHint
        return .none
    }

    public nonisolated func recommendedEffort(isRetry: Bool = false, multiStepHint: Bool = false) -> ResponsesReasoningEffort {
        Self.recommendedEffort(isRetry: isRetry, multiStepHint: multiStepHint)
    }

    public func setReasoningEffort(_ effort: ResponsesReasoningEffort) {
        guard effort != reasoningEffort else { return }
        reasoningEffort = effort
        conversationStateVersion &+= 1
        discardAllUnpromotedSpeculativeResponses()
        if let inFlight = kvWarmupInFlightPrefix, inFlight != currentKVWarmupPrefixKey() {
            cancelKVWarmup()
        }
        if let inFlightVisual = visualKVWarmupInFlightKey, inFlightVisual.prefixKey != currentKVWarmupPrefixKey() {
            cancelVisualKVWarmupNow()
        }
    }

    public func currentReasoningEffort() -> ResponsesReasoningEffort {
        reasoningEffort
    }

    public func currentUsageSummary() -> ResponsesUsageTotals {
        usageTotals
    }

    public func setInstructions(_ newInstructions: String) {
        _ = setInstructionsCheckingChange(newInstructions)
    }

    @discardableResult
    internal func setInstructionsCheckingChange(_ newInstructions: String) -> Bool {
        guard newInstructions != conversationWindow.instructions else { return false }
        conversationWindow.setInstructions(newInstructions)
        conversationStateVersion &+= 1
        discardAllUnpromotedSpeculativeResponses()
        resetServerChain()
        if let inFlight = kvWarmupInFlightPrefix, inFlight != currentKVWarmupPrefixKey() {
            cancelKVWarmup()
        }
        if let inFlightVisual = visualKVWarmupInFlightKey, inFlightVisual.prefixKey != currentKVWarmupPrefixKey() {
            cancelVisualKVWarmupNow()
        }
        return true
    }

    @discardableResult
    public func syncPictureGeometry(
        pictureWidth: Int,
        pictureHeight: Int,
        displayPointsPerPixel: Double,
        cursorSpeedPreset: CursorSpeedPreset
    ) async -> Int? {
        lastSyncedPictureWidth = pictureWidth
        lastSyncedPictureHeight = pictureHeight
        lastSyncedPointsPerPixel = displayPointsPerPixel
        lastSyncedCursorSpeedPreset = cursorSpeedPreset
        let updated = SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(
                cursorSpeedPreset: cursorSpeedPreset,
                displayPointsPerPixel: displayPointsPerPixel,
                pictureWidth: pictureWidth,
                pictureHeight: pictureHeight,
                userCustomInstructions: userCustomInstructions,
                memorySnapshot: frozenMemorySnapshot,
                replyActionOrder: config.replyActionOrder
            )
        )
        setInstructions(updated)
        return updated.count
    }

    public func matchesSyncedPictureGeometry(
        pictureWidth: Int,
        pictureHeight: Int,
        displayPointsPerPixel: Double,
        cursorSpeedPreset: CursorSpeedPreset
    ) async -> Bool {
        guard let syncedW = lastSyncedPictureWidth,
              let syncedH = lastSyncedPictureHeight,
              let syncedPPP = lastSyncedPointsPerPixel else {
            return true
        }
        return syncedW == pictureWidth
            && syncedH == pictureHeight
            && abs(syncedPPP - displayPointsPerPixel) < 0.01
            && lastSyncedCursorSpeedPreset == cursorSpeedPreset
    }

    public func clearVoiceAudioBuffer() async {}

    public func resetConversation(rotateCacheKey: Bool) async {
        resetConversationState(rotateCacheKey: rotateCacheKey, refreshManagedPrompt: managesSystemPrompt)
    }

    internal func resetConversationPreservingInstructions(rotateCacheKey: Bool) {
        resetConversationState(rotateCacheKey: rotateCacheKey, refreshManagedPrompt: false)
    }

    private func resetConversationState(rotateCacheKey: Bool, refreshManagedPrompt: Bool) {
        isExplicitlyDisconnected = false
        discardAllUnpromotedSpeculativeResponses()
        cancelVisualKVWarmupNow()
        visualKVWarmupLastWarmedAt.removeAll()
        visualKVWarmupLastAttempt = nil
        conversationWindow.resetConversation(rotateCacheKey: rotateCacheKey)
        conversationStateVersion &+= 1
        committedItemCount = 0
        completedRealTurnInConversation = false
        pendingIncompleteRollback = nil
        inFlightResponseAppendedIndices.removeAll()
        resetServerChain()
        if rotateCacheKey,
           let inFlight = kvWarmupInFlightPrefix,
           inFlight != currentKVWarmupPrefixKey() {
            cancelKVWarmup()
        }
        guard refreshManagedPrompt, let loader = memorySnapshotLoader else { return }
        let refreshed = loader()
        if refreshed != frozenMemorySnapshot {
            frozenMemorySnapshot = refreshed
            let width = lastSyncedPictureWidth ?? config.captureMaxWidth
            let height = lastSyncedPictureHeight ?? Int((Double(width) * 9.0 / 16.0).rounded())
            let updated = SkydiveSystemPrompt.buildSessionPrompt(
                config: SkydiveSystemPrompt.SessionConfiguration(
                    cursorSpeedPreset: lastSyncedCursorSpeedPreset,
                    displayPointsPerPixel: lastSyncedPointsPerPixel ?? 1.0,
                    pictureWidth: width,
                    pictureHeight: height,
                    userCustomInstructions: userCustomInstructions,
                    memorySnapshot: refreshed,
                    replyActionOrder: config.replyActionOrder
                )
            )
            conversationWindow.setInstructions(updated)
            if let inFlight = kvWarmupInFlightPrefix, inFlight != currentKVWarmupPrefixKey() {
                cancelKVWarmup()
            }
        }
    }

    public func currentFrozenMemorySnapshot() -> String? {
        frozenMemorySnapshot
    }

    public func currentServerResponseID() -> String? {
        lastServerResponseID
    }

    public func currentSyncedItemCount() -> Int {
        syncedItemCount
    }

    public func currentCommittedItemCount() -> Int {
        committedItemCount
    }

    public func hasCompletedRealTurnInConversation() -> Bool {
        completedRealTurnInConversation
    }

    internal func shouldAutoRewarmAfterInstructionChange() -> Bool {
        !isExplicitlyDisconnected
            && !completedRealTurnInConversation
            && conversationWindow.items.isEmpty
            && !isPreparingResponse
            && activeStreamTask == nil
    }

    internal func hasActiveStreamBridgeForTesting() -> Bool {
        streamBridge != nil
    }

    public func hasCompletedRealTurnForCurrentPrefix() -> Bool {
        kvWarmupCompletedRealTurnPrefixes.contains(currentKVWarmupPrefixKey())
    }

    private func resetServerChain() {
        prePrunePrefix = nil
        lastServerResponseID = nil
        syncedItemCount = 0
        syncedPrunedScreenshotCount = 0
        syncedPrunedItemCount = 0
    }

    private func rollbackInFlightResponseItems(
        rateLimited: Bool = false,
        generation: UInt64? = nil,
        eventName: String = "responses.aborted_turn_rollback",
        outcomeLabel: String? = nil
    ) {
        guard !inFlightResponseAppendedIndices.isEmpty else { return }
        let targetGeneration = generation ?? activeStreamGeneration
        let restorePrePrune = rateLimited || (rateLimitedGeneration == targetGeneration) || (outcomeLabel != nil)
        defer {
            prePrunePrefix = nil
            if rateLimited || rateLimitedGeneration == targetGeneration { rateLimitedGeneration = nil }
        }
        // Atomically roll back ALL unsynced items belonging to this generation (`indices >= syncedItemCount`,
        // including its triggering user turn + `input_image` and all assistant items appended in this round)
        // while preserving `lastServerResponseID` and `syncedItemCount` so Azure KV Prompt Cache stays warm.
        let rollbackIndices = Set(inFlightResponseAppendedIndices).filter {
            $0 >= syncedItemCount && $0 < conversationWindow.items.count
        }
        var rolledBackImages = 0
        for idx in rollbackIndices {
            if case .message(_, let parts) = conversationWindow.items[idx] {
                rolledBackImages += parts.filter(\.isImage).count
            }
        }
        let removed = conversationWindow.removeItems(at: Array(rollbackIndices))
        inFlightResponseAppendedIndices.removeAll()
        if removed > 0 {
            if restorePrePrune, let saved = prePrunePrefix {
                conversationWindow = saved.window
                lastServerResponseID = saved.responseID
                syncedItemCount = saved.window.items.count
                committedItemCount = syncedItemCount
                syncedPrunedScreenshotCount = saved.window.prunedScreenshotCount
                syncedPrunedItemCount = saved.window.prunedItemCount
            }
            conversationStateVersion &+= 1
            committedItemCount = min(committedItemCount, conversationWindow.items.count)
            if syncedItemCount > conversationWindow.items.count {
                resetServerChain()
            }
            promotedUsageGate.updateAwaitingRollbackVersion(
                generation: targetGeneration,
                newVersion: conversationStateVersion
            )
            var fields: [String: Any] = [
                "rolled_back_items": removed,
                "rolled_back_images": rolledBackImages,
                "retained_items": conversationWindow.items.count,
                "preserved_chain": lastServerResponseID != nil
            ]
            if let outcomeLabel {
                fields["outcome"] = outcomeLabel
            }
            telemetry.logEvent(eventName, fields: fields)
        }
    }

    public func conversationSnapshot() -> ResponsesConversationWindow {
        conversationWindow
    }

    public func rollbackUncommittedZeroActionGeneration(expectedGeneration: UInt64?) async {
        guard let candidate = pendingIncompleteRollback else { return }
        if let expectedGeneration, candidate.generation != expectedGeneration {
            return
        }
        pendingIncompleteRollback = nil
        guard candidate.stateVersion == conversationStateVersion,
              !isPreparingResponse,
              activeStreamTask == nil else {
            return
        }
        let rollbackIndices = Set(candidate.appendedIndices).filter {
            $0 >= candidate.priorSyncedItemCount && $0 < conversationWindow.items.count
        }
        guard !rollbackIndices.isEmpty else { return }
        var rolledBackImages = 0
        for idx in rollbackIndices {
            if case .message(_, let parts) = conversationWindow.items[idx] {
                rolledBackImages += parts.filter(\.isImage).count
            }
        }
        let removed = conversationWindow.removeItems(at: Array(rollbackIndices))
        guard removed > 0 else { return }
        if let saved = candidate.prePrunePrefix {
            conversationWindow = saved.window
        }
        committedItemCount = min(committedItemCount, conversationWindow.items.count)
        resetServerChain()
        conversationStateVersion &+= 1
        promotedUsageGate.updateAwaitingRollbackVersion(
            generation: candidate.generation,
            newVersion: conversationStateVersion
        )
        telemetry.logEvent("responses.incomplete_zero_action_rollback", fields: [
            "rolled_back_items": removed,
            "rolled_back_images": rolledBackImages,
            "retained_items": conversationWindow.items.count,
        ])
    }

    // MARK: - Request Construction

    public func buildRequestPayload() throws -> [String: Any] {
        try buildRequestPayloadWithChain(forceFullWindow: false).payload
    }

    private func buildRequestPayloadWithChain(
        forceFullWindow: Bool
    ) throws -> (payload: [String: Any], previousResponseID: String?, transmittedImageCount: Int) {
        Self.buildRequestPayload(
            window: conversationWindow,
            model: model,
            reasoningEffort: reasoningEffort,
            maxOutputTokens: maxOutputTokens,
            lastServerResponseID: lastServerResponseID,
            syncedItemCount: syncedItemCount,
            syncedPrunedScreenshotCount: syncedPrunedScreenshotCount,
            syncedPrunedItemCount: syncedPrunedItemCount,
            forceFullWindow: forceFullWindow
        )
    }

    private static func countInputImages(in serializedInput: [[String: Any]]) -> Int {
        var count = 0
        for item in serializedInput {
            if let content = item["content"] as? [[String: Any]] {
                for part in content where (part["type"] as? String) == "input_image" {
                    count += 1
                }
            }
        }
        return count
    }

    private static func buildRequestPayload(
        window: ResponsesConversationWindow,
        model: String,
        reasoningEffort: ResponsesReasoningEffort,
        maxOutputTokens: Int?,
        lastServerResponseID: String?,
        syncedItemCount: Int,
        syncedPrunedScreenshotCount: Int,
        syncedPrunedItemCount: Int,
        forceFullWindow: Bool
    ) -> (payload: [String: Any], previousResponseID: String?, transmittedImageCount: Int) {
        let appendOnlyIntact = syncedItemCount <= window.items.count
            && syncedPrunedScreenshotCount == window.prunedScreenshotCount
            && syncedPrunedItemCount == window.prunedItemCount
        var usedPreviousResponseID: String?
        let serializedInput: [[String: Any]]

        if !forceFullWindow,
           let prevID = lastServerResponseID,
           !prevID.isEmpty,
           appendOnlyIntact {
            let delta = window.serializedInput(fromItemIndex: syncedItemCount)
            if !delta.isEmpty {
                usedPreviousResponseID = prevID
                serializedInput = delta
            } else {
                serializedInput = window.serializedInput()
            }
        } else {
            serializedInput = window.serializedInput()
        }

        let transmittedImageCount = countInputImages(in: serializedInput)

        var payload: [String: Any] = [
            "model": model,
            "instructions": window.instructions,
            "input": serializedInput,
            "stream": true,
            "store": true,
            "prompt_cache_key": window.promptCacheKey,
            "reasoning": [
                "effort": reasoningEffort.rawValue
            ]
        ]

        if let usedPreviousResponseID {
            payload["previous_response_id"] = usedPreviousResponseID
        }

        if let maxOutputTokens, maxOutputTokens > 0 {
            payload["max_output_tokens"] = maxOutputTokens
        }

        return (payload, usedPreviousResponseID, transmittedImageCount)
    }

    public func buildURLRequest() async throws -> URLRequest {
        try await buildURLRequestWithChain(forceFullWindow: false).request
    }

    private func buildURLRequestWithChain(
        forceFullWindow: Bool
    ) async throws -> (
        request: URLRequest,
        previousResponseID: String?,
        prefixKey: KVWarmupPrefixKey,
        requestContext: RequestDiagnosticContext
    ) {
        let endpoint = try Self.resolveEndpointURL(config: config, explicitURL: explicitEndpointURL)
        let authHeaders = try await resolveAuthHeaders()
        // Capture `prefixKey` synchronously alongside the serialized payload AFTER `resolveAuthHeaders()`
        // so prefix accounting matches the exact instructions/cache key sent over the wire.
        let (payload, previousResponseID, transmittedImageCount) = try buildRequestPayloadWithChain(forceFullWindow: forceFullWindow)
        let prefixKey = currentKVWarmupPrefixKey()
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
        let requestContext = RequestDiagnosticContext(
            usedPreviousResponseID: previousResponseID != nil,
            transmittedImageCount: transmittedImageCount
        )
        return (request, previousResponseID, prefixKey, requestContext)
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
        self.versionedEventHandler = { event, _ in handler(event) }
    }

    public func setVersionedEventHandler(_ handler: @escaping @Sendable (RealtimeEvent, UInt64?) -> Void) async {
        self.versionedEventHandler = handler
    }

    public nonisolated func reserveResponseGeneration() -> UInt64? {
        generationCounter.next()
    }

    private func emitEvent(_ event: RealtimeEvent, responseGeneration: UInt64? = nil) {
        versionedEventHandler?(event, responseGeneration)
    }

    public func connect() async throws {
        _ = try Self.resolveEndpointURL(config: config, explicitURL: explicitEndpointURL)
        _ = try await resolveAuthHeaders()
        isExplicitlyDisconnected = false
        if streamExecutorOverride == nil && streamBridge == nil {
            streamBridge = ResponsesURLSessionStreamBridge()
        }
        isConnected = true
        emitEvent(.connected(backend: "Azure Responses (\(model))"))
    }

    public func disconnect() async {
        isExplicitlyDisconnected = true
        discardAllUnpromotedSpeculativeResponses()
        await cancelResponse()
        resetServerChain()
        cancelPrewarmConnection()
        cancelKVWarmup()
        cancelVisualKVWarmupNow()
        lastConnectionActivityAt = nil
        streamBridge?.invalidate()
        streamBridge = nil
        isConnected = false
    }

    public func prewarmExecutionCount() -> Int {
        prewarmRunCount
    }

    public func kvWarmupExecutionCount() -> Int {
        kvWarmupRunCount
    }

    public func visualKVWarmupExecutionCount() -> Int {
        visualKVWarmupRunCount
    }

    public func cancelKVWarmup() {
        kvWarmupGeneration &+= 1
        kvWarmupTask?.cancel()
        kvWarmupTask = nil
        kvWarmupInFlightPrefix = nil
        kvWarmupWaiters.removeAll()
    }

    public func cancelVisualKVWarmup() async {
        cancelVisualKVWarmupNow()
    }

    private func cancelVisualKVWarmupNow() {
        visualKVWarmupGeneration &+= 1
        visualKVWarmupTask?.cancel()
        visualKVWarmupTask = nil
        visualKVWarmupInFlightKey = nil
        visualKVWarmupWaiters.removeAll()
    }

    /// Builds the isolated 1-token Tier-1 KV Cache warmup JSON payload matching the exact
    /// `(model, instructions, prompt_cache_key, reasoning)` prefix sent by real user turns,
    /// with `store: false`, `stream: false`, `max_output_tokens: 16`, and zero screenshots.
    public func buildKVWarmupRequestPayload() -> [String: Any] {
        [
            "model": model,
            "instructions": conversationWindow.instructions,
            "input": [
                [
                    "type": "message",
                    "role": ResponsesRole.user.rawValue,
                    "content": [
                        [
                            "type": "input_text",
                            "text": Self.kvWarmupProbeText
                        ]
                    ]
                ]
            ],
            "stream": false,
            "store": false,
            "max_output_tokens": Self.kvWarmupMaxOutputTokens,
            "prompt_cache_key": conversationWindow.promptCacheKey,
            "reasoning": [
                "effort": reasoningEffort.rawValue
            ]
        ]
    }

    private func buildKVWarmupURLRequest() async throws -> URLRequest {
        let endpoint = try Self.resolveEndpointURL(config: config, explicitURL: explicitEndpointURL)
        let authHeaders = try await resolveAuthHeaders()
        let payload = buildKVWarmupRequestPayload()
        let body = try JSONSerialization.data(withJSONObject: payload, options: [])

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        for (key, value) in authHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body
        return request
    }

    private func currentKVWarmupPrefixKey() -> KVWarmupPrefixKey {
        KVWarmupPrefixKey(
            instructionsHash: Self.sha256Hex(conversationWindow.instructions),
            promptCacheKey: conversationWindow.promptCacheKey,
            reasoningEffort: reasoningEffort.rawValue
        )
    }

    private func logKVWarmupSkipped(_ reason: String, startedAt: CFAbsoluteTime? = nil) {
        let elapsedMs: Int
        if let startedAt {
            elapsedMs = max(0, Int(((nowProvider() - startedAt) * 1000.0).rounded()))
        } else {
            elapsedMs = 0
        }
        telemetry.logEvent("responses.kv_warmup_done", fields: [
            "status_code": 0,
            "elapsed_ms": elapsedMs,
            "input_tokens": 0,
            "cached_tokens": 0,
            "output_tokens": 0,
            "skipped_reason": reason
        ])
    }

    private func recordKVWarmupSuccess(prefixKey: KVWarmupPrefixKey, finishedAt: CFAbsoluteTime) {
        kvWarmupLastWarmedAt[prefixKey] = finishedAt
        if kvWarmupLastWarmedAt.count > 16,
           let oldestKey = kvWarmupLastWarmedAt.min(by: { $0.value < $1.value })?.key {
            kvWarmupLastWarmedAt.removeValue(forKey: oldestKey)
        }
        if let existing = lastConnectionActivityAt {
            lastConnectionActivityAt = max(existing, finishedAt)
        } else {
            lastConnectionActivityAt = finishedAt
        }
        kvWarmupRunCount += 1
    }

    private func recordCompletedRealTurnPrefix(_ prefixKey: KVWarmupPrefixKey) {
        if kvWarmupCompletedRealTurnPrefixes.count >= 32,
           !kvWarmupCompletedRealTurnPrefixes.contains(prefixKey),
           let first = kvWarmupCompletedRealTurnPrefixes.first {
            kvWarmupCompletedRealTurnPrefixes.remove(first)
        }
        kvWarmupCompletedRealTurnPrefixes.insert(prefixKey)
    }

    private func clearKVWarmupTaskIfMatching(generation: UInt64) {
        guard kvWarmupGeneration == generation else { return }
        kvWarmupTask = nil
        kvWarmupInFlightPrefix = nil
        kvWarmupWaiters.removeAll()
    }

    private func removeKVWarmupWaiter(_ waiterID: UUID, generation: UInt64, cancelIfEmpty: Bool) {
        guard kvWarmupGeneration == generation else { return }
        kvWarmupWaiters.remove(waiterID)
        if cancelIfEmpty && kvWarmupWaiters.isEmpty {
            cancelKVWarmup()
        }
    }

    /// Runs an isolated, non-mutating 1-token Tier-1 KV Prompt Cache warmup on `/openai/v1/responses`
    /// (`store: false`, `stream: false`, `max_output_tokens: 16`, zero images) using the exact same
    /// `URLSession`, `model`, `instructions`, `prompt_cache_key`, and `reasoning` as real user turns.
    ///
    /// - Deduplicates by `(instructionsHash, promptCacheKey, reasoningEffort)` within `maxIdleSeconds`.
    /// - Skips automatically once a real turn completes with that prefix, during an active/preparing user turn,
    ///   after explicit `disconnect()`, when `SKYDIVE_KV_WARMUP` is disabled, or under `XCTestCase` unless
    ///   `kvWarmupExecutorOverride` is injected.
    /// - Never mutates `conversationWindow`, `committedItemCount`, `lastServerResponseID`, or `usageTotals`,
    ///   and never emits events or throws on failure.
    @discardableResult
    public func prewarmKVCache(
        maxIdleSeconds: TimeInterval = ResponsesClient.defaultKVWarmupMaxIdleSeconds
    ) async -> ResponsesKVWarmupOutcome {
        guard !_rateLimitGate.isCoolingDown else {
            logKVWarmupSkipped(ResponsesKVWarmupOutcome.rateLimited.rawValue)
            return .rateLimited
        }
        guard !Task.isCancelled else {
            logKVWarmupSkipped("cancelled")
            return .cancelled
        }
        guard !isExplicitlyDisconnected else {
            logKVWarmupSkipped("disconnected")
            return .disconnected
        }
        guard config.kvWarmupEnabled else {
            logKVWarmupSkipped("disabled")
            return .skippedDisabled
        }
        if kvWarmupExecutorOverride == nil && (TelemetryLogger.isRunningUnderXCTest || streamExecutorOverride != nil) {
            logKVWarmupSkipped("xctest_disabled")
            return .skippedXCTest
        }
        if isPreparingResponse || activeStreamTask != nil {
            logKVWarmupSkipped("active_turn")
            return .skippedActiveTurn
        }

        let prefixKey = currentKVWarmupPrefixKey()
        if kvWarmupCompletedRealTurnPrefixes.contains(prefixKey) {
            logKVWarmupSkipped("real_turn_completed")
            return .skippedRealTurnCompleted
        }

        let now = nowProvider()
        if let last = kvWarmupLastWarmedAt[prefixKey], maxIdleSeconds > 0, (now - last) < maxIdleSeconds {
            logKVWarmupSkipped("already_warm")
            return .skippedCooldown
        }

        if let existing = kvWarmupTask, kvWarmupInFlightPrefix == prefixKey {
            let targetGeneration = kvWarmupGeneration
            let waiterID = UUID()
            kvWarmupWaiters.insert(waiterID)
            logKVWarmupSkipped("in_flight")
            let outcome = await withTaskCancellationHandler {
                let result = await existing.value
                self.removeKVWarmupWaiter(waiterID, generation: targetGeneration, cancelIfEmpty: false)
                return result
            } onCancel: {
                Task {
                    await self.removeKVWarmupWaiter(waiterID, generation: targetGeneration, cancelIfEmpty: true)
                }
            }
            return Task.isCancelled ? .cancelled : outcome
        }

        if kvWarmupTask != nil {
            cancelKVWarmup()
        }

        kvWarmupGeneration &+= 1
        let generation = kvWarmupGeneration
        let waiterID = UUID()
        kvWarmupInFlightPrefix = prefixKey
        kvWarmupWaiters = [waiterID]
        let startedAt = nowProvider()
        let task = Task<ResponsesKVWarmupOutcome, Never> {
            await self.performKVWarmup(prefixKey: prefixKey, generation: generation, startedAt: startedAt)
        }
        kvWarmupTask = task

        let outcome = await withTaskCancellationHandler {
            let result = await task.value
            self.removeKVWarmupWaiter(waiterID, generation: generation, cancelIfEmpty: false)
            return result
        } onCancel: {
            Task {
                await self.removeKVWarmupWaiter(waiterID, generation: generation, cancelIfEmpty: true)
            }
        }
        return Task.isCancelled ? .cancelled : outcome
    }

    private func performKVWarmup(
        prefixKey: KVWarmupPrefixKey,
        generation: UInt64,
        startedAt: CFAbsoluteTime
    ) async -> ResponsesKVWarmupOutcome {
        defer { clearKVWarmupTaskIfMatching(generation: generation) }
        guard !Task.isCancelled, kvWarmupGeneration == generation else {
            logKVWarmupSkipped("cancelled", startedAt: startedAt)
            return .cancelled
        }
        if isExplicitlyDisconnected {
            logKVWarmupSkipped("disconnected", startedAt: startedAt)
            return .disconnected
        }
        if isPreparingResponse || activeStreamTask != nil {
            logKVWarmupSkipped("active_turn", startedAt: startedAt)
            return .skippedActiveTurn
        }
        do {
            let request = try await buildKVWarmupURLRequest()
            guard !Task.isCancelled,
                  kvWarmupGeneration == generation,
                  currentKVWarmupPrefixKey() == prefixKey else {
                logKVWarmupSkipped("cancelled", startedAt: startedAt)
                return .cancelled
            }
            if isExplicitlyDisconnected {
                logKVWarmupSkipped("disconnected", startedAt: startedAt)
                return .disconnected
            }
            if isPreparingResponse || activeStreamTask != nil {
                logKVWarmupSkipped("active_turn", startedAt: startedAt)
                return .skippedActiveTurn
            }

            guard !_rateLimitGate.isCoolingDown else {
                logKVWarmupSkipped(ResponsesKVWarmupOutcome.rateLimited.rawValue, startedAt: startedAt)
                return .rateLimited
            }
            let responseData: Data
            let statusCode: Int
            var retryAfter: TimeInterval?
            if let override = kvWarmupExecutorOverride {
                let result = try await override(request)
                responseData = result.data
                statusCode = result.statusCode
            } else {
                let bridge = ensureStreamBridge()
                let result = try await bridge.executeNonStreaming(request)
                responseData = result.data
                statusCode = result.statusCode
                retryAfter = result.retryAfter
            }
            if statusCode == 429 {
                let bodyHint = ResponsesRateLimitGate.retryAfter(nil, message: String(data: responseData, encoding: .utf8))
                _rateLimitGate.arm(retryAfter: [retryAfter, bodyHint].compactMap { $0 }.max())
            }

            guard !Task.isCancelled, kvWarmupGeneration == generation else {
                logKVWarmupSkipped("cancelled", startedAt: startedAt)
                return .cancelled
            }
            if isExplicitlyDisconnected {
                logKVWarmupSkipped("disconnected", startedAt: startedAt)
                return .disconnected
            }

            let finishedAt = nowProvider()
            let elapsedMs = max(0, Int(((finishedAt - startedAt) * 1000.0).rounded()))
            guard (200..<300).contains(statusCode) else {
                let detail = Self.formatHTTPErrorDetail(body: responseData, statusCode: statusCode)
                telemetry.logEvent("responses.kv_warmup_done", fields: [
                    "status_code": statusCode,
                    "elapsed_ms": elapsedMs,
                    "input_tokens": 0,
                    "cached_tokens": 0,
                    "output_tokens": 0,
                    "error": String(detail.prefix(200))
                ])
                return .failed
            }

            let parsedJSON = (try? JSONSerialization.jsonObject(with: responseData, options: [])) as? [String: Any]
            let usage = parsedJSON.flatMap { ResponsesSSEParser.parseUsage(from: $0) }
            recordKVWarmupSuccess(prefixKey: prefixKey, finishedAt: finishedAt)
            telemetry.logEvent("responses.kv_warmup_done", fields: [
                "status_code": statusCode,
                "elapsed_ms": elapsedMs,
                "input_tokens": usage?.inputTokens ?? 0,
                "cached_tokens": usage?.cachedTokens ?? 0,
                "output_tokens": usage?.outputTokens ?? 0
            ])
            return .warmed
        } catch is CancellationError {
            logKVWarmupSkipped("cancelled", startedAt: startedAt)
            return .cancelled
        } catch let urlError as URLError where urlError.code == .cancelled {
            logKVWarmupSkipped("cancelled", startedAt: startedAt)
            return .cancelled
        } catch {
            let finishedAt = nowProvider()
            let elapsedMs = max(0, Int(((finishedAt - startedAt) * 1000.0).rounded()))
            telemetry.logEvent("responses.kv_warmup_done", fields: [
                "status_code": 0,
                "elapsed_ms": elapsedMs,
                "input_tokens": 0,
                "cached_tokens": 0,
                "output_tokens": 0,
                "error": String(error.localizedDescription.prefix(200))
            ])
            return .failed
        }
    }

    // MARK: - Speech-Start Visual KV Prompt Cache Warmup

    /// Builds the isolated out-of-band visual KV Cache warmup JSON payload matching the exact
    /// prefix up through the `input_image` item that the next real user turn will send:
    /// identical `(model, instructions, prompt_cache_key, reasoning)`, identical `previous_response_id`
    /// or full history prefix (including identical watermark-pruning boundary behavior), `input_image`
    /// placed FIRST inside the user message content before the minimal static probe text, with
    /// `store: false`, `stream: false`, and `max_output_tokens: 16` (Azure Responses API minimum).
    public func buildVisualKVWarmupRequestPayload(jpegData: Data) -> [String: Any] {
        var snapshotWindow = conversationWindow
        let snapshotPrunedScreenshotsBefore = snapshotWindow.prunedScreenshotCount
        let snapshotPrunedItemsBefore = snapshotWindow.prunedItemCount
        snapshotWindow.appendUserMessage(
            text: Self.kvWarmupProbeText,
            jpegData: jpegData,
            imageDetail: defaultImageDetail
        )
        let snapshotDidPrune =
            snapshotWindow.prunedScreenshotCount > snapshotPrunedScreenshotsBefore
            || snapshotWindow.prunedItemCount > snapshotPrunedItemsBefore
        let snapshotLastServerResponseID = snapshotDidPrune ? nil : lastServerResponseID
        let snapshotSyncedItemCount = snapshotDidPrune ? 0 : syncedItemCount
        let snapshotSyncedPrunedScreenshots = snapshotDidPrune ? 0 : syncedPrunedScreenshotCount
        let snapshotSyncedPrunedItems = snapshotDidPrune ? 0 : syncedPrunedItemCount

        var (payload, _, _) = Self.buildRequestPayload(
            window: snapshotWindow,
            model: model,
            reasoningEffort: reasoningEffort,
            maxOutputTokens: Self.kvWarmupMaxOutputTokens,
            lastServerResponseID: snapshotLastServerResponseID,
            syncedItemCount: snapshotSyncedItemCount,
            syncedPrunedScreenshotCount: snapshotSyncedPrunedScreenshots,
            syncedPrunedItemCount: snapshotSyncedPrunedItems,
            forceFullWindow: false
        )
        payload["stream"] = false
        payload["store"] = false
        return payload
    }

    private func buildVisualKVWarmupURLRequest(
        jpegData: Data,
        frameHash: String
    ) async throws -> (request: URLRequest, key: VisualKVWarmupKey) {
        let endpoint = try Self.resolveEndpointURL(config: config, explicitURL: explicitEndpointURL)
        let authHeaders = try await resolveAuthHeaders()
        // Build payload & key synchronously AFTER `resolveAuthHeaders()` so accounting matches the exact wire prefix.
        let payload = buildVisualKVWarmupRequestPayload(jpegData: jpegData)
        let key = currentVisualKVWarmupKey(frameHash: frameHash)
        let body = try JSONSerialization.data(withJSONObject: payload, options: [])

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        for (headerKey, value) in authHeaders {
            request.setValue(value, forHTTPHeaderField: headerKey)
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body
        return (request, key)
    }

    private func currentVisualKVWarmupKey(frameHash: String) -> VisualKVWarmupKey {
        VisualKVWarmupKey(
            prefixKey: currentKVWarmupPrefixKey(),
            previousResponseID: lastServerResponseID,
            conversationStateVersion: conversationStateVersion,
            imageDetail: defaultImageDetail,
            frameHash: frameHash
        )
    }

    private func logVisualKVWarmupSkipped(_ reason: String, startedAt: CFAbsoluteTime? = nil) {
        let elapsedMs: Int
        if let startedAt {
            elapsedMs = max(0, Int(((nowProvider() - startedAt) * 1000.0).rounded()))
        } else {
            elapsedMs = 0
        }
        telemetry.logEvent("responses.visual_kv_warmup_done", fields: [
            "status_code": 0,
            "elapsed_ms": elapsedMs,
            "input_tokens": 0,
            "cached_tokens": 0,
            "output_tokens": 0,
            "skipped_reason": reason
        ])
    }

    private func recordVisualKVWarmupSuccess(key: VisualKVWarmupKey, finishedAt: CFAbsoluteTime) {
        visualKVWarmupLastWarmedAt[key] = finishedAt
        if visualKVWarmupLastWarmedAt.count > 16,
           let oldestKey = visualKVWarmupLastWarmedAt.min(by: { $0.value < $1.value })?.key {
            visualKVWarmupLastWarmedAt.removeValue(forKey: oldestKey)
        }
        // Only arm flicker cooldown after a visual warmup actually completes — never on cancelled attempts.
        visualKVWarmupLastAttempt = (
            scope: VisualKVWarmupScope(
                prefixKey: key.prefixKey,
                conversationStateVersion: key.conversationStateVersion
            ),
            startedAt: finishedAt
        )
        // Visual KV warmup also warms Tier-1 instructions and the shared HTTP/2 socket.
        kvWarmupLastWarmedAt[key.prefixKey] = finishedAt
        if kvWarmupLastWarmedAt.count > 16,
           let oldestKey = kvWarmupLastWarmedAt.min(by: { $0.value < $1.value })?.key {
            kvWarmupLastWarmedAt.removeValue(forKey: oldestKey)
        }
        if let existing = lastConnectionActivityAt {
            lastConnectionActivityAt = max(existing, finishedAt)
        } else {
            lastConnectionActivityAt = finishedAt
        }
        visualKVWarmupRunCount += 1
    }

    private func clearVisualKVWarmupTaskIfMatching(generation: UInt64) {
        guard visualKVWarmupGeneration == generation else { return }
        visualKVWarmupTask = nil
        visualKVWarmupInFlightKey = nil
        visualKVWarmupWaiters.removeAll()
    }

    private func removeVisualKVWarmupWaiter(_ waiterID: UUID, generation: UInt64, cancelIfEmpty: Bool) {
        guard visualKVWarmupGeneration == generation else { return }
        visualKVWarmupWaiters.remove(waiterID)
        if cancelIfEmpty && visualKVWarmupWaiters.isEmpty {
            cancelVisualKVWarmupNow()
        }
    }

    @discardableResult
    public func prewarmVisualKVCache(jpegData: Data, frameHash: String? = nil) async -> ResponsesKVWarmupOutcome {
        await prewarmVisualKVCache(
            jpegData: jpegData,
            frameHash: frameHash,
            dedupSeconds: Self.defaultVisualKVWarmupDedupSeconds,
            minIntervalSeconds: Self.defaultVisualKVWarmupMinIntervalSeconds
        )
    }

    /// Runs an isolated, non-mutating visual KV Prompt Cache warmup on `/openai/v1/responses`
    /// (`store: false`, `stream: false`, `max_output_tokens: 16`) for a static speech-start
    /// screenshot so both Tier-1 system instructions and the ~1,000 visual tokens hit Azure's
    /// prefix cache when `turn.start` / `dispatch_early` reuses the exact same JPEG bytes.
    @discardableResult
    public func prewarmVisualKVCache(
        jpegData: Data,
        frameHash: String? = nil,
        dedupSeconds: TimeInterval = ResponsesClient.defaultVisualKVWarmupDedupSeconds,
        minIntervalSeconds: TimeInterval = ResponsesClient.defaultVisualKVWarmupMinIntervalSeconds
    ) async -> ResponsesKVWarmupOutcome {
        guard !jpegData.isEmpty else {
            logVisualKVWarmupSkipped("empty_image")
            return .failed
        }
        guard !_rateLimitGate.isCoolingDown else {
            logVisualKVWarmupSkipped(ResponsesKVWarmupOutcome.rateLimited.rawValue)
            return .rateLimited
        }
        guard !Task.isCancelled else {
            logVisualKVWarmupSkipped("cancelled")
            return .cancelled
        }
        guard !isExplicitlyDisconnected else {
            logVisualKVWarmupSkipped("disconnected")
            return .disconnected
        }
        guard config.visualKVWarmupEnabled else {
            logVisualKVWarmupSkipped("disabled")
            return .skippedDisabled
        }
        if kvWarmupExecutorOverride == nil && (TelemetryLogger.isRunningUnderXCTest || streamExecutorOverride != nil) {
            logVisualKVWarmupSkipped("xctest_disabled")
            return .skippedXCTest
        }
        if isPreparingResponse || activeStreamTask != nil {
            logVisualKVWarmupSkipped("active_turn")
            return .skippedActiveTurn
        }

        let resolvedHash: String
        if let frameHash, !frameHash.isEmpty {
            resolvedHash = frameHash
        } else {
            resolvedHash = Self.sha256Hex(jpegData)
        }
        let visualKey = currentVisualKVWarmupKey(frameHash: resolvedHash)
        let now = nowProvider()

        if let last = visualKVWarmupLastWarmedAt[visualKey], dedupSeconds > 0, (now - last) < dedupSeconds {
            logVisualKVWarmupSkipped("already_warm")
            return .skippedCooldown
        }

        if let existing = visualKVWarmupTask, visualKVWarmupInFlightKey == visualKey {
            let targetGeneration = visualKVWarmupGeneration
            let waiterID = UUID()
            visualKVWarmupWaiters.insert(waiterID)
            logVisualKVWarmupSkipped("in_flight")
            let outcome = await withTaskCancellationHandler {
                let result = await existing.value
                self.removeVisualKVWarmupWaiter(waiterID, generation: targetGeneration, cancelIfEmpty: false)
                return result
            } onCancel: {
                Task {
                    await self.removeVisualKVWarmupWaiter(waiterID, generation: targetGeneration, cancelIfEmpty: true)
                }
            }
            return Task.isCancelled ? .cancelled : outcome
        }

        let scope = VisualKVWarmupScope(
            prefixKey: visualKey.prefixKey,
            conversationStateVersion: visualKey.conversationStateVersion
        )
        if let lastAttempt = visualKVWarmupLastAttempt,
           lastAttempt.scope == scope,
           minIntervalSeconds > 0,
           (now - lastAttempt.startedAt) < minIntervalSeconds {
            logVisualKVWarmupSkipped(ResponsesKVWarmupOutcome.skippedFlickerCooldown.rawValue)
            return .skippedFlickerCooldown
        }

        if visualKVWarmupTask != nil {
            cancelVisualKVWarmupNow()
        }
        // Supersede any in-flight text-only warmup or HEAD prewarm so visual warmup owns the socket cleanly.
        cancelKVWarmup()
        cancelPrewarmConnection()

        visualKVWarmupGeneration &+= 1
        let generation = visualKVWarmupGeneration
        let waiterID = UUID()
        visualKVWarmupInFlightKey = visualKey
        visualKVWarmupWaiters = [waiterID]
        let task = Task<ResponsesKVWarmupOutcome, Never> {
            await self.performVisualKVWarmup(
                jpegData: jpegData,
                visualKey: visualKey,
                generation: generation,
                startedAt: now
            )
        }
        visualKVWarmupTask = task

        let outcome = await withTaskCancellationHandler {
            let result = await task.value
            self.removeVisualKVWarmupWaiter(waiterID, generation: generation, cancelIfEmpty: false)
            return result
        } onCancel: {
            Task {
                await self.removeVisualKVWarmupWaiter(waiterID, generation: generation, cancelIfEmpty: true)
            }
        }
        return Task.isCancelled ? .cancelled : outcome
    }

    private func performVisualKVWarmup(
        jpegData: Data,
        visualKey: VisualKVWarmupKey,
        generation: UInt64,
        startedAt: CFAbsoluteTime
    ) async -> ResponsesKVWarmupOutcome {
        defer { clearVisualKVWarmupTaskIfMatching(generation: generation) }
        guard !Task.isCancelled, visualKVWarmupGeneration == generation else {
            logVisualKVWarmupSkipped("cancelled", startedAt: startedAt)
            return .cancelled
        }
        if isExplicitlyDisconnected {
            logVisualKVWarmupSkipped("disconnected", startedAt: startedAt)
            return .disconnected
        }
        if isPreparingResponse || activeStreamTask != nil {
            logVisualKVWarmupSkipped("active_turn", startedAt: startedAt)
            return .skippedActiveTurn
        }
        do {
            let (request, builtKey) = try await buildVisualKVWarmupURLRequest(
                jpegData: jpegData,
                frameHash: visualKey.frameHash
            )
            guard !Task.isCancelled,
                  visualKVWarmupGeneration == generation,
                  builtKey == visualKey else {
                logVisualKVWarmupSkipped("cancelled", startedAt: startedAt)
                return .cancelled
            }
            if isExplicitlyDisconnected {
                logVisualKVWarmupSkipped("disconnected", startedAt: startedAt)
                return .disconnected
            }
            if isPreparingResponse || activeStreamTask != nil {
                logVisualKVWarmupSkipped("active_turn", startedAt: startedAt)
                return .skippedActiveTurn
            }
            guard !_rateLimitGate.isCoolingDown else {
                logVisualKVWarmupSkipped(ResponsesKVWarmupOutcome.rateLimited.rawValue, startedAt: startedAt)
                return .rateLimited
            }

            let responseData: Data
            let statusCode: Int
            var retryAfter: TimeInterval?
            if let override = kvWarmupExecutorOverride {
                let result = try await override(request)
                responseData = result.data
                statusCode = result.statusCode
            } else {
                let bridge = ensureStreamBridge()
                let result = try await bridge.executeNonStreaming(request)
                responseData = result.data
                statusCode = result.statusCode
                retryAfter = result.retryAfter
            }
            if statusCode == 429 {
                let bodyHint = ResponsesRateLimitGate.retryAfter(nil, message: String(data: responseData, encoding: .utf8))
                _rateLimitGate.arm(retryAfter: [retryAfter, bodyHint].compactMap { $0 }.max())
            }

            guard !Task.isCancelled, visualKVWarmupGeneration == generation else {
                logVisualKVWarmupSkipped("cancelled", startedAt: startedAt)
                return .cancelled
            }
            if isExplicitlyDisconnected {
                logVisualKVWarmupSkipped("disconnected", startedAt: startedAt)
                return .disconnected
            }

            let finishedAt = nowProvider()
            let elapsedMs = max(0, Int(((finishedAt - startedAt) * 1000.0).rounded()))
            guard (200..<300).contains(statusCode) else {
                let detail = Self.formatHTTPErrorDetail(body: responseData, statusCode: statusCode)
                telemetry.logEvent("responses.visual_kv_warmup_done", fields: [
                    "status_code": statusCode,
                    "elapsed_ms": elapsedMs,
                    "input_tokens": 0,
                    "cached_tokens": 0,
                    "output_tokens": 0,
                    "error": String(detail.prefix(200))
                ])
                return .failed
            }

            let parsedJSON = (try? JSONSerialization.jsonObject(with: responseData, options: [])) as? [String: Any]
            let usage = parsedJSON.flatMap { ResponsesSSEParser.parseUsage(from: $0) }
            recordVisualKVWarmupSuccess(key: builtKey, finishedAt: finishedAt)
            telemetry.logEvent("responses.visual_kv_warmup_done", fields: [
                "status_code": statusCode,
                "elapsed_ms": elapsedMs,
                "input_tokens": usage?.inputTokens ?? 0,
                "cached_tokens": usage?.cachedTokens ?? 0,
                "output_tokens": usage?.outputTokens ?? 0
            ])
            return .warmed
        } catch is CancellationError {
            logVisualKVWarmupSkipped("cancelled", startedAt: startedAt)
            return .cancelled
        } catch let urlError as URLError where urlError.code == .cancelled {
            logVisualKVWarmupSkipped("cancelled", startedAt: startedAt)
            return .cancelled
        } catch {
            let finishedAt = nowProvider()
            let elapsedMs = max(0, Int(((finishedAt - startedAt) * 1000.0).rounded()))
            telemetry.logEvent("responses.visual_kv_warmup_done", fields: [
                "status_code": 0,
                "elapsed_ms": elapsedMs,
                "input_tokens": 0,
                "cached_tokens": 0,
                "output_tokens": 0,
                "error": String(error.localizedDescription.prefix(200))
            ])
            return .failed
        }
    }

    private func cancelPrewarmConnection() {
        prewarmGeneration &+= 1
        prewarmTask?.cancel()
        prewarmTask = nil
        prewarmWaiters.removeAll()
    }

    private func clearPrewarmTaskIfMatching(generation: UInt64) {
        guard prewarmGeneration == generation else { return }
        prewarmTask = nil
        prewarmWaiters.removeAll()
    }

    private func removePrewarmWaiter(_ waiterID: UUID, generation: UInt64, cancelIfEmpty: Bool) {
        guard prewarmGeneration == generation else { return }
        prewarmWaiters.remove(waiterID)
        if cancelIfEmpty && prewarmWaiters.isEmpty {
            cancelPrewarmConnection()
        }
    }

    /// Prewarms AAD/API auth headers and the pooled HTTP/2 + TLS 1.3 connection on the exact same
    /// `URLSession` instance and `responsesURL` used for streaming `POST /openai/v1/responses`.
    /// Deduplicates concurrent calls, skips when connection activity happened within `maxIdleSeconds`,
    /// skips during active/preparing turns, after explicit `disconnect()`, or under `XCTestCase` without
    /// `prewarmHandlerOverride`, and never throws or blocks turns.
    public func prewarmConnection(maxIdleSeconds: TimeInterval = 45) async {
        guard !Task.isCancelled, !_rateLimitGate.isCoolingDown else { return }
        guard !isExplicitlyDisconnected, !isPreparingResponse, activeStreamTask == nil else {
            return
        }
        if prewarmHandlerOverride == nil && (TelemetryLogger.isRunningUnderXCTest || streamExecutorOverride != nil) {
            return
        }

        let now = nowProvider()
        if let last = lastConnectionActivityAt, maxIdleSeconds > 0, (now - last) < maxIdleSeconds {
            return
        }
        if let existing = prewarmTask {
            let targetGeneration = prewarmGeneration
            let waiterID = UUID()
            prewarmWaiters.insert(waiterID)
            await withTaskCancellationHandler {
                await existing.value
                self.removePrewarmWaiter(waiterID, generation: targetGeneration, cancelIfEmpty: false)
            } onCancel: {
                Task {
                    await self.removePrewarmWaiter(waiterID, generation: targetGeneration, cancelIfEmpty: true)
                }
            }
            return
        }

        prewarmGeneration &+= 1
        let generation = prewarmGeneration
        let waiterID = UUID()
        prewarmWaiters = [waiterID]
        let startedAt = nowProvider()
        let task = Task<Void, Never> {
            await self.performPrewarm(generation: generation, startedAt: startedAt)
        }
        prewarmTask = task
        await withTaskCancellationHandler {
            await task.value
            self.removePrewarmWaiter(waiterID, generation: generation, cancelIfEmpty: false)
        } onCancel: {
            Task {
                await self.removePrewarmWaiter(waiterID, generation: generation, cancelIfEmpty: true)
            }
        }
    }

    private func ensureStreamBridge() -> ResponsesURLSessionStreamBridge {
        if let existing = streamBridge {
            return existing
        }
        let bridge = ResponsesURLSessionStreamBridge()
        streamBridge = bridge
        return bridge
    }

    private func performPrewarm(generation: UInt64, startedAt: CFAbsoluteTime) async {
        defer { clearPrewarmTaskIfMatching(generation: generation) }
        guard !Task.isCancelled,
              prewarmGeneration == generation,
              !isExplicitlyDisconnected,
              !isPreparingResponse,
              activeStreamTask == nil else {
            return
        }
        do {
            let endpoint = try Self.resolveEndpointURL(config: config, explicitURL: explicitEndpointURL)
            let authHeaders = try await resolveAuthHeaders()
            guard !Task.isCancelled,
                  prewarmGeneration == generation,
                  !isExplicitlyDisconnected,
                  !isPreparingResponse,
                  activeStreamTask == nil else {
                return
            }

            var request = URLRequest(url: endpoint)
            request.httpMethod = "HEAD"
            request.timeoutInterval = 5
            for (key, value) in authHeaders {
                request.setValue(value, forHTTPHeaderField: key)
            }

            guard !_rateLimitGate.isCoolingDown else { return }
            let statusCode: Int
            var retryAfter: TimeInterval?
            if let override = prewarmHandlerOverride {
                statusCode = try await override(request)
            } else {
                let result = try await ensureStreamBridge().executeNonStreaming(request)
                statusCode = result.statusCode
                retryAfter = result.retryAfter
            }
            if statusCode == 429 { _rateLimitGate.arm(retryAfter: retryAfter) }

            guard !Task.isCancelled,
                  prewarmGeneration == generation,
                  !isExplicitlyDisconnected else {
                return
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
        } catch is CancellationError {
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            return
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

    private func syncChainAfterWindowAppend(_ previous: ResponsesConversationWindow) {
        let newlyPrunedScreenshots = conversationWindow.prunedScreenshotCount - previous.prunedScreenshotCount
        let newlyPrunedItems = conversationWindow.prunedItemCount - previous.prunedItemCount
        guard newlyPrunedScreenshots > 0 || newlyPrunedItems > 0 else { return }
        var saved = prePrunePrefix
        if let responseID = lastServerResponseID, syncedItemCount == committedItemCount,
           syncedItemCount <= previous.items.count {
            var prefix = previous
            if syncedItemCount < prefix.items.count {
                _ = prefix.removeItems(at: Array(syncedItemCount..<prefix.items.count))
            }
            saved = (prefix, responseID)
        }
        resetServerChain()
        prePrunePrefix = saved
        if newlyPrunedItems > 0 {
            let uncommittedAfter = max(0, previous.items.count - committedItemCount) + 1
            committedItemCount = max(0, conversationWindow.items.count - uncommittedAfter)
        }
        if newlyPrunedScreenshots > 0 {
            telemetry.logEvent("responses.image_watermark_pruned", fields: [
                "pruned_count": newlyPrunedScreenshots,
                "retained_count": conversationWindow.retainedScreenshotCount,
                "total_pruned": conversationWindow.prunedScreenshotCount,
                "threshold": conversationWindow.imageWatermarkThreshold,
                "retain_target": conversationWindow.imageWatermarkRetainCount,
                "mode": conversationWindow.maxRetainedScreenshots == nil ? "batch_watermark" : "sliding_window"
            ])
        }
        if newlyPrunedItems > 0 {
            telemetry.logEvent("responses.item_watermark_pruned", fields: [
                "pruned_count": newlyPrunedItems,
                "retained_items": conversationWindow.items.count,
                "total_pruned_items": conversationWindow.prunedItemCount
            ])
        }
    }

    public func sendUserText(_ text: String, attachedJPEG: Data? = nil, triggerResponse: Bool = true) async throws {
        isExplicitlyDisconnected = false
        discardAllUnpromotedSpeculativeResponses()
        if triggerResponse && (isPreparingResponse || activeStreamTask != nil || !inFlightResponseAppendedIndices.isEmpty) {
            await cancelResponse()
        }
        let previousWindow = conversationWindow
        conversationWindow.appendUserMessage(
            text: text,
            jpegData: attachedJPEG,
            imageDetail: defaultImageDetail
        )
        conversationStateVersion &+= 1
        syncChainAfterWindowAppend(previousWindow)
        if triggerResponse {
            try await createResponse()
        }
    }

    public func sendUserText(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        triggerResponse: Bool = true
    ) async throws {
        try await sendUserText(
            text,
            attachedImages: attachedImages,
            triggerResponse: triggerResponse,
            responseGeneration: nil
        )
    }

    public func sendUserText(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        triggerResponse: Bool = true,
        responseGeneration: UInt64?
    ) async throws {
        isExplicitlyDisconnected = false
        discardAllUnpromotedSpeculativeResponses()
        if triggerResponse && (isPreparingResponse || activeStreamTask != nil || !inFlightResponseAppendedIndices.isEmpty) {
            await cancelResponse()
        }
        let previousWindow = conversationWindow
        pendingIncompleteRollback = nil
        conversationWindow.appendUserMessage(
            text: text,
            images: attachedImages,
            imageDetail: defaultImageDetail
        )
        conversationStateVersion &+= 1
        syncChainAfterWindowAppend(previousWindow)
        if triggerResponse {
            try await createResponse(responseGeneration: responseGeneration)
        }
    }

    public func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {
        isExplicitlyDisconnected = false
        discardAllUnpromotedSpeculativeResponses()
        let previousWindow = conversationWindow
        conversationWindow.appendScreenAttachment(
            jpegData: jpeg,
            caption: caption,
            detail: defaultImageDetail
        )
        conversationStateVersion &+= 1
        syncChainAfterWindowAppend(previousWindow)
    }

    public func sendScreenAttachment(_ jpeg: Data, caption: String, detail: ResponsesImageDetail) async throws {
        isExplicitlyDisconnected = false
        discardAllUnpromotedSpeculativeResponses()
        let previousWindow = conversationWindow
        conversationWindow.appendScreenAttachment(
            jpegData: jpeg,
            caption: caption,
            detail: detail
        )
        conversationStateVersion &+= 1
        syncChainAfterWindowAppend(previousWindow)
    }

    public func sendScreenAttachment(_ jpeg: Data, caption: String, triggerResponse: Bool) async throws {
        isExplicitlyDisconnected = false
        discardAllUnpromotedSpeculativeResponses()
        if triggerResponse && (isPreparingResponse || activeStreamTask != nil || !inFlightResponseAppendedIndices.isEmpty) {
            await cancelResponse()
        }
        let previousWindow = conversationWindow
        conversationWindow.appendScreenAttachment(
            jpegData: jpeg,
            caption: caption,
            detail: defaultImageDetail
        )
        conversationStateVersion &+= 1
        syncChainAfterWindowAppend(previousWindow)
        if triggerResponse {
            try await createResponse()
        }
    }

    public func cancelResponse() async {
        let wasRateLimited = (rateLimitedGeneration == activeStreamGeneration)
        let restoredAwaitingPromotion = rollbackAnyAwaitingPromotedSpeculative()
        activeStreamGeneration = generationCounter.next()
        isPreparingResponse = false
        activeStreamTask?.cancel()
        activeStreamTask = nil
        activePromotedSpeculativeID = nil
        discardAllUnpromotedSpeculativeResponses()
        if !restoredAwaitingPromotion {
            rollbackInFlightResponseItems(rateLimited: wasRateLimited)
        }
    }

    // MARK: - Isolated Partial ASR Speculative Responses

    public nonisolated var supportsSpeculativeResponses: Bool { true }

    public nonisolated var speculativeSkipReason: String? {
        if _rateLimitGate.isCoolingDown { return "rate_limit_cooldown" }
        return activeImageCount.withLock { $0 >= 8 ? "image_budget" : nil }
    }

    public func compactAfterCompletedTurn() async {
        guard !Task.isCancelled, !isPreparingResponse, activeStreamTask == nil,
              activeSpeculativeEntry == nil, !promotedUsageGate.hasAwaitingRollback,
              inFlightResponseAppendedIndices.isEmpty,
              committedItemCount == conversationWindow.items.count,
              conversationWindow.retainedScreenshotCount >= 6 else { return }
        let removed = conversationWindow.pruneScreenshotsToRetain(2)
        guard removed > 0 else { return }
        conversationStateVersion &+= 1
        resetServerChain()
        telemetry.logEvent("responses.image_watermark_pruned", fields: [
            "mode": "turn_end", "pruned_count": removed, "retained_count": 2
        ])
    }

    internal func hasPendingSpeculativeResponseForTesting() -> Bool {
        activeSpeculativeEntry != nil
    }

    internal func isActiveSpeculativeCompletedForTesting() -> Bool {
        activeSpeculativeEntry?.isCompleted == true
    }

    internal func hasActiveSpeculativeResponseCreatedForTesting() -> Bool {
        activeSpeculativeEntry?.receivedResponseCreated == true
    }

    public func startSpeculativeResponse(
        _ text: String,
        attachedJPEG: Data? = nil
    ) async -> UUID? {
        let images = attachedJPEG.flatMap { $0.isEmpty ? nil : [ScreenImageAttachment(jpegData: $0)] } ?? []
        return await startSpeculativeResponse(text, attachedImages: images)
    }

    private func logSpeculativeSkipped(reason: String, utteranceID: String?) {
        var fields: [String: Any] = [
            "reason": reason,
            "trigger_source": "speech_stopped",
            "request_dispatched": false,
        ]
        if let utteranceID, !utteranceID.isEmpty {
            fields["utterance_id"] = utteranceID
        }
        telemetry.logEvent("speculative.skipped", fields: fields)
    }

    public func startSpeculativeResponse(
        _ text: String,
        attachedImages: [ScreenImageAttachment]
    ) async -> UUID? {
        await startSpeculativeResponse(
            text,
            attachedImages: attachedImages,
            utteranceID: nil,
            attempt: nil
        )
    }

    /// Launches a 100% isolated speculative `/openai/v1/responses` SSE request built from an
    /// immutable snapshot of `conversationWindow`, `lastServerResponseID`, and `instructions`,
    /// sharing the same hot `URLSession` HTTP/2 socket.
    ///
    /// While unpromoted (`!entry.isPromoted`), this request NEVER mutates `conversationWindow`,
    /// `lastServerResponseID`, `syncedItemCount`, `committedItemCount`, or `usageTotals`, and
    /// NEVER emits any events to `eventHandler`.
    public func startSpeculativeResponse(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        utteranceID: String?,
        attempt: SpeculativeAttemptState?
    ) async -> UUID? {
        if attempt?.isCancelled == true { return nil }
        if let reason = speculativeSkipReason {
            logSpeculativeSkipped(reason: reason, utteranceID: utteranceID)
            return nil
        }
        guard !Task.isCancelled,
              !isExplicitlyDisconnected,
              !isPreparingResponse,
              activeStreamTask == nil else {
            return nil
        }
        discardAllUnpromotedSpeculativeResponses()
        cancelKVWarmup()
        cancelPrewarmConnection()

        // Take a strictly immutable value-type snapshot of the formal conversation window.
        var snapshotWindow = conversationWindow
        let snapshotPrunedScreenshotsBefore = snapshotWindow.prunedScreenshotCount
        let snapshotPrunedItemsBefore = snapshotWindow.prunedItemCount
        snapshotWindow.appendUserMessage(
            text: text,
            images: attachedImages,
            imageDetail: defaultImageDetail
        )
        let snapshotDidPrune =
            snapshotWindow.prunedScreenshotCount > snapshotPrunedScreenshotsBefore
            || snapshotWindow.prunedItemCount > snapshotPrunedItemsBefore
        let snapshotLastServerResponseID = snapshotDidPrune ? nil : lastServerResponseID
        let snapshotSyncedItemCount = snapshotDidPrune ? 0 : syncedItemCount
        let snapshotSyncedPrunedScreenshots = snapshotDidPrune ? 0 : syncedPrunedScreenshotCount
        let snapshotSyncedPrunedItems = snapshotDidPrune ? 0 : syncedPrunedItemCount

        let (payload, specPrevID, specTransmittedImages) = Self.buildRequestPayload(
            window: snapshotWindow,
            model: model,
            reasoningEffort: reasoningEffort,
            maxOutputTokens: maxOutputTokens,
            lastServerResponseID: snapshotLastServerResponseID,
            syncedItemCount: snapshotSyncedItemCount,
            syncedPrunedScreenshotCount: snapshotSyncedPrunedScreenshots,
            syncedPrunedItemCount: snapshotSyncedPrunedItems,
            forceFullWindow: false
        )
        guard let body = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            return nil
        }

        let entry = SpeculativeEntry(
            userText: text,
            attachedImages: attachedImages,
            baseVersion: conversationStateVersion,
            turnPrefixKey: currentKVWarmupPrefixKey(),
            requestContext: RequestDiagnosticContext(
                usedPreviousResponseID: specPrevID != nil,
                transmittedImageCount: specTransmittedImages
            ),
            utteranceID: utteranceID,
            attempt: attempt ?? SpeculativeAttemptState()
        )
        activeSpeculativeEntry = entry
        let executor = resolveStreamExecutor()
        entry.task = Task<Void, Never> {
            await self.runSpeculativeStream(
                entry: entry,
                requestBody: body,
                executor: executor
            )
        }
        return entry.id
    }

    /// Atomically commits an unpromoted speculative response into `conversationWindow` and
    /// adopts its buffered/live stream into the formal active turn.
    public func promoteSpeculativeResponse(id: UUID) async -> SpeculativePromotionResult {
        guard let entry = activeSpeculativeEntry, entry.id == id else {
            return .failed(reason: "speculative_failed")
        }
        guard !entry.isDiscarded, !entry.isPromoted else {
            if activeSpeculativeEntry?.id == id {
                activeSpeculativeEntry = nil
            }
            return .failed(reason: "cancelled", outcome: .cancelled)
        }
        if entry.sawError {
            let outcome = entry.terminalMetadata?.outcome ?? .failed(message: entry.errorMessage ?? "speculative_failed")
            let meta = entry.terminalMetadata
            entry.isDiscarded = true
            entry.task?.cancel()
            logDiscardedSpeculativeUsageIfNeeded(entry)
            activeSpeculativeEntry = nil
            return .failed(reason: "speculative_failed", outcome: outcome, metadata: meta)
        }
        if entry.isCompleted || entry.isIncomplete {
            let outcome = entry.terminalMetadata?.outcome
                ?? (entry.isIncomplete ? .incompleteUnknown(reason: nil) : .completed)
            if outcome != .completed {
                let reason: String
                switch outcome {
                case .filtered:
                    reason = "speculative_filtered"
                case .refused:
                    reason = "speculative_refused"
                case .outputLimit, .incompleteUnknown:
                    reason = "speculative_incomplete"
                case .failed:
                    reason = "speculative_failed"
                case .cancelled:
                    reason = "cancelled"
                case .completed:
                    reason = "speculative_failed"
                }
                let meta = entry.terminalMetadata
                entry.isDiscarded = true
                entry.task?.cancel()
                logDiscardedSpeculativeUsageIfNeeded(entry)
                activeSpeculativeEntry = nil
                return .failed(reason: reason, outcome: outcome, metadata: meta)
            }
        }
        guard entry.baseVersion == conversationStateVersion,
              !isExplicitlyDisconnected,
              !isPreparingResponse,
              activeStreamTask == nil else {
            entry.isDiscarded = true
            entry.task?.cancel()
            logDiscardedSpeculativeUsageIfNeeded(entry)
            activeSpeculativeEntry = nil
            return .failed(reason: "speculative_failed")
        }

        // Snapshot pre-promote formal state inside `promotedUsageGate` so `confirmPromotedSpeculativeAdoption`
        // immediately releases it and `abortSpeculativePromotion` can undo all mutations strictly before confirm.
        let previousWindow = conversationWindow
        let promotedGeneration = generationCounter.next()
        let rollbackSnapshot = PromotedSpeculativeRollbackSnapshot(
            id: entry.id,
            promotedGeneration: promotedGeneration,
            postPromoteVersion: conversationStateVersion &+ 1,
            window: previousWindow,
            lastServerResponseID: lastServerResponseID,
            syncedItemCount: syncedItemCount,
            syncedPrunedScreenshotCount: syncedPrunedScreenshotCount,
            syncedPrunedItemCount: syncedPrunedItemCount,
            committedItemCount: committedItemCount,
            usageTotals: usageTotals,
            completedRealTurnInConversation: completedRealTurnInConversation,
            completedRealTurnPrefixes: kvWarmupCompletedRealTurnPrefixes,
            prePrunePrefix: prePrunePrefix
        )
        promotedUsageGate.markAwaitingAdoption(generation: promotedGeneration, rollback: rollbackSnapshot)

        // Commit the speculative user turn + screenshot(s) atomically into formal conversationWindow.
        conversationWindow.appendUserMessage(
            text: entry.userText,
            images: entry.attachedImages,
            imageDetail: defaultImageDetail
        )
        conversationStateVersion &+= 1
        syncChainAfterWindowAppend(previousWindow)
        var completedUsageSnapshot: SpeculativeUsageSnapshot? = nil
        if entry.isCompleted, let usage = entry.usage {
            usageTotals.record(usage)
            completedUsageSnapshot = SpeculativeUsageSnapshot(
                model: model,
                reasoningEffort: reasoningEffort.rawValue,
                inputTokens: usage.inputTokens,
                cachedTokens: usage.cachedTokens,
                outputTokens: usage.outputTokens,
                reasoningTokens: usage.reasoningTokens,
                activeImageCount: conversationWindow.retainedScreenshotCount
            )
            entry.usage = nil
        }

        var completedMetadata = entry.terminalMetadata
        if var meta = completedMetadata {
            meta.retainedImageCount = conversationWindow.retainedScreenshotCount
            completedMetadata = meta
        }

        let snapshot = SpeculativePromotionSnapshot(
            id: entry.id,
            receivedResponseCreated: entry.receivedResponseCreated,
            bufferedDeltas: entry.bufferedDeltas,
            fullAssistantTextIfNoDeltas: entry.fullAssistantTextIfNoDeltas,
            isCompleted: entry.isCompleted,
            isIncomplete: entry.isIncomplete,
            responseGeneration: promotedGeneration,
            completedUsage: completedUsageSnapshot,
            terminalMetadata: completedMetadata
        )
        entry.bufferedDeltas.removeAll()
        entry.fullAssistantTextIfNoDeltas = nil

        if entry.isCompleted {
            if let assistantText = entry.finalAssistantTextForWindow, !assistantText.isEmpty {
                conversationWindow.appendAssistantText(assistantText)
                entry.finalAssistantTextForWindow = nil
            }
            completedRealTurnInConversation = true
            recordCompletedRealTurnPrefix(entry.turnPrefixKey)
            inFlightResponseAppendedIndices.removeAll()
            prePrunePrefix = nil
            committedItemCount = conversationWindow.items.count
            if !entry.isIncomplete,
               !entry.sawError,
               let rid = entry.responseID,
               !rid.isEmpty {
                lastServerResponseID = rid
                syncedItemCount = conversationWindow.items.count
                syncedPrunedScreenshotCount = conversationWindow.prunedScreenshotCount
                syncedPrunedItemCount = conversationWindow.prunedItemCount
            } else {
                resetServerChain()
            }
            activeStreamGeneration = promotedGeneration
            entry.isPromoted = true
            activeSpeculativeEntry = nil
            return .promoted(snapshot)
        }

        // Speculative stream is still in flight: compute `turnStartIndex` AFTER `syncChainAfterWindowAppend`
        // (matching `createResponse()`) so 160->82 item compaction still tracks the newly appended user turn
        // for barge-in rollback.
        let turnStartIndex = max(committedItemCount, syncedItemCount)
        var appendedIndices: [Int] = []
        let clampedStart = min(turnStartIndex, conversationWindow.items.count)
        if clampedStart < conversationWindow.items.count {
            appendedIndices.append(contentsOf: clampedStart..<conversationWindow.items.count)
        }
        if let assistantText = entry.finalAssistantTextForWindow, !assistantText.isEmpty {
            let idx = conversationWindow.items.count
            conversationWindow.appendAssistantText(assistantText)
            if conversationWindow.items.count > idx {
                appendedIndices.append(idx)
            }
            entry.finalAssistantTextForWindow = nil
        }
        inFlightResponseAppendedIndices = appendedIndices

        activeStreamGeneration = promotedGeneration
        entry.isPromoted = true
        entry.promotedGeneration = promotedGeneration
        activePromotedSpeculativeID = entry.id
        let speculativeTask = entry.task
        activeStreamTask = Task<Void, Error> {
            await withTaskCancellationHandler {
                await speculativeTask?.value
            } onCancel: {
                speculativeTask?.cancel()
            }
        }
        activeSpeculativeEntry = nil
        return .promoted(snapshot)
    }

    /// Cancels and removes an unpromoted speculative response (`URLSessionDataTask.cancel()` -> HTTP/2 `RST_STREAM`),
    /// leaving formal `conversationWindow`, `lastServerResponseID`, `syncedItemCount`, `committedItemCount`,
    /// and `usageTotals` 100% untouched.
    public func discardSpeculativeResponse(id: UUID) async {
        guard let entry = activeSpeculativeEntry, entry.id == id else { return }
        entry.isDiscarded = true
        entry.task?.cancel()
        logDiscardedSpeculativeUsageIfNeeded(entry)
        activeSpeculativeEntry = nil
    }

    private nonisolated func logUnpromotedUsage(_ usage: SpeculativeUsageSnapshot) {
        telemetry.logResponsesUsage(
            model: usage.model, reasoningEffort: usage.reasoningEffort,
            inputTokens: usage.inputTokens, cachedTokens: usage.cachedTokens,
            outputTokens: usage.outputTokens, reasoningTokens: usage.reasoningTokens,
            activeImageCount: nil, round: nil, callID: nil,
            turnOverride: 0, includeActiveRoundContext: false,
            speculative: true, promoted: false
        )
    }

    @discardableResult
    private func restorePromotedSpeculativeRollback(_ rollback: PromotedSpeculativeRollbackSnapshot) -> Bool {
        guard rollback.postPromoteVersion == conversationStateVersion,
              !isPreparingResponse,
              (activeStreamTask == nil || activeStreamGeneration == rollback.promotedGeneration) else {
            return false
        }
        if activeStreamGeneration == rollback.promotedGeneration || activePromotedSpeculativeID == rollback.id {
            activeStreamGeneration = generationCounter.next()
            activeStreamTask?.cancel()
            activeStreamTask = nil
            activePromotedSpeculativeID = nil
            rateLimitedGeneration = nil
        }
        conversationWindow = rollback.window
        lastServerResponseID = rollback.lastServerResponseID
        syncedItemCount = rollback.syncedItemCount
        syncedPrunedScreenshotCount = rollback.syncedPrunedScreenshotCount
        syncedPrunedItemCount = rollback.syncedPrunedItemCount
        committedItemCount = rollback.committedItemCount
        usageTotals = rollback.usageTotals
        completedRealTurnInConversation = rollback.completedRealTurnInConversation
        kvWarmupCompletedRealTurnPrefixes = rollback.completedRealTurnPrefixes
        prePrunePrefix = rollback.prePrunePrefix
        inFlightResponseAppendedIndices.removeAll()
        conversationStateVersion &+= 1
        return true
    }

    @discardableResult
    private func rollbackAnyAwaitingPromotedSpeculative() -> Bool {
        let pending = promotedUsageGate.abortAllAwaitingRollbacks()
        for usage in pending.bufferedUsages { logUnpromotedUsage(usage) }
        guard let rollback = pending.latestRollback else { return false }
        return restorePromotedSpeculativeRollback(rollback)
    }

    /// Aborts a prepared promotion strictly BEFORE `confirmPromotedSpeculativeAdoption` (mutually exclusive,
    /// at-most-once): cancels any in-flight stream, flushes buffered usage as unpromoted, and restores all
    /// pre-promote formal conversation & server-chain state cleanly. Once confirmed, this is a strict no-op.
    public func abortSpeculativePromotion(id: UUID, responseGeneration: UInt64?) async {
        if activeSpeculativeEntry?.id == id { await discardSpeculativeResponse(id: id) }
        let abortResult = promotedUsageGate.abortAdoption(generation: responseGeneration, id: id)
        if let usage = abortResult.bufferedUsage { logUnpromotedUsage(usage) }
        if let rollback = abortResult.rollback {
            restorePromotedSpeculativeRollback(rollback)
        }
    }

    /// Cancels a speculative response ONLY if it matches `id` and is still unpromoted or the currently active
    /// in-flight stream, never rolling back an already-adopted completed turn.
    public func cancelPromotedSpeculativeResponse(id: UUID) async {
        if activeSpeculativeEntry?.id == id {
            await discardSpeculativeResponse(id: id)
            return
        }
        guard activePromotedSpeculativeID == id else { return }
        await cancelResponse()
    }

    public nonisolated func confirmPromotedSpeculativeAdoption(
        responseGeneration: UInt64,
        turn: Int,
        round: Int,
        callID: String
    ) {
        if let usage = promotedUsageGate.bindAdopted(
            generation: responseGeneration,
            turn: turn,
            round: round,
            callID: callID
        ) {
            telemetry.logResponsesUsage(
                model: usage.model, reasoningEffort: usage.reasoningEffort,
                inputTokens: usage.inputTokens, cachedTokens: usage.cachedTokens,
                outputTokens: usage.outputTokens, reasoningTokens: usage.reasoningTokens,
                activeImageCount: usage.activeImageCount,
                round: round, callID: callID, turnOverride: turn,
                speculative: true, promoted: true
            )
        }
    }

    public nonisolated func abortPromotedSpeculativeAdoption(responseGeneration: UInt64) {
        if let usage = promotedUsageGate.abortAdoption(generation: responseGeneration).bufferedUsage {
            logUnpromotedUsage(usage)
        }
    }

    internal func discardAllUnpromotedSpeculativeResponses() {
        rollbackAnyAwaitingPromotedSpeculative()
        guard let entry = activeSpeculativeEntry else { return }
        entry.isDiscarded = true
        entry.task?.cancel()
        logDiscardedSpeculativeUsageIfNeeded(entry)
        activeSpeculativeEntry = nil
    }

    private func logDiscardedSpeculativeUsageIfNeeded(_ entry: SpeculativeEntry) {
        guard !entry.isPromoted, let usage = entry.usage else { return }
        entry.usage = nil
        logUnpromotedUsage(SpeculativeUsageSnapshot(
            model: model, reasoningEffort: reasoningEffort.rawValue,
            inputTokens: usage.inputTokens, cachedTokens: usage.cachedTokens,
            outputTokens: usage.outputTokens, reasoningTokens: usage.reasoningTokens,
            activeImageCount: nil
        ))
    }

    private func handleSpeculativeThrottle(
        entry: SpeculativeEntry,
        message: String,
        response: ResponsesHTTPStreamResponse,
        request: URLRequest,
        executor: ResponsesStreamExecutor
    ) async {
        guard !entry.isDiscarded else { return }
        guard let generation = entry.promotedGeneration else {
            let bodyHint = ResponsesRateLimitGate.retryAfter(nil, message: message)
            _rateLimitGate.arm(retryAfter: [response.retryAfter, bodyHint].compactMap { $0 }.max())
            handleSpeculativeStreamFailure(entry: entry, message: message)
            telemetry.logEvent("responses.rate_limited", fields: ["source": "speculative", "retry_delay_ms": 0])
            return
        }
        do {
            try await handleRateLimit(
                message: message, response: response, request: request,
                requestContext: entry.requestContext, turnPrefixKey: entry.turnPrefixKey,
                generation: generation, executor: executor, emittedOutput: entry.emittedOutput
            )
        } catch {
            if !Task.isCancelled && activeStreamTask != nil {
                handleSpeculativeStreamFailure(entry: entry, message: error.localizedDescription)
            }
        }
    }

    private func runSpeculativeStream(
        entry: SpeculativeEntry,
        requestBody: Data,
        executor: ResponsesStreamExecutor
    ) async {
        defer {
            if entry.isPromoted, let gen = entry.promotedGeneration {
                promotedUsageGate.clearIfUnbuffered(generation: gen)
                clearActiveTaskIfMatching(generation: gen)
            }
        }

        let request: URLRequest
        do {
            let endpoint = try Self.resolveEndpointURL(config: config, explicitURL: explicitEndpointURL)
            let authHeaders = try await resolveAuthHeaders()
            guard !entry.isDiscarded, !Task.isCancelled else { return }
            if !entry.isPromoted, let reason = speculativeSkipReason {
                logSpeculativeSkipped(reason: reason, utteranceID: entry.utteranceID)
                entry.sawError = true
                return
            }
            if entry.isPromoted, let gen = entry.promotedGeneration, activeStreamGeneration != gen {
                return
            }
            var req = URLRequest(url: endpoint)
            req.httpMethod = "POST"
            req.timeoutInterval = 60
            for (key, value) in authHeaders {
                req.setValue(value, forHTTPHeaderField: key)
            }
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            req.httpBody = requestBody
            request = req
        } catch is CancellationError {
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            return
        } catch {
            handleSpeculativeStreamFailure(entry: entry, message: error.localizedDescription)
            return
        }

        guard !entry.isDiscarded, !Task.isCancelled, entry.attempt.tryMarkDispatched() else { return }

        let streamResponse: ResponsesHTTPStreamResponse
        do {
            streamResponse = try await executor(request)
        } catch is CancellationError {
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            return
        } catch {
            if entry.isDiscarded || Task.isCancelled { return }
            handleSpeculativeStreamFailure(entry: entry, message: error.localizedDescription)
            return
        }
        lastConnectionActivityAt = nowProvider()
        entry.httpStatusCode = streamResponse.statusCode
        entry.requestID = streamResponse.requestID
        if streamResponse.statusCode == 429 {
            if entry.isPromoted, let gen = entry.promotedGeneration, activeStreamGeneration == gen {
                rateLimitedGeneration = gen
            }
            _rateLimitGate.arm(retryAfter: streamResponse.retryAfter)
        }

        guard !entry.isDiscarded, !Task.isCancelled else { return }
        if entry.isPromoted, let gen = entry.promotedGeneration, activeStreamGeneration != gen {
            return
        }

        guard (200..<300).contains(streamResponse.statusCode) else {
            var errorBody = Data()
            let maxErrorBytes = 16 * 1024
            do {
                for try await chunk in streamResponse.chunks {
                    if entry.isDiscarded || Task.isCancelled { return }
                    let remaining = maxErrorBytes - errorBody.count
                    if remaining > 0 {
                        errorBody.append(chunk.prefix(remaining))
                    }
                    if errorBody.count >= maxErrorBytes { break }
                }
            } catch {
                // Keep partial error body collected so far.
            }
            let detail = Self.formatHTTPErrorDetail(body: errorBody, statusCode: streamResponse.statusCode)
            if streamResponse.statusCode == 429 || ResponsesRateLimitGate.isRateLimit(detail) {
                await handleSpeculativeThrottle(
                    entry: entry, message: "HTTP \(streamResponse.statusCode): \(detail)",
                    response: streamResponse, request: request, executor: executor
                )
                return
            }
            if let filterMeta = buildHTTPContentFilterMetadata(
                statusCode: streamResponse.statusCode,
                requestID: streamResponse.requestID,
                errorBody: errorBody,
                requestContext: entry.requestContext
            ) {
                if entry.isPromoted, let gen = entry.promotedGeneration, activeStreamGeneration == gen {
                    rollbackInFlightResponseItems(
                        generation: gen,
                        eventName: "responses.refusal_history_rollback",
                        outcomeLabel: filterMeta.outcome.telemetryStatus
                    )
                    activeStreamTask = nil
                    activePromotedSpeculativeID = nil
                    emitEvent(.responseTerminal(filterMeta), responseGeneration: gen)
                } else {
                    entry.terminalMetadata = filterMeta
                    entry.isIncomplete = true
                    entry.isCompleted = true
                }
                return
            }
            let err = ResponsesError.httpError(statusCode: streamResponse.statusCode, message: detail)
            handleSpeculativeStreamFailure(entry: entry, message: err.localizedDescription)
            return
        }

        var parser = ResponsesSSEParser()
        var turnResponseID: String? = entry.responseID
        var turnReceivedTerminalEvent = false
        var turnSawError = false

        do {
            for try await chunk in streamResponse.chunks {
                if entry.isDiscarded || Task.isCancelled { return }
                if entry.isPromoted, let gen = entry.promotedGeneration, activeStreamGeneration != gen {
                    return
                }
                let events = parser.feed(chunk)
                for event in events {
                    if entry.isDiscarded || Task.isCancelled { return }
                    if event.hasAssistantOutput { entry.emittedOutput = true }
                    if entry.isPromoted {
                        guard let gen = entry.promotedGeneration, activeStreamGeneration == gen else { return }
                        if turnResponseID == nil { turnResponseID = entry.responseID }
                        try handleParsedEvent(
                            event,
                            requestContext: entry.requestContext,
                            httpStatusCode: streamResponse.statusCode,
                            requestID: streamResponse.requestID,
                            turnPrefixKey: entry.turnPrefixKey,
                            generation: gen,
                            turnResponseID: &turnResponseID,
                            turnReceivedTerminalEvent: &turnReceivedTerminalEvent,
                            turnSawError: &turnSawError
                        )
                    } else {
                        try bufferSpeculativeParsedEvent(event, entry: entry)
                        if turnResponseID == nil { turnResponseID = entry.responseID }
                    }
                }
            }
            if entry.isDiscarded || Task.isCancelled { return }
            for event in parser.finish() {
                if entry.isDiscarded || Task.isCancelled { return }
                if event.hasAssistantOutput { entry.emittedOutput = true }
                if entry.isPromoted {
                    guard let gen = entry.promotedGeneration, activeStreamGeneration == gen else { return }
                    if turnResponseID == nil { turnResponseID = entry.responseID }
                    try handleParsedEvent(
                        event,
                        requestContext: entry.requestContext,
                        httpStatusCode: streamResponse.statusCode,
                        requestID: streamResponse.requestID,
                        turnPrefixKey: entry.turnPrefixKey,
                        generation: gen,
                        turnResponseID: &turnResponseID,
                        turnReceivedTerminalEvent: &turnReceivedTerminalEvent,
                        turnSawError: &turnSawError
                    )
                } else {
                    try bufferSpeculativeParsedEvent(event, entry: entry)
                    if turnResponseID == nil { turnResponseID = entry.responseID }
                }
            }

            if entry.isPromoted {
                if let gen = entry.promotedGeneration, activeStreamGeneration == gen, !turnReceivedTerminalEvent {
                    inFlightResponseAppendedIndices.removeAll()
                    resetServerChain()
                    activeStreamTask = nil
                    activePromotedSpeculativeID = nil
                    let msg = "Promoted speculative stream ended before completion"
                    telemetry.logError(msg, context: "ResponsesClient.speculative_promoted")
                    emitEvent(.error(msg), responseGeneration: gen)
                }
            } else if !entry.isCompleted {
                entry.sawError = true
                entry.errorMessage = "Speculative stream ended before completion"
                entry.isCompleted = true
            }
            lastConnectionActivityAt = nowProvider()
        } catch let throttle as StreamRateLimit {
            guard !turnReceivedTerminalEvent else { return }
            await handleSpeculativeThrottle(
                entry: entry, message: throttle.message,
                response: streamResponse, request: request, executor: executor
            )
        } catch is CancellationError {
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            return
        } catch {
            if entry.isDiscarded || Task.isCancelled { return }
            if entry.isPromoted {
                guard !turnReceivedTerminalEvent else { return }
            } else if entry.isCompleted {
                return
            }
            handleSpeculativeStreamFailure(entry: entry, message: error.localizedDescription)
        }
    }

    private func buildHTTPContentFilterMetadata(
        statusCode: Int,
        requestID: String?,
        errorBody: Data,
        requestContext: RequestDiagnosticContext
    ) -> ResponseTerminalMetadata? {
        guard statusCode == 400,
              let json = try? JSONSerialization.jsonObject(with: errorBody, options: []) as? [String: Any] else {
            return nil
        }
        let responseObj = json["response"] as? [String: Any]
        let filters = ResponsesSSEParser.parseContentFilters(from: json, responseObj: responseObj)
        guard let filterReason = ResponsesSSEParser.extractContentFilterErrorReason(
            from: json,
            responseObj: responseObj,
            incompleteReason: nil,
            contentFilters: filters
        ) else {
            return nil
        }
        return ResponseTerminalMetadata(
            outcome: .filtered(reason: filterReason),
            responseID: responseObj?["id"] as? String,
            responseStatus: "failed",
            incompleteReason: filterReason,
            httpStatusCode: statusCode,
            requestID: requestID,
            contentFilters: filters,
            usedPreviousResponseID: requestContext.usedPreviousResponseID,
            transmittedImageCount: requestContext.transmittedImageCount,
            retainedImageCount: conversationWindow.retainedScreenshotCount
        )
    }

    private func bufferSpeculativeParsedEvent(
        _ event: ResponsesParsedEvent,
        entry: SpeculativeEntry
    ) throws {
        guard !entry.isCompleted else { return }
        if case .error(let message, let meta) = event,
           meta?.outcome.isFilteredOrRefused != true,
           ResponsesRateLimitGate.isRateLimit(message) {
            throw StreamRateLimit(message: message)
        }
        switch event {
        case .responseCreated(let responseID):
            entry.receivedResponseCreated = true
            if let responseID, !responseID.isEmpty {
                entry.responseID = responseID
            }

        case .assistantTextDelta(let delta):
            if !delta.isEmpty {
                entry.bufferedDeltas.append(delta)
            }

        case .assistantTextDone(let fullText):
            if entry.bufferedDeltas.isEmpty && !fullText.isEmpty {
                entry.fullAssistantTextIfNoDeltas = fullText
            }
            if !fullText.isEmpty {
                entry.finalAssistantTextForWindow = fullText
            }

        case .assistantRefusalDelta, .assistantRefusalDone:
            // Refusal text must never enter desktop DSL buffers or formal conversation history.
            break

        case .responseCompleted(let usage, let parsedMeta),
             .responseIncomplete(let usage, let parsedMeta):
            entry.usage = usage
            if entry.responseID == nil, let rid = parsedMeta.responseID, !rid.isEmpty {
                entry.responseID = rid
            }
            var meta = parsedMeta
            if meta.responseID == nil { meta.responseID = entry.responseID }
            meta.httpStatusCode = entry.httpStatusCode
            meta.requestID = entry.requestID
            meta.usedPreviousResponseID = entry.requestContext.usedPreviousResponseID
            meta.transmittedImageCount = entry.requestContext.transmittedImageCount
            meta.retainedImageCount = conversationWindow.retainedScreenshotCount
            entry.terminalMetadata = meta
            if meta.isHardSafetyOrZeroUsageStop {
                entry.bufferedDeltas.removeAll()
                entry.fullAssistantTextIfNoDeltas = nil
                entry.finalAssistantTextForWindow = nil
            }
            entry.isIncomplete = (meta.outcome != .completed)
            entry.isCompleted = true

        case .error(let message, let parsedMeta):
            var meta = parsedMeta ?? ResponseTerminalMetadata(outcome: .failed(message: message), responseStatus: "failed")
            if meta.responseID == nil { meta.responseID = entry.responseID }
            meta.httpStatusCode = entry.httpStatusCode
            meta.requestID = entry.requestID
            meta.usedPreviousResponseID = entry.requestContext.usedPreviousResponseID
            meta.transmittedImageCount = entry.requestContext.transmittedImageCount
            meta.retainedImageCount = conversationWindow.retainedScreenshotCount
            entry.terminalMetadata = meta
            if meta.outcome.isFilteredOrRefused {
                entry.bufferedDeltas.removeAll()
                entry.fullAssistantTextIfNoDeltas = nil
                entry.finalAssistantTextForWindow = nil
                entry.isIncomplete = true
                entry.isCompleted = true
            } else {
                entry.sawError = true
                entry.errorMessage = message
                entry.isCompleted = true
            }

        case .streamDone:
            break
        }
    }

    private func handleSpeculativeStreamFailure(entry: SpeculativeEntry, message: String) {
        guard !entry.isDiscarded else { return }
        if entry.isPromoted {
            guard let gen = entry.promotedGeneration, activeStreamGeneration == gen else { return }
            inFlightResponseAppendedIndices.removeAll()
            resetServerChain()
            activeStreamTask = nil
            activePromotedSpeculativeID = nil
            telemetry.logError(message, context: "ResponsesClient.speculative_promoted")
            emitEvent(.error(message), responseGeneration: gen)
        } else {
            entry.sawError = true
            entry.errorMessage = message
            entry.isCompleted = true
        }
    }

    public func createResponse() async throws {
        try await createResponse(responseGeneration: nil)
    }

    private func createResponse(responseGeneration: UInt64?) async throws {
        isExplicitlyDisconnected = false
        cancelKVWarmup()
        cancelVisualKVWarmupNow()
        cancelPrewarmConnection()
        await cancelResponse()
        let generation = responseGeneration ?? generationCounter.next()
        activeStreamGeneration = generation
        isPreparingResponse = true
        defer {
            if activeStreamGeneration == generation {
                isPreparingResponse = false
            }
        }
        let turnStart = max(committedItemCount, syncedItemCount)
        if turnStart < conversationWindow.items.count {
            inFlightResponseAppendedIndices = Array(turnStart..<conversationWindow.items.count)
        } else {
            inFlightResponseAppendedIndices.removeAll()
        }

        let request: URLRequest
        let previousResponseID: String?
        let turnPrefixKey: KVWarmupPrefixKey
        let requestContext: RequestDiagnosticContext
        do {
            let built = try await buildURLRequestWithChain(forceFullWindow: false)
            request = built.request
            previousResponseID = built.previousResponseID
            turnPrefixKey = built.prefixKey
            requestContext = built.requestContext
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
            if activeStreamGeneration == generation {
                inFlightResponseAppendedIndices.removeAll()
            }
            throw error
        }

        guard !Task.isCancelled, activeStreamGeneration == generation else {
            if activeStreamGeneration == generation {
                rollbackInFlightResponseItems()
            }
            return
        }

        cancelKVWarmup()
        cancelVisualKVWarmupNow()
        cancelPrewarmConnection()
        let executor = resolveStreamExecutor()

        let task = Task<Void, Error> {
            try await self.runStreamingRequest(
                request: request,
                usedPreviousResponseID: previousResponseID,
                requestContext: requestContext,
                turnPrefixKey: turnPrefixKey,
                allowPreviousResponseIDFallback: true,
                allowImageLimitRecovery: true,
                allowTransientRetry: true,
                generation: generation,
                executor: executor
            )
        }
        activeStreamTask = task
        if activeStreamGeneration == generation {
            isPreparingResponse = false
        }
        defer { clearActiveTaskIfMatching(generation: generation) }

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
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            if activeStreamGeneration == generation {
                rollbackInFlightResponseItems()
            }
            return
        }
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
            activePromotedSpeculativeID = nil
        }
    }

    private struct StreamRateLimit: Error {
        let message: String
    }

    private func handleRateLimit(
        message: String,
        response: ResponsesHTTPStreamResponse,
        request: URLRequest,
        requestContext: RequestDiagnosticContext,
        turnPrefixKey: KVWarmupPrefixKey,
        generation: UInt64,
        executor: ResponsesStreamExecutor,
        emittedOutput: Bool
    ) async throws {
        guard generation == activeStreamGeneration else { return }
        rateLimitedGeneration = generation
        let bodyHint = ResponsesRateLimitGate.retryAfter(nil, message: message)
        let hintedRetryAfter = [response.retryAfter, bodyHint].compactMap { $0 }.max()
        _rateLimitGate.arm(retryAfter: hintedRetryAfter)
        let retryAfter = hintedRetryAfter ?? 1
        let canRetry = !emittedOutput && retriedRateLimitGeneration != generation
            && retryAfter.isFinite && retryAfter >= 0 && retryAfter <= 10
        let delay = canRetry ? max(0.5, retryAfter) + Double.random(in: 0.05...0.35) : 0
        telemetry.logEvent("responses.rate_limited", fields: [
            "source": response.statusCode == 429 ? "http" : "sse",
            "cooldown_seconds": _rateLimitGate.remaining,
            "retry_delay_ms": Int(delay * 1000),
            "output_started": emittedOutput
        ])
        if canRetry && !Task.isCancelled {
            retriedRateLimitGeneration = generation
            let version = conversationStateVersion
            do {
                try await retrySleep(delay)
            } catch {
                if generation == activeStreamGeneration { rollbackInFlightResponseItems(rateLimited: true) }
                throw error
            }
            guard generation == activeStreamGeneration else { return }
            if !Task.isCancelled && version == conversationStateVersion {
                try await runStreamingRequest(
                    request: request,
                    usedPreviousResponseID: lastServerResponseID,
                    requestContext: requestContext,
                    turnPrefixKey: turnPrefixKey,
                    allowPreviousResponseIDFallback: false,
                    allowImageLimitRecovery: false,
                    allowTransientRetry: false,
                    generation: generation,
                    executor: executor
                )
                return
            }
        }
        rollbackInFlightResponseItems(rateLimited: true)
        guard !Task.isCancelled else { return }
        activeStreamTask = nil
        activePromotedSpeculativeID = nil
        let http = response.statusCode == 429
        telemetry.logError(message, context: http ? "ResponsesClient.http" : "ResponsesClient.sse")
        emitEvent(.error(message), responseGeneration: generation)
        if http { throw ResponsesError.httpError(statusCode: 429, message: message) }
    }

    private func runStreamingRequest(
        request: URLRequest,
        usedPreviousResponseID: String?,
        requestContext: RequestDiagnosticContext,
        turnPrefixKey: KVWarmupPrefixKey,
        allowPreviousResponseIDFallback: Bool,
        allowImageLimitRecovery: Bool,
        allowTransientRetry: Bool,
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
            if allowTransientRetry && Self.isTransientTransportError(error) {
                telemetry.logEvent("responses.transient_transport_retry", fields: [
                    "stage": "connect",
                    "error": String(error.localizedDescription.prefix(160))
                ])
                let retryExecutor = resetConnectionPoolForRetry()
                try await runStreamingRequest(
                    request: request,
                    usedPreviousResponseID: usedPreviousResponseID,
                    requestContext: requestContext,
                    turnPrefixKey: turnPrefixKey,
                    allowPreviousResponseIDFallback: allowPreviousResponseIDFallback,
                    allowImageLimitRecovery: allowImageLimitRecovery,
                    allowTransientRetry: false,
                    generation: generation,
                    executor: retryExecutor
                )
                return
            }
            inFlightResponseAppendedIndices.removeAll()
            resetServerChain()
            throw error
        }
        lastConnectionActivityAt = nowProvider()
        if streamResponse.statusCode == 429 {
            if activeStreamGeneration == generation { rateLimitedGeneration = generation }
            _rateLimitGate.arm(retryAfter: streamResponse.retryAfter)
        }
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
            if streamResponse.statusCode == 429 || ResponsesRateLimitGate.isRateLimit(detail) {
                try await handleRateLimit(
                    message: "HTTP \(streamResponse.statusCode): \(detail)", response: streamResponse,
                    request: request, requestContext: requestContext, turnPrefixKey: turnPrefixKey,
                    generation: generation, executor: executor, emittedOutput: false
                )
                return
            }
            if allowImageLimitRecovery,
               Self.isImageLimitError(statusCode: streamResponse.statusCode, detail: detail) {
                let beforeRetained = conversationWindow.retainedScreenshotCount
                let prunedNow = conversationWindow.pruneScreenshotsToRetain(
                    ResponsesConversationWindow.imageLimitRecoveryRetainCount,
                    defaultMarker: ResponsesConversationWindow.archivedScreenshotMarker
                )
                resetServerChain()
                telemetry.logEvent("responses.image_limit_recovery", fields: [
                    "status_code": streamResponse.statusCode,
                    "before_retained": beforeRetained,
                    "pruned_count": prunedNow,
                    "after_retained": conversationWindow.retainedScreenshotCount,
                    "detail": String(detail.prefix(200))
                ])
                let (recoveryRequest, _, recoveryPrefixKey, recoveryContext) = try await buildURLRequestWithChain(forceFullWindow: true)
                guard !Task.isCancelled, activeStreamGeneration == generation else {
                    if activeStreamGeneration == generation {
                        rollbackInFlightResponseItems()
                    }
                    return
                }
                try await runStreamingRequest(
                    request: recoveryRequest,
                    usedPreviousResponseID: nil,
                    requestContext: recoveryContext,
                    turnPrefixKey: recoveryPrefixKey,
                    allowPreviousResponseIDFallback: false,
                    allowImageLimitRecovery: false,
                    allowTransientRetry: allowTransientRetry,
                    generation: generation,
                    executor: executor
                )
                return
            }
            if allowPreviousResponseIDFallback,
               let prevID = usedPreviousResponseID,
               Self.isPreviousResponseIDError(
                   statusCode: streamResponse.statusCode,
                   detail: detail,
                   previousResponseID: prevID
               ) {
                resetServerChain()
                telemetry.logEvent("responses.previous_response_id_fallback", fields: [
                    "status_code": streamResponse.statusCode,
                    "previous_response_id": prevID,
                    "detail": String(detail.prefix(200))
                ])
                let (fallbackRequest, _, fallbackPrefixKey, fallbackContext) = try await buildURLRequestWithChain(forceFullWindow: true)
                guard !Task.isCancelled, activeStreamGeneration == generation else {
                    if activeStreamGeneration == generation {
                        rollbackInFlightResponseItems()
                    }
                    return
                }
                try await runStreamingRequest(
                    request: fallbackRequest,
                    usedPreviousResponseID: nil,
                    requestContext: fallbackContext,
                    turnPrefixKey: fallbackPrefixKey,
                    allowPreviousResponseIDFallback: false,
                    allowImageLimitRecovery: allowImageLimitRecovery,
                    allowTransientRetry: allowTransientRetry,
                    generation: generation,
                    executor: executor
                )
                return
            }
            if let filterMeta = buildHTTPContentFilterMetadata(
                statusCode: streamResponse.statusCode,
                requestID: streamResponse.requestID,
                errorBody: errorBody,
                requestContext: requestContext
            ) {
                rollbackInFlightResponseItems(
                    generation: generation,
                    eventName: "responses.refusal_history_rollback",
                    outcomeLabel: filterMeta.outcome.telemetryStatus
                )
                activeStreamTask = nil
                activePromotedSpeculativeID = nil
                emitEvent(.responseTerminal(filterMeta), responseGeneration: generation)
                return
            }
            inFlightResponseAppendedIndices.removeAll()
            resetServerChain()
            let err = ResponsesError.httpError(statusCode: streamResponse.statusCode, message: detail)
            telemetry.logError(err.localizedDescription, context: "ResponsesClient.http")
            emitEvent(.error(err.localizedDescription), responseGeneration: generation)
            throw err
        }

        var parser = ResponsesSSEParser()
        var turnResponseID: String?
        var turnReceivedTerminalEvent = false
        var turnSawError = false
        var emittedAnyDelta = false
        do {
            for try await chunk in streamResponse.chunks {
                if Task.isCancelled || activeStreamGeneration != generation {
                    if !turnReceivedTerminalEvent && activeStreamGeneration == generation {
                        rollbackInFlightResponseItems(generation: generation)
                    }
                    return
                }
                let events = parser.feed(chunk)
                for event in events {
                    if Task.isCancelled || activeStreamGeneration != generation {
                        if !turnReceivedTerminalEvent && activeStreamGeneration == generation {
                            rollbackInFlightResponseItems(generation: generation)
                        }
                        return
                    }
                    if event.hasAssistantOutput { emittedAnyDelta = true }
                    try handleParsedEvent(
                        event,
                        requestContext: requestContext,
                        httpStatusCode: streamResponse.statusCode,
                        requestID: streamResponse.requestID,
                        turnPrefixKey: turnPrefixKey,
                        generation: generation,
                        turnResponseID: &turnResponseID,
                        turnReceivedTerminalEvent: &turnReceivedTerminalEvent,
                        turnSawError: &turnSawError
                    )
                }
            }
            if Task.isCancelled || activeStreamGeneration != generation {
                if !turnReceivedTerminalEvent && activeStreamGeneration == generation {
                    rollbackInFlightResponseItems(generation: generation)
                }
                return
            }
            for event in parser.finish() {
                if Task.isCancelled || activeStreamGeneration != generation {
                    if !turnReceivedTerminalEvent && activeStreamGeneration == generation {
                        rollbackInFlightResponseItems(generation: generation)
                    }
                    return
                }
                if event.hasAssistantOutput { emittedAnyDelta = true }
                try handleParsedEvent(
                    event,
                    requestContext: requestContext,
                    httpStatusCode: streamResponse.statusCode,
                    requestID: streamResponse.requestID,
                    turnPrefixKey: turnPrefixKey,
                    generation: generation,
                    turnResponseID: &turnResponseID,
                    turnReceivedTerminalEvent: &turnReceivedTerminalEvent,
                    turnSawError: &turnSawError
                )
            }
            if !turnReceivedTerminalEvent && !Task.isCancelled && activeStreamGeneration == generation {
                inFlightResponseAppendedIndices.removeAll()
                resetServerChain()
                activeStreamTask = nil
                activePromotedSpeculativeID = nil
                let msg = "Responses SSE stream ended before completion"
                telemetry.logError(msg, context: "ResponsesClient.stream")
                emitEvent(.error(msg), responseGeneration: generation)
            }
            lastConnectionActivityAt = nowProvider()
        } catch let throttle as StreamRateLimit {
            guard !turnReceivedTerminalEvent else { return }
            try await handleRateLimit(
                message: throttle.message, response: streamResponse, request: request,
                requestContext: requestContext, turnPrefixKey: turnPrefixKey,
                generation: generation, executor: executor,
                emittedOutput: emittedAnyDelta
            )
        } catch is CancellationError {
            if !turnReceivedTerminalEvent && activeStreamGeneration == generation {
                rollbackInFlightResponseItems(generation: generation)
            }
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            if !turnReceivedTerminalEvent && activeStreamGeneration == generation {
                rollbackInFlightResponseItems(generation: generation)
            }
            return
        } catch {
            // Once ANY semantic terminal event arrived, a subsequent transport disconnect must NEVER
            // replay the POST, roll back already-finalized state, or emit a second terminal event.
            guard !turnReceivedTerminalEvent else { return }
            if Task.isCancelled || activeStreamGeneration != generation {
                if activeStreamGeneration == generation {
                    rollbackInFlightResponseItems(generation: generation)
                }
                return
            }
            if allowTransientRetry && !emittedAnyDelta && Self.isTransientTransportError(error) {
                telemetry.logEvent("responses.transient_transport_retry", fields: [
                    "stage": "pre_delta_stream",
                    "error": String(error.localizedDescription.prefix(160))
                ])
                let retryExecutor = resetConnectionPoolForRetry()
                try await runStreamingRequest(
                    request: request,
                    usedPreviousResponseID: usedPreviousResponseID,
                    requestContext: requestContext,
                    turnPrefixKey: turnPrefixKey,
                    allowPreviousResponseIDFallback: allowPreviousResponseIDFallback,
                    allowImageLimitRecovery: allowImageLimitRecovery,
                    allowTransientRetry: false,
                    generation: generation,
                    executor: retryExecutor
                )
                return
            }
            inFlightResponseAppendedIndices.removeAll()
            resetServerChain()
            telemetry.logError(error.localizedDescription, context: "ResponsesClient.stream")
            emitEvent(.error(error.localizedDescription), responseGeneration: generation)
            throw error
        }
    }

    private func resetConnectionPoolForRetry() -> ResponsesStreamExecutor {
        if let override = streamExecutorOverride {
            return override
        }
        streamBridge?.invalidate()
        streamBridge = nil
        lastConnectionActivityAt = nil
        let freshBridge = ensureStreamBridge()
        return { request in
            try await freshBridge.execute(request)
        }
    }

    public static func isTransientTransportError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .networkConnectionLost, .cannotConnectToHost, .timedOut:
                return true
            default:
                break
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case URLError.networkConnectionLost.rawValue,
                 URLError.cannotConnectToHost.rawValue,
                 URLError.timedOut.rawValue:
                return true
            default:
                break
            }
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ECONNRESET) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isTransientTransportError(underlying)
        }
        return false
    }

    private func handleParsedEvent(
        _ event: ResponsesParsedEvent,
        requestContext: RequestDiagnosticContext,
        httpStatusCode: Int,
        requestID: String?,
        turnPrefixKey: KVWarmupPrefixKey,
        generation: UInt64,
        turnResponseID: inout String?,
        turnReceivedTerminalEvent: inout Bool,
        turnSawError: inout Bool
    ) throws {
        guard !turnReceivedTerminalEvent else { return }
        if case .error(let message, let meta) = event,
           meta?.outcome.isFilteredOrRefused != true,
           ResponsesRateLimitGate.isRateLimit(message) {
            throw StreamRateLimit(message: message)
        }
        switch event {
        case .responseCreated(let responseID):
            if let responseID, !responseID.isEmpty {
                turnResponseID = responseID
            }
            emitEvent(.responseCreated, responseGeneration: generation)

        case .assistantTextDelta(let delta):
            emitEvent(.assistantTextDelta(delta), responseGeneration: generation)

        case .assistantTextDone(let fullText):
            if !fullText.isEmpty {
                let idx = conversationWindow.items.count
                conversationWindow.appendAssistantText(fullText)
                if conversationWindow.items.count > idx {
                    inFlightResponseAppendedIndices.append(idx)
                }
            }
            emitEvent(.assistantTextDone(fullText), responseGeneration: generation)

        case .assistantRefusalDelta, .assistantRefusalDone:
            // Refusal channel never enters DSL command parser or conversationWindow history.
            break

        case .responseCompleted(let usage, let parsedMeta):
            turnReceivedTerminalEvent = true
            finalizeResponseCompletion(
                usage: usage,
                incomplete: parsedMeta.outcome != .completed,
                parsedMetadata: parsedMeta,
                requestContext: requestContext,
                httpStatusCode: httpStatusCode,
                requestID: requestID,
                turnPrefixKey: turnPrefixKey,
                generation: generation,
                turnResponseID: turnResponseID,
                turnSawError: turnSawError
            )

        case .responseIncomplete(let usage, let parsedMeta):
            turnReceivedTerminalEvent = true
            finalizeResponseCompletion(
                usage: usage,
                incomplete: true,
                parsedMetadata: parsedMeta,
                requestContext: requestContext,
                httpStatusCode: httpStatusCode,
                requestID: requestID,
                turnPrefixKey: turnPrefixKey,
                generation: generation,
                turnResponseID: turnResponseID,
                turnSawError: turnSawError
            )

        case .error(let message, let parsedMeta):
            turnReceivedTerminalEvent = true
            if let parsedMeta, parsedMeta.outcome.isFilteredOrRefused {
                finalizeResponseCompletion(
                    usage: nil,
                    incomplete: true,
                    parsedMetadata: parsedMeta,
                    requestContext: requestContext,
                    httpStatusCode: httpStatusCode,
                    requestID: requestID,
                    turnPrefixKey: turnPrefixKey,
                    generation: generation,
                    turnResponseID: turnResponseID,
                    turnSawError: false
                )
                return
            }
            turnSawError = true
            inFlightResponseAppendedIndices.removeAll()
            resetServerChain()
            activeStreamTask = nil
            activePromotedSpeculativeID = nil
            telemetry.logError(message, context: "ResponsesClient.sse")
            emitEvent(.error(message), responseGeneration: generation)

        case .streamDone:
            break
        }
    }

    private func finalizeResponseCompletion(
        usage: ResponsesUsage?,
        incomplete: Bool,
        parsedMetadata: ResponseTerminalMetadata,
        requestContext: RequestDiagnosticContext,
        httpStatusCode: Int,
        requestID: String?,
        turnPrefixKey: KVWarmupPrefixKey,
        generation: UInt64,
        turnResponseID: String?,
        turnSawError: Bool
    ) {
        if let usage {
            usageTotals.record(usage)
            let usageSnapshot = SpeculativeUsageSnapshot(
                model: model,
                reasoningEffort: reasoningEffort.rawValue,
                inputTokens: usage.inputTokens,
                cachedTokens: usage.cachedTokens,
                outputTokens: usage.outputTokens,
                reasoningTokens: usage.reasoningTokens,
                activeImageCount: conversationWindow.retainedScreenshotCount
            )
            switch promotedUsageGate.resolveOnCompletion(generation: generation, usage: usageSnapshot) {
            case .logNormal:
                telemetry.logResponsesUsage(
                    model: usageSnapshot.model,
                    reasoningEffort: usageSnapshot.reasoningEffort,
                    inputTokens: usageSnapshot.inputTokens,
                    cachedTokens: usageSnapshot.cachedTokens,
                    outputTokens: usageSnapshot.outputTokens,
                    reasoningTokens: usageSnapshot.reasoningTokens,
                    activeImageCount: usageSnapshot.activeImageCount
                )
            case .buffered:
                break
            case .logAdopted(let turn, let round, let callID):
                telemetry.logResponsesUsage(
                    model: usageSnapshot.model,
                    reasoningEffort: usageSnapshot.reasoningEffort,
                    inputTokens: usageSnapshot.inputTokens,
                    cachedTokens: usageSnapshot.cachedTokens,
                    outputTokens: usageSnapshot.outputTokens,
                    reasoningTokens: usageSnapshot.reasoningTokens,
                    activeImageCount: usageSnapshot.activeImageCount,
                    round: round,
                    callID: callID,
                    turnOverride: turn,
                    speculative: true,
                    promoted: true
                )
            case .logAborted:
                logUnpromotedUsage(usageSnapshot)
            }
        }

        let resolvedResponseID = turnResponseID ?? parsedMetadata.responseID
        var terminalMetadata = parsedMetadata
        if terminalMetadata.responseID == nil {
            terminalMetadata.responseID = resolvedResponseID
        }
        if incomplete && terminalMetadata.outcome == .completed {
            terminalMetadata.outcome = .incompleteUnknown(reason: terminalMetadata.incompleteReason)
        }
        terminalMetadata.httpStatusCode = httpStatusCode
        terminalMetadata.requestID = requestID
        terminalMetadata.usedPreviousResponseID = requestContext.usedPreviousResponseID
        terminalMetadata.transmittedImageCount = requestContext.transmittedImageCount
        terminalMetadata.retainedImageCount = conversationWindow.retainedScreenshotCount

        if terminalMetadata.isHardSafetyOrZeroUsageStop {
            // Single atomic generation-level rollback: remove BOTH the triggering unsynced user item
            // (+ input_image) and all assistant items appended in this generation while keeping the
            // healthy prior `lastServerResponseID` KV Prompt Cache chain intact.
            pendingIncompleteRollback = nil
            rollbackInFlightResponseItems(
                generation: generation,
                eventName: "responses.refusal_history_rollback",
                outcomeLabel: terminalMetadata.outcome.telemetryStatus
            )
        } else if terminalMetadata.outcome == .completed,
                  !incomplete,
                  !turnSawError,
                  let rid = resolvedResponseID,
                  !rid.isEmpty {
            pendingIncompleteRollback = nil
            completedRealTurnInConversation = true
            recordCompletedRealTurnPrefix(turnPrefixKey)
            inFlightResponseAppendedIndices.removeAll()
            prePrunePrefix = nil
            rateLimitedGeneration = nil
            committedItemCount = conversationWindow.items.count
            lastServerResponseID = rid
            syncedItemCount = conversationWindow.items.count
            syncedPrunedScreenshotCount = conversationWindow.prunedScreenshotCount
            syncedPrunedItemCount = conversationWindow.prunedItemCount
        } else {
            pendingIncompleteRollback = UncommittedIncompleteGeneration(
                generation: generation,
                stateVersion: conversationStateVersion,
                appendedIndices: inFlightResponseAppendedIndices,
                priorSyncedItemCount: syncedItemCount,
                prePrunePrefix: prePrunePrefix
            )
            inFlightResponseAppendedIndices.removeAll()
            prePrunePrefix = nil
            rateLimitedGeneration = nil
            committedItemCount = conversationWindow.items.count
            resetServerChain()
        }

        // Release activeStreamTask before signaling terminal completion so an immediate
        // follow-up speculative turn never races with trailing `[DONE]` / EOF cleanup.
        activeStreamTask = nil
        activePromotedSpeculativeID = nil
        emitEvent(.responseTerminal(terminalMetadata), responseGeneration: generation)
    }

    public static func isImageLimitError(statusCode: Int, detail: String) -> Bool {
        guard statusCode == 400 else { return false }
        return detail.lowercased().contains("maximum number of images")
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
