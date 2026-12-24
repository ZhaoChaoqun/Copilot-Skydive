import AppKit
import CopilotSkydive
import CoreGraphics
import Foundation
import ImageIO

// MARK: - Isolated Storage for Automated Evaluation

/// Dedicated temporary VFS storage so `--eval` runs never touch `~/.copilot-skydive/vfs`.
public struct EvalIsolatedStorage: Sendable {
    public let rootDirectory: URL
    public let vfsDirectory: URL
    public let vfsMemory: VFSMemoryStore

    public func cleanup() {
        try? FileManager.default.removeItem(at: rootDirectory)
    }
}

public enum EvalRunnerError: Error, Equatable, LocalizedError, Sendable {
    case unisolatedProductionStorage(detail: String)

    public var errorDescription: String? {
        switch self {
        case .unisolatedProductionStorage(let detail):
            return "EvalRunner refused to run against production user storage: \(detail)"
        }
    }
}

// MARK: - Automated Scenario Evaluation Runner

@MainActor
public final class EvalRunner {
    private let state: AppState
    private let session: DesktopSession
    private let composerPanel: ComposerPanelController
    private let options: EvalCLIOptions
    private let config: EnvConfig
    private let judge: EvalJudge

    /// Creates a brand-new isolated temp directory containing its own `VFSMemoryStore`.
    public nonisolated static func makeIsolatedStorage(
        runID: String? = nil,
        baseDirectory: URL? = nil
    ) throws -> EvalIsolatedStorage {
        let base = (baseDirectory ?? FileManager.default.temporaryDirectory).standardizedFileURL
        let suffix = runID ?? UUID().uuidString.lowercased()
        let root = base.appendingPathComponent("copilot-skydive-eval-\(suffix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let vfsDir = root.appendingPathComponent("vfs", isDirectory: true)
        try FileManager.default.createDirectory(at: vfsDir, withIntermediateDirectories: true)
        let vfs = VFSMemoryStore(rootDirectory: vfsDir)
        return EvalIsolatedStorage(
            rootDirectory: root,
            vfsDirectory: vfsDir,
            vfsMemory: vfs
        )
    }

    /// Rejects live eval execution if the session's `VFSMemoryStore` points at production user VFS storage.
    public nonisolated static func assertIsolatedStorage(
        vfsMemory: VFSMemoryStore,
        config: EnvConfig = .shared
    ) throws {
        _ = config
        let vfsPath = vfsMemory.rootDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        let protectedRoots = [
            VFSMemoryStore.defaultRootDirectory.resolvingSymlinksInPath().standardizedFileURL.path,
            VFSMemoryStore.legacyRootDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        ]
        for prodVFS in protectedRoots {
            if vfsPath == prodVFS || vfsPath.hasPrefix(prodVFS + "/") {
                throw EvalRunnerError.unisolatedProductionStorage(
                    detail: "VFSMemoryStore path '\(vfsPath)' targets production storage; pass EvalRunner.makeIsolatedStorage()."
                )
            }
        }
    }

    public init(
        state: AppState,
        session: DesktopSession,
        composerPanel: ComposerPanelController,
        options: EvalCLIOptions,
        config: EnvConfig = .shared
    ) {
        self.state = state
        self.session = session
        self.composerPanel = composerPanel
        self.options = options
        self.config = config
        self.judge = EvalJudge(config: config)
    }

    public func run() async throws -> EvalSuiteReport {
        if !options.dryRun {
            try Self.assertIsolatedStorage(
                vfsMemory: session.vfsMemory,
                config: config
            )
        }

        let suiteURL = Self.resolveSuiteURL(path: options.suitePath)
        let suite = try EvalSuite.load(from: suiteURL)
        let selectedCases = suite.filteredCases(caseIDs: options.caseIDs)
        guard !selectedCases.isEmpty else {
            throw NSError(domain: "CopilotSkydive.EvalRunner", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "No matching eval cases found for filter: \(options.caseIDs.joined(separator: ", "))"
            ])
        }

        let startedAt = Date()
        let runID = Self.makeRunID(date: startedAt)
        let outputDir = Self.resolveOutputDirectory(customPath: options.outputDir, runID: runID)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        log("Starting eval suite '\(suite.name)' (\(selectedCases.count) case(s))\(options.dryRun ? " [DRY-RUN]" : "")")
        log("Output directory: \(outputDir.path)")

        var caseReports: [EvalCaseReport] = []
        for (idx, rawCase) in selectedCases.enumerated() {
            log("[\(idx + 1)/\(selectedCases.count)] Running case '\(rawCase.id)' — \(rawCase.name)")
            let report: EvalCaseReport
            if options.dryRun {
                report = await runDryRunCase(rawCase, runID: runID, outputDir: outputDir)
            } else {
                report = await runLiveCase(
                    rawCase,
                    suiteDefaultTimeout: suite.defaultTimeoutSec,
                    runID: runID,
                    outputDir: outputDir
                )
            }
            caseReports.append(report)
            let statusWord = report.overallPassed ? "PASS" : "FAIL"
            log(String(
                format: "[\(idx + 1)/\(selectedCases.count)] %@ '%@' (steps=%d, no_effect=%d, %.1fs)",
                statusWord,
                rawCase.id,
                report.trace.stepCount,
                report.trace.noEffectClicks,
                report.trace.durationSec
            ))
        }

        if !options.dryRun {
            await session.resetForNextEvalCase()
        } else {
            state.resetCanvasAndTransientUI()
        }

        let finishedAt = Date()
        let suiteReport = EvalSuiteReport(
            runID: runID,
            suiteName: suite.name,
            dryRun: options.dryRun,
            startedAt: startedAt,
            finishedAt: finishedAt,
            outputDirectory: outputDir.path,
            cases: caseReports
        )

        let jsonURL = outputDir.appendingPathComponent("eval-report.json")
        let mdURL = outputDir.appendingPathComponent("eval-report.md")
        let jsonData = try EvalReportFormatter.encodeJSON(suiteReport)
        try jsonData.write(to: jsonURL, options: .atomic)
        let md = EvalReportFormatter.formatMarkdown(suiteReport)
        try md.write(to: mdURL, atomically: true, encoding: .utf8)

        log("Completed: \(suiteReport.passedCases)/\(suiteReport.totalCases) passed")
        log("Report Markdown: \(mdURL.path)")
        log("Report JSON: \(jsonURL.path)")

        return suiteReport
    }

    // MARK: - Live Case Execution

    private func runLiveCase(
        _ rawCase: EvalCase,
        suiteDefaultTimeout: Double?,
        runID: String,
        outputDir: URL
    ) async -> EvalCaseReport {
        let context = EvalTemplateExpander.makeContext(runID: runID, caseID: rawCase.id)
        let evalCase = EvalTemplateExpander.expandCase(rawCase, context: context)
        let timeoutSec = evalCase.effectiveTimeoutSec(suiteDefault: suiteDefaultTimeout)

        let caseDir = outputDir
            .appendingPathComponent("cases", isDirectory: true)
            .appendingPathComponent(Self.sanitizeFilename(evalCase.id), isDirectory: true)
        try? FileManager.default.createDirectory(at: caseDir, withIntermediateDirectories: true)

        // 1. Reset environment cleanly between cases
        await session.resetForNextEvalCase()
        composerPanel.hide()
        try? await Task.sleep(nanoseconds: 300_000_000)

        // 2. Attach dedicated per-case TelemetryLogger
        let caseTelemetry = TelemetryLogger(
            config: config,
            directory: caseDir,
            enabledOverride: true,
            keepTextOverride: true
        )
        session.setTelemetry(caseTelemetry)

        // 3. Optional pre-action
        if let pre = evalCase.preAction {
            if let appName = pre.openApp, !appName.isEmpty {
                await Self.launchPreconditionApp(named: appName)
            }
            if let waitSec = pre.waitSec, waitSec > 0 {
                try? await Task.sleep(nanoseconds: UInt64(min(10.0, waitSec) * 1_000_000_000))
            }
        }

        let startedAt = Date()
        let initialFrontmost = SecureInputFocus.frontmostExternalApp().name
        var visitedApps: [String] = []
        if !initialFrontmost.isEmpty && initialFrontmost != "Unknown" {
            visitedApps.append(initialFrontmost)
        }

        var artifacts = EvalCaseArtifacts()
        if let telURL = caseTelemetry.fileURL {
            artifacts.telemetryPath = "cases/\(Self.sanitizeFilename(evalCase.id))/\(telURL.lastPathComponent)"
        }

        // 4. Capture before screenshot
        let beforeURL = caseDir.appendingPathComponent("before.png")
        if await Self.captureDisplayScreenshot(to: beforeURL) {
            artifacts.beforeScreenshot = "cases/\(Self.sanitizeFilename(evalCase.id))/before.png"
        }

        // 5. Wire tool & turn-completion observation hooks
        var toolCalls: [EvalToolCallRecord] = []
        session.onToolExecuted = { record in
            toolCalls.append(record)
            if let front = record.frontmostApp, !front.isEmpty, front != "Unknown" {
                if visitedApps.last?.caseInsensitiveCompare(front) != .orderedSame {
                    visitedApps.append(front)
                }
            }
        }

        let turnResult = await executePromptAndWait(prompt: evalCase.prompt, timeoutSec: timeoutSec)

        session.onToolExecuted = nil
        session.onTurnCompleted = nil

        // 6. Settle briefly so final UI / ink overlay frames render cleanly
        let settleSec = evalCase.postVerify?.waitSec ?? 0.5
        if settleSec > 0 {
            try? await Task.sleep(nanoseconds: UInt64(min(5.0, settleSec) * 1_000_000_000))
        }

        let finalFrontmost = SecureInputFocus.frontmostExternalApp().name
        if !finalFrontmost.isEmpty && finalFrontmost != "Unknown",
           visitedApps.last?.caseInsensitiveCompare(finalFrontmost) != .orderedSame {
            visitedApps.append(finalFrontmost)
        }

        // 7. Capture after screenshot (and overlay verification screenshot when shapes exist)
        let shapeSnapshots = state.drawnShapes.map(EvalShapeSnapshot.init(from:))
        let afterURL = caseDir.appendingPathComponent("after.png")
        if await Self.captureDisplayScreenshot(to: afterURL) {
            artifacts.afterScreenshot = "cases/\(Self.sanitizeFilename(evalCase.id))/after.png"
        }
        if !shapeSnapshots.isEmpty {
            let overlayURL = caseDir.appendingPathComponent("overlay.png")
            if await Self.captureDisplayScreenshot(to: overlayURL) {
                artifacts.overlayScreenshot = "cases/\(Self.sanitizeFilename(evalCase.id))/overlay.png"
            }
        }

        let postAXText: String? = nil
        let postOCRText: String? = nil

        let finishedAt = Date()
        let finalReply: String = {
            let candidate = turnResult.reply.trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidate.isEmpty { return candidate }
            return state.streamingAnswer.trimmingCharacters(in: .whitespacesAndNewlines)
        }()

        var trace = EvalCaseTrace(
            caseID: evalCase.id,
            caseName: evalCase.name,
            category: evalCase.category,
            expandedPrompt: evalCase.prompt,
            startedAt: startedAt,
            finishedAt: finishedAt,
            durationSec: max(0, finishedAt.timeIntervalSince(startedAt)),
            timedOut: turnResult.timedOut,
            initialFrontmostApp: initialFrontmost,
            finalFrontmostApp: finalFrontmost,
            visitedApps: visitedApps,
            toolCalls: toolCalls,
            finalReply: finalReply,
            error: turnResult.error,
            drawnShapes: shapeSnapshots,
            postAXText: postAXText,
            postOCRText: postOCRText,
            artifacts: artifacts
        )

        let traceURL = caseDir.appendingPathComponent("trace.json")
        trace.artifacts.tracePath = "cases/\(Self.sanitizeFilename(evalCase.id))/trace.json"
        if let traceData = try? EvalReportFormatter.encodeTraceJSON(trace) {
            try? traceData.write(to: traceURL, options: .atomic)
        }

        let preJudgeReport = EvalGrader.grade(evalCase: evalCase, trace: trace)
        let judgeResult: EvalJudgeResult?
        if options.enableJudge {
            judgeResult = await judge.evaluate(
                evalCase: evalCase,
                trace: trace,
                deterministicChecks: preJudgeReport.checks,
                reportRootDirectory: outputDir
            )
        } else {
            judgeResult = nil
        }

        return EvalGrader.grade(evalCase: evalCase, trace: trace, judge: judgeResult)
    }

    // MARK: - Safe Offline Dry-Run Mode

    /// Validates suite schema, placeholder expansion, local `draw_shape` rendering/state, deterministic grader,
    /// and report output without making external network calls or sending real messages.
    private func runDryRunCase(
        _ rawCase: EvalCase,
        runID: String,
        outputDir: URL
    ) async -> EvalCaseReport {
        let context = EvalTemplateExpander.makeContext(runID: runID, caseID: rawCase.id)
        let evalCase = EvalTemplateExpander.expandCase(rawCase, context: context)
        let caseDir = outputDir
            .appendingPathComponent("cases", isDirectory: true)
            .appendingPathComponent(Self.sanitizeFilename(evalCase.id), isDirectory: true)
        try? FileManager.default.createDirectory(at: caseDir, withIntermediateDirectories: true)

        state.resetCanvasAndTransientUI()
        let startedAt = Date()

        var simulatedTools: [EvalToolCallRecord] = []
        var visitedApps: [String] = []
        var finalFrontmost = "DryRun"
        var shapeSnapshots: [EvalShapeSnapshot] = []
        var postAXText: String? = nil

        if let mustApps = evalCase.assertions.mustVisitApps, !mustApps.isEmpty {
            visitedApps.append(contentsOf: mustApps)
            finalFrontmost = mustApps.last ?? finalFrontmost
        }
        if let finalApps = evalCase.assertions.expectedFinalFrontmostApps, let first = finalApps.first {
            finalFrontmost = first
            if !visitedApps.contains(first) { visitedApps.append(first) }
        }

        var toolIdx = 0
        for toolSpec in evalCase.assertions.mustCallTools ?? [] {
            let toolName = toolSpec.split(separator: "|").first.map(String.init) ?? toolSpec
            toolIdx += 1
            var recordedArgsJSON = "{\"dry_run\":true}"
            var recordedOK = true
            if toolName == "draw_shape" || toolName == "circle" || toolName == "box" || toolName == "rect" || toolName == "polyline" {
                let kind = evalCase.assertions.expectedShapeKinds?.first ?? "circle"
                let color = evalCase.assertions.expectedShapeColors?.first ?? "red"
                let dslLine: String
                if kind == "polyline" || kind == "polygon" {
                    dslLine = "polyline 576,450 720,315 864,450 \(color)\n"
                } else if kind == "rect" || kind == "box" {
                    dslLine = "box 520,350,920,550 \(color)\n"
                } else {
                    dslLine = "circle 720,450,120 \(color)\n"
                }
                var parser = DesktopCommandSyntax.ReplyStreamParser()
                let parsedItems = parser.feed(dslLine) + parser.finish()
                let overlay = DesktopDrawingOverlay(pictureSize: CGSize(width: 1440, height: 900))
                if case .command(let cmd) = parsedItems.first,
                   (try? overlay.apply(command: cmd, target: .desktop)) != nil {
                    if let encoded = try? JSONEncoder().encode(cmd),
                       let str = String(data: encoded, encoding: .utf8) {
                        recordedArgsJSON = str
                    }
                    let shapeKind = DrawnShapeKind.parse(kind) ?? .circle
                    let shapeColor = DrawnShapeColor.parse(color)
                    let shape: DrawnShape
                    if shapeKind == .polyline {
                        shape = DrawnShape(
                            kind: .polyline,
                            color: shapeColor,
                            points: [CGPoint(x: 576, y: 450), CGPoint(x: 720, y: 315), CGPoint(x: 864, y: 450)],
                            label: "Dry-Run"
                        )
                    } else if shapeKind == .rect {
                        shape = DrawnShape(
                            kind: .rect,
                            color: shapeColor,
                            rect: CGRect(x: 520, y: 350, width: 400, height: 200),
                            label: "Dry-Run"
                        )
                    } else {
                        shape = DrawnShape(
                            kind: .circle,
                            color: shapeColor,
                            center: CGPoint(x: 720, y: 450),
                            radius: 120,
                            label: "Dry-Run"
                        )
                    }
                    state.addShape(shape)
                    shapeSnapshots = state.drawnShapes.map(EvalShapeSnapshot.init(from:))
                } else {
                    recordedOK = false
                }
            }
            simulatedTools.append(EvalToolCallRecord(
                index: toolIdx,
                name: toolName,
                argumentsJSON: recordedArgsJSON,
                ok: recordedOK,
                durationMs: 1.0,
                frontmostApp: finalFrontmost
            ))
        }
        if let minCalls = evalCase.assertions.minToolCalls, simulatedTools.count < minCalls {
            while simulatedTools.count < minCalls {
                toolIdx += 1
                simulatedTools.append(EvalToolCallRecord(
                    index: toolIdx,
                    name: "inspect_ui",
                    argumentsJSON: "{\"dry_run\":true}",
                    ok: true,
                    durationMs: 1.0,
                    frontmostApp: finalFrontmost
                ))
            }
        }

        if let expectedScreen = evalCase.assertions.expectedScreenContains, !expectedScreen.isEmpty {
            postAXText = expectedScreen.joined(separator: "\n")
        }

        var replyParts = ["[DRY-RUN] Verified case \(evalCase.id)."]
        if let mustContain = evalCase.assertions.expectedReplyContains {
            replyParts.append(contentsOf: mustContain)
        }
        if let anyContain = evalCase.assertions.expectedReplyContainsAny?.first {
            replyParts.append(anyContain)
        }

        let finishedAt = Date()
        var trace = EvalCaseTrace(
            caseID: evalCase.id,
            caseName: evalCase.name,
            category: evalCase.category,
            expandedPrompt: evalCase.prompt,
            startedAt: startedAt,
            finishedAt: finishedAt,
            durationSec: max(0.001, finishedAt.timeIntervalSince(startedAt)),
            timedOut: false,
            initialFrontmostApp: "DryRun",
            finalFrontmostApp: finalFrontmost,
            visitedApps: visitedApps,
            toolCalls: simulatedTools,
            finalReply: replyParts.joined(separator: " "),
            error: nil,
            drawnShapes: shapeSnapshots,
            postAXText: postAXText,
            postOCRText: nil
        )
        let traceURL = caseDir.appendingPathComponent("trace.json")
        trace.artifacts.tracePath = "cases/\(Self.sanitizeFilename(evalCase.id))/trace.json"
        if let traceData = try? EvalReportFormatter.encodeTraceJSON(trace) {
            try? traceData.write(to: traceURL, options: .atomic)
        }

        state.resetCanvasAndTransientUI()

        let judgeResult: EvalJudgeResult? = options.enableJudge
            ? EvalJudgeResult(status: "skipped", summary: "Dry-run 模式跳过远程 VLM 裁判")
            : nil
        return EvalGrader.grade(evalCase: evalCase, trace: trace, judge: judgeResult)
    }

    // MARK: - Turn Waiter

    private struct TurnOutcome {
        let reply: String
        let error: String?
        let timedOut: Bool
    }

    private func executePromptAndWait(prompt: String, timeoutSec: Double) async -> TurnOutcome {
        await withCheckedContinuation { continuation in
            var resumed = false
            var timeoutTask: Task<Void, Never>?

            let finish: @MainActor (TurnOutcome) -> Void = { [weak self] outcome in
                guard !resumed else { return }
                resumed = true
                timeoutTask?.cancel()
                self?.session.onTurnCompleted = nil
                continuation.resume(returning: outcome)
            }

            session.onTurnCompleted = { reply, error in
                finish(TurnOutcome(reply: reply, error: error, timedOut: false))
            }

            timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSec * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.session.interrupt()
                let partialReply = self?.state.streamingAnswer ?? ""
                finish(TurnOutcome(
                    reply: partialReply,
                    error: "Case timed out after \(Int(timeoutSec.rounded()))s",
                    timedOut: true
                ))
            }

            session.submitTextPrompt(prompt)
        }
    }

    // MARK: - Screenshot, Pre-Action & Path Helpers

    private static func launchPreconditionApp(named appName: String) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                proc.arguments = ["-a", appName]
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                try? proc.run()
                proc.waitUntilExit()
                cont.resume()
            }
        }
    }

    private static func captureDisplayScreenshot(to url: URL) async -> Bool {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                proc.arguments = ["-x", "-D", "1", url.path]
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    cont.resume(returning: proc.terminationStatus == 0 && FileManager.default.fileExists(atPath: url.path))
                } catch {
                    cont.resume(returning: false)
                }
            }
        }
    }

    public static func resolveSuiteURL(path: String) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded)
        }
        let fm = FileManager.default
        let cwdCandidate = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent(expanded)
        if fm.fileExists(atPath: cwdCandidate.path) {
            return cwdCandidate
        }
        if let projectDir = Bundle.main.object(forInfoDictionaryKey: "CopilotSkydiveProjectDir") as? String,
           !projectDir.isEmpty {
            let projectCandidate = URL(fileURLWithPath: projectDir).appendingPathComponent(expanded)
            if fm.fileExists(atPath: projectCandidate.path) {
                return projectCandidate
            }
        }
        return cwdCandidate
    }

    public static func resolveOutputDirectory(customPath: String?, runID: String) -> URL {
        if let customPath, !customPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let expanded = (customPath as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        let desktop = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop/copilot-skydive-evals", isDirectory: true)
        return desktop.appendingPathComponent("run-\(runID)", isDirectory: true)
    }

    public static func makeRunID(date: Date = Date()) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd-HHmmss"
        return df.string(from: date)
    }

    private static func sanitizeFilename(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let mapped = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        return String(mapped)
    }

    private func log(_ msg: String) {
        let line = "[CopilotSkydive Eval] \(msg)\n"
        if let data = line.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }
}
