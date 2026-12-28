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
        var simulatedNow: TimeInterval = 1000.0
        session.monotonicNowProvider = { simulatedNow }

        // Turn 1: Voice turn with partial transcript -> speechStopped -> final transcript -> streaming prose -> external move action.
        state.isVoiceActive = true
        state.phase = .listening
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

        // Contract 1: Companion minimalist status pill panel must be permanently click-through & non-activating,
        // while the tight Stop/Unmute controls panel accepts clicks ONLY inside its circular buttons.
        let statusPanel = controller.statusPillPanelForTesting
        let controlsPanel = controller.statusControlsPanelForTesting
        let expectedSharing: NSWindow.SharingType = EnvConfig.shared.overlayCapturable ? .readOnly : .none
        XCTAssertTrue(statusPanel.ignoresMouseEvents)
        XCTAssertTrue(statusPanel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(statusPanel.styleMask.contains(.borderless))
        XCTAssertFalse(statusPanel.canBecomeKey)
        XCTAssertFalse(statusPanel.canBecomeMain)
        XCTAssertFalse(statusPanel.isOpaque)
        XCTAssertFalse(statusPanel.hidesOnDeactivate)
        XCTAssertEqual(statusPanel.sharingType, expectedSharing)

        XCTAssertFalse(controlsPanel.ignoresMouseEvents)
        XCTAssertTrue(controlsPanel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(controlsPanel.canBecomeKey)
        XCTAssertFalse(controlsPanel.canBecomeMain)
        XCTAssertEqual(controlsPanel.sharingType, expectedSharing)

        // Contract 5: Updating leaf `transcriptFeedback` & `blossomStatus` must emit ZERO top-level `AppState.objectWillChange`.
        var appStateInvalidations = 0
        var leafInvalidations = 0
        var statusLeafInvalidations = 0
        let appCancellable = state.objectWillChange.sink { _ in appStateInvalidations += 1 }
        let leafCancellable = state.transcriptFeedback.objectWillChange.sink { _ in leafInvalidations += 1 }
        let statusCancellable = state.blossomStatus.objectWillChange.sink { _ in statusLeafInvalidations += 1 }
        defer {
            appCancellable.cancel()
            leafCancellable.cancel()
            statusCancellable.cancel()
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
        controller.show()
        await Task.yield()
        appStateInvalidations = 0
        leafInvalidations = 0
        statusLeafInvalidations = 0

        let orbSizeBefore = ComposerPanelController.panelSize(for: state)

        // Partial voice transcript updates internal leaf model with zero AppState invalidations & zero Blossom resize,
        // while the visible under-blossom status pill stays cleanly on "Listening" (NEVER flashing raw ASR text).
        session.dispatchEventForTesting(.userTranscript("帮我打开系统设置", isFinal: false))
        XCTAssertEqual(state.transcriptFeedback.phase, .listeningPartial)
        XCTAssertEqual(state.transcriptFeedback.text, "帮我打开系统设置")
        XCTAssertEqual(appStateInvalidations, 0, "Live partial transcripts must never invalidate top-level AppState")
        XCTAssertEqual(leafInvalidations, 1)
        XCTAssertEqual(ComposerPanelController.panelSize(for: state), orbSizeBefore)
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.mode, .listening)
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.label, "Listening")
        XCTAssertTrue(controller.currentStatusPillPresentationForTesting.showsStopButton)

        // `.speechStopped` stays visually in `.listening` (calm cyan, avoiding cyan->purple->cyan flicker on
        // coughs/empty ASR), keeps internal transcriptFeedback in `.transcribing`, and switches to `.thinking`/Working
        // ONLY when an actual turn starts on final transcript (`submitPrompt` / `adoptPromotedSpeculativeTurn`).
        session.dispatchEventForTesting(.speechStopped)
        XCTAssertEqual(state.phase, .listening)
        XCTAssertEqual(SkydiveHUDMode.resolve(for: state), .listeningBlossom)
        XCTAssertEqual(state.statusText, "转写中…")
        XCTAssertEqual(state.transcriptFeedback.phase, .transcribing)
        XCTAssertEqual(state.transcriptFeedback.text, "帮我打开系统设置")
        XCTAssertEqual(ComposerPanelController.panelSize(for: state), orbSizeBefore)
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.mode, .listening)
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.label, "Listening")

        // Final transcript starts the actual turn -> Blossom transitions cleanly to `.thinking` (Working)
        // and locks in immediate internal `<200ms` acknowledgement without showing raw ASR on status pill.
        session.dispatchEventForTesting(.userTranscript("帮我打开系统设置", isFinal: true))
        XCTAssertEqual(state.phase, .thinking)
        XCTAssertEqual(SkydiveHUDMode.resolve(for: state), .workingBlossom)
        XCTAssertEqual(state.transcriptFeedback.phase, .acknowledged)
        XCTAssertEqual(state.transcriptFeedback.text, "帮我打开系统设置")
        XCTAssertEqual(state.transcriptFeedback.source, "voice")
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.mode, .working)
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.label, "Working")

        // Real model prose narration streams EXCLUSIVELY to the bottom narration capsule — it MUST NOT
        // duplicate into the top Blossom Status Pill (which stays minimalist on "Working" until a real command runs).
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("正在打开设置"))
        XCTAssertEqual(state.transcriptFeedback.phase, .hidden)
        XCTAssertEqual(state.streamingAnswer, "正在打开设置")
        XCTAssertTrue(state.streamingAnswerIsProse)
        XCTAssertEqual(state.blossomStatus.taskTitle, "", "Prose narration must never duplicate into Blossom status pill")
        XCTAssertEqual(statusLeafInvalidations, 0)
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.mode, .working)
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.label, "Working")

        // Real command execution updates the top Blossom Status Pill with its concise action label,
        // and a subsequent continuation step (`responseCreated` -> `beginResponseTurn()`) clears stale titles.
        session.dispatchEventForTesting(.assistantTextDelta("\nclick left\n"))
        let clickCommandApplied = await waitUntil {
            state.blossomStatus.taskTitle == "Clicking"
        }
        XCTAssertTrue(clickCommandApplied)
        XCTAssertGreaterThanOrEqual(statusLeafInvalidations, 1)
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.mode, .working)
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.label, "Clicking")

        // Even if an explicit prose title were set manually, starting a new response turn clears stale text cleanly.
        state.blossomStatus.setProseTaskTitle("旧步骤的残留文案")
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.label, "旧步骤的残留文案")
        session.dispatchEventForTesting(.responseCreated)
        XCTAssertEqual(state.blossomStatus.taskTitle, "", "beginResponseTurn() must clear stale taskTitle from prior step")
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.label, "Working")

        // Fresh speech turn with NO partial transcript must NOT flash stale Turn 1 transcript on `.speechStopped`
        // and stays visually in calm `.listening` until a real final transcript starts a turn.
        session.interrupt()
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.speechStopped)
        XCTAssertEqual(state.phase, .listening)
        XCTAssertEqual(state.transcriptFeedback.phase, .transcribing)
        XCTAssertEqual(state.transcriptFeedback.text, "转写中…")
        XCTAssertEqual(state.blossomStatus.taskTitle, "")
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.label, "Listening")

        // Companion status pill centers cleanly beneath the Blossom, and interactive controls sit tightly inside its trailing edge.
        let visibleFrame = CGRect(x: 0, y: 40, width: 1512, height: 900)
        let composerFrame = CGRect(x: 698, y: 810, width: 116, height: 116)
        let pillFrame = BlossomStatusPillLayout.pillPanelFrame(
            forComposerPanelFrame: composerFrame,
            visibleFrame: visibleFrame
        )
        XCTAssertEqual(pillFrame.midX, composerFrame.midX, accuracy: 0.5)
        let visibleBlossomBottomY = composerFrame.minY + ComposerPanelController.Metrics.padBottom
        let visiblePillTopY = pillFrame.maxY - BlossomStatusPillLayout.panelPadY
        XCTAssertEqual(
            visibleBlossomBottomY - visiblePillTopY,
            BlossomStatusPillLayout.gapBelowBlossom,
            accuracy: 0.5
        )
        XCTAssertEqual(pillFrame.size, BlossomStatusPillLayout.pillPanelSize())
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

    // MARK: - 6. Review P1 Regression Tests

    @MainActor
    func testStopVoiceToggleMuteDisconnectAndASRErrorClearTranscriptFeedbackAndHideInIdleCapsule() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let controller = ComposerPanelController(state: state)
        defer { controller.hide() }

        let frame = try makeSolidFrame()
        let session = DesktopSession(
            state: state,
            realtime: TTFT3MockRealtimeTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                micPermission: { true },
                audioStart: {}
            )
        )

        // 1. stopVoiceSession clears stale transcriptFeedback and returns to .idleCapsule (feedback panel hidden).
        state.isVoiceActive = true
        state.phase = .listening
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("打开音乐", isFinal: false))
        session.dispatchEventForTesting(.speechStopped)
        XCTAssertEqual(state.transcriptFeedback.phase, .transcribing)
        XCTAssertEqual(state.phase, .listening)

        session.stopVoiceSession(triggerConsolidation: false)
        XCTAssertEqual(state.phase, .idle)
        XCTAssertEqual(SkydiveHUDMode.resolve(for: state), .idleCapsule)
        XCTAssertEqual(state.transcriptFeedback.phase, .hidden)
        XCTAssertEqual(state.transcriptFeedback.text, "")
        XCTAssertFalse(controller.isStatusPillVisibleForTesting)
        XCTAssertFalse(controller.isStatusControlsVisibleForTesting)

        // Even if transcriptFeedback were populated directly while in .idleCapsule, ComposerPanel must NEVER show status pill.
        state.transcriptFeedback.showListeningPartial("不应出现在 idleCapsule")
        controller.show()
        await Task.yield()
        XCTAssertEqual(SkydiveHUDMode.resolve(for: state), .idleCapsule)
        XCTAssertFalse(
            controller.isStatusPillVisibleForTesting,
            "BlossomStatusPillFloatingPanel must NEVER display in .idleCapsule mode"
        )
        XCTAssertFalse(
            controller.isStatusControlsVisibleForTesting,
            "BlossomStatusControlsFloatingPanel must NEVER display in .idleCapsule mode"
        )
        state.transcriptFeedback.clear()
        controller.hide()

        // 2. toggleMute (muting when !hasActiveTurn) clears transcriptFeedback cleanly.
        state.isVoiceActive = true
        state.isMuted = false
        state.phase = .listening
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("查天气", isFinal: false))
        XCTAssertEqual(state.transcriptFeedback.phase, .listeningPartial)

        session.toggleMute()
        XCTAssertTrue(state.isMuted)
        XCTAssertEqual(state.phase, .muted)
        XCTAssertEqual(state.transcriptFeedback.phase, .hidden)
        XCTAssertEqual(state.transcriptFeedback.text, "")

        // 3. .disconnected (when !hasActiveTurn) clears transcriptFeedback cleanly.
        state.isVoiceActive = true
        state.isMuted = false
        state.phase = .listening
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("打开日历", isFinal: false))
        session.dispatchEventForTesting(.speechStopped)
        XCTAssertEqual(state.transcriptFeedback.phase, .transcribing)

        session.dispatchEventForTesting(.disconnected(reason: "network drop"))
        XCTAssertEqual(state.phase, .idle)
        XCTAssertEqual(state.transcriptFeedback.phase, .hidden)
        XCTAssertEqual(state.transcriptFeedback.text, "")

        // 4. ASR error while in .transcribing (!hasActiveTurn) keeps HUD cleanly in .listening and clears transcriptFeedback.
        state.isVoiceActive = true
        state.isMuted = false
        state.phase = .listening
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.speechStopped)
        XCTAssertEqual(state.phase, .listening)
        XCTAssertEqual(state.transcriptFeedback.phase, .transcribing)

        session.dispatchEventForTesting(.error("Transcription error: [timeout] STT timeout"))
        XCTAssertEqual(state.phase, .listening, "ASR error while transcribing must stay cleanly in .listening")
        XCTAssertNil(state.lastError, "Non-fatal per-utterance transcription error must not hide Stop pill via lastError")
        XCTAssertEqual(state.transcriptFeedback.phase, .hidden)
        XCTAssertEqual(state.transcriptFeedback.text, "")
    }

    @MainActor
    func testSameChunkTwoOverlappingInkText1LinesExecuteStrictlyFIFOWithoutLeapfrogOrRestart() async throws {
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

        session.dispatchEventForTesting(.responseCreated)

        // Single SSE chunk contains completed Line 1 + partial overlapping Line 2 at identical (400,200).
        session.dispatchEventForTesting(
            .assistantTextDelta("ink text1 white 24 400,200:第一行\nink text1 white 24 400,200:第二")
        )

        // Synchronously before Line 1 executes, Line 2 MUST NOT leapfrog ahead of queued `.ink` Line 1!
        XCTAssertEqual(session.pendingCommandCount, 1, "Line 1 must be queued ahead of Line 2")
        XCTAssertTrue(
            state.floatingLabels.isEmpty,
            "Overlapping Line 2 must wait behind queued `.ink` Line 1 instead of leapfrogging"
        )

        // Once Line 1 executes and drains the queue, Line 2 automatically starts streaming strictly after Line 1.
        let line2StreamingStarted = await waitUntil {
            !session.isCommandRunnerActive
                && state.floatingLabels.count == 1
                && state.floatingLabels[0].isStreaming == true
                && state.floatingLabels[0].text == "第二"
        }
        XCTAssertTrue(line2StreamingStarted, "Line 2 should stream in strict FIFO order after Line 1 commits")
        let line2ID = try XCTUnwrap(state.floatingLabels.first?.id)

        // Completing Line 2 finalizes in place with exact same ID and zero duplicates.
        session.dispatchEventForTesting(.assistantTextDelta("行完成\n"))
        let line2Finalized = await waitUntil {
            !session.isCommandRunnerActive
                && state.floatingLabels.count == 1
                && state.floatingLabels[0].isStreaming == false
                && state.floatingLabels[0].text == "第二行完成"
        }
        XCTAssertTrue(line2Finalized)
        XCTAssertEqual(state.floatingLabels.first?.id, line2ID)
        XCTAssertEqual(session.inkLayer.texts.count, 1)
    }

    @MainActor
    func testAbortedStreamingPreviewAtSameCoordinatesRestoresPriorFormalLabel() async throws {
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

        // 1. Commit formal label A at (400, 200).
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("ink text1 white 24 400,200:正式标签A\n"))
        let committedA = await waitUntil {
            !session.isCommandRunnerActive
                && state.floatingLabels.count == 1
                && state.floatingLabels[0].isStreaming == false
        }
        XCTAssertTrue(committedA)
        let labelAID = try XCTUnwrap(state.floatingLabels.first?.id)
        let labelAUUID = try XCTUnwrap(session.inkLayer.texts.first?.id)

        // 2. Start an overlapping streaming preview at the exact same (400, 200) -> visually replaces A while streaming.
        session.dispatchEventForTesting(.assistantTextDelta("ink text1 white 24 400,200:临时流式"))
        XCTAssertEqual(state.floatingLabels.count, 1)
        XCTAssertEqual(state.floatingLabels.first?.text, "临时流式")
        XCTAssertEqual(state.floatingLabels.first?.isStreaming, true)
        XCTAssertNotEqual(state.floatingLabels.first?.id, labelAID)

        // 3. Interrupt BEFORE newline -> streaming preview cancels and formal label A MUST be restored intact!
        session.interrupt()
        XCTAssertEqual(state.floatingLabels.count, 1, "Prior formal label A must be restored when streaming preview aborts")
        XCTAssertEqual(state.floatingLabels.first?.id, labelAID)
        XCTAssertEqual(state.floatingLabels.first?.text, "正式标签A")
        XCTAssertEqual(state.floatingLabels.first?.isStreaming, false)
        XCTAssertEqual(session.inkLayer.texts.count, 1)
        XCTAssertEqual(session.inkLayer.texts.first?.id, labelAUUID)

        // 4. Also verify syntax error on empty colon-only streaming preview restores formal label A cleanly.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("ink text1 white 24 400,200:"))
        XCTAssertEqual(state.floatingLabels.count, 1)
        XCTAssertEqual(state.floatingLabels.first?.isStreaming, true)
        session.dispatchEventForTesting(.assistantTextDelta("\n"))
        XCTAssertEqual(state.floatingLabels.count, 1, "Failed empty preview must restore prior formal label A")
        XCTAssertEqual(state.floatingLabels.first?.id, labelAID)
        XCTAssertEqual(state.floatingLabels.first?.text, "正式标签A")
        XCTAssertEqual(state.floatingLabels.first?.isStreaming, false)
    }

    @MainActor
    func testCancellingWaitingForASRUtteranceDiscardsLateArrivingASRFinal() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let frame = try makeSolidFrame()
        let transport = TTFT3MockRealtimeTransport()
        let session = DesktopSession(
            state: state,
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(captureFrame: { _ in frame })
        )
        state.isVoiceActive = true
        state.phase = .listening

        // 1. User speaks and stops -> Blossom stays visually in `.listening` while internal feedback is `.transcribing`.
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("帮我关掉", isFinal: false))
        session.dispatchEventForTesting(.speechStopped)
        XCTAssertEqual(state.phase, .listening)
        XCTAssertEqual(state.transcriptFeedback.phase, .transcribing)

        // 2. User cancels working orb BEFORE ASR final arrives.
        session.interrupt()
        XCTAssertEqual(state.phase, .listening)
        XCTAssertEqual(state.transcriptFeedback.phase, .hidden)

        // 3. Late ASR partial & final arrive for the cancelled utterance -> MUST be discarded (zero turns submitted!).
        session.dispatchEventForTesting(.userTranscript("帮我关掉窗口", isFinal: false))
        XCTAssertEqual(state.transcriptFeedback.phase, .hidden)
        session.dispatchEventForTesting(.userTranscript("帮我关掉窗口", isFinal: true))
        try? await Task.sleep(nanoseconds: 40_000_000)

        let sentAfterCancel = await transport.sentTexts.count
        XCTAssertEqual(sentAfterCancel, 0, "Late ASR final from cancelled utterance must NEVER call submitPrompt()")
        XCTAssertEqual(state.phase, .listening)
        XCTAssertEqual(state.transcriptFeedback.phase, .hidden)

        // 4. Subsequent brand-new voice utterance submits normally.
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.userTranscript("打开计算器", isFinal: true))
        let sentNext = await waitUntil { await transport.sentTexts.count == 1 }
        XCTAssertTrue(sentNext, "New voice utterance after cancelled one must submit normally")
    }

    func testFullwidthSpaceCodeFenceAndUnclosedQuoteInlineCommandNeverLeakIntoNarrationPreview() {
        // 1. Fullwidth space U+3000 before commands, patch headers, JSON, or bullets must NOT leak as CJK prose.
        let fullwidthCases = [
            "\u{3000}*** Begin Patch",
            "\u{3000}{\"command\":\"click\"}",
            "\u{3000}- click",
            "\u{3000}move 100,200",
            "\u{3000}```swift",
        ]
        for line in fullwidthCases {
            XCTAssertEqual(
                DesktopCommandSyntax.classifyPartialLine(line, pictureBounds: pictureBounds),
                .none,
                "Fullwidth-prefixed line '\(line)' must NEVER leak into prose preview"
            )
        }

        // Fullwidth space before valid `ink text1` still parses cleanly matching parseReplyLine.
        if case .inkText1(let preview) = DesktopCommandSyntax.classifyPartialLine(
            "\u{3000}ink text1 white 24 400,200:你好",
            pictureBounds: pictureBounds
        ) {
            XCTAssertEqual(preview.text, "你好")
        } else {
            XCTFail("Expected fullwidth-space-indented ink text1 to parse cleanly")
        }

        // 2. Markdown code fence suppresses streaming prose preview while insideCodeFence is true.
        var parser = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: pictureBounds)
        _ = parser.feed("```swift\n")
        _ = parser.feed("正在打印调试日志")
        XCTAssertEqual(
            parser.currentPartialPreview(),
            .none,
            "Lines inside markdown code fence must not flash as narration preview"
        )
        _ = parser.feed("\n```\n正在恢复正常旁白")
        XCTAssertEqual(
            parser.currentPartialPreview(),
            .prose("正在恢复正常旁白"),
            "Prose after closing code fence should resume streaming normally"
        )

        // 3. Inline Chinese + command with unclosed quote (`"` count odd) must hold back command prefix.
        XCTAssertEqual(
            DesktopCommandSyntax.classifyPartialLine(
                "我先打开。canvas open title \"My. move 100,200",
                pictureBounds: pictureBounds
            ),
            .prose("我先打开。"),
            "Unclosed-quote inline command must never leak 'canvas open title \"My.' into narration preview"
        )
        XCTAssertEqual(
            DesktopCommandSyntax.classifyPartialLine(
                "我先打开。\"move 100,200",
                pictureBounds: pictureBounds
            ),
            .prose("我先打开。"),
            "Unclosed quote after CJK punctuation must be held back from narration preview"
        )
        XCTAssertEqual(
            DesktopCommandSyntax.classifyPartialLine(
                "正在打开 \"App\"。canvas open title \"Note",
                pictureBounds: pictureBounds
            ),
            .prose("正在打开 \"App\"。"),
            "Closed earlier quote stays visible while trailing unclosed-quote command is held back"
        )
    }

    @MainActor
    func testDismissedStreamingInkText1DoesNotResurrectAndFailedExternalActionDoesNotEmitTTFAction() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttft3-failed-action-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let telemetry = TelemetryLogger(
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: tempFile
        )
        let frame = try makeSolidFrame()
        let session = DesktopSession(
            state: state,
            realtime: TTFT3MockRealtimeTransport(),
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                pressKeysAction: { _, _ in false },
                postActionSleep: { _ in }
            )
        )
        _ = await session.captureLatestFrameForTesting(forceFresh: true, includeMultiDisplayStrip: false)

        // 1. User manually closes (`×`) an active streaming `ink text1` pill -> must NOT resurrect on later deltas or `\n`.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("ink text1 white 24 400,200:你好"))
        XCTAssertEqual(state.floatingLabels.count, 1)
        let dismissedID = try XCTUnwrap(state.floatingLabels.first?.id)

        _ = state.removeFloatingLabel(id: dismissedID)
        state.onFloatingLabelDismissed?(dismissedID)
        XCTAssertTrue(state.floatingLabels.isEmpty)

        // Subsequent deltas and newline on the SAME line must NOT resurrect a pill.
        session.dispatchEventForTesting(.assistantTextDelta("，更多内容"))
        XCTAssertTrue(state.floatingLabels.isEmpty, "Subsequent deltas on dismissed streaming line must not resurrect pill")
        session.dispatchEventForTesting(.assistantTextDelta("结束\n"))
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(state.floatingLabels.isEmpty, "Newline finalization of dismissed streaming line must not resurrect pill")
        XCTAssertTrue(session.inkLayer.texts.isEmpty)

        // A brand-new `ink text1` line after `\n` MUST stream and commit normally.
        session.dispatchEventForTesting(.assistantTextDelta("ink text1 white 24 500,300:新一行\n"))
        let nextLineCommitted = await waitUntil {
            !session.isCommandRunnerActive
                && state.floatingLabels.count == 1
                && state.floatingLabels[0].text == "新一行"
                && state.floatingLabels[0].isStreaming == false
        }
        XCTAssertTrue(nextLineCommitted, "New ink text1 line after dismissed line must render normally")

        // 2. Early-cancel streaming pill inside `<265ms` entrance fades cleanly without forcing `.settled` full-text flash.
        let earlyExit = InkTextPillTiming.default.evaluateStreamingCancelExit(
            exitElapsed: 0.0335,
            streamElapsedAtCancel: 0.120,
            characterCount: 10
        )
        XCTAssertEqual(earlyExit.frame.phase, .dotToRing)
        XCTAssertEqual(earlyExit.frame.textOpacity, 0.0, accuracy: 0.001, "Early cancel must not flash unrevealed text")
        XCTAssertEqual(earlyExit.frame.revealedCharCount, 0)
        XCTAssertLessThan(earlyExit.opacity, 1.0)
        XCTAssertGreaterThan(earlyExit.opacity, 0.0)

        // 3. Failed external action (`press enter` returning false) must NOT emit `turn.ttf_action`.
        session.interrupt()
        session.submitTextPrompt("按回车")
        try? await Task.sleep(nanoseconds: 30_000_000)
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("press enter\n"))
        let finishedFail = await waitUntil { !session.isCommandRunnerActive }
        XCTAssertTrue(finishedFail)
        telemetry.flush()

        let records = try readTelemetryRecords(at: tempFile)
        let actionEvents = records.filter { ($0["name"] as? String) == "turn.ttf_action" }
        XCTAssertEqual(actionEvents.count, 0, "Failed external action must NOT emit turn.ttf_action")
    }

    // MARK: - 7. Composer State Machine Hardening (Issue #63)

    @MainActor
    func testStartVoiceSessionProtectsActiveTurnPhaseBothSynchronouslyAndAfterAudioStart() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let frame = try makeSolidFrame()
        let audioStarts = TTFT3LockedBox(0)
        let transport = TTFT3MockRealtimeTransport()
        let session = DesktopSession(
            state: state,
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                micPermission: { true },
                audioStart: { audioStarts.value += 1 },
                postActionSleep: { _ in }
            )
        )

        // Start a text task -> hasActiveTurn == true, phase == .thinking -> .responding.
        session.submitTextPrompt("打开设置")
        let sent = await waitUntil { await transport.sentTexts.count == 1 }
        XCTAssertTrue(sent)
        session.dispatchEventForTesting(.responseCreated)
        XCTAssertEqual(state.phase, .responding)
        let activeStatusBeforeVoice = state.statusText

        // Toggle voice ON while the text turn is actively running: must NOT clobber `.responding` to `.listening`
        // either synchronously or after async `audio.start()` completes.
        session.startVoiceSession()
        XCTAssertTrue(state.isVoiceActive)
        XCTAssertEqual(state.phase, .responding, "startVoiceSession must not synchronously overwrite active turn phase")
        XCTAssertEqual(state.statusText, activeStatusBeforeVoice)

        let started = await waitUntil { audioStarts.value == 1 }
        XCTAssertTrue(started)
        await Task.yield()
        XCTAssertTrue(state.isVoiceActive)
        XCTAssertEqual(state.phase, .responding, "startVoiceSession must not overwrite active turn phase after audio.start()")
        XCTAssertEqual(state.statusText, activeStatusBeforeVoice)

        // Even if mic permission fails while a text turn is active, do NOT overwrite active turn phase to `.idle`.
        session.stopVoiceSession(triggerConsolidation: false)
        let (state2, cleanup2) = try makeIsolatedState()
        defer { cleanup2() }
        let transport2 = TTFT3MockRealtimeTransport()
        let failingVoiceSession = DesktopSession(
            state: state2,
            realtime: transport2,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                micPermission: { false },
                postActionSleep: { _ in }
            )
        )
        failingVoiceSession.submitTextPrompt("继续工作")
        let sent2 = await waitUntil { await transport2.sentTexts.count == 1 }
        XCTAssertTrue(sent2)
        failingVoiceSession.dispatchEventForTesting(.responseCreated)
        XCTAssertEqual(state2.phase, .responding)

        failingVoiceSession.startVoiceSession()
        let micRejected = await waitUntil { !state2.isVoiceActive && state2.lastError != nil }
        XCTAssertTrue(micRejected)
        XCTAssertEqual(state2.phase, .responding, "Failed mic permission during active turn must not clobber active phase to .idle")
    }

    @MainActor
    func testOrphanedSpeechStoppedWatchdogRecoversFromStallAndCancelsCleanlyOnLifecycleEvents() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let frame = try makeSolidFrame()
        let transport = TTFT3MockRealtimeTransport()
        let session = DesktopSession(
            state: state,
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                micPermission: { true },
                audioStart: {},
                postActionSleep: { _ in }
            )
        )
        session.speechStoppedFinalTimeoutSeconds = 0.06

        // 1. Orphaned `.speechStopped` keeps Blossom visually in `.listening` (no cyan->purple flicker)
        //    and watchdog clears awaiting state, onset snapshot, and transcriptFeedback cleanly after timeout.
        state.isVoiceActive = true
        state.isMuted = false
        state.phase = .listening
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.userTranscript("模糊噪声", isFinal: false))
        session.dispatchEventForTesting(.speechStopped)
        XCTAssertEqual(state.phase, .listening, "speechStopped must stay visually in .listening to prevent cyan->purple flicker")
        XCTAssertEqual(state.transcriptFeedback.phase, .transcribing)
        XCTAssertTrue(session.isSpeechStoppedWatchdogArmedForTesting)

        let recovered = await waitUntil(timeoutSeconds: 1.0) {
            state.phase == .listening
                && state.transcriptFeedback.phase == .hidden
                && !session.isSpeechStoppedWatchdogArmedForTesting
        }
        XCTAssertTrue(recovered, "Watchdog must clear orphaned speechStopped state cleanly")
        XCTAssertNil(session.speechOnsetSnapshot, "Watchdog must clear stale speechOnsetSnapshot")
        XCTAssertEqual(state.statusText, "正在聆听…")
        XCTAssertEqual(
            session.pendingCancelledFinalCountForTesting,
            1,
            "Anonymous watchdog timeout must increment pendingAnonymousCancelledFinalCount"
        )

        // Late anonymous final arriving after the 5s timeout must be discarded (never executes a stale turn).
        session.dispatchEventForTesting(.userTranscript("超时后的脏终稿", isFinal: true))
        try await Task.sleep(nanoseconds: 40_000_000)
        let sentAfterStaleFinal = await transport.sentTexts.count
        XCTAssertEqual(sentAfterStaleFinal, 0, "Stale anonymous final after watchdog timeout must be discarded")
        XCTAssertEqual(session.pendingCancelledFinalCountForTesting, 0)

        // Subsequent real utterance submits normally.
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.speechStopped)
        session.dispatchEventForTesting(.userTranscript("帮我截屏", isFinal: true))
        XCTAssertFalse(session.isSpeechStoppedWatchdogArmedForTesting, "Final transcript must cancel watchdog")
        let submittedAfterRecovery = await waitUntil { await transport.sentTexts.count == 1 }
        XCTAssertTrue(submittedAfterRecovery, "Next final utterance after watchdog recovery must submit normally")

        // Verify waiting past the watchdog timeout never disturbs the active turn started by that final transcript.
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(NativeHUDInteraction.isBusyPhase(state.phase))

        // 2. Verify every required lifecycle event cancels an armed watchdog cleanly.
        let cancellationTriggers: [(name: String, action: () async -> Void)] = [
            ("speechStarted", { session.dispatchEventForTesting(.speechStarted) }),
            ("userTranscriptFinalEmpty", { session.dispatchEventForTesting(.userTranscript("", isFinal: true)) }),
            ("submitPrompt", { session.submitTextPrompt("测试取消") }),
            ("interrupt", { session.interrupt() }),
            ("stopVoiceSession", { session.stopVoiceSession(triggerConsolidation: false) }),
            ("stopAll", { session.stopAll(triggerConsolidation: false) }),
            ("disconnected", { session.dispatchEventForTesting(.disconnected(reason: "drop")) }),
            ("failActiveTurn", { session.dispatchEventForTesting(.error("err")) }),
            ("resetForNextEvalCase", { await session.resetForNextEvalCase() }),
        ]

        for trigger in cancellationTriggers {
            session.interrupt()
            state.isVoiceActive = true
            state.isMuted = false
            state.phase = .listening
            session.dispatchEventForTesting(.speechStarted)
            session.dispatchEventForTesting(.speechStopped)
            XCTAssertTrue(session.isSpeechStoppedWatchdogArmedForTesting, "Watchdog should arm before \(trigger.name)")
            await trigger.action()
            XCTAssertFalse(
                session.isSpeechStoppedWatchdogArmedForTesting,
                "\(trigger.name) must cancel armed speechStopped watchdog cleanly"
            )
        }
    }

    @MainActor
    func testStaleLastErrorClearsOnSpeechStartedStopVoiceSessionAndStopAllRestoringStatusPill() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let controller = ComposerPanelController(state: state)
        defer { controller.hide() }

        let frame = try makeSolidFrame()
        let session = DesktopSession(
            state: state,
            realtime: TTFT3MockRealtimeTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                micPermission: { true },
                audioStart: {},
                postActionSleep: { _ in }
            )
        )

        // 1. Even with stale `lastError`, Status/Stop pill remains visible (anchored below errorMicroPill);
        //    `.speechStarted` clears stale `lastError` cleanly.
        state.isVoiceActive = true
        state.isMuted = false
        state.phase = .listening
        controller.show()
        state.lastError = "上次请求超时"
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.mode, .listening)
        XCTAssertTrue(controller.currentStatusPillPresentationForTesting.showsStopButton)
        XCTAssertTrue(controller.isStatusPillVisibleForTesting)
        XCTAssertTrue(controller.isStatusControlsVisibleForTesting)

        session.dispatchEventForTesting(.speechStarted)
        XCTAssertNil(state.lastError, "speechStarted must clear stale lastError")
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.mode, .listening)
        XCTAssertTrue(controller.isStatusPillVisibleForTesting)
        XCTAssertTrue(controller.isStatusControlsVisibleForTesting)

        // 2. `stopVoiceSession` clears stale `lastError`.
        state.lastError = "语音异常"
        session.stopVoiceSession(triggerConsolidation: false)
        XCTAssertNil(state.lastError, "stopVoiceSession must clear stale lastError")

        // 3. `stopAll` clears stale `lastError`.
        state.isVoiceActive = true
        state.phase = .working
        state.lastError = "任务异常"
        session.stopAll(triggerConsolidation: false)
        XCTAssertNil(state.lastError, "stopAll must clear stale lastError")

        // 4. `interrupt` clears stale `lastError` so Stop button stays accessible after interrupting.
        state.isVoiceActive = true
        state.phase = .working
        state.lastError = "旧错误残留"
        session.interrupt()
        XCTAssertNil(state.lastError, "interrupt must clear stale lastError")
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.mode, .listening)
        XCTAssertTrue(controller.isStatusPillVisibleForTesting)
    }

    @MainActor
    func testSpeechStartedRespectsMutedStrayResponseCreatedGuardsIdleAndBackgroundASRErrorPreservesActiveTurn() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let frame = try makeSolidFrame()
        let transport = TTFT3MockRealtimeTransport()
        let movedBox = TTFT3LockedBox(0)
        let session = DesktopSession(
            state: state,
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                moveAction: { _ in movedBox.value += 1 },
                postActionSleep: { _ in }
            )
        )

        // 1. Late `.speechStarted`, `.speechStopped`, and `.stablePartialTranscript` while muted or voice-off
        //    must NEVER flip phase, arm the watchdog, or alter HUD feedback.
        state.isVoiceActive = true
        state.isMuted = true
        state.phase = .muted
        state.statusText = "已静音"
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.stablePartialTranscript("打开日历"))
        session.dispatchEventForTesting(.speechStopped)
        XCTAssertEqual(state.phase, .muted, "speech events while muted must preserve .muted phase")
        XCTAssertEqual(state.statusText, "已静音")
        XCTAssertFalse(session.isSpeechStoppedWatchdogArmedForTesting, "speechStopped while muted must never arm watchdog")

        state.isVoiceActive = false
        state.isMuted = false
        state.phase = .idle
        state.statusText = "就绪"
        session.dispatchEventForTesting(.speechStarted)
        session.dispatchEventForTesting(.stablePartialTranscript("打开日历"))
        session.dispatchEventForTesting(.speechStopped)
        XCTAssertEqual(state.phase, .idle, "speech events while voice inactive must preserve .idle phase")
        XCTAssertEqual(state.statusText, "就绪")
        XCTAssertFalse(session.isSpeechStoppedWatchdogArmedForTesting, "speechStopped while voice inactive must never arm watchdog")

        // 2. Stray `.responseCreated` while idle (`!hasActiveTurn`) must NEVER strand Idle in `.responding`.
        session.dispatchEventForTesting(.responseCreated)
        XCTAssertEqual(state.phase, .idle, "Stray responseCreated when !hasActiveTurn must not strand Idle in .responding")

        // 3. Background ASR errors arriving during an active working turn:
        //    - Non-fatal `Transcription error:` leaves voice & active turn running with nil lastError.
        //    - Fatal `Transcription connect error:` stops broken voice capture (preventing reconnect storms)
        //      and surfaces `lastError` WITHOUT tearing down the active turn or aborting pending commands!
        state.isVoiceActive = true
        session.submitTextPrompt("移动鼠标")
        let sent = await waitUntil { await transport.sentTexts.count == 1 }
        XCTAssertTrue(sent)
        session.dispatchEventForTesting(.responseCreated)
        XCTAssertEqual(state.phase, .responding)

        session.dispatchEventForTesting(.error("Transcription error: [item_empty] buffer too short"))
        XCTAssertTrue(state.isVoiceActive, "Non-fatal per-utterance ASR error should keep voice active")
        XCTAssertEqual(state.phase, .responding, "Background ASR error must never kill an active LLM turn")
        XCTAssertNil(state.lastError, "Non-fatal per-utterance ASR error during active turn must not surface lastError")

        session.dispatchEventForTesting(.error("Transcription connect error: transient socket drop"))
        XCTAssertFalse(state.isVoiceActive, "Transcription connect error must stop broken voice capture to prevent reconnect storm")
        XCTAssertEqual(state.phase, .responding, "Transcription connect error must not abort an active LLM turn")
        XCTAssertEqual(state.lastError, "Transcription connect error: transient socket drop")

        // Active turn's command queue still executes cleanly afterward.
        session.dispatchEventForTesting(.assistantTextDelta("move 400,200\n"))
        let executedMove = await waitUntil { movedBox.value == 1 && !session.isCommandRunnerActive }
        XCTAssertTrue(executedMove, "Active command queue must keep executing unaffected by background ASR errors")
    }

    // MARK: - 8. Unescape `\n` in `ink text1` / `label` Payloads & Multiline Sizing (Issue #124)

    @MainActor
    func testInkText1AndLabelUnescapeNewlinesPreserveEscapesAndStreamMultilineMonotonically() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        // 1. Direct helper & parser contract: `\n` -> newline, `\\n` -> literal `\n`, `\\\n` -> `\` + newline,
        //    and unrelated backslashes (`C:\foo\bar`, `\U`, `\t`, trailing `\`) stay intact.
        let inkCmd = try DesktopCommandSyntax.parseCommandLine(
            #"ink text1 white 12 585,485:第一行。\n第二行。"#,
            pictureBounds: pictureBounds
        )
        XCTAssertEqual(inkCmd.kind, .ink)
        XCTAssertEqual(inkCmd.ink?.tool, .text1)
        XCTAssertEqual(inkCmd.ink?.text, "第一行。\n第二行。")

        let directInkCmd = try DesktopCommandSyntax.parseCommandLine(
            #"text1 white 12 585,485:Alpha\nBeta"#,
            pictureBounds: pictureBounds
        )
        XCTAssertEqual(directInkCmd.ink?.text, "Alpha\nBeta")

        let labelCmd = try DesktopCommandSyntax.parseCommandLine(
            #"label 315,220 black : Line 1\nLine 2"#,
            pictureBounds: pictureBounds
        )
        XCTAssertEqual(labelCmd.kind, .label)
        XCTAssertEqual(labelCmd.text, "Line 1\nLine 2")

        let escapedCmd = try DesktopCommandSyntax.parseCommandLine(
            #"ink text1 white 12 100,100:Literal \\n and \\\n and C:\foo\bar and C:\Users\tab\t1\"#,
            pictureBounds: pictureBounds
        )
        XCTAssertEqual(escapedCmd.ink?.text, "Literal \\n and \\\n and C:\\foo\\bar and C:\\Users\\tab\\t1\\")

        let pathLabelCmd = try DesktopCommandSyntax.parseCommandLine(
            #"label 315,220 black : Path C:\foo\bar keeps \\n"#,
            pictureBounds: pictureBounds
        )
        XCTAssertEqual(pathLabelCmd.text, #"Path C:\foo\bar keeps \n"#)

        XCTAssertThrowsError(
            try DesktopCommandSyntax.parseCommandLine(#"label 315,220 black : \n"#, pictureBounds: pictureBounds),
            "Pure newline-only label payload must be rejected as empty"
        )

        // 2. Streaming preview holds back an incomplete trailing `\` across SSE chunk boundaries
        //    so `ink text1` never flashes a stray backslash and remains prefix-monotonic until `\n`.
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
        session.dispatchEventForTesting(.assistantTextDelta(#"ink text1 white 12 585,485:第一行。\"#))
        XCTAssertEqual(state.floatingLabels.count, 1)
        let streamingID = try XCTUnwrap(state.floatingLabels.first?.id)
        XCTAssertEqual(state.floatingLabels.first?.text, "第一行。", "Dangling trailing backslash must be held back during streaming")
        XCTAssertEqual(state.floatingLabels.first?.isStreaming, true)

        session.dispatchEventForTesting(.assistantTextDelta("n第二行。"))
        XCTAssertEqual(state.floatingLabels.count, 1)
        XCTAssertEqual(state.floatingLabels.first?.id, streamingID)
        XCTAssertEqual(state.floatingLabels.first?.text, "第一行。\n第二行。", "Streaming preview must unescape \\n in place")
        XCTAssertEqual(state.floatingLabels.first?.isStreaming, true)

        session.dispatchEventForTesting(.assistantTextDelta("\n"))
        let finalized = await waitUntil {
            !session.isCommandRunnerActive
                && state.floatingLabels.count == 1
                && state.floatingLabels[0].isStreaming == false
                && state.floatingLabels[0].text == "第一行。\n第二行。"
        }
        XCTAssertTrue(finalized)
        XCTAssertEqual(state.floatingLabels.first?.id, streamingID)

        // 3. Multiline layout & bounding-box height estimation (FloatingLabelBadgeView, InkCloseHitTester,
        //    InkText.estimatedPictureBounds, InkTextPrefixMetrics, and DesktopDrawingOverlay `.label`).
        let singleInkLabel = FloatingLabel(
            id: "ink_single",
            text: "第一行。",
            x: 0.45,
            y: 0.40,
            color: "white",
            fontSize: 24,
            backing: .dark,
            backgroundColor: "black",
            anchorTopLeft: true
        )
        let multiInkLabel = FloatingLabel(
            id: "ink_multi",
            text: "第一行。\n第二行。",
            x: 0.45,
            y: 0.40,
            color: "white",
            fontSize: 24,
            backing: .dark,
            backgroundColor: "black",
            anchorTopLeft: true
        )
        let displayBounds = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let singleBadge = FloatingLabelBadgeView.estimatedBadgeSize(for: singleInkLabel, maxTextWidth: 600)
        let multiBadge = FloatingLabelBadgeView.estimatedBadgeSize(for: multiInkLabel, maxTextWidth: 600)
        XCTAssertGreaterThan(multiBadge.height, singleBadge.height * 1.5, "Two-line badge must account for both lines")

        let singleHitBounds = InkCloseHitTester.estimatedLabelBounds(for: singleInkLabel, displayBounds: displayBounds)
        let multiHitBounds = InkCloseHitTester.estimatedLabelBounds(for: multiInkLabel, displayBounds: displayBounds)
        XCTAssertGreaterThan(multiHitBounds.height, singleHitBounds.height * 1.5)

        let singlePicBounds = InkText(anchor: CGPoint(x: 585, y: 485), text: "第一行。", fontSize: 12)
            .estimatedPictureBounds(in: CGSize(width: 1280, height: 720))
        let multiPicBounds = InkText(anchor: CGPoint(x: 585, y: 485), text: "第一行。\n第二行。", fontSize: 12)
            .estimatedPictureBounds(in: CGSize(width: 1280, height: 720))
        XCTAssertGreaterThan(multiPicBounds.height, singlePicBounds.height * 1.5)

        let singlePrefix = InkTextPrefixMetrics.measure(
            text: "第一行。", fontSize: 24, fontName: nil, weight: .regular, maxTextWidth: 600
        )
        let multiPrefix = InkTextPrefixMetrics.measure(
            text: "第一行。\n第二行。", fontSize: 24, fontName: nil, weight: .regular, maxTextWidth: 600
        )
        XCTAssertGreaterThan(multiPrefix.fullTextSize.height, singlePrefix.fullTextSize.height * 1.5)

        let overlay = DesktopDrawingOverlay(pictureSize: CGSize(width: 1280, height: 720))
        _ = try overlay.apply(command: try DesktopCommandSyntax.parseCommandLine(#"label 315,220 black id l1 : Line 1"#, pictureBounds: pictureBounds))
        _ = try overlay.apply(command: try DesktopCommandSyntax.parseCommandLine(#"label 315,320 black id l2 : Line 1\nLine 2"#, pictureBounds: pictureBounds))
        let d1 = try XCTUnwrap(overlay.allDrawings().first(where: { $0.id == "l1" }))
        let d2 = try XCTUnwrap(overlay.allDrawings().first(where: { $0.id == "l2" }))
        XCTAssertGreaterThan(d2.boundingRect.height, d1.boundingRect.height * 1.8, "Multiline DesktopDrawing label rect must scale height by line count")
    }
}
