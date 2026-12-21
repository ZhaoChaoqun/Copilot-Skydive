import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import CopilotSkydive

// MARK: - Deterministic Mock Transport for Tiered Vision Tests

private actor VisionMockTransport: RealtimeTransport {
    struct AttachmentRecord: Sendable {
        let byteCount: Int
        let caption: String
        let detail: VisionImageDetail
    }

    nonisolated let supportsItemDelete: Bool
    private var isConnected = true
    private var eventHandler: (@Sendable (RealtimeEvent) -> Void)?

    private(set) var connectCount = 0
    private(set) var disconnectCount = 0
    private(set) var audioChunks: [Int] = []
    private(set) var contextHints: [String] = []
    private(set) var attachments: [AttachmentRecord] = []
    private(set) var userTexts: [String] = []
    private(set) var createResponseCount = 0
    private(set) var cancelResponseCount = 0

    init(supportsItemDelete: Bool = true, initiallyConnected: Bool = true) {
        self.supportsItemDelete = supportsItemDelete
        self.isConnected = initiallyConnected
    }

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {
        self.eventHandler = handler
    }

    func connect() async throws {
        isConnected = true
        connectCount += 1
    }

    func disconnect() async {
        isConnected = false
        disconnectCount += 1
    }

    func connected() async -> Bool {
        isConnected
    }

    func appendAudioPCM16(_ pcmData: Data) async {
        audioChunks.append(pcmData.count)
    }

    func sendContextHint(_ text: String) async throws {
        contextHints.append(text)
    }

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        userTexts.append(text)
        if let jpg = attachedJPEG {
            attachments.append(AttachmentRecord(byteCount: jpg.count, caption: "[user_text]", detail: .high))
        }
        if triggerResponse {
            createResponseCount += 1
        }
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {
        attachments.append(AttachmentRecord(byteCount: jpeg.count, caption: caption, detail: .high))
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String, detail: VisionImageDetail) async throws {
        attachments.append(AttachmentRecord(byteCount: jpeg.count, caption: caption, detail: detail))
    }

    func sendToolOutput(callID: String, outputJSON: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        if let jpg = attachedJPEG {
            attachments.append(AttachmentRecord(byteCount: jpg.count, caption: "[tool:\(callID)]", detail: .high))
        }
        if triggerResponse {
            createResponseCount += 1
        }
    }

    func createResponse() async throws {
        createResponseCount += 1
    }

    func cancelResponse() async {
        cancelResponseCount += 1
    }

    func snapshot() -> (
        connects: Int,
        disconnects: Int,
        audioChunks: [Int],
        hints: [String],
        attachments: [AttachmentRecord],
        createResponses: Int
    ) {
        (connectCount, disconnectCount, audioChunks, contextHints, attachments, createResponseCount)
    }
}

private actor BoxedFrameState {
    var frame: CapturedFrame
    var captureRequests: [(fresh: Bool, maxWidth: Int, quality: CGFloat, roi: CGRect?)] = []

    init(_ frame: CapturedFrame) {
        self.frame = frame
    }

    func setFrame(_ newFrame: CapturedFrame) {
        self.frame = newFrame
    }

    func next(fresh: Bool, maxWidth: Int, quality: CGFloat, roi: CGRect?) -> CapturedFrame {
        captureRequests.append((fresh, maxWidth, quality, roi))
        return frame
    }

    func requests() -> [(fresh: Bool, maxWidth: Int, quality: CGFloat, roi: CGRect?)] {
        captureRequests
    }
}

private final class SendableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _now: CFAbsoluteTime

    init(_ start: CFAbsoluteTime = 10_000.0) {
        self._now = start
    }

    var now: CFAbsoluteTime {
        lock.lock()
        defer { lock.unlock() }
        return _now
    }

    func advance(by seconds: Double) {
        lock.lock()
        _now += seconds
        lock.unlock()
    }
}

private actor SendOrderLog {
    private(set) var events: [String] = []
    func append(_ entry: String) {
        events.append(entry)
    }
    func all() -> [String] { events }
}

private actor OutboundJSONRecorder {
    private(set) var payloads: [[String: Any]] = []
    func record(_ raw: String) {
        if let data = raw.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            payloads.append(obj)
        }
    }
    func all() -> [[String: Any]] { payloads }
}

// MARK: - Synthetic Frame Builders

private func makeSyntheticCapturedFrame(
    imageWidth: Int = 320,
    imageHeight: Int = 180,
    screenOrigin: CGPoint = .zero,
    screenSize: CGSize = CGSize(width: 1920, height: 1080),
    thumbnail: [UInt8]? = nil,
    fillLuma: UInt8 = 40
) -> CapturedFrame {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil,
        width: imageWidth,
        height: imageHeight,
        bitsPerComponent: 8,
        bytesPerRow: imageWidth * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    )!
    let v = CGFloat(fillLuma) / 255.0
    ctx.setFillColor(red: v, green: v, blue: v, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
    let img = ctx.makeImage()!

    let jpegMutable = NSMutableData()
    if let dest = CGImageDestinationCreateWithData(jpegMutable as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) {
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        CGImageDestinationFinalize(dest)
    }
    let jpegData = (jpegMutable as Data).isEmpty ? Data([0xFF, 0xD8, 0xFF, 0xD9]) : (jpegMutable as Data)

    let thumb = thumbnail ?? [UInt8](repeating: fillLuma, count: 32 * 20)
    let geo = DisplayGeometry(
        displayID: 1,
        originX: Double(screenOrigin.x),
        originY: Double(screenOrigin.y),
        screenWidth: Double(screenSize.width),
        screenHeight: Double(screenSize.height),
        imageWidth: imageWidth,
        imageHeight: imageHeight
    )
    return CapturedFrame(
        cgImage: img,
        jpegData: jpegData,
        geometry: geo,
        thumbnail: thumb,
        capturedAt: CFAbsoluteTimeGetCurrent()
    )
}

/// Builds a 32x20 luma thumbnail with deterministic base pattern and optional mutated rectangular region.
private func makePatternThumbnail(
    base: UInt8 = 60,
    mutatedBlocks16x16: Set<Int> = [],
    mutationDelta: Int = 90
) -> [UInt8] {
    // Map each 16x16 grid block (gx, gy) onto its 32x20 thumbnail cells so tests control exact changed blocks.
    var thumb = [UInt8](repeating: base, count: 32 * 20)
    for y in 0..<20 {
        for x in 0..<32 {
            // Add subtle deterministic gradient so dHash has rich structure
            let baseVal = UInt8(clamping: Int(base) + (x / 4) + (y / 4))
            thumb[y * 32 + x] = baseVal
        }
    }
    for blockIdx in mutatedBlocks16x16 {
        let gx = blockIdx % 16
        let gy = blockIdx / 16
        let x0 = (gx * 32) / 16
        let x1 = max(x0 + 1, ((gx + 1) * 32) / 16)
        let y0 = (gy * 20) / 16
        let y1 = max(y0 + 1, ((gy + 1) * 20) / 16)
        for sy in y0..<min(y1, 20) {
            for sx in x0..<min(x1, 32) {
                let cur = Int(thumb[sy * 32 + sx])
                thumb[sy * 32 + sx] = UInt8(clamping: cur + mutationDelta)
            }
        }
    }
    return thumb
}

// MARK: - Comprehensive L0-L3 Tests

final class TieredVisionPipelineTests: XCTestCase {

    // MARK: - Config Tests

    func testVisionEnvConfigDefaultsAndOverrides() {
        let defaults = EnvConfig(values: [:])
        XCTAssertTrue(defaults.visionTieredEnabled)
        XCTAssertEqual(defaults.visionRadarMinIntervalMs, 2000)
        XCTAssertEqual(defaults.visionRadarChangeThreshold, 0.15, accuracy: 1e-6)
        XCTAssertEqual(defaults.visionHighMaxWidth, 1600)
        XCTAssertEqual(defaults.visionBudgetTokens, 28_000)
        XCTAssertEqual(defaults.visionMaxHighFramesBeforeCompaction, 16)
        XCTAssertEqual(defaults.visionKeepScreenshots, 3)

        let custom = EnvConfig(values: [
            "COPILOT_VISION_TIERED_ENABLED": "false",
            "COPILOT_VISION_RADAR_MIN_INTERVAL_MS": "3500",
            "COPILOT_VISION_RADAR_CHANGE_THRESHOLD": "0.22",
            "COPILOT_VISION_HIGH_MAX_WIDTH": "1920",
            "COPILOT_VISION_BUDGET_TOKENS": "15000",
            "COPILOT_VISION_MAX_HIGH_FRAMES": "10",
            "COPILOT_VISION_KEEP_SCREENSHOTS": "4"
        ])
        XCTAssertFalse(custom.visionTieredEnabled)
        XCTAssertEqual(custom.visionRadarMinIntervalMs, 3500)
        XCTAssertEqual(custom.visionRadarChangeThreshold, 0.22, accuracy: 1e-6)
        XCTAssertEqual(custom.visionHighMaxWidth, 1920)
        XCTAssertEqual(custom.visionBudgetTokens, 15_000)
        XCTAssertEqual(custom.visionMaxHighFramesBeforeCompaction, 10)
        XCTAssertEqual(custom.visionKeepScreenshots, 4)
    }

    // MARK: - L0 Tests: Motion Detection, Noise Floor, Adaptive Settle

    func testL0StaticScreenAndCursorBlinkFilteredWhileRealUIChangeTriggers() {
        let detector = FrameMotionDetector(config: MotionDetectorConfig(
            gridWidth: 16,
            gridHeight: 16,
            lumaDeltaThreshold: 10,
            minChangedBlocks: 4
        ))

        let staticThumb = makePatternThumbnail(base: 60)
        let staticFrameA = makeSyntheticCapturedFrame(thumbnail: staticThumb)
        let staticFrameB = makeSyntheticCapturedFrame(thumbnail: staticThumb)

        let fpA = detector.fingerprint(from: staticFrameA)
        let fpB = detector.fingerprint(from: staticFrameB)
        let staticDiff = detector.compare(fpA, fpB)

        XCTAssertEqual(fpA.lumaGrid.count, 256)
        XCTAssertEqual(staticDiff.changedBlocks, 0)
        XCTAssertEqual(staticDiff.changedRatio, 0.0, accuracy: 1e-9)
        XCTAssertEqual(staticDiff.meanAbsoluteDiff, 0.0, accuracy: 1e-9)
        XCTAssertEqual(staticDiff.dHashHammingDistance, 0)
        XCTAssertFalse(staticDiff.isNoiseFiltered)

        // Blinking text caret or clock digit: only 2 blocks out of 256 change (< minChangedBlocks = 4)
        let blinkThumb = makePatternThumbnail(base: 60, mutatedBlocks16x16: [17, 18], mutationDelta: 120)
        let fpBlink = detector.fingerprint(from: makeSyntheticCapturedFrame(thumbnail: blinkThumb))
        let blinkDiff = detector.compare(fpA, fpBlink)

        XCTAssertEqual(blinkDiff.changedBlocks, 2)
        XCTAssertTrue(blinkDiff.isNoiseFiltered, "Cursor blink (<4 blocks) must be filtered by noise floor")
        XCTAssertEqual(blinkDiff.changedRatio, 0.0, accuracy: 1e-9)

        // Real UI change: 64 blocks (25% of screen) flip cleanly
        let uiBlocks = Set(0..<64)
        let uiThumb = makePatternThumbnail(base: 60, mutatedBlocks16x16: uiBlocks, mutationDelta: 110)
        let fpUI = detector.fingerprint(from: makeSyntheticCapturedFrame(thumbnail: uiThumb))
        let uiDiff = detector.compare(fpA, fpUI)

        XCTAssertGreaterThanOrEqual(uiDiff.changedBlocks, 64)
        XCTAssertFalse(uiDiff.isNoiseFiltered)
        XCTAssertGreaterThanOrEqual(uiDiff.changedRatio, 0.25)
        XCTAssertGreaterThan(uiDiff.meanAbsoluteDiff, 20.0)
        XCTAssertGreaterThan(uiDiff.dHashHammingDistance, 0)

        // Raw CGImage fallback produces a valid 16x16 fingerprint too
        let cgDark = detector.fingerprint(from: makeSyntheticCapturedFrame(fillLuma: 30).cgImage)
        let cgBright = detector.fingerprint(from: makeSyntheticCapturedFrame(fillLuma: 210).cgImage)
        let cgDiff = detector.compare(cgDark, cgBright)
        XCTAssertEqual(cgDiff.changedRatio, 1.0, accuracy: 1e-9)
    }

    func testL0StaticListeningSessionEmitsZeroRadarFrames() async {
        let clock = SendableClock(1000.0)
        let staticFrame = makeSyntheticCapturedFrame(thumbnail: makePatternThumbnail(base: 70))
        let blinkFrame = makeSyntheticCapturedFrame(
            thumbnail: makePatternThumbnail(base: 70, mutatedBlocks16x16: [5, 6], mutationDelta: 130)
        )
        let state = BoxedFrameState(staticFrame)
        let transport = VisionMockTransport()
        let pipeline = TieredVisionPipeline(
            config: EnvConfig(values: [:]),
            captureProvider: { fresh, w, q, roi in
                await state.next(fresh: fresh, maxWidth: w, quality: q, roi: roi)
            },
            contextProvider: { ScreenContextSnapshot(appName: "Safari", windowTitle: "Docs") },
            clockProvider: { clock.now }
        )

        // Tick 1 seeds baseline
        let t1 = await pipeline.evaluateLowRadarTick(transport: transport, isVoiceListening: true, isMuted: false)
        XCTAssertEqual(t1, .seededBaseline)

        // Tick 2 (identical static screen after 3s) -> skipped
        clock.advance(by: 3.0)
        let t2 = await pipeline.evaluateLowRadarTick(transport: transport, isVoiceListening: true, isMuted: false)
        XCTAssertEqual(t2, .skippedBelowMotionThreshold(changedRatio: 0.0))

        // Tick 3 (cursor blink only after 6s) -> noise filtered to 0.0 -> skipped
        await state.setFrame(blinkFrame)
        clock.advance(by: 3.0)
        let t3 = await pipeline.evaluateLowRadarTick(transport: transport, isVoiceListening: true, isMuted: false)
        XCTAssertEqual(t3, .skippedBelowMotionThreshold(changedRatio: 0.0))

        await pipeline.transportQueue.flush()
        let snap = await transport.snapshot()
        XCTAssertEqual(snap.attachments.count, 0, "Static + cursor-blinking screens must emit 0 image frames")
    }

    func testL0AdaptiveSettleTrackerExitsImmediatelyAfterStabilization() async {
        let detector = FrameMotionDetector()
        let tracker = AdaptiveSettleTracker(
            detector: detector,
            pollIntervalMs: 85,
            motionThreshold: 0.03,
            settleThreshold: 0.015,
            requiredStableTicks: 2,
            defaultTimeoutMs: 900
        )

        let beforeFP = detector.fingerprint(fromLuma: makePatternThumbnail(base: 50), width: 32, height: 20)
        let anim1FP = detector.fingerprint(
            fromLuma: makePatternThumbnail(base: 50, mutatedBlocks16x16: Set(0..<30), mutationDelta: 100),
            width: 32,
            height: 20
        )
        let settledFP = detector.fingerprint(
            fromLuma: makePatternThumbnail(base: 50, mutatedBlocks16x16: Set(0..<80), mutationDelta: 120),
            width: 32,
            height: 20
        )

        // Sequence: poll 1 = anim1 (motion onset), poll 2 = settled (still animating vs poll 1),
        // poll 3 = settled (stable tick 1), poll 4 = settled (stable tick 2 -> immediate exit at ~340ms!)
        let clock = SendableClock(100.0)
        let sequence = [anim1FP, settledFP, settledFP, settledFP, settledFP]
        let idxActor = SampleIndexActor()

        let result = await tracker.waitUntilSettled(
            before: beforeFP,
            timeoutMs: 900,
            sleep: { ns in
                clock.advance(by: Double(ns) / 1_000_000_000.0)
            },
            now: { clock.now },
            sampleProvider: {
                let idx = await idxActor.next()
                return sequence[min(idx, sequence.count - 1)]
            }
        )

        XCTAssertTrue(result.screenChanged)
        XCTAssertTrue(result.settled, "Tracker must resolve as soon as 2 consecutive ticks stabilize")
        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(result.pollCount, 4)
        XCTAssertLessThan(result.elapsedMs, 450.0, "Must exit early (~340ms) instead of burning full 900ms cap")
        XCTAssertEqual(result.finalFingerprint, settledFP)

        // Also test hard timeout cap when UI keeps changing continuously
        let clock2 = SendableClock(200.0)
        let idxActor2 = SampleIndexActor()
        let timeoutRes = await tracker.waitUntilSettled(
            before: beforeFP,
            timeoutMs: 900,
            sleep: { ns in
                clock2.advance(by: Double(ns) / 1_000_000_000.0)
            },
            now: { clock2.now },
            sampleProvider: {
                let idx = await idxActor2.next()
                let blocks = Set((idx * 12)..<min(256, (idx * 12) + 40))
                return detector.fingerprint(
                    fromLuma: makePatternThumbnail(base: 50, mutatedBlocks16x16: blocks, mutationDelta: 110),
                    width: 32,
                    height: 20
                )
            }
        )
        XCTAssertTrue(timeoutRes.screenChanged)
        XCTAssertFalse(timeoutRes.settled)
        XCTAssertTrue(timeoutRes.timedOut)
        XCTAssertGreaterThanOrEqual(timeoutRes.elapsedMs, 890.0)
    }

    // MARK: - L1 Tests: Foreground Text Radar

    func testL1ForegroundTextRadarEmitsCompactDeduplicatedHintWithZeroImageBytes() async {
        let transport = VisionMockTransport()
        let pipeline = TieredVisionPipeline(config: EnvConfig(values: [:]))

        let snap1 = ScreenContextSnapshot(
            appName: "Microsoft Teams",
            windowTitle: "Calendar",
            focusedElement: "周四 12/24",
            cursorPoint: CGPoint(x: 812, y: 420)
        )
        let emitted1 = await pipeline.emitTextRadarIfChanged(snap1, transport: transport)
        XCTAssertEqual(
            emitted1,
            "[UI] Microsoft Teams | Window: Calendar | Focus: 周四 12/24 | Cursor(812,420)"
        )
        let approxTokens = ScreenContextSummary.approximateTokenCount(emitted1 ?? "")
        XCTAssertLessThanOrEqual(approxTokens, 35, "L1 hint should stay compact (~20-30 tokens)")

        // Identical app/window/focus (even with slight cursor movement) must NOT re-emit
        let snap1Jitter = ScreenContextSnapshot(
            appName: "Microsoft Teams",
            windowTitle: "Calendar",
            focusedElement: "周四 12/24",
            cursorPoint: CGPoint(x: 820, y: 425)
        )
        let emittedDuplicate = await pipeline.emitTextRadarIfChanged(snap1Jitter, transport: transport)
        XCTAssertNil(emittedDuplicate, "Unchanged structural UI state must be deduplicated")

        // Window/focus transition emits a new line
        let snap2 = ScreenContextSnapshot(
            appName: "Microsoft Teams",
            windowTitle: "Chat",
            focusedElement: "Message input",
            cursorPoint: CGPoint(x: 500, y: 900)
        )
        let emitted2 = await pipeline.emitTextRadarIfChanged(snap2, transport: transport)
        XCTAssertEqual(
            emitted2,
            "[UI] Microsoft Teams | Window: Chat | Focus: Message input | Cursor(500,900)"
        )

        let transportSnap = await transport.snapshot()
        XCTAssertEqual(transportSnap.hints.count, 2)
        XCTAssertEqual(transportSnap.attachments.count, 0, "L1 text radar must emit zero image bytes")

        let stats = await pipeline.stats()
        XCTAssertEqual(stats.textRadarSent, 2)
        XCTAssertEqual(stats.textRadarDeduplicated, 1)
    }

    func testL1RealtimeClientSendContextHintPrunesToLatestTwoAndNeverDeletesUserText() async throws {
        let recorder = OutboundJSONRecorder()
        let client = RealtimeClient(
            config: EnvConfig(values: [:]),
            outboundSenderOverride: { raw in
                await recorder.record(raw)
            }
        )

        try await client.sendUserText("Remember this prompt", attachedJPEG: nil, triggerResponse: false)
        try await client.sendContextHint("[UI] Finder | Window: Desktop")
        try await client.sendContextHint("[UI] Safari | Window: GitHub")
        try await client.sendContextHint("[UI] Xcode | Window: CopilotSkydive")

        let payloads = await recorder.all()
        let createItems = payloads.filter { ($0["type"] as? String) == "conversation.item.create" }
        let deleteIDs = payloads
            .filter { ($0["type"] as? String) == "conversation.item.delete" }
            .compactMap { $0["item_id"] as? String }

        // 1 user text item + 3 context hints = 4 creates; 3rd context hint evicts the 1st ctx_* item (cap 2)
        XCTAssertEqual(createItems.count, 4)
        XCTAssertEqual(deleteIDs.count, 1)
        XCTAssertTrue(deleteIDs[0].hasPrefix("ctx_"), "Only oldest ctx_* hint may be evicted")
        XCTAssertFalse(deleteIDs.contains { $0.hasPrefix("usr_") }, "User text item must NEVER be deleted")
        // Verify sendContextHint did NOT trigger response.create
        let responseCreates = payloads.filter { ($0["type"] as? String) == "response.create" }
        XCTAssertEqual(responseCreates.count, 0)
    }

    // MARK: - L2 Tests: 4 Triggers, Dual Resolution & ROI Coordinate Mapping

    func testL2SpeechOnsetCapturesAtStartAndSpeechStoppedDeduplicatesOrSendsDiff() async {
        let frameA = makeSyntheticCapturedFrame(thumbnail: makePatternThumbnail(base: 50))
        // Small delta (< 0.08): only 8 blocks = 3.125%
        let frameMinor = makeSyntheticCapturedFrame(
            thumbnail: makePatternThumbnail(base: 50, mutatedBlocks16x16: Set(0..<8), mutationDelta: 80)
        )
        // Significant delta (>= 0.08): 64 blocks = 25%
        let frameMajor = makeSyntheticCapturedFrame(
            thumbnail: makePatternThumbnail(base: 50, mutatedBlocks16x16: Set(0..<64), mutationDelta: 110)
        )

        let state = BoxedFrameState(frameA)
        let transport = VisionMockTransport()
        let pipeline = TieredVisionPipeline(
            config: EnvConfig(values: [:]),
            captureProvider: { fresh, w, q, roi in
                await state.next(fresh: fresh, maxWidth: w, quality: q, roi: roi)
            }
        )

        // Turn 1: onset captures frameA -> minor screen change (< 0.08) -> speechStopped SKIPS duplicate upload
        _ = await pipeline.handleSpeechOnset(transport: transport, frontmostApp: "Teams")
        await state.setFrame(frameMinor)
        let outcome1 = await pipeline.handleSpeechStopped(transport: transport, frontmostApp: "Teams")
        switch outcome1 {
        case .skippedUnchanged(_, let ratio):
            XCTAssertLessThan(ratio, 0.08)
        default:
            XCTFail("Expected skippedUnchanged when changedRatio < 0.08 since speechOnset, got \(outcome1)")
        }
        var snap = await transport.snapshot()
        XCTAssertEqual(snap.attachments.count, 1, "Duplicate speechStopped upload must be skipped")
        XCTAssertEqual(snap.attachments[0].detail, .high)

        // Turn 2: onset captures frameA -> major screen change (>= 0.08) -> speechStopped SENDS diff frame
        await state.setFrame(frameA)
        _ = await pipeline.handleSpeechOnset(transport: transport, frontmostApp: "Teams")
        await state.setFrame(frameMajor)
        let outcome2 = await pipeline.handleSpeechStopped(transport: transport, frontmostApp: "Teams")
        switch outcome2 {
        case .sentDiffFrame(_, let ratio):
            XCTAssertGreaterThanOrEqual(ratio, 0.08)
        default:
            XCTFail("Expected sentDiffFrame when changedRatio >= 0.08 since speechOnset, got \(outcome2)")
        }
        snap = await transport.snapshot()
        XCTAssertEqual(snap.attachments.count, 3) // 1 from turn1 + 2 from turn2 (onset + diff)
        XCTAssertEqual(snap.attachments[2].detail, .high)

        let stats = await pipeline.stats()
        XCTAssertEqual(stats.speechOnsetFramesSent, 2)
        XCTAssertEqual(stats.speechStoppedDuplicatesSkipped, 1)
        XCTAssertEqual(stats.speechStoppedDiffFramesSent, 1)
    }

    func testL2LowRadarEnforces2sCooldownMotionThresholdAndLowDetail() async {
        let clock = SendableClock(500.0)
        let baseFrame = makeSyntheticCapturedFrame(thumbnail: makePatternThumbnail(base: 40))
        // 20/256 = 7.8% (< 0.15 threshold)
        let smallChangeFrame = makeSyntheticCapturedFrame(
            thumbnail: makePatternThumbnail(base: 40, mutatedBlocks16x16: Set(0..<20), mutationDelta: 120)
        )
        // 80/256 = 31.25% (>= 0.15 threshold)
        let bigChange1 = makeSyntheticCapturedFrame(
            thumbnail: makePatternThumbnail(base: 40, mutatedBlocks16x16: Set(0..<80), mutationDelta: 120)
        )
        // Another 80 different blocks changed vs bigChange1
        let bigChange2 = makeSyntheticCapturedFrame(
            thumbnail: makePatternThumbnail(base: 40, mutatedBlocks16x16: Set(80..<180), mutationDelta: 120)
        )

        let state = BoxedFrameState(baseFrame)
        let transport = VisionMockTransport()
        let pipeline = TieredVisionPipeline(
            config: EnvConfig(values: [:]),
            captureProvider: { fresh, w, q, roi in
                await state.next(fresh: fresh, maxWidth: w, quality: q, roi: roi)
            },
            contextProvider: { ScreenContextSnapshot(appName: "Chrome") },
            clockProvider: { clock.now }
        )

        // Not listening / muted -> skipped
        let idleRes = await pipeline.evaluateLowRadarTick(transport: transport, isVoiceListening: false, isMuted: false)
        XCTAssertEqual(idleRes, .skippedNotListening)
        let mutedRes = await pipeline.evaluateLowRadarTick(transport: transport, isVoiceListening: true, isMuted: true)
        XCTAssertEqual(mutedRes, .skippedNotListening)

        // Seed baseline
        let seedRes = await pipeline.evaluateLowRadarTick(transport: transport, isVoiceListening: true, isMuted: false)
        XCTAssertEqual(seedRes, .seededBaseline)

        // Change < 0.15 -> skipped
        await state.setFrame(smallChangeFrame)
        let smallRes = await pipeline.evaluateLowRadarTick(transport: transport, isVoiceListening: true, isMuted: false)
        if case .skippedBelowMotionThreshold(let ratio) = smallRes {
            XCTAssertLessThan(ratio, 0.15)
        } else {
            XCTFail("Expected skippedBelowMotionThreshold, got \(smallRes)")
        }

        // Change >= 0.15 -> sends lowRadar (512px, q=0.55, detail=.low)
        await state.setFrame(bigChange1)
        let sent1 = await pipeline.evaluateLowRadarTick(transport: transport, isVoiceListening: true, isMuted: false)
        if case .sent(let ratio) = sent1 {
            XCTAssertGreaterThanOrEqual(ratio, 0.15)
        } else {
            XCTFail("Expected .sent, got \(sent1)")
        }
        await pipeline.transportQueue.flush()

        // 1.0s later (< 2.0s cooldown) with big change -> MUST be rate-limited
        clock.advance(by: 1.0)
        await state.setFrame(bigChange2)
        let cooldownRes = await pipeline.evaluateLowRadarTick(transport: transport, isVoiceListening: true, isMuted: false)
        XCTAssertEqual(cooldownRes, .skippedCooldown)

        // Advance another 1.1s (total 2.1s >= 2.0s) -> sends 2nd lowRadar frame
        clock.advance(by: 1.1)
        let sent2 = await pipeline.evaluateLowRadarTick(transport: transport, isVoiceListening: true, isMuted: false)
        if case .sent(let ratio) = sent2 {
            XCTAssertGreaterThanOrEqual(ratio, 0.15)
        } else {
            XCTFail("Expected .sent after 2s cooldown elapsed, got \(sent2)")
        }
        await pipeline.transportQueue.flush()

        let transportSnap = await transport.snapshot()
        XCTAssertEqual(transportSnap.attachments.count, 2)
        XCTAssertEqual(transportSnap.attachments[0].detail, .low)
        XCTAssertEqual(transportSnap.attachments[1].detail, .low)

        // Verify capture requests for lowRadar used 512px & 0.55 JPEG quality
        let reqs = await state.requests()
        XCTAssertTrue(reqs.allSatisfy { $0.maxWidth == 512 && abs($0.quality - 0.55) < 0.001 })
    }

    func testL2HighSniperDetailEncodingAndROICropCoordinateMapping() async throws {
        // 1. Verify RealtimeClient encodes `detail: "low"` and `detail: "high"` on `input_image`
        let recorder = OutboundJSONRecorder()
        let client = RealtimeClient(
            config: EnvConfig(values: [:]),
            outboundSenderOverride: { raw in await recorder.record(raw) }
        )
        let tinyJPEG = Data([0xFF, 0xD8, 0x01, 0x02, 0xFF, 0xD9])
        try await client.sendScreenAttachment(tinyJPEG, caption: "radar", detail: .low)
        try await client.sendScreenAttachment(tinyJPEG, caption: "sniper", detail: .high)

        let payloads = await recorder.all()
        let imageDetails: [String] = payloads.compactMap { msg in
            guard (msg["type"] as? String) == "conversation.item.create",
                  let item = msg["item"] as? [String: Any],
                  let content = item["content"] as? [[String: Any]] else { return nil }
            return content.first(where: { ($0["type"] as? String) == "input_image" })?["detail"] as? String
        }
        XCTAssertEqual(imageDetails, ["low", "high"])

        // 2. Verify ROI crop geometry preserves exact screen<->image mapping (even on multi-display non-zero origin)
        let fullFrame = makeSyntheticCapturedFrame(
            imageWidth: 1600,
            imageHeight: 900,
            screenOrigin: CGPoint(x: 1440, y: 100),
            screenSize: CGSize(width: 1920, height: 1080)
        )
        let roi = CGRect(x: 1440 + 480, y: 100 + 270, width: 640, height: 360)
        let cropped = try ScreenCaptureManager.cropFrame(
            fullFrame,
            roiScreenRect: roi,
            maxWidth: 1600,
            jpegQuality: 0.78
        )

        XCTAssertEqual(cropped.geometry.originX, 1440 + 480, accuracy: 2.0)
        XCTAssertEqual(cropped.geometry.originY, 100 + 270, accuracy: 2.0)
        XCTAssertEqual(cropped.geometry.screenWidth, 640, accuracy: 2.0)
        XCTAssertEqual(cropped.geometry.screenHeight, 360, accuracy: 2.0)

        // Round-trip a screen point inside the ROI -> image pixel -> global screen point
        let targetScreen = CGPoint(x: 1440 + 800, y: 100 + 450)
        let imgPt = cropped.geometry.toImage(screenX: Double(targetScreen.x), screenY: Double(targetScreen.y))
        let backToScreen = cropped.geometry.toScreen(imgX: Double(imgPt.x), imgY: Double(imgPt.y))
        XCTAssertEqual(backToScreen.x, targetScreen.x, accuracy: 0.5)
        XCTAssertEqual(backToScreen.y, targetScreen.y, accuracy: 0.5)

        // Verify clampedROIRect keeps ROI strictly within display bounds
        let bounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let cornerROI = TieredVisionPipeline.clampedROIRect(
            around: CGPoint(x: 20, y: 1060),
            size: CGSize(width: 640, height: 400),
            within: bounds
        )
        XCTAssertTrue(bounds.contains(cornerROI))
        XCTAssertEqual(cornerROI.minX, 0, accuracy: 0.01)
        XCTAssertEqual(cornerROI.maxY, 1080, accuracy: 0.01)
    }

    // MARK: - L3 Tests: Priority Queue (P0 Audio Protection), Sliding Window Pruning & Idle Compaction

    func testL3PriorityQueueDropsP2RadarUnderAudioBacklogWhileNeverDroppingP0OrP1() async throws {
        let log = SendOrderLog()
        let queue = PriorityTransportQueue(maxAudioBacklogMs: 60.0)

        // Gate to hold the first P0 audio send open while backlog builds (> 60ms = > 2,880 bytes at 24kHz PCM16)
        let releaseGate = AsyncGate()

        // Enqueue 3 P0 audio chunks of 1,920 bytes each (40ms each -> 120ms total backlog > 60ms)
        await queue.enqueueAudioPCM(byteCount: 1920) {
            await releaseGate.wait()
            await log.append("P0_audio_1")
        }
        await queue.enqueueAudioPCM(byteCount: 1920) {
            await log.append("P0_audio_2")
        }
        await queue.enqueueAudioPCM(byteCount: 1920) {
            await log.append("P0_audio_3")
        }

        // Verify estimatedAudioBacklogMs > 60ms
        let backlogMs = await queue.estimatedAudioBacklogMs
        XCTAssertGreaterThan(backlogMs, 60.0)

        // Enqueue P1 control/sniper while backlog is high -> must NOT be dropped and runs right after P0
        async let p1Result: String = queue.enqueueControlAndSniper(label: "sniper") {
            await log.append("P1_sniper")
            return "ok"
        }

        // Enqueue P2 lowRadar while backlog > 60ms -> MUST be automatically dropped!
        let radarOutcome = await queue.enqueueLowRadar(label: "radar_under_backlog") {
            await log.append("P2_radar_should_not_run")
        }
        XCTAssertEqual(radarOutcome, .dropped(.audioBacklog))

        // Release P0 gate and flush
        await releaseGate.open()
        let p1Val = try await p1Result
        XCTAssertEqual(p1Val, "ok")
        await queue.flush()

        let events = await log.all()
        XCTAssertEqual(events, ["P0_audio_1", "P0_audio_2", "P0_audio_3", "P1_sniper"])

        let metrics = await queue.metrics()
        XCTAssertEqual(metrics.sentAudioCount, 3)
        XCTAssertEqual(metrics.sentControlCount, 1)
        XCTAssertEqual(metrics.sentRadarCount, 0)
        XCTAssertEqual(metrics.droppedRadarCount, 1)
        XCTAssertEqual(metrics.lastDropReason, .audioBacklog)
    }

    func testL3PriorityQueueCoalescesP2SingleSlotBuffer() async {
        let log = SendOrderLog()
        let queue = PriorityTransportQueue(maxAudioBacklogMs: 60.0)
        let gate = AsyncGate()

        // Block drain loop on a P1 job so multiple P2 radar frames queue up
        await queue.enqueueControlFireAndForget(label: "hold") {
            await gate.wait()
            await log.append("P1_hold")
        }
        // Yield briefly so P1_hold enters execution
        try? await Task.sleep(nanoseconds: 15_000_000)

        let r1 = await queue.enqueueLowRadar(label: "r1") { await log.append("P2_r1") }
        let r2 = await queue.enqueueLowRadar(label: "r2") { await log.append("P2_r2") }
        let r3 = await queue.enqueueLowRadar(label: "r3") { await log.append("P2_r3") }

        XCTAssertEqual(r1, .enqueued)
        XCTAssertEqual(r2, .coalesced)
        XCTAssertEqual(r3, .coalesced)

        await gate.open()
        await queue.flush()

        let events = await log.all()
        XCTAssertEqual(events, ["P1_hold", "P2_r3"], "Single-slot P2 buffer must overwrite stale radar frames with latest")
        let m = await queue.metrics()
        XCTAssertEqual(m.coalescedRadarCount, 2)
        XCTAssertEqual(m.sentRadarCount, 1)
    }

    func testL3SupportsItemDeletePrunesOldestImagesBeyondKeepLimitAndPreservesUserText() async throws {
        // 1. Unit test VisionBudgetController sliding window (default keepScreenshots = 3)
        var budget = VisionBudgetController(keepScreenshots: 3)
        XCTAssertEqual(budget.recordFrameSent(tier: .highSniper, imageItemID: "img_1", supportsItemDelete: true), .ok)
        XCTAssertEqual(budget.recordFrameSent(tier: .highSniper, imageItemID: "img_2", supportsItemDelete: true), .ok)
        XCTAssertEqual(budget.recordFrameSent(tier: .highSniper, imageItemID: "img_3", supportsItemDelete: true), .ok)
        // 4th image evicts img_1
        XCTAssertEqual(
            budget.recordFrameSent(tier: .highSniper, imageItemID: "img_4", supportsItemDelete: true),
            .pruneItems(["img_1"])
        )
        // User text prefix is defensively ignored and never evicted
        XCTAssertEqual(budget.recordFrameSent(tier: .lowRadar, imageItemID: "usr_prompt", supportsItemDelete: true), .ok)
        XCTAssertEqual(budget.trackedImageItemIDs, ["img_2", "img_3", "img_4"])

        // 2. Wire-level verification on RealtimeClient with default keepScreenshots = 3
        let recorder = OutboundJSONRecorder()
        let client = RealtimeClient(
            config: EnvConfig(values: [:]),
            outboundSenderOverride: { raw in await recorder.record(raw) }
        )
        let jpeg = Data([0xFF, 0xD8, 0xAA, 0xBB, 0xFF, 0xD9])
        try await client.sendUserText("Keep my question forever", attachedJPEG: jpeg, triggerResponse: false)
        try await client.sendScreenAttachment(jpeg, caption: "img2", detail: .high)
        try await client.sendScreenAttachment(jpeg, caption: "img3", detail: .high)
        try await client.sendScreenAttachment(jpeg, caption: "img4", detail: .low)
        try await client.sendScreenAttachment(jpeg, caption: "img5", detail: .high)

        let payloads = await recorder.all()
        let deletedIDs = payloads
            .filter { ($0["type"] as? String) == "conversation.item.delete" }
            .compactMap { $0["item_id"] as? String }

        // 5 images with keepScreenshots=3 -> oldest 2 images deleted, 0 user texts deleted
        XCTAssertEqual(deletedIDs.count, 2)
        XCTAssertTrue(deletedIDs.allSatisfy { $0.hasPrefix("img_") })
        XCTAssertFalse(deletedIDs.contains { $0.hasPrefix("usr_") })
    }

    func testL3NoItemDeleteDefersCompactionWhileBusyAndTriggersOnlyWhenIdle() async {
        // Native gpt-live mode: supportsItemDelete == false
        var budget = VisionBudgetController(
            highMaxWidth: 1600,
            keepScreenshots: 3,
            maxEstimatedVisionTokens: 4_000,
            maxHighFramesBeforeCompaction: 16
        )

        // Mark session busy (mid-speech + response in flight)
        _ = budget.updateActivity(isMidSpeech: true, responseInFlight: true, toolExecutionInFlight: false, supportsItemDelete: false)

        // Send 3 highSniper frames = 3 * 1,400 = 4,200 tokens (> 4,000 budget) while busy
        XCTAssertEqual(budget.recordFrameSent(tier: .highSniper, supportsItemDelete: false), .ok)
        XCTAssertEqual(budget.recordFrameSent(tier: .highSniper, supportsItemDelete: false), .ok)
        let busyDecision = budget.recordFrameSent(tier: .highSniper, supportsItemDelete: false)
        if case .compactionDeferredBusy(let snap) = busyDecision {
            XCTAssertEqual(snap.highFrames, 3)
            XCTAssertEqual(snap.estimatedVisionTokens, 4_200)
            XCTAssertTrue(snap.compactionPending)
        } else {
            XCTFail("Must defer compaction while busy, got \(busyDecision)")
        }

        // Speech stops, but response is STILL in flight -> still deferred!
        let stillBusy = budget.updateActivity(isMidSpeech: false, responseInFlight: true, supportsItemDelete: false)
        if case .compactionDeferredBusy = stillBusy {
            // expected
        } else {
            XCTFail("Must still defer compaction while responseInFlight == true, got \(stillBusy)")
        }

        // Response finishes -> session is now IDLE -> compaction recommended immediately!
        let idleDecision = budget.updateActivity(isMidSpeech: false, responseInFlight: false, toolExecutionInFlight: false, supportsItemDelete: false)
        if case .compactionRecommended(let snap) = idleDecision {
            XCTAssertEqual(snap.highFrames, 3)
            XCTAssertEqual(snap.estimatedVisionTokens, 4_200)
        } else {
            XCTFail("Must recommend compaction immediately once session becomes idle, got \(idleDecision)")
        }

        // After compaction completes, reset clears counters cleanly
        budget.resetAfterCompaction()
        let resetSnap = budget.snapshot(supportsItemDelete: false)
        XCTAssertEqual(resetSnap.highFrames, 0)
        XCTAssertEqual(resetSnap.lowFrames, 0)
        XCTAssertEqual(resetSnap.estimatedVisionTokens, 0)
        XCTAssertFalse(resetSnap.compactionPending)
    }

    // MARK: - End-to-End AgentSession Integration (Speech Onset Dedup + Idle Compaction)

    @MainActor
    func testAgentSessionEndToEndSpeechOnsetDeduplicationAndIdleCompaction() async throws {
        let frame = makeSyntheticCapturedFrame(thumbnail: makePatternThumbnail(base: 80))
        // Budget = 2,000 tokens (2 high frames = 2,800 >= 2,000) to test compaction deterministically in gpt-live mode
        let config = EnvConfig(values: [
            "COPILOT_VISION_TIERED_ENABLED": "true",
            "COPILOT_VISION_BUDGET_TOKENS": "2000",
            "COPILOT_VISION_MAX_HIGH_FRAMES": "2"
        ])
        let transport = VisionMockTransport(supportsItemDelete: false, initiallyConnected: true)
        let appState = AppState()
        let session = AgentSession(
            state: appState,
            config: config,
            realtime: transport,
            captureFrameHook: { _ in frame },
            frontmostAppHook: { ("Microsoft Teams", "com.microsoft.teams2", 42) }
        )

        // Allow init's compaction handler registration task to settle
        try await Task.sleep(nanoseconds: 30_000_000)

        // Turn 1: speechStarted captures onset frame #1 (1,400 tokens) -> speechStopped with UNCHANGED screen skips duplicate!
        session.dispatchEventForTesting(.speechStarted)
        try await Task.sleep(nanoseconds: 50_000_000)
        session.dispatchEventForTesting(.speechStopped)
        try await Task.sleep(nanoseconds: 60_000_000)

        var snap = await transport.snapshot()
        XCTAssertEqual(snap.attachments.count, 1, "Unchanged screen between speechStarted and speechStopped must not double-upload")
        XCTAssertEqual(snap.createResponses, 1)
        XCTAssertEqual(snap.disconnects, 0, "Under budget — must not compact yet")

        // Turn 1 finishes
        session.dispatchEventForTesting(.responseDone)
        try await Task.sleep(nanoseconds: 40_000_000)

        // Turn 2: speechStarted sends onset frame #2 (total 2,800 tokens >= 2,000 budget),
        // while mid-speech -> compaction MUST be deferred!
        session.dispatchEventForTesting(.speechStarted)
        try await Task.sleep(nanoseconds: 50_000_000)
        snap = await transport.snapshot()
        XCTAssertEqual(snap.disconnects, 0, "Compaction must NOT interrupt active speech")

        session.dispatchEventForTesting(.speechStopped)
        try await Task.sleep(nanoseconds: 60_000_000)
        snap = await transport.snapshot()
        XCTAssertEqual(snap.disconnects, 0, "Compaction must NOT interrupt active response")

        // Turn 2 finishes -> session becomes IDLE -> seamless idle compaction triggers automatically!
        session.dispatchEventForTesting(.responseDone)
        try await Task.sleep(nanoseconds: 120_000_000)

        snap = await transport.snapshot()
        XCTAssertEqual(snap.disconnects, 1, "Idle compaction must disconnect old gpt-live session")
        XCTAssertEqual(snap.connects, 1, "Idle compaction must reconnect cleanly")
        XCTAssertTrue(
            snap.hints.contains(where: { $0.contains("[Session Compacted]") }),
            "Compaction must carry forward task/app context via sendContextHint"
        )
        XCTAssertTrue(
            snap.attachments.contains(where: { $0.caption.contains("Post-compaction") && $0.detail == .high }),
            "Compaction must attach 1 fresh high-res frame after reconnect"
        )

        let postBudget = await session.visionPipeline.budgetSnapshot(supportsItemDelete: false)
        XCTAssertEqual(postBudget.estimatedVisionTokens, 0, "Budget counters must reset after compaction")
        XCTAssertEqual(postBudget.highFrames, 0)
    }

    // MARK: - Telemetry Events Verification

    func testTelemetryLogsAllFourTieredVisionEvents() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-vision-telemetry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let config = EnvConfig(values: [
            "COPILOT_VISION_TIERED_ENABLED": "true",
            "COPILOT_VISION_RADAR_MIN_INTERVAL_MS": "2000",
            "COPILOT_VISION_RADAR_CHANGE_THRESHOLD": "0.15",
            "COPILOT_VISION_BUDGET_TOKENS": "2000",
            "COPILOT_VISION_MAX_HIGH_FRAMES": "2"
        ])
        let telemetry = TelemetryLogger(
            config: config,
            directory: tmpDir,
            enabledOverride: true,
            saveScreenshotsOverride: false
        )
        let clock = SendableClock(90_000.0)
        let transport = VisionMockTransport(supportsItemDelete: false)
        let frameA = makeSyntheticCapturedFrame(fillLuma: 20)
        let frameB = makeSyntheticCapturedFrame(fillLuma: 240)
        let capture = BoxedFrameState(frameA)
        let audioGate = AsyncGate()

        let pipeline = TieredVisionPipeline(
            config: config,
            telemetry: telemetry,
            captureProvider: { fresh, maxW, quality, roi in
                await capture.next(fresh: fresh, maxWidth: maxW, quality: quality, roi: roi)
            },
            contextProvider: {
                ScreenContextSnapshot(appName: "Microsoft Teams", windowTitle: "Calendar")
            },
            clockProvider: { clock.now }
        )

        // 1. vision_text_radar
        _ = await pipeline.emitTextRadarIfChanged(transport: transport)
        // 2. vision_frame_sent (speechOnset #1 = 1,400 tokens, then become idle)
        _ = await pipeline.handleSpeechOnset(transport: transport, frontmostApp: "Microsoft Teams")
        _ = await pipeline.updateSessionActivity(
            isMidSpeech: false,
            responseInFlight: false,
            toolExecutionInFlight: false,
            supportsItemDelete: false
        )

        // 3. vision_radar_dropped_audio_p0 (create 100ms > 60ms P0 audio backlog while idle)
        await pipeline.transportQueue.enqueueAudioPCM(byteCount: 4800) {
            await audioGate.wait()
        }
        await capture.setFrame(frameB)
        clock.advance(by: 3.0)
        let radarOutcome = await pipeline.evaluateLowRadarTick(
            transport: transport,
            isVoiceListening: true,
            isMuted: false
        )
        if case .droppedAudioP0(.audioBacklog) = radarOutcome {
            // expected
        } else {
            XCTFail("Expected .droppedAudioP0(.audioBacklog), got \(radarOutcome)")
        }
        await audioGate.open()
        await pipeline.transportQueue.flush()

        // 4. vision_compaction_triggered (exceed budget with frame #2 then transition to idle)
        _ = await pipeline.handleSpeechOnset(transport: transport, frontmostApp: "Microsoft Teams")
        _ = await pipeline.updateSessionActivity(
            isMidSpeech: false,
            responseInFlight: false,
            toolExecutionInFlight: false,
            supportsItemDelete: false
        )

        guard let logURL = telemetry.fileURL else {
            XCTFail("Expected telemetry.fileURL to be created")
            return
        }
        let content = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertTrue(content.contains("\"vision_text_radar\""), "Missing vision_text_radar telemetry event")
        XCTAssertTrue(content.contains("\"vision_frame_sent\""), "Missing vision_frame_sent telemetry event")
        XCTAssertTrue(content.contains("\"vision_radar_dropped_audio_p0\""), "Missing vision_radar_dropped_audio_p0 telemetry event")
        XCTAssertTrue(content.contains("\"vision_compaction_triggered\""), "Missing vision_compaction_triggered telemetry event")
    }
}

// MARK: - Small Test Synchronization Helpers

private actor SampleIndexActor {
    private var idx = 0
    func next() -> Int {
        let cur = idx
        idx += 1
        return cur
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for w in pending {
            w.resume()
        }
    }
}
