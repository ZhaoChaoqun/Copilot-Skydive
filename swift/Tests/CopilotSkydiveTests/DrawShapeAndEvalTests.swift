import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

private actor EvalMockTransport: RealtimeTransport {
    var isConnected = false
    var eventHandler: (@Sendable (RealtimeEvent) -> Void)?
    var toolOutputs: [(callID: String, outputJSON: String)] = []
    var disconnectCount = 0
    var createResponseCount = 0

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) {
        eventHandler = handler
    }

    func connect() async throws { isConnected = true }
    func disconnect() async {
        isConnected = false
        disconnectCount += 1
    }
    func connected() async -> Bool { isConnected }
    func appendAudioPCM16(_ pcmData: Data) async {}
    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {}
    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func sendToolOutput(callID: String, outputJSON: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        toolOutputs.append((callID, outputJSON))
    }
    func createResponse() async throws { createResponseCount += 1 }
    func cancelResponse() async {}
}

final class DrawShapeAndEvalTests: XCTestCase {

    // MARK: - Shape Models, Color Matching & Geometry Resolution

    func testDrawnShapeKindAndColorParsingAndMatching() {
        XCTAssertEqual(DrawnShapeKind.parse("circle"), .circle)
        XCTAssertEqual(DrawnShapeKind.parse("圆形"), .circle)
        XCTAssertEqual(DrawnShapeKind.parse("rectangle"), .rect)
        XCTAssertEqual(DrawnShapeKind.parse("矩形"), .rect)
        XCTAssertEqual(DrawnShapeKind.parse("箭头"), .arrow)
        XCTAssertEqual(DrawnShapeKind.parse("segment"), .line)
        XCTAssertNil(DrawnShapeKind.parse("triangle"))

        let red = DrawnShapeColor.parse("红色")
        let hexRed = DrawnShapeColor.parse("#FF3B30")
        let blue = DrawnShapeColor.parse("blue")
        XCTAssertEqual(red.name, "red")
        XCTAssertTrue(hexRed.matches(expected: "red"))
        XCTAssertTrue(hexRed.matches(expected: "红色"))
        XCTAssertFalse(blue.matches(expected: "red"))
    }

    func testShapeGeometryResolverHandlesNormalizedImageAndScreenCoordinates() throws {
        let geo = DisplayGeometry(
            displayID: 1,
            originX: 100,
            originY: 50,
            screenWidth: 1600,
            screenHeight: 1000,
            imageWidth: 800,
            imageHeight: 500
        )

        // Default center circle in red
        let defaultCircle = try ShapeGeometryResolver.resolve(
            args: ["shape": "circle", "color": "red", "label": "Center"],
            geometry: geo
        ).get()
        XCTAssertEqual(defaultCircle.kind, .circle)
        XCTAssertEqual(defaultCircle.color.name, "red")
        XCTAssertEqual(defaultCircle.center?.x ?? -1, 900, accuracy: 0.5)
        XCTAssertEqual(defaultCircle.center?.y ?? -1, 550, accuracy: 0.5)
        XCTAssertEqual(defaultCircle.radius ?? -1, 160, accuracy: 0.5)
        XCTAssertEqual(defaultCircle.label, "Center")

        // Image pixel rect (explicit coordinate_space="image")
        let imageRect = try ShapeGeometryResolver.resolve(
            args: [
                "shape": "rect",
                "color": "#00FF00",
                "coordinate_space": "image",
                "x": 100,
                "y": 50,
                "width": 200,
                "height": 100
            ],
            geometry: geo
        ).get()
        XCTAssertEqual(imageRect.kind, .rect)
        XCTAssertEqual(imageRect.rect?.origin.x ?? -1, 300, accuracy: 0.5)
        XCTAssertEqual(imageRect.rect?.origin.y ?? -1, 150, accuracy: 0.5)
        XCTAssertEqual(imageRect.rect?.width ?? -1, 400, accuracy: 0.5)
        XCTAssertEqual(imageRect.rect?.height ?? -1, 200, accuracy: 0.5)

        // Normalized arrow
        let arrow = try ShapeGeometryResolver.resolve(
            args: [
                "shape": "arrow",
                "color": "cyan",
                "x1": 0.25,
                "y1": 0.20,
                "x2": 0.75,
                "y2": 0.80,
                "line_width": 6
            ],
            geometry: geo
        ).get()
        XCTAssertEqual(arrow.kind, .arrow)
        XCTAssertEqual(arrow.startPoint?.x ?? -1, 500, accuracy: 0.5)
        XCTAssertEqual(arrow.startPoint?.y ?? -1, 250, accuracy: 0.5)
        XCTAssertEqual(arrow.endPoint?.x ?? -1, 1300, accuracy: 0.5)
        XCTAssertEqual(arrow.endPoint?.y ?? -1, 850, accuracy: 0.5)
        XCTAssertEqual(arrow.lineWidth, 6, accuracy: 0.1)

        // Unsupported shape kind should fail cleanly
        let badShape = ShapeGeometryResolver.resolve(args: ["shape": "hexagon"], geometry: geo)
        if case .success = badShape {
            XCTFail("Unsupported shape kind should return an error")
        }
    }

    @MainActor
    func testCanvasGeometryModelAlignsCGPointsToLocalOverlay() {
        // Primary display 1600x1000, secondary panel offset at x=100, AppKit y=0, height=1000
        let model = CanvasGeometryModel(
            panelFrame: CGRect(x: 100, y: 0, width: 1600, height: 1000),
            primaryScreenHeight: 1000
        )
        let localPt = model.localPoint(fromCG: CGPoint(x: 900, y: 550))
        XCTAssertEqual(localPt.x, 800, accuracy: 0.5)
        XCTAssertEqual(localPt.y, 550, accuracy: 0.5)

        let localRect = model.localRect(fromCG: CGRect(x: 300, y: 150, width: 400, height: 200))
        XCTAssertEqual(localRect.origin.x, 200, accuracy: 0.5)
        XCTAssertEqual(localRect.origin.y, 150, accuracy: 0.5)
        XCTAssertEqual(localRect.width, 400, accuracy: 0.5)
        XCTAssertEqual(localRect.height, 200, accuracy: 0.5)
    }

    func testToolSchemasIncludeDrawShapeAndClearShapes() {
        let defs = ToolSchemas.realtimeTools()
        let names = Set(defs.compactMap { $0["name"] as? String })
        XCTAssertTrue(names.contains("draw_shape"))
        XCTAssertTrue(names.contains("clear_shapes"))
    }

    @MainActor
    func testAgentSessionExecutesDrawShapeClearShapesAndFiresEvalHooks() async throws {
        let state = AppState()
        let transport = EvalMockTransport()
        let telemetry = TelemetryLogger(config: EnvConfig(values: [:]), enabledOverride: false)
        let session = AgentSession(
            state: state,
            config: EnvConfig(values: [:]),
            realtime: transport,
            telemetry: telemetry,
            captureFrameHook: { _ in nil }
        )

        var recordedTools: [EvalToolCallRecord] = []
        var completedReply: String?
        var completedError: String?
        session.onToolExecuted = { record in
            recordedTools.append(record)
        }
        session.onTurnCompleted = { (reply: String, err: String?) in
            completedReply = reply
            completedError = err
        }

        session.submitTextPrompt("在屏幕中央画一个红色圆")
        // Allow async submitTextPrompt task to settle
        try await Task.sleep(nanoseconds: 150_000_000)

        session.dispatchEventForTesting(.functionCall(
            callID: "call_draw_1",
            name: "draw_shape",
            argumentsJSON: "{\"shape\":\"circle\",\"color\":\"red\",\"position\":\"center\",\"label\":\"Eval Circle\"}"
        ))
        try await Task.sleep(nanoseconds: 120_000_000)

        XCTAssertEqual(state.drawnShapes.count, 1)
        XCTAssertEqual(state.drawnShapes.first?.kind, .circle)
        XCTAssertEqual(state.drawnShapes.first?.color.name, "red")
        XCTAssertEqual(state.drawnShapes.first?.label, "Eval Circle")
        XCTAssertEqual(recordedTools.count, 1)
        XCTAssertEqual(recordedTools.first?.name, "draw_shape")
        XCTAssertEqual(recordedTools.first?.ok, true)

        session.dispatchEventForTesting(.assistantTextDone("已在屏幕中央绘制红色圆。"))
        session.dispatchEventForTesting(.responseDone)
        // Tool queue created a follow-up response, now emit final done
        try await Task.sleep(nanoseconds: 80_000_000)
        session.dispatchEventForTesting(.responseDone)

        XCTAssertEqual(completedReply, "已在屏幕中央绘制红色圆。")
        XCTAssertNil(completedError)

        // Reset between cases clears canvas and disconnects transport
        await session.resetForNextEvalCase()
        XCTAssertTrue(state.drawnShapes.isEmpty)
        XCTAssertTrue(state.pinnedCards.isEmpty)
        XCTAssertTrue(state.highlights.isEmpty)
        let disconnects = await transport.disconnectCount
        XCTAssertGreaterThanOrEqual(disconnects, 1)
    }

    // MARK: - CLI Options & Template Expansion

    func testEvalCLIOptionsParsing() {
        XCTAssertNil(EvalCLIOptions.parse(arguments: ["CopilotSkydive", "--demo-ui"]))

        let parsed = EvalCLIOptions.parse(arguments: [
            "CopilotSkydive",
            "--eval", "evals/core_cases.json",
            "--eval-out", "/tmp/eval-out",
            "--case", "teams-calendar-thursday,screen-draw-red-circle",
            "--case", "textedit-new-note",
            "--no-video",
            "--judge",
            "--eval-dry-run"
        ])
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.suitePath, "evals/core_cases.json")
        XCTAssertEqual(parsed?.outputDir, "/tmp/eval-out")
        XCTAssertEqual(parsed?.caseIDs, ["teams-calendar-thursday", "screen-draw-red-circle", "textedit-new-note"])
        XCTAssertEqual(parsed?.recordVideo, false)
        XCTAssertEqual(parsed?.enableJudge, true)
        XCTAssertEqual(parsed?.dryRun, true)
    }

    func testTemplateExpanderReplacesPlaceholdersInPromptAndAssertions() {
        let fixedDate = Date(timeIntervalSince1970: 1_760_000_000) // deterministic UTC timestamp
        let ctx = EvalTemplateExpander.makeContext(
            date: fixedDate,
            runID: "run-001",
            caseID: "teams-self-message",
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        let rawCase = EvalCase(
            id: "teams-self-message",
            name: "Self msg",
            prompt: "发送 auto-test-{{timestamp}} ({{case_id}} / {{run_id}})",
            assertions: EvalAssertions(
                expectedReplyContains: ["auto-test-{{timestamp}}"],
                expectedScreenContains: ["auto-test-{{timestamp}}"]
            )
        )
        let expanded = EvalTemplateExpander.expandCase(rawCase, context: ctx)
        let ts = ctx["timestamp"]!
        XCTAssertFalse(expanded.prompt.contains("{{timestamp}}"))
        XCTAssertTrue(expanded.prompt.contains("auto-test-\(ts)"))
        XCTAssertTrue(expanded.prompt.contains("teams-self-message"))
        XCTAssertEqual(expanded.assertions.expectedScreenContains, ["auto-test-\(ts)"])
        XCTAssertEqual(expanded.assertions.expectedReplyContains, ["auto-test-\(ts)"])
    }

    // MARK: - Core Suite JSON Integrity

    func testCoreCasesSuiteDecodesAllFourCoreScenarios() throws {
        // Locate repository root relative to this test file: swift/Tests/CopilotSkydiveTests/DrawShapeAndEvalTests.swift
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // CopilotSkydiveTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // swift
            .deletingLastPathComponent() // repo root
        let suiteURL = repoRoot.appendingPathComponent("evals/core_cases.json")
        let suite = try EvalSuite.load(from: suiteURL)

        XCTAssertEqual(suite.cases.count, 4)
        let ids = suite.cases.map(\.id)
        XCTAssertEqual(ids, [
            "teams-calendar-thursday",
            "teams-self-message",
            "screen-draw-red-circle",
            "textedit-new-note"
        ])

        // Verify Case 1 forbids Apple Calendar & requires Teams
        let c1 = suite.cases[0]
        XCTAssertEqual(c1.assertions.mustVisitApps, ["Microsoft Teams"])
        XCTAssertEqual(c1.assertions.forbidApps, ["Calendar"])

        // Verify Case 2 uses {{timestamp}} placeholder & self-only target + AX/OCR readback
        let c2 = suite.cases[1]
        XCTAssertTrue(c2.prompt.contains("{{timestamp}}"))
        XCTAssertTrue(c2.prompt.contains("Ethan Zhao"))
        XCTAssertEqual(c2.postVerify?.readbackAXOCR, true)
        XCTAssertEqual(c2.assertions.expectedScreenContains, ["auto-test-{{timestamp}}"])

        // Verify Case 3 asserts draw_shape + circle + red
        let c3 = suite.cases[2]
        XCTAssertEqual(c3.assertions.mustCallTools, ["draw_shape"])
        XCTAssertEqual(c3.assertions.expectedShapeKinds, ["circle"])
        XCTAssertEqual(c3.assertions.expectedShapeColors, ["red"])

        // Verify Case 4 asserts TextEdit + readback
        let c4 = suite.cases[3]
        XCTAssertEqual(c4.assertions.mustVisitApps, ["TextEdit"])
        XCTAssertEqual(c4.assertions.expectedFinalFrontmostApps, ["TextEdit"])
        XCTAssertEqual(c4.postVerify?.readbackAXOCR, true)
    }

    // MARK: - Deterministic Grader & Report Formatter

    func testGraderHandlesBilingualAppsForbidAppsShapesAndReadback() {
        let now = Date()

        // 1. Teams calendar: fails when switching to localized Chinese Apple Calendar ("日历")
        let teamsCase = EvalCase(
            id: "teams-cal",
            name: "Teams Calendar",
            prompt: "查看 Teams 周四会议",
            assertions: EvalAssertions(
                mustVisitApps: ["Microsoft Teams"],
                forbidApps: ["Calendar"],
                minToolCalls: 1,
                maxNoEffectClicks: 1
            )
        )
        let badCalTrace = EvalCaseTrace(
            caseID: "teams-cal",
            caseName: "Teams Calendar",
            expandedPrompt: teamsCase.prompt,
            startedAt: now,
            finishedAt: now.addingTimeInterval(8.0),
            durationSec: 8.0,
            initialFrontmostApp: "Microsoft Teams",
            finalFrontmostApp: "日历",
            visitedApps: ["Microsoft Teams", "日历"],
            toolCalls: [
                EvalToolCallRecord(index: 1, name: "click", ok: true, noEffect: false, frontmostApp: "日历")
            ],
            finalReply: "周四没有会议。"
        )
        let badCalReport = EvalGrader.grade(evalCase: teamsCase, trace: badCalTrace)
        XCTAssertFalse(badCalReport.deterministicPassed)
        XCTAssertTrue(badCalReport.checks.contains { $0.rule == "forbid_app:Calendar" && !$0.passed })

        // 2. Screen drawing: passes when red circle is present, fails when blue rect
        let drawCase = EvalCase(
            id: "draw-red-circle",
            name: "Draw Red Circle",
            prompt: "画红圆",
            assertions: EvalAssertions(
                mustCallTools: ["draw_shape"],
                expectedShapeKinds: ["circle"],
                expectedShapeColors: ["red"],
                minShapeCount: 1
            )
        )
        let goodDrawTrace = EvalCaseTrace(
            caseID: "draw-red-circle",
            caseName: "Draw Red Circle",
            expandedPrompt: drawCase.prompt,
            startedAt: now,
            finishedAt: now.addingTimeInterval(3.2),
            durationSec: 3.2,
            initialFrontmostApp: "Finder",
            finalFrontmostApp: "Finder",
            visitedApps: ["Finder"],
            toolCalls: [
                EvalToolCallRecord(index: 1, name: "draw_shape", ok: true, frontmostApp: "Finder")
            ],
            finalReply: "已在屏幕中央画出红色的圆。",
            drawnShapes: [
                EvalShapeSnapshot(kind: "circle", colorName: "#FF3B30", red: 1.0, green: 0.23, blue: 0.19, label: "Eval Circle")
            ]
        )
        let goodDrawReport = EvalGrader.grade(evalCase: drawCase, trace: goodDrawTrace)
        XCTAssertTrue(goodDrawReport.deterministicPassed)
        XCTAssertTrue(goodDrawReport.overallPassed)

        // 3. TextEdit cross-app with localized Chinese "文本编辑" + AX/OCR readback
        let textEditCase = EvalCase(
            id: "textedit-note",
            name: "TextEdit Note",
            prompt: "TextEdit 输入测试文本",
            assertions: EvalAssertions(
                mustVisitApps: ["TextEdit"],
                expectedFinalFrontmostApps: ["TextEdit"],
                mustCallTools: ["open_app", "type_text"],
                expectedScreenContains: ["Copilot Skydive Eval 2026"]
            )
        )
        let goodTextEditTrace = EvalCaseTrace(
            caseID: "textedit-note",
            caseName: "TextEdit Note",
            expandedPrompt: textEditCase.prompt,
            startedAt: now,
            finishedAt: now.addingTimeInterval(11.4),
            durationSec: 11.4,
            initialFrontmostApp: "Finder",
            finalFrontmostApp: "文本编辑",
            visitedApps: ["Finder", "文本编辑"],
            toolCalls: [
                EvalToolCallRecord(index: 1, name: "open_app", argumentsJSON: "{\"name\":\"TextEdit\"}", ok: true, frontmostApp: "文本编辑"),
                EvalToolCallRecord(index: 2, name: "type_text", ok: true, frontmostApp: "文本编辑")
            ],
            finalReply: "已在 TextEdit 中输入文本并确认显示。",
            postAXText: "未命名\nCopilot Skydive Eval 2026"
        )
        let goodTextEditReport = EvalGrader.grade(evalCase: textEditCase, trace: goodTextEditTrace)
        XCTAssertTrue(goodTextEditReport.deterministicPassed)

        // 4. Report formatting & JSON round-trip
        let suiteReport = EvalSuiteReport(
            runID: "20260401-120000",
            suiteName: "unit-test-suite",
            startedAt: now,
            finishedAt: now.addingTimeInterval(25.0),
            outputDirectory: "/tmp/eval-report-test",
            cases: [badCalReport, goodDrawReport, goodTextEditReport]
        )
        XCTAssertEqual(suiteReport.totalCases, 3)
        XCTAssertEqual(suiteReport.passedCases, 2)
        XCTAssertEqual(suiteReport.failedCases, 1)

        let md = EvalReportFormatter.formatMarkdown(suiteReport)
        XCTAssertTrue(md.contains("Copilot Skydive 自动化场景回归报告"))
        XCTAssertTrue(md.contains("`draw-red-circle`"))
        XCTAssertTrue(md.contains("`teams-cal`"))
        XCTAssertTrue(md.contains("2/3"))

        let jsonData = try! EvalReportFormatter.encodeJSON(suiteReport)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try! decoder.decode(EvalSuiteReport.self, from: jsonData)
        XCTAssertEqual(decoded.suiteName, suiteReport.suiteName)
        XCTAssertEqual(decoded.passedCases, 2)
        XCTAssertEqual(decoded.cases.count, 3)
    }

    // MARK: - VLM Judge Parsing & Graceful Skip

    func testEvalJudgeResponseParsingAndUnconfiguredGracefulSkip() async {
        let model = EvalJudge.resolveModel(config: EnvConfig(values: [
            "SKYDIVE_TERRA_MODEL": "gpt-6.1-terra-custom"
        ]))
        XCTAssertEqual(model, "gpt-6.1-terra-custom")

        let defaultModel = EvalJudge.resolveModel(config: EnvConfig(values: [:]))
        XCTAssertEqual(defaultModel, "gpt-6.1-terra")

        let explicitModel = EvalJudge.resolveModel(config: EnvConfig(values: [
            "SKYDIVE_EVAL_JUDGE_MODEL": "gpt-5.4",
            "SKYDIVE_TERRA_MODEL": "gpt-6.1-terra-custom"
        ]))
        XCTAssertEqual(explicitModel, "gpt-5.4")

        let fencedPass = """
        ```json
        {"pass": true, "root_cause": "none", "summary": "红圆已准确绘制在屏幕中央"}
        ```
        """
        let passResult = EvalJudge.parseJudgeResponse(fencedPass, model: "gpt-5.4")
        XCTAssertEqual(passResult.status, "evaluated")
        XCTAssertEqual(passResult.passed, true)
        XCTAssertEqual(passResult.rootCause, EvalJudgeRootCause.none)

        let failResult = EvalJudge.parseJudgeResponse(
            "{\"pass\": false, \"root_cause\": \"wrong_app\", \"summary\": \"误切到了苹果日历\"}",
            model: "gpt-5.4"
        )
        XCTAssertEqual(failResult.status, "evaluated")
        XCTAssertEqual(failResult.passed, false)
        XCTAssertEqual(failResult.rootCause, .wrongApp)

        // When no Azure/OpenAI credentials exist, judge skips gracefully without error
        let judge = EvalJudge(config: EnvConfig(values: [:]))
        let dummyCase = EvalCase(id: "c1", name: "Test", prompt: "test")
        let dummyTrace = EvalCaseTrace(
            caseID: "c1",
            caseName: "Test",
            expandedPrompt: "test",
            startedAt: Date(),
            finishedAt: Date(),
            durationSec: 1.0,
            initialFrontmostApp: "Finder",
            finalFrontmostApp: "Finder",
            visitedApps: ["Finder"],
            toolCalls: [],
            finalReply: "ok"
        )
        let skipped = await judge.evaluate(
            evalCase: dummyCase,
            trace: dummyTrace,
            deterministicChecks: [],
            reportRootDirectory: URL(fileURLWithPath: "/tmp")
        )
        XCTAssertEqual(skipped.status, "skipped")
        XCTAssertNil(skipped.passed)
    }

    // MARK: - Polyline Shape & Eval Storage Isolation

    @MainActor
    func testDrawShapePolylineResolutionAndShapeCap64() {
        let geo = DisplayGeometry(
            displayID: 1,
            originX: 0,
            originY: 0,
            screenWidth: 1440,
            screenHeight: 900,
            imageWidth: 1440,
            imageHeight: 900
        )
        XCTAssertEqual(DrawnShapeKind.parse("polyline"), .polyline)
        XCTAssertEqual(DrawnShapeKind.parse("polygon"), .polyline)
        let maxShapes = AppState.maxDrawnShapes
        XCTAssertEqual(maxShapes, 64)

        let res = ShapeGeometryResolver.resolve(
            args: [
                "shape": "polygon",
                "points": "0.25,0.5;0.5,0.25;0.75,0.5",
                "color": "pink",
                "fill_opacity": 0.25,
                "label": "花瓣"
            ],
            geometry: geo
        )
        guard case .success(let shape) = res else {
            return XCTFail("Expected polyline resolution success, got \(res)")
        }
        XCTAssertEqual(shape.kind, .polyline)
        XCTAssertTrue(shape.closed, "polygon alias should default closed=true")
        XCTAssertEqual(shape.points?.count, 3)
        XCTAssertEqual(shape.points?[0].x ?? 0, 360, accuracy: 0.5)
        XCTAssertEqual(shape.points?[1].y ?? 0, 225, accuracy: 0.5)
        XCTAssertEqual(shape.label, "花瓣")

        // Reject single-point polyline
        let bad = ShapeGeometryResolver.resolve(
            args: ["shape": "polyline", "points": "0.5,0.5"],
            geometry: geo
        )
        if case .success = bad {
            XCTFail("Polyline with <2 points must fail")
        }
    }

    func testEvalRunnerRejectsProductionStorageAndIsolatesLiveRuns() throws {
        let isolated = try EvalRunner.makeIsolatedStorage(runID: "unit-isolation")
        defer { isolated.cleanup() }

        XCTAssertNoThrow(
            try EvalRunner.assertIsolatedStorage(
                taskStore: isolated.taskStore,
                vfsMemory: isolated.vfsMemory,
                config: EnvConfig(values: [:])
            )
        )

        // Default VFSMemoryStore pointing at `~/.copilot-skydive/vfs` MUST be rejected.
        let prodVFS = VFSMemoryStore()
        XCTAssertThrowsError(
            try EvalRunner.assertIsolatedStorage(
                taskStore: isolated.taskStore,
                vfsMemory: prodVFS,
                config: EnvConfig(values: [:])
            )
        ) { error in
            guard case EvalRunnerError.unisolatedProductionStorage = error else {
                return XCTFail("Expected EvalRunnerError.unisolatedProductionStorage, got \(error)")
            }
        }

        // TaskStore pointing at configured production DB path MUST be rejected.
        let fakeProdDB = FileManager.default.temporaryDirectory
            .appendingPathComponent("copilot-skydive-fake-prod-\(UUID().uuidString)/primary.sqlite3")
        let fakeProdStore = try TaskStore(path: fakeProdDB)
        defer {
            fakeProdStore.close()
            try? FileManager.default.removeItem(at: fakeProdDB.deletingLastPathComponent())
        }
        let cfgWithProdDB = EnvConfig(values: ["SKYDIVE_DB_PATH": fakeProdDB.path])
        XCTAssertThrowsError(
            try EvalRunner.assertIsolatedStorage(
                taskStore: fakeProdStore,
                vfsMemory: isolated.vfsMemory,
                config: cfgWithProdDB
            )
        ) { error in
            guard case EvalRunnerError.unisolatedProductionStorage = error else {
                return XCTFail("Expected EvalRunnerError.unisolatedProductionStorage, got \(error)")
            }
        }
    }
}
