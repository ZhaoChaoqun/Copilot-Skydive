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
        let effectiveMinPeakRMS = max(0.0, overrideMinUtterancePeakRMS ?? self.minUtterancePeakRMS)
        let effectiveActiveMinPeakRMS = max(0.0, overrideActiveTurnMinPeakRMS ?? self.activeTurnMinPeakRMS)

        let segments = Self.normalizedSegments(from: transcript)
        guard !segments.isEmpty else {
            return .ignore(reason: "empty_after_normalization")
        }

        let compact = segments.joined()
        let spaceJoined = segments.joined(separator: " ")

        let isExplicitControl = Self.isExplicitControlCommand(compact: compact, spaceJoined: spaceJoined, segments: segments)
        let isDirectional = Self.isDirectionalCommand(compact: compact)

        // Even explicit control / directional commands must stay above the base near-field floor
        // when acoustic metrics are available so far-field ghost fragments cannot interrupt.
        if let metrics = utteranceMetrics, effectiveMinPeakRMS > 0.0, metrics.peakRMS < effectiveMinPeakRMS {
            return .ignore(reason: "far_field_ghost")
        }

        if isExplicitControl {
            return .allow(reason: "explicit_control_command")
        }
        if isDirectional {
            return .allow(reason: "directional_command")
        }

        // Non-command utterances during an active turn must satisfy the stricter active-turn near-field RMS floor.
        if let metrics = utteranceMetrics, effectiveActiveMinPeakRMS > 0.0, metrics.peakRMS < effectiveActiveMinPeakRMS {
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
        "停", "停下", "停一下", "停止", "别动", "不要动", "取消", "算了",
        "等一下", "等等", "等会", "等会儿", "暂停", "换", "快点", "慢点",
        "重来", "撤回", "撤销",
        // English control / barge-in commands
        "stop", "cancel", "wait", "pause", "abort", "faster", "slower",
        "holdon", "nevermind", "undo"
    ]

    private static let shortHardStopPrefixesZH: [String] = [
        "停止", "停下", "停一下", "别动", "不要动", "取消", "暂停", "等一下", "等等"
    ]

    private static let shortHardStopFirstWordsEN: Set<String> = [
        "stop", "cancel", "abort", "pause", "wait"
    ]

    private static let directionalCommands: Set<String> = [
        "上", "下", "左", "右",
        "up", "down", "left", "right"
    ]

    private static let fillerTokensEN: Set<String> = [
        "um", "umm", "uh", "uhh", "er", "erm", "ah", "oh",
        "hm", "hmm", "hmmm", "mm", "mhm",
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

    private static func normalizedSegments(from raw: String) -> [String] {
        raw.lowercased()
            .components(separatedBy: stripSeparators)
            .filter { !$0.isEmpty }
    }

    private static func isExplicitControlCommand(
        compact: String,
        spaceJoined: String,
        segments: [String]
    ) -> Bool {
        if exactControlCommands.contains(compact) || exactControlCommands.contains(spaceJoined) {
            return true
        }
        // Short hard-stop / cancel commands with brief trailing words (e.g. "停止执行", "stop now", "cancel that").
        if compact.count <= 10 {
            for prefix in shortHardStopPrefixesZH where compact.hasPrefix(prefix) {
                return true
            }
        }
        if segments.count <= 3, let first = segments.first, shortHardStopFirstWordsEN.contains(first) {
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
