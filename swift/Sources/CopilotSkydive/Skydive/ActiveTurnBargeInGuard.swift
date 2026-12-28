import Foundation

/// Pure, app-agnostic bilingual (EN/ZH) guard evaluated **only while `hasActiveTurn == true`**
/// to prevent far-field office chatter and brief conversational filler fragments from accidentally
/// interrupting an in-flight turn, while preserving crisp intentional barge-in and directional commands.
public struct ActiveTurnBargeInGuard: Sendable, Equatable {
    public enum Decision: Sendable, Equatable {
        case allow(reason: String)
        case ignore(reason: String)

        public var shouldAllow: Bool {
            if case .allow = self { return true }
            return false
        }
    }

    public let minUtterancePeakRMS: Double
    public let activeTurnMinPeakRMS: Double

    public init(
        minUtterancePeakRMS: Double = EnvConfig.defaultVADMinUtterancePeakRMS,
        activeTurnMinPeakRMS: Double = EnvConfig.defaultVADActiveTurnMinPeakRMS
    ) {
        self.minUtterancePeakRMS = minUtterancePeakRMS.isFinite ? max(0.0, minUtterancePeakRMS) : 0.0
        self.activeTurnMinPeakRMS = activeTurnMinPeakRMS.isFinite ? max(0.0, activeTurnMinPeakRMS) : 0.0
    }

    /// Evaluates whether a final voice transcript should interrupt an already-active turn.
    /// Callers must invoke this **only** when `hasActiveTurn == true`; idle sessions accept every non-empty transcript.
    public func evaluate(
        transcript: String,
        utteranceMetrics: SpeechUtteranceMetrics? = nil,
        activeTurnMinPeakRMS overrideActiveTurnMinPeakRMS: Double? = nil,
        minUtterancePeakRMS overrideMinUtterancePeakRMS: Double? = nil
    ) -> Decision {
        ActiveTurnBargeInGuard(
            minUtterancePeakRMS: overrideMinUtterancePeakRMS ?? self.minUtterancePeakRMS,
            activeTurnMinPeakRMS: overrideActiveTurnMinPeakRMS ?? self.activeTurnMinPeakRMS
        ).evaluate(segments: Self.normalizedSegments(from: transcript), peakRMS: utteranceMetrics?.peakRMS)
    }

    /// Server-side VAD can omit acoustic metrics.
    func allowsBasePeak(_ peakRMS: Double?) -> Bool {
        guard let peakRMS else { return true }
        return peakRMS.isFinite && peakRMS >= minUtterancePeakRMS
    }

    /// Share one normalization pass with the active-turn router and retain rejection reasons.
    func evaluate(segments: [String], peakRMS: Double?, isBrake: Bool = false) -> Decision {
        guard !segments.isEmpty else {
            return .ignore(reason: "empty_after_normalization")
        }

        // Even explicit control / directional commands must stay above the base near-field floor
        // when acoustic metrics are available so far-field ghost fragments cannot interrupt.
        if !allowsBasePeak(peakRMS) {
            return .ignore(reason: "far_field_ghost")
        }

        let compact = segments.joined()
        let spaceJoined = segments.joined(separator: " ")
        if isBrake || Self.isExplicitControlCommand(compact: compact, spaceJoined: spaceJoined, segments: segments) {
            return .allow(reason: "explicit_control_command")
        }
        if Self.isDirectionalCommand(compact: compact) {
            return .allow(reason: "directional_command")
        }

        // Non-command utterances during an active turn must satisfy the stricter active-turn near-field RMS floor.
        if let peakRMS, activeTurnMinPeakRMS > 0.0, peakRMS < activeTurnMinPeakRMS {
            return .ignore(reason: "low_energy_during_active_turn")
        }

        // Reject brief conversational filler / backchannel fragments during an active turn.
        if Self.isFillerOnly(compact: compact, segments: segments) {
            return .ignore(reason: "filler_fragment")
        }

        return .allow(reason: "substantive_near_field")
    }

    public static func evaluate(
        transcript: String,
        utteranceMetrics: SpeechUtteranceMetrics? = nil,
        activeTurnMinPeakRMS: Double = EnvConfig.defaultVADActiveTurnMinPeakRMS,
        minUtterancePeakRMS: Double = EnvConfig.defaultVADMinUtterancePeakRMS
    ) -> Decision {
        ActiveTurnBargeInGuard(
            minUtterancePeakRMS: minUtterancePeakRMS,
            activeTurnMinPeakRMS: activeTurnMinPeakRMS
        ).evaluate(
            transcript: transcript,
            utteranceMetrics: utteranceMetrics
        )
    }

    // MARK: - Classification Helpers

    private static let exactControlCommands: Set<String> = [
        // Chinese control / barge-in commands
        "停", "停停", "停停停", "停下", "停一下", "停住", "停止", "别动", "不要动",
        "别发", "别发了", "别点", "别点了", "不要", "不要了", "不要发", "不要发了", "不要点", "不要点了",
        "取消", "算了", "算了吧", "不用了",
        "等一下", "等等", "等会", "等会儿", "暂停", "换", "换个", "换一个",
        "快点", "慢点", "更快", "更慢",
        "重来", "撤回", "撤销",
        // English control / barge-in commands
        "stop", "cancel", "wait", "pause", "abort", "faster", "slower",
        "dont", "holdon", "nevermind", "undo"
    ]

    private static let exactCancelCommands: Set<String> = [
        // Chinese explicit stop / cancel / abort utterances (excludes speed/direction commands)
        "停", "停停", "停停停", "停下", "停一下", "停住", "停止", "别动", "不要动",
        "别发", "别发了", "别点", "别点了", "不要", "不要了", "不要发", "不要发了",
        "不要点", "不要点了", "不要做", "不要执行", "取消", "取消吧", "算了", "算了吧",
        "暂停", "撤回", "撤销", "不用", "不用了", "别删", "不要删", "别提交", "不要提交", "别按", "不要按",
        // English explicit stop / cancel / abort utterances
        "stop", "cancel", "abort", "nevermind", "dont", "donot", "pause", "undo", "forgetit"
    ]

    private static let shortCancelPrefixesZH: [String] = [
        "停止", "停下", "停一", "停停", "停住", "停别", "停不要",
        "别动", "不要动", "别发", "别点", "不要发", "不要点", "不要继续",
        "别删", "不要删", "别提交", "不要提交", "别按", "不要按", "别发送", "不要发送",
        "取消", "算了", "暂停", "不用了"
    ]

    private static let shortCancelFirstWordsEN: Set<String> = [
        "stop", "cancel", "abort", "pause"
    ]

    private static let cancelNegatedActionVerbsEN: Set<String> = [
        "send", "click", "do", "run", "type", "press", "submit", "post",
        "delete", "touch", "move", "open", "execute", "continue"
    ]

    /// Local cancellation consumes the utterance. Unlike the fragment-discard rule below,
    /// it must leave compound stop+redirect requests (e.g. "别发，改给玉林", "不对，打开 Chrome",
    /// "cancel my meeting", "停止播放音乐") for the model.
    static func isStandaloneBrake(_ segments: [String]) -> Bool {
        guard !segments.isEmpty else { return false }
        return matchesAfterStrippingInterjections(segments: segments) { compact, _, words in
            if exactCancelCommands.contains(compact) { return true }
            switch compact {
            case "不对", "错了", "不是", "别", "等一下", "等等", "等会", "等会儿", "不要继续",
                 "别发送", "不要发送", "别发送了", "不要发送了", "别发出去", "不要发出去", "别点那个", "不要点那个",
                 "别删了", "不要删了", "别提交了", "不要提交了",
                 "停别发", "停别发了", "停不要发", "停不要发了", "停一下吧",
                 "no", "nope", "wrong", "wait", "holdon", "stopnow", "stopit", "stopplease", "cancelthat":
                return true
            default:
                break
            }
            let verbIndex: Int
            if words.first == "dont" {
                verbIndex = 1
            } else if words.starts(with: ["do", "not"]) {
                verbIndex = 2
            } else {
                return false
            }
            guard words.indices.contains(verbIndex), cancelNegatedActionVerbsEN.contains(words[verbIndex]) else {
                return false
            }
            return words.count == verbIndex + 1
                || (words.count == verbIndex + 2 && ["it", "that", "this", "yet", "please"].contains(words[verbIndex + 1]))
        }
    }

    /// Returns `true` when `transcript` is an explicit stop/cancel/abort utterance so any pending
    /// un-acted voice fragments are discarded rather than executed after the user cancelled.
    /// Does NOT match pacing/speed (`"慢一点"`, `"快点"`, `"faster"`, `"slower"`, `"不要太快"`,
    /// `"don't go so fast"`) or directional commands (`"上"`, `"下"`, `"up"`, `"down"`).
    public static func isExplicitCancelOrStopUtterance(_ transcript: String) -> Bool {
        let segments = normalizedSegments(from: transcript)
        guard !segments.isEmpty else { return false }
        return matchesAfterStrippingInterjections(segments: segments) { compact, spaceJoined, curSegments in
            matchesCancelCore(compact: compact, spaceJoined: spaceJoined, segments: curSegments)
        }
    }

    private static func matchesCancelCore(
        compact: String,
        spaceJoined: String,
        segments: [String]
    ) -> Bool {
        if exactCancelCommands.contains(compact) || exactCancelCommands.contains(spaceJoined) {
            return true
        }
        if compact.count <= 10 {
            if segments.first == "停" && compact.count <= 8 {
                return true
            }
            for prefix in shortCancelPrefixesZH where compact.hasPrefix(prefix) {
                return true
            }
        }
        if segments.count <= 4, let first = segments.first {
            if shortCancelFirstWordsEN.contains(first) {
                return true
            }
            if first == "dont", segments.count >= 2, cancelNegatedActionVerbsEN.contains(segments[1]) {
                return true
            }
            if segments.count >= 2 {
                let pair = (segments[0], segments[1])
                if pair == ("never", "mind") || pair == ("forget", "it") {
                    return true
                }
                if pair == ("do", "not"), segments.count >= 3, cancelNegatedActionVerbsEN.contains(segments[2]) {
                    return true
                }
            }
        }
        return false
    }

    private static let shortControlPrefixesZH: [String] = [
        "停止", "停下", "停一", "停停", "停住", "停别", "停不要",
        "别动", "不要动", "别发", "别点", "不要发", "不要点",
        "取消", "算了吧", "暂停", "等一下", "等等",
        "更快", "更慢", "换个", "换一个"
    ]

    private static let shortControlFirstWordsEN: Set<String> = [
        "stop", "cancel", "abort", "pause", "wait"
    ]

    private static let leadingInterjectionPrefixesZH: [String] = [
        "嗯", "啊", "诶", "先", "快"
    ]

    private static let leadingInterjectionWordsEN: Set<String> = [
        "oh", "hey", "no", "please"
    ]

    private static let directionalCommands: Set<String> = [
        "上", "下", "左", "右",
        "往上", "往下", "往左", "往右",
        "向上", "向下", "向左", "向右",
        "up", "down", "left", "right",
        "goup", "godown", "goleft", "goright"
    ]

    private static let fillerTokensEN: Set<String> = [
        "um", "umm", "uh", "uhh", "er", "erm", "ah", "oh",
        "hm", "hmm", "hmmm", "mm", "mhm", "uhhuh",
        "yeah", "yep", "yup", "yes", "ok", "okay", "alright", "right", "sure",
        "so", "well", "like", "just", "and", "but", "then", "because"
    ]

    private static let fillerTokensZH: Set<String> = [
        "嗯", "嗯嗯", "啊", "啊啊", "哦", "哦哦", "呃", "额",
        "哎", "诶", "唉", "嘿", "哈", "哈哈",
        "讲", "好", "好的", "好吧", "行", "行吧",
        "对", "对对", "对的", "是", "是的", "是啊",
        "然后", "是的然后", "因为", "因为因为", "就是", "那个", "这个",
        "所以", "但是", "不过", "其实", "那", "呢", "吧", "嘛", "呀", "啦"
    ]

    private static let stripSeparators = CharacterSet.punctuationCharacters
        .union(.symbols)
        .union(.whitespacesAndNewlines)

    static func normalizedSegments(from raw: String) -> [String] {
        raw.lowercased()
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "’", with: "")
            .components(separatedBy: stripSeparators)
            .filter { !$0.isEmpty }
    }

    private static func matchesAfterStrippingInterjections(
        segments: [String],
        matcher: (_ compact: String, _ spaceJoined: String, _ segments: [String]) -> Bool
    ) -> Bool {
        var curSegments = segments
        var curCompact = segments.joined()
        if matcher(curCompact, segments.joined(separator: " "), curSegments) {
            return true
        }
        // Strip up to two leading single filler/interjection prefixes (e.g. "先停一下", "oh, please stop")
        // while never stripping an utterance down to empty.
        for _ in 0..<2 {
            var stripped = false
            if curSegments.count > 1, let first = curSegments.first, leadingInterjectionWordsEN.contains(first) {
                curSegments.removeFirst()
                curCompact = curSegments.joined()
                stripped = true
            } else {
                for prefix in leadingInterjectionPrefixesZH where curCompact.hasPrefix(prefix) && curCompact.count > prefix.count {
                    curCompact = String(curCompact.dropFirst(prefix.count))
                    if let first = curSegments.first {
                        if first == prefix && curSegments.count > 1 {
                            curSegments.removeFirst()
                        } else if first.hasPrefix(prefix) && first.count > prefix.count {
                            curSegments[0] = String(first.dropFirst(prefix.count))
                        }
                    }
                    stripped = true
                    break
                }
            }
            guard stripped else { break }
            if matcher(curCompact, curSegments.joined(separator: " "), curSegments) {
                return true
            }
        }
        return false
    }

    private static func isExplicitControlCommand(
        compact: String,
        spaceJoined: String,
        segments: [String]
    ) -> Bool {
        _ = (compact, spaceJoined)
        return matchesAfterStrippingInterjections(segments: segments) { curCompact, curSpaceJoined, curSegments in
            matchesControlCore(compact: curCompact, spaceJoined: curSpaceJoined, segments: curSegments)
                || matchesCancelCore(compact: curCompact, spaceJoined: curSpaceJoined, segments: curSegments)
        }
    }

    private static func matchesControlCore(
        compact: String,
        spaceJoined: String,
        segments: [String]
    ) -> Bool {
        if exactControlCommands.contains(compact) || exactControlCommands.contains(spaceJoined) {
            return true
        }
        // Short urgent stop / prohibition / speed / switch commands with brief trailing words
        // (e.g. "停，别发了", "停停停", "别点那个", "换一个方向", "don't send", "stop now").
        if compact.count <= 10 {
            if segments.first == "停" && compact.count <= 8 {
                return true
            }
            for prefix in shortControlPrefixesZH where compact.hasPrefix(prefix) {
                return true
            }
        }
        if segments.count <= 3, let first = segments.first, shortControlFirstWordsEN.contains(first) {
            return true
        }
        return false
    }

    private static func isDirectionalCommand(compact: String) -> Bool {
        directionalCommands.contains(compact)
    }

    private static func isFillerOnly(compact: String, segments: [String]) -> Bool {
        if fillerTokensEN.contains(compact) || fillerTokensZH.contains(compact) {
            return true
        }
        // Reject utterances composed strictly of brief conversational filler/backchannel tokens
        // (e.g. "是的，然后。", "因为因为", "um, yeah, okay").
        guard compact.count <= 16 else { return false }
        return segments.allSatisfy { segment in
            isSingleFillerSegment(segment)
        }
    }

    private static func isSingleFillerSegment(_ segment: String) -> Bool {
        if fillerTokensEN.contains(segment) || fillerTokensZH.contains(segment) {
            return true
        }
        // Decompose short unspaced Chinese filler concatenations (e.g. "是的然后", "因为因为", "嗯好的").
        let chars = Array(segment)
        guard chars.count >= 2 && chars.count <= 8 else { return false }
        var dp = Array(repeating: false, count: chars.count + 1)
        dp[0] = true
        for end in 1...chars.count {
            let maxTokenLen = min(4, end)
            for len in 1...maxTokenLen {
                let start = end - len
                if dp[start] {
                    let sub = String(chars[start..<end])
                    if fillerTokensZH.contains(sub) {
                        dp[end] = true
                        break
                    }
                }
            }
        }
        return dp[chars.count]
    }
}

/// Captures bounded un-acted voice fragments from in-flight turns silently interrupted before
/// executing any command (e.g. rapid consecutive spoken utterances during TTFT), so they can be
/// coalesced into the next voice turn in layered format instead of silently disappearing.
public struct UnactedVoiceFragment: Equatable, Sendable {
    public let text: String
    public let capturedAt: CFAbsoluteTime
    public let telemetryUtteranceID: String?

    public init(
        text: String,
        capturedAt: CFAbsoluteTime,
        telemetryUtteranceID: String? = nil
    ) {
        self.text = text
        self.capturedAt = capturedAt
        let trimmedUID = telemetryUtteranceID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.telemetryUtteranceID = (trimmedUID?.isEmpty == false) ? trimmedUID : nil
    }
}

public struct UnactedVoiceEvictionReport: Equatable, Sendable {
    public let evictedCount: Int
    public let oldestAgeMs: Double
    public let reason: String

    public init(evictedCount: Int, oldestAgeMs: Double, reason: String) {
        self.evictedCount = evictedCount
        self.oldestAgeMs = max(0.0, oldestAgeMs)
        self.reason = reason
    }
}

public struct UnactedVoiceFragmentBuffer: Equatable, Sendable {
    public static let defaultMaxFragments: Int = 4
    public static let defaultMaxWindowSeconds: TimeInterval = 30.0

    public let maxFragments: Int
    public let maxWindowSeconds: TimeInterval
    public private(set) var entries: [UnactedVoiceFragment] = []
    public private(set) var lastActivityAt: CFAbsoluteTime? = nil

    public init(
        maxFragments: Int = UnactedVoiceFragmentBuffer.defaultMaxFragments,
        maxWindowSeconds: TimeInterval = UnactedVoiceFragmentBuffer.defaultMaxWindowSeconds
    ) {
        self.maxFragments = max(1, maxFragments)
        self.maxWindowSeconds = max(0.0, maxWindowSeconds)
    }

    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }

    /// Absolute upper bound on single-entry retention during sustained continuous monologues so
    /// continuous speech past `maxWindowSeconds` is retained while very old entries stay bounded.
    private var maxTotalRetentionSeconds: TimeInterval {
        max(maxWindowSeconds * 3.0, maxWindowSeconds)
    }

    private func effectiveActivityAnchor() -> CFAbsoluteTime? {
        guard let latestCaptured = entries.map(\.capturedAt).max() else {
            return nil
        }
        if let activity = lastActivityAt {
            return max(activity, latestCaptured)
        }
        return latestCaptured
    }

    /// Time-aware non-mutating check indicating whether at least one unexpired entry remains at `now`.
    public func hasActiveEntries(at now: CFAbsoluteTime) -> Bool {
        guard !entries.isEmpty, let anchor = effectiveActivityAnchor() else { return false }
        if (now - anchor) > maxWindowSeconds {
            return false
        }
        let hardLimit = maxTotalRetentionSeconds
        return entries.contains { (now - $0.capturedAt) <= hardLimit }
    }

    /// Extends the inactivity anchor while the user continues an active multi-clause monologue
    /// within the current retention window (never revives already-expired entries).
    public mutating func noteSpeechActivity(at now: CFAbsoluteTime) {
        guard !entries.isEmpty, let anchor = effectiveActivityAnchor(), (now - anchor) <= maxWindowSeconds else {
            return
        }
        lastActivityAt = max(lastActivityAt ?? now, now)
    }

    /// Distinct non-empty `telemetryUtteranceID` values from the currently retained fragments in order.
    public var retainedUtteranceIDs: [String] {
        var result: [String] = []
        for entry in entries {
            if let uid = entry.telemetryUtteranceID, !uid.isEmpty, !result.contains(uid) {
                result.append(uid)
            }
        }
        return result
    }

    /// Evicts expired entries relative to the most recent active speech activity in the buffer
    /// (plus an absolute retention cap), returning privacy-safe eviction statistics if any dropped.
    @discardableResult
    public mutating func pruneExpired(now: CFAbsoluteTime) -> UnactedVoiceEvictionReport? {
        guard !entries.isEmpty, let anchor = effectiveActivityAnchor() else {
            lastActivityAt = nil
            return nil
        }

        if (now - anchor) > maxWindowSeconds {
            let evicted = entries
            entries.removeAll()
            lastActivityAt = nil
            let oldestAgeMs = evicted.map { max(0.0, (now - $0.capturedAt) * 1000.0) }.max() ?? 0.0
            return UnactedVoiceEvictionReport(
                evictedCount: evicted.count,
                oldestAgeMs: oldestAgeMs,
                reason: "ttl_expired"
            )
        }

        let hardLimit = maxTotalRetentionSeconds
        var evicted: [UnactedVoiceFragment] = []
        entries.removeAll { entry in
            if (now - entry.capturedAt) > hardLimit {
                evicted.append(entry)
                return true
            }
            return false
        }
        if entries.isEmpty {
            lastActivityAt = nil
        }
        guard !evicted.isEmpty else { return nil }
        let oldestAgeMs = evicted.map { max(0.0, (now - $0.capturedAt) * 1000.0) }.max() ?? 0.0
        return UnactedVoiceEvictionReport(
            evictedCount: evicted.count,
            oldestAgeMs: oldestAgeMs,
            reason: "max_retention_expired"
        )
    }

    @discardableResult
    public mutating func record(
        fragment rawText: String,
        at timestamp: CFAbsoluteTime,
        now: CFAbsoluteTime,
        telemetryUtteranceID: String? = nil,
        allowCompoundRedirect: Bool = false
    ) -> UnactedVoiceEvictionReport? {
        var totalEvicted = 0
        var maxOldestAgeMs: Double = 0.0
        var reason = "ttl_expired"

        if let pruned = pruneExpired(now: now) {
            totalEvicted += pruned.evictedCount
            maxOldestAgeMs = max(maxOldestAgeMs, pruned.oldestAgeMs)
            reason = pruned.reason
        }

        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return totalEvicted > 0 ? UnactedVoiceEvictionReport(evictedCount: totalEvicted, oldestAgeMs: maxOldestAgeMs, reason: reason) : nil
        }
        if allowCompoundRedirect {
            guard !ActiveTurnBargeInGuard.isStandaloneBrake(ActiveTurnBargeInGuard.normalizedSegments(from: trimmed)) else {
                return totalEvicted > 0 ? UnactedVoiceEvictionReport(evictedCount: totalEvicted, oldestAgeMs: maxOldestAgeMs, reason: reason) : nil
            }
        } else {
            guard !ActiveTurnBargeInGuard.isExplicitCancelOrStopUtterance(trimmed) else {
                return totalEvicted > 0 ? UnactedVoiceEvictionReport(evictedCount: totalEvicted, oldestAgeMs: maxOldestAgeMs, reason: reason) : nil
            }
        }
        guard (now - timestamp) <= maxWindowSeconds else {
            totalEvicted += 1
            maxOldestAgeMs = max(maxOldestAgeMs, max(0.0, (now - timestamp) * 1000.0))
            return UnactedVoiceEvictionReport(evictedCount: totalEvicted, oldestAgeMs: maxOldestAgeMs, reason: "ttl_expired")
        }
        entries.append(UnactedVoiceFragment(
            text: trimmed,
            capturedAt: timestamp,
            telemetryUtteranceID: telemetryUtteranceID
        ))
        lastActivityAt = max(lastActivityAt ?? max(timestamp, now), max(timestamp, now))
        if entries.count > maxFragments {
            let overflow = entries.count - maxFragments
            let dropped = entries.prefix(overflow)
            let droppedOldestMs = dropped.map { max(0.0, (now - $0.capturedAt) * 1000.0) }.max() ?? 0.0
            entries.removeFirst(overflow)
            totalEvicted += overflow
            maxOldestAgeMs = max(maxOldestAgeMs, droppedOldestMs)
            reason = "capacity_limit"
        }
        return totalEvicted > 0
            ? UnactedVoiceEvictionReport(evictedCount: totalEvicted, oldestAgeMs: maxOldestAgeMs, reason: reason)
            : nil
    }

    public mutating func composePrompt(
        latestVoice rawLatest: String,
        now: CFAbsoluteTime
    ) -> (prompt: String, coalescedCount: Int, discardedCount: Int) {
        pruneExpired(now: now)
        let latest = rawLatest.trimmingCharacters(in: .whitespacesAndNewlines)
        if ActiveTurnBargeInGuard.isExplicitCancelOrStopUtterance(latest) {
            let discarded = entries.count
            entries.removeAll()
            lastActivityAt = nil
            return (latest, 0, discarded)
        }
        guard !entries.isEmpty else {
            return (latest, 0, 0)
        }
        let earlier = entries.map(\.text).joined(separator: " | ")
        let prompt = "[Earlier unexecuted voice]: \(earlier)\n[Latest voice]: \(latest)"
        return (prompt, entries.count, 0)
    }

    public mutating func popLatestFragment(now: CFAbsoluteTime) -> UnactedVoiceFragment? {
        pruneExpired(now: now)
        let popped = entries.popLast()
        if entries.isEmpty {
            lastActivityAt = nil
        }
        return popped
    }

    public mutating func popLatest(now: CFAbsoluteTime) -> String? {
        popLatestFragment(now: now)?.text
    }

    public mutating func clear() {
        entries.removeAll()
        lastActivityAt = nil
    }

    @discardableResult
    public mutating func clearAndCount() -> Int {
        let count = entries.count
        entries.removeAll()
        lastActivityAt = nil
        return count
    }
}
