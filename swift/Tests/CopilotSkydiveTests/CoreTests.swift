import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

final class CoreTests: XCTestCase {
    func testEnvConfigDotEnvParsing() throws {
        let sample = """
        # Comment line
          # Indented comment

        PLAIN_KEY=hello_world
        DOUBLE_QUOTED="value with spaces"
        SINGLE_QUOTED='single quoted value'
        export EXPORTED_KEY=exported_val
        export EXPORTED_QUOTED="quoted export"
        OVERRIDE_ME=first
        OVERRIDE_ME=second
        EMPTY_VAL=
        INVALID_LINE_WITHOUT_EQUALS
        """

        let parsed = EnvConfig.parseDotEnv(sample)
        XCTAssertEqual(parsed["PLAIN_KEY"], "hello_world")
        XCTAssertEqual(parsed["DOUBLE_QUOTED"], "value with spaces")
        XCTAssertEqual(parsed["SINGLE_QUOTED"], "single quoted value")
        XCTAssertEqual(parsed["EXPORTED_KEY"], "exported_val")
        XCTAssertEqual(parsed["EXPORTED_QUOTED"], "quoted export")
        XCTAssertEqual(parsed["OVERRIDE_ME"], "second")
        XCTAssertEqual(parsed["EMPTY_VAL"], "")
        XCTAssertNil(parsed["INVALID_LINE_WITHOUT_EQUALS"])

        // Verify file priority overrides via EnvConfig.load(searchPaths:)
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-env-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let highPriority = tmpDir.appendingPathComponent("high.env")
        let lowPriority = tmpDir.appendingPathComponent("low.env")
        try "SKYDIVE_TEST_SHARED=from_high\nSKYDIVE_TEST_HIGH_ONLY=yes\n".write(to: highPriority, atomically: true, encoding: .utf8)
        try "SKYDIVE_TEST_SHARED=from_low\nSKYDIVE_TEST_LOW_ONLY=42\n".write(to: lowPriority, atomically: true, encoding: .utf8)

        let cfg = EnvConfig.load(searchPaths: [highPriority, lowPriority])
        XCTAssertEqual(cfg["SKYDIVE_TEST_SHARED"], "from_high")
        XCTAssertTrue(cfg.bool("SKYDIVE_TEST_HIGH_ONLY", default: false))
        XCTAssertEqual(cfg.int("SKYDIVE_TEST_LOW_ONLY", default: 0), 42)
    }

    func testDesktopActionsKeyChordParser() {
        let cmdShiftK = DesktopActions.parseChord("cmd+shift+k")
        XCTAssertEqual(cmdShiftK.keyCode, 40)
        XCTAssertEqual(cmdShiftK.keyCode, DesktopActions.virtualKeyCode(for: "k"))
        XCTAssertEqual(cmdShiftK.flags, [.maskCommand, .maskShift])

        let ret = DesktopActions.parseChord("return")
        XCTAssertEqual(ret.keyCode, 36)
        XCTAssertTrue(ret.flags.isEmpty)

        let esc = DesktopActions.parseChord("escape")
        XCTAssertEqual(esc.keyCode, 53)
        XCTAssertTrue(esc.flags.isEmpty)

        let optSpace = DesktopActions.parseChord("opt + space")
        XCTAssertEqual(optSpace.keyCode, 49)
        XCTAssertEqual(optSpace.flags, [.maskAlternate])
    }

    func testDisplayGeometryCoordinateMapping() {
        // Primary display at origin (0, 0)
        let primary = DisplayGeometry(
            displayID: 1,
            originX: 0,
            originY: 0,
            screenWidth: 1512,
            screenHeight: 982,
            imageWidth: 1280,
            imageHeight: 831
        )
        let pScreen = primary.toScreen(imgX: 640, imgY: 415.5)
        XCTAssertEqual(pScreen.x, 756.0, accuracy: 1e-6)
        XCTAssertEqual(pScreen.y, 491.0, accuracy: 1e-6)
        let pImg = primary.toImage(screenX: pScreen.x, screenY: pScreen.y)
        XCTAssertEqual(pImg.x, 640.0, accuracy: 1e-6)
        XCTAssertEqual(pImg.y, 415.5, accuracy: 1e-6)

        // Secondary display with non-zero multi-display offset (including negative Y)
        let secondary = DisplayGeometry(
            displayID: 2,
            originX: 1512,
            originY: -240,
            screenWidth: 2560,
            screenHeight: 1440,
            imageWidth: 1280,
            imageHeight: 720
        )
        XCTAssertEqual(secondary.screenRect, CGRect(x: 1512, y: -240, width: 2560, height: 1440))

        let topLeft = secondary.toScreen(imgX: 0, imgY: 0)
        XCTAssertEqual(topLeft.x, 1512.0, accuracy: 1e-6)
        XCTAssertEqual(topLeft.y, -240.0, accuracy: 1e-6)

        let sampleImg = CGPoint(x: 320.5, y: 540.25)
        let mappedScreen = secondary.toScreen(imgX: sampleImg.x, imgY: sampleImg.y)
        XCTAssertEqual(mappedScreen.x, 1512.0 + 641.0, accuracy: 1e-6)
        XCTAssertEqual(mappedScreen.y, -240.0 + 1080.5, accuracy: 1e-6)

        let roundTripped = secondary.toImage(screenX: mappedScreen.x, screenY: mappedScreen.y)
        XCTAssertEqual(roundTripped.x, sampleImg.x, accuracy: 1e-6)
        XCTAssertEqual(roundTripped.y, sampleImg.y, accuracy: 1e-6)
    }

    func testThumbnailMAD() {
        let base = [UInt8](repeating: 100, count: 32 * 20)
        XCTAssertEqual(ScreenCaptureManager.thumbnailMAD(base, base), 0.0, accuracy: 1e-9)

        let shifted = [UInt8](repeating: 115, count: 32 * 20)
        XCTAssertEqual(ScreenCaptureManager.thumbnailMAD(base, shifted), 15.0, accuracy: 1e-9)

        // Half pixels shifted by +10, half by -6 -> mean absolute difference = (10 + 6) / 2 = 8.0
        var mixed = [UInt8]()
        mixed.reserveCapacity(640)
        for i in 0..<640 {
            mixed.append(i % 2 == 0 ? 110 : 94)
        }
        XCTAssertEqual(ScreenCaptureManager.thumbnailMAD(base, mixed), 8.0, accuracy: 1e-9)

        // Empty or mismatched sizes return sentinel 255.0
        XCTAssertEqual(ScreenCaptureManager.thumbnailMAD([], []), 255.0, accuracy: 1e-9)
        XCTAssertEqual(ScreenCaptureManager.thumbnailMAD([1, 2], [1]), 255.0, accuracy: 1e-9)
    }

    func testScreenCaptureShouldReuseStreamRequiresSelfExclusion() {
        // Active stream on matching display WITH self excluded -> reuse
        XCTAssertTrue(
            ScreenCaptureManager.shouldReuseStream(
                hasStream: true,
                streamDisplayID: 1,
                targetDisplayID: 1,
                streamExcludedSelf: true
            )
        )
        // Stream initialized before floating panel appeared (self NOT excluded) -> must rebuild
        XCTAssertFalse(
            ScreenCaptureManager.shouldReuseStream(
                hasStream: true,
                streamDisplayID: 1,
                targetDisplayID: 1,
                streamExcludedSelf: false
            )
        )
        // Display switched -> must rebuild
        XCTAssertFalse(
            ScreenCaptureManager.shouldReuseStream(
                hasStream: true,
                streamDisplayID: 1,
                targetDisplayID: 2,
                streamExcludedSelf: true
            )
        )
        // No active stream -> cannot reuse
        XCTAssertFalse(
            ScreenCaptureManager.shouldReuseStream(
                hasStream: false,
                streamDisplayID: 1,
                targetDisplayID: 1,
                streamExcludedSelf: true
            )
        )
    }

    func testToolSchemasValidity() throws {
        let tools = ToolSchemas.realtimeTools()
        XCTAssertFalse(tools.isEmpty)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(tools))

        let jsonData = try JSONSerialization.data(withJSONObject: tools, options: [])
        XCTAssertGreaterThan(jsonData.count, 0)

        let decoded = try JSONSerialization.jsonObject(with: jsonData, options: []) as? [[String: Any]]
        XCTAssertEqual(decoded?.count, tools.count)

        let names = Set(tools.compactMap { $0["name"] as? String })
        let expectedCoreTools: Set<String> = [
            "inspect_ui",
            "click",
            "open_app",
            "show_card",
            "highlight",
            "read_memory",
            "patch_memory"
        ]
        XCTAssertTrue(
            expectedCoreTools.isSubset(of: names),
            "Missing expected core tools: \(expectedCoreTools.subtracting(names))"
        )

        for tool in tools {
            XCTAssertEqual(tool["type"] as? String, "function")
            XCTAssertNotNil(tool["name"] as? String)
            XCTAssertNotNil(tool["description"] as? String)
            let params = tool["parameters"] as? [String: Any]
            XCTAssertEqual(params?["type"] as? String, "object")
            XCTAssertNotNil(params?["properties"] as? [String: Any])
        }
    }

    func testParseDotEnvStripsInlineCommentsAndParsesRepoEnvExampleCleanly() throws {
        let sample = """
        # Full-line comment
        SKYDIVE_BACKEND=responses-direct          # inline comment after spaces
        SKYDIVE_RESPONSES_MODEL=gpt-4.1\t# inline comment after tab
        QUOTED_HASH="keep # inside double quotes"   # trailing comment
        SINGLE_HASH='#ff3b30' # trailing color comment
        URL_FRAGMENT=https://example.com/docs#section-1 # trailing url comment
        HEX_UNQUOTED=#00ff00
        COMMENT_ONLY=# empty value
        """
        let parsed = EnvConfig.parseDotEnv(sample)
        XCTAssertEqual(parsed["SKYDIVE_BACKEND"], "responses-direct")
        XCTAssertEqual(parsed["SKYDIVE_RESPONSES_MODEL"], "gpt-4.1")
        XCTAssertEqual(parsed["QUOTED_HASH"], "keep # inside double quotes")
        XCTAssertEqual(parsed["SINGLE_HASH"], "#ff3b30")
        XCTAssertEqual(parsed["URL_FRAGMENT"], "https://example.com/docs#section-1")
        XCTAssertEqual(parsed["HEX_UNQUOTED"], "#00ff00")
        XCTAssertEqual(parsed["COMMENT_ONLY"], "")

        // Verify the actual repository `.env.example` resolves cleanly to `responses-direct` + `gpt-4.1`.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let envExampleURL = repoRoot.appendingPathComponent(".env.example")
        let envExampleContent = try String(contentsOf: envExampleURL, encoding: .utf8)
        let exampleParsed = EnvConfig.parseDotEnv(envExampleContent)
        let cfg = EnvConfig(values: exampleParsed)
        XCTAssertEqual(cfg.backend, "responses-direct")
        XCTAssertTrue(cfg.isResponsesDirectBackend)
        XCTAssertEqual(cfg.responsesModel, "gpt-4.1")
        XCTAssertNil(exampleParsed["SKYDIVE_MAX_WIDTH"])
        XCTAssertNil(exampleParsed["SKYDIVE_KEEP_SCREENSHOTS"])
        XCTAssertNil(exampleParsed["SKYDIVE_REASONING_EFFORT"])
    }
}
