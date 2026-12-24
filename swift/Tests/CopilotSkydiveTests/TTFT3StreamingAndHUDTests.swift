import AppKit
import Combine
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

private final class TTFT3LockedBox<Value>: @unchecked Sendable {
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

private actor TTFT3MockRealtimeTransport: RealtimeTransport {
    private var handler: (@Sendable (RealtimeEvent) -> Void)?
    private(set) var sentTexts: [String] = []

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {
        self.handler = handler
    }

    func connect() async throws {}
    func disconnect() async {}
    func connected() async -> Bool { true }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        sentTexts.append(text)
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func createResponse() async throws {}
    func cancelResponse() async {}
    func resetConversation(rotateCacheKey: Bool) async {}
}

final class TTFT3StreamingAndHUDTests: XCTestCase {

    // MARK: - Helpers

    private let pictureBounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)

    @MainActor
    private func makeIsolatedState() throws -> (state: AppState, cleanup: () -> Void) {
        let suiteName = "skydive.ttft3.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let state = AppState(userDefaults: defaults)
        return (state, { defaults.removePersistentDomain(forName: suiteName) })
    }

    private func makeSolidFrame(
        displayID: CGDirectDisplayID = 401,
        screenRect: CGRect = CGRect(x: 0, y: 0, width: 2560, height: 1440),
        imageWidth: Int = 1280,
        imageHeight: Int = 720,
        luminance: CGFloat = 0.18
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
            thumbnail: [UInt8](repeating: 48, count: 640),
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    private func readTelemetryRecords(at fileURL: URL) throws -> [[String: Any]] {
        let raw = try String(contentsOf: fileURL, encoding: .utf8)
        return raw
            .split(separator: "\n")
            .compactMap { line -> [String: Any]? in
                guard let data = line.data(using: .utf8) else { return nil }
                return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            }
    }

    // MARK: - 1. Incremental Streaming `ink text1` (Colon Trigger -> In-Place Append -> No-Duplicate Finalize)

    @MainActor
    func testStreamingInkText1StartsOnColonUpdatesInPlaceWithSameIDAndFinalizesWithoutDuplication() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        // Realistic non-1.0 ptScale = 2.0 fixture (1280x720 picture -> 2560x1440 screen).
        let frame = try makeSolidFrame(
            displayID: 401,
            screenRect: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            imageWidth: 1280,
            imageHeight: 720
        )
        let session = DesktopSession(
            state: state,
            realtime: TTFT3MockRealtimeTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(captureFrame: { _ in frame })
        )
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        session.dispatchEventForTesting(.responseCreated)

        // Delta 1: valid header through colon `:` -> overlay MUST start immediately BEFORE `\n`!
        session.dispatchEventForTesting(.assistantTextDelta("ink text1 white 24 400,200:"))
        XCTAssertEqual(state.floatingLabels.count, 1, "ink text1 overlay must project immediately upon colon")
        let initialLabel = try XCTUnwrap(state.floatingLabels.first)
        XCTAssertTrue(initialLabel.id.hasPrefix("ink_text_"))
        XCTAssertEqual(initialLabel.text, "", "Colon-only streaming pill must not render raw ID as text")
        XCTAssertTrue(initialLabel.isStreaming)
        XCTAssertEqual(initialLabel.fontSize, 48.0, accuracy: 0.5, "24px * ptScale(2.0) must equal 48pt")
        XCTAssertEqual(initialLabel.x, 400.0 / 1280.0, accuracy: 0.001)
        XCTAssertEqual(initialLabel.y, 200.0 / 720.0, accuracy: 0.001)
        let initialUUID = try XCTUnwrap(session.inkLayer.texts.first?.id)

        // Delta 2: first text tokens arrive -> MUST update in place with exact same overlay ID.
        session.dispatchEventForTesting(.assistantTextDelta("你好"))
        XCTAssertEqual(state.floatingLabels.count, 1)
        let secondLabel = try XCTUnwrap(state.floatingLabels.first)
        XCTAssertEqual(secondLabel.id, initialLabel.id, "Streaming delta must preserve exact overlay ID")
        XCTAssertEqual(secondLabel.text, "你好")
        XCTAssertTrue(secondLabel.isStreaming)
        XCTAssertEqual(session.inkLayer.texts.count, 1)
        XCTAssertEqual(session.inkLayer.texts.first?.id, initialUUID)

        // Delta 3: trailing tokens + `\n` -> MUST finalize in place without duplicating pill.
        session.dispatchEventForTesting(.assistantTextDelta("，已完成\n"))
        let finalized = await waitUntil {
            !session.isCommandRunnerActive
                && state.floatingLabels.first?.isStreaming == false
                && state.floatingLabels.first?.text == "你好，已完成"
        }
        XCTAssertTrue(finalized, "Streaming ink text1 must finalize cleanly after newline")
        XCTAssertEqual(state.floatingLabels.count, 1, "Finalizing on newline must NEVER create a duplicate pill")
        XCTAssertEqual(state.floatingLabels.first?.id, initialLabel.id, "Finalized pill must retain the same overlay ID")
        XCTAssertEqual(state.floatingLabels.first?.text, "你好，已完成")
        XCTAssertEqual(state.floatingLabels.first?.isStreaming, false)
        XCTAssertEqual(session.inkLayer.texts.count, 1)
        XCTAssertEqual(session.inkLayer.texts.first?.id, initialUUID)
        XCTAssertEqual(session.inkLayer.texts.first?.isStreaming, false)

        // Direct `text1` shorthand form also streams and finalizes cleanly without duplication.
        session.dispatchEventForTesting(.assistantTextDelta("text1 white 20 600,450:"))
        XCTAssertEqual(state.floatingLabels.count, 2)
        let directInitial = try XCTUnwrap(state.floatingLabels.last)
        XCTAssertTrue(directInitial.isStreaming)
        XCTAssertEqual(directInitial.text, "")

        session.dispatchEventForTesting(.assistantTextDelta("快捷"))
        XCTAssertEqual(state.floatingLabels.count, 2)
        XCTAssertEqual(state.floatingLabels.last?.id, directInitial.id)
        XCTAssertEqual(state.floatingLabels.last?.text, "快捷")

        session.dispatchEventForTesting(.assistantTextDelta("回复\n"))
        let directFinalized = await waitUntil {
            !session.isCommandRunnerActive
                && state.floatingLabels.last?.isStreaming == false
                && state.floatingLabels.last?.text == "快捷回复"
        }
        XCTAssertTrue(directFinalized)
        XCTAssertEqual(state.floatingLabels.count, 2)
        XCTAssertEqual(state.floatingLabels.last?.id, directInitial.id)
    }

    func testInkTextPillTimingHoldsStreamingUntilFinalizedWithoutRestartingEntrance() {
        let timing = InkTextPillTiming.default

        // During the 265ms entrance animation, streaming overlaps cleanly with SSE generation.
        let entranceRing = timing.evaluate(elapsed: 0.15, characterCount: 0, isStreaming: true)
        XCTAssertEqual(entranceRing.phase, .ringHold)
        XCTAssertTrue(entranceRing.isAnimating)

        // After miniPillEnd while text is still empty, holds compact mini-pill with live trailing white dot.
        let waitingEmpty = timing.evaluate(elapsed: 0.40, characterCount: 0, isStreaming: true)
        XCTAssertEqual(waitingEmpty.phase, .streaming)
        XCTAssertEqual(waitingEmpty.revealedCharCount, 0)
        XCTAssertEqual(waitingEmpty.trailingWhiteDotRatio, 1.0, accuracy: 0.001)

        // After all currently received chars are revealed while still streaming, NEVER detaches metaball prematurely.
        let holdingStreaming = timing.evaluate(elapsed: 2.0, characterCount: 4, isStreaming: true)
        XCTAssertEqual(holdingStreaming.phase, .streaming)
        XCTAssertEqual(holdingStreaming.revealedCharCount, 4)
        XCTAssertEqual(holdingStreaming.trailingWhiteDotRatio, 1.0, accuracy: 0.001)
        XCTAssertEqual(holdingStreaming.metaballDetachProgress, 0.0, accuracy: 0.001)

        // Once finalized (`isStreaming == false`), normal detach -> hold -> fade -> settled plays.
        let detaching = timing.evaluate(
            elapsed: timing.streamEnd(characterCount: 4) + 0.05,
            characterCount: 4,
            isStreaming: false
        )
        XCTAssertEqual(detaching.phase, .metaballDetach)
    }

    // MARK: - 2. Non-Visual & Malformed Commands NEVER Stream Before Newline

    @MainActor
    func testNonVisualAndMalformedCommandsNeverTriggerStreamingPreviewBeforeNewline() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let frame = try makeSolidFrame()
        let executedMoves = TTFT3LockedBox(0)
        let executedClicks = TTFT3LockedBox(0)
        let executedPresses = TTFT3LockedBox(0)

        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            clickAction: { _, _, _, _ in executedClicks.value += 1 },
            moveAction: { _ in executedMoves.value += 1 },
            pressKeysAction: { _, _ in
                executedPresses.value += 1
                return true
            }
        )
        let session = DesktopSession(
            state: state,
            realtime: TTFT3MockRealtimeTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: env
        )
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        let forbiddenNonStreamingLines = [
            "move 100,200",
            "move100,200",
            "click",
            "click left",
            "press enter",
            "hotkey spotlight",
            "sleep 250",
            "text hello world",
            "*** Begin Patch",
            "ink pen down red 4 10,10",
            "ink bg on black",
            "ink eraser 10,10",
            "ink text1 white 24 400,200",           // missing colon
            "ink text1 notacolor 24 400,200:hi",    // malformed color
            "ink text1 white 0 400,200:hi",         // non-positive size
            "ink text1 white 24 +10,+20:hi",        // relative point
            "ink text1 white 24 9999,9999:hi",      // out of pictureBounds
            "ink text1 white 24 100,100 200,200:hi",// >1 point
            "ink text1 white 24:hi",                // missing point
        ]

        for line in forbiddenNonStreamingLines {
            XCTAssertEqual(
                DesktopCommandSyntax.classifyPartialLine(line, pictureBounds: pictureBounds),
                .none,
                "Partial line '\(line)' must NEVER trigger streaming preview before newline"
            )
            XCTAssertNil(
                DesktopCommandSyntax.parsePartialInkText1(line, pictureBounds: pictureBounds),
                "Partial line '\(line)' must NOT parse as PartialInkText1Preview"
            )
        }

        // Verify live DesktopSession buffering for real partial external commands (without `\n`).
        for partialCommand in [
            "move 100,200",
            "click",
            "press enter",
            "*** Begin Patch",
            "ink pen down red 4 10,10",
        ] {
            session.dispatchEventForTesting(.responseCreated)
            session.dispatchEventForTesting(.assistantTextDelta(partialCommand))
            await Task.yield()

            XCTAssertEqual(executedMoves.value, 0, "'\(partialCommand)' must not execute move before newline")
            XCTAssertEqual(executedClicks.value, 0, "'\(partialCommand)' must not execute click before newline")
            XCTAssertEqual(executedPresses.value, 0, "'\(partialCommand)' must not execute press before newline")
            XCTAssertTrue(state.floatingLabels.isEmpty, "'\(partialCommand)' must not create ink text1 preview")
            XCTAssertEqual(state.streamingAnswer, "", "'\(partialCommand)' must not flash as prose narration")
        }
    }

    // MARK: - 3. Incremental Prose Narration Streaming & Ambiguous ASCII Guard

    @MainActor
    func testStreamingProseNarrationStreamsCJKAndDisambiguatedEnglishWhileBufferingAmbiguousASCII() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let frame = try makeSolidFrame()
        let session = DesktopSession(
            state: state,
            realtime: TTFT3MockRealtimeTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(captureFrame: { _ in frame })
        )
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        // 1. CJK line streams incrementally BEFORE `\n`.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("正在"))
        XCTAssertEqual(state.streamingAnswer, "正在")
        XCTAssertTrue(state.streamingAnswerIsProse)
        XCTAssertTrue(state.isStreamingAnswer)

        session.dispatchEventForTesting(.assistantTextDelta("打开设置"))
        XCTAssertEqual(state.streamingAnswer, "正在打开设置")
        XCTAssertTrue(state.isStreamingAnswer)

        session.dispatchEventForTesting(.assistantTextDelta("\n"))
        XCTAssertEqual(state.streamingAnswer, "正在打开设置")
        XCTAssertFalse(state.streamingAnswer.contains("\n"))

        // 2. Ambiguous ASCII prefixes MUST wait until disambiguated so commands NEVER flash as prose.
        let ambiguousPrefixes = ["sl", "ink", "mo", "mov", "***", "Opening", "foo.bar", "- move", "`click`", "{\"command\":"]
        for prefix in ambiguousPrefixes {
            XCTAssertEqual(
                DesktopCommandSyntax.classifyPartialLine(prefix, pictureBounds: pictureBounds),
                .none,
                "Ambiguous ASCII prefix '\(prefix)' must be buffered until disambiguated"
            )
        }

        // Verify live session does not flash `"sl"` / `"ink"` / `"mo"` when starting a fresh line.
        session.dispatchEventForTesting(.responseCreated)
        state.streamingAnswer = ""
        session.dispatchEventForTesting(.assistantTextDelta("sl"))
        XCTAssertEqual(state.streamingAnswer, "", "Ambiguous 'sl' must not flash as prose")
        session.dispatchEventForTesting(.assistantTextDelta("eep 10"))
        XCTAssertEqual(state.streamingAnswer, "", "'sleep 10' must never flash as prose")

        // 3. Disambiguated English prose streams after first whitespace-delimited non-command token.
        session.dispatchEventForTesting(.responseCreated)
        state.streamingAnswer = ""
        session.dispatchEventForTesting(.assistantTextDelta("Opening"))
        XCTAssertEqual(state.streamingAnswer, "", "Single incomplete ASCII token 'Opening' buffers until whitespace")
        session.dispatchEventForTesting(.assistantTextDelta(" the settings"))
        XCTAssertEqual(state.streamingAnswer, "Opening the settings", "Disambiguated English prose must stream before newline")
        XCTAssertTrue(state.streamingAnswerIsProse)
        XCTAssertTrue(state.isStreamingAnswer)

        // 4. Trailing inline command prefix after CJK sentence punctuation is held back cleanly.
        session.dispatchEventForTesting(.responseCreated)
        state.streamingAnswer = ""
        session.dispatchEventForTesting(.assistantTextDelta("我先打开应用。"))
        XCTAssertEqual(state.streamingAnswer, "我先打开应用。")
        session.dispatchEventForTesting(.assistantTextDelta("hot"))
        XCTAssertEqual(state.streamingAnswer, "我先打开应用。", "Trailing 'hot' command prefix must never flash as prose")
        session.dispatchEventForTesting(.assistantTextDelta("key spotlight"))
        XCTAssertEqual(state.streamingAnswer, "我先打开应用。", "Trailing 'hotkey spotlight' must never flash as prose")
    }

    // MARK: - 4. Mid-Stream Interruption Cleanup & 3-Metric Monotonic Latency Telemetry

    @MainActor
    func testInterruptedMidStreamInkText1CleansUpCleanlyWithoutRemovingFinalizedPills() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let frame = try makeSolidFrame()
        let session = DesktopSession(
            state: state,
            realtime: TTFT3MockRealtimeTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(captureFrame: { _ in frame })
        )
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        // Commit a finalized pill first.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("ink text1 white 20 180,120:已保留\n"))
        let committed = await waitUntil {
            !session.isCommandRunnerActive && state.floatingLabels.count == 1 && state.floatingLabels[0].isStreaming == false
        }
        XCTAssertTrue(committed)
        let keptID = try XCTUnwrap(state.floatingLabels.first?.id)

        // Start a second mid-stream `ink text1` pill and interrupt BEFORE `\n`.
        session.dispatchEventForTesting(.assistantTextDelta("ink text1 white 24 400,320:"))
        session.dispatchEventForTesting(.assistantTextDelta("半截未完成"))
        XCTAssertEqual(state.floatingLabels.count, 2)
        XCTAssertTrue(state.floatingLabels.contains(where: { $0.text == "半截未完成" && $0.isStreaming }))

        session.interrupt()

        XCTAssertEqual(state.floatingLabels.count, 1, "Interrupted mid-stream preview must be removed cleanly")
        XCTAssertEqual(state.floatingLabels.first?.id, keptID, "Already-finalized pill must remain intact")
        XCTAssertEqual(session.inkLayer.texts.count, 1)
        XCTAssertEqual(session.inkLayer.texts.first?.text, "已保留")

        // Empty-payload colon line ending in `\n` (syntax error) must also clean up its streaming preview.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("ink text1 white 24 500,420:"))
        XCTAssertEqual(state.floatingLabels.count, 2)
        session.dispatchEventForTesting(.assistantTextDelta("\n"))
        XCTAssertEqual(state.floatingLabels.count, 1, "Empty colon-only ink text1 error must remove unfinalized preview")
        XCTAssertEqual(session.inkLayer.texts.count, 1)
    }

    @MainActor
    func testMonotonicTurnLatencyTelemetryEmitsAcknowledgeMeaningfulAndActionMilestones() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttft3-telemetry-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let telemetry = TelemetryLogger(
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: tempFile
        )
        let frame = try makeSolidFrame()
        let transport = TTFT3MockRealtimeTransport()
        let moveDispatched = TTFT3LockedBox(false)
        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            moveAction: { _ in moveDispatched.value = true },
            postActionSleep: { _ in }
        )
        let session = DesktopSession(
            state: state,
            realtime: transport,
            telemetry: telemetry,
            environment: env
        )
        var simulatedNow: CFAbsoluteTime = 1000.0
        session.nowProvider = { simulatedNow }

        // Turn 1: Voice turn with partial transcript -> speechStopped -> final transcript -> streaming prose -> external move action.
        session.dispatchEventForTesting(.speechStarted)
        simulatedNow += 0.100
        session.dispatchEventForTesting(.userTranscript("打开", isFinal: false))
        simulatedNow += 0.050
        session.dispatchEventForTesting(.speechStopped)
        simulatedNow += 0.120
        session.dispatchEventForTesting(.userTranscript("打开设置", isFinal: true))

        let turnSent = await waitUntil { await transport.sentTexts.count == 1 }
        XCTAssertTrue(turnSent)

        simulatedNow += 0.180
        session.dispatchEventForTesting(.responseCreated)
        simulatedNow += 0.045
        session.dispatchEventForTesting(.assistantTextDelta("正在打开"))
        simulatedNow += 0.060
        session.dispatchEventForTesting(.assistantTextDelta("设置\nmove 400,200\n"))

        let moved = await waitUntil { moveDispatched.value && !session.isCommandRunnerActive }
        XCTAssertTrue(moved)
        telemetry.flush()

        let records1 = try readTelemetryRecords(at: tempFile)
        let ackEvents1 = records1.filter { ($0["name"] as? String) == "turn.ttf_acknowledge" }
        let meaningfulEvents1 = records1.filter { ($0["name"] as? String) == "turn.ttf_meaningful" }
        let actionEvents1 = records1.filter { ($0["name"] as? String) == "turn.ttf_action" }

        XCTAssertEqual(ackEvents1.count, 1)
        XCTAssertEqual(meaningfulEvents1.count, 1)
        XCTAssertEqual(actionEvents1.count, 1)

        let ackMs1 = try XCTUnwrap(ackEvents1.first?["ms_since_turn_start"] as? Double)
        let speechStopAckMs = try XCTUnwrap(ackEvents1.first?["ms_since_speech_stop"] as? Double)
        let meaningfulMs1 = try XCTUnwrap(meaningfulEvents1.first?["first_visible_glyph_ms"] as? Double)
        let actionMs1 = try XCTUnwrap(actionEvents1.first?["first_external_action_ms"] as? Double)

        XCTAssertEqual(ackEvents1.first?["source"] as? String, "voice")
        XCTAssertGreaterThanOrEqual(ackMs1, 0.0)
        XCTAssertEqual(speechStopAckMs, 120.0, accuracy: 1.0)
        XCTAssertEqual(meaningfulEvents1.first?["kind"] as? String, "prose")
        XCTAssertEqual(meaningfulEvents1.first?["streamed"] as? Bool, true)
        XCTAssertGreaterThanOrEqual(meaningfulMs1, ackMs1)
        XCTAssertEqual(actionEvents1.first?["tool"] as? String, "move")
        XCTAssertGreaterThanOrEqual(actionMs1, meaningfulMs1)

        // Turn 2: Text turn with streaming `ink text1` — meaningful fires on first glyph (NOT on empty colon).
        session.interrupt()
        simulatedNow += 1.0
        session.submitTextPrompt("现在几点")
        let turn2Sent = await waitUntil { await transport.sentTexts.count == 2 }
        XCTAssertTrue(turn2Sent)

        simulatedNow += 0.200
        session.dispatchEventForTesting(.responseCreated)
        simulatedNow += 0.030
        session.dispatchEventForTesting(.assistantTextDelta("ink text1 white 24 400,200:"))
        telemetry.flush()

        let midRecords = try readTelemetryRecords(at: tempFile)
        XCTAssertEqual(
            midRecords.filter { ($0["name"] as? String) == "turn.ttf_meaningful" }.count,
            1,
            "Empty colon header alone must not emit turn.ttf_meaningful before first visible glyph"
        )

        simulatedNow += 0.040
        session.dispatchEventForTesting(.assistantTextDelta("四点半"))
        telemetry.flush()

        let finalRecords = try readTelemetryRecords(at: tempFile)
        let allMeaningful = finalRecords.filter { ($0["name"] as? String) == "turn.ttf_meaningful" }
        XCTAssertEqual(allMeaningful.count, 2)
        let turn2Meaningful = try XCTUnwrap(allMeaningful.last)
        XCTAssertEqual(turn2Meaningful["kind"] as? String, "ink_text1")
        XCTAssertEqual(turn2Meaningful["streamed"] as? Bool, true)
        let turn2GlyphMs = try XCTUnwrap(turn2Meaningful["first_visible_glyph_ms"] as? Double)
        XCTAssertEqual(turn2GlyphMs, 270.0, accuracy: 1.0)
    }

    // MARK: - 5. Live Transcript / Acknowledge HUD Feedback, Zero AppState Fanout & Non-Input Panel Contract

    @MainActor
    func testLiveTranscriptHUDFeedbackImmediateAcknowledgeZeroAppStateFanoutAndClickThroughPanelContract() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let controller = ComposerPanelController(state: state)
        defer { controller.hide() }

        // Contract 1: Companion transcript HUD panel must be permanently click-through & non-activating.
        let feedbackPanel = controller.transcriptFeedbackPanelForTesting
        let expectedSharing: NSWindow.SharingType = EnvConfig.shared.overlayCapturable ? .readOnly : .none
        XCTAssertTrue(feedbackPanel.ignoresMouseEvents)
        XCTAssertTrue(feedbackPanel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(feedbackPanel.styleMask.contains(.borderless))
        XCTAssertFalse(feedbackPanel.canBecomeKey)
        XCTAssertFalse(feedbackPanel.canBecomeMain)
        XCTAssertFalse(feedbackPanel.isOpaque)
        XCTAssertFalse(feedbackPanel.hidesOnDeactivate)
        XCTAssertEqual(feedbackPanel.sharingType, expectedSharing)

        // Contract 5: Updating leaf `transcriptFeedback` must emit ZERO top-level `AppState.objectWillChange` broadcasts.
        var appStateInvalidations = 0
        var leafInvalidations = 0
        let appCancellable = state.objectWillChange.sink { _ in appStateInvalidations += 1 }
        let leafCancellable = state.transcriptFeedback.objectWillChange.sink { _ in leafInvalidations += 1 }
        defer {
            appCancellable.cancel()
            leafCancellable.cancel()
        }

        let frame = try makeSolidFrame()
        let session = DesktopSession(
            state: state,
            realtime: TTFT3MockRealtimeTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(captureFrame: { _ in frame })
        )
        state.isVoiceActive = true
        state.phase = .listening
        appStateInvalidations = 0
        leafInvalidations = 0

        let orbSizeBefore = ComposerPanelController.panelSize(for: state)

        // Partial voice transcript updates leaf model immediately with zero AppState invalidations & zero orb resize.
        session.dispatchEventForTesting(.userTranscript("帮我打开系统设置", isFinal: false))
        XCTAssertEqual(state.transcriptFeedback.phase, .listeningPartial)
        XCTAssertEqual(state.transcriptFeedback.text, "帮我打开系统设置")
        XCTAssertEqual(appStateInvalidations, 0, "Live partial transcripts must never invalidate top-level AppState")
        XCTAssertEqual(leafInvalidations, 1)
        XCTAssertEqual(ComposerPanelController.panelSize(for: state), orbSizeBefore)

        // `.speechStopped` immediately switches orb to `.thinking` (workingOrb) and keeps live snippet visible.
        session.dispatchEventForTesting(.speechStopped)
        XCTAssertEqual(state.phase, .thinking)
        XCTAssertEqual(SkydiveHUDMode.resolve(for: state), .workingOrb)
        XCTAssertEqual(state.statusText, "转写中…")
        XCTAssertEqual(state.transcriptFeedback.phase, .transcribing)
        XCTAssertEqual(state.transcriptFeedback.text, "帮我打开系统设置")
        XCTAssertEqual(ComposerPanelController.panelSize(for: state), orbSizeBefore)

        // Final transcript locks in immediate `<200ms` acknowledgement on HUD.
        session.dispatchEventForTesting(.userTranscript("帮我打开系统设置", isFinal: true))
        XCTAssertEqual(state.transcriptFeedback.phase, .acknowledged)
        XCTAssertEqual(state.transcriptFeedback.text, "帮我打开系统设置")
        XCTAssertEqual(state.transcriptFeedback.source, "voice")

        // First visible assistant glyph clears the acknowledged user snippet cleanly.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("正在打开"))
        XCTAssertEqual(state.transcriptFeedback.phase, .hidden)

        // Fresh speech turn with NO partial transcript must NOT flash stale Turn 1 transcript on `.speechStopped`.
        session.interrupt()
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.speechStopped)
        XCTAssertEqual(state.transcriptFeedback.phase, .transcribing)
        XCTAssertEqual(state.transcriptFeedback.text, "转写中…")

        // Companion feedback panel centers cleanly beneath the orb with fixed non-jittering geometry.
        let visibleFrame = CGRect(x: 0, y: 40, width: 1512, height: 900)
        let composerFrame = CGRect(x: 698, y: 810, width: 116, height: 116)
        let pillFrame = ComposerPanelController.transcriptFeedbackFrame(
            forComposerPanelFrame: composerFrame,
            visibleFrame: visibleFrame
        )
        XCTAssertEqual(pillFrame.midX, composerFrame.midX, accuracy: 0.5)
        let visibleOrbBottomY = composerFrame.minY + ComposerPanelController.Metrics.padBottom
        let visiblePillTopY = pillFrame.maxY - ComposerPanelController.Metrics.transcriptPanelPadY
        XCTAssertEqual(
            visibleOrbBottomY - visiblePillTopY,
            ComposerPanelController.Metrics.transcriptGapBelowHUD,
            accuracy: 0.5
        )
        XCTAssertEqual(pillFrame.size, ComposerPanelController.transcriptFeedbackPanelSize())
    }

    @MainActor
    func testStreamedAndFinalizedInkText1RoundTripsMultiDisplayWithoutResurrectionAfterDismissal() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let display1ID: CGDirectDisplayID = 501
        let display2ID: CGDirectDisplayID = 502
        let frame1 = try makeSolidFrame(
            displayID: display1ID,
            screenRect: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            luminance: 0.15
        )
        let frame2 = try makeSolidFrame(
            displayID: display2ID,
            screenRect: CGRect(x: 2560, y: 0, width: 1920, height: 1080),
            luminance: 0.85
        )
        let activeFrameBox = TTFT3LockedBox(frame1)
        let session = DesktopSession(
            state: state,
            realtime: TTFT3MockRealtimeTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(captureFrame: { _ in activeFrameBox.value })
        )

        // Display 1: stream & finalize an `ink text1` pill, then dismiss via UI callback.
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("ink text1 white 24 320,180:"))
        session.dispatchEventForTesting(.assistantTextDelta("多屏测试\n"))
        let done1 = await waitUntil {
            !session.isCommandRunnerActive
                && state.floatingLabels.count == 1
                && state.floatingLabels[0].isStreaming == false
        }
        XCTAssertTrue(done1)
        let dismissedID = try XCTUnwrap(state.floatingLabels.first?.id)
        _ = state.removeFloatingLabel(id: dismissedID)
        state.onFloatingLabelDismissed?(dismissedID)
        XCTAssertTrue(state.floatingLabels.isEmpty)

        // Switch Display 1 -> Display 2 -> Display 1 and verify zero resurrection.
        activeFrameBox.value = frame2
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        XCTAssertEqual(state.activeCapturedDisplayID, display2ID)

        activeFrameBox.value = frame1
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)
        XCTAssertEqual(state.activeCapturedDisplayID, display1ID)
        XCTAssertTrue(state.floatingLabels.isEmpty, "Dismissed streamed ink text1 must never resurrect across display round-trip")
        XCTAssertTrue(session.inkLayer.texts(forDisplay: display1ID).isEmpty)
    }
}
