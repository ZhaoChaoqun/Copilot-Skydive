import Foundation

/// Distinguishes pure cancellation (`brakeOnly`) from compound cancellation + replacement goal
/// (`brakeAndSteer`, e.g. `"别发，改成明天下午再发"`).
public enum VoiceBrakeIntent: Sendable, Equatable {
    case none
    case brakeOnly(reason: String)
    case brakeAndSteer(reason: String, correctionText: String)
}

/// Stateless 0 ms bilingual (ZH/EN) directive brake / cancel / negation classifier.
///
/// Strictly distinguishes standalone or clause-level cancellation directives from normal
/// object noun phrases containing `"取消"` / `"cancel"` (e.g. `"打开 Teams 然后搜索取消订单流程"` -> `.none`)
/// and pacing requests (`"不要太快"` -> `.none`).
public enum VoiceBrakeClassifier {
    private struct LeadingBrakeMatch {
        let remainder: String
        let hadExplicitSeparator: Bool
        let requiresSeparatorForCompound: Bool
    }

    private static let separatorLeadSet = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "，,。.;；:：!！?？、—-"))

    private static let trailingClauseBoundaryTrimSet = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "。.,，!！?？;；:：、…"))

    /// Classifies whether `text` carries no brake, a pure stop/cancel (`.brakeOnly`), or a compound
    /// stop + replacement instruction (`.brakeAndSteer`).
    public static func classifyBrakeIntent(_ text: String) -> VoiceBrakeIntent {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .none }

        let segments = ActiveTurnBargeInGuard.normalizedSegments(from: trimmed)
        if ActiveTurnBargeInGuard.isStandaloneBrake(segments) {
            return .brakeOnly(reason: "active_turn_brake")
        }

        // 1. Check leading brake/cancel prefix followed by a substantive replacement clause.
        if let leading = extractLeadingBrakePrefix(from: trimmed) {
            let remainder = leading.remainder.trimmingCharacters(in: trailingClauseBoundaryTrimSet)
            if remainder.isEmpty {
                return .brakeOnly(reason: "negation_detected")
            }
            let remSegments = ActiveTurnBargeInGuard.normalizedSegments(from: remainder)
            if ActiveTurnBargeInGuard.isStandaloneBrake(remSegments)
                || isPureDirectiveCancelClause(remainder)
                || isPureFiller(remainder) {
                return .brakeOnly(reason: "negation_detected")
            }
            // Object-taking verbs like "取消订单流程" / "cancel my meeting" without a separator are tasks, not brakes.
            if leading.requiresSeparatorForCompound && !leading.hadExplicitSeparator {
                return .none
            }
            return .brakeAndSteer(reason: "compound_brake_and_steer", correctionText: remainder)
        }

        // 2. Check unambiguous inline directive negations.
        let compactZH = segments.joined()
        let strongDirectiveNegationsZH = [
            "算了", "算了吧", "别开", "别打开", "别启动", "不要开", "不要打开", "不要启动",
            "不用开", "不用打开", "不用了", "别发", "不要发", "别点", "不要点", "别删", "不要删"
        ]
        for marker in strongDirectiveNegationsZH where compactZH.contains(marker) {
            return .brakeOnly(reason: "negation_detected")
        }

        let joinedWords = " " + segments.joined(separator: " ") + " "
        let strongDirectiveNegationsEN = [
            " never mind ", " nevermind ", " forget it ", " scratch that ",
            " cancel that ", " cancel it ", " abort that ", " abort it ",
            " dont open ", " do not open ", " dont launch ", " do not launch ",
            " dont start ", " do not start ", " dont send ", " do not send ",
            " stop opening ", " stop launching "
        ]
        for phrase in strongDirectiveNegationsEN where joinedWords.contains(phrase) {
            return .brakeOnly(reason: "negation_detected")
        }

        // 3. Clause-level check for ambiguous cancel tokens ("取消", "停止", "停下", "不要", "cancel", "abort", "stop").
        for clause in splitIntoClauses(trimmed) {
            if isPureDirectiveCancelClause(clause) {
                return .brakeOnly(reason: "negation_detected")
            }
        }

        return .none
    }

    /// Returns `true` when `text` contains a directive cancellation or negation.
    public static func containsNegationOrCancel(_ text: String) -> Bool {
        classifyBrakeIntent(text) != .none
    }

    private static func extractLeadingBrakePrefix(from text: String) -> LeadingBrakeMatch? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        trimmed = stripLeadingPolitePrefix(from: trimmed)
        guard !trimmed.isEmpty else { return nil }

        let compactStart = ActiveTurnBargeInGuard.normalizedSegments(from: trimmed).joined()
        if compactStart.hasPrefix("不要太快") || compactStart.hasPrefix("不要太慢") || compactStart.hasPrefix("不要这么快") {
            return nil
        }

        let cnPrefixes: [(prefix: String, requiresSeparator: Bool)] = [
            ("别发送了", false), ("不要发送了", false), ("别发送", false), ("不要发送", false),
            ("别发了", false), ("不要发了", false), ("别发", false), ("不要发", false),
            ("别点了", false), ("不要点了", false), ("别点", false), ("不要点", false),
            ("别打开", false), ("不要打开", false), ("别开了", false), ("不要开了", false), ("别开", false), ("不要开", false),
            ("停一下", false), ("停下", false), ("算了吧", false), ("算了", false),
            ("不对", true), ("错了", true), ("不是", true), ("不要了", false), ("不用了", false),
            ("取消吧", false), ("取消", true), ("停止", true), ("停", true), ("不要", true),
        ]
        for entry in cnPrefixes where trimmed.hasPrefix(entry.prefix) {
            let rawAfter = String(trimmed.dropFirst(entry.prefix.count))
            let hadSep = rawAfter.first.map { separatorLeadSet.contains($0.unicodeScalars.first!) } ?? false
            let cleanedAfter = rawAfter.trimmingCharacters(in: separatorLeadSet)
            return LeadingBrakeMatch(
                remainder: cleanedAfter,
                hadExplicitSeparator: hadSep,
                requiresSeparatorForCompound: entry.requiresSeparator
            )
        }

        let lower = trimmed.lowercased()
        let enPrefixes: [(prefix: String, requiresSeparator: Bool)] = [
            ("cancel that", false), ("cancel it", false),
            ("never mind", false), ("nevermind", false), ("forget it", false), ("scratch that", false),
            ("don't send", false), ("dont send", false), ("do not send", false),
            ("don't open", false), ("dont open", false), ("do not open", false),
            ("don't click", false), ("dont click", false), ("do not click", false),
            ("stop it", false), ("stop now", false),
            ("abort", true), ("cancel", true), ("stop", true), ("wait", true), ("nope", true), ("no", true),
        ]
        for entry in enPrefixes where lower.hasPrefix(entry.prefix) {
            guard let endIdx = trimmed.index(trimmed.startIndex, offsetBy: entry.prefix.count, limitedBy: trimmed.endIndex) else {
                continue
            }
            if endIdx < trimmed.endIndex {
                let nextScalar = trimmed[endIdx...].unicodeScalars.first!
                if CharacterSet.alphanumerics.contains(nextScalar) {
                    continue
                }
            }
            let rawAfter = String(trimmed[endIdx...])
            let hadPunctSep = rawAfter.unicodeScalars.first.map {
                CharacterSet(charactersIn: ",.;:!?，。；：！？—-").contains($0)
            } ?? false
            let cleanedAfter = rawAfter.trimmingCharacters(in: separatorLeadSet)
            return LeadingBrakeMatch(
                remainder: cleanedAfter,
                hadExplicitSeparator: hadPunctSep,
                requiresSeparatorForCompound: entry.requiresSeparator
            )
        }
        return nil
    }

    private static func stripLeadingPolitePrefix(from text: String) -> String {
        var current = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let cnPolite = ["麻烦你", "麻烦", "请先", "请", "先"]
        while !current.isEmpty {
            var stripped = false
            for prefix in cnPolite where current.hasPrefix(prefix) {
                current = String(current.dropFirst(prefix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                stripped = true
                break
            }
            if !stripped {
                let lower = current.lowercased()
                if lower.hasPrefix("please") {
                    let endIdx = current.index(current.startIndex, offsetBy: 6)
                    if endIdx == current.endIndex || !CharacterSet.alphanumerics.contains(current[endIdx...].unicodeScalars.first!) {
                        current = String(current[endIdx...])
                            .trimmingCharacters(in: separatorLeadSet)
                        stripped = true
                    }
                }
            }
            if !stripped { break }
        }
        return current
    }

    private static func splitIntoClauses(_ text: String) -> [String] {
        let punctSet = CharacterSet(charactersIn: "，,。.;；!！?？\n")
        var clauses: [String] = []
        for piece in text.components(separatedBy: punctSet) {
            let trimmedPiece = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPiece.isEmpty else { continue }
            clauses.append(trimmedPiece)
            for connector in ["然后", "还是", "干脆", " and then ", " then ", " and "] {
                if let range = trimmedPiece.range(of: connector, options: .caseInsensitive) {
                    let after = String(trimmedPiece[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !after.isEmpty {
                        clauses.append(after)
                    }
                }
            }
        }
        return clauses
    }

    private static func isPureDirectiveCancelClause(_ clause: String) -> Bool {
        let trimmed = clause.trimmingCharacters(in: trailingClauseBoundaryTrimSet)
        guard !trimmed.isEmpty else { return false }
        let segments = ActiveTurnBargeInGuard.normalizedSegments(from: trimmed)
        guard !segments.isEmpty else { return false }
        if ActiveTurnBargeInGuard.isStandaloneBrake(segments) {
            return true
        }
        let compact = segments.joined()
        let directiveClausesZH: Set<String> = [
            "取消", "取消吧", "取消掉", "取消了", "先取消", "先取消吧", "还是取消", "还是取消吧",
            "算了", "算了吧", "不要", "不要了", "不用", "不用了", "停止", "停下", "停一下"
        ]
        if directiveClausesZH.contains(compact) {
            return true
        }
        let directiveClausesEN: Set<String> = [
            "cancel", "cancelit", "cancelthat", "abort", "stop", "stopit",
            "nevermind", "forgetit", "scratchthat"
        ]
        return directiveClausesEN.contains(compact)
    }

    private static func isPureFiller(_ text: String) -> Bool {
        let segments = ActiveTurnBargeInGuard.normalizedSegments(from: text)
        guard !segments.isEmpty else { return true }
        let guardPolicy = ActiveTurnBargeInGuard()
        if case .ignore(let reason) = guardPolicy.evaluate(segments: segments, peakRMS: nil, isBrake: false) {
            return reason == "filler_fragment" || reason == "empty_after_normalization"
        }
        return false
    }
}
