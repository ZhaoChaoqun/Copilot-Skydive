import Foundation

// MARK: - CLI Options

public struct EvalCLIOptions: Equatable, Sendable {
    public let suitePath: String
    public let outputDir: String?
    public let caseIDs: [String]
    public let recordVideo: Bool
    public let enableJudge: Bool
    public let dryRun: Bool

    public init(
        suitePath: String,
        outputDir: String? = nil,
        caseIDs: [String] = [],
        recordVideo: Bool = true,
        enableJudge: Bool = false,
        dryRun: Bool = false
    ) {
        self.suitePath = suitePath
        self.outputDir = outputDir
        self.caseIDs = caseIDs
        self.recordVideo = recordVideo
        self.enableJudge = enableJudge
        self.dryRun = dryRun
    }

    /// Parses `--eval <suite.json> [--eval-out <dir>] [--case <id>] [--no-video] [--judge] [--eval-dry-run]` from CLI arguments.
    public static func parse(arguments: [String]) -> EvalCLIOptions? {
        guard let evalIdx = arguments.firstIndex(of: "--eval") else {
            return nil
        }

        let suitePath: String
        let nextIdx = evalIdx + 1
        if nextIdx < arguments.count && !arguments[nextIdx].hasPrefix("-") {
            suitePath = arguments[nextIdx]
        } else {
            suitePath = "evals/core_cases.json"
        }

        var outputDir: String? = nil
        var caseIDs: [String] = []
        var recordVideo = true
        var enableJudge = false
        var dryRun = false

        var i = 1
        while i < arguments.count {
            let arg = arguments[i]
            switch arg {
            case "--eval":
                if i + 1 < arguments.count && !arguments[i + 1].hasPrefix("-") {
                    i += 1
                }
            case "--eval-out":
                if i + 1 < arguments.count && !arguments[i + 1].hasPrefix("-") {
                    outputDir = arguments[i + 1]
                    i += 1
                }
            case "--case":
                if i + 1 < arguments.count && !arguments[i + 1].hasPrefix("-") {
                    let raw = arguments[i + 1]
                    let parts = raw
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    caseIDs.append(contentsOf: parts)
                    i += 1
                }
            case "--no-video":
                recordVideo = false
            case "--judge":
                enableJudge = true
            case "--eval-dry-run", "--dry-run":
                dryRun = true
            default:
                break
            }
            i += 1
        }

        return EvalCLIOptions(
            suitePath: suitePath,
            outputDir: outputDir,
            caseIDs: caseIDs,
            recordVideo: recordVideo,
            enableJudge: enableJudge,
            dryRun: dryRun
        )
    }
}

// MARK: - Suite & Case Schema

public struct EvalSuite: Codable, Equatable, Sendable {
    public let name: String
    public let description: String?
    public let defaultTimeoutSec: Double?
    public let cases: [EvalCase]

    enum CodingKeys: String, CodingKey {
        case name
        case description
        case defaultTimeoutSec = "default_timeout_sec"
        case cases
    }

    public init(
        name: String,
        description: String? = nil,
        defaultTimeoutSec: Double? = 60.0,
        cases: [EvalCase]
    ) {
        self.name = name
        self.description = description
        self.defaultTimeoutSec = defaultTimeoutSec
        self.cases = cases
    }

    public static func load(from url: URL) throws -> EvalSuite {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(EvalSuite.self, from: data)
    }

    public func filteredCases(caseIDs: [String]) -> [EvalCase] {
        guard !caseIDs.isEmpty else { return cases }
        let wanted = Set(caseIDs.map { $0.lowercased() })
        return cases.filter { wanted.contains($0.id.lowercased()) }
    }
}

public struct EvalPreAction: Codable, Equatable, Sendable {
    public let openApp: String?
    public let waitSec: Double?

    enum CodingKeys: String, CodingKey {
        case openApp = "open_app"
        case waitSec = "wait_sec"
    }

    public init(openApp: String? = nil, waitSec: Double? = nil) {
        self.openApp = openApp
        self.waitSec = waitSec
    }
}

public struct EvalPostVerify: Codable, Equatable, Sendable {
    public let readbackAXOCR: Bool?
    public let waitSec: Double?

    enum CodingKeys: String, CodingKey {
        case readbackAXOCR = "readback_ax_ocr"
        case waitSec = "wait_sec"
    }

    public init(readbackAXOCR: Bool? = nil, waitSec: Double? = nil) {
        self.readbackAXOCR = readbackAXOCR
        self.waitSec = waitSec
    }
}

public struct EvalAssertions: Codable, Equatable, Sendable {
    public let mustVisitApps: [String]?
    public let forbidApps: [String]?
    public let expectedFinalFrontmostApps: [String]?
    public let mustCallTools: [String]?
    public let forbidTools: [String]?
    public let minToolCalls: Int?
    public let maxSteps: Int?
    public let maxNoEffectClicks: Int?
    public let expectedShapeKinds: [String]?
    public let expectedShapeColors: [String]?
    public let minShapeCount: Int?
    public let requireNonEmptyReply: Bool?
    public let expectedReplyContains: [String]?
    public let expectedReplyContainsAny: [String]?
    public let forbidReplyContains: [String]?
    public let expectedScreenContains: [String]?
    public let timeoutSec: Double?

    enum CodingKeys: String, CodingKey {
        case mustVisitApps = "must_visit_apps"
        case forbidApps = "forbid_apps"
        case expectedFinalFrontmostApps = "expected_final_frontmost_apps"
        case mustCallTools = "must_call_tools"
        case forbidTools = "forbid_tools"
        case minToolCalls = "min_tool_calls"
        case maxSteps = "max_steps"
        case maxNoEffectClicks = "max_no_effect_clicks"
        case expectedShapeKinds = "expected_shape_kinds"
        case expectedShapeColors = "expected_shape_colors"
        case minShapeCount = "min_shape_count"
        case requireNonEmptyReply = "require_non_empty_reply"
        case expectedReplyContains = "expected_reply_contains"
        case expectedReplyContainsAny = "expected_reply_contains_any"
        case forbidReplyContains = "forbid_reply_contains"
        case expectedScreenContains = "expected_screen_contains"
        case timeoutSec = "timeout_sec"
    }

    public init(
        mustVisitApps: [String]? = nil,
        forbidApps: [String]? = nil,
        expectedFinalFrontmostApps: [String]? = nil,
        mustCallTools: [String]? = nil,
        forbidTools: [String]? = nil,
        minToolCalls: Int? = nil,
        maxSteps: Int? = nil,
        maxNoEffectClicks: Int? = nil,
        expectedShapeKinds: [String]? = nil,
        expectedShapeColors: [String]? = nil,
        minShapeCount: Int? = nil,
        requireNonEmptyReply: Bool? = true,
        expectedReplyContains: [String]? = nil,
        expectedReplyContainsAny: [String]? = nil,
        forbidReplyContains: [String]? = nil,
        expectedScreenContains: [String]? = nil,
        timeoutSec: Double? = nil
    ) {
        self.mustVisitApps = mustVisitApps
        self.forbidApps = forbidApps
        self.expectedFinalFrontmostApps = expectedFinalFrontmostApps
        self.mustCallTools = mustCallTools
        self.forbidTools = forbidTools
        self.minToolCalls = minToolCalls
        self.maxSteps = maxSteps
        self.maxNoEffectClicks = maxNoEffectClicks
        self.expectedShapeKinds = expectedShapeKinds
        self.expectedShapeColors = expectedShapeColors
        self.minShapeCount = minShapeCount
        self.requireNonEmptyReply = requireNonEmptyReply
        self.expectedReplyContains = expectedReplyContains
        self.expectedReplyContainsAny = expectedReplyContainsAny
        self.forbidReplyContains = forbidReplyContains
        self.expectedScreenContains = expectedScreenContains
        self.timeoutSec = timeoutSec
    }
}

public struct EvalCase: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let category: String?
    public let prompt: String
    public let timeoutSec: Double?
    public let preAction: EvalPreAction?
    public let postVerify: EvalPostVerify?
    public let assertions: EvalAssertions
    public let tags: [String]?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case category
        case prompt
        case timeoutSec = "timeout_sec"
        case preAction = "pre_action"
        case postVerify = "post_verify"
        case assertions
        case tags
    }

    public init(
        id: String,
        name: String,
        category: String? = nil,
        prompt: String,
        timeoutSec: Double? = nil,
        preAction: EvalPreAction? = nil,
        postVerify: EvalPostVerify? = nil,
        assertions: EvalAssertions = EvalAssertions(),
        tags: [String]? = nil
    ) {
        self.id = id
        self.name = name
        self.category = category
        self.prompt = prompt
        self.timeoutSec = timeoutSec
        self.preAction = preAction
        self.postVerify = postVerify
        self.assertions = assertions
        self.tags = tags
    }

    public func effectiveTimeoutSec(suiteDefault: Double?) -> Double {
        let candidate = assertions.timeoutSec ?? timeoutSec ?? suiteDefault ?? 60.0
        return max(5.0, candidate)
    }
}

// MARK: - Placeholder Expansion

public enum EvalTemplateExpander {
    public static func makeContext(
        date: Date = Date(),
        runID: String,
        caseID: String,
        timeZone: TimeZone = .current
    ) -> [String: String] {
        let tsFmt = DateFormatter()
        tsFmt.locale = Locale(identifier: "en_US_POSIX")
        tsFmt.timeZone = timeZone
        tsFmt.dateFormat = "yyyyMMdd-HHmmss"

        let dateFmt = DateFormatter()
        dateFmt.locale = Locale(identifier: "en_US_POSIX")
        dateFmt.timeZone = timeZone
        dateFmt.dateFormat = "yyyy-MM-dd"

        let timeFmt = DateFormatter()
        timeFmt.locale = Locale(identifier: "en_US_POSIX")
        timeFmt.timeZone = timeZone
        timeFmt.dateFormat = "HH:mm:ss"

        return [
            "timestamp": tsFmt.string(from: date),
            "date": dateFmt.string(from: date),
            "time": timeFmt.string(from: date),
            "run_id": runID,
            "case_id": caseID
        ]
    }

    public static func expand(_ text: String, context: [String: String]) -> String {
        var result = text
        for (key, value) in context {
            result = result.replacingOccurrences(of: "{{\(key)}}", with: value)
        }
        return result
    }

    public static func expandCase(_ evalCase: EvalCase, context: [String: String]) -> EvalCase {
        let a = evalCase.assertions
        let expandedAssertions = EvalAssertions(
            mustVisitApps: a.mustVisitApps,
            forbidApps: a.forbidApps,
            expectedFinalFrontmostApps: a.expectedFinalFrontmostApps,
            mustCallTools: a.mustCallTools,
            forbidTools: a.forbidTools,
            minToolCalls: a.minToolCalls,
            maxSteps: a.maxSteps,
            maxNoEffectClicks: a.maxNoEffectClicks,
            expectedShapeKinds: a.expectedShapeKinds,
            expectedShapeColors: a.expectedShapeColors,
            minShapeCount: a.minShapeCount,
            requireNonEmptyReply: a.requireNonEmptyReply,
            expectedReplyContains: a.expectedReplyContains?.map { expand($0, context: context) },
            expectedReplyContainsAny: a.expectedReplyContainsAny?.map { expand($0, context: context) },
            forbidReplyContains: a.forbidReplyContains?.map { expand($0, context: context) },
            expectedScreenContains: a.expectedScreenContains?.map { expand($0, context: context) },
            timeoutSec: a.timeoutSec
        )
        return EvalCase(
            id: evalCase.id,
            name: evalCase.name,
            category: evalCase.category,
            prompt: expand(evalCase.prompt, context: context),
            timeoutSec: evalCase.timeoutSec,
            preAction: evalCase.preAction,
            postVerify: evalCase.postVerify,
            assertions: expandedAssertions,
            tags: evalCase.tags
        )
    }
}

// MARK: - Execution Trace & Report Models

public struct EvalToolCallRecord: Codable, Equatable, Sendable {
    public let index: Int
    public let name: String
    public let argumentsJSON: String
    public let ok: Bool
    public let durationMs: Double
    public let screenChanged: Bool?
    public let noEffect: Bool
    public let appSwitchedUnexpectedly: Bool
    public let frontmostApp: String?
    public let error: String?

    enum CodingKeys: String, CodingKey {
        case index
        case name
        case argumentsJSON = "arguments_json"
        case ok
        case durationMs = "duration_ms"
        case screenChanged = "screen_changed"
        case noEffect = "no_effect"
        case appSwitchedUnexpectedly = "app_switched_unexpectedly"
        case frontmostApp = "frontmost_app"
        case error
    }

    public init(
        index: Int,
        name: String,
        argumentsJSON: String = "{}",
        ok: Bool = true,
        durationMs: Double = 0,
        screenChanged: Bool? = nil,
        noEffect: Bool = false,
        appSwitchedUnexpectedly: Bool = false,
        frontmostApp: String? = nil,
        error: String? = nil
    ) {
        self.index = index
        self.name = name
        self.argumentsJSON = argumentsJSON
        self.ok = ok
        self.durationMs = durationMs
        self.screenChanged = screenChanged
        self.noEffect = noEffect
        self.appSwitchedUnexpectedly = appSwitchedUnexpectedly
        self.frontmostApp = frontmostApp
        self.error = error
    }
}

public struct EvalShapeSnapshot: Codable, Equatable, Sendable {
    public let kind: String
    public let colorName: String
    public let red: Double
    public let green: Double
    public let blue: Double
    public let lineWidth: Double
    public let centerX: Double?
    public let centerY: Double?
    public let radius: Double?
    public let rectX: Double?
    public let rectY: Double?
    public let rectWidth: Double?
    public let rectHeight: Double?
    public let label: String

    enum CodingKeys: String, CodingKey {
        case kind
        case colorName = "color_name"
        case red
        case green
        case blue
        case lineWidth = "line_width"
        case centerX = "center_x"
        case centerY = "center_y"
        case radius
        case rectX = "rect_x"
        case rectY = "rect_y"
        case rectWidth = "rect_width"
        case rectHeight = "rect_height"
        case label
    }

    public init(from shape: DrawnShape) {
        self.kind = shape.kind.rawValue
        self.colorName = shape.color.name
        self.red = shape.color.red
        self.green = shape.color.green
        self.blue = shape.color.blue
        self.lineWidth = Double(shape.lineWidth)
        self.centerX = shape.center.map { Double($0.x) }
        self.centerY = shape.center.map { Double($0.y) }
        self.radius = shape.radius.map { Double($0) }
        self.rectX = shape.rect.map { Double($0.origin.x) }
        self.rectY = shape.rect.map { Double($0.origin.y) }
        self.rectWidth = shape.rect.map { Double($0.width) }
        self.rectHeight = shape.rect.map { Double($0.height) }
        self.label = shape.label
    }

    public init(
        kind: String,
        colorName: String,
        red: Double,
        green: Double,
        blue: Double,
        lineWidth: Double = 4.0,
        centerX: Double? = nil,
        centerY: Double? = nil,
        radius: Double? = nil,
        rectX: Double? = nil,
        rectY: Double? = nil,
        rectWidth: Double? = nil,
        rectHeight: Double? = nil,
        label: String = ""
    ) {
        self.kind = kind
        self.colorName = colorName
        self.red = red
        self.green = green
        self.blue = blue
        self.lineWidth = lineWidth
        self.centerX = centerX
        self.centerY = centerY
        self.radius = radius
        self.rectX = rectX
        self.rectY = rectY
        self.rectWidth = rectWidth
        self.rectHeight = rectHeight
        self.label = label
    }

    public var color: DrawnShapeColor {
        DrawnShapeColor(name: colorName, red: red, green: green, blue: blue)
    }
}

public struct EvalCaseArtifacts: Codable, Equatable, Sendable {
    public var beforeScreenshot: String?
    public var afterScreenshot: String?
    public var overlayScreenshot: String?
    public var videoPath: String?
    public var telemetryPath: String?
    public var tracePath: String?

    enum CodingKeys: String, CodingKey {
        case beforeScreenshot = "before_screenshot"
        case afterScreenshot = "after_screenshot"
        case overlayScreenshot = "overlay_screenshot"
        case videoPath = "video_path"
        case telemetryPath = "telemetry_path"
        case tracePath = "trace_path"
    }

    public init(
        beforeScreenshot: String? = nil,
        afterScreenshot: String? = nil,
        overlayScreenshot: String? = nil,
        videoPath: String? = nil,
        telemetryPath: String? = nil,
        tracePath: String? = nil
    ) {
        self.beforeScreenshot = beforeScreenshot
        self.afterScreenshot = afterScreenshot
        self.overlayScreenshot = overlayScreenshot
        self.videoPath = videoPath
        self.telemetryPath = telemetryPath
        self.tracePath = tracePath
    }
}

public struct EvalCaseTrace: Codable, Equatable, Sendable {
    public let caseID: String
    public let caseName: String
    public let category: String?
    public let expandedPrompt: String
    public let startedAt: Date
    public let finishedAt: Date
    public let durationSec: Double
    public let timedOut: Bool
    public let initialFrontmostApp: String
    public let finalFrontmostApp: String
    public let visitedApps: [String]
    public let toolCalls: [EvalToolCallRecord]
    public let stepCount: Int
    public let noEffectClicks: Int
    public let unexpectedAppSwitches: Int
    public let finalReply: String
    public let error: String?
    public let drawnShapes: [EvalShapeSnapshot]
    public let postAXText: String?
    public let postOCRText: String?
    public var artifacts: EvalCaseArtifacts

    enum CodingKeys: String, CodingKey {
        case caseID = "case_id"
        case caseName = "case_name"
        case category
        case expandedPrompt = "expanded_prompt"
        case startedAt = "started_at"
        case finishedAt = "finished_at"
        case durationSec = "duration_sec"
        case timedOut = "timed_out"
        case initialFrontmostApp = "initial_frontmost_app"
        case finalFrontmostApp = "final_frontmost_app"
        case visitedApps = "visited_apps"
        case toolCalls = "tool_calls"
        case stepCount = "step_count"
        case noEffectClicks = "no_effect_clicks"
        case unexpectedAppSwitches = "unexpected_app_switches"
        case finalReply = "final_reply"
        case error
        case drawnShapes = "drawn_shapes"
        case postAXText = "post_ax_text"
        case postOCRText = "post_ocr_text"
        case artifacts
    }

    public init(
        caseID: String,
        caseName: String,
        category: String? = nil,
        expandedPrompt: String,
        startedAt: Date,
        finishedAt: Date,
        durationSec: Double,
        timedOut: Bool = false,
        initialFrontmostApp: String,
        finalFrontmostApp: String,
        visitedApps: [String],
        toolCalls: [EvalToolCallRecord],
        stepCount: Int? = nil,
        noEffectClicks: Int? = nil,
        unexpectedAppSwitches: Int? = nil,
        finalReply: String,
        error: String? = nil,
        drawnShapes: [EvalShapeSnapshot] = [],
        postAXText: String? = nil,
        postOCRText: String? = nil,
        artifacts: EvalCaseArtifacts = EvalCaseArtifacts()
    ) {
        self.caseID = caseID
        self.caseName = caseName
        self.category = category
        self.expandedPrompt = expandedPrompt
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.durationSec = durationSec
        self.timedOut = timedOut
        self.initialFrontmostApp = initialFrontmostApp
        self.finalFrontmostApp = finalFrontmostApp
        self.visitedApps = visitedApps
        self.toolCalls = toolCalls
        self.stepCount = stepCount ?? toolCalls.count
        self.noEffectClicks = noEffectClicks ?? toolCalls.filter { $0.name == "click" && $0.noEffect }.count
        self.unexpectedAppSwitches = unexpectedAppSwitches ?? toolCalls.filter { $0.appSwitchedUnexpectedly }.count
        self.finalReply = finalReply
        self.error = error
        self.drawnShapes = drawnShapes
        self.postAXText = postAXText
        self.postOCRText = postOCRText
        self.artifacts = artifacts
    }
}

public struct EvalCheckResult: Codable, Equatable, Sendable {
    public let rule: String
    public let passed: Bool
    public let detail: String

    public init(rule: String, passed: Bool, detail: String) {
        self.rule = rule
        self.passed = passed
        self.detail = detail
    }
}

public enum EvalJudgeRootCause: String, Codable, CaseIterable, Sendable {
    case none
    case wrongGrounding = "wrong_grounding"
    case amnesia
    case wrongApp = "wrong_app"
    case missingVerification = "missing_verification"
    case toolError = "tool_error"
    case timeout
    case other

    public var displayLabel: String {
        switch self {
        case .none: return "无"
        case .wrongGrounding: return "定位错 (wrong_grounding)"
        case .amnesia: return "失忆 (amnesia)"
        case .wrongApp: return "切错 App (wrong_app)"
        case .missingVerification: return "未复查 (missing_verification)"
        case .toolError: return "工具异常 (tool_error)"
        case .timeout: return "超时 (timeout)"
        case .other: return "其他 (other)"
        }
    }

    public static func parse(_ raw: String?) -> EvalJudgeRootCause {
        guard let raw else { return .other }
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "none", "ok", "pass", "passed", "无":
            return .none
        case "wrong_grounding", "grounding", "定位错":
            return .wrongGrounding
        case "amnesia", "forgot", "失忆":
            return .amnesia
        case "wrong_app", "app_switch", "切错 app", "切错app":
            return .wrongApp
        case "missing_verification", "unverified", "未复查":
            return .missingVerification
        case "tool_error", "工具异常":
            return .toolError
        case "timeout", "超时":
            return .timeout
        default:
            return .other
        }
    }
}

public struct EvalJudgeResult: Codable, Equatable, Sendable {
    public let status: String // "evaluated" | "skipped" | "error"
    public let passed: Bool?
    public let rootCause: EvalJudgeRootCause?
    public let summary: String
    public let model: String?

    enum CodingKeys: String, CodingKey {
        case status
        case passed
        case rootCause = "root_cause"
        case summary
        case model
    }

    public init(
        status: String,
        passed: Bool? = nil,
        rootCause: EvalJudgeRootCause? = nil,
        summary: String,
        model: String? = nil
    ) {
        self.status = status
        self.passed = passed
        self.rootCause = rootCause
        self.summary = summary
        self.model = model
    }
}

public struct EvalCaseReport: Codable, Equatable, Sendable {
    public let trace: EvalCaseTrace
    public let checks: [EvalCheckResult]
    public let deterministicPassed: Bool
    public let judge: EvalJudgeResult?
    public let overallPassed: Bool

    enum CodingKeys: String, CodingKey {
        case trace
        case checks
        case deterministicPassed = "deterministic_passed"
        case judge
        case overallPassed = "overall_passed"
    }

    public init(
        trace: EvalCaseTrace,
        checks: [EvalCheckResult],
        deterministicPassed: Bool,
        judge: EvalJudgeResult? = nil
    ) {
        self.trace = trace
        self.checks = checks
        self.deterministicPassed = deterministicPassed
        self.judge = judge
        if let judge, judge.status == "evaluated", let judgePass = judge.passed {
            self.overallPassed = deterministicPassed && judgePass
        } else {
            self.overallPassed = deterministicPassed
        }
    }
}

public struct EvalSuiteReport: Codable, Equatable, Sendable {
    public let runID: String
    public let suiteName: String
    public let dryRun: Bool
    public let startedAt: Date
    public let finishedAt: Date
    public let totalDurationSec: Double
    public let outputDirectory: String
    public let totalCases: Int
    public let passedCases: Int
    public let failedCases: Int
    public let cases: [EvalCaseReport]

    enum CodingKeys: String, CodingKey {
        case runID = "run_id"
        case suiteName = "suite_name"
        case dryRun = "dry_run"
        case startedAt = "started_at"
        case finishedAt = "finished_at"
        case totalDurationSec = "total_duration_sec"
        case outputDirectory = "output_directory"
        case totalCases = "total_cases"
        case passedCases = "passed_cases"
        case failedCases = "failed_cases"
        case cases
    }

    public init(
        runID: String,
        suiteName: String,
        dryRun: Bool = false,
        startedAt: Date,
        finishedAt: Date,
        outputDirectory: String,
        cases: [EvalCaseReport]
    ) {
        self.runID = runID
        self.suiteName = suiteName
        self.dryRun = dryRun
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.totalDurationSec = max(0, finishedAt.timeIntervalSince(startedAt))
        self.outputDirectory = outputDirectory
        self.totalCases = cases.count
        self.passedCases = cases.filter(\.overallPassed).count
        self.failedCases = cases.filter { !$0.overallPassed }.count
        self.cases = cases
    }
}
