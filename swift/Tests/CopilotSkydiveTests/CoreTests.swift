import AppKit
import CoreGraphics
import Foundation
import ImageIO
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

    func testDesktopTextKeyChordParser() throws {
        let cmdShiftK = try DesktopText.Layout.parseChord("cmd+shift+k")
        XCTAssertEqual(cmdShiftK.key?.keyCode, 40)
        XCTAssertEqual(cmdShiftK.key?.keyCode, DesktopText.Layout.resolveKey("k")?.keyCode)
        XCTAssertEqual(cmdShiftK.modifierFlags, [.maskCommand, .maskShift])

        let ret = try DesktopText.Layout.parseChord("return")
        XCTAssertEqual(ret.key?.keyCode, 36)
        XCTAssertTrue(ret.modifierFlags.isEmpty)

        let esc = try DesktopText.Layout.parseChord("escape")
        XCTAssertEqual(esc.key?.keyCode, 53)
        XCTAssertTrue(esc.modifierFlags.isEmpty)

        let optSpace = try DesktopText.Layout.parseChord("opt + space")
        XCTAssertEqual(optSpace.key?.keyCode, 49)
        XCTAssertEqual(optSpace.modifierFlags, [.maskAlternate])

        let fnF11 = try DesktopText.Layout.parseChord("fn+f11")
        XCTAssertEqual(fnF11.key?.keyCode, 103)
        XCTAssertTrue(fnF11.modifierFlags.contains(.maskSecondaryFn))

        let globeF11 = try DesktopText.Layout.parseChord("globe+f11")
        XCTAssertEqual(globeF11.key?.keyCode, 103)
        XCTAssertTrue(globeF11.modifierFlags.contains(.maskSecondaryFn))

        // Named punctuation & standalone modifiers aligned with original ChatGPT Skydive
        XCTAssertEqual(DesktopText.Layout.resolveKey("left_bracket")?.keyCode, 33)
        XCTAssertEqual(DesktopText.Layout.resolveKey("right_bracket")?.keyCode, 30)
        XCTAssertEqual(DesktopText.Layout.resolveKey("semicolon")?.keyCode, 41)
        XCTAssertEqual(DesktopText.Layout.resolveKey("grave")?.keyCode, 50)
        XCTAssertEqual(DesktopText.Layout.resolveKey("right_cmd")?.isModifier, true)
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

    func testSkydiveSystemPromptAnd33CommandAlignment() {
        let prompt = SkydiveSystemPrompt.buildSessionPrompt()
        XCTAssertFalse(prompt.isEmpty)
        XCTAssertTrue(prompt.contains("33-command desktop protocol"))
        XCTAssertTrue(prompt.contains("Drawing sizes use picture pixels"))
        XCTAssertTrue(prompt.contains("*** Begin Patch"))

        XCTAssertEqual(SkydiveAppEvent.Command.Kind.allCases.count, 33)
        XCTAssertEqual(DesktopSession.supportedCommandKinds.count, 33)
        XCTAssertEqual(SymbolicHotKey.allCases.count, 34)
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
        XCTAssertEqual(cfg.responsesModel, "gpt-4.1")
        XCTAssertNil(exampleParsed["SKYDIVE_MAX_WIDTH"])
        XCTAssertNil(exampleParsed["SKYDIVE_KEEP_SCREENSHOTS"])
        XCTAssertNil(exampleParsed["SKYDIVE_REASONING_EFFORT"])
        XCTAssertNil(exampleParsed["SKYDIVE_COMMAND_PROTOCOL"])
        XCTAssertNil(exampleParsed["SKYDIVE_REALTIME_URL"])
    }

    // MARK: - A3: SCContentFilter Cache, 15fps SCStream & Single-Pass Crosshair Encoding

    func testDisplayContentFilterCacheReuseDisplaySwitchAndScreenParametersInvalidation() async throws {
        let center = NotificationCenter()
        let cache = DisplayContentFilterCache<String>(notificationCenter: center)
        var buildCount = 0

        // 1. Initial lookup misses and builds once
        let r1 = try await cache.getOrBuild(for: 101) {
            buildCount += 1
            return (entry: "filter-101-v\(buildCount)", excludedSelf: true)
        }
        XCTAssertFalse(r1.fromCache)
        XCTAssertEqual(r1.entry, "filter-101-v1")
        XCTAssertEqual(buildCount, 1)

        // 2. Repeated lookup on same display hits cache with 0 extra builds
        let r2 = try await cache.getOrBuild(for: 101) {
            buildCount += 1
            return (entry: "should-not-run", excludedSelf: true)
        }
        XCTAssertTrue(r2.fromCache)
        XCTAssertEqual(r2.entry, "filter-101-v1")
        XCTAssertEqual(buildCount, 1)

        // 3. Switching target display invalidates & rebuilds for the new display
        let r3 = try await cache.getOrBuild(for: 202) {
            buildCount += 1
            return (entry: "filter-202-v\(buildCount)", excludedSelf: true)
        }
        XCTAssertFalse(r3.fromCache)
        XCTAssertEqual(r3.entry, "filter-202-v2")
        XCTAssertEqual(cache.currentCachedDisplayID, 202)
        XCTAssertEqual(buildCount, 2)

        // 4. NSApplication.didChangeScreenParametersNotification invalidates cache automatically
        center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        XCTAssertNil(cache.currentCachedDisplayID)
        let r4 = try await cache.getOrBuild(for: 202) {
            buildCount += 1
            return (entry: "filter-202-v\(buildCount)", excludedSelf: true)
        }
        XCTAssertFalse(r4.fromCache)
        XCTAssertEqual(r4.entry, "filter-202-v3")
        XCTAssertEqual(buildCount, 3)

        // 5. Entry with excludedSelf == false is NOT blindly reused on subsequent lookups
        _ = try await cache.getOrBuild(for: 303) {
            buildCount += 1
            return (entry: "unexcluded", excludedSelf: false)
        }
        XCTAssertNil(cache.entry(for: 303))
    }

    func testScreenCaptureDefaultFrameRateIs15FPS() {
        XCTAssertEqual(ScreenCaptureManager.defaultStreamFrameRate, 15)
        XCTAssertEqual(ScreenCaptureManager.shared.currentDesiredFrameRate, 15)
    }

    func testFusedSinglePassCrosshairEncodingAndCleanCGImagePreservation() throws {
        // Build a 1600x900 solid white CGImage (no prior JPEG encoding!)
        let width = 1600
        let height = 900
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: bitmapInfo
        ))
        ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let rawImage = try XCTUnwrap(ctx.makeImage())

        // 1. Direct single-pass downscale (1600 -> 1024) + crosshair + single JPEG encode
        let singlePassJPEG = try XCTUnwrap(
            PointerMarkerAnnotator.annotateAndEncodeSinglePass(
                cgImage: rawImage,
                imagePoint: CGPoint(x: 800, y: 450),
                maxWidth: 1024,
                jpegQuality: 0.78
            )
        )
        XCTAssertEqual(singlePassJPEG[0], 0xFF)
        XCTAssertEqual(singlePassJPEG[1], 0xD8)

        let source = try XCTUnwrap(CGImageSourceCreateWithData(singlePassJPEG as CFData, nil))
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(decoded.width, 1024)
        XCTAssertEqual(decoded.height, 576)

        // Check vivid red crosshair pixels around scaled center (512, 288)
        var rgba = [UInt8](repeating: 0, count: decoded.width * decoded.height * 4)
        let readCtx = try XCTUnwrap(CGContext(
            data: &rgba,
            width: decoded.width,
            height: decoded.height,
            bitsPerComponent: 8,
            bytesPerRow: decoded.width * 4,
            space: cs,
            bitmapInfo: bitmapInfo
        ))
        readCtx.draw(decoded, in: CGRect(x: 0, y: 0, width: decoded.width, height: decoded.height))
        var redCount = 0
        for y in 264...312 {
            for x in 488...536 {
                let off = (y * decoded.width + x) * 4
                if Int(rgba[off]) > 180 && Int(rgba[off + 1]) < 90 && Int(rgba[off + 2]) < 90 {
                    redCount += 1
                }
            }
        }
        XCTAssertGreaterThan(redCount, 60, "Single-pass JPEG must contain vivid red crosshair at scaled center")

        // 2. ScreenCaptureManager.buildAnnotatedFrameSinglePass keeps frame.cgImage unmutated while encoding JPEG once
        let (frame, annotatedJPEG) = try ScreenCaptureManager.shared.buildAnnotatedFrameSinglePass(
            rawImage: rawImage,
            displayID: 1,
            bounds: CGRect(x: 0, y: 0, width: 1600, height: 900),
            backingScale: 1.0,
            maxWidth: 1024,
            jpegQuality: 0.78,
            screenPoint: CGPoint(x: 800, y: 450),
            captureWindowContext: false
        )
        XCTAssertEqual(frame.cgImage.width, 1024)
        XCTAssertEqual(frame.cgImage.height, 576)
        XCTAssertEqual(annotatedJPEG[0], 0xFF)
        XCTAssertEqual(annotatedJPEG[1], 0xD8)
        XCTAssertFalse(frame.thumbnail.isEmpty)

        // Verify frame.cgImage itself stays completely white (0 red pixels baked into stored CGImage)
        var cleanRGBA = [UInt8](repeating: 0, count: frame.cgImage.width * frame.cgImage.height * 4)
        let cleanCtx = try XCTUnwrap(CGContext(
            data: &cleanRGBA,
            width: frame.cgImage.width,
            height: frame.cgImage.height,
            bitsPerComponent: 8,
            bytesPerRow: frame.cgImage.width * 4,
            space: cs,
            bitmapInfo: bitmapInfo
        ))
        cleanCtx.draw(frame.cgImage, in: CGRect(x: 0, y: 0, width: frame.cgImage.width, height: frame.cgImage.height))
        var cleanRedCount = 0
        for y in 264...312 {
            for x in 488...536 {
                let off = (y * frame.cgImage.width + x) * 4
                if Int(cleanRGBA[off]) > 180 && Int(cleanRGBA[off + 1]) < 90 && Int(cleanRGBA[off + 2]) < 90 {
                    cleanRedCount += 1
                }
            }
        }
        XCTAssertEqual(cleanRedCount, 0, "frame.cgImage must remain unmutated without baked crosshair")
    }
}
