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
        envValues: [String: String] = [:],
        faceAnchorTracker: FaceAnchorTracker? = nil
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
            environment: env,
            faceAnchorTracker: faceAnchorTracker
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

    // MARK: - 6. Round-1 Adversarial Review Negative Controls & Hardening

    func testIssue46QuietFrameWithoutMotionNeverSettlesPrematurelyAt32msWhilePostMotionSettlesInOneFrame() async {
        let f0 = makeThumbnail(base: 80)
        // Sub-threshold stray jitter (diff = 1.0 < settleThreshold 3.0 and < motionThreshold 4.0).
        let fStrayQuiet = makeThumbnail(base: 80, patches: [(x: 0..<4, y: 0..<4, value: 81)])
        let fMotion = makeThumbnail(base: 80, patches: [(x: 8..<16, y: 4..<12, value: 165)])

        // Direct state-machine negative control: stray quiet new sequence at 32ms with sawMotion == false
        // MUST return .keepWaiting (never premature .stabilizedEarly!).
        var detector = ScreenCaptureManager.MotionStabilizationDetector(
            baselineThumb: f0,
            initialSequence: 10
        )
        XCTAssertEqual(detector.observe(elapsedMs: 16.0, currentThumb: f0, sequence: 10), .keepWaiting)
        XCTAssertEqual(
            detector.observe(elapsedMs: 32.0, currentThumb: fStrayQuiet, sequence: 11),
            .keepWaiting,
            "Stray quiet 15fps frame at 32ms with sawMotion==false must NOT prematurely settle"
        )
        XCTAssertFalse(detector.sawMotion)
        XCTAssertEqual(detector.observe(elapsedMs: 64.0, currentThumb: fStrayQuiet, sequence: 11), .keepWaiting)
        // Once real motion arrives at 48-80ms (seq=12), 1 distinct quiet frame (seq=13) settles immediately!
        XCTAssertEqual(detector.observe(elapsedMs: 80.0, currentThumb: fMotion, sequence: 12), .keepWaiting)
        XCTAssertTrue(detector.sawMotion)
        XCTAssertEqual(
            detector.observe(elapsedMs: 112.0, currentThumb: fMotion, sequence: 13),
            .stabilizedEarly,
            "After sawMotion==true, 1 distinct quiet sequence must settle early"
        )

        // End-to-end async waiter negative control: stray quiet seq=11 at 32ms with no subsequent motion
        // waits the full 95ms quiet window instead of exiting at 32ms.
        let clock = COHLockedBox<Double>(0.0)
        let outcome = await ScreenCaptureManager.waitForMotionStabilization(
            sampleFrame: {
                let t = clock.value
                return t < 32.0 ? (f0, 10) : (fStrayQuiet, 11)
            },
            nowMs: { clock.value },
            sleepNs: { ns in
                clock.mutate { $0 += Double(ns) / 1_000_000.0 }
                return true
            }
        )
        XCTAssertEqual(outcome.reason, .stabilizedEarly)
        XCTAssertFalse(outcome.sawMotion)
        XCTAssertGreaterThanOrEqual(
            outcome.elapsedMs,
            ScreenCaptureManager.MotionStabilizationDetector.defaultNoDamageQuietMs,
            "Without observed motion, stray quiet frame at 32ms must still wait full 95ms quiet window"
        )
        XCTAssertLessThan(outcome.elapsedMs, 120.0)

        // Intermediate repaint negative control (settleThreshold=3.0 <= MAD=3.5 < motionThreshold=4.0):
        // resets quiet timer at 48ms so t=96ms (only 48ms after repaint) must stay .keepWaiting!
        let fIntermediate = makeThumbnail(base: 80, patches: [
            (x: 0..<4, y: 0..<3, value: 84), // 12 pixels * +4 = 48
            (x: 0..<4, y: 3..<4, value: 82), // 4 pixels * +2 = 8 -> tile MAD = 56/16 = 3.5
        ])
        XCTAssertEqual(ScreenCaptureManager.thumbnailMaxBlockMAD(f0, fIntermediate), 3.5, accuracy: 0.01)
        var intermediateDetector = ScreenCaptureManager.MotionStabilizationDetector(
            baselineThumb: f0,
            initialSequence: 50
        )
        XCTAssertEqual(intermediateDetector.observe(elapsedMs: 48.0, currentThumb: fIntermediate, sequence: 51), .keepWaiting)
        XCTAssertFalse(intermediateDetector.sawMotion)
        XCTAssertEqual(
            intermediateDetector.observe(elapsedMs: 96.0, currentThumb: fIntermediate, sequence: 51),
            .keepWaiting,
            "Intermediate repaint at 48ms must reset quiet window and not settle at 96ms"
        )
        XCTAssertEqual(
            intermediateDetector.observe(elapsedMs: 112.0, currentThumb: fIntermediate, sequence: 52),
            .keepWaiting,
            "Quiet seq at 112ms is only 64ms after 48ms intermediate repaint (< 95ms)"
        )
    }

    @MainActor
    func testIssue95PerDisplayCapacityIsolationCanvasSemanticKeyZeroNormalizationAndFaceTrackerSwitchOrder() async throws {
        let displayA: CGDirectDisplayID = 801
        let displayB: CGDirectDisplayID = 802

        // 1. normalizedDisplayID maps 0 and nil identically to nil.
        XCTAssertNil(normalizedDisplayID(nil))
        XCTAssertNil(normalizedDisplayID(0))
        XCTAssertEqual(normalizedDisplayID(displayA), displayA)

        // 2. Per-display capacity isolation: 48 labels on inactive display 802 MUST NOT evict
        //    a brand-new label on active display 801 (even when sorted earlier in desired array!).
        let suiteName = "skydive.test.coh.cap.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let capState = AppState(userDefaults: defaults)

        var desiredLabels: [FloatingLabel] = [
            FloatingLabel(id: "active_d801", text: "Active Label", x: 0.2, y: 0.2, displayID: displayA, source: .drawing)
        ]
        for idx in 0..<AppState.maxFloatingLabels {
            desiredLabels.append(
                FloatingLabel(id: "d802_lbl_\(idx)", text: "Inactive \(idx)", x: 0.5, y: 0.5, displayID: displayB, source: .drawing)
            )
        }
        // Also verify FloatingLabelSemanticKey isolates same-ID labels across canvas_1, canvas_2, and desktop (displayID == nil).
        desiredLabels.append(contentsOf: [
            FloatingLabel(id: "shared_title", text: "Canvas 1 Title", x: 0.1, y: 0.1, canvasID: "canvas_1", source: .drawing),
            FloatingLabel(id: "shared_title", text: "Canvas 2 Title", x: 0.1, y: 0.1, canvasID: "canvas_2", source: .drawing),
            FloatingLabel(id: "shared_title", text: "Desktop Title", x: 0.1, y: 0.1, canvasID: nil, displayID: nil, source: .drawing),
        ])
        capState.reconcileFloatingLabels(desiredLabels)

        XCTAssertTrue(
            capState.labels(forDisplay: displayA).contains(where: { $0.id == "active_d801" }),
            "48 labels on display 802 must NEVER evict active display 801's label"
        )
        XCTAssertEqual(capState.labels(forDisplay: displayB).count, AppState.maxFloatingLabels)
        XCTAssertEqual(capState.labels(forCanvas: "canvas_1").map(\.text), ["Canvas 1 Title"])
        XCTAssertEqual(capState.labels(forCanvas: "canvas_2").map(\.text), ["Canvas 2 Title"])
        XCTAssertEqual(capState.labels(forDisplay: 0).map(\.text), ["Desktop Title"])

        // Same per-display isolation for GlassPlatters (16 on display 802 must not evict 1 on display 801).
        var desiredPlatters: [GlassPlatter] = [
            GlassPlatter(id: "d801_card", screenRect: CGRect(x: 10, y: 10, width: 200, height: 100), displayID: displayA)
        ]
        for idx in 0..<AppState.maxGlassPlatters {
            desiredPlatters.append(
                GlassPlatter(id: "d802_card_\(idx)", screenRect: CGRect(x: 10, y: 10, width: 200, height: 100), displayID: displayB)
            )
        }
        capState.reconcileGlassPlatters(desiredPlatters)
        XCTAssertEqual(capState.platters(forDisplay: displayA).map(\.id), ["d801_card"])
        XCTAssertEqual(capState.platters(forDisplay: displayB).count, AppState.maxGlassPlatters)

        // 3. Display-switch FaceAnchorTracker order + zero Optional(0) projection:
        let frameA = try makeSolidFrame(displayID: displayA, screenRect: display1Rect, imageWidth: 1280, imageHeight: 720, luminance: 0.2)
        let frameB = try makeSolidFrame(displayID: displayB, screenRect: display2Rect, imageWidth: 1440, imageHeight: 900, luminance: 0.8)
        let frameBox = COHLockedBox(frameA)
        let tracker = FaceAnchorTracker(
            faceDetector: { _ in [] },
            streamControl: { _, _, _, _ in },
            nowProvider: { 10.0 }
        )
        let (state, session, _, cleanup) = try makeSession(
            displayID: displayA,
            screenRect: display1Rect,
            frameBox: frameBox,
            faceAnchorTracker: tracker
        )
        defer { cleanup() }

        // Place a face-tracked label on Display A and another on Display B.
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine(
                "label 320,180 white id face_a track=face : Face A",
                pictureBounds: DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)
            )
        )
        XCTAssertEqual(tracker.currentTrackStates().map(\.anchorID), ["face_a"])
        XCTAssertEqual(tracker.currentTrackStates().first?.displayID, displayA)

        frameBox.value = frameB
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine(
                "label 360,225 white id face_b track=face : Face B",
                pictureBounds: DesktopCommandSyntax.PictureBounds(width: 1440, height: 900)
            )
        )
        XCTAssertEqual(tracker.currentTrackStates().map(\.anchorID), ["face_b"])
        XCTAssertEqual(tracker.currentTrackStates().first?.displayID, displayB)

        // Switching back to Display A via ONE captureLatestFrameForTesting call MUST immediately reconcile
        // FaceAnchorTracker with Display A's `face_a` (NOT stale Display B's `face_b`!).
        frameBox.value = frameA
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        XCTAssertEqual(state.activeCapturedDisplayID, displayA)
        XCTAssertEqual(tracker.currentTrackStates().map(\.anchorID), ["face_a"])
        XCTAssertEqual(tracker.currentTrackStates().first?.displayID, displayA)

        // Legacy displayID == 0 must project as nil (never Optional(0)).
        session.drawingOverlay.setActiveDisplay(0)
        session.inkLayer.setActiveDisplay(0)
        _ = try session.drawingOverlay.apply(
            command: try DesktopCommandSyntax.parseCommandLine("box 40,40,140,120 red id legacy_zero_box", pictureBounds: pictureBounds),
            target: .desktop
        )
        session.syncDrawingOverlayToAppStateForTesting()
        let legacyZero = try XCTUnwrap(state.drawnShapes.first(where: { $0.shapeID == "legacy_zero_box" }))
        XCTAssertNil(legacyZero.displayID, "Legacy displayID 0 must normalize to nil, never Optional(0)")
    }

    @MainActor
    func testIssue95MultiDisplaySameIDGlassPlatterRenderKeyDragAndCoordinateCachePruning() async throws {
        let displayA: CGDirectDisplayID = 801
        let displayB: CGDirectDisplayID = 802
        let frameA = try makeSolidFrame(displayID: displayA, screenRect: display1Rect, imageWidth: 1280, imageHeight: 720, luminance: 0.2)
        let frameB = try makeSolidFrame(displayID: displayB, screenRect: display2Rect, imageWidth: 1440, imageHeight: 900, luminance: 0.8)
        let frameBox = COHLockedBox(frameA)
        let (state, session, _, cleanup) = try makeSession(displayID: displayA, screenRect: display1Rect, frameBox: frameBox)
        defer { cleanup() }

        let panelController = DesktopCanvasPanelController(state: state)
        panelController.show()
        defer { panelController.hide() }

        // Display A: shared_card (tint red, radius 12) + label inside.
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("platter 100,100,400,260 tint red radius 12 id shared_card", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 120,130 white id shared_lbl : Card A", pictureBounds: pictureBounds)
        )
        let panelA = try XCTUnwrap(panelController.glassPlatterPanelForTesting(id: "shared_card", displayID: displayA))
        XCTAssertEqual(panelA.contentView?.layer?.cornerRadius ?? 0, 12.0, accuracy: 0.5)

        // Display B: same ID `shared_card` (tint blue, radius 26) + label inside.
        frameBox.value = frameB
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        let dBBounds = DesktopCommandSyntax.PictureBounds(width: 1440, height: 900)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("platter 200,150,600,350 tint blue radius 26 id shared_card", pictureBounds: dBBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 220,180 white id shared_lbl : Card B", pictureBounds: dBBounds)
        )
        let panelB = try XCTUnwrap(panelController.glassPlatterPanelForTesting(id: "shared_card", displayID: displayB))
        XCTAssertFalse(panelA === panelB, "Display B same-ID platter must own its own distinct panel key")
        XCTAssertEqual(panelB.contentView?.layer?.cornerRadius ?? 0, 26.0, accuracy: 0.5)

        let dAPlatterBefore = try XCTUnwrap(session.drawingOverlay.drawings(forDisplay: displayA).first(where: { $0.id == "shared_card" })?.rect)
        let dALabelBefore = try XCTUnwrap(session.drawingOverlay.drawings(forDisplay: displayA).first(where: { $0.id == "shared_lbl" })?.rect?.origin)

        // Drag Display B's `shared_card` by (+100, +80) in Display B screen coords:
        // must update ONLY Display B's canonical platter & label, never Display A's!
        let dBPlatterState = try XCTUnwrap(state.platters(forDisplay: displayB).first(where: { $0.id == "shared_card" }))
        let movedOriginB = CGPoint(x: dBPlatterState.screenRect.minX + 100, y: dBPlatterState.screenRect.minY + 80)
        state.moveGlassPlatter(id: "shared_card", toScreenOrigin: movedOriginB, desktopBounds: display2Rect, displayID: displayB)

        let dAPlatterAfter = try XCTUnwrap(session.drawingOverlay.drawings(forDisplay: displayA).first(where: { $0.id == "shared_card" })?.rect)
        let dALabelAfter = try XCTUnwrap(session.drawingOverlay.drawings(forDisplay: displayA).first(where: { $0.id == "shared_lbl" })?.rect?.origin)
        let dBPlatterAfter = try XCTUnwrap(session.drawingOverlay.drawings(forDisplay: displayB).first(where: { $0.id == "shared_card" })?.rect)

        XCTAssertEqual(dAPlatterAfter, dAPlatterBefore, "Dragging Display B's shared_card must NOT mutate Display A's shared_card")
        XCTAssertEqual(dALabelAfter, dALabelBefore, "Dragging Display B's shared_card must NOT mutate Display A's shared_lbl")
        XCTAssertEqual(dBPlatterAfter.minX, 300.0, accuracy: 1.0)
        XCTAssertEqual(dBPlatterAfter.minY, 230.0, accuracy: 1.0)

        // Coordinate-space cache pruning on screen parameter change & full clearAll().
        XCTAssertNotNil(session.drawingOverlay.coordinateSpace(forDisplay: displayA))
        XCTAssertNotNil(session.drawingOverlay.coordinateSpace(forDisplay: displayB))
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        XCTAssertNil(session.drawingOverlay.coordinateSpace(forDisplay: displayA), "Screen parameter change must invalidate cached display spaces")
        XCTAssertNil(session.drawingOverlay.coordinateSpace(forDisplay: displayB))

        session.drawingOverlay.recordCoordinateSpace(DisplayCoordinateSpace(geometry: frameA.geometry), forDisplay: displayA)
        session.drawingOverlay.clearAll()
        XCTAssertNil(session.drawingOverlay.coordinateSpace(forDisplay: displayA), "Full clearAll() must clear coordinateSpacesByDisplay")
    }

    @MainActor
    func testIssue104SameIDSameRectStyleUpsertPreservesLabelsAndCrossPIDHiddenPlatterNeverBlocksCleanup() async throws {
        let displayID: CGDirectDisplayID = 801
        let frontmostBox = COHLockedBox<(name: String, bundleID: String, pid: pid_t)>(("AppA", "com.example.appa", 6100))
        let (state, session, _, cleanup) = try makeSession(displayID: displayID, frontmostBox: frontmostBox)
        defer { cleanup() }

        // 1. Same-ID same-rect pure style update (tint + cornerRadius) MUST preserve contained labels!
        for line in [
            "platter 120,130,880,280 tint black radius 14 id keep_card",
            "label 140,150 white id keep_lbl_1 : Line 1 preserved on style upsert",
            "label 140,185 white id keep_lbl_2 : Line 2 preserved on style upsert",
        ] {
            _ = try await session.executeCommandForTesting(
                try DesktopCommandSyntax.parseCommandLine(line, pictureBounds: pictureBounds)
            )
        }
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("platter 120,130,880,280 tint blue radius 24 id keep_card", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        XCTAssertEqual(state.platters(forDisplay: displayID).first(where: { $0.id == "keep_card" })?.cornerRadius ?? 0, 24.0, accuracy: 0.5)
        XCTAssertTrue(state.labels(forDisplay: displayID).contains(where: { $0.id == "keep_lbl_1" }))
        XCTAssertTrue(state.labels(forDisplay: displayID).contains(where: { $0.id == "keep_lbl_2" }))

        // Moving/resizing the SAME ID to a different rect DOES replace its old labels cleanly.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("platter 120,130,900,320 tint black radius 16 id keep_card", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()
        XCTAssertFalse(state.labels(forDisplay: displayID).contains(where: { $0.id == "keep_lbl_1" }))
        XCTAssertFalse(state.labels(forDisplay: displayID).contains(where: { $0.id == "keep_lbl_2" }))

        // 2. Cross-PID hidden platter at the EXACT same rect MUST NOT block cleanup of App A's old labels!
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 140,150 white id app_a_old_lbl : App A Old Answer", pictureBounds: pictureBounds)
        )

        // Switch to App B (pid 7200) and place a hidden overlapping platter + App B label at the exact same coords.
        frontmostBox.value = ("AppB", "com.example.appb", 7200)
        state.activeExternalAppPID = 7200
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("platter 120,130,900,320 tint black radius 16 id app_b_hidden_card", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("label 140,150 white id app_b_lbl : App B Answer", pictureBounds: pictureBounds)
        )

        // Switch back to App A (pid 6100) and replace App A's answer card with a new anonymous platter:
        // App B's hidden platter at the same coordinates must NOT protect `app_a_old_lbl`,
        // AND App B's platter + `app_b_lbl` must remain completely intact!
        frontmostBox.value = ("AppA", "com.example.appa", 6100)
        state.activeExternalAppPID = 6100
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("platter 120,130,910,330 tint black radius 16 id app_a_new_card", pictureBounds: pictureBounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        let drawings = session.drawingOverlay.drawings(forDisplay: displayID)
        XCTAssertFalse(drawings.contains(where: { $0.id == "keep_card" }), "Old App A platter must be replaced")
        XCTAssertFalse(drawings.contains(where: { $0.id == "app_a_old_lbl" }), "App B's hidden platter must NOT block cleanup of App A's old label")
        XCTAssertTrue(drawings.contains(where: { $0.id == "app_a_new_card" }))
        XCTAssertTrue(drawings.contains(where: { $0.id == "app_b_hidden_card" }), "App B's platter must remain untouched")
        XCTAssertTrue(drawings.contains(where: { $0.id == "app_b_lbl" }), "App B's label must remain untouched")

        // 3. Cross-PID same-ID takeover: when App A reuses App B's exact platter ID (`app_b_hidden_card`),
        //    the old platter is replaced in the display namespace AND App B's old contained label is cascaded
        //    cleanly instead of being left orphaned!
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("platter 120,130,900,320 tint blue radius 16 id app_b_hidden_card", pictureBounds: pictureBounds)
        )
        let afterTakeover = session.drawingOverlay.drawings(forDisplay: displayID)
        XCTAssertFalse(
            afterTakeover.contains(where: { $0.id == "app_b_lbl" }),
            "Cross-PID same-ID platter takeover must cascade old contained labels rather than leaving orphans"
        )
        XCTAssertEqual(afterTakeover.first(where: { $0.id == "app_b_hidden_card" })?.ownerPID, 6100)
    }

    @MainActor
    func testIssue104MultipleUnnamedInkText1PillsInsidePlatterStackCleanlyAndStreamingDoesNotFlipSides() async throws {
        let displayID: CGDirectDisplayID = 801
        let (_, session, _, cleanup) = try makeSession(displayID: displayID)
        defer { cleanup() }

        let platterRect = CGRect(x: 105, y: 104, width: 836, height: 321) // y = 104..425
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("platter 105,104,941,425 tint black radius 16 id q2_card", pictureBounds: pictureBounds)
        )

        // Emit TWO unnamed `.turnReply` `ink text1` pills at the exact same colliding coordinate inside the platter.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 14 180,130:第一条简短确认", pictureBounds: pictureBounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 14 180,130:第二条补充说明", pictureBounds: pictureBounds)
        )

        let texts = session.inkLayer.texts(forDisplay: displayID)
        XCTAssertEqual(texts.count, 2, "Second relocated ephemeral pill must stack cleanly instead of colliding with and deleting the first pill")
        let first = try XCTUnwrap(texts.first(where: { $0.text == "第一条简短确认" }))
        let second = try XCTUnwrap(texts.first(where: { $0.text == "第二条补充说明" }))
        let picSize = CGSize(width: 1280, height: 720)
        let b1 = first.estimatedPictureBounds(in: picSize)
        let b2 = second.estimatedPictureBounds(in: picSize)

        XCTAssertFalse(b1.intersects(platterRect), "First pill must stay clear of active platter")
        XCTAssertFalse(b2.intersects(platterRect), "Second pill must stay clear of active platter")
        XCTAssertFalse(b1.intersects(b2), "Relocated pills must not overlap each other")
        XCTAssertGreaterThan(b2.minY, b1.maxY, "Second pill must stack cleanly below the first relocated pill")

        // Streaming stability check: growing an existing streaming pill in place preserves its anchor/side
        // when it still fits with zero overlap.
        let streamID = UUID()
        let p1 = try XCTUnwrap(DesktopCommandSyntax.parsePartialInkText1("ink text1 white 14 500,130:正在", pictureBounds: pictureBounds))
        XCTAssertTrue(session.projectStreamingInkText1(id: streamID, preview: p1))
        let anchor1 = try XCTUnwrap(session.inkLayer.texts(forDisplay: displayID).first(where: { $0.id == streamID })?.anchor)

        let p2 = try XCTUnwrap(DesktopCommandSyntax.parsePartialInkText1("ink text1 white 14 500,130:正在为你整理要点与示例", pictureBounds: pictureBounds))
        XCTAssertTrue(session.projectStreamingInkText1(id: streamID, preview: p2))
        let anchor2 = try XCTUnwrap(session.inkLayer.texts(forDisplay: displayID).first(where: { $0.id == streamID })?.anchor)
        XCTAssertEqual(anchor2, anchor1, "In-flight streaming pill must retain its resolved anchor/side as text grows when overlap-free")

        // Horizontal side-by-side fallback beneath a tall full-width platter when vertical room fits only 1 row.
        let tallWidePlatter = CGRect(x: 20, y: 20, width: 1240, height: 590) // maxY = 610
        let safeRect = CGRect(x: 8, y: 24, width: 1264, height: 636)       // maxY = 660
        let pillSize = CGSize(width: 180, height: 28)
        let pill1Origin = DesktopSession.resolvePlatterAvoidingText1Anchor(
            requestedAnchor: CGPoint(x: 180, y: 120),
            pillSize: pillSize,
            platterRects: [tallWidePlatter],
            safePictureRect: safeRect,
            pictureSize: picSize
        )
        let pill1Rect = CGRect(origin: pill1Origin, size: pillSize)
        XCTAssertEqual(pill1Origin.y, 622.0, accuracy: 0.5)

        let pill2Origin = DesktopSession.resolvePlatterAvoidingText1Anchor(
            requestedAnchor: CGPoint(x: 180, y: 120),
            pillSize: pillSize,
            platterRects: [tallWidePlatter],
            additionalObstacleRects: [pill1Rect],
            safePictureRect: safeRect,
            pictureSize: picSize
        )
        let pill2Rect = CGRect(origin: pill2Origin, size: pillSize)
        XCTAssertFalse(pill2Rect.intersects(tallWidePlatter), "Horizontal fallback pill must stay clear of tall full-width platter")
        XCTAssertFalse(pill2Rect.intersects(pill1Rect), "Second pill beneath tall full-width platter must sit side-by-side without colliding")
        XCTAssertEqual(pill2Origin.y, pill1Origin.y, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(pill2Origin.x, pill1Rect.maxX + DesktopSession.defaultInkPlatterAvoidanceGapPx - 0.5)
    }
}
