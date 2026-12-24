import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import CopilotSkydive

private actor Issue30MockTransport: RealtimeTransport {
    struct SentTurn: Sendable {
        let text: String
        let attachedImages: [ScreenImageAttachment]
        let triggerResponse: Bool
    }

    private var handler: (@Sendable (RealtimeEvent) -> Void)?
    private var isConnected = true
    private(set) var sentTurns: [SentTurn] = []

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {
        self.handler = handler
    }

    func connect() async throws { isConnected = true }
    func disconnect() async { isConnected = false }
    func connected() async -> Bool { isConnected }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        let images = attachedJPEG.map { [ScreenImageAttachment(jpegData: $0)] } ?? []
        sentTurns.append(SentTurn(text: text, attachedImages: images, triggerResponse: triggerResponse))
    }

    func sendUserText(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        triggerResponse: Bool
    ) async throws {
        sentTurns.append(SentTurn(text: text, attachedImages: attachedImages, triggerResponse: triggerResponse))
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func createResponse() async throws {}
    func cancelResponse() async {}
}

private final class Issue30LockedBox<Value>: @unchecked Sendable {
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

final class Issue30ContinuousSpeedEngineTests: XCTestCase {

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

    private func makeTestFrame(width: Int = 640, height: Int = 400, luma: UInt8 = 128) throws -> CapturedFrame {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let pixels = [UInt8](repeating: luma, count: width * height * 4)
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let cgImage = try XCTUnwrap(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let jpeg = try encodeJPEG(cgImage)
        let geo = DisplayGeometry(
            displayID: 1,
            originX: 0,
            originY: 0,
            screenWidth: Double(width * 2),
            screenHeight: Double(height * 2),
            imageWidth: width,
            imageHeight: height
        )
        return CapturedFrame(
            cgImage: cgImage,
            jpegData: jpeg,
            geometry: geo,
            thumbnail: [UInt8](repeating: luma, count: 32 * 20),
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    /// Creates a `32×20` grayscale luma thumbnail with uniform `base` luma, optionally painting
    /// rectangular patches `((xRange, yRange), value)` to simulate localized screen regions changing.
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

    // MARK: - 1. Deduplicated Rapid Unmodified `press` Pacing vs Modified/Special Key Pacing

    func testPressPacingClassifiesRapidUnmodifiedVsModifiedAndBoundaryKeys() {
        for rapidToken in ["left", "right", "up", "down", "a", "w", "0", "space", "pagedown", "backspace"] {
            let cmd = SkydiveAppEvent.Command(kind: .press, keyToken: rapidToken)
            let pacing = DesktopInput.pressPacing(for: cmd)
            XCTAssertTrue(pacing.isRapidUnmodified, "Expected rapid pacing for '\(rapidToken)'")
            XCTAssertEqual(pacing, .rapidUnmodified)
            XCTAssertEqual(pacing.totalUs, 25_000, "Rapid unmodified press cadence must be 25ms/key")
        }

        for safeToken in ["cmd+c", "ctrl+a", "shift+left", "opt+right", "cmd", "shift", "return", "enter", "tab", "escape", "esc"] {
            let cmd = SkydiveAppEvent.Command(kind: .press, keyToken: safeToken)
            let pacing = DesktopInput.pressPacing(for: cmd)
            XCTAssertFalse(pacing.isRapidUnmodified, "Expected safe standard pacing for '\(safeToken)'")
            XCTAssertEqual(pacing, .standard)
            XCTAssertEqual(pacing.totalUs, 42_000)
        }

        // Active held modifier forces standard pacing even on an unmodified key token.
        let heldModPacing = DesktopInput.pressPacing(
            for: SkydiveAppEvent.Command(kind: .press, keyToken: "left"),
            activeModifierFlags: [.maskCommand]
        )
        XCTAssertEqual(heldModPacing, .standard)
        XCTAssertFalse(heldModPacing.isRapidUnmodified)
    }

    func testInterCommandSettleDeduplicatesRapidPressWhilePreservingSafeTransitions() {
        let left = SkydiveAppEvent.Command(kind: .press, keyToken: "left")
        let down = SkydiveAppEvent.Command(kind: .press, keyToken: "down")
        let cmdC = SkydiveAppEvent.Command(kind: .press, keyToken: "cmd+c")
        let ctrlA = SkydiveAppEvent.Command(kind: .press, keyToken: "ctrl+a")
        let ret = SkydiveAppEvent.Command(kind: .press, keyToken: "return")
        let tab = SkydiveAppEvent.Command(kind: .press, keyToken: "tab")
        let esc = SkydiveAppEvent.Command(kind: .press, keyToken: "escape")
        let text = SkydiveAppEvent.Command(kind: .text, text: "hello")
        let click = SkydiveAppEvent.Command(kind: .click, button: .left, clickCount: 1)

        // Rapid unmodified press -> rapid unmodified press: 0ms in DesktopSession (no double sleep).
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: left, next: down), 0)

        // When a modifier is held, rapid deduplication is disabled -> 30ms safe pacing.
        XCTAssertEqual(
            DesktopSession.interCommandSettleNs(previous: left, next: down, activeModifierFlags: [.maskShift]),
            DesktopSession.keyboardPacingSettleNs
        )

        // Modified hotkeys, return, tab, escape, and text preserve 30ms inter-command pacing.
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: cmdC, next: down), DesktopSession.keyboardPacingSettleNs)
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: left, next: ctrlA), DesktopSession.keyboardPacingSettleNs)
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: ret, next: down), DesktopSession.keyboardPacingSettleNs)
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: tab, next: down), DesktopSession.keyboardPacingSettleNs)
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: esc, next: down), DesktopSession.keyboardPacingSettleNs)
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: left, next: ret), DesktopSession.keyboardPacingSettleNs)
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: text, next: left), DesktopSession.keyboardPacingSettleNs)
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: left, next: text), DesktopSession.keyboardPacingSettleNs)

        // Click preserves 80ms UI transition settle.
        XCTAssertEqual(DesktopSession.interCommandSettleNs(previous: click, next: left), DesktopSession.uiTriggerTransitionSettleNs)
    }

    @MainActor
    func testDesktopSessionPressPacingEndToEndRapid25msVsSafeSpecialAndModifiedKeys() async throws {
        let frame = try makeTestFrame()
        let transport = Issue30MockTransport()
        let cfg = EnvConfig(values: [:])
        let sleeps = Issue30LockedBox<[UInt64]>([])

        // Omit `pressKeysAction` so commands execute through real `CommandExecutor.executePress`
        // (headless `postEvents == false` under XCTest) while recording exact sleeps via `postActionSleep`.
        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            frontmostAppProvider: { AppIdentity(name: "TestApp", bundleID: "com.test.app", pid: 500) },
            audioStart: {},
            postActionSleep: { ns in sleeps.mutate { $0.append(ns) } }
        )
        let session = DesktopSession(
            state: AppState(),
            config: cfg,
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(config: cfg, enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )

        session.submitTextPrompt("Rapid burst")
        let s1 = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(s1)

        // 4 rapid unmodified `press` keys + `stop` (no continuation post-action settle) -> exact 4 × (10ms + 15ms) = 100ms,
        // with ZERO extra 30ms inter-command sleeps!
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press left\npress down\npress right\npress up\nstop\n"))
        session.dispatchEventForTesting(.responseDone)

        let rapidDone = await waitUntil { !session.isCommandRunnerActive && sleeps.value.count == 8 }
        XCTAssertTrue(rapidDone, "Expected 8 sleep ticks (hold+settle per key), got \(sleeps.value)")
        XCTAssertEqual(
            sleeps.value,
            [
                10_000_000, 15_000_000,
                10_000_000, 15_000_000,
                10_000_000, 15_000_000,
                10_000_000, 15_000_000,
            ],
            "Rapid unmodified press burst must pay a single 25ms/key cadence with zero double-sleeping"
        )
        XCTAssertFalse(sleeps.value.contains(DesktopSession.keyboardPacingSettleNs))

        // Now verify modified + boundary keys (`cmd+c`, `return`, `tab`, `escape`) keep 42ms hold/settle + 30ms inter-command pacing.
        sleeps.value = []
        session.submitTextPrompt("Safe modified and boundary keys")
        let s2 = await waitUntil { await transport.sentTurns.count == 2 }
        XCTAssertTrue(s2)

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press cmd+c\npress return\npress tab\npress escape\nstop\n"))
        session.dispatchEventForTesting(.responseDone)

        let safeDone = await waitUntil { !session.isCommandRunnerActive && sleeps.value.count >= 11 }
        XCTAssertTrue(safeDone, "Expected 4×(18ms+24ms) + 3×inter-command sleeps = 11 ticks, got \(sleeps.value)")
        let holdTicks = sleeps.value.filter { $0 == 18_000_000 }.count
        let settleTicks = sleeps.value.filter { $0 == 24_000_000 }.count
        // Inter-command sleep subtracts sub-millisecond elapsed execution time, so expect 3 sleeps in (20ms...30ms].
        let interCommandTicks = sleeps.value.filter { $0 > 24_000_000 && $0 <= DesktopSession.keyboardPacingSettleNs }.count
        XCTAssertEqual(holdTicks, 4)
        XCTAssertEqual(settleTicks, 4)
        XCTAssertEqual(interCommandTicks, 3, "Modified/boundary keys must preserve inter-command 30ms pacing; recorded=\(sleeps.value)")
    }

    // MARK: - 2. `thumbnailMaxBlockMAD` (32×20 -> 8×5 = 40 Tiles of 4×4)

    func testThumbnailMaxBlockMADPreservesSmallActiveRegionSignalAndRejectsSinglePixelJitter() {
        let base = makeThumbnail(base: 100)

        // Identical frames -> 0.0
        XCTAssertEqual(ScreenCaptureManager.thumbnailMaxBlockMAD(base, base), 0.0, accuracy: 1e-9)

        // Single-pixel jitter (+32 luma on 1 pixel inside a 4×4 tile of 16 pixels) -> 32/16 = 2.0 (below 3.0 settle & 3.5 no-op thresholds).
        let jitter = makeThumbnail(base: 100, patches: [(x: 5..<6, y: 5..<6, value: 132)])
        let jitterMaxBlock = ScreenCaptureManager.thumbnailMaxBlockMAD(base, jitter)
        XCTAssertEqual(jitterMaxBlock, 2.0, accuracy: 1e-9)
        XCTAssertLessThan(jitterMaxBlock, ScreenCaptureManager.MotionStabilizationDetector.defaultSettleThreshold)
        XCTAssertLessThan(jitterMaxBlock, RapidPressBurstWatchdog.defaultNoOpThreshold)

        // Localized ~25% active region where two 4×4 cells shift by +24 luma while 95% of the screen is static:
        // whole-screen average MAD is diluted to (32 * 24) / 640 = 1.2 (below typical 2.2 whole-screen threshold!),
        // whereas local `max-block diff` scores a strong 24.0!
        let smallBoardShift = makeThumbnail(
            base: 100,
            patches: [
                (x: 8..<12, y: 4..<8, value: 124),
                (x: 12..<16, y: 4..<8, value: 124),
            ]
        )
        let wholeScreenMAD = ScreenCaptureManager.thumbnailMAD(base, smallBoardShift)
        let maxBlockMAD = ScreenCaptureManager.thumbnailMaxBlockMAD(base, smallBoardShift)
        XCTAssertEqual(wholeScreenMAD, 1.2, accuracy: 1e-9)
        XCTAssertEqual(maxBlockMAD, 24.0, accuracy: 1e-9)
        XCTAssertGreaterThan(maxBlockMAD, wholeScreenMAD * 10.0)
        XCTAssertGreaterThan(maxBlockMAD, RapidPressBurstWatchdog.defaultNoOpThreshold)

        // Empty / mismatched sizes safely return 255.0.
        XCTAssertEqual(ScreenCaptureManager.thumbnailMaxBlockMAD([], []), 255.0, accuracy: 1e-9)
        XCTAssertEqual(ScreenCaptureManager.thumbnailMaxBlockMAD([1, 2, 3], [1, 2]), 255.0, accuracy: 1e-9)
    }

    // MARK: - 3. Motion-Stabilized Early Capture State Machine & Session Fallback

    func testMotionStabilizedEarlyCaptureSettlesAfterTwoStableFramesRespectsCapAndHandlesUnavailable() async {
        let f0 = makeThumbnail(base: 80)
        let fMoving = makeThumbnail(base: 80, patches: [(x: 8..<16, y: 4..<12, value: 140)])
        let fSettled = makeThumbnail(base: 80, patches: [(x: 8..<16, y: 4..<12, value: 141)]) // diff = 1.0 < 3.0

        // 3a. Motion at poll 1 (16ms), stable at poll 2 (32ms) and poll 3 (48ms) -> returns early at 48ms (< 100ms)!
        let seqA = Issue30LockedBox<[ [UInt8] ]>([f0, fMoving, fSettled, fSettled])
        let sleptA = Issue30LockedBox<[UInt64]>([])
        let outcomeA = await ScreenCaptureManager.waitForMotionStabilization(
            sampleThumbnail: {
                seqA.mutate { arr in
                    arr.isEmpty ? fSettled : arr.removeFirst()
                }
            },
            sleepNs: { ns in
                sleptA.mutate { $0.append(ns) }
                return true
            }
        )
        XCTAssertEqual(outcomeA.reason, .stabilizedEarly)
        XCTAssertTrue(outcomeA.sawMotion)
        XCTAssertEqual(outcomeA.polls, 3)
        XCTAssertEqual(outcomeA.elapsedMs, 48.0, accuracy: 0.5)
        XCTAssertLessThan(outcomeA.elapsedMs, 100.0)
        XCTAssertEqual(sleptA.value, [16_000_000, 16_000_000, 16_000_000])

        // 3b. Continuous motion never stabilizes -> stops cleanly at hard 120ms cap!
        let tickB = Issue30LockedBox<Int>(0)
        let sleptB = Issue30LockedBox<[UInt64]>([])
        let outcomeB = await ScreenCaptureManager.waitForMotionStabilization(
            sampleThumbnail: {
                let n = tickB.mutate { val -> Int in
                    val += 1
                    return val
                }
                let luma: UInt8 = (n % 2 == 0) ? 40 : 180
                return self.makeThumbnail(base: 80, patches: [(x: 0..<4, y: 0..<4, value: luma)])
            },
            sleepNs: { ns in
                sleptB.mutate { $0.append(ns) }
                return true
            }
        )
        XCTAssertEqual(outcomeB.reason, .capped)
        XCTAssertTrue(outcomeB.sawMotion)
        XCTAssertEqual(outcomeB.elapsedMs, 120.0, accuracy: 0.5)
        let totalSleptMsB = Double(sleptB.value.reduce(0, +)) / 1_000_000.0
        XCTAssertEqual(totalSleptMsB, 120.0, accuracy: 0.5)

        // 3c. Unavailable stream (returns `nil`) -> returns `.unavailable` immediately with zero sleeps.
        let sleptC = Issue30LockedBox<[UInt64]>([])
        let outcomeC = await ScreenCaptureManager.waitForMotionStabilization(
            sampleThumbnail: { nil },
            sleepNs: { ns in
                sleptC.mutate { $0.append(ns) }
                return true
            }
        )
        XCTAssertEqual(outcomeC.reason, .unavailable)
        XCTAssertEqual(outcomeC.polls, 0)
        XCTAssertTrue(sleptC.value.isEmpty)
    }

    @MainActor
    func testDesktopSessionMotionStabilizedEarlyCaptureReplacesBlind100msAndFallsBackCleanly() async throws {
        let frame = try makeTestFrame()
        let f0 = makeThumbnail(base: 60)
        let f1 = makeThumbnail(base: 60, patches: [(x: 4..<8, y: 4..<8, value: 130)])

        // Case A: Stream thumbnail available on rapid 2-step keyboard continuation -> polls 16ms and exits early at 48ms!
        let transportA = Issue30MockTransport()
        let thumbsA = Issue30LockedBox<[[UInt8]]>([f0, f1, f1, f1])
        let sleepsA = Issue30LockedBox<[UInt64]>([])
        let envA = DesktopEnvironment(
            captureFrame: { _ in frame },
            frontmostAppProvider: { AppIdentity(name: "TestApp", bundleID: "com.test.app", pid: 700) },
            audioStart: {},
            pressKeysAction: { _, _ in true },
            postActionSleep: { ns in sleepsA.mutate { $0.append(ns) } },
            streamThumbnail: {
                thumbsA.mutate { arr in arr.isEmpty ? f1 : arr.removeFirst() }
            }
        )
        let sessionA = DesktopSession(
            state: AppState(),
            config: EnvConfig(values: [:]),
            realtime: transportA,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: envA
        )

        sessionA.submitTextPrompt("Navigate quickly")
        let a1 = await waitUntil { await transportA.sentTurns.count == 1 }
        XCTAssertTrue(a1)

        sessionA.dispatchEventForTesting(.responseCreated)
        sessionA.dispatchEventForTesting(.assistantTextDelta("press left\npress down\n"))
        sessionA.dispatchEventForTesting(.responseDone)

        let a2 = await waitUntil { await transportA.sentTurns.count == 2 }
        XCTAssertTrue(a2)
        XCTAssertEqual(sleepsA.value, [16_000_000, 16_000_000, 16_000_000])
        XCTAssertFalse(
            sleepsA.value.contains(DesktopSession.fastPostActionSettleNs),
            "Motion-stabilized early capture must replace the blind 100ms settle on rapid keyboard continuations"
        )

        // Case B: Stream thumbnail provider returns nil (SCStream unavailable/stale) -> falls back cleanly to 100ms settle!
        let transportB = Issue30MockTransport()
        let sleepsB = Issue30LockedBox<[UInt64]>([])
        let envB = DesktopEnvironment(
            captureFrame: { _ in frame },
            frontmostAppProvider: { AppIdentity(name: "TestApp", bundleID: "com.test.app", pid: 700) },
            audioStart: {},
            pressKeysAction: { _, _ in true },
            postActionSleep: { ns in sleepsB.mutate { $0.append(ns) } },
            streamThumbnail: { nil }
        )
        let sessionB = DesktopSession(
            state: AppState(),
            config: EnvConfig(values: [:]),
            realtime: transportB,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: envB
        )

        sessionB.submitTextPrompt("Navigate when SCStream unavailable")
        let b1 = await waitUntil { await transportB.sentTurns.count == 1 }
        XCTAssertTrue(b1)

        sessionB.dispatchEventForTesting(.responseCreated)
        sessionB.dispatchEventForTesting(.assistantTextDelta("press left\npress down\n"))
        sessionB.dispatchEventForTesting(.responseDone)

        let b2 = await waitUntil { await transportB.sentTurns.count == 2 }
        XCTAssertTrue(b2)
        XCTAssertTrue(
            sleepsB.value.contains(DesktopSession.fastPostActionSettleNs),
            "Unavailable SCStream must fall back cleanly to fastPostActionSettleNs without hanging"
        )
    }

    // MARK: - 4. Micro-Batch Watchdog (PID Change 1-Step Abort, 2-No-Ops Abort, Full 8-Step Completion)

    @MainActor
    func testMicroBatchWatchdogAbortsImmediatelyOnForegroundPIDChange() async throws {
        let frame = try makeTestFrame()
        let transport = Issue30MockTransport()
        let currentPID = Issue30LockedBox<pid_t>(1001)
        let pressedKeys = Issue30LockedBox<[String]>([])
        let sleeps = Issue30LockedBox<[UInt64]>([])

        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            frontmostAppProvider: {
                let pid = currentPID.value
                return AppIdentity(name: pid == 1001 ? "AppA" : "AppB", bundleID: "com.test.\(pid)", pid: pid)
            },
            audioStart: {},
            pressKeysAction: { token, _ in
                pressedKeys.mutate { $0.append(token) }
                // Simulate foreground external app switching immediately as step 1 executes.
                if pressedKeys.value.count == 1 {
                    currentPID.value = 2002
                }
                return true
            },
            postActionSleep: { ns in sleeps.mutate { $0.append(ns) } }
        )
        let session = DesktopSession(
            state: AppState(),
            config: EnvConfig(values: [:]),
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )

        session.submitTextPrompt("Run 8-step burst")
        let s1 = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(s1)

        let burst = Array(repeating: "press left", count: 8).joined(separator: "\n") + "\n"
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta(burst))
        session.dispatchEventForTesting(.responseDone)

        let s2 = await waitUntil { await transport.sentTurns.count == 2 }
        XCTAssertTrue(s2)

        XCTAssertEqual(pressedKeys.value.count, 1, "Tier-1 watchdog must abort immediately after step 1 on PID change")
        let continuation = await transport.sentTurns[1]
        XCTAssertTrue(
            continuation.text.contains("Aborted remaining 7 queued press steps: foreground app changed"),
            "Continuation header must include exact PID-change abort diagnostic; got:\n\(continuation.text)"
        )
        XCTAssertEqual(continuation.attachedImages.count, 1, "Must proceed directly to fresh continuation capture")
        XCTAssertFalse(sleeps.value.contains(DesktopSession.fastPostActionSettleNs))
    }

    @MainActor
    func testMicroBatchWatchdogAbortsAfterTwoConsecutiveVisualNoOps() async throws {
        let frame = try makeTestFrame()
        let staticThumb = makeThumbnail(base: 90)
        let transport = Issue30MockTransport()
        let pressedKeys = Issue30LockedBox<[String]>([])
        let sleeps = Issue30LockedBox<[UInt64]>([])

        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            frontmostAppProvider: { AppIdentity(name: "TestApp", bundleID: "com.test.app", pid: 1001) },
            audioStart: {},
            pressKeysAction: { token, _ in
                pressedKeys.mutate { $0.append(token) }
                return true
            },
            postActionSleep: { ns in sleeps.mutate { $0.append(ns) } },
            streamThumbnail: { staticThumb }
        )
        let session = DesktopSession(
            state: AppState(),
            config: EnvConfig(values: [:]),
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )

        session.submitTextPrompt("Run 8-step burst against static screen")
        let s1 = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(s1)

        let burst = Array(repeating: "press down", count: 8).joined(separator: "\n") + "\n"
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta(burst))
        session.dispatchEventForTesting(.responseDone)

        let s2 = await waitUntil { await transport.sentTurns.count == 2 }
        XCTAssertTrue(s2)

        XCTAssertEqual(pressedKeys.value.count, 2, "Tier-2 watchdog must abort after exactly 2 consecutive visual no-ops")
        let continuation = await transport.sentTurns[1]
        XCTAssertTrue(
            continuation.text.contains("Aborted remaining 6 queued press steps: 2 consecutive steps had no visible screen change"),
            "Continuation header must include exact no-op abort diagnostic; got:\n\(continuation.text)"
        )
        XCTAssertEqual(continuation.attachedImages.count, 1)
        XCTAssertFalse(sleeps.value.contains(DesktopSession.fastPostActionSettleNs))
    }

    @MainActor
    func testMicroBatchWatchdogCompletesFullEightStepBurstWhenTilesKeepChanging() async throws {
        let frame = try makeTestFrame()
        let transport = Issue30MockTransport()
        let pressedKeys = Issue30LockedBox<[String]>([])
        let thumbIndex = Issue30LockedBox<Int>(0)

        // Each press step shifts a single 4×4 tile by +30 luma (strong local max-block diff,
        // even though 97.5% of the screen stays unchanged). After step 8 completes, thumbnails settle.
        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            frontmostAppProvider: { AppIdentity(name: "TestApp", bundleID: "com.test.app", pid: 1001) },
            audioStart: {},
            pressKeysAction: { token, _ in
                pressedKeys.mutate { $0.append(token) }
                return true
            },
            postActionSleep: { _ in },
            streamThumbnail: {
                let idx = thumbIndex.mutate { val -> Int in
                    val += 1
                    return val
                }
                // Calls 1..9 correspond to burst initial baseline + 8 post-step checks;
                // each call changes a 4×4 tile strongly. Calls 10+ stay settled for early capture.
                let step = min(idx, 9)
                let col = (step % 8) * 4
                let luma: UInt8 = (step % 2 == 0) ? 180 : 40
                return self.makeThumbnail(base: 100, patches: [(x: col..<(col + 4), y: 8..<12, value: luma)])
            }
        )
        let session = DesktopSession(
            state: AppState(),
            config: EnvConfig(values: [:]),
            realtime: transport,
            audio: AudioCaptureEngine(),
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )

        session.submitTextPrompt("Run full 8-step active burst")
        let s1 = await waitUntil { await transport.sentTurns.count == 1 }
        XCTAssertTrue(s1)

        let keys = ["left", "down", "left", "down", "right", "down", "left", "up"]
        let burst = keys.map { "press \($0)" }.joined(separator: "\n") + "\n"
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta(burst))
        session.dispatchEventForTesting(.responseDone)

        let s2 = await waitUntil { await transport.sentTurns.count == 2 }
        XCTAssertTrue(s2)

        XCTAssertEqual(pressedKeys.value, keys, "All 8 rapid unmodified press steps must complete when screen tiles keep changing")
        let continuation = await transport.sentTurns[1]
        XCTAssertFalse(continuation.text.contains("Aborted remaining"), "Active burst must not produce watchdog abort diagnostics")
        XCTAssertEqual(continuation.attachedImages.count, 1)
    }

    func testRapidPressBurstWatchdogStreamSequenceWindowAndSingleNoOpReset() {
        let base = makeThumbnail(base: 100)
        let changed = makeThumbnail(base: 100, patches: [(x: 0..<4, y: 0..<4, value: 160)])

        // 4a. Live SCStream 15 fps / 60 Hz 5-vsync tolerance: unchanged sequence at 25ms, 50ms,
        // and 84ms (> 83.3ms 5-vsync jitter) must NOT falsely count as a no-op under the 95ms window.
        XCTAssertEqual(RapidPressBurstWatchdog.defaultStreamNoDamageIntervalSeconds, 0.095, accuracy: 1e-9)
        var watchdog = RapidPressBurstWatchdog()
        watchdog.beginIfNeeded(
            initialPID: 42,
            initialReading: RapidPressBurstWatchdog.ThumbnailReading(thumbnail: base, sequence: 10, timestamp: 100.0),
            now: 100.0
        )
        for t in [100.025, 100.050, 100.084] {
            XCTAssertNil(watchdog.recordExecutedStep(
                currentPID: 42,
                reading: RapidPressBurstWatchdog.ThumbnailReading(thumbnail: base, sequence: 10, timestamp: 100.0),
                stepStartedAt: t - 0.025,
                now: t,
                remainingQueuedPressCount: 5
            ))
            XCTAssertEqual(watchdog.consecutiveNoOps, 0, "83.3ms 5-vsync spacing at t=\(t) must not trigger false no-op")
        }

        // Once >= 95ms passes with still no new stream sequence, counts as no-op #1; a new changed frame resets to 0.
        XCTAssertNil(watchdog.recordExecutedStep(
            currentPID: 42,
            reading: RapidPressBurstWatchdog.ThumbnailReading(thumbnail: base, sequence: 10, timestamp: 100.0),
            stepStartedAt: 100.075,
            now: 100.096,
            remainingQueuedPressCount: 3
        ))
        XCTAssertEqual(watchdog.consecutiveNoOps, 1)

        XCTAssertNil(watchdog.recordExecutedStep(
            currentPID: 42,
            reading: RapidPressBurstWatchdog.ThumbnailReading(thumbnail: changed, sequence: 11, timestamp: 100.115),
            stepStartedAt: 100.100,
            now: 100.120,
            remainingQueuedPressCount: 2
        ))
        XCTAssertEqual(watchdog.consecutiveNoOps, 0)
    }

    func testLaggingPreStepFrameSyncsBaselineWithoutCountingAsFalseNoOp() {
        let base = makeThumbnail(base: 100)
        let almostSame = makeThumbnail(base: 100, patches: [(x: 0..<1, y: 0..<1, value: 101)])

        var watchdog = RapidPressBurstWatchdog()
        watchdog.beginIfNeeded(
            initialPID: 42,
            initialReading: RapidPressBurstWatchdog.ThumbnailReading(thumbnail: base, sequence: 10, timestamp: 100.000),
            now: 100.000
        )

        // Step starts at 100.050 and finishes at 100.075; a lagging distinct sequence (seq=11)
        // rendered at 100.040 (< stepStartedAt) arrives with zero diff — must sync without incrementing consecutiveNoOps!
        XCTAssertNil(watchdog.recordExecutedStep(
            currentPID: 42,
            reading: RapidPressBurstWatchdog.ThumbnailReading(thumbnail: almostSame, sequence: 11, timestamp: 100.040),
            stepStartedAt: 100.050,
            now: 100.075,
            remainingQueuedPressCount: 5
        ))
        XCTAssertEqual(watchdog.consecutiveNoOps, 0, "Lagging frame predating stepStartedAt must not count as a no-op")

        // Subsequent genuinely post-step unchanged distinct frames (timestamp >= stepStartedAt) DO count as no-ops and abort on the 2nd.
        XCTAssertNil(watchdog.recordExecutedStep(
            currentPID: 42,
            reading: RapidPressBurstWatchdog.ThumbnailReading(thumbnail: almostSame, sequence: 12, timestamp: 100.095),
            stepStartedAt: 100.080,
            now: 100.105,
            remainingQueuedPressCount: 4
        ))
        XCTAssertEqual(watchdog.consecutiveNoOps, 1)

        let abort = watchdog.recordExecutedStep(
            currentPID: 42,
            reading: RapidPressBurstWatchdog.ThumbnailReading(thumbnail: almostSame, sequence: 13, timestamp: 100.125),
            stepStartedAt: 100.110,
            now: 100.135,
            remainingQueuedPressCount: 3
        )
        XCTAssertEqual(abort?.reason, .consecutiveVisualNoOps)
        XCTAssertEqual(abort?.abortedCount, 3)
    }

    func testSequenceAwareMotionStabilizationIgnoresRepeated15fpsSequencePolls() async {
        let f0 = makeThumbnail(base: 80)
        let fPostAction = makeThumbnail(base: 80, patches: [(x: 8..<16, y: 4..<12, value: 150)])

        // Case A: Live 15 fps SCStream holds seq=10 across polls at 16ms, 32ms, 48ms, then delivers
        // post-action motion at 64ms (seq=11), followed by 2 new stable sequences at 80ms (seq=12) and 96ms (seq=13).
        // Must NOT falsely exit at 32ms on repeated seq=10!
        let framesA: [(thumbnail: [UInt8], sequence: UInt64?)] = [
            (f0, 10),         // t=0 initial sample
            (f0, 10),         // t=16ms same seq
            (f0, 10),         // t=32ms same seq (must NOT falsely stabilize here!)
            (f0, 10),         // t=48ms same seq
            (fPostAction, 11),// t=64ms new seq with motion
            (fPostAction, 12),// t=80ms new seq stable #1
            (fPostAction, 13),// t=96ms new seq stable #2 -> stabilizes!
        ]
        let boxA = Issue30LockedBox(framesA)
        let outcomeA = await ScreenCaptureManager.waitForMotionStabilization(
            sampleFrame: {
                boxA.mutate { arr in
                    arr.isEmpty ? (fPostAction, 13) : arr.removeFirst()
                }
            },
            sleepNs: { _ in true }
        )
        XCTAssertEqual(outcomeA.reason, .stabilizedEarly)
        XCTAssertTrue(outcomeA.sawMotion)
        XCTAssertEqual(outcomeA.polls, 6)
        XCTAssertEqual(outcomeA.elapsedMs, 96.0, accuracy: 0.5)

        // Case B: Genuinely static screen (seq=10 never changes): must NOT exit at 32ms;
        // waits the full 95ms no-damage quiet window (poll 6 at 96ms) before stabilizing cleanly.
        let outcomeB = await ScreenCaptureManager.waitForMotionStabilization(
            sampleFrame: { (f0, 10) },
            sleepNs: { _ in true }
        )
        XCTAssertEqual(outcomeB.reason, .stabilizedEarly)
        XCTAssertFalse(outcomeB.sawMotion)
        XCTAssertGreaterThanOrEqual(outcomeB.elapsedMs, ScreenCaptureManager.MotionStabilizationDetector.defaultNoDamageQuietMs)
        XCTAssertLessThan(outcomeB.elapsedMs, 120.0)
    }

    func testIsRapidKeyboardContinuationRejectsModifiedAndBoundaryKeysAndAcceptsRapidPressBursts() {
        let left = SkydiveAppEvent.Command(kind: .press, keyToken: "left")
        let down = SkydiveAppEvent.Command(kind: .press, keyToken: "down")
        let cmdT = SkydiveAppEvent.Command(kind: .press, keyToken: "cmd+t")
        let cmdTab = SkydiveAppEvent.Command(kind: .press, keyToken: "cmd+tab")
        let ret = SkydiveAppEvent.Command(kind: .press, keyToken: "return")
        let tab = SkydiveAppEvent.Command(kind: .press, keyToken: "tab")
        let esc = SkydiveAppEvent.Command(kind: .press, keyToken: "escape")
        let text = SkydiveAppEvent.Command(kind: .text, text: "hello")
        let click = SkydiveAppEvent.Command(kind: .click, button: .left, clickCount: 1)

        // Pure rapid unmodified press bursts qualify.
        XCTAssertTrue(DesktopSession.isRapidKeyboardContinuation(executedCommands: [left, down]))
        XCTAssertTrue(DesktopSession.isRapidKeyboardContinuation(executedCommands: [left]))

        // Modified shortcuts, boundary keys, text, and clicks must NOT qualify for early-exit capture.
        XCTAssertFalse(DesktopSession.isRapidKeyboardContinuation(executedCommands: [cmdT]))
        XCTAssertFalse(DesktopSession.isRapidKeyboardContinuation(executedCommands: [cmdTab]))
        XCTAssertFalse(DesktopSession.isRapidKeyboardContinuation(executedCommands: [ret]))
        XCTAssertFalse(DesktopSession.isRapidKeyboardContinuation(executedCommands: [tab]))
        XCTAssertFalse(DesktopSession.isRapidKeyboardContinuation(executedCommands: [esc]))
        XCTAssertFalse(DesktopSession.isRapidKeyboardContinuation(executedCommands: [left, ret]))
        XCTAssertFalse(DesktopSession.isRapidKeyboardContinuation(executedCommands: [text]))
        XCTAssertFalse(DesktopSession.isRapidKeyboardContinuation(executedCommands: [click, left]))
        XCTAssertFalse(DesktopSession.isRapidKeyboardContinuation(executedCommands: [left, down], activeModifierFlags: [.maskCommand]))
    }

    func testStaticStreamThumbnailBufferStaysFreshAcrossMultiSecondLLMTTFTViaIdleHeartbeats() {
        let staticThumb = makeThumbnail(base: 110)
        var buffer = ScreenCaptureManager.StreamThumbnailBuffer(capacity: 8)
        buffer.start(displayID: 1, excludedSelf: true, at: 100.0)
        let recorded = buffer.recordFrame(thumbnail: staticThumb, at: 100.0)
        XCTAssertNotNil(recorded)

        // 3.1 seconds pass during LLM TTFT on a static screen while SCStream delivers `.idle` callbacks.
        buffer.recordIdleHeartbeat(at: 102.9)
        let stillFresh = buffer.latestSample(for: 1, now: 103.1, maxAgeSeconds: 2.0)
        XCTAssertEqual(stillFresh?.thumbnail, staticThumb, "Static stream with recent .idle liveness must stay readable past 2.0s LLM TTFT")
        XCTAssertEqual(buffer.recentSamples(for: 1, now: 103.1, maxAgeSeconds: 2.0).count, 1)

        // Different target display returns nil.
        XCTAssertNil(buffer.latestSample(for: 2, now: 103.1, maxAgeSeconds: 2.0))

        // If stream truly goes silent (no frames AND no .idle heartbeats) for > 2.0s, returns nil as stale.
        XCTAssertNil(buffer.latestSample(for: 1, now: 105.5, maxAgeSeconds: 2.0))
        XCTAssertTrue(buffer.recentSamples(for: 1, now: 105.5, maxAgeSeconds: 2.0).isEmpty)
    }

    // MARK: - 5. Prompt Updates: Principle-Based Batching + Voice Homophone Tolerance + Zero Hardcoded App Names

    func testSystemPromptIssue30MicroBatchVoiceHomophoneAndAppAgnosticInvariants() throws {
        let disallowedAppOrGameNames = [
            "2048", "Tetris", "Snake", "Wordle",
            "Teams", "Slack", "Outlook", "WeChat", "Messages", "WhatsApp", "Discord",
            "Chrome", "Safari", "Firefox", "Finder", "VSCode", "Terminal.app", "iTerm"
        ]

        for format in [SkydiveSystemPrompt.CommandFormat.reply, .appAction] {
            let prompt = SkydiveSystemPrompt.buildSessionPrompt(
                config: SkydiveSystemPrompt.SessionConfiguration(commandFormat: format)
            )

            // Principle-based two-axis batching (throughput + boundary) without magic step-count quotas
            XCTAssertFalse(
                prompt.contains("1–4") || prompt.contains("1-4") || prompt.contains("6–10") || prompt.contains("6-10"),
                "Prompt (\(format.rawValue)) must not hardcode magic step-count ranges (1–4 / 6–10)"
            )
            XCTAssertTrue(
                prompt.contains("outcomes are predictable from the current screenshot")
                    && prompt.contains("batch aggressively during continuous keyboard-driven tasks"),
                "Missing throughput batching principle in \(format.rawValue) prompt"
            )
            XCTAssertTrue(
                prompt.contains("unseen UI state")
                    && prompt.contains("app/dialog/modal/irreversible boundary")
                    && prompt.contains("high outcome uncertainty"),
                "Missing boundary continuation principle in \(format.rawValue) prompt"
            )
            XCTAssertTrue(
                prompt.contains("focus change") && prompt.contains("consecutive visual no-ops"),
                "Missing runtime early-abort note in \(format.rawValue) prompt"
            )

            // 1-sentence voice ASR homophone tolerance (including Chinese homophones)
            XCTAssertTrue(
                prompt.contains("ASR homophones (including Chinese homophones)"),
                "Missing voice ASR homophone tolerance note in \(format.rawValue) prompt"
            )
            XCTAssertTrue(
                prompt.contains("on-screen and conversational context"),
                "Missing context-driven voice interpretation note in \(format.rawValue) prompt"
            )

            // Strictly 100% app-agnostic — ZERO hardcoded app or game names
            for forbidden in disallowedAppOrGameNames {
                XCTAssertFalse(
                    prompt.localizedCaseInsensitiveContains(forbidden),
                    "System prompt (\(format.rawValue)) must remain 100% app-agnostic and not mention '\(forbidden)'"
                )
            }
        }

        // Verify a 6–10 step speculative keyboard micro-batch round-trips cleanly through ReplyStreamParser.
        let batchWire = """
        press left
        press down
        press left
        press down
        press right
        press down
        press left
        press up
        """
        var parser = DesktopCommandSyntax.ReplyStreamParser(
            pictureBounds: DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)
        )
        var parsed = parser.feed(batchWire + "\n")
        parsed.append(contentsOf: parser.finish())
        XCTAssertEqual(parsed.count, 8)
        for item in parsed {
            if case .command(let cmd) = item {
                XCTAssertEqual(cmd.kind, .press)
                XCTAssertTrue(DesktopInput.isRapidUnmodifiedPress(cmd))
            } else {
                XCTFail("Expected parsed press command, got \(item)")
            }
        }
    }
}
