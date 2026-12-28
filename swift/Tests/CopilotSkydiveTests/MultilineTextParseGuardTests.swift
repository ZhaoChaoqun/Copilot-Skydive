import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

/// Focused unit & end-to-end regression tests for Issue #119:
/// - Explicit `text <<END_TEXT` ... `END_TEXT` multiline block syntax
/// - Single-line `text LITERAL` literal-backslash preservation and JSON `{"command":"text",...}` support
/// - Error-locking (`rejectRemainingResponse`) & minimal 1-line lookahead after single-line `text`
///   so leaked Markdown bodies never route into `NarrationCapsule` / `assistant.reply` and trailing
///   mutating/commit commands (`press cmd+s`, `click`, `hotkey`, `patch`, `stop`) never execute.
final class MultilineTextParseGuardTests: XCTestCase {

    private let defaultBounds = DesktopCommandSyntax.PictureBounds(width: 1280, height: 720)

    private func readTelemetryEvents(at url: URL) throws -> [[String: Any]] {
        let raw = try String(contentsOf: url, encoding: .utf8)
        return raw
            .split(separator: "\n")
            .compactMap { line in
                guard let data = line.data(using: .utf8) else { return nil }
                return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            }
    }

    private func feedInChunks(
        _ wire: String,
        chunkSize: Int,
        bounds: DesktopCommandSyntax.PictureBounds? = nil,
        onAfterChunk: ((DesktopCommandSyntax.ReplyStreamParser) -> Void)? = nil
    ) -> (items: [DesktopCommandSyntax.StreamItem], parser: DesktopCommandSyntax.ReplyStreamParser) {
        var parser = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: bounds ?? defaultBounds)
        var items: [DesktopCommandSyntax.StreamItem] = []
        let chars = Array(wire)
        var index = 0
        while index < chars.count {
            let end = min(chars.count, index + max(1, chunkSize))
            let chunk = String(chars[index..<end])
            items.append(contentsOf: parser.feed(chunk))
            onAfterChunk?(parser)
            index = end
        }
        items.append(contentsOf: parser.finish())
        return (items, parser)
    }

    // MARK: - 1. T9 Reproduction (`text # Title` + 476-char Markdown body + `press cmd+s`)

    @MainActor
    func testT9MultilineMarkdownSpillAfterSingleLineTextBlocksProseLeakAndTrailingCmdS() async throws {
        // Construct an exact ~476-char Markdown body after `text # Quarterly Architecture Plan`.
        let markdownBody = """
        ## Summary
        This document captures the milestones, verification checklist, and deployment gates for the upcoming quarter.

        ## Action Items
        - Finalize capture pipeline frame liveness telemetry
        - Verify multi-display overlay synchronization across Retina displays
        - Confirm zero regression on rapid keyboard pacing and user interrupt recovery

        ## Notes
        Every stage must complete deterministic unit verification, telemetry inspection, and review sign-off before shipping to beta testers on macOS.
        """
        XCTAssertGreaterThanOrEqual(markdownBody.count, 476)
        let wire = "text # Quarterly Architecture Plan\n\n\(markdownBody)\npress cmd+s\nstop\n"

        // 1a. Parser-level verification across small SSE chunks: zero prose preview, zero commands, 1 crisp error.
        let (items, parser) = feedInChunks(wire, chunkSize: 11) { liveParser in
            XCTAssertEqual(
                liveParser.currentPartialPreview(),
                .none,
                "Leaked Markdown body after single-line `text` must never flash as partial narration preview"
            )
        }
        XCTAssertTrue(parser.rejectRemainingResponse)
        XCTAssertEqual(items.count, 1, "Expected exactly one spill error and zero leaked prose/commands, got \(items)")
        if case .error(let line, let err) = items.first {
            XCTAssertEqual(line, "text # Quarterly Architecture Plan")
            let hint = SkydiveSystemPrompt.errorUsageHint(for: err)
            XCTAssertTrue(hint.contains("text <<END_TEXT"), hint)
            XCTAssertTrue(hint.contains(#"{"command":"text""#), hint)
        } else {
            XCTFail("Expected .error for T9 multiline spill, got \(items)")
        }

        // 1b. End-to-end DesktopSession verification: zero `assistant.reply`, zero NarrationCapsule, zero `text`/`cmd+s`, fresh-screenshot recovery turn!
        let eventsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-issue119-t9-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: eventsURL) }
        let telemetry = TelemetryLogger(
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )
        let transport = SharedMockRealtimeTransport()
        let typedTexts = SharedLockedBox<[String]>([])
        let pressedKeys = SharedLockedBox<[String]>([])
        let freshFrameCount = SharedLockedBox(0)
        let frame = makeSharedSyntheticFrame()

        let state = AppState()
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { fresh in
                    if fresh { freshFrameCount.mutate { $0 += 1 } }
                    return frame
                },
                frontmostAppProvider: { AppIdentity(name: "TextEdit", bundleID: "com.apple.TextEdit", pid: 201) },
                textAction: { text in
                    typedTexts.mutate { $0.append(text) }
                    return (true, nil)
                },
                pressKeysAction: { key, _ in
                    pressedKeys.mutate { $0.append(key) }
                    return true
                },
                postActionSleep: { _ in }
            ),
            executorSettings: DesktopInput.Settings(postEvents: false)
        )
        defer { session.interrupt(playCue: false) }

        session.submitTextPrompt("Write the quarterly plan and save")
        let initialSent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(initialSent)

        session.dispatchEventForTesting(.responseCreated)
        // Stream in realistic SSE deltas so `updatePartialLineStreamingPreview()` runs mid-line.
        let chars = Array(wire)
        var offset = 0
        while offset < chars.count {
            let end = min(chars.count, offset + 19)
            session.dispatchEventForTesting(.assistantTextDelta(String(chars[offset..<end])))
            XCTAssertTrue(
                state.streamingAnswer.isEmpty,
                "NarrationCapsule must never display leaked Markdown body during streaming: '\(state.streamingAnswer)'"
            )
            offset = end
        }
        session.dispatchEventForTesting(.responseDone)

        let recovered = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(recovered, "T9 multiline spill must trigger a continuation recovery turn")
        XCTAssertTrue(typedTexts.value.isEmpty, "Partial heading must NOT be typed when followed by leaked Markdown body")
        XCTAssertTrue(pressedKeys.value.isEmpty, "Trailing `press cmd+s` must NOT execute after T9 spill")
        XCTAssertTrue(state.streamingAnswer.isEmpty, "NarrationCapsule must remain empty")
        XCTAssertGreaterThanOrEqual(freshFrameCount.value, 1, "Recovery turn must capture a fresh screenshot")

        let sentTexts = await transport.userTexts
        let continuation = try XCTUnwrap(sentTexts.last)
        XCTAssertTrue(continuation.hasJPEG)
        XCTAssertTrue(continuation.text.contains("Command errors:"), continuation.text)
        XCTAssertTrue(continuation.text.contains("text <<END_TEXT"), continuation.text)

        telemetry.flush()
        let events = try readTelemetryEvents(at: eventsURL)
        let assistantReplies = events.filter { ($0["name"] as? String) == "assistant.reply" }
        let parseErrors = events.filter { ($0["name"] as? String) == "wire.parse_error" }
        XCTAssertTrue(assistantReplies.isEmpty, "Zero leaked prose may be written to assistant.reply")
        XCTAssertEqual(parseErrors.count, 1, "Expected exactly one crisp wire.parse_error")
    }

    // MARK: - 2. T112 Reproduction (Bare `text` + 1056-char Markdown body + `press cmd+s`)

    @MainActor
    func testT112BareTextFollowedBy1056CharMarkdownBodyAndCmdSBlocksLeakAndSave() async throws {
        let paragraph = "This section documents deterministic validation steps for multi-line document authoring, verifying that formatting, indentation, and section boundaries remain intact without silently dropping paragraphs into assistant prose. "
        let longBody = "# Release Checklist\n\n" + String(repeating: paragraph, count: 5)
        XCTAssertGreaterThanOrEqual(longBody.count, 1056)

        let wire = """
        text
        \(longBody)
        *** Begin Patch
        *** Add File: notes.md
        +should not run
        *** End Patch
        press cmd+s
        click
        hotkey spotlight
        stop
        """

        // 2a. Parser-level verification.
        let (items, parser) = feedInChunks(wire, chunkSize: 17) { liveParser in
            XCTAssertEqual(liveParser.currentPartialPreview(), .none)
        }
        XCTAssertTrue(parser.rejectRemainingResponse)
        XCTAssertEqual(items.count, 1, "Only bare `text` error should emit; all trailing body/patch/commands must be dropped")
        if case .error(let line, let err) = items.first {
            XCTAssertEqual(line, "text")
            let hint = SkydiveSystemPrompt.errorUsageHint(for: err)
            XCTAssertTrue(hint.contains("Use text LITERAL."), hint)
            XCTAssertTrue(hint.contains("text <<END_TEXT"), hint)
        } else {
            XCTFail("Expected .error for bare `text`, got \(items)")
        }

        // 2b. End-to-end DesktopSession verification.
        let eventsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-issue119-t112-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: eventsURL) }
        let telemetry = TelemetryLogger(
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )
        let transport = SharedMockRealtimeTransport()
        let typedTexts = SharedLockedBox<[String]>([])
        let pressedKeys = SharedLockedBox<[String]>([])
        let clicks = SharedLockedBox<Int>(0)
        let frame = makeSharedSyntheticFrame()

        let state = AppState()
        let session = DesktopSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: telemetry,
            environment: DesktopEnvironment(
                captureFrame: { _ in frame },
                frontmostAppProvider: { AppIdentity(name: "TextEdit", bundleID: "com.apple.TextEdit", pid: 202) },
                clickAction: { _, _, _, _ in clicks.mutate { $0 += 1 } },
                textAction: { text in
                    typedTexts.mutate { $0.append(text) }
                    return (true, nil)
                },
                pressKeysAction: { key, _ in
                    pressedKeys.mutate { $0.append(key) }
                    return true
                },
                postActionSleep: { _ in }
            ),
            executorSettings: DesktopInput.Settings(postEvents: false)
        )
        defer { session.interrupt(playCue: false) }

        session.submitTextPrompt("Write the release checklist and save")
        let initialSent = await waitUntil { await transport.userTexts.count == 1 }
        XCTAssertTrue(initialSent)

        session.dispatchEventForTesting(.responseCreated)
        for chunk in wire.split(separator: "\n", omittingEmptySubsequences: false) {
            session.dispatchEventForTesting(.assistantTextDelta(String(chunk) + "\n"))
            XCTAssertTrue(state.streamingAnswer.isEmpty, "Zero leaked prose in NarrationCapsule")
        }
        session.dispatchEventForTesting(.responseDone)

        let recovered = await waitUntil { await transport.userTexts.count == 2 }
        XCTAssertTrue(recovered, "T112 bare `text` error must trigger recovery continuation (trailing `stop` must be blocked)")
        XCTAssertTrue(typedTexts.value.isEmpty)
        XCTAssertTrue(pressedKeys.value.isEmpty, "Trailing `press cmd+s` must NOT execute after bare `text`")
        XCTAssertEqual(clicks.value, 0, "Trailing `click` must NOT execute after bare `text`")

        let sentTexts = await transport.userTexts
        let continuation = try XCTUnwrap(sentTexts.last)
        XCTAssertTrue(continuation.text.contains("Command errors:"), continuation.text)
        XCTAssertTrue(continuation.text.contains("Use text LITERAL."), continuation.text)

        telemetry.flush()
        let events = try readTelemetryEvents(at: eventsURL)
        XCTAssertTrue(events.filter { ($0["name"] as? String) == "assistant.reply" }.isEmpty)
        XCTAssertEqual(events.filter { ($0["name"] as? String) == "wire.parse_error" }.count, 1)
        XCTAssertTrue(events.filter { ($0["name"] as? String) == "vfs_patch_applied" }.isEmpty)
    }

    // MARK: - 3. Tricky Markdown Spill Patterns Immediately After Single-Line `text`

    func testSingleLineTextFollowedByBulletCommandsCodeFenceOrRetiredVerbSentenceRejectsAndLocks() {
        let spillCases: [(name: String, wire: String)] = [
            ("markdown bullet resembling command", "text # Guide\n- press enter\npress cmd+s\n"),
            ("numbered item resembling command", "text # Steps\n1. click\npress cmd+s\n"),
            ("fenced code block spill", "text # Example\n```swift\nlet x = 1\n```\npress cmd+s\n"),
            ("lowercase retired-verb sentence", "text # Setup\ntype your password carefully\npress cmd+s\n"),
            ("inline prose+command sentence", "text # Summary\nFinished writing notes. stop\npress cmd+s\n"),
            ("non-command JSON line", "text # Schema\n{\"type\":\"object\"}\npress cmd+s\n"),
            ("wrong heredoc delimiter", "text <<EOF\n# Title\nBody\nEOF\npress cmd+s\n"),
        ]

        for entry in spillCases {
            let (items, parser) = feedInChunks(entry.wire, chunkSize: 7) { liveParser in
                XCTAssertEqual(liveParser.currentPartialPreview(), .none, "Case '\(entry.name)' leaked preview")
            }
            XCTAssertTrue(parser.rejectRemainingResponse, "Case '\(entry.name)' must lock remaining response")
            XCTAssertEqual(items.count, 1, "Case '\(entry.name)' must emit only 1 error, got \(items)")
            if case .error = items.first {
                // Expected
            } else {
                XCTFail("Case '\(entry.name)' expected .error, got \(items)")
            }
        }
    }

    // MARK: - 4. Explicit `text <<END_TEXT` ... `END_TEXT` Multiline Block

    func testExplicitMultilineTextBlockPreservesVerbatimContentAcrossChunkedSSESplits() throws {
        let expectedBody = [
            "# Architecture Notes",
            "",
            "    indented level 1",
            "        indented level 2",
            "- press enter",
            "click 10,20",
            "```swift",
            "let path = \"C:\\new\\file\"",
            "```",
            "{\"command\":\"stop\"}",
            "*** Begin Patch",
            "END_TEXT is not a standalone terminator when extra words follow",
            "中文说明：保持原样不泄漏到旁白",
        ].joined(separator: "\n")

        let wire = "text <<END_TEXT\r\n"
            + expectedBody.replacingOccurrences(of: "\n", with: "\r\n")
            + "\r\nEND_TEXT\r\npress cmd+s\r\n"

        // Verify across 1-char, 3-char, 7-char, and full-buffer chunk splits (splitting <<END_TEXT, CRLF, END_TEXT).
        for chunkSize in [1, 3, 7, wire.count] {
            let (items, parser) = feedInChunks(wire, chunkSize: chunkSize) { liveParser in
                XCTAssertEqual(
                    liveParser.currentPartialPreview(),
                    .none,
                    "chunkSize=\(chunkSize): content inside text <<END_TEXT must NEVER produce partial prose preview"
                )
            }
            XCTAssertFalse(parser.rejectRemainingResponse, "chunkSize=\(chunkSize)")
            XCTAssertEqual(items.count, 2, "chunkSize=\(chunkSize): expected [.text, .press], got \(items)")
            guard items.count == 2 else { continue }

            if case .command(let textCmd) = items[0] {
                XCTAssertEqual(textCmd.kind, .text)
                XCTAssertEqual(textCmd.text, expectedBody, "chunkSize=\(chunkSize): multiline payload mismatch")
                // Verify VoiceCommitRisk & DesktopText safety checks recognize real newlines as Return keystrokes.
                XCTAssertTrue(
                    VoiceCommitRisk.requiresBarrier(textCmd),
                    "Multiline text <<END_TEXT payload containing newlines must trigger VoiceCommitRisk barrier"
                )
                XCTAssertTrue(DesktopText.tokenizeTypeText(textCmd.text ?? "").contains(.returnKey))
            } else {
                XCTFail("chunkSize=\(chunkSize): expected .command(.text), got \(items[0])")
            }

            if case .command(let pressCmd) = items[1] {
                XCTAssertEqual(pressCmd.kind, .press)
                XCTAssertEqual(pressCmd.keyToken, "cmd+s")
            } else {
                XCTFail("chunkSize=\(chunkSize): expected trailing press cmd+s, got \(items[1])")
            }
        }

        // Terminator at EOF without trailing newline also closes cleanly on finish().
        var noTrailingNL = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: defaultBounds)
        let eofItems = noTrailingNL.feed("text <<END_TEXT\nLine 1\nLine 2\nEND_TEXT") + noTrailingNL.finish()
        XCTAssertFalse(noTrailingNL.rejectRemainingResponse)
        XCTAssertEqual(eofItems.count, 1)
        if case .command(let cmd) = eofItems.first {
            XCTAssertEqual(cmd.kind, .text)
            XCTAssertEqual(cmd.text, "Line 1\nLine 2")
        } else {
            XCTFail("Expected clean .text command when END_TEXT reaches EOF without trailing newline")
        }
    }

    // MARK: - 5. Unclosed, Empty, Malformed, and Oversized (>4096 UTF-16) `text <<END_TEXT` Blocks

    func testUnclosedEmptyMalformedAndOversizedMultilineTextBlocksAbortAndBlockTrailingCmdS() {
        // 5a. Exact 4096 UTF-16 chars (ASCII across 2 lines: 2000 + 1(\n) + 2095 = 4096) succeeds.
        let exact4096Body = String(repeating: "a", count: 2000) + "\n" + String(repeating: "b", count: 2095)
        XCTAssertEqual(exact4096Body.utf16.count, DesktopCommandSyntax.maxTextUTF16Length)
        let (ok4096, ok4096Parser) = feedInChunks("text <<END_TEXT\n\(exact4096Body)\nEND_TEXT\npress cmd+s\n", chunkSize: 128)
        XCTAssertFalse(ok4096Parser.rejectRemainingResponse)
        XCTAssertEqual(ok4096.count, 2)
        if case .command(let cmd) = ok4096.first {
            XCTAssertEqual(cmd.text, exact4096Body)
        } else {
            XCTFail("Exact 4096 UTF-16 multiline block must succeed")
        }

        // 5b. Exact 4096 UTF-16 chars with surrogate-pair emoji (2048 * 2 = 4096) succeeds.
        let emoji4096 = String(repeating: "👋", count: 2048)
        XCTAssertEqual(emoji4096.utf16.count, 4096)
        let (okEmoji, okEmojiParser) = feedInChunks("text <<END_TEXT\n\(emoji4096)\nEND_TEXT\n", chunkSize: 64)
        XCTAssertFalse(okEmojiParser.rejectRemainingResponse)
        XCTAssertEqual(okEmoji.count, 1)

        // 5c. 4097 UTF-16 ASCII chars aborts with `.oversizedTextCommand` and blocks trailing `press cmd+s`.
        let over4097Body = String(repeating: "a", count: 2000) + "\n" + String(repeating: "b", count: 2096)
        XCTAssertEqual(over4097Body.utf16.count, 4097)
        let (overItems, overParser) = feedInChunks("text <<END_TEXT\n\(over4097Body)\nEND_TEXT\npress cmd+s\n", chunkSize: 97)
        XCTAssertTrue(overParser.rejectRemainingResponse)
        XCTAssertEqual(overItems, [.error(line: "text <<END_TEXT", error: .oversizedTextCommand)])

        // 5d. 2049 surrogate-pair emoji (4098 UTF-16) aborts with `.oversizedTextCommand` and blocks `press cmd+s`.
        let overEmoji = String(repeating: "👋", count: 2049)
        let (overEmojiItems, overEmojiParser) = feedInChunks("text <<END_TEXT\n\(overEmoji)\nEND_TEXT\npress cmd+s\n", chunkSize: 64)
        XCTAssertTrue(overEmojiParser.rejectRemainingResponse)
        XCTAssertEqual(overEmojiItems, [.error(line: "text <<END_TEXT", error: .oversizedTextCommand)])

        // 5e. Unclosed `text <<END_TEXT` (missing END_TEXT before EOF) aborts cleanly on finish() and never runs `press cmd+s`.
        let (unclosedItems, unclosedParser) = feedInChunks("text <<END_TEXT\n# Draft\nParagraph body\npress cmd+s\n", chunkSize: 13)
        XCTAssertTrue(unclosedParser.rejectRemainingResponse)
        XCTAssertEqual(unclosedItems.count, 1)
        if case .error(let line, let err) = unclosedItems.first {
            XCTAssertEqual(line, "text <<END_TEXT")
            XCTAssertTrue(SkydiveSystemPrompt.errorUsageHint(for: err).contains("Unterminated"))
        } else {
            XCTFail("Expected unterminated error, got \(unclosedItems)")
        }

        // 5f. Empty block `text <<END_TEXT\nEND_TEXT` and malformed openers lock response and block `press cmd+s`.
        let malformedWires = [
            "text <<END_TEXT\nEND_TEXT\npress cmd+s\n",
            "text <<END_TEXT\n\nEND_TEXT\npress cmd+s\n",
            "text <<END_TEXT # Inline Title\nBody\nEND_TEXT\npress cmd+s\n",
            "text<<END_TEXT\n# Title\nEND_TEXT\npress cmd+s\n",
            "text <<end_text\n# Title\nend_text\npress cmd+s\n",
        ]
        for wire in malformedWires {
            let (items, parser) = feedInChunks(wire, chunkSize: 9)
            XCTAssertTrue(parser.rejectRemainingResponse, "Wire must lock remaining response:\n\(wire)")
            XCTAssertEqual(items.count, 1, "Wire must emit only 1 error and block trailing cmd+s:\n\(wire) -> \(items)")
            if case .error = items.first {
                // Expected
            } else {
                XCTFail("Expected .error for malformed wire:\n\(wire)")
            }
        }
    }

    // MARK: - 6. Single-Line JSON `{"command":"text","text":"line1\nline2"}`

    func testSingleLineJSONMultilineTextStreamsCleanlyAndInvalidJSONTextLocksTrailingCmdS() {
        let jsonLine = ##"{"command":"text","text":"# Title\n\nLine 1\n- press enter"}"##
        var parser = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: defaultBounds)
        // Single-line JSON `text` has explicit structure and emits immediately on `\n` with zero lookahead delay.
        let immediate = parser.feed("\(jsonLine)\n")
        XCTAssertEqual(immediate.count, 1)
        if case .command(let cmd) = immediate.first {
            XCTAssertEqual(cmd.kind, .text)
            XCTAssertEqual(cmd.text, "# Title\n\nLine 1\n- press enter")
            XCTAssertTrue(VoiceCommitRisk.requiresBarrier(cmd))
        } else {
            XCTFail("Expected immediate JSON .text command, got \(immediate)")
        }
        let trailing = parser.feed("press cmd+s\n") + parser.finish()
        XCTAssertEqual(trailing.count, 1)
        if case .command(let cmd) = trailing.first {
            XCTAssertEqual(cmd.kind, .press)
            XCTAssertEqual(cmd.keyToken, "cmd+s")
        } else {
            XCTFail("Expected trailing press cmd+s after valid JSON text")
        }

        // Invalid empty JSON `text` locks remaining response and blocks trailing `press cmd+s`.
        let (badJSON, badParser) = feedInChunks("{\"command\":\"text\",\"text\":\"\"}\npress cmd+s\n", chunkSize: 15)
        XCTAssertTrue(badParser.rejectRemainingResponse)
        XCTAssertEqual(badJSON.count, 1)
        if case .error = badJSON.first {
            // Expected
        } else {
            XCTFail("Expected .error for empty JSON text")
        }
    }

    // MARK: - 7. Single-Line `text C:\new\path` Literal Backslash Preservation

    func testSingleLineTextPreservesLiteralBackslashesWithoutUnescaping() {
        let literalPayload = #"C:\new\path\t\r\n\d+"#
        var parser = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: defaultBounds)
        let items = parser.feed("text \(literalPayload)\npress enter\n") + parser.finish()
        XCTAssertFalse(parser.rejectRemainingResponse)
        XCTAssertEqual(items.count, 2)
        if case .command(let cmd) = items[0] {
            XCTAssertEqual(cmd.kind, .text)
            XCTAssertEqual(cmd.text, literalPayload, "Single-line `text` must NEVER unescape backslashes")
            XCTAssertFalse(
                VoiceCommitRisk.requiresBarrier(cmd),
                "Literal `\\n` characters in single-line `text` do not post Return"
            )
        } else {
            XCTFail("Expected literal .text command, got \(items)")
        }

        // Valid single-line `text # Heading` directly followed by `press cmd+s` (no leaked body) succeeds.
        let (singleHeading, headingParser) = feedInChunks("text # Heading\npress cmd+s\n", chunkSize: 5)
        XCTAssertFalse(headingParser.rejectRemainingResponse)
        XCTAssertEqual(singleHeading.count, 2)
        if case .command(let first) = singleHeading[0], case .command(let second) = singleHeading[1] {
            XCTAssertEqual(first.kind, .text)
            XCTAssertEqual(first.text, "# Heading")
            XCTAssertEqual(second.kind, .press)
            XCTAssertEqual(second.keyToken, "cmd+s")
        } else {
            XCTFail("Expected [.text, .press] for clean single-line heading + cmd+s")
        }
    }

    // MARK: - 8. Negative Controls: Standalone Prose, Non-`text` Zero-Delay Streaming & Prompt Alignment

    func testStandaloneProseAndNonTextCommandsHaveZeroDelayAndZeroRegression() {
        var parser = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: defaultBounds)

        // Live partial prose preview still works immediately before `\n`.
        XCTAssertTrue(parser.feed("Checking the window").isEmpty)
        XCTAssertEqual(parser.currentPartialPreview(), .prose("Checking the window"))
        XCTAssertEqual(parser.feed(".\n"), [.proseLine("Checking the window.")])

        // Non-`text` commands (`move`, `click`, `press`, `ink`) emit immediately on `\n` with ZERO lookahead delay!
        let moveItems = parser.feed("move 320,240\n")
        XCTAssertEqual(moveItems.count, 1)
        if case .command(let cmd) = moveItems.first { XCTAssertEqual(cmd.kind, .move) } else { XCTFail() }

        let clickItems = parser.feed("click\n")
        XCTAssertEqual(clickItems.count, 1)
        if case .command(let cmd) = clickItems.first { XCTAssertEqual(cmd.kind, .click) } else { XCTFail() }

        let pressItems = parser.feed("press right\n")
        XCTAssertEqual(pressItems.count, 1)
        if case .command(let cmd) = pressItems.first { XCTAssertEqual(cmd.kind, .press) } else { XCTFail() }

        XCTAssertTrue(parser.feed("ink text1 white 20 400,200:Done").isEmpty)
        if case .inkText1(let preview) = parser.currentPartialPreview() {
            XCTAssertEqual(preview.text, "Done")
        } else {
            XCTFail("Expected immediate partial ink text1 preview")
        }
        let inkItems = parser.feed("!\n")
        XCTAssertEqual(inkItems.count, 1)
        if case .command(let cmd) = inkItems.first { XCTAssertEqual(cmd.kind, .ink) } else { XCTFail() }

        // Standalone multi-paragraph prose reply without `text` command stays untouched.
        var proseOnly = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: defaultBounds)
        let proseItems = proseOnly.feed("First line of explanation.\n\nSecond paragraph.\n") + proseOnly.finish()
        XCTAssertFalse(proseOnly.rejectRemainingResponse)
        XCTAssertEqual(proseItems, [.proseLine("First line of explanation."), .proseLine("Second paragraph.")])
    }

    func testSystemPromptDocumentsMultilineTextSyntaxConciseAndAppAgnostic() {
        for format in [SkydiveSystemPrompt.CommandFormat.reply, .appAction] {
            let prompt = SkydiveSystemPrompt.buildSessionPrompt(
                config: SkydiveSystemPrompt.SessionConfiguration(commandFormat: format)
            )
            XCTAssertTrue(prompt.contains(#"{"command":"text","text":"line1\nline2"}"#), format.rawValue)
            XCTAssertTrue(prompt.contains("text <<END_TEXT"), format.rawValue)
            XCTAssertTrue(prompt.contains("END_TEXT"), format.rawValue)
            XCTAssertTrue(prompt.contains("never emit raw unescaped multiline"), format.rawValue)
        }
    }
}
