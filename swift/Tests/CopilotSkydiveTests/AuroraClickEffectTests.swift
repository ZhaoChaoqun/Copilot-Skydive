import AppKit
import Combine
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

private actor ClickEffectStubRealtimeTransport: RealtimeTransport {
    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {}
    func connect() async throws {}
    func disconnect() async {}
    func connected() async -> Bool { true }
    func appendAudioPCM16(_ pcmData: Data) async {}
    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {}
    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func createResponse() async throws {}
    func cancelResponse() async {}
    func resetConversation(rotateCacheKey: Bool) async {}
}

final class AuroraClickEffectTests: XCTestCase {

    @MainActor
    private func makeIsolatedState() throws -> (state: AppState, defaults: UserDefaults, cleanup: () -> Void) {
        let suiteName = "skydive.test.aurora.click.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let state = AppState(userDefaults: defaults)
        return (state, defaults, { defaults.removePersistentDomain(forName: suiteName) })
    }

    private func makeWindowEntry(
        pid: pid_t,
        layer: Any? = 0,
        alpha: Any? = 1.0,
        bounds: CGRect?,
        onscreen: Bool? = true
    ) -> [String: Any] {
        var dict: [String: Any] = [
            kCGWindowOwnerPID as String: NSNumber(value: pid)
        ]
        if let layer {
            dict[kCGWindowLayer as String] = layer
        }
        if let alpha {
            dict[kCGWindowAlpha as String] = alpha
        }
        if let bounds {
            dict[kCGWindowBounds as String] = [
                "X": Double(bounds.origin.x),
                "Y": Double(bounds.origin.y),
                "Width": Double(bounds.size.width),
                "Height": Double(bounds.size.height)
            ]
        }
        if let onscreen {
            dict[kCGWindowIsOnscreen as String] = NSNumber(value: onscreen)
        }
        return dict
    }

    private func makeSplitBackdropFrame(
        displayID: CGDirectDisplayID,
        screenRect: CGRect,
        imageWidth: Int = 1280,
        imageHeight: Int = 720,
        windowFrame: CGRect? = nil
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
        // Left half dark (luma ~0.08), right half bright (luma ~0.94).
        ctx.setFillColor(red: 0.08, green: 0.08, blue: 0.08, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: imageWidth / 2, height: imageHeight))
        ctx.setFillColor(red: 0.94, green: 0.94, blue: 0.94, alpha: 1.0)
        ctx.fill(CGRect(x: imageWidth / 2, y: 0, width: imageWidth / 2, height: imageHeight))
        let img = try XCTUnwrap(ctx.makeImage())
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
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            geometry: geom,
            thumbnail: [UInt8](repeating: 128, count: 640),
            capturedAt: CFAbsoluteTimeGetCurrent(),
            windowFrame: windowFrame,
            backdropCGImage: img
        )
    }

    // MARK: - 1. AuroraClickEffectMath.evaluate & Container Resolution

    func testAuroraClickEffectMathCurvePhasesMaxRadiusAndFinishState() {
        let duration: TimeInterval = 1.05
        let rect = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let centerOrigin = CGPoint(x: 500, y: 400)
        let cornerOrigin = CGPoint(x: 10, y: 10)

        // Corner click must sweep substantially farther than center click to reach the farthest corner.
        let centerMaxR = AuroraClickEffectMath.maxSweepRadius(origin: centerOrigin, containerRect: rect)
        let cornerMaxR = AuroraClickEffectMath.maxSweepRadius(origin: cornerOrigin, containerRect: rect)
        XCTAssertEqual(centerMaxR, hypot(500.0, 400.0) + AuroraClickEffectMath.defaultFeatherMargin, accuracy: 0.01)
        XCTAssertEqual(cornerMaxR, hypot(990.0, 790.0) + AuroraClickEffectMath.defaultFeatherMargin, accuracy: 0.01)
        XCTAssertGreaterThan(cornerMaxR, centerMaxR * 1.65)

        // t = 0 (and slight negative display-link skew) -> crisp impact flash, zero edge glow, not finished.
        let f0 = AuroraClickEffectMath.evaluate(elapsed: 0.0, duration: duration, origin: centerOrigin, containerRect: rect)
        let fNeg = AuroraClickEffectMath.evaluate(elapsed: -0.01, duration: duration, origin: centerOrigin, containerRect: rect)
        XCTAssertEqual(f0, fNeg)
        XCTAssertEqual(f0.progress, 0.0, accuracy: 1e-6)
        XCTAssertFalse(f0.isFinished)
        XCTAssertEqual(f0.impactFlashOpacity, 1.0, accuracy: 1e-6)
        XCTAssertEqual(f0.shockwaveOpacity, 0.0, accuracy: 1e-6)
        XCTAssertEqual(f0.edgeGlowOpacity, 0.0, accuracy: 1e-6)
        XCTAssertEqual(f0.edgeGlowAngleDegrees, 0.0, accuracy: 1e-6)
        XCTAssertLessThanOrEqual(f0.shockwaveRadius, 15.0)

        // Peak shockwave (t = 0.20): full shockwave opacity, expanding radius, edge glow beginning to rise.
        let fWave = AuroraClickEffectMath.evaluate(
            elapsed: duration * 0.20,
            duration: duration,
            origin: centerOrigin,
            containerRect: rect
        )
        XCTAssertFalse(fWave.isFinished)
        XCTAssertEqual(fWave.shockwaveOpacity, 1.0, accuracy: 1e-6)
        XCTAssertGreaterThan(fWave.shockwaveRadius, f0.shockwaveRadius + 150.0)
        XCTAssertGreaterThan(fWave.shockwaveThickness, 48.0)
        XCTAssertGreaterThan(fWave.edgeGlowOpacity, 0.0)
        XCTAssertGreaterThan(fWave.impactFlashOpacity, 0.0)

        // Peak edge glow (t = 0.44 inside 0.30...0.58): full edge glow, impact flash gone.
        let fEdgePeak = AuroraClickEffectMath.evaluate(
            elapsed: duration * 0.44,
            duration: duration,
            origin: centerOrigin,
            containerRect: rect
        )
        XCTAssertFalse(fEdgePeak.isFinished)
        XCTAssertEqual(fEdgePeak.impactFlashOpacity, 0.0, accuracy: 1e-6)
        XCTAssertEqual(fEdgePeak.edgeGlowOpacity, 1.0, accuracy: 1e-6)
        XCTAssertGreaterThan(fEdgePeak.shockwaveRadius, fWave.shockwaveRadius)
        XCTAssertGreaterThan(fEdgePeak.edgeGlowAngleDegrees, fWave.edgeGlowAngleDegrees)

        // Late fade (t = 0.85): shockwave faded out, edge glow smoothly decaying, rotation still advancing.
        let fLate = AuroraClickEffectMath.evaluate(
            elapsed: duration * 0.85,
            duration: duration,
            origin: centerOrigin,
            containerRect: rect
        )
        XCTAssertFalse(fLate.isFinished)
        XCTAssertEqual(fLate.shockwaveOpacity, 0.0, accuracy: 1e-6)
        XCTAssertGreaterThan(fLate.edgeGlowOpacity, 0.0)
        XCTAssertLessThan(fLate.edgeGlowOpacity, 1.0)
        XCTAssertGreaterThan(fLate.edgeGlowAngleDegrees, fEdgePeak.edgeGlowAngleDegrees)

        // t >= 1.0 and invalid duration -> isFinished == true, all opacities strictly 0.0.
        for finishedElapsed in [duration, duration * 1.5] {
            let fDone = AuroraClickEffectMath.evaluate(
                elapsed: finishedElapsed,
                duration: duration,
                origin: centerOrigin,
                containerRect: rect
            )
            XCTAssertTrue(fDone.isFinished)
            XCTAssertEqual(fDone.progress, 1.0, accuracy: 1e-6)
            XCTAssertEqual(fDone.shockwaveOpacity, 0.0, accuracy: 1e-6)
            XCTAssertEqual(fDone.impactFlashOpacity, 0.0, accuracy: 1e-6)
            XCTAssertEqual(fDone.edgeGlowOpacity, 0.0, accuracy: 1e-6)
            XCTAssertEqual(fDone.edgeGlowAngleDegrees, AuroraClickEffectMath.edgeGlowTotalSweepDegrees, accuracy: 1e-6)
        }
        let fZeroDur = AuroraClickEffectMath.evaluate(elapsed: 0.1, duration: 0.0, origin: centerOrigin, containerRect: rect)
        XCTAssertTrue(fZeroDur.isFinished)
        XCTAssertEqual(fZeroDur.edgeGlowOpacity, 0.0, accuracy: 1e-6)
    }

    func testAuroraClickEffectMathResolveContainerFallbacks() {
        let canvasSize = CGSize(width: 1512, height: 982)

        // Normal on-screen window gets 12pt continuous corner radius.
        let win = CGRect(x: 100, y: 80, width: 900, height: 640)
        let resolvedWin = AuroraClickEffectMath.resolveContainer(targetWindowLocalRect: win, canvasSize: canvasSize)
        XCTAssertEqual(resolvedWin.rect, win)
        XCTAssertEqual(resolvedWin.cornerRadius, 12.0, accuracy: 1e-6)

        // Nil target window falls back to full display bounds with 0pt corner radius.
        let resolvedNil = AuroraClickEffectMath.resolveContainer(targetWindowLocalRect: nil, canvasSize: canvasSize)
        XCTAssertEqual(resolvedNil.rect, CGRect(origin: .zero, size: canvasSize))
        XCTAssertEqual(resolvedNil.cornerRadius, 0.0, accuracy: 1e-6)

        // Window entirely on another display falls back to active display bounds with 0pt corner radius.
        let otherDisplayWin = CGRect(x: 1800, y: 100, width: 800, height: 600)
        let resolvedOther = AuroraClickEffectMath.resolveContainer(targetWindowLocalRect: otherDisplayWin, canvasSize: canvasSize)
        XCTAssertEqual(resolvedOther.rect, CGRect(origin: .zero, size: canvasSize))
        XCTAssertEqual(resolvedOther.cornerRadius, 0.0, accuracy: 1e-6)
    }

    func testAuroraClickEffectMathCrossDisplayOriginGuard() {
        let canvasSize = CGSize(width: 1512, height: 982)

        // Points inside the active display (and within the 8pt edge margin) are allowed.
        XCTAssertTrue(AuroraClickEffectMath.isOriginWithinCanvas(CGPoint(x: 756, y: 491), canvasSize: canvasSize))
        XCTAssertTrue(AuroraClickEffectMath.isOriginWithinCanvas(CGPoint(x: 0, y: 0), canvasSize: canvasSize))
        XCTAssertTrue(AuroraClickEffectMath.isOriginWithinCanvas(CGPoint(x: -7.5, y: 500), canvasSize: canvasSize))
        XCTAssertTrue(AuroraClickEffectMath.isOriginWithinCanvas(CGPoint(x: 1519.5, y: 989.5), canvasSize: canvasSize))

        // Points from another display (e.g., Display 1 ripple after activeCapturedDisplayID switches to Display 2)
        // must be rejected so they never leak as a full-screen edge glow.
        XCTAssertFalse(AuroraClickEffectMath.isOriginWithinCanvas(CGPoint(x: -400, y: 491), canvasSize: canvasSize))
        XCTAssertFalse(AuroraClickEffectMath.isOriginWithinCanvas(CGPoint(x: 1900, y: 491), canvasSize: canvasSize))
        XCTAssertFalse(AuroraClickEffectMath.isOriginWithinCanvas(CGPoint(x: 756, y: -20), canvasSize: canvasSize))
        XCTAssertFalse(AuroraClickEffectMath.isOriginWithinCanvas(CGPoint(x: 756, y: 1020), canvasSize: canvasSize))
        XCTAssertFalse(AuroraClickEffectMath.isOriginWithinCanvas(CGPoint(x: CGFloat.nan, y: 100), canvasSize: canvasSize))
        XCTAssertFalse(AuroraClickEffectMath.isOriginWithinCanvas(CGPoint(x: 100, y: 100), canvasSize: .zero))
    }

    // MARK: - 2. ClickEffectWindowResolver

    func testClickEffectWindowResolverSkipsInvalidLayersOwnPIDAndPicksFrontmostNormalWindow() {
        let ownPID: pid_t = 4242
        let targetPoint = CGPoint(x: 500, y: 400)

        let frontAppRect = CGRect(x: 200, y: 150, width: 800, height: 600)
        let backAppRect = CGRect(x: 0, y: 0, width: 1500, height: 950)

        let windows: [[String: Any]] = [
            // Own overlay panel covering the whole display — MUST skip.
            makeWindowEntry(pid: ownPID, layer: 0, alpha: 1.0, bounds: backAppRect),
            // Non-zero layers (floating HUD, menu bar, desktop wallpaper, missing layer) — MUST skip.
            makeWindowEntry(pid: 1001, layer: 24, alpha: 1.0, bounds: backAppRect),
            makeWindowEntry(pid: 1002, layer: 3, alpha: 1.0, bounds: backAppRect),
            makeWindowEntry(pid: 1003, layer: -2147483623, alpha: 1.0, bounds: backAppRect),
            makeWindowEntry(pid: 1004, layer: nil, alpha: 1.0, bounds: backAppRect),
            // Near-zero alpha windows — MUST skip.
            makeWindowEntry(pid: 1005, layer: 0, alpha: 0.0, bounds: backAppRect),
            makeWindowEntry(pid: 1006, layer: 0, alpha: 0.01, bounds: backAppRect),
            // Tiny helper windows smaller than 120×80pt — MUST skip.
            makeWindowEntry(pid: 1007, layer: 0, alpha: 1.0, bounds: CGRect(x: 450, y: 380, width: 119, height: 120)),
            makeWindowEntry(pid: 1008, layer: 0, alpha: 1.0, bounds: CGRect(x: 450, y: 380, width: 200, height: 79)),
            // Missing or malformed bounds (fail closed) — MUST skip.
            makeWindowEntry(pid: 1009, layer: 0, alpha: 1.0, bounds: nil),
            [
                kCGWindowOwnerPID as String: NSNumber(value: 1010),
                kCGWindowLayer as String: NSNumber(value: 0),
                kCGWindowAlpha as String: NSNumber(value: 1.0),
                kCGWindowBounds as String: ["X": "bad", "Y": 0]
            ],
            // Offscreen window — MUST skip.
            makeWindowEntry(pid: 1011, layer: 0, alpha: 1.0, bounds: backAppRect, onscreen: false),
            // Valid frontmost external app window containing `targetPoint` — MUST select!
            makeWindowEntry(pid: 2001, layer: 0, alpha: 0.98, bounds: frontAppRect),
            // Larger valid external app window behind it — MUST NOT preempt frontAppRect.
            makeWindowEntry(pid: 2002, layer: 0, alpha: 1.0, bounds: backAppRect)
        ]

        let resolved = ClickEffectWindowResolver.resolveWindowRect(
            at: targetPoint,
            windowList: windows,
            ownPID: ownPID
        )
        XCTAssertEqual(resolved, frontAppRect)

        // Clicking empty desktop / outside all normal windows returns nil.
        let emptyDesktop = ClickEffectWindowResolver.resolveWindowRect(
            at: CGPoint(x: 1900, y: 50),
            windowList: windows,
            ownPID: ownPID
        )
        XCTAssertNil(emptyDesktop)

        // Non-finite coordinates fail closed.
        XCTAssertNil(
            ClickEffectWindowResolver.resolveWindowRect(
                at: CGPoint(x: CGFloat.nan, y: 100),
                windowList: windows,
                ownPID: ownPID
            )
        )
    }

    // MARK: - 3. ClickEffectStyle Persistence, .off Guard, Concurrent Cap & Backdrop Contrast

    @MainActor
    func testClickEffectStylePersistenceOffGuardAndConcurrentCap() throws {
        let (state, defaults, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        // Default style is `.aurora` when UserDefaults is empty.
        XCTAssertEqual(ClickEffectStyle.loadSaved(defaults: defaults), .aurora)
        XCTAssertEqual(state.clickEffectStyle, .aurora)

        // Persistence round-trip across all cases.
        for style in ClickEffectStyle.allCases {
            style.save(defaults: defaults)
            XCTAssertEqual(ClickEffectStyle.loadSaved(defaults: defaults), style)
            XCTAssertFalse(style.menuTitle.isEmpty)
        }
        // Invalid stored token falls back safely to `.aurora`.
        defaults.set("unknown_style", forKey: ClickEffectStyle.userDefaultsKey)
        XCTAssertEqual(ClickEffectStyle.loadSaved(defaults: defaults), .aurora)

        // `.off` suppresses ripple creation while still incrementing `agentCursorClickPulse`.
        state.setClickEffectStyle(.off, persist: true)
        XCTAssertEqual(ClickEffectStyle.loadSaved(defaults: defaults), .off)
        let pulseBefore = state.agentCursorClickPulse
        state.triggerClickRipple(at: CGPoint(x: 320, y: 240))
        XCTAssertEqual(state.agentCursorClickPulse, pulseBefore + 1)
        XCTAssertTrue(state.clickRipples.isEmpty, ".off must not append any ClickRipple")

        // Concurrent ripple cap <= 4 (drops oldest during rapid bursts) & default durations match style.
        state.setClickEffectStyle(.spark, persist: true)
        for idx in 1...6 {
            state.triggerClickRipple(
                at: CGPoint(x: CGFloat(idx * 100), y: 200),
                targetWindowRect: CGRect(x: 0, y: 0, width: 800, height: 600),
                isDarkBackdrop: idx % 2 == 0
            )
        }
        XCTAssertEqual(state.clickRipples.count, AppState.maxConcurrentClickRipples)
        XCTAssertEqual(state.clickRipples.map { Int($0.screenPoint.x) }, [300, 400, 500, 600])
        XCTAssertTrue(state.clickRipples.allSatisfy { $0.style == .spark && abs($0.duration - 1.05) < 1e-6 })

        // Classic override uses compact 0.85s duration.
        state.triggerClickRipple(at: CGPoint(x: 900, y: 300), style: .classic)
        let classic = try XCTUnwrap(state.clickRipples.last)
        XCTAssertEqual(classic.style, .classic)
        XCTAssertEqual(classic.duration, 0.85, accuracy: 1e-6)
    }

    @MainActor
    func testClickRippleCappedSingleBroadcastAndAsyncExpiryReturnsToIdle() async throws {
        let (state, _, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        state.setClickEffectStyle(.classic, persist: false)
        // Fill up to the concurrent cap (4).
        for idx in 1...AppState.maxConcurrentClickRipples {
            state.triggerClickRipple(at: CGPoint(x: CGFloat(idx * 100), y: 200), style: .classic)
        }
        XCTAssertEqual(state.clickRipples.count, AppState.maxConcurrentClickRipples)

        // Triggering one more while capped must emit only 1 `$clickRipples` update (single assignment),
        // not 2 (removeFirst + append).
        var rippleEmissions = 0
        let cancellable = state.$clickRipples
            .dropFirst()
            .sink { _ in
                rippleEmissions += 1
            }
        defer { cancellable.cancel() }

        state.triggerClickRipple(at: CGPoint(x: 500, y: 200), style: .classic)
        XCTAssertEqual(state.clickRipples.count, AppState.maxConcurrentClickRipples)
        XCTAssertEqual(rippleEmissions, 1, "Capped triggerClickRipple must mutate locally and assign once")

        // After duration (0.85s) + 0.08s buffer, all ripples expire cleanly to empty (0% idle CPU invariant),
        // and the already-evicted first ripple must not emit an extra redundant removal.
        let expired = await waitUntil(timeoutSeconds: 2.0) {
            await MainActor.run { state.clickRipples.isEmpty }
        }
        XCTAssertTrue(expired, "All click ripples must expire to empty after duration + 0.08s")
        XCTAssertEqual(
            rippleEmissions,
            1 + AppState.maxConcurrentClickRipples,
            "Only the 4 surviving ripples should emit removal updates; evicted ripple must not trigger redundant broadcast"
        )
    }

    @MainActor
    func testDesktopSessionResolvesClickBackdropContrastAtPtScale2AndWindowFrameFallback() async throws {
        let (state, _, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let displayBounds = CGRect(x: 1512, y: 0, width: 2560, height: 1440) // ptScale = 2.0 on secondary display
        let windowRect = CGRect(x: 1700, y: 120, width: 1200, height: 800)
        let frame = try makeSplitBackdropFrame(
            displayID: 202,
            screenRect: displayBounds,
            imageWidth: 1280,
            imageHeight: 720,
            windowFrame: windowRect
        )
        let session = DesktopSession(
            state: state,
            realtime: ClickEffectStubRealtimeTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(captureFrame: { _ in frame }),
            executorSettings: DesktopInput.Settings(postEvents: false)
        )
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        // Left half of secondary display (screen x = 1512 + 400 = 1912) is dark backdrop.
        let darkPt = CGPoint(x: 1912, y: 500)
        XCTAssertTrue(session.resolveClickIsDarkBackdrop(at: darkPt))
        XCTAssertEqual(session.resolveClickTargetWindowRect(at: darkPt), windowRect)

        // Right half of secondary display (screen x = 1512 + 2100 = 3612) is bright backdrop and outside windowRect.
        let lightPt = CGPoint(x: 3612, y: 500)
        XCTAssertFalse(session.resolveClickIsDarkBackdrop(at: lightPt))
        XCTAssertNil(session.resolveClickTargetWindowRect(at: lightPt))

        // Cross-display points outside `space.screenBounds` must NOT clamp onto this display's edges;
        // both off-left (adjacent to dark half) and off-right (adjacent to bright half) must fall back to system appearance.
        let expectedAppearanceDark = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        XCTAssertEqual(session.resolveClickIsDarkBackdrop(at: CGPoint(x: 400, y: 500)), expectedAppearanceDark)
        XCTAssertEqual(session.resolveClickIsDarkBackdrop(at: CGPoint(x: 4500, y: 500)), expectedAppearanceDark)

        // Live WindowServer lookup semantics:
        // Enable `postEvents` with an injected lookup so tests never query the host WindowServer.
        var liveSettings = session.commandExecutor.settings
        liveSettings.postEvents = true
        session.commandExecutor.updateSettings(liveSettings)

        // 1. Authoritative empty-desktop miss (`.resolved(nil)`) must return `nil` rather than falling back to stale `windowRect`.
        XCTAssertNil(
            session.resolveClickTargetWindowRect(at: darkPt, liveWindowLookup: { _ in .resolved(nil) }),
            "Authoritative empty-desktop hit from WindowServer must never resurrect stale latestFrame.windowFrame"
        )

        // 2. Authoritative live window hit returns the live rect directly.
        let liveRect = CGRect(x: 1800, y: 200, width: 640, height: 480)
        XCTAssertEqual(
            session.resolveClickTargetWindowRect(at: darkPt, liveWindowLookup: { _ in .resolved(liveRect) }),
            liveRect
        )

        // 3. Only when WindowServer is `.unavailable` does live mode fall back to `latestFrame.windowFrame`.
        XCTAssertEqual(
            session.resolveClickTargetWindowRect(at: darkPt, liveWindowLookup: { _ in .unavailable }),
            windowRect
        )
    }

    // MARK: - 4. MenuBarController Click-Effect Submenu Sync & Preview Action

    @MainActor
    func testMenuBarControllerClickEffectSubmenuSyncPersistenceAndPreviewAction() async throws {
        _ = NSApplication.shared
        let (state, defaults, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let menuBar = MenuBarController(state: state, onToggleComposer: {}, onFocusText: {})
        defer { menuBar.stop() }

        let submenu = try XCTUnwrap(menuBar.clickEffectSubmenuForTesting)
        let previewItem = try XCTUnwrap(menuBar.previewClickEffectMenuItemForTesting)

        // Initial default state: `.aurora` checked, preview enabled.
        XCTAssertEqual(menuBar.clickEffectMenuState(for: .aurora), .on)
        XCTAssertEqual(menuBar.clickEffectMenuState(for: .spark), .off)
        XCTAssertEqual(menuBar.clickEffectMenuState(for: .classic), .off)
        XCTAssertEqual(menuBar.clickEffectMenuState(for: .off), .off)
        XCTAssertTrue(previewItem.isEnabled)

        // Select `.spark` via menu action -> updates AppState, UserDefaults, and checkmarks.
        let sparkIndex = try XCTUnwrap(submenu.items.firstIndex(where: { $0.title == ClickEffectStyle.spark.menuTitle }))
        submenu.performActionForItem(at: sparkIndex)
        XCTAssertEqual(state.clickEffectStyle, .spark)
        XCTAssertEqual(ClickEffectStyle.loadSaved(defaults: defaults), .spark)
        XCTAssertEqual(menuBar.clickEffectMenuState(for: .spark), .on)
        XCTAssertEqual(menuBar.clickEffectMenuState(for: .aurora), .off)

        // Trigger "预览点击动效" -> appends a `.spark` ripple at display center.
        let previewIndex = try XCTUnwrap(submenu.items.firstIndex(where: { $0.title == "预览点击动效" }))
        submenu.performActionForItem(at: previewIndex)
        let previewRipple = try XCTUnwrap(state.clickRipples.last)
        XCTAssertEqual(previewRipple.style, .spark)
        XCTAssertNil(previewRipple.targetWindowRect)

        // Select `.off` via menu action -> disables preview item & persists `.off`.
        let offIndex = try XCTUnwrap(submenu.items.firstIndex(where: { $0.title == ClickEffectStyle.off.menuTitle }))
        submenu.performActionForItem(at: offIndex)
        XCTAssertEqual(state.clickEffectStyle, .off)
        XCTAssertEqual(ClickEffectStyle.loadSaved(defaults: defaults), .off)
        XCTAssertEqual(menuBar.clickEffectMenuState(for: .off), .on)
        XCTAssertFalse(previewItem.isEnabled)

        // External AppState mutation syncs menu checkmarks & re-enables preview via Combine.
        state.clickEffectStyle = .classic
        let synced = await waitUntil {
            await MainActor.run {
                menuBar.clickEffectMenuState(for: .classic) == .on
                    && menuBar.clickEffectMenuState(for: .off) == .off
                    && previewItem.isEnabled
            }
        }
        XCTAssertTrue(synced, "Combine binding must sync click effect submenu state on external AppState changes")
    }

    // MARK: - 5. Non-Input Overlay Contract Preserved With Active Aurora Ripples

    @MainActor
    func testEffectsPanelRemainsClickThroughWithActiveAuroraRipples() throws {
        _ = NSApplication.shared
        let (state, _, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let controller = DesktopCanvasPanelController(state: state)
        state.triggerClickRipple(
            at: CGPoint(x: 640, y: 360),
            targetWindowRect: CGRect(x: 120, y: 90, width: 1000, height: 680),
            isDarkBackdrop: true,
            style: .aurora
        )

        let panel = controller.effectsOverlayPanelForTesting
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
    }

    @MainActor
    func testCaptureIncludesOnlyVisibleBoardsPlattersAndDesktopInkEvenDuringRipples() throws {
        try XCTSkipUnless(EnvConfig.shared.overlayCapturable, "Overlay capture is disabled")
        _ = NSApplication.shared
        let (state, _, cleanup) = try makeIsolatedState()
        defer { cleanup() }
        let registry = CaptureVisibleOverlayWindowRegistry.shared
        let baseline = registry.snapshot.windowIDs
        func checkWindows(_ ids: Set<CGWindowID>, line: UInt = #line) {
            XCTAssertEqual(registry.snapshot.windowIDs, baseline.union(ids), line: line)
        }
        let controller = DesktopCanvasPanelController(state: state)
        defer { controller.hide() }

        state.activeExternalAppPID = 123
        controller.show()
        state.triggerClickRipple(at: CGPoint(x: 100, y: 120), style: .aurora)
        state.addHighlight(screenRect: CGRect(x: 100, y: 100, width: 80, height: 50), caption: "hint")
        checkWindows([])
        let rect = CGRect(x: 150, y: 150, width: 200, height: 120)
        state.upsertGlassPlatter(id: "backing", screenRect: rect, attachedAppPID: 123)
        let platter = try XCTUnwrap(controller.glassPlatterPanelForTesting(id: "backing"))
        let platterID = try XCTUnwrap(CGWindowID(exactly: platter.windowNumber))
        checkWindows([platterID])
        state.openFloatingCanvas(id: "board")
        state.upsertFloatingLabel(id: "title", text: "Board only", canvasID: "board")
        state.upsertFloatingLabel(id: "ink_text_1", text: "Preview", isStreaming: true)

        let board = try XCTUnwrap(controller.floatingCanvasPanelForTesting(id: "board"))
        let boardID = try XCTUnwrap(CGWindowID(exactly: board.windowNumber))
        let inkID = try XCTUnwrap(CGWindowID(exactly: controller.inkOverlayPanelForTesting.windowNumber))
        XCTAssertNotEqual(controller.effectsOverlayPanelForTesting.windowNumber, Int(inkID))
        checkWindows([boardID, platterID])
        state.upsertFloatingLabel(id: "ink_text_1", text: "Answer", attachedAppPID: 123, isStreaming: false)
        checkWindows([boardID, platterID, inkID])
        state.activeExternalAppPID = 456
        checkWindows([boardID])
        state.activeExternalAppPID = 123
        let restored = try XCTUnwrap(controller.glassPlatterPanelForTesting(id: "backing"))
        let restoredID = try XCTUnwrap(CGWindowID(exactly: restored.windowNumber))
        checkWindows([boardID, restoredID, inkID])
        restored.sharingType = .none
        state.clearFloatingLabels()
        checkWindows([boardID])

        state.closeFloatingCanvas(id: "board")
        checkWindows([])
        state.clearGlassPlatters()
        state.addShape(DrawnShape(kind: .circle, center: CGPoint(x: 100, y: 120), radius: 24))
        checkWindows([inkID])
        controller.hide()
        checkWindows([])
        controller.show()
        checkWindows([inkID])
        state.clearShapesOnly()
        checkWindows([])
    }

    @MainActor
    func testReprojectingDrawingsKeepsPlatterAndCaptureSnapshotStable() throws {
        try XCTSkipUnless(EnvConfig.shared.overlayCapturable, "Overlay capture is disabled")
        _ = NSApplication.shared
        let (state, _, cleanup) = try makeIsolatedState()
        defer { cleanup() }
        let session = DesktopSession(
            state: state, realtime: ClickEffectStubRealtimeTransport(),
            telemetry: TelemetryLogger(enabledOverride: false), executorSettings: DesktopInput.Settings(postEvents: false)
        )
        let controller = DesktopCanvasPanelController(state: state)
        controller.show()
        defer { controller.hide() }
        let registry = CaptureVisibleOverlayWindowRegistry.shared
        let baseline = registry.snapshot.windowIDs
        _ = try session.handleDrawingCommand(DesktopCommandSyntax.parseCommandLine("platter 120,120,360,230 tint black id backing"))
        let platter = try XCTUnwrap(controller.glassPlatterPanelForTesting(id: "backing"))
        let backing = try XCTUnwrap(CGWindowID(exactly: platter.windowNumber))
        XCTAssertEqual(registry.snapshot.windowIDs, baseline.union([backing]))
        _ = try session.handleDrawingCommand(DesktopCommandSyntax.parseCommandLine("label 160,160 white id answer : Answer"))
        let snapshot = registry.snapshot
        let ink = try XCTUnwrap(CGWindowID(exactly: controller.inkOverlayPanelForTesting.windowNumber))
        XCTAssertEqual(snapshot.windowIDs, baseline.union([backing, ink]))
        _ = try session.handleDrawingCommand(DesktopCommandSyntax.parseCommandLine("circle 420,400,50 cyan id mark"))
        XCTAssertTrue(platter === controller.glassPlatterPanelForTesting(id: "backing"))
        XCTAssertTrue(snapshot === registry.snapshot)
        _ = try session.handleDrawingCommand(DesktopCommandSyntax.parseCommandLine("clear"))
        XCTAssertEqual(registry.snapshot.windowIDs, baseline)
        _ = try session.handleCanvasCommand(DesktopCommandSyntax.parseCommandLine("canvas open id board 100,100,460,350"))
        let board = try XCTUnwrap(controller.floatingCanvasPanelForTesting(id: "board"))
        XCTAssertEqual(registry.snapshot.windowIDs, baseline.union([CGWindowID(board.windowNumber)]))
        _ = try session.handleInkCommand(XCTUnwrap(DesktopCommandSyntax.parseCommandLine("ink pen green 5 500,300 620,340").ink))
        XCTAssertEqual(registry.snapshot.windowIDs, baseline.union([CGWindowID(board.windowNumber), ink]))
    }
}
