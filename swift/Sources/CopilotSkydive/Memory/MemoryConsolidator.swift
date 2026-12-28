import Foundation

// MARK: - Trajectory & Trigger Models

/// Compact record of a single executed desktop command used for event-gated memory consolidation.
public struct MemoryExecutedCommand: Sendable, Equatable {
    public let tool: String
    public let rawLine: String
    public let ok: Bool
    public let error: String?

    public init(tool: String, rawLine: String, ok: Bool, error: String? = nil) {
        self.tool = tool
        self.rawLine = rawLine
        self.ok = ok
        self.error = error
    }
}

/// Compact summary of one user interaction turn buffered for potential background memory consolidation.
public struct MemoryTrajectoryRecord: Sendable, Equatable {
    public let userPrompt: String
    public let frontmostApps: [String]
    public let executedCommands: [MemoryExecutedCommand]
    public let interrupted: Bool
    public let appliedLongTermMemoryPatch: Bool
    public let timestamp: Date

    public init(
        userPrompt: String,
        frontmostApps: [String] = [],
        executedCommands: [MemoryExecutedCommand] = [],
        interrupted: Bool = false,
        appliedLongTermMemoryPatch: Bool = false,
        timestamp: Date = Date()
    ) {
        self.userPrompt = userPrompt
        self.frontmostApps = frontmostApps
        self.executedCommands = executedCommands
        self.interrupted = interrupted
        self.appliedLongTermMemoryPatch = appliedLongTermMemoryPatch
        self.timestamp = timestamp
    }
}

/// High-signal general trigger category explaining why background memory consolidation ran.
public enum MemoryConsolidationReason: String, Sendable, Equatable {
    case explicitUserCue = "explicit_user_cue"
    case fallbackRetryPattern = "fallback_retry_pattern"
    case sessionWrapUp = "session_wrap_up"
}

/// Structured JSON patch returned by the plain-text memory distiller.
public struct MemoryConsolidationPatch: Codable, Equatable, Sendable {
    public let memoryAdd: [String]
    public let memoryRemove: [String]
    public let preferencesAdd: [String]
    public let preferencesRemove: [String]

    enum CodingKeys: String, CodingKey {
        case memoryAdd = "memory_add"
        case memoryRemove = "memory_remove"
        case preferencesAdd = "preferences_add"
        case preferencesRemove = "preferences_remove"
    }

    public init(
        memoryAdd: [String] = [],
        memoryRemove: [String] = [],
        preferencesAdd: [String] = [],
        preferencesRemove: [String] = []
    ) {
        self.memoryAdd = memoryAdd
        self.memoryRemove = memoryRemove
        self.preferencesAdd = preferencesAdd
        self.preferencesRemove = preferencesRemove
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.memoryAdd = (try? container.decode([String].self, forKey: .memoryAdd)) ?? []
        self.memoryRemove = (try? container.decode([String].self, forKey: .memoryRemove)) ?? []
        self.preferencesAdd = (try? container.decode([String].self, forKey: .preferencesAdd)) ?? []
        self.preferencesRemove = (try? container.decode([String].self, forKey: .preferencesRemove)) ?? []
    }

    public var isEmpty: Bool {
        memoryAdd.isEmpty && memoryRemove.isEmpty && preferencesAdd.isEmpty && preferencesRemove.isEmpty
    }
}

/// Outcome of a single `MemoryConsolidator.consolidate(...)` invocation.
public struct MemoryConsolidationResult: Equatable, Sendable {
    public let reason: MemoryConsolidationReason
    public let addedMemory: [String]
    public let removedMemory: [String]
    public let addedPreferences: [String]
    public let removedPreferences: [String]
    public let skipped: Bool
    public let skipReason: String?

    public init(
        reason: MemoryConsolidationReason,
        addedMemory: [String] = [],
        removedMemory: [String] = [],
        addedPreferences: [String] = [],
        removedPreferences: [String] = [],
        skipped: Bool = false,
        skipReason: String? = nil
    ) {
        self.reason = reason
        self.addedMemory = addedMemory
        self.removedMemory = removedMemory
        self.addedPreferences = addedPreferences
        self.removedPreferences = removedPreferences
        self.skipped = skipped
        self.skipReason = skipReason
    }

    public var didMutate: Bool {
        !addedMemory.isEmpty || !removedMemory.isEmpty || !addedPreferences.isEmpty || !removedPreferences.isEmpty
    }

    public var noticeLines: [String] {
        var lines: [String] = []
        for item in addedMemory {
            lines.append("+ Added to memory.md: \(item)")
        }
        for item in removedMemory {
            lines.append("- Removed from memory.md: \(item)")
        }
        for item in addedPreferences {
            lines.append("+ Added to preferences.md: \(item)")
        }
        for item in removedPreferences {
            lines.append("- Removed from preferences.md: \(item)")
        }
        return lines
    }
}

// MARK: - Deterministic Event-Gated Trigger

/// Pure, deterministic trigger gate deciding whether a trajectory batch merits background memory distillation.
/// Guarantees zero triggers on routine repetitive keyboard bursts (e.g. rapid navigation/grid keys) or pure small talk.
public enum MemoryConsolidationTrigger {
    private static let chineseCueSubstrings: [String] = [
        "记住", "记一下", "记下来", "帮我记",
        "以后", "下次", "默认", "别再", "不要再",
        "每次", "习惯", "我喜欢", "我偏好", "偏好"
    ]

    private static let englishCuePhrases: [String] = [
        "from now on", "default to", "next time",
        "never again", "don't ever", "do not ever"
    ]

    private static let englishCueWords: [String] = [
        "remember", "always", "prefer"
    ]

    private static let clearOrRetargetKeyTokens: Set<String> = [
        "cmd+a", "command+a", "meta+a", "ctrl+a", "control+a",
        "backspace", "delete", "forwarddelete", "esc", "escape",
        "cmd+backspace", "cmd+delete", "ctrl+u",
        "cmd+f", "cmd+k", "cmd+l"
    ]

    private static let submitKeyTokens: Set<String> = [
        "enter", "return", "kp_enter"
    ]

    /// Substantive non-`press` UI actions representing meaningful multi-step desktop workflows.
    private static let substantiveNonPressTools: Set<String> = [
        "text", "click", "hotkey", "hold", "confirm"
    ]

    private static let recoverySubstantiveTools: Set<String> = [
        "text", "click", "hotkey", "press", "hold", "scroll"
    ]

    /// Evaluates buffered trajectory records against the 3 high-signal general triggers.
    /// Returns `nil` when no consolidation should run.
    public static func evaluate(
        records: [MemoryTrajectoryRecord],
        isSessionEnding: Bool = false
    ) -> MemoryConsolidationReason? {
        guard !records.isEmpty else { return nil }
        if matchesExplicitUserCue(records) {
            return .explicitUserCue
        }
        if matchesFallbackRetryPattern(records) {
            return .fallbackRetryPattern
        }
        if matchesSubstantiveWrapUp(records, isSessionEnding: isSessionEnding) {
            return .sessionWrapUp
        }
        return nil
    }

    /// Trigger 2: Explicit bilingual (EN/ZH) user memory / preference / correction intent cues.
    /// Skips records where the model already applied an inline `*** Begin Patch` to `memory.md` / `preferences.md`.
    public static func matchesExplicitUserCue(_ records: [MemoryTrajectoryRecord]) -> Bool {
        for record in records where !record.appliedLongTermMemoryPatch {
            let prompt = record.userPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prompt.isEmpty else { continue }
            for cue in chineseCueSubstrings where prompt.contains(cue) {
                return true
            }
            let lower = prompt.lowercased()
            for phrase in englishCuePhrases where lower.contains(phrase) {
                return true
            }
            for word in englishCueWords {
                if containsWholeWord(word, in: lower) {
                    return true
                }
            }
        }
        return false
    }

    /// Trigger 1: General app-agnostic fallback / retry correction pattern evaluated strictly
    /// per individual turn (never flattening unrelated turns together):
    /// (a) within a single turn, `text A` -> explicit clear/retarget press (`cmd+a`/`backspace`/`delete`/`esc`/`cmd+f`/`cmd+k`/`cmd+l`)
    ///     -> different `text B` -> successful interaction (ordinary successful `hotkey` is never treated as a retry);
    /// (b) within a single turn, a failed command (`ok == false`) followed later by a successful substantive recovery action.
    public static func matchesFallbackRetryPattern(_ records: [MemoryTrajectoryRecord]) -> Bool {
        for record in records {
            if matchesFallbackRetryPattern(in: record.executedCommands) {
                return true
            }
        }
        return false
    }

    private static func matchesFallbackRetryPattern(in commands: [MemoryExecutedCommand]) -> Bool {
        guard commands.count >= 2 else { return false }

        // (a) Within-turn text replacement / query fallback followed by successful interaction
        var lastTextPayload: String?
        var sawClearOrRetarget = false
        var sawReplacedText = false

        for cmd in commands {
            let tool = cmd.tool.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if sawReplacedText && cmd.ok {
                if tool == "click" || tool == "text"
                    || (tool == "press" && isSubmitPress(cmd.rawLine)) {
                    return true
                }
            }

            if tool == "text" {
                let payload = extractTextPayload(cmd.rawLine)
                guard !payload.isEmpty else { continue }
                if let prev = lastTextPayload {
                    if sawClearOrRetarget && payload != prev {
                        sawReplacedText = true
                        lastTextPayload = payload
                        sawClearOrRetarget = false
                    } else if payload != prev {
                        lastTextPayload = payload
                        sawClearOrRetarget = false
                    }
                } else {
                    lastTextPayload = payload
                    sawClearOrRetarget = false
                }
            } else if tool == "hotkey" {
                // Routine successful app/system hotkeys (e.g. `hotkey spotlight`) switch context
                // rather than retrying/clearing an input field.
                if cmd.ok {
                    lastTextPayload = nil
                    sawClearOrRetarget = false
                    sawReplacedText = false
                }
            } else if !sawReplacedText {
                if cmd.ok && (tool == "click" || (tool == "press" && isSubmitPress(cmd.rawLine))) {
                    // Normal successful submit or click completes the prior input rather than retrying it,
                    // so two unrelated text edits in the same turn never false-trigger fallbackRetryPattern.
                    lastTextPayload = nil
                    sawClearOrRetarget = false
                } else if lastTextPayload != nil && tool == "press" && isClearOrRetargetPress(cmd.rawLine) {
                    sawClearOrRetarget = true
                }
            }
        }

        // (b) Within-turn error diagnostic followed by substantive recovery
        var sawFailure = false
        for cmd in commands {
            let tool = cmd.tool.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !cmd.ok {
                sawFailure = true
            } else if sawFailure && recoverySubstantiveTools.contains(tool) {
                return true
            }
        }

        return false
    }

    /// Trigger 3: Session-ending substantive multi-step workflow wrap-up (excluding rapid keyboard bursts,
    /// single-step no-ops, and empty / small-talk turns).
    public static func matchesSubstantiveWrapUp(
        _ records: [MemoryTrajectoryRecord],
        isSessionEnding: Bool
    ) -> Bool {
        guard isSessionEnding else { return false }
        let hasPrompt = records.contains { !$0.userPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard hasPrompt else { return false }
        let hasCompletedRecord = records.contains { !$0.interrupted }
        guard hasCompletedRecord else { return false }

        let commands = records.flatMap(\.executedCommands)
        guard !commands.isEmpty else { return false }

        let pressCount = commands.filter { $0.tool.lowercased() == "press" }.count
        let textCount = commands.filter { $0.tool.lowercased() == "text" && $0.ok }.count
        if pressCount >= 6 && textCount == 0 && Double(pressCount) / Double(commands.count) >= 0.75 {
            return false
        }

        var distinctSubstantiveSignatures = Set<String>()
        for cmd in commands where cmd.ok {
            let tool = cmd.tool.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard substantiveNonPressTools.contains(tool) else { continue }
            let normalizedLine = cmd.rawLine
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            distinctSubstantiveSignatures.insert("\(tool):\(normalizedLine)")
        }
        return distinctSubstantiveSignatures.count >= 2
    }

    private static func containsWholeWord(_ word: String, in lowerText: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: "\\b\(NSRegularExpression.escapedPattern(for: word))\\b") else {
            return lowerText.contains(word)
        }
        let range = NSRange(lowerText.startIndex..., in: lowerText)
        return regex.firstMatch(in: lowerText, options: [], range: range) != nil
    }

    private static func extractTextPayload(_ rawLine: String) -> String {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("text ") {
            return String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        return trimmed.lowercased()
    }

    private static func extractPressKeyToken(_ rawLine: String) -> String {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("press ") {
            return String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    private static func isClearOrRetargetPress(_ rawLine: String) -> Bool {
        let token = extractPressKeyToken(rawLine)
        return clearOrRetargetKeyTokens.contains(token)
    }

    private static func isSubmitPress(_ rawLine: String) -> Bool {
        let token = extractPressKeyToken(rawLine)
        return submitKeyTokens.contains(token)
    }
}

// MARK: - Async Plain-Text Memory Consolidator

public typealias MemoryConsolidatorHTTPExecutor = @Sendable (URLRequest) async throws -> (Data, Int)

/// Low-priority, off-hot-path plain-text memory distiller backed by `/openai/v1/responses`
/// (`store: false`, `reasoning.effort = none`, `max_output_tokens = 300`, ZERO screenshots).
public actor MemoryConsolidator {
    public static let defaultCooldownSeconds: TimeInterval = 30.0
    public static let defaultMaxOutputTokens = 300

    public static let distillerSystemPrompt = """
    You are a concise cross-session memory distiller for a desktop assistant.
    Inspect the existing long-term memory files (`memory.md`, `preferences.md`) and the recent user prompts + compact tool trajectory.
    Extract ONLY durable, reusable knowledge worth remembering across future sessions, and return STRICT JSON ONLY (no markdown fences, no commentary):
    {"memory_add": ["..."], "memory_remove": ["..."], "preferences_add": ["..."], "preferences_remove": ["..."]}

    What TO capture (only when clearly evidenced by the trajectory or explicit user instruction):
    1. Entity, contact, or project aliases & working search queries (for non-Latin/Chinese names, include both the native form and the romanized/search form when observed).
    2. Durable user preferences, default tools, reply language/format habits, and recurring workflows (`preferences.md`).
    3. Reusable UI or shortcut workarounds learned from retries or errors (`memory.md`).
    4. Recurring project/workspace facts (`memory.md`).

    Strict Privacy & Hygiene Blacklist — NEVER save:
    - One-off message bodies, chat text, or greetings (e.g. "hello", "good afternoon", "下午好", "晚上好", "thanks", "ok").
    - Secrets, passwords, API keys, tokens, credentials, OTP/verification codes, or personal ID/account numbers.
    - Temporary pixel coordinates (e.g. `(640,360)`, `x=400,y=200`), transient window positions, or game scores/counters.
    - Anything already present in existing `memory.md` or `preferences.md` (no duplicates).

    Use `memory_remove` or `preferences_remove` ONLY when a newer fact or explicit user instruction contradicts or asks to forget an existing bullet.
    If nothing durable was learned, return:
    {"memory_add": [], "memory_remove": [], "preferences_add": [], "preferences_remove": []}
    """

    private let store: VFSMemoryStore
    private let config: EnvConfig
    private let auth: AuthProvider
    private let telemetry: TelemetryLogger
    private let explicitEndpointURL: URL?
    private let model: String
    public nonisolated let isEnabled: Bool
    private let cooldownSeconds: TimeInterval
    private let maxEntriesPerFile: Int
    private let headersProviderOverride: (@Sendable () async throws -> [String: String])?
    private let httpExecutor: MemoryConsolidatorHTTPExecutor
    internal nonisolated let rateLimitGate: ResponsesRateLimitGate
    private let nowProvider: @Sendable () -> CFAbsoluteTime

    private var isConsolidating = false
    private var lastConsolidationAt: CFAbsoluteTime?

    public init(
        store: VFSMemoryStore,
        config: EnvConfig = .shared,
        auth: AuthProvider? = nil,
        telemetry: TelemetryLogger = .shared,
        endpointURL: URL? = nil,
        model: String? = nil,
        enabled: Bool = true,
        cooldownSeconds: TimeInterval = MemoryConsolidator.defaultCooldownSeconds,
        maxEntriesPerFile: Int = VFSMemoryStore.defaultMaxEntriesPerFile,
        headersProviderOverride: (@Sendable () async throws -> [String: String])? = nil,
        httpExecutor: MemoryConsolidatorHTTPExecutor? = nil,
        rateLimitGate: ResponsesRateLimitGate? = nil,
        nowProvider: @escaping @Sendable () -> CFAbsoluteTime = { CFAbsoluteTimeGetCurrent() }
    ) {
        self.store = store
        self.config = config
        self.auth = auth ?? AuthProvider(config: config)
        self.telemetry = telemetry
        self.explicitEndpointURL = endpointURL
        let trimmedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = (trimmedModel?.isEmpty == false) ? trimmedModel! : config.responsesModel
        self.isEnabled = enabled
        self.cooldownSeconds = max(0, cooldownSeconds)
        self.maxEntriesPerFile = max(1, maxEntriesPerFile)
        self.headersProviderOverride = headersProviderOverride
        let resolvedGate = ResponsesRateLimitGate.resolveDefault(rateLimitGate)
        self.rateLimitGate = resolvedGate
        self.httpExecutor = httpExecutor ?? { request in
            try await Self.executeHTTP(request, gate: resolvedGate)
        }
        self.nowProvider = nowProvider
    }

    private static func executeHTTP(_ request: URLRequest, gate: ResponsesRateLimitGate) async throws -> (Data, Int) {
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 20
        sessionConfig.timeoutIntervalForResource = 30
        let session = URLSession(configuration: sessionConfig)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 429 {
            let hint = ResponsesRateLimitGate.retryAfter(response as? HTTPURLResponse, message: String(data: data, encoding: .utf8))
            gate.arm(retryAfter: hint)
        }
        return (data, status)
    }

    /// Runs plain-text memory distillation off the hot path and persists sanitized, deduplicated updates to `VFSMemoryStore`.
    public func consolidate(
        records: [MemoryTrajectoryRecord],
        reason: MemoryConsolidationReason
    ) async -> MemoryConsolidationResult {
        guard isEnabled else {
            return logAndReturn(MemoryConsolidationResult(reason: reason, skipped: true, skipReason: "disabled"))
        }
        guard !records.isEmpty else {
            return logAndReturn(MemoryConsolidationResult(reason: reason, skipped: true, skipReason: "empty_records"))
        }
        guard !rateLimitGate.isCoolingDown else {
            return logAndReturn(MemoryConsolidationResult(reason: reason, skipped: true, skipReason: "rate_limit_cooldown"))
        }
        guard !isConsolidating else {
            return logAndReturn(MemoryConsolidationResult(reason: reason, skipped: true, skipReason: "in_flight"))
        }

        let now = nowProvider()
        if reason != .explicitUserCue,
           cooldownSeconds > 0,
           let last = lastConsolidationAt,
           (now - last) < cooldownSeconds {
            return logAndReturn(MemoryConsolidationResult(reason: reason, skipped: true, skipReason: "cooldown"))
        }

        isConsolidating = true
        defer { isConsolidating = false }

        let snapshot = await store.snapshotForConsolidation()

        do {
            let request = try await buildPlainTextRequest(
                existingMemory: snapshot.memory,
                existingPreferences: snapshot.preferences,
                records: records,
                reason: reason
            )
            guard !rateLimitGate.isCoolingDown else {
                return logAndReturn(MemoryConsolidationResult(reason: reason, skipped: true, skipReason: "rate_limit_cooldown"))
            }
            let (data, statusCode) = try await httpExecutor(request)
            if statusCode == 429 {
                rateLimitGate.arm(retryAfter: ResponsesRateLimitGate.retryAfter(nil, message: String(data: data, encoding: .utf8)))
            }
            guard (200..<300).contains(statusCode) else {
                telemetry.logError("HTTP \(statusCode)", context: "MemoryConsolidator")
                return logAndReturn(MemoryConsolidationResult(reason: reason, skipped: true, skipReason: "http_\(statusCode)"))
            }

            let patch = try Self.parsePatchFromResponseData(data)
            lastConsolidationAt = nowProvider()

            guard !patch.isEmpty else {
                return logAndReturn(MemoryConsolidationResult(reason: reason, skipped: true, skipReason: "empty_patch"))
            }

            let sanitizedMemoryAdd = patch.memoryAdd.compactMap(Self.sanitizeCandidate)
            let sanitizedPreferencesAdd = patch.preferencesAdd.compactMap(Self.sanitizeCandidate)

            let applied = try await store.applyConsolidationIfGenerationMatches(
                expectedGeneration: snapshot.generation,
                memoryRemove: patch.memoryRemove,
                memoryAdd: sanitizedMemoryAdd,
                preferencesRemove: patch.preferencesRemove,
                preferencesAdd: sanitizedPreferencesAdd,
                maxEntriesPerFile: maxEntriesPerFile
            )
            guard applied.applied else {
                return logAndReturn(MemoryConsolidationResult(reason: reason, skipped: true, skipReason: "stale_generation"))
            }

            let mutated = !applied.addedMemory.isEmpty
                || !applied.removedMemory.isEmpty
                || !applied.addedPreferences.isEmpty
                || !applied.removedPreferences.isEmpty
            let result = MemoryConsolidationResult(
                reason: reason,
                addedMemory: applied.addedMemory,
                removedMemory: applied.removedMemory,
                addedPreferences: applied.addedPreferences,
                removedPreferences: applied.removedPreferences,
                skipped: !mutated,
                skipReason: mutated ? nil : "filtered_or_duplicate"
            )
            return logAndReturn(result)
        } catch {
            telemetry.logError(error.localizedDescription, context: "MemoryConsolidator")
            return logAndReturn(MemoryConsolidationResult(reason: reason, skipped: true, skipReason: "error"))
        }
    }

    // MARK: - Request & Response Encoding (Plain Text Only, Zero Screenshots)

    public func buildPlainTextRequest(
        existingMemory: String,
        existingPreferences: String,
        records: [MemoryTrajectoryRecord],
        reason: MemoryConsolidationReason
    ) async throws -> URLRequest {
        let endpoint = try ResponsesClient.resolveEndpointURL(config: config, explicitURL: explicitEndpointURL)
        let headers = try await resolveAuthHeaders()

        let userText = Self.formatDistillationInput(
            existingMemory: existingMemory,
            existingPreferences: existingPreferences,
            records: records,
            reason: reason
        )

        let payload: [String: Any] = [
            "model": model,
            "instructions": Self.distillerSystemPrompt,
            "input": [
                [
                    "type": "message",
                    "role": "user",
                    "content": [
                        [
                            "type": "input_text",
                            "text": userText
                        ]
                    ]
                ]
            ],
            "stream": false,
            "store": false,
            "reasoning": [
                "effort": "none"
            ],
            "max_output_tokens": Self.defaultMaxOutputTokens
        ]

        let body = try JSONSerialization.data(withJSONObject: payload, options: [])
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        for (k, v) in headers {
            request.setValue(v, forHTTPHeaderField: k)
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body
        return request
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

    public nonisolated static func formatDistillationInput(
        existingMemory: String,
        existingPreferences: String,
        records: [MemoryTrajectoryRecord],
        reason: MemoryConsolidationReason
    ) -> String {
        let memBody = existingMemory.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefBody = existingPreferences.trimmingCharacters(in: .whitespacesAndNewlines)

        var lines: [String] = [
            "Trigger reason: \(reason.rawValue)",
            "",
            "## Existing memory.md",
            memBody.isEmpty ? "(empty)" : String(memBody.prefix(1600)),
            "",
            "## Existing preferences.md",
            prefBody.isEmpty ? "(empty)" : String(prefBody.prefix(1200)),
            "",
            "## Recent interaction trajectory"
        ]

        for (idx, record) in records.suffix(6).enumerated() {
            lines.append("### Turn \(idx + 1)")
            let prompt = String(record.userPrompt.trimmingCharacters(in: .whitespacesAndNewlines).prefix(320))
            lines.append("User prompt: \(prompt)")
            if !record.frontmostApps.isEmpty {
                let uniqueApps = Array(NSOrderedSet(array: record.frontmostApps)).compactMap { $0 as? String }
                lines.append("Apps: \(uniqueApps.joined(separator: " -> "))")
            }
            if record.interrupted {
                lines.append("Interrupted: true")
            }
            if !record.executedCommands.isEmpty {
                lines.append("Commands:")
                for cmd in record.executedCommands.prefix(40) {
                    let status = cmd.ok ? "ok" : "err"
                    let clipped = String(cmd.rawLine.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
                    if let err = cmd.error, !err.isEmpty {
                        lines.append("- [\(status)] \(clipped) (\(String(err.prefix(80))))")
                    } else {
                        lines.append("- [\(status)] \(clipped)")
                    }
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    public nonisolated static func parsePatchFromResponseData(_ data: Data) throws -> MemoryConsolidationPatch {
        guard let root = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            throw NSError(domain: "CopilotSkydive.MemoryConsolidator", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Invalid JSON envelope from memory consolidator response."
            ])
        }

        // Support direct JSON patch (for simplified tests) OR standard OpenAI/Azure Responses envelope.
        if root["memory_add"] != nil || root["preferences_add"] != nil || root["memory_remove"] != nil || root["preferences_remove"] != nil {
            return try JSONDecoder().decode(MemoryConsolidationPatch.self, from: data)
        }

        let outputText = extractOutputText(from: root) ?? ""
        let jsonString = extractJSONObjectString(from: outputText)
        guard let jsonData = jsonString.data(using: .utf8) else {
            throw NSError(domain: "CopilotSkydive.MemoryConsolidator", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Missing JSON object in memory consolidator output."
            ])
        }
        return try JSONDecoder().decode(MemoryConsolidationPatch.self, from: jsonData)
    }

    private nonisolated static func extractOutputText(from root: [String: Any]) -> String? {
        if let direct = root["output_text"] as? String, !direct.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return direct
        }
        guard let output = root["output"] as? [[String: Any]] else { return nil }
        var chunks: [String] = []
        for item in output {
            guard let content = item["content"] as? [[String: Any]] else { continue }
            for part in content {
                if let text = part["text"] as? String, !text.isEmpty {
                    chunks.append(text)
                }
            }
        }
        return chunks.isEmpty ? nil : chunks.joined(separator: "\n")
    }

    private nonisolated static func extractJSONObjectString(from text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = trimmed.firstIndex(of: "{"),
              let end = trimmed.lastIndex(of: "}"),
              end >= start else {
            return trimmed
        }
        return String(trimmed[start...end])
    }

    // MARK: - Defense-in-Depth Privacy & Hygiene Blacklist

    private nonisolated static let trivialOneOffMessages: Set<String> = [
        "下午好", "晚上好", "早上好", "早安", "晚安", "你好", "您好", "谢谢", "好的", "收到", "嗯", "好的谢谢",
        "ok", "okay", "hi", "hello", "hey", "thanks", "thank you",
        "good morning", "good afternoon", "good evening", "good night", "bye"
    ]

    private nonisolated static let secretQueryParamNames: Set<String> = [
        "token", "access_token", "refresh_token", "id_token", "auth_token", "auth",
        "key", "apikey", "api_key", "api-key", "secret", "sig", "signature",
        "password", "passwd", "pwd", "passcode", "session", "sas", "code"
    ]

    private nonisolated static let compiledBlacklistRegexes: [NSRegularExpression] = {
        let patterns: [String] = [
            // Anchored provider secrets & credentials (avoids false positives on words like task-based, disk-space, Slovakia)
            "(?<![A-Za-z0-9])sk-(?:proj-|live-|test-)?[A-Za-z0-9_-]{16,}",
            "(?<![A-Za-z0-9])(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}",
            "(?<![A-Za-z0-9])github_pat_[A-Za-z0-9_]{20,}",
            "(?<![A-Za-z0-9])AKIA[0-9A-Z]{16}(?![A-Za-z0-9])",
            "(?<![A-Za-z0-9])AIza[0-9A-Za-z_-]{20,}",
            "(?<![A-Za-z0-9])xox[baprs]-[A-Za-z0-9-]{10,}",
            "(?i)(?<![A-Za-z0-9])bearer\\s+[A-Za-z0-9._~+/=-]{12,}",
            "(?i)-----begin\\s+[a-z0-9 ]+-----",
            // 3-segment JWT tokens
            "(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{6,}\\.[A-Za-z0-9_-]{6,}\\.[A-Za-z0-9_-]{6,}",
            // Key-value & natural-language secrets, passwords, tokens, OTP codes (EN & ZH)
            "(?i)\\b(password|passwd|pwd|passcode|pin\\s*code|secret|api[_-]?key|access[_-]?token|refresh[_-]?token|auth[_-]?token|private[_-]?key|otp|verification\\s*code)\\b\\s*(?:[:=]|is\\b|are\\b)\\s*\\S+",
            "(密码|验证码|口令|密钥)\\s*(?:[:：=]|是|为|是：|为：)?\\s*[A-Za-z0-9_\\-!@#$%^&*]{4,}",
            "(?i)\\b(otp|verification\\s*code|passcode)\\b.*\\b\\d{4,8}\\b",
            // Temporary screen pixel coordinates & geometry
            "(?i)\\b(move|click|drag|scroll)\\s+(?:to\\s+|at\\s+)?\\d{1,4}\\s*,\\s*\\d{1,4}\\b",
            "(?i)\\bat\\s+\\d{2,4}\\s*,\\s*\\d{2,4}\\b",
            "(?i)\\b[xy]\\s*[:=]\\s*\\d{1,4}\\b.*\\b[xy]\\s*[:=]\\s*\\d{1,4}\\b",
            "\\(\\s*\\d{2,4}\\s*,\\s*\\d{2,4}\\s*\\)",
            "(?i)\\b\\d{2,4}\\s*x\\s*\\d{2,4}\\s*px\\b",
            "(像素|坐标)[^\\n]{0,16}\\d{2,4}",
            // Transient scores / counters
            "(?i)\\b(high\\s*score|best\\s*score|current\\s*score|score\\s*[:=]\\s*\\d+)\\b",
            "(最高分|当前得分|得分)\\s*[:：]?\\s*\\d+"
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    /// Deterministic local privacy & hygiene filter rejecting secrets, JWTs, OTPs, pixel coordinates,
    /// transient scores, and one-off greeting/message bodies before disk persistence.
    public nonisolated static func sanitizeCandidate(_ raw: String) -> String? {
        let cleaned = VFSMemoryStore.normalizeBulletEntry(raw)
        guard cleaned.count >= 3, cleaned.count <= 240 else { return nil }

        let lower = cleaned.lowercased()
        let strippedPunctuation = lower.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
        if trivialOneOffMessages.contains(strippedPunctuation) {
            return nil
        }

        let range = NSRange(cleaned.startIndex..., in: cleaned)
        for regex in compiledBlacklistRegexes {
            if regex.firstMatch(in: cleaned, options: [], range: range) != nil {
                return nil
            }
        }

        if containsSuspiciousTokenOrSecretQueryParam(in: cleaned) {
            return nil
        }

        return cleaned
    }

    private nonisolated static func containsSuspiciousTokenOrSecretQueryParam(in text: String) -> Bool {
        let trimSet = CharacterSet(charactersIn: "\"'`,.;:()[]{}<>")
        for rawToken in text.split(whereSeparator: { $0.isWhitespace }) {
            let token = String(rawToken).trimmingCharacters(in: trimSet)
            guard !token.isEmpty else { continue }
            let lowerToken = token.lowercased()

            if lowerToken.hasPrefix("http://") || lowerToken.hasPrefix("https://") {
                if let components = URLComponents(string: token) {
                    if let queryItems = components.queryItems {
                        for item in queryItems {
                            let name = item.name.lowercased()
                            let value = item.value ?? ""
                            if secretQueryParamNames.contains(name) && value.count >= 8 {
                                return true
                            }
                            if isHighEntropyTokenBlob(value) {
                                return true
                            }
                        }
                    }
                    if let fragment = components.fragment, !fragment.isEmpty {
                        for pair in fragment.split(separator: "&") {
                            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
                            if parts.count == 2 {
                                if secretQueryParamNames.contains(parts[0].lowercased()) && parts[1].count >= 8 {
                                    return true
                                }
                                if isHighEntropyTokenBlob(parts[1]) {
                                    return true
                                }
                            } else if isHighEntropyTokenBlob(String(pair)) {
                                return true
                            }
                        }
                    }
                    for segment in components.path.split(separator: "/") {
                        if isHighEntropyTokenBlob(String(segment)) {
                            return true
                        }
                    }
                }
                continue
            }

            if token.contains("/") {
                for segment in token.split(separator: "/") {
                    let cleanSeg = String(segment).trimmingCharacters(in: trimSet)
                    if isHighEntropyTokenBlob(cleanSeg) {
                        return true
                    }
                }
                continue
            }

            for piece in token.split(separator: "=") {
                let cleanPiece = String(piece).trimmingCharacters(in: trimSet)
                if isHighEntropyTokenBlob(cleanPiece) {
                    return true
                }
            }
        }
        return false
    }

    private nonisolated static func isHighEntropyTokenBlob(_ value: String) -> Bool {
        guard value.count >= 32,
              value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }),
              value.contains(where: \.isLetter),
              value.contains(where: \.isNumber) else {
            return false
        }
        if value.contains("-") {
            let maxRun = value.split(separator: "-").map(\.count).max() ?? 0
            let digitCount = value.filter(\.isNumber).count
            return maxRun >= 20 || digitCount >= 6
        }
        return true
    }

    private func logAndReturn(_ result: MemoryConsolidationResult) -> MemoryConsolidationResult {
        var fields: [String: Any] = [
            "added_memory": result.addedMemory.count,
            "removed_memory": result.removedMemory.count,
            "added_preferences": result.addedPreferences.count,
            "removed_preferences": result.removedPreferences.count,
            "trigger_reason": result.reason.rawValue,
            "skipped": result.skipped
        ]
        if let skipReason = result.skipReason {
            fields["skip_reason"] = skipReason
        }
        telemetry.logEvent("memory.consolidated", fields: fields)
        return result
    }
}
