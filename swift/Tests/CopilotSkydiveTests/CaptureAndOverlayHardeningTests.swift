import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import CopilotSkydive

private final class COHLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        self.storage = value
    }

    var value: Value {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }

    @discardableResult
    func mutate<R>(_ body: (inout Value) -> R) -> R {
        lock.withLock { body(&storage) }
    }
}

private actor COHMockTransport: RealtimeTransport {
    struct SentTurn: Sendable {
        let text: String
        let attachedImages: [ScreenImageAttachment]
        let triggerResponse: Bool
    }

    private(set) var sentTurns: [SentTurn] = []

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {}
    func connect() async throws {}
    func disconnect() async {}
    func connected() async -> Bool { true }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        let imgs = attachedJPEG.map { [ScreenImageAttachment(jpegData: $0)] } ?? []
        sentTurns.append(SentTurn(text: text, attachedImages: imgs, triggerResponse: triggerResponse))
    }

    func sendUserText(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        triggerResponse: Bool
    ) async throws {
        sentTurns.append(SentTurn(text: text, attachedImages: attachedImages, triggerResponse: triggerResponse))
    }

    func sendScreenAttachment(_ jpegData: Data, caption: String) async throws {}
    func createResponse() async throws {}
    func cancelResponse() async {}
}

/// Focused regression & hardening tests for WAVE PR-4:
/// - Issue #121: `PointerMarkerAnnotator` removal while preserving picture-pixel text hint & sleep dedup
/// - Issue #46: 15 fps `SCStream` (`~66.7ms` cadence) `MotionStabilizationDetector` early-settle calibration
/// - Issue #95: Cross-display focus drift preserves existing desktop drawings, labels, platters & ink per display
/// - Issue #104: Atomic overlapping `platter + label` answer-card replacement & ephemeral `ink text1` platter avoidance
final class CaptureAndOverlayHardeningTests: XCTestCase {

    // Non-1.0 ptScale (2.0): 1280×720 picture -> 2560×1440 screen.
    private let pictureBounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)
    private let display1Rect = CGRect(x: 0, y: 0, width: 2560, height: 1440)
    private let display2Rect = CGRect(x: 2560, y: 0, width: 1440, height: 900)

    // MARK: - Helpers

    private func encodeJPEG(_ image: CGImage, quality: CGFloat = 0.8) throws -> Data {
        let out = NSMutableData()
        let dest = try XCTUnwrap(
            CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(
            dest,
            image,
            [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        )
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    private func makeSolidFrame(
        displayID: CGDirectDisplayID,
        screenRect: CGRect,
        imageWidth: Int = 1280,
        imageHeight: Int = 720,
        luminance: CGFloat = 0.2
    ) throws -> CapturedFrame {
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: imageWidth,
                height: imageHeight,
                bitsPerComponent: 8,
                bytesPerRow: imageWidth * 4,
                space: cs,
                bitmapInfo: bitmapInfo
            )
        )
        ctx.setFillColor(red: luminance, green: luminance, blue: luminance, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
        let img = try XCTUnwrap(ctx.makeImage())
        let jpeg = try encodeJPEG(img)
        let geom = DisplayGeometry(
            displayID: displayID,
            originX: screenRect.minX,
            originY: screenRect.minY,
            screenWidth: screenRect.width,
            screenHeight: screenRect.height,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            backingScaleFactor: 2.0
        )
        return CapturedFrame(
            cgImage: img,
            jpegData: jpeg,
            geometry: geom,
            thumbnail: [UInt8](repeating: UInt8((luminance * 255.0).rounded()), count: 640),
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    private func makeThumbnail(
        base: UInt8 = 80,
        patches: [(x: Range<Int>, y: Range<Int>, value: UInt8)] = []
    ) -> [UInt8] {
        let w = ScreenCaptureManager.lumaThumbnailWidth
        let h = ScreenCaptureManager.lumaThumbnailHeight
        var buf = [UInt8](repeating: base, count: w * h)
        for patch in patches {
            for y in patch.y where y >= 0 && y < h {
                for x in patch.x where x >= 0 && x < w {
                    buf[y * w + x] = patch.value
                }
            }
        }
        return buf
    }

    @MainActor
    private func makeSession(
        displayID: CGDirectDisplayID = 801,
        screenRect: CGRect? = nil,
        frontmostBox: COHLockedBox<(name: String, bundleID: String, pid: pid_t)>? = nil,
        frameBox: COHLockedBox<CapturedFrame>? = nil,
        transport: COHMockTransport = COHMockTransport(),
        envValues: [String: String] = [:]
    ) throws -> (
        state: AppState,
        session: DesktopSession,
        transport: COHMockTransport,
        cleanup: () -> Void
    ) {
        _ = NSApplication.shared
        let resolvedRect = screenRect ?? display1Rect
        let suiteName = "skydive.test.coh.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let state = AppState(userDefaults: defaults)
        let initialFrame = try frameBox?.value ?? makeSolidFrame(displayID: displayID, screenRect: resolvedRect)
        let effectiveFrameBox = frameBox ?? COHLockedBox(initialFrame)
        let effectiveFrontmost = frontmostBox ?? COHLockedBox(("InterviewApp", "com.example.interview", 6100))

        let env = DesktopEnvironment(
            captureFrame: { _ in effectiveFrameBox.value },
            micPermission: { true },
            audioStart: {},
            clickAction: { _, _, _, _ in },
            moveAction: { _ in },
            frontmostApp: { effectiveFrontmost.value },
            postActionSleep: { _ in }
        )
        let cfg = EnvConfig(values: envValues)
        let session = DesktopSession(
            state: state,
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )
        session.commandExecutor.updateCoordinateSpace(DisplayCoordinateSpace(geometry: initialFrame.geometry))
        session.drawingOverlay.pictureSize = CGSize(width: initialFrame.geometry.imageWidth, height: initialFrame.geometry.imageHeight)
        session.inkLayer.pictureSize = CGSize(width: initialFrame.geometry.imageWidth, height: initialFrame.geometry.imageHeight)
        session.canvasWindows.pictureSize = CGSize(width: initialFrame.geometry.imageWidth, height: initialFrame.geometry.imageHeight)
        session.drawingOverlay.setActiveDisplay(displayID)
        session.inkLayer.setActiveDisplay(displayID)
        session.canvasWindows.setActiveDisplay(displayID)
        state.activeCapturedDisplayID = displayID
        state.activeExternalAppPID = effectiveFrontmost.value.pid
        return (state, session, transport, { defaults.removePersistentDomain(forName: suiteName) })
    }

    private func waitUntil(
        timeoutSeconds: Double = 3.0,
        condition: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }

    // MARK: - 1. Issue #121: Raw Unannotated JPEG, Picture-Pixel Hint & Sleep Dedup Preserved

    @MainActor
    func testIssue121PointerMarkerRemovedPreservesRawJPEGHintAndSleepDedup() async throws {
        let frame = try makeSolidFrame(
            displayID: 801,
            screenRect: display1Rect,
            imageWidth: 1280,
            imageHeight: 720,
            luminance: 0.95
        )
        let rawBytes = Data(frame.jpegData)
        // Even if legacy SKYDIVE_POINTER_MARKER=1 is present in env, outbound JPEG stays unannotated.
        let (_, session, transport, cleanup) = try makeSession(
            displayID: 801,
            frameBox: COHLockedBox(frame),
            envValues: ["SKYDIVE_POINTER_MARKER": "1"]
        )
        defer { cleanup() }

        session.submitTextPrompt("Click and wait")
        let s1 = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(s1)

        // Batch 1: move + click on 2.0x scaled display -> raw JPEG + exact picture-pixel hint.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("move 320,180\nclick\n"))
        session.dispatchEventForTesting(.responseDone)
        let s2 = await waitUntil { await transport.sentTurns.count == 2 }
        XCTAssertTrue(s2)

        let cont1 = await transport.sentTurns[1]
        XCTAssertEqual(cont1.attachedImages.first?.jpegData, rawBytes, "Outbound JPEG must remain raw without red crosshair re-encoding")
        XCTAssertNil(session.lastOutboundAnnotatedJPEG)
        XCTAssertTrue(
            cont1.text.contains("Last pointer: click at (320,180) in picture px"),
            "Picture-pixel text hint must be preserved after PointerMarkerAnnotator removal; got:\n\(cont1.text)"
        )

        // Batch 2: sleep-only batch on unchanged screen still deduplicates cleanly.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("sleep 1000\n"))
        session.dispatchEventForTesting(.responseDone)
        let s3 = await waitUntil { await transport.sentTurns.count == 3 }
        XCTAssertTrue(s3)

        let cont2 = await transport.sentTurns[2]
        XCTAssertTrue(cont2.attachedImages.isEmpty, "Unchanged sleep batch must still deduplicate JPEG")
        XCTAssertTrue(cont2.text.contains("[Screen unchanged after sleep]"))
        XCTAssertFalse(cont2.text.contains("Last pointer:"))
    }

    // MARK: - 2. Issue #46: Realistic 15 fps (~66.7ms) SCStream Motion Stabilization Calibration

    func testIssue46Realistic15FPSCadenceSettlesEarlyWhileContinuingAnimationWaitsToCap() async {
        XCTAssertEqual(ScreenCaptureManager.MotionStabilizationDetector.defaultRequiredStableFrames, 1)
        XCTAssertEqual(ScreenCaptureManager.MotionStabilizationDetector.defaultMaxWaitMs, 120.0, accuracy: 0.01)

        let f0 = makeThumbnail(base: 80)
        let fPost = makeThumbnail(base: 80, patches: [(x: 8..<16, y: 4..<12, value: 165)])
        let fAnim1 = makeThumbnail(base: 80, patches: [(x: 8..<16, y: 4..<12, value: 140)])
        let fAnim2 = makeThumbnail(base: 80, patches: [(x: 8..<16, y: 4..<12, value: 210)])

        // Case A: Live 15 fps (~66.7ms/frame) after a single keystroke:
        // seq=10 holds until t=32ms, seq=11 (motion) arrives at t=32ms, next 15fps frame seq=12 arrives
        // 66.7ms later at t=98.7ms (polled at 112ms) with quiet pixels -> MUST stabilize early (< 120ms)!
        let clockA = COHLockedBox<Double>(0.0)
        let outcomeA = await ScreenCaptureManager.waitForMotionStabilization(
            sampleFrame: {
                let t = clockA.value
                if t < 32.0 { return (f0, 10) }
                if t < 98.7 { return (fPost, 11) }
                return (fPost, 12)
            },
            nowMs: { clockA.value },
            sleepNs: { ns in
                clockA.mutate { $0 += Double(ns) / 1_000_000.0 }
                return true
            }
        )
        XCTAssertEqual(outcomeA.reason, .stabilizedEarly, "15fps quiet frame 66.7ms after motion must settle early before 120ms cap")
        XCTAssertTrue(outcomeA.sawMotion)
        XCTAssertLessThan(outcomeA.elapsedMs, 120.0)
        XCTAssertGreaterThanOrEqual(outcomeA.elapsedMs, 98.7)

        // Case B: Live 15 fps post-burst where baselineThumb precedes the burst (motion already visible at t=0):
        // next 15fps quiet sequence arrives at t=66.7ms (polled at 80ms) -> settles early well below 100ms blind settle!
        let clockB = COHLockedBox<Double>(0.0)
        let outcomeB = await ScreenCaptureManager.waitForMotionStabilization(
            baselineThumb: f0,
            sampleFrame: {
                let t = clockB.value
                if t < 66.7 { return (fPost, 20) }
                return (fPost, 21)
            },
            nowMs: { clockB.value },
            sleepNs: { ns in
                clockB.mutate { $0 += Double(ns) / 1_000_000.0 }
                return true
            }
        )
        XCTAssertEqual(outcomeB.reason, .stabilizedEarly)
        XCTAssertTrue(outcomeB.sawMotion)
        XCTAssertEqual(outcomeB.elapsedMs, 80.0, accuracy: 0.5)
        XCTAssertLessThan(outcomeB.elapsedMs, 100.0)

        // Case C: Continuing 15 fps animation (every 66.7ms sequence still changes by >= settleThreshold):
        // MUST keep waiting and exit `.capped` at 120ms rather than prematurely capturing mid-animation!
        let clockC = COHLockedBox<Double>(0.0)
        let outcomeC = await ScreenCaptureManager.waitForMotionStabilization(
            sampleFrame: {
                let t = clockC.value
                if t < 32.0 { return (f0, 30) }
                if t < 98.7 { return (fAnim1, 31) }
                return (fAnim2, 32)
            },
            nowMs: { clockC.value },
            sleepNs: { ns in
                clockC.mutate { $0 += Double(ns) / 1_000_000.0 }
                return true
            }
        )
        XCTAssertEqual(outcomeC.reason, .capped, "Continuing 15fps animation must wait until 120ms cap")
        XCTAssertTrue(outcomeC.sawMotion)
        XCTAssertEqual(outcomeC.elapsedMs, 120.0, accuracy: 0.5)

        // Case D: Genuinely static screen (no new 15fps sequence): must wait full 95ms quiet window, never exit at 32ms.
        let clockD = COHLockedBox<Double>(0.0)
        let outcomeD = await ScreenCaptureManager.waitForMotionStabilization(
            sampleFrame: { (f0, 40) },
            nowMs: { clockD.value },
            sleepNs: { ns in
                clockD.mutate { $0 += Double(ns) / 1_000_000.0 }
                return true
            }
        )
        XCTAssertEqual(outcomeD.reason, .stabilizedEarly)
        XCTAssertFalse(outcomeD.sawMotion)
        XCTAssertGreaterThanOrEqual(outcomeD.elapsedMs, ScreenCaptureManager.MotionStabilizationDetector.defaultNoDamageQuietMs)
        XCTAssertLessThan(outcomeD.elapsedMs, 120.0)
    }

    // MARK: - 3. Issue #95: Cross-Display Focus Drift Preserves Existing Overlays Across All Displays

    @MainActor
    func testIssue95CrossDisplayFocusDriftPreservesDisplayADrawingsLabelsPlattersAndInk() async throws {
        let displayA: CGDirectDisplayID = 801
        let displayB: CGDirectDisplayID = 802
        // Display A: 2560×1440 (2.0x ptScale, dark backdrop); Display B: 1440×900 (1.0x ptScale, light backdrop).
        let frameA = try makeSolidFrame(
            displayID: displayA,
            screenRect: display1Rect,
            imageWidth: 1280,
            imageHeight: 720,
            luminance: 0.1
        )
        let frameB = try makeSolidFrame(
            displayID: displayB,
            screenRect: display2Rect,
            imageWidth: 1440,
            imageHeight: 900,
            luminance: 0.95
        )
        let frameBox = COHLockedBox(frameA)
        let frontmostBox = COHLockedBox<(name: String, bundleID: String, pid: pid_t)>(("AppA", "com.example.appa", 6100))
        let (state, session, _, cleanup) = try makeSession(
            displayID: displayA,
            screenRect: display1Rect,
            frontmostBox: frontmostBox,
            frameBox: frameBox
        )
        defer { cleanup() }

        // Step 1: Capture Display A and draw flower pen stroke, blue circle, "100分" label, platter, and named ink pill.
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        let dABounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)
        for line in [
            "ink pen pink 5 300,200 360,260",
            "circle 400,250,80 blue width 4 id score_ring",
            "platter 500,120,860,280 tint black radius 16 id shared_card",
            "label 520,140 white size 18 id shared_lbl : 100分",
            "ink text1 white 20 520,340 id tag_a:Display A Tag",
        ] {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: dABounds)
            )
        }
        session.syncDrawingOverlayToAppStateForTesting()

        let ringBeforeDrift = try XCTUnwrap(state.shapes(forDisplay: displayA).first(where: { $0.shapeID == "score_ring" }))
        let labelBeforeDrift = try XCTUnwrap(state.labels(forDisplay: displayA).first(where: { $0.id == "shared_lbl" }))
        let pillBeforeDrift = try XCTUnwrap(state.labels(forDisplay: displayA).first(where: { $0.persistentName == "tag_a" }))
        XCTAssertEqual(labelBeforeDrift.fontSize, 36.0, accuracy: 0.5, "18px * Display A ptScale(2.0) = 36pt")
        XCTAssertEqual(pillBeforeDrift.color, "black", "Dark Display A backdrop resolves black-on-white pill")
        XCTAssertEqual(pillBeforeDrift.backgroundColor, "white")

        // Step 2: Unintentional focus drift to AppB (pid 7200) on Display B!
        frontmostBox.value = ("AppB", "com.example.appb", 7200)
        state.activeExternalAppPID = 7200
        frameBox.value = frameB
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        XCTAssertEqual(state.activeCapturedDisplayID, displayB)

        // Issue #95 core invariant: ALL Display A shapes, ink strokes, labels, ink pills, and platters
        // MUST remain projected in AppState with Display A's exact displayID, geometry, scale, and contrast!
        let dAShapesAfterDrift = state.shapes(forDisplay: displayA)
        let dALabelsAfterDrift = state.labels(forDisplay: displayA)
        let dAPlattersAfterDrift = state.platters(forDisplay: displayA)

        XCTAssertEqual(dAShapesAfterDrift.count, 2, "Display A circle + pen stroke must NOT vanish on focus drift to Display B")
        let ringAfterDrift = try XCTUnwrap(dAShapesAfterDrift.first(where: { $0.shapeID == "score_ring" }))
        XCTAssertEqual(ringAfterDrift.id, ringBeforeDrift.id, "Display A shape UUID must remain stable across focus drift")
        XCTAssertEqual(ringAfterDrift.screenBounds.midX, 400.0 * 2.0, accuracy: 0.5, "Display A coordinates must stay in Display A space")
        XCTAssertEqual(ringAfterDrift.screenBounds.midY, 250.0 * 2.0, accuracy: 0.5)

        let labelAfterDrift = try XCTUnwrap(dALabelsAfterDrift.first(where: { $0.id == "shared_lbl" }))
        XCTAssertEqual(labelAfterDrift.text, "100分")
        XCTAssertEqual(labelAfterDrift.fontSize, 36.0, accuracy: 0.5, "Display A label scale must not drift to Display B's 1.0x scale")
        XCTAssertEqual(labelAfterDrift.x, 520.0 / 1280.0, accuracy: 0.001)

        let pillAfterDrift = try XCTUnwrap(dALabelsAfterDrift.first(where: { $0.persistentName == "tag_a" }))
        XCTAssertEqual(pillAfterDrift.attachedAppPID, 6100, "Display A pill ownerPID must remain pinned to AppA")
        XCTAssertEqual(pillAfterDrift.color, "black", "Display A pill contrast must not be overwritten by Display B's light backdrop")
        XCTAssertEqual(pillAfterDrift.backgroundColor, "white")
        XCTAssertEqual(dAPlattersAfterDrift.map(\.id), ["shared_card"])

        // Meanwhile, Display B's active single-panel `visibleDesktop*` must stay strictly isolated to Display B
        // (zero ghosting of Display A's normalized labels onto Display B's panel!).
        XCTAssertTrue(state.visibleDesktopShapes.isEmpty)
        XCTAssertTrue(state.visibleDesktopLabels.isEmpty)
        XCTAssertTrue(state.visibleDesktopPlatters.isEmpty)

        // App-attached visibility (`ownerPID`) works per display: while AppB (7200) is active, AppA's pinned pill
        // is hidden by `visibleDesktopLabels(forDisplay: displayA)` while Display A's unattached vector label stays visible.
        XCTAssertTrue(state.visibleDesktopLabels(forDisplay: displayA).contains(where: { $0.id == "shared_lbl" }))
        XCTAssertFalse(state.visibleDesktopLabels(forDisplay: displayA).contains(where: { $0.persistentName == "tag_a" }))

        // Step 3: Place same-ID label & platter on Display B -> both displays' identically named items coexist cleanly!
        let dBBounds = DesktopCommandSyntax.PictureBounds(width: 1440, height: 900)
        for line in [
            "platter 100,100,420,260 id shared_card",
            "label 120,120 white size 18 id shared_lbl : Display B Card",
        ] {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: dBBounds)
            )
        }
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertEqual(state.labels(forDisplay: displayA).first(where: { $0.id == "shared_lbl" })?.text, "100分")
        XCTAssertEqual(state.labels(forDisplay: displayB).first(where: { $0.id == "shared_lbl" })?.text, "Display B Card")
        XCTAssertEqual(state.labels(forDisplay: displayB).first(where: { $0.id == "shared_lbl" })?.fontSize ?? 0, 18.0, accuracy: 0.5)
        XCTAssertEqual(state.platters(forDisplay: displayA).count, 1)
        XCTAssertEqual(state.platters(forDisplay: displayB).count, 1)

        // Step 4: Bare `clear` on Display B clears ONLY Display B while leaving Display A & its contrast cache intact!
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("clear", pictureBounds: dBBounds)
        )
        XCTAssertTrue(state.shapes(forDisplay: displayB).isEmpty)
        XCTAssertTrue(state.labels(forDisplay: displayB).isEmpty)
        XCTAssertTrue(state.platters(forDisplay: displayB).isEmpty)
        XCTAssertEqual(state.shapes(forDisplay: displayA).count, 2)
        XCTAssertEqual(state.labels(forDisplay: displayA).count, 2)
        XCTAssertEqual(state.platters(forDisplay: displayA).count, 1)

        // Step 5: Focus returns to AppA (6100) on Display A -> full Display A overlays & attached pill immediately visible!
        frontmostBox.value = ("AppA", "com.example.appa", 6100)
        state.activeExternalAppPID = 6100
        frameBox.value = frameA
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        XCTAssertEqual(state.activeCapturedDisplayID, displayA)
        XCTAssertEqual(state.visibleDesktopShapes.count, 2)
        XCTAssertEqual(state.visibleDesktopLabels.count, 2)
        XCTAssertEqual(state.visibleDesktopPlatters.map(\.id), ["shared_card"])
        XCTAssertEqual(
            state.visibleDesktopLabels.first(where: { $0.persistentName == "tag_a" })?.backgroundColor,
            "white"
        )
    }

    // MARK: - 4. Issue #104 Part A: Atomic Overlapping Answer-Card (`platter + label`) Replacement

    @MainActor
    func testIssue104OverlappingAnswerCardAtomicallyReplacesPriorPlatterAndLabelsWithoutOrphans() async throws {
        let displayID: CGDirectDisplayID = 801
        let frontmostBox = COHLockedBox<(name: String, bundleID: String, pid: pid_t)>(("AppA", "com.example.appa", 6100))
        let (state, session, _, cleanup) = try makeSession(displayID: displayID, frontmostBox: frontmostBox)
        defer { cleanup() }

        // Seed unrelated shapes, a side-by-side non-overlapping platter, a persistent named pill, and a canvas.
        let unrelatedSetup = [
            "circle 1100,560,50 green id unrelated_ring",
            "platter 960,120,1220,280 tint black radius 16 id side_card",
            "label 980,150 white id side_lbl : Side Note",
            "ink text1 white 16 140,160 id pinned_badge:Pinned Badge",
            #"canvas open id notes title "Notes" 960,360,1240,620"#,
            "box 980,400,1140,520 cyan id c_box canvas notes",
        ]
        for line in unrelatedSetup {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds)
            )
        }

        // Turn 8 (exact Issue #104 coordinates): anonymous platter + 3 labels.
        let turn8 = [
            "platter 122,137,875,270 tint black radius 16",
            "label 142,157 white size 14 : Q1 Line 1 - Old Answer",
            "label 142,192 white size 14 : Q1 Line 2 - Old Answer",
            "label 142,227 white size 14 : Q1 Line 3 - Old Answer",
        ]
        for line in turn8 {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds)
            )
        }
        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertEqual(state.platters(forDisplay: displayID).count, 2, "side_card + T8 platter")
        XCTAssertEqual(state.labels(forDisplay: displayID).filter { $0.text.contains("Old Answer") }.count, 3)

        // Turn 9 (exact Issue #104 coordinates, IoU = 0.818 >= 0.30, NO `clear` and NO reused ID):
        // placing the new overlapping platter MUST atomically remove T8's platter AND all 3 T8 labels!
        let turn9 = [
            "platter 122,133,892,292 tint black radius 16",
            "label 142,153 white size 14 : Q2 Line 1 - New Answer",
            "label 142,190 white size 14 : Q2 Line 2 - New Answer",
            "label 142,216 white size 14 : Q2 Line 3 - New Answer",
            "label 142,253 white size 14 : Q2 Line 4 - New Answer",
        ]
        for line in turn9 {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds)
            )
        }
        session.syncDrawingOverlayToAppStateForTesting()

        // Zero double-rendered old labels and zero stacked old backdrop!
        let liveLabels = state.labels(forDisplay: displayID)
        XCTAssertEqual(liveLabels.filter { $0.text.contains("Old Answer") }.count, 0, "All 3 T8 labels must be replaced atomically")
        XCTAssertEqual(liveLabels.filter { $0.text.contains("New Answer") }.count, 4, "All 4 T9 labels must be present")
        XCTAssertEqual(state.platters(forDisplay: displayID).count, 2, "Only side_card + T9 platter should exist (no stacked T8 backdrop)")

        // Unrelated shapes, side-by-side platter, persistent named badge, and floating canvas stay 100% intact.
        XCTAssertTrue(state.shapes(forDisplay: displayID).contains(where: { $0.shapeID == "unrelated_ring" }))
        XCTAssertTrue(state.platters(forDisplay: displayID).contains(where: { $0.id == "side_card" }))
        XCTAssertTrue(liveLabels.contains(where: { $0.id == "side_lbl" }))
        XCTAssertTrue(liveLabels.contains(where: { $0.persistentName == "pinned_badge" }))
        XCTAssertEqual(state.shapes(forCanvas: "notes").map(\.shapeID), ["c_box"])

        // Closing the single surviving T9 answer card leaves ZERO orphan backdrops or answer labels behind!
        let t9Platter = try XCTUnwrap(state.platters(forDisplay: displayID).first(where: { $0.id != "side_card" }))
        XCTAssertTrue(state.removeGlassPlatter(id: t9Platter.id, desktopBounds: display1Rect))
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertEqual(state.platters(forDisplay: displayID).map(\.id), ["side_card"])
        XCTAssertEqual(state.labels(forDisplay: displayID).filter { $0.text.contains("New Answer") }.count, 0)
        XCTAssertTrue(state.labels(forDisplay: displayID).contains(where: { $0.id == "side_lbl" }))
    }

    @MainActor
    func testIssue104PlatterReplacementRespectsCrossAppOwnerPIDAndIoUThreshold() async throws {
        let displayID: CGDirectDisplayID = 801
        let frontmostBox = COHLockedBox<(name: String, bundleID: String, pid: pid_t)>(("AppA", "com.example.appa", 6100))
        let (state, session, _, cleanup) = try makeSession(displayID: displayID, frontmostBox: frontmostBox)
        defer { cleanup() }

        // App A creates an answer card.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("platter 120,130,880,280 id app_a_card", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 140,150 white id app_a_lbl : App A Secret Answer", pictureBounds: pictureBounds)
        )

        // Switch to App B (different ownerPID) and draw a platter at the exact same coordinates:
        // cross-app isolation must NOT replace App A's card!
        frontmostBox.value = ("AppB", "com.example.appb", 7200)
        state.activeExternalAppPID = 7200
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("platter 120,130,880,280 id app_b_card", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertTrue(session.drawingOverlay.drawings(forDisplay: displayID).contains(where: { $0.id == "app_a_card" }))
        XCTAssertTrue(session.drawingOverlay.drawings(forDisplay: displayID).contains(where: { $0.id == "app_a_lbl" }))
        XCTAssertTrue(session.drawingOverlay.drawings(forDisplay: displayID).contains(where: { $0.id == "app_b_card" }))

        // Pure predicate checks: IoU >= 0.30 and >= 85% containment replace; light corner overlap (IoU < 0.30) coexists.
        XCTAssertTrue(DesktopDrawingOverlay.shouldReplaceOverlappingPlatter(
            existingRect: CGRect(x: 122, y: 137, width: 753, height: 133),
            incomingRect: CGRect(x: 122, y: 133, width: 770, height: 159)
        ))
        XCTAssertTrue(DesktopDrawingOverlay.shouldReplaceOverlappingPlatter(
            existingRect: CGRect(x: 120, y: 130, width: 760, height: 90),
            incomingRect: CGRect(x: 120, y: 120, width: 760, height: 360)
        ))
        XCTAssertFalse(DesktopDrawingOverlay.shouldReplaceOverlappingPlatter(
            existingRect: CGRect(x: 500, y: 400, width: 260, height: 160),
            incomingRect: CGRect(x: 660, y: 400, width: 260, height: 160)
        ))
    }

    // MARK: - 5. Issue #104 Part B: Ephemeral `.turnReply` `ink text1` Avoids Occluding Active Answer Cards

    @MainActor
    func testIssue104EphemeralTurnReplyInkText1ShiftsBelowAnswerCardDuringStreamingAndFinalize() async throws {
        let displayID: CGDirectDisplayID = 801
        let (state, session, _, cleanup) = try makeSession(displayID: displayID)
        defer { cleanup() }

        // Turn 13 (exact Issue #104 coordinates): 8-line answer card platter + opening line.
        let platterRect = CGRect(x: 105, y: 104, width: 836, height: 321) // (105,104) -> (941,425)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("platter 105,104,941,425 tint black radius 16 id q2_card", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 126,123 white size 14 id q2_line1 : Q2 Opening Answer Line", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        // Turn 14: streaming preview places unnamed `.turnReply` `ink text1` directly over opening line (180, 130).
        let streamID = UUID()
        let partial = try XCTUnwrap(
            DesktopCommandSyntax.parsePartialInkText1(
                "ink text1 white 14 180,130:好的，你先想",
                pictureBounds: pictureBounds
            )
        )
        XCTAssertTrue(session.projectStreamingInkText1(id: streamID, preview: partial))
        let streamingEntry = try XCTUnwrap(session.inkLayer.texts(forDisplay: displayID).first(where: { $0.id == streamID }))
        XCTAssertGreaterThanOrEqual(
            streamingEntry.anchor.y,
            platterRect.maxY + DesktopSession.defaultInkPlatterAvoidanceGapPx - 0.5,
            "Streaming ephemeral ink text1 must shift cleanly below the active answer card"
        )
        XCTAssertFalse(
            streamingEntry.estimatedPictureBounds(in: CGSize(width: 1280, height: 720)).intersects(platterRect),
            "Streaming ephemeral ink text1 must NOT overlap active answer card"
        )

        // Finalize on newline: anchor must stay at the exact same shifted coordinate (zero visual jump).
        let finalCmd = try DesktopCommandSyntax.parseCommandLine(
            "ink text1 white 14 180,130:好的，你先想一想",
            pictureBounds: pictureBounds
        )
        _ = try await session.executeCommandForTesting(finalCmd)
        let finalizedEntry = try XCTUnwrap(session.inkLayer.texts(forDisplay: displayID).first(where: { $0.text == "好的，你先想一想" }))
        XCTAssertEqual(finalizedEntry.anchor.y, streamingEntry.anchor.y, accuracy: 0.5, "Finalized pill must match streaming avoided Y")
        XCTAssertFalse(
            finalizedEntry.estimatedPictureBounds(in: CGSize(width: 1280, height: 720)).intersects(platterRect),
            "Finalized ephemeral acknowledgement must NEVER occlude the active answer card's opening line"
        )

        // Persistent named `ink text1 ... id pinned` inside platter must NOT be shifted away!
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine(
                "ink text1 white 14 200,200 id pinned_note:Intentional Card Badge",
                pictureBounds: pictureBounds
            )
        )
        let pinnedEntry = try XCTUnwrap(session.inkLayer.texts(forDisplay: displayID).first(where: { $0.name == "pinned_note" }))
        XCTAssertEqual(pinnedEntry.anchor.x, 200.0, accuracy: 0.5)
        XCTAssertEqual(pinnedEntry.anchor.y, 200.0, accuracy: 0.5)

        // Projected floating label in AppState reflects the shifted Y below the platter.
        let projectedReply = try XCTUnwrap(state.labels(forDisplay: displayID).first(where: { $0.text == "好的，你先想一想" }))
        XCTAssertGreaterThan(projectedReply.y, Double(platterRect.maxY) / 720.0)
    }

    func testIssue104PlatterAvoidanceShiftsAboveWhenNearBottomDockAndClampsToVisibleFrame() {
        let pictureSize = CGSize(width: 1280, height: 720)
        // Simulate menu bar at top (24px) and Dock at bottom (60px -> visibleFrame maxY = 660).
        let safeVisibleRect = CGRect(x: 8, y: 24, width: 1264, height: 636)
        let pillSize = CGSize(width: 180, height: 28)

        // Platter sits near bottom Dock: y = 430..650 (only 10px below inside visibleFrame -> cannot fit 28px pill + 12px gap).
        let bottomPlatter = CGRect(x: 120, y: 430, width: 820, height: 220)
        let shiftedAbove = DesktopSession.resolvePlatterAvoidingText1Anchor(
            requestedAnchor: CGPoint(x: 180, y: 450),
            pillSize: pillSize,
            platterRects: [bottomPlatter],
            safePictureRect: safeVisibleRect,
            pictureSize: pictureSize
        )
        let aboveBounds = CGRect(origin: shiftedAbove, size: pillSize)
        XCTAssertLessThanOrEqual(
            aboveBounds.maxY,
            bottomPlatter.minY - DesktopSession.defaultInkPlatterAvoidanceGapPx + 0.5,
            "When below overflows visibleFrame/Dock, ephemeral pill must shift cleanly ABOVE the platter"
        )
        XCTAssertGreaterThanOrEqual(aboveBounds.minY, safeVisibleRect.minY, "Shifted pill must stay below menu bar / inside safeVisibleRect")
        XCTAssertFalse(aboveBounds.intersects(bottomPlatter))

        // Non-overlapping pill outside the platter keeps its exact requested coordinates untouched.
        let nonOverlapping = DesktopSession.resolvePlatterAvoidingText1Anchor(
            requestedAnchor: CGPoint(x: 180, y: 120),
            pillSize: pillSize,
            platterRects: [bottomPlatter],
            safePictureRect: safeVisibleRect,
            pictureSize: pictureSize
        )
        XCTAssertEqual(nonOverlapping, CGPoint(x: 180, y: 120))
    }
}
