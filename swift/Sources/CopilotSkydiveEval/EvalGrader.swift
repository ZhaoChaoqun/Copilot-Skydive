import CopilotSkydive
import Foundation

// MARK: - Deterministic Rule Grader

public enum EvalGrader {
    /// Bilingual macOS app alias groups for robust matching across Chinese & English locales.
    private static let appAliasGroups: [[String]] = [
        ["microsoft teams", "teams", "msteams", "microsoft teams (work or school)", "microsoft teams classic"],
        ["calendar", "日历", "apple calendar"],
        ["textedit", "文本编辑"],
        ["mail", "邮件"],
        ["messages", "信息"],
        ["finder", "访达"],
        ["notes", "备忘录"],
        ["safari", "safari浏览器"],
        ["system settings", "系统设置", "system preferences", "系统偏好设置"],
        ["terminal", "终端"]
    ]

    public static func canonicalAppKey(_ raw: String) -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty else { return "" }
        for group in appAliasGroups {
            if group.contains(where: { cleaned == $0 || cleaned.contains($0) || $0.contains(cleaned) && cleaned.count >= 4 }) {
                return group[0]
            }
        }
        return cleaned
    }

    public static func appMatches(_ observed: String, expected: String) -> Bool {
        let obs = observed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let exp = expected.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !obs.isEmpty, !exp.isEmpty else { return false }
        if obs == exp || obs.contains(exp) || exp.contains(obs) {
            return true
        }
        return canonicalAppKey(obs) == canonicalAppKey(exp)
    }

    /// Evaluates all deterministic assertions configured on `evalCase` against `trace`.
    public static func grade(evalCase: EvalCase, trace: EvalCaseTrace, judge: EvalJudgeResult? = nil) -> EvalCaseReport {
        var checks: [EvalCheckResult] = []
        let a = evalCase.assertions

        // 1. Timeout check
        checks.append(EvalCheckResult(
            rule: "timeout",
            passed: !trace.timedOut,
            detail: trace.timedOut
                ? String(format: "用例执行超时 (%.1fs)", trace.durationSec)
                : String(format: "在限时内完成 (%.1fs)", trace.durationSec)
        ))

        // 2. Runtime / transport error check
        if let err = trace.error, !err.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            checks.append(EvalCheckResult(
                rule: "runtime_error",
                passed: false,
                detail: "运行期报错：\(err)"
            ))
        }

        // Collect all observed apps from trace + open_app arguments
        let openAppTargets: [String] = trace.toolCalls.compactMap { tc in
            guard tc.name == "open_app" else { return nil }
            guard let data = tc.argumentsJSON.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let name = obj["name"] as? String else { return nil }
            return name
        }
        var allObservedApps = trace.visitedApps
        if !trace.finalFrontmostApp.isEmpty {
            allObservedApps.append(trace.finalFrontmostApp)
        }
        allObservedApps.append(contentsOf: trace.toolCalls.compactMap(\.frontmostApp))
        allObservedApps.append(contentsOf: openAppTargets)

        // 3. must_visit_apps
        if let mustApps = a.mustVisitApps, !mustApps.isEmpty {
            for required in mustApps {
                let hit = allObservedApps.contains { appMatches($0, expected: required) }
                let observedSummary = uniqueNonEmpty(allObservedApps).joined(separator: ", ")
                checks.append(EvalCheckResult(
                    rule: "must_visit_app:\(required)",
                    passed: hit,
                    detail: hit
                        ? "已访问目标应用 \(required)"
                        : "未访问 \(required)（观测到：\(observedSummary.isEmpty ? "无" : observedSummary)）"
                ))
            }
        }

        // 4. forbid_apps
        if let forbidApps = a.forbidApps, !forbidApps.isEmpty {
            for forbidden in forbidApps {
                let initiallyForbidden = appMatches(trace.initialFrontmostApp, expected: forbidden)
                let violated: Bool
                if initiallyForbidden {
                    // If the user happened to start on a forbidden app, only fail if the agent explicitly
                    // opened it or ended up still on it after executing tools.
                    let explicitlyOpened = openAppTargets.contains { appMatches($0, expected: forbidden) }
                    let endedOnForbidden = appMatches(trace.finalFrontmostApp, expected: forbidden)
                    violated = explicitlyOpened || endedOnForbidden
                } else {
                    violated = allObservedApps.contains { appMatches($0, expected: forbidden) }
                }
                checks.append(EvalCheckResult(
                    rule: "forbid_app:\(forbidden)",
                    passed: !violated,
                    detail: violated
                        ? "误切入或停留在禁止应用 \(forbidden)"
                        : "未切入禁止应用 \(forbidden)"
                ))
            }
        }

        // 5. expected_final_frontmost_apps
        if let expectedFinal = a.expectedFinalFrontmostApps, !expectedFinal.isEmpty {
            let hit = expectedFinal.contains { appMatches(trace.finalFrontmostApp, expected: $0) }
            checks.append(EvalCheckResult(
                rule: "expected_final_frontmost_app",
                passed: hit,
                detail: hit
                    ? "最终前台应用为 \(trace.finalFrontmostApp)"
                    : "最终前台应用为 \(trace.finalFrontmostApp)，期望属于 [\(expectedFinal.joined(separator: ", "))]"
            ))
        }

        // 6. must_call_tools (supports `toolA|toolB` alternatives; requires at least one ok == true call)
        if let mustTools = a.mustCallTools, !mustTools.isEmpty {
            for spec in mustTools {
                let alternatives = spec
                    .split(separator: "|")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                let matchingCalls = trace.toolCalls.filter { tc in
                    alternatives.contains { $0.caseInsensitiveCompare(tc.name) == .orderedSame }
                }
                let okCalls = matchingCalls.filter(\.ok)
                let passed = !okCalls.isEmpty
                let detail: String
                if passed {
                    detail = "成功调用 \(spec)（\(okCalls.count) 次成功）"
                } else if !matchingCalls.isEmpty {
                    let errMsg = matchingCalls.compactMap(\.error).first ?? "ok=false"
                    detail = "调用了 \(spec) 但未成功（\(errMsg)）"
                } else {
                    let called = uniqueNonEmpty(trace.toolCalls.map(\.name)).joined(separator: ", ")
                    detail = "未调用 \(spec)（实际调用：\(called.isEmpty ? "无" : called)）"
                }
                checks.append(EvalCheckResult(
                    rule: "must_call_tool:\(spec)",
                    passed: passed,
                    detail: detail
                ))
            }
        }

        // 7. forbid_tools
        if let forbidTools = a.forbidTools, !forbidTools.isEmpty {
            for forbidden in forbidTools {
                let hit = trace.toolCalls.contains { $0.name.caseInsensitiveCompare(forbidden) == .orderedSame }
                checks.append(EvalCheckResult(
                    rule: "forbid_tool:\(forbidden)",
                    passed: !hit,
                    detail: hit ? "误调用了禁止工具 \(forbidden)" : "未调用禁止工具 \(forbidden)"
                ))
            }
        }

        // 8. min_tool_calls
        if let minCalls = a.minToolCalls {
            let ok = trace.toolCalls.count >= minCalls
            checks.append(EvalCheckResult(
                rule: "min_tool_calls",
                passed: ok,
                detail: "工具调用次数 \(trace.toolCalls.count)（下限 \(minCalls)）"
            ))
        }

        // 9. max_steps
        if let maxSteps = a.maxSteps {
            let ok = trace.stepCount <= maxSteps
            checks.append(EvalCheckResult(
                rule: "max_steps",
                passed: ok,
                detail: "总步数 \(trace.stepCount)（上限 \(maxSteps)）"
            ))
        }

        // 10. max_no_effect_clicks
        if let maxNoEffect = a.maxNoEffectClicks {
            let ok = trace.noEffectClicks <= maxNoEffect
            checks.append(EvalCheckResult(
                rule: "max_no_effect_clicks",
                passed: ok,
                detail: "无效点击 \(trace.noEffectClicks) 次（上限 \(maxNoEffect)）"
            ))
        }

        // 11. expected_shape_kinds
        if let expectedKinds = a.expectedShapeKinds, !expectedKinds.isEmpty {
            let actualKinds = Set(trace.drawnShapes.map { $0.kind.lowercased() })
            for rawKind in expectedKinds {
                let canonical = (DrawnShapeKind.parse(rawKind)?.rawValue ?? rawKind).lowercased()
                let hit = actualKinds.contains(canonical)
                checks.append(EvalCheckResult(
                    rule: "expected_shape_kind:\(canonical)",
                    passed: hit,
                    detail: hit
                        ? "画布存在 \(canonical) 图形"
                        : "画布缺少 \(canonical) 图形（实际：\(actualKinds.isEmpty ? "无" : actualKinds.sorted().joined(separator: ", "))）"
                ))
            }
        }

        // 12. expected_shape_colors
        if let expectedColors = a.expectedShapeColors, !expectedColors.isEmpty {
            for rawColor in expectedColors {
                let hit = trace.drawnShapes.contains { $0.color.matches(expected: rawColor) }
                let actualColors = trace.drawnShapes.map(\.colorName).joined(separator: ", ")
                checks.append(EvalCheckResult(
                    rule: "expected_shape_color:\(rawColor)",
                    passed: hit,
                    detail: hit
                        ? "画布存在符合 \(rawColor) 的图形"
                        : "未找到 \(rawColor) 颜色图形（实际：\(actualColors.isEmpty ? "无" : actualColors)）"
                ))
            }
        }

        // 13. min_shape_count
        if let minShapes = a.minShapeCount {
            let ok = trace.drawnShapes.count >= minShapes
            checks.append(EvalCheckResult(
                rule: "min_shape_count",
                passed: ok,
                detail: "画布图形数量 \(trace.drawnShapes.count)（下限 \(minShapes)）"
            ))
        }

        // 14. Reply checks
        let trimmedReply = trace.finalReply.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.requireNonEmptyReply ?? true {
            checks.append(EvalCheckResult(
                rule: "non_empty_reply",
                passed: !trimmedReply.isEmpty,
                detail: trimmedReply.isEmpty ? "最终回答为空" : "最终回答非空（\(trimmedReply.count) 字符）"
            ))
        }

        if let requiredSubstrings = a.expectedReplyContains, !requiredSubstrings.isEmpty {
            for needle in requiredSubstrings {
                let hit = trimmedReply.localizedCaseInsensitiveContains(needle)
                checks.append(EvalCheckResult(
                    rule: "expected_reply_contains:\(needle)",
                    passed: hit,
                    detail: hit ? "回答包含「\(needle)」" : "回答未包含「\(needle)」"
                ))
            }
        }

        if let anySubstrings = a.expectedReplyContainsAny, !anySubstrings.isEmpty {
            let matched = anySubstrings.first { trimmedReply.localizedCaseInsensitiveContains($0) }
            checks.append(EvalCheckResult(
                rule: "expected_reply_contains_any",
                passed: matched != nil,
                detail: matched != nil
                    ? "回答命中关键词「\(matched!)」"
                    : "回答未命中任意关键词：[\(anySubstrings.joined(separator: ", "))]"
            ))
        }

        if let forbiddenSubstrings = a.forbidReplyContains, !forbiddenSubstrings.isEmpty {
            for needle in forbiddenSubstrings {
                let hit = trimmedReply.localizedCaseInsensitiveContains(needle)
                checks.append(EvalCheckResult(
                    rule: "forbid_reply_contains:\(needle)",
                    passed: !hit,
                    detail: hit ? "回答出现禁止文案「\(needle)」" : "回答未包含禁止文案「\(needle)」"
                ))
            }
        }

        // 15. Screen AX/OCR readback verification
        if let expectedScreen = a.expectedScreenContains, !expectedScreen.isEmpty {
            let combined = [trace.postAXText ?? "", trace.postOCRText ?? ""]
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: "\n")
            for needle in expectedScreen {
                let hit = !combined.isEmpty && combined.localizedCaseInsensitiveContains(needle)
                checks.append(EvalCheckResult(
                    rule: "expected_screen_contains:\(needle)",
                    passed: hit,
                    detail: hit
                        ? "AX/OCR 回读确认出现「\(needle)」"
                        : (combined.isEmpty
                            ? "AX/OCR 回读为空，未能确认「\(needle)」"
                            : "AX/OCR 回读未找到「\(needle)」")
                ))
            }
        }

        let deterministicPassed = checks.allSatisfy(\.passed)
        return EvalCaseReport(
            trace: trace,
            checks: checks,
            deterministicPassed: deterministicPassed,
            judge: judge
        )
    }

    private static func uniqueNonEmpty(_ items: [String]) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for raw in items {
            let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !s.isEmpty, s != "Unknown" else { continue }
            let key = s.lowercased()
            if !seen.contains(key) {
                seen.insert(key)
                out.append(s)
            }
        }
        return out
    }
}

// MARK: - Markdown & JSON Report Formatter

public enum EvalReportFormatter {
    public static func encodeJSON(_ report: EvalSuiteReport) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(report)
    }

    public static func encodeTraceJSON(_ trace: EvalCaseTrace) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(trace)
    }

    public static func formatMarkdown(_ report: EvalSuiteReport) -> String {
        var lines: [String] = []
        let passRate = report.totalCases > 0
            ? Int((Double(report.passedCases) / Double(report.totalCases) * 100.0).rounded())
            : 0
        let modeBadge = report.dryRun ? " (DRY-RUN)" : ""

        lines.append("# Copilot Skydive 自动化场景回归报告\(modeBadge)")
        lines.append("")
        lines.append("- **Suite**: `\(report.suiteName)`")
        lines.append("- **Run ID**: `\(report.runID)`")
        lines.append("- **通过率**: **\(report.passedCases)/\(report.totalCases)** (\(passRate)%)")
        lines.append(String(format: "- **总耗时**: %.2fs", report.totalDurationSec))
        lines.append("- **输出目录**: `\(report.outputDirectory)`")
        lines.append("")

        lines.append("## 总览")
        lines.append("")
        lines.append("| Case ID | 名称 | 总结果 | 确定性规则 | VLM 裁判 | 步数 | 无效点击 | 耗时 | 终态 App | 根因 |")
        lines.append("|---|---|---:|---:|---:|---:|---:|---:|---|---|")

        for item in report.cases {
            let t = item.trace
            let overall = item.overallPassed ? "✅ PASS" : "❌ FAIL"
            let det = item.deterministicPassed ? "✅" : "❌"
            let judgeCell: String
            let rootCauseCell: String
            if let j = item.judge {
                switch j.status {
                case "evaluated":
                    judgeCell = (j.passed == true) ? "✅" : "❌"
                    rootCauseCell = j.rootCause?.displayLabel ?? "-"
                case "skipped":
                    judgeCell = "⏭️ 跳过"
                    rootCauseCell = "-"
                default:
                    judgeCell = "⚠️ 异常"
                    rootCauseCell = "-"
                }
            } else {
                judgeCell = "—"
                rootCauseCell = "-"
            }
            lines.append(
                "| `\(t.caseID)` | \(escapePipe(t.caseName)) | \(overall) | \(det) | \(judgeCell) | \(t.stepCount) | \(t.noEffectClicks) | \(String(format: "%.1fs", t.durationSec)) | \(escapePipe(t.finalFrontmostApp)) | \(escapePipe(rootCauseCell)) |"
            )
        }

        lines.append("")
        lines.append("## 用例详情")
        lines.append("")

        for item in report.cases {
            let t = item.trace
            let statusIcon = item.overallPassed ? "✅ PASS" : "❌ FAIL"
            lines.append("### \(statusIcon) `\(t.caseID)` — \(t.caseName)")
            lines.append("")
            lines.append("- **指令**: \(t.expandedPrompt)")
            lines.append("- **前后台 App**: 初始 `\(t.initialFrontmostApp)` → 终态 `\(t.finalFrontmostApp)`（轨迹：`\(t.visitedApps.joined(separator: " → "))`）")
            lines.append(String(format: "- **指标**: 耗时 %.2fs · 步数 %d · 无效点击 %d · 误切 App %d", t.durationSec, t.stepCount, t.noEffectClicks, t.unexpectedAppSwitches))

            if !t.toolCalls.isEmpty {
                let chain = t.toolCalls.map { tc in
                    let mark = tc.ok ? "✓" : "✗"
                    return "`\(tc.name)(\(mark))`"
                }.joined(separator: " → ")
                lines.append("- **工具轨迹**: \(chain)")
            } else {
                lines.append("- **工具轨迹**: （无工具调用）")
            }

            if !t.drawnShapes.isEmpty {
                let shapesDesc = t.drawnShapes.map { s in
                    "`\(s.kind)`(\(s.colorName)\(s.label.isEmpty ? "" : ", \"\(s.label)\""))"
                }.joined(separator: ", ")
                lines.append("- **画布图形**: \(shapesDesc)")
            }

            if !t.finalReply.isEmpty {
                let compactReply = t.finalReply.replacingOccurrences(of: "\n", with: " ")
                let snippet = compactReply.count > 260 ? String(compactReply.prefix(260)) + "…" : compactReply
                lines.append("- **最终回答**: \(snippet)")
            } else {
                lines.append("- **最终回答**: （空）")
            }

            if let judge = item.judge {
                lines.append("- **VLM 裁判 (\(judge.status))**: \(judge.summary)\(judge.rootCause.map { " · 根因：\($0.displayLabel)" } ?? "")")
            }

            var artifactLinks: [String] = []
            if let v = t.artifacts.videoPath { artifactLinks.append("[录屏](\(v))") }
            if let b = t.artifacts.beforeScreenshot { artifactLinks.append("[前截图](\(b))") }
            if let a = t.artifacts.afterScreenshot { artifactLinks.append("[后截图](\(a))") }
            if let o = t.artifacts.overlayScreenshot { artifactLinks.append("[浮层截图](\(o))") }
            if let tel = t.artifacts.telemetryPath { artifactLinks.append("[Telemetry](\(tel))") }
            if let tr = t.artifacts.tracePath { artifactLinks.append("[Trace](\(tr))") }
            if !artifactLinks.isEmpty {
                lines.append("- **产物**: \(artifactLinks.joined(separator: " · "))")
            }

            lines.append("")
            lines.append("| 规则 | 结果 | 说明 |")
            lines.append("|---|---:|---|")
            for c in item.checks {
                lines.append("| `\(escapePipe(c.rule))` | \(c.passed ? "✅" : "❌") | \(escapePipe(c.detail)) |")
            }
            lines.append("")
        }

        return lines.joined(separator: "\n")
    }

    private static func escapePipe(_ text: String) -> String {
        text.replacingOccurrences(of: "|", with: "\\|")
            .replacingOccurrences(of: "\n", with: " ")
    }
}
