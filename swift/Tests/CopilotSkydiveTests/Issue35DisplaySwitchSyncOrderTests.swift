import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import CopilotSkydive

private actor ProtocolRecordingMockTransport: RealtimeTransport {
    struct SyncGeometryCall: Equatable, Sendable {
        let pictureWidth: Int
        let pictureHeight: Int
        let displayPointsPerPixel: Double
        let cursorSpeedPreset: CursorSpeedPreset
    }

    private var handler: (@Sendable (RealtimeEvent) -> Void)?
    private var isConnected = true
    private(set) var syncGeometryCalls: [SyncGeometryCall] = []
    private(set) var resetCalls: [Bool] = []
    private(set) var sentTexts: [String] = []

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {
        self.handler = handler
    }

    func connect() async throws { isConnected = true }
    func disconnect() async { isConnected = false }
    func connected() async -> Bool { isConnected }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        sentTexts.append(text)
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func createResponse() async throws {}
    func cancelResponse() async {}

    func resetConversation(rotateCacheKey: Bool) async {
        resetCalls.append(rotateCacheKey)
    }

    @discardableResult
    func syncPictureGeometry(
        pictureWidth: Int,
        pictureHeight: Int,
        displayPointsPerPixel: Double,
        cursorSpeedPreset: CursorSpeedPreset
    ) async -> Int? {
        syncGeometryCalls.append(
            SyncGeometryCall(
                pictureWidth: pictureWidth,
                pictureHeight: pictureHeight,
                displayPointsPerPixel: displayPointsPerPixel,
                cursorSpeedPreset: cursorSpeedPreset
            )
        )
        return 4321
    }
}

private final class Issue35LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        self.storage = value
    }

    var value: Value {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

final class Issue35DisplaySwitchSyncOrderTests: XCTestCase {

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
        imageWidth: Int,
        imageHeight: Int,
        backingScaleFactor: Double = 2.0,
        luminance: CGFloat,
        emptyJPEG: Bool = false
    ) throws -> CapturedFrame {
        let cs = CGColorSpaceCreateDeviceRGB()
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
        let jpeg = emptyJPEG ? Data() : try encodeJPEG(img)
        let geom = DisplayGeometry(
            displayID: displayID,
            originX: screenRect.minX,
            originY: screenRect.minY,
            screenWidth: screenRect.width,
            screenHeight: screenRect.height,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            backingScaleFactor: backingScaleFactor
        )
        return CapturedFrame(
            cgImage: img,
            jpegData: jpeg,
            geometry: geom,
            thumbnail: [UInt8](repeating: UInt8((luminance * 255.0).rounded()), count: 640),
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    /// Creates a `1280×720` primary frame whose top `90%` (including `ny = 0.82`) is pure black `#000000`
    /// and bottom `10%` is pure white `#FFFFFF`. If multi-display strip composition mistakenly sampled
    /// the composed image instead of the uncomposed primary `backdropCGImage`, `ny = 0.82` would shift
    /// into the bright bottom strip and resolve light-backdrop contrast instead of dark-backdrop contrast.
    private func makeIssue27DarkTopWhiteBottomFrame(
        displayID: CGDirectDisplayID,
        screenRect: CGRect,
        imageWidth: Int = 1280,
        imageHeight: Int = 720,
        backingScaleFactor: Double = 2.0
    ) throws -> CapturedFrame {
        let cs = CGColorSpaceCreateDeviceRGB()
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
        let bottomStripHeight = imageHeight / 10
        // CoreGraphics origin is bottom-left: y = 0..<bottomStripHeight is the bottom 10%.
        ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: imageWidth, height: bottomStripHeight))
        ctx.setFillColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: bottomStripHeight, width: imageWidth, height: imageHeight - bottomStripHeight))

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
            backingScaleFactor: backingScaleFactor
        )
        return CapturedFrame(
            cgImage: img,
            jpegData: jpeg,
            geometry: geom,
            thumbnail: [UInt8](repeating: 16, count: 640),
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    @MainActor
    private func makeIsolatedState() throws -> (state: AppState, cleanup: () -> Void) {
        let suiteName = "skydive.test.issue35.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let state = AppState(userDefaults: defaults)
        return (state, { defaults.removePersistentDomain(forName: suiteName) })
    }

    private func waitUntil(
        timeoutSeconds: Double = 3.0,
        condition: @escaping () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }

    // MARK: - 1. Issue #35: Display switch updates coordinateSpace & backdrop BEFORE first overlay sync

    @MainActor
    func testDisplaySwitchSyncsOverlayAfterUpdatingCoordinateSpaceAndBackdrop() async throws {
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let display1ID: CGDirectDisplayID = 101
        let display2ID: CGDirectDisplayID = 202
        let display1Bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let display2Bounds = CGRect(x: 1440, y: 0, width: 2560, height: 1440)

        // Display 1: 1440×900 screen, 1440×900 picture (scale 1.0), pure WHITE light backdrop.
        let display1Frame = try makeSolidFrame(
            displayID: display1ID,
            screenRect: display1Bounds,
            imageWidth: 1440,
            imageHeight: 900,
            backingScaleFactor: 2.0,
            luminance: 1.0
        )
        // Display 2: 2560×1440 screen @ originX=1440, 1280×720 picture (scale 2.0), pure BLACK dark backdrop.
        let display2Frame = try makeSolidFrame(
            displayID: display2ID,
            screenRect: display2Bounds,
            imageWidth: 1280,
            imageHeight: 720,
            backingScaleFactor: 1.0,
            luminance: 0.0
        )

        let nextFrameBox = Issue35LockedBox<CapturedFrame>(display2Frame)
        let env = DesktopEnvironment(captureFrame: { _ in nextFrameBox.value })
        let session = DesktopSession(
            state: state,
            realtime: ProtocolRecordingMockTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: env
        )

        // Step 1: Capture Display 2 and create a vector box + ink text1 on Display 2.
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        let d2Bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 100,100,300,200 red id d2_box", pictureBounds: d2Bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 24 320,180:Display Two Note", pictureBounds: d2Bounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        // Step 2: Switch to Display 1 (light backdrop, 1440×900, scale 1.0) and create Display 1 overlays.
        // Switching away also clears Display 2's cached ink-text contrast so returning to Display 2 must re-sample.
        nextFrameBox.value = display1Frame
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        XCTAssertEqual(state.activeCapturedDisplayID, display1ID)
        XCTAssertEqual(session.commandExecutor.coordinateSpace.screenBounds, display1Bounds)

        let d1Bounds = DesktopCommandSyntax.PictureBounds(width: 1440, height: 900)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 50,60,250,160 blue id d1_box", pictureBounds: d1Bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 24 360,225:Display One Note", pictureBounds: d1Bounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        let d1LabelInitial = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Display One Note" }))
        XCTAssertEqual(d1LabelInitial.color, "white", "Light Display 1 backdrop should yield white text on black pill")
        XCTAssertEqual(d1LabelInitial.backgroundColor, "black")

        // Step 3: Switch BACK to Display 2 via ONE captureLatestFrame call (NO manual re-sync!).
        // Atomic Issue #35 order must update latestBackdropImage + coordinateSpace BEFORE syncing overlays.
        nextFrameBox.value = display2Frame
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        XCTAssertEqual(state.activeCapturedDisplayID, display2ID)
        XCTAssertEqual(session.commandExecutor.coordinateSpace.screenBounds, display2Bounds)
        XCTAssertEqual(session.drawingOverlay.pictureSize, CGSize(width: 1280, height: 720))
        XCTAssertEqual(session.inkLayer.pictureSize, CGSize(width: 1280, height: 720))

        // Verify Display 2's vector box rendered on Display 2's origin & scale (NOT Display 1's!).
        let d2Box = try XCTUnwrap(state.drawnShapes.first(where: { $0.shapeID == "d2_box" }))
        XCTAssertEqual(d2Box.displayID, display2ID)
        XCTAssertEqual(d2Box.screenBounds.minX, 1440.0 + 100.0 * 2.0, accuracy: 0.5)
        XCTAssertEqual(d2Box.screenBounds.minY, 0.0 + 100.0 * 2.0, accuracy: 0.5)
        XCTAssertEqual(d2Box.screenBounds.width, 200.0 * 2.0, accuracy: 0.5)
        XCTAssertEqual(d2Box.screenBounds.height, 100.0 * 2.0, accuracy: 0.5)

        // Verify Display 2's ink text1 rendered with Display 2's normalized coords, ptScale, AND dark-backdrop contrast.
        let d2Label = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Display Two Note" }))
        XCTAssertEqual(d2Label.displayID, display2ID)
        XCTAssertEqual(d2Label.x, 320.0 / 1280.0, accuracy: 0.001)
        XCTAssertEqual(d2Label.y, 180.0 / 720.0, accuracy: 0.001)
        XCTAssertEqual(d2Label.fontSize, 48.0, accuracy: 0.5, "Font size 24 * Display 2 scale 2.0 must be 48pt on first sync")
        XCTAssertEqual(d2Label.color, "black", "Dark Display 2 backdrop must yield black text on white pill on first sync")
        XCTAssertEqual(d2Label.backgroundColor, "white")

        // Step 4: Switch back to Display 1 via ONE captureLatestFrame call and verify immediate Display 1 geometry & light contrast.
        nextFrameBox.value = display1Frame
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        let d1BoxReturned = try XCTUnwrap(state.drawnShapes.first(where: { $0.shapeID == "d1_box" }))
        XCTAssertEqual(d1BoxReturned.displayID, display1ID)
        XCTAssertEqual(d1BoxReturned.screenBounds.minX, 50.0, accuracy: 0.5)
        XCTAssertEqual(d1BoxReturned.screenBounds.minY, 60.0, accuracy: 0.5)
        XCTAssertEqual(d1BoxReturned.screenBounds.width, 200.0, accuracy: 0.5)
        XCTAssertEqual(d1BoxReturned.screenBounds.height, 100.0, accuracy: 0.5)

        let d1LabelReturned = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Display One Note" }))
        XCTAssertEqual(d1LabelReturned.displayID, display1ID)
        XCTAssertEqual(d1LabelReturned.x, 360.0 / 1440.0, accuracy: 0.001)
        XCTAssertEqual(d1LabelReturned.y, 225.0 / 900.0, accuracy: 0.001)
        XCTAssertEqual(d1LabelReturned.fontSize, 24.0, accuracy: 0.5)
        XCTAssertEqual(d1LabelReturned.color, "white")
        XCTAssertEqual(d1LabelReturned.backgroundColor, "black")
    }

    // MARK: - 2. Multi-display composed capture preserves uncomposed primary backdrop (#27) AND updates coordinateSpace before sync (#35)

    @MainActor
    func testMultiDisplayComposedDisplaySwitchPreservesUncomposedBackdropAndUpdatesCoordinateSpaceBeforeSync() async throws {
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let display1ID: CGDirectDisplayID = 101
        let display2ID: CGDirectDisplayID = 202
        let display1Bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let display2Bounds = CGRect(x: 1440, y: 0, width: 2560, height: 1440)

        let displays = [
            DisplayDescriptor(displayID: display1ID, bounds: display1Bounds, backingScaleFactor: 2.0, isMain: true, name: "Built-in"),
            DisplayDescriptor(displayID: display2ID, bounds: display2Bounds, backingScaleFactor: 2.0, isMain: false, name: "External")
        ]

        let display1Frame = try makeSolidFrame(
            displayID: display1ID,
            screenRect: display1Bounds,
            imageWidth: 1440,
            imageHeight: 900,
            backingScaleFactor: 2.0,
            luminance: 1.0
        )
        let display2PrimaryFrame = try makeIssue27DarkTopWhiteBottomFrame(
            displayID: display2ID,
            screenRect: display2Bounds,
            imageWidth: 1280,
            imageHeight: 720,
            backingScaleFactor: 2.0
        )

        let nextFrameBox = Issue35LockedBox<CapturedFrame>(display2PrimaryFrame)
        let env = DesktopEnvironment(captureFrame: { _ in nextFrameBox.value })
        let session = DesktopSession(
            state: state,
            realtime: ProtocolRecordingMockTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: env
        )
        session.onlineDisplaysProvider = { displays }

        // Seed Display 2 overlays (ink text1 sits at ny = 590/720 ~= 0.82 inside Display 2's dark top 90%).
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: true)
        let d2Bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 100,200,300,350 green id d2_composed_box", pictureBounds: d2Bounds)
        )
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 20 640,590:Bottom Dark Zone", pictureBounds: d2Bounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        // Switch to Display 1 (pure white light backdrop, composed with strip).
        nextFrameBox.value = display1Frame
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: true)
        XCTAssertEqual(state.activeCapturedDisplayID, display1ID)

        // Switch BACK to Display 2 with multi-display strip composition in ONE call (no manual sync).
        nextFrameBox.value = display2PrimaryFrame
        let composedOpt = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: true)
        let composed = try XCTUnwrap(composedOpt)

        XCTAssertNotNil(session.lastMultiDisplayLayout, "Multi-display capture should compose thumbnail strip")
        XCTAssertGreaterThan(composed.cgImage.height, 720, "Composed image should include appended thumbnail strip")
        XCTAssertTrue(
            composed.backdropCGImage === display2PrimaryFrame.cgImage,
            "Composed frame must preserve uncomposed primary Display 2 backdropCGImage (#27)"
        )
        XCTAssertEqual(session.commandExecutor.coordinateSpace.screenBounds, display2Bounds)

        // Verify box projected with Display 2's coordinateSpace on the very first sync.
        let d2Box = try XCTUnwrap(state.drawnShapes.first(where: { $0.shapeID == "d2_composed_box" }))
        XCTAssertEqual(d2Box.displayID, display2ID)
        XCTAssertEqual(d2Box.screenBounds.minX, 1440.0 + 100.0 * 2.0, accuracy: 0.5)
        XCTAssertEqual(d2Box.screenBounds.minY, 200.0 * 2.0, accuracy: 0.5)
        XCTAssertEqual(d2Box.screenBounds.width, 200.0 * 2.0, accuracy: 0.5)
        XCTAssertEqual(d2Box.screenBounds.height, 150.0 * 2.0, accuracy: 0.5)

        // Verify ink text1 at ny=0.82 sampled the UNCOMPOSED Display 2 dark region (not Display 1 light backdrop
        // and not the strip-shifted bright bottom edge!).
        let d2Label = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Bottom Dark Zone" }))
        XCTAssertEqual(d2Label.displayID, display2ID)
        XCTAssertEqual(d2Label.x, 640.0 / 1280.0, accuracy: 0.001)
        XCTAssertEqual(d2Label.y, 590.0 / 720.0, accuracy: 0.001)
        XCTAssertEqual(d2Label.color, "black", "Uncomposed Display 2 dark top 90% must resolve black-on-white pill")
        XCTAssertEqual(d2Label.backgroundColor, "white")
    }

    // MARK: - 3. Fallback-encoded uncomposed frame on display switch also enforces atomic order

    @MainActor
    func testFallbackJPEGEncodeDisplaySwitchEnforcesAtomicOrder() async throws {
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let display1ID: CGDirectDisplayID = 101
        let display2ID: CGDirectDisplayID = 202
        let display1Bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let display2Bounds = CGRect(x: 1440, y: 0, width: 2560, height: 1440)

        let display1Frame = try makeSolidFrame(
            displayID: display1ID,
            screenRect: display1Bounds,
            imageWidth: 1440,
            imageHeight: 900,
            luminance: 1.0
        )
        let display2EmptyJPEGFrame = try makeSolidFrame(
            displayID: display2ID,
            screenRect: display2Bounds,
            imageWidth: 1280,
            imageHeight: 720,
            luminance: 0.0,
            emptyJPEG: true
        )

        let nextFrameBox = Issue35LockedBox<CapturedFrame>(display2EmptyJPEGFrame)
        let env = DesktopEnvironment(captureFrame: { _ in nextFrameBox.value })
        let session = DesktopSession(
            state: state,
            realtime: ProtocolRecordingMockTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: env
        )

        // Seed Display 2 overlay.
        let firstFallbackOpt = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        let firstFallback = try XCTUnwrap(firstFallbackOpt)
        XCTAssertFalse(firstFallback.jpegData.isEmpty, "Fallback JPEG path must encode non-empty bytes")
        let d2Bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 22 640,360:Fallback Dark Note", pictureBounds: d2Bounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        // Switch to Display 1 (light), then back to Display 2 via fallback JPEG path.
        nextFrameBox.value = display1Frame
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        nextFrameBox.value = display2EmptyJPEGFrame
        let returnedOpt = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        let returned = try XCTUnwrap(returnedOpt)
        XCTAssertFalse(returned.jpegData.isEmpty)
        XCTAssertEqual(session.commandExecutor.coordinateSpace.screenBounds, display2Bounds)

        let d2Label = try XCTUnwrap(state.floatingLabels.first(where: { $0.text == "Fallback Dark Note" }))
        XCTAssertEqual(d2Label.displayID, display2ID)
        XCTAssertEqual(d2Label.color, "black")
        XCTAssertEqual(d2Label.backgroundColor, "white")
    }

    // MARK: - 4. RealtimeTransport protocol dispatch & zero concrete Responses* downcasts

    @MainActor
    func testRealtimeTransportProtocolDispatchesGeometrySyncAndResetWithoutResponsesDowncasts() async throws {
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let frame = try makeSolidFrame(
            displayID: 101,
            screenRect: CGRect(x: 0, y: 0, width: 1584, height: 891),
            imageWidth: 1056,
            imageHeight: 594,
            luminance: 0.2
        )
        let mock = ProtocolRecordingMockTransport()
        let session = DesktopSession(
            state: state,
            realtime: mock,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(captureFrame: { _ in frame })
        )

        session.submitTextPrompt("Inspect screen")
        let synced = await waitUntil {
            let hasGeo = await !mock.syncGeometryCalls.isEmpty
            let hasText = await !mock.sentTexts.isEmpty
            return hasGeo && hasText
        }
        XCTAssertTrue(synced, "DesktopSession should invoke syncPictureGeometry via RealtimeTransport protocol")

        let calls = await mock.syncGeometryCalls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.pictureWidth, 1056)
        XCTAssertEqual(calls.first?.pictureHeight, 594)
        XCTAssertEqual(calls.first?.displayPointsPerPixel ?? 0, 1.5, accuracy: 0.01)

        await session.resetForNextEvalCase()
        let resets = await mock.resetCalls
        XCTAssertEqual(resets, [false], "resetForNextEvalCase should invoke resetConversation via RealtimeTransport protocol")

        // Verify concrete ResponsesClient and ResponsesVoiceDirectTransport both witness RealtimeTransport dynamically.
        let cfg = EnvConfig(values: [:])
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: false)
        let responsesClient = ResponsesClient(
            config: cfg,
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "test-key"] }
        )
        let responsesAsProtocol: any RealtimeTransport = responsesClient
        let responsesInstructionsBefore = await responsesClient.conversationSnapshot().instructions
        let responsesChars = await responsesAsProtocol.syncPictureGeometry(
            pictureWidth: 1056,
            pictureHeight: 594,
            displayPointsPerPixel: 1.5,
            cursorSpeedPreset: .fast
        )
        XCTAssertNotNil(responsesChars, "ResponsesClient must witness RealtimeTransport.syncPictureGeometry")
        XCTAssertGreaterThan(responsesChars ?? 0, 100)
        let responsesInstructionsAfter = await responsesClient.conversationSnapshot().instructions
        XCTAssertEqual(
            responsesInstructionsAfter,
            responsesInstructionsBefore,
            "ResponsesClient.syncPictureGeometry must keep Tier-1 instructions immutable for KV cache stability"
        )
        XCTAssertFalse(
            responsesInstructionsAfter.contains("1056x594"),
            "Dynamic picture dimensions belong in Tier-2 TurnState, never Tier-1 instructions"
        )
        await responsesAsProtocol.resetConversation(rotateCacheKey: true)

        let directTransport = ResponsesVoiceDirectTransport(
            config: cfg,
            auth: AuthProvider(config: cfg),
            telemetry: telemetry
        )
        let directAsProtocol: any RealtimeTransport = directTransport
        let directChars = await directAsProtocol.syncPictureGeometry(
            pictureWidth: 1056,
            pictureHeight: 594,
            displayPointsPerPixel: 1.5,
            cursorSpeedPreset: .fast
        )
        XCTAssertNotNil(directChars, "ResponsesVoiceDirectTransport must witness RealtimeTransport.syncPictureGeometry")
        XCTAssertGreaterThan(directChars ?? 0, 100)
        await directAsProtocol.resetConversation(rotateCacheKey: false)

        // Guard against reintroducing `as? Responses` downcasts into DesktopSession or its extracted coordinators.
        let skydiveDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // CopilotSkydiveTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // swift
            .appendingPathComponent("Sources/CopilotSkydive/Skydive", isDirectory: true)
        for filename in [
            "DesktopSession.swift",
            "DesktopOverlayProjector.swift",
            "SessionCaptureCoordinator.swift",
            "AdaptiveWaitController.swift"
        ] {
            let fileURL = skydiveDir.appendingPathComponent(filename)
            let source = try String(contentsOf: fileURL, encoding: .utf8)
            XCTAssertFalse(
                source.contains("as? Responses"),
                "\(filename) must not contain concrete `as? Responses` downcasts"
            )
        }
    }

    // MARK: - 5. P2 polish: syncInkLayerToAppState preserves non-pen vector shapes named with "ink_" prefix

    @MainActor
    func testSyncInkLayerPreservesVectorShapeWithInkPrefixedID() async throws {
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let frame = try makeSolidFrame(
            displayID: 101,
            screenRect: CGRect(x: 0, y: 0, width: 1280, height: 800),
            imageWidth: 1280,
            imageHeight: 800,
            luminance: 0.2
        )
        let session = DesktopSession(
            state: state,
            realtime: ProtocolRecordingMockTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(captureFrame: { _ in frame })
        )
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        let bounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 800)
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("box 100,100,260,220 red id ink_box", pictureBounds: bounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        // Trigger another ink-layer sync with zero pen strokes in inkLayer: vector `ink_box` must survive.
        _ = try await session.executeCommandForTesting(
            try DesktopCommandSyntax.parseCommandLine("ink text1 white 20 300,300:Keep Ink Box", pictureBounds: bounds)
        )
        session.syncDrawingOverlayToAppStateForTesting()

        let survivingBox = state.drawnShapes.first(where: { $0.shapeID == "ink_box" })
        XCTAssertNotNil(survivingBox, "Vector shape named `ink_box` must not be swept by ink-stroke sync")
        XCTAssertEqual(survivingBox?.kind, .rect)
    }
}
