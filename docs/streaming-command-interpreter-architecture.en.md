> 🌐 Language: [English](./streaming-command-interpreter-architecture.en.md) | [简体中文](./streaming-command-interpreter-architecture.md)

# Streaming Command Interpreter Architecture

> **Scope and factual baseline**: This document dissects Copilot Skydive's core real-time execution engine — the **Streaming Command Interpreter** (a streaming line-protocol parser and execute-as-you-emit engine). Every architecture diagram, file path, Swift type/method name, constant threshold, state transition, and telemetry event name has been checked line by line against `main` (`c097ef9`). For the full chain of voice barge-in, HTTP/2 `RST_STREAM` cancellation, and context rollback, see the companion [`docs/barge-in-and-sse-interruption-architecture.md`](./barge-in-and-sse-interruption-architecture.md).

---

## The one-sentence picture: why this is the heart of Copilot Skydive

> **A traditional tool-calling agent writes a complete JSON script and only then powers on. Copilot Skydive is a streaming command interpreter that consumes the SSE byte stream, executes on newline, and even paints to the screen before the newline arrives — fully pipelining LLM decode time with macOS input injection and desktop liquid rendering.**

In a traditional multimodal desktop agent, the model must emit a complete `{"name": "...", "arguments": {...}}` (or even an array of tool calls) through JSON tool-calling before the client can deserialize and start the first action. A response that contains 4–6 actions plus one sentence of feedback wastes **1–3 seconds of dead wait** just for JSON to close, and every turn also pays a heavy JSON tool-schema prompt tax and structured-output token tax.

Copilot Skydive steps completely out of the tool-calling paradigm and designs a **line-oriented minimal 31-primitive DSL plus a four-layer streaming command interpreter**:

```text
Traditional JSON Tool-Calling Agent (serial blocking):
LLM gen : [====== think ======][=== emit the whole JSON tool-call block (1.2s~3.0s) ===]
OS / UI :                                                                    [action 1][render feedback]
          |<------------------- user waits the whole time ------------------->|

Copilot Skydive Streaming Command Interpreter (full pipeline overlap):
SSE     : [first glyph][narration deltas...][\n][hotkey spotlight][\n][sleep 250][\n][text Notes][\n][ink text1 ...:body...][\n]
Visual  :       [bottom narration shows on the first glyph!]                            [colon starts the 265ms capsule entrance + per-glyph streaming!]
OS act  :                        [Cmd+Space immediately]  [start 250ms wait]  [Spotlight lock confirmed → type Notes]
Memory  :                                     (if the same stream interleaves *** Begin Patch, async VFS write, zero blocking of the action queue)
```

| Dimension | Traditional JSON Tool-Calling Agent | Copilot Skydive Streaming Command Interpreter |
|---|---|---|
| **Protocol carrier** | Nested JSON + verbose JSON Schema tool definitions | Plain-text line-oriented `reply` DSL (31 minimal primitives, **0 JSON Schema token tax**; also accepts `skydive_v1` JSON) |
| **Time to first action** | Must wait for the whole JSON object / tool-call block to close | The **`\n` of the first complete command** enqueues execution immediately (`protocol.ab_timing` `first_command_dispatch`) |
| **Time to first visual** | Wait for the full reply, then pop a bubble once | **Sub-line streaming first**: natural-language narration flows into the bottom capsule on the first word/glyph; `ink text1` triggers a **265ms** capsule entrance the moment `:` arrives, overlapping token generation |
| **Mixing** | Tool calls, natural language, and memory reads/writes usually need extra turns or complex multi-tool orchestration | **Four-channel split of a single text stream**: OS actions, visual annotations/narration, and VFS long-term memory patches (`*** Begin Patch`) interleave in one stream and do not block each other |
| **Real-time stop** | Coarse cancel of the whole request, often leaving a held modifier or a sleeping timer | `TurnEpochCoordinator` monotonic-epoch brake wakes every `sleep` (including `sleep hard`) in **`<5 ms`**, and atomically releases every held key and mouse button in reverse order |

---

## What is it actually called in the code? (real module naming lookup)

The first question many people ask when they open the repo is: **"There is no single file named `StreamingCommandInterpreter.swift`. Where does this engine actually live?"**

It is composed of **four native Swift components with clear responsibilities and strong decoupling** (zero third-party dependencies):

| Layer | Real code symbols | Path | Core responsibility |
|---|---|---|---|
| **L0 · byte-level SSE frame decoder** | `TerraSSEParser` | `swift/Sources/CopilotSkydive/Transport/TerraResponsesClient.swift` | Buffer raw TCP/HTTP2 UTF-8 bytes to a newline boundary, safely decode cross-packet CJK/Emoji, emit `.assistantTextDelta` / `.responseCompleted` |
| **L1 · incremental line/block lexer and parser** | `DesktopCommandSyntax.ReplyStreamParser`<br/>`parseReplyLine` / `classifyPartialLine` / `parsePartialInkText1` / `splitInlineProseAndCommand` | `swift/Sources/CopilotSkydive/DesktopControl/DesktopCommandSyntax.swift` | Incrementally consume `delta`: emit `.command` / `.proseLine` / `.patchBlock` / `.error` on `\n`; and, **before** `\n` arrives, safely classify the unfinished line to drive zero-wait visual streaming preview |
| **L2 · four-channel scheduler and execution guards** | `DesktopSession` (`consumeAssistantDelta` / `drainPendingCommands` / `applyVFSPatchBlock`)<br/>`TurnEpochCoordinator` / `EarlyExitWaitDetector` (`AdaptiveWaitController.swift`)<br/>`RapidPressBurstWatchdog` / `SessionCaptureCoordinator` (Spotlight lock) | `swift/Sources/CopilotSkydive/Skydive/DesktopSession.swift`<br/>`AdaptiveWaitController.swift`<br/>`RapidPressBurstWatchdog.swift`<br/>`SessionCaptureCoordinator.swift` | Maintain a single-consumer FIFO action queue, off-main pacing, smart early-exit `sleep`, macOS 27.3 `com.apple.campo` Spotlight focus lock, speculative burst watchdog, Fail-Fast fuse, and `turnEpoch` brake |
| **L3 · atomic execution and one-way projected rendering** | `CommandExecutor` (`DesktopInput.swift`)<br/>`PointerController` (`DesktopAction.swift`)<br/>`ClickPacing` / `ClickStateTracker` (`ClickPacing.swift`)<br/>`InkLayer` (`InkTracking.swift`) / `InkTextPillTiming` (`InkTextPillAnimation.swift`) / `DesktopOverlayProjector`<br/>`ApplyPatchProcessor` (`ApplyPatchProcessor.swift`) | `swift/Sources/CopilotSkydive/DesktopControl/`<br/>`swift/Sources/CopilotSkydive/Memory/`<br/>`swift/Sources/CopilotSkydive/Skydive/DesktopOverlayProjector.swift` | Actually inject `CGEvent` into macOS (always `VirtualInput.performOffMain`), render 11 Ink tools and 10 classes of vector/liquid-glass annotations, and sandbox reads/writes of `memory.md` / `preferences.md` |

---

## 1. End-to-end full-chain architecture

From the HTTP/2 SSE byte stream of Azure `/openai/v1/responses` entering the client, through the mouse landing, the liquid capsule forming, and long-term memory hitting disk, data advances along a **one-way, split, millisecond-stoppable** pipeline:

```mermaid
flowchart LR
    SSE["HTTP/2 SSE byte stream<br/>response.output_text.delta"] --> L0["L0: TerraSSEParser<br/>(byteBuffer cross-packet UTF-8 framing)"]
    L0 -->|".assistantTextDelta(delta)"| Entry["DesktopSession<br/>.consumeAssistantDelta()"]
    Entry --> L1["L1: ReplyStreamParser<br/>.feed(delta) + currentPartialPreview()"]

    L1 -->|"Channel A: .command(cmd)<br/>(dispatch immediately on \\n)"| Queue["pendingCommands<br/>single-consumer FIFO"]
    Queue --> Drain["drainPendingCommands()<br/>Pacing · Spotlight lock · Watchdog · Fail-Fast"]
    Drain --> Exec["L3: CommandExecutor<br/>(VirtualInput.performOffMain)<br/>+ DesktopDrawingOverlay / InkLayer"]

    L1 -->|"Channel B: PartialLinePreview<br/>(no need to wait for \\n)"| Subline["updatePartialLineStreamingPreview()"]
    Subline -->|".inkText1(preview)<br/>(after FIFO barrier check)"| InkStream["InkLayer.beginOrUpdateStreamingText1<br/>(same UUID, overlapping 265ms capsule entrance)"]
    Subline -->|".prose(safeProse)<br/>(withhold trailing command prefix)"| Narration["AppState.publishProseNarration<br/>→ NarrationCapsulePanel"]

    L1 -->|"Channel C: .patchBlock(block)<br/>(*** Begin/End Patch)"| Patch["applyVFSPatchBlock()<br/>pendingVFSPatchTasks async concurrent"]
    Patch --> VFS["ApplyPatchProcessor.apply()<br/>→ VFSMemoryStore (notes/memory/preferences)"]

    L1 -->|"Channel D: .error / .responseDone"| Final["finalizeCurrentResponse()<br/>parser.finish() → wait queue & Patch<br/>→ shouldContinueAfterResponse()"]
    Final -->|"continue (action/error)"| Cont["sendContinuationTurn()<br/>(post settle screenshot + Tier-2 Header)"]
    Final -->|"closed (stop / pure visual answer)"| Done["completeActiveTurn()<br/>(persist Trajectory + trigger MemoryConsolidator)"]

    Brake(("TurnEpochCoordinator<br/>.advance() (<5ms)")) -.->|"cut at any time"| Drain
    Brake -.->|"cancel streaming preview"| InkStream
    Brake -.->|"epoch fence drops stale results"| Patch
    Brake -.->|"abort continuation"| Final
```

### Concurrent timeline of one typical multi-action turn

Take the user saying "open Notes." When the model emits narration, a hotkey, a wait, text, and enter in the same turn, the four layers truly **overlap concurrently**:

```mermaid
sequenceDiagram
    autonumber
    participant SSE as TerraSSEParser<br/>(HTTP/2 SSE)
    participant Parser as ReplyStreamParser<br/>(DesktopCommandSyntax)
    participant Session as DesktopSession<br/>(FIFO + Epoch)
    participant UI as Narration / InkLayer<br/>(Liquid Glass HUD)
    participant OS as CommandExecutor<br/>(Off-Main CGEvent)

    SSE-->>Session: delta: "Opening"
    Session->>Parser: feed("Opening") -> []
    Session->>Parser: currentPartialPreview() -> .prose("Opening")
    Session->>UI: publishProseNarration("Opening", isStreaming: true)<br/>[record turn.ttf_meaningful]

    SSE-->>Session: delta: " Notes.\nhotkey spotlight\nsleep"
    Session->>Parser: feed(...) -> [.proseLine("Opening Notes."), .command(hotkey spotlight)]
    Note over Parser: "sleep" stays in lineBuffer (no \n);<br/>classifyPartialLine treats it as a potential command → .none (never leak into UI)
    Session->>OS: [start drainPendingCommands immediately]<br/>take preHotkeySpotlightSnapshot → send Cmd+Space<br/>[record turn.ttf_action], set awaitingSpotlightVerification = true

    SSE-->>Session: delta: " 250\ntext Notes\npress enter\n"
    Session->>Parser: feed(...) -> [.command(sleep 250), .command(text Notes), .command(press enter)]
    Session->>OS: 1. execute sleep 250 (<500ms takes strict sleepCheckingEpoch)
    Session->>Session: 2. before text Notes, Spotlight Guard 2<br/>(poll WindowServer <=350ms to confirm a new centered com.apple.campo window)
    Session->>OS: 3. check passes → off-main inject Unicode "Notes" → 30ms pacing → press enter

    SSE-->>Session: response.completed -> .responseDone
    Session->>Session: finalizeCurrentResponse(): await runner + pendingVFSPatchTasks
    Note over Session: no stop seen and an external OS action ran → auto-capture a new frame and enter the next observation turn
```

---

## 2. The 31-primitive minimal DSL: why we abandoned tool-calling JSON

Skydive's command set is defined on `SkydiveAppEvent.Command.Kind` (`swift/Sources/CopilotSkydive/Skydive/SkydiveAppEvent.swift:10–52`) and is strictly converged to **6 categories, 31 primitives** (and explicitly bans 27 legacy verbs in `retiredLegacyVerbs`, such as `say` / `done` / `open_app` / `type_text` / `vfs_write`):

| Category | Count | Full primitive list (`SkydiveAppEvent.Command.Kind`) | Key design traits |
|---|---|---|---|
| **Pointer / Mouse** | 4 | `move`, `click`, `scroll`, `angle` | `click` deliberately takes no coordinates (force `move X,Y` then `click`, naturally aligned with the physical mouse model); supports `+`/`-` relative coordinates and compact prefixes `moveX,Y` / `scrollDY[,DX]`; a normal left click auto-dismisses the hit annotation |
| **Keyboard / Text** | 5 | `press`, `hold`, `release`, `text`, `hotkey` | `text` injects up to `4096` UTF-16 code units of Unicode directly (bypasses IME mojibake); `hotkey` has 34 built-in macOS Symbolic HotKeys; strict **`release`-first** guard |
| **Timing / Review / Control** | 6 | `sleep`, `confirm`, `confirm.cancel`, `inspect`, `stop`, `hangup` | `sleep [MS] [hard]` (compact form `sleep250` allowed); `inspect` triggers an AX-tree incremental snapshot; **no `stop` means auto-continue, `stop` ends the turn** |
| **Vector & Glass Annotations** | 10 | `box`, `rect`, `fill`, `line`, `circle`, `arc`, `polyline`, `platter`, `label`, `annotations.clear` (alias `clear`) | All sizes use screenshot **image-pixel units** (unified with click coordinates, mapped to screen points by a single `ptScale` multiply in `DesktopOverlayProjector`); supports `id` reuse and `canvas` routing |
| **Canvas & Ink** | 3 | `canvas`, `canvas.list`, `ink` | `ink` aggregates **11 stateful brush tools** (`pen`, `pen2..pen7`, `bg`, `eraser`, `selection`, `text1`), writable as `ink text1 ...` or directly as `text1 ...`; `ink text1` is the default visual-reply carrier |
| **Task Lifecycle** | 3 | `task.activate`, `task.dismiss`, `task.finish` | Coupled to `task<N>/notes.md` task context and the multi-task panel |

### Why a line-oriented plain-text protocol beats JSON tool-calling in real-time desktop scenarios

1. **Zero JSON Schema token tax**: There is no need to stuff nested JSON Schemas for dozens of tools into every request. The entire 31-primitive protocol plus coordinate/render spec is compressed into a stable Tier-1 System Prompt (which directly enjoys Azure Prompt Cache's high hit rate).
2. **Newline is the execution boundary (Line-Oriented Delimiting)**: JSON must wait for the outermost `}` to close, or implement a complex partial-JSON state machine. A line-oriented protocol uses a single `\n` as the natural atomic command boundary — the moment line 1 finishes emitting, while line 2 is still being generated, command 1 is already executing on macOS.
3. **Extremely low output-token density**: `move 640,90\nclick\ntext quarterly report\npress enter` is only a dozen-odd tokens, saving 60%–75% of generation tokens versus four equivalent JSON tool calls, which directly compresses end-to-end latency.
4. **Dual-format, same-engine fallback**: `DesktopCommandSyntax` also implements `parseAppActionObject` (`skydive_v1` JSON). Even if the model occasionally emits a single-line `{"command":"click"}` inside a `reply` stream, `ReplyStreamParser` recognizes it and routes it onto the same execution pipeline.

---

## 3. Core design breakdown (five hard mechanisms)

### 3.1 Byte stream → lexical and line-level streaming state machine

Streaming parse fears four things: **arbitrary TCP byte splits, natural language colliding with command words, low-reasoning models adding Markdown decoration, and executing a half-line command when the stream is cut mid-way**. Skydive breaks all four with a two-layer state machine.

#### L0: byte-exact `TerraSSEParser` (`TerraResponsesClient.swift:456–626`)

- It keeps a raw byte buffer `byteBuffer: [UInt8]` and **never calls `String(data:encoding:.utf8)` on an arbitrary `Data` chunk**. It scans bytes for `0x0A` (`\n`) and `0x0D` (`\r`, with `pendingCR` collapsing `\r\n` into a single newline), and only calls `String(decoding: byteBuffer, as: UTF8.self)` at a complete line boundary.
- That guarantees: **a 3-byte CJK character or a 4-byte Emoji split by TCP across two packets never decodes into a `U+FFFD` replacement**; a 3-byte UTF-8 BOM (`\u{FEFF}`) split at the start of the stream is also stripped automatically on the first line.
- `data:` fields are validated with `JSONSerialization`: any truncated JSON frame caused by a network cut is silently skipped and never injects dirty characters into L1.

#### L1: incremental state machine `ReplyStreamParser` (`DesktopCommandSyntax.swift:2079–2251`)

`ReplyStreamParser` holds only 4 core state fields: `lineBuffer: String`, `insidePatch: Bool`, `patchLines: [String]`, `insideCodeFence: Bool`. Each `feed(_ delta:)` cuts a complete line out for `processCompletedLine` only when `\n` is detected. A half-line that has not seen `\n` stays strictly in `lineBuffer`:

1. **Block-mode switches (highest priority)**:
   - A `` ``` `` line flips `insideCodeFence` and discards the fence itself (even if the model wraps commands in a code block against the prompt, execution is not blocked).
   - `*** Begin Patch` enters `insidePatch = true`. Every following line is collected verbatim into `patchLines` until `*** End Patch` emits one `.patchBlock(block)`.
2. **Compact prefixes and standard verb dispatch (`parseReplyLine`)**:
   - First check the no-space compact forms: `moveX,Y`, `scrollDY[,DX]`, `sleepMS`.
   - Then `splitFirstToken` and match the 31 primitives + 11 direct-write Ink tools. A hit on one of the 27 `retiredLegacyVerbs`, or an unregistered dotted namespace (such as `foo.bar`, with numbered lists like `1. Done` exempted), throws `DesktopControlError.unsupportedCommand` immediately.
3. **Quote-aware argument parsing**:
   - `label` and `canvas` use `findUnquotedColon` and `tokenizeRespectingQuotes`, so `label 100,200 font "SF Pro" : Status: OK` neither splits a font name that contains spaces nor treats a colon inside the body as the header separator. An unclosed quote throws `.invalidFontName` immediately.
4. **Fine disambiguation of natural language vs commands (three insurances after real-world pitfalls)**:
   - **Title-Case English sentence exemption** (`isCapitalizedEnglishWord`): Sentences such as `"Click the button below."`, `"Press enter to continue."`, and `"Text me later."` — English natural language with a capital first letter — are classified as `.prose`, not as command errors.
   - **Light Markdown decoration stripping** (`unwrapDecoratedCommandCandidate`): Low-reasoning models occasionally emit `` `hotkey spotlight` ``, `- move 500,300`, or `1. press enter`. The parser first falls back to `.prose`, and promotes to `.command` only when, after stripping a list prefix or paired backticks, the remainder **strictly parses as a legal canonical command via `parseReplyLine`**.
   - **Stuck narration+command safe split** (`splitInlineProseAndCommand`): For outputs that forgot the newline, such as `我先打开应用。hotkey spotlight` or `Opening now. move 400,200`, the split happens only at sentence-final punctuation (`。！？：.!?`), clause punctuation, or a space after CJK, and **the suffix's first word must be a pure lowercase ASCII canonical verb**. High-ambiguity verbs get an extra gate (`stop` / `hangup` / `inspect` / `release` split only after CJK sentence-final punctuation; `text` splits only after explicit sentence-final punctuation, so `"正在检查 text 输入框。"` is never mis-cut).

#### `response.incomplete` and half-line truncation protection

When upstream returns `response.incomplete` because of `max_output_tokens` or a timeout, three linked mechanisms protect desktop and conversation-chain state:

1. **Prompt-chain break protection (`TerraResponsesClient.swift:605, 2685–2699`)**: `TerraSSEParser` sets `lastResponseWasIncomplete = true`. `TerraResponsesClient` explicitly **does not advance** `lastServerResponseID` or `syncedItemCount`. It calls `resetServerChain()`, so the next turn is not hung on the `previous_response_id` of a truncated server response.
2. **Already-completed commands are unaffected**: Every legal command that already ended with `\n` before the cut was enqueued and executed in order as the stream arrived. Nothing needs to be redone.
3. **Fail-Closed protection for a trailing half-line and a half patch**:
   - `finalizeCurrentResponse()` calls `replyState.parser.finish()` to flush the residual `lineBuffer`. Any command cut in the middle (such as `move 400,`, `box 100,200,`, `ink text1 white 20 400,`, `press `) throws `DesktopControlError` in the strict argument checks of `parseReplyLine` and becomes `.error(line:error:)` — **it is never executed**. Any residual streaming `ink text1` preview is revoked immediately (`cancelActiveStreamingInkTextPreviewIfAny()`), and the Tier-3 `"Use ..."` error diagnostic is pushed into `replyState.errorDiagnostics`, automatically triggering a continuation turn that self-heals.
   - If the cut lands inside `*** Begin Patch`, the unclosed patch block emitted by `finish()` throws `PatchError.malformedEnvelope` in `ApplyPatchProcessor.parse()` because `*** End Patch` is missing. **A half write to a VFS file never happens.**

> **Engineering note**: The current `RealtimeEvent.responseDone` does not surface the `lastResponseWasIncomplete` boolean to upper layers. In the extreme case where a cut lands exactly on a syntactically legal prefix (for example `text Hello` cut before ` world`), `finish()` still treats it as a single line. Every broken line with an incomplete coordinate, argument, colon, or patch header is still strictly rejected.

---

### 3.2 Zero-wait visual lead (Sub-line Streaming, PR #50 TTFT-3)

For the user, what decides "does this feel like a real copilot" is often not how fast the background runs, but **when the first visual frame appears on screen** (`turn.ttf_meaningful`).

A conventional streaming parser waits for `\n` before acting. Skydive takes one extra step inside `consumeAssistantDelta`: after each `delta` is fed and the already-newline-terminated items are processed, it immediately calls `updatePartialLineStreamingPreview()` to query `replyState.parser.currentPartialPreview()` and Sub-line-classify the **`lineBuffer` that has not yet newline-terminated**:

#### 1. The safe classifier: `classifyPartialLine` (`DesktopCommandSyntax.swift:1880–2030`)

The biggest risk of painting an unfinished line early is **command-source flicker** (the bottom of the screen flashes `hot`, then instantly becomes `hotkey spotlight` and disappears). Skydive presses flicker to zero with a **conservative allowlist + trailing withhold**:

- **Return `.none` immediately (silent buffer)** when:
  - Inside `insidePatch` or `insideCodeFence`;
  - The first character is `*` (might be `*** Begin Patch`), `` ` `` (code fence / backtick command), `{` (JSON `appAction`), `-` / `•` / an ASCII digit (might be a decorated list command);
  - It starts with ASCII English but **the first whitespace has not appeared yet** (for example `"sl"`, `"ink"`, `"mo"`): wait for the space, confirm the first word is not in `allNonProseFirstTokens` (31 canonical commands + 11 Ink tools + 27 retired verbs), is not a compact prefix (`move100,200` / `sleep250`), and is not a dotted namespace, and only then classify as `.prose`.
- **Paint `.prose` immediately** when:
  - The first character is CJK / fullwidth (such as `"正"` or `"我"`) — canonical commands always start with lowercase ASCII, so **the instant the first CJK character arrives it is 100% narration**, pushed to the bottom liquid capsule with zero delay!
  - An English natural-language sentence that passes the first-word check.
  - **Trailing command-prefix withhold (`stripTrailingAmbiguousInlineCommand`)**: If the narration tail, after punctuation or a CJK space, is followed by a lowercase ASCII command prefix (such as `"我先打开应用。hot"`), or there is an unclosed double quote `"` (such as `canvas open title "Note. move 100,200`), the suspicious tail is cut and held in real time and only the safe prefix `"我先打开应用。"` is rendered, so a command never leaks into the narration capsule.
- **Paint `.inkText1` immediately (`parsePartialInkText1`)** when:
  - `ink text1 [COLOR] [SIZE] X,Y:` (or the short form `text1 ...:`) is recognized, the colon `:` is present, and coordinates / color / size all pass `parseInkText1Header`. Even if the body has not emitted its first character, return `.inkText1(preview)` immediately!

#### 2. Seamless overlap with the 265ms liquid capsule motion (`InkTextPillAnimation.swift`)

The signature entrance of `ink text1` has 3 preamble stages totaling exactly **`265 ms`** (`InkTextPillTiming.default`):

```text
0 ms          133 ms      198 ms          265 ms                        \n arrives (isStreaming: true -> false)
|── dotToRing ─|─ ringHold ─|─ ringToMiniPill ─|────── .streaming ──────|─ metaballDetach ─|─ hold ─|─ fade ─| settled
   blur dot→ring   short hold    stretch to capsule [ ●]   glyphs stream L→R (keep the white dot)   liquid drop detach (150ms)  1.10s    150ms  0% GPU
   |<========== 265 ms motion fully overlaps SSE body generation ==========>|
```

- **Before (draw only after `\n`)**: The user waits 300–600ms for the LLM to emit the full line, then another 265ms for the capsule entrance, 565–865ms before any glyph is visible.
- **Now (the colon `:` triggers it)**:
  1. The instant the colon arrives, `projectStreamingInkText1` writes a stable `UUID` into `InkLayer` (`isStreaming: true`) and the animation clock starts.
  2. While `elapsed < 265ms` (`timing.miniPillEnd`), later SSE body deltas hit `.onChange(of: text)`, which only updates text metrics `metrics` and returns. **It never resets `animationStartTime`** — by the time the capsule has just finished unfolding, the body tokens are already in place!
  3. After `265ms`, an incremental prefix append (`newText.hasPrefix(oldText)`) performs **C0 continuous re-anchoring**: compute the currently revealed character count `prevRevealed`, then smoothly shift `animationStartTime` to `now - (miniPillEnd + (prevRevealed / newCount) * newStreamDur)`. The glyph stream never jumps backward and never flickers.
  4. If the network pauses briefly during streaming, `evaluate(..., isStreaming: true)` stays gracefully at the end of `.streaming` and keeps the small white dot `●` on the right alive. **It never detaches the liquid drop early.**
  5. When `\n` arrives, `handleParsedStreamItems` claims that `UUID` and hands it to the queue finalizer `InkLayer.finalizeStreamingText1(id:command:canvasFrames:)`, which **sets `isStreaming` to `false` in place on the original `UUID`**. The view's `.onChange(of: isStreaming)` aligns the clock to `streamEnd` and smoothly joins `metaballDetach` → `settled` (idle GPU/CPU cost returns to zero).

#### 3. Two precise guards against Sub-line races

- **FIFO barrier (`canStreamInkText1PreviewNow()`, `DesktopSession.swift:1806–1820`)**:
  If the queue still has an unexecuted `.ink`, `.annotationsClear` (`clear`), `.canvas`, or any external observation action (`observationRequiringCommands`), **early projection of `ink text1` is deferred**. After `drainPendingCommands` drains the queue and clears `executingCommandKind = nil`, it proactively calls `updatePartialLineStreamingPreview()` once. That fully prevents the out-of-order bug where `clear\nink text1 ...` paints the new capsule early and the preceding `clear` then wipes it.
- **Overlapping old-label stash and rollback (`InkLayer.stashedTextsByStreamingID`, `InkTracking.swift:218, 668–795`)**:
  When a streaming `ink text1` preview overlaps an already-committed capsule on the same screen, the old capsule is not permanently deleted. It is stashed as `[displayID: [streamingUUID: [InkText]]]`. If that streaming line is cancelled, interrupted, or fails validation before `\n`, the error paths of `cancelStreamingText1` / `cancelAllStreamingTexts` / `finalizeStreamingText1` **automatically restore the stashed committed capsule**. The old copy is discarded only after a successful promotion. If the user manually dismisses the capsule during streaming, `replyState.dismissedStreamingText1 = true` is set, which prevents the capsule from being "resurrected" when `\n` arrives.

---

### 3.3 Execution scheduling, pacing, and safety guards

Once complete commands flow from L1 into `pendingCommands`, L2's `drainPendingCommands(epoch:runnerID:)` and L3's `CommandExecutor` balance **extreme throughput** against **zero blind-operation safety**.

#### 1. Single-consumer FIFO + off-main injection + deduplicated layered pacing

- **Strict order**: `pendingCommands` is a tuple array `(rawLine, command, streamingInkTextID)`. At most one `commandRunnerTask` consumes it FIFO at any moment. The hard per-batch cap is `defaultMaxCommandsPerBatch = 100` (`SKYDIVE_MAX_COMMANDS_PER_BATCH`); overflow is auto-truncated to prevent runaway.
- **Zero main-thread blocking**: Every mouse move, click, scroll, key, Unicode text, and hotkey event in `CommandExecutor` is dispatched off the main thread via `VirtualInput.performOffMain`, so Liquid Glass animation and interrupt listening never drop frames.
- **Exact deduplicated pacing (no double sleep)**:

| Action scenario | Underlying execution cost (`DesktopInput` / `ClickPacing` / `DesktopAction`) | Extra inter-command gap (`interCommandSettleNs`) | Design intent |
|---|---|---|---|
| **Consecutive unmodified ordinary keys** (arrows/letters/digits/space, excluding `return`/`tab`/`escape`) | `PressPacing.rapidUnmodified`: `10ms down + 15ms post-up` ≈ **`25 ms/key`** | **`0 ms`** | Avoid stacked double sleep; keep game/list high-speed navigation and macOS event-queue stability |
| **Modifier chords / boundary keys** (`cmd+...`, `return`, `tab`, `escape`) or `press ↔ text` | `PressPacing.standard`: `18ms down + 24ms post-up` ≈ **`42 ms`** | **`30 ms`** (`keyboardPacingSettleNs`) | Protect UI confirm / dialog switch / IME focus from dropped keys |
| **Pointer chains** (`move → click/hold/release`, `hold → move`) | `CursorMovementPlan`: undragged `fast` is a **`0 ms` teleport**, drag is 8 steps `48 ms`; `balanced` `1200 pt/s` / `deliberate` `650 pt/s` (600pt log curve) | **`0 ms`** | Click the moment the pointer arrives; eliminate meaningless hover delay |
| **Mouse click** | `ClickPacing.fast`: single click **`36 ms`** (`10+14+12ms`), double click **`68 ms`**; `ClickStateTracker` auto-increments `clickState 1→2→3` inside `doubleClickInterval` & `4pt` | **`80 ms`** before the next action (`uiTriggerTransitionSettleNs`) | Leave a window-switch gap for menu expansion, field focus, and Spotlight popup |
| **Hotkey `hotkey`** | `18ms down + 24ms post-up` | **`80 ms`** before the next action | Same as above; `hotkey spotlight` additionally attaches the Spotlight focus-verification lock |

- **Strict `release`-first invariant (`DesktopInput.InputGuard`)**: While any key or modifier is held, refuse `text`, `hotkey`, `confirm`, or a repeated `press` of the same key. While a mouse button is held, refuse another mouse `hold`. Violations return a Tier-3 `"Use release before ..."` correction hint immediately.

#### 2. Dual-mode `sleep [MS] [hard]` and generic early exit (`AdaptiveWaitController.swift`)

Models often write `sleep 2000` as a floor after launching an app or navigating a page, but the window is often rendered in `400ms`. Conversely, when the user explicitly says "slower, one key per second" or asks to hold a key for exactly `1000ms`, sleep must **absolutely not** end early.

Skydive solves both needs with one primitive, `sleep [MS] [hard]` (clamped at `60,000 ms`):

- **Strict Hard mode (`hard == true` or `MS < 500`)**: Goes straight to `sleepCheckingEpoch`. **It never calls visual early-exit detection.** It waits the full target milliseconds (but can still be woken in `<5 ms` on a new turn or an interrupt).
- **Adaptive Soft mode (`hard == false` and `MS >= 500`)**: Polls `EarlyExitWaitDetector` every `100 ms` (100% app-agnostic; only two generic signals: **foreground app PID change** + **`SCStream` 15 fps 32×20 grayscale thumbnail MAD**). After `minFloorMs = 200 ms` and a macro event (PID switch or `baselineMAD >= 8.0`), it early-exits as soon as one of three paths says ready:
  1. **Static / ordinary UI convergence**: **2 consecutive frames** with inter-frame difference `interFrameMAD <= 2.2`.
  2. **Cross-app dynamic UI** (camera preview, video, continuous animation): foreground PID switch `>= 400 ms` (or `>= 600 ms` if there is no macro visual jump) and 3 consecutive inter-frame differences inside the bounded stable band `<= 18.0`.
  3. **In-app dynamic UI** (animation embedded in a Tab/Modal): `>= 400 ms` after a macro visual jump and 4 consecutive inter-frame differences `<= 14.0`.
- Every sleep records `sleep.executed` (`requested_mode`, `effective_mode`, `requested_ms`, `actual_ms`, `saved_ms`, `early_exited`, `exit_reason`), quantifying every millisecond saved.

#### 3. Post-batch smart settle and redundant-screenshot pruning

- **Inter-batch redundant screenshot pruning** (`shouldSkipIntermediateCapture`): When multi-frame debug is on (`batchScreenshotLimit > 1`), automatically skip stale screenshots between `move → click/hold` and between `external action → sleep`. The default production config `defaultMaxBatchScreenshots = 1` sends only the latest frame at batch end, protecting Prompt Cache and the visual token budget.
- **Motion-stabilized early screenshot at batch end** (`performPostActionSettleBeforeContinuation`): If every observation-requiring command in the batch is a rapid unmodified `press`, do not blindly wait `100ms` (`fastPostActionSettleNs`). Listen to `SCStream` 32×20 thumbnail motion stability and screenshot the instant the picture stops, then enter the next turn!

#### 4. macOS 27.3 Spotlight (`com.apple.campo`) focus-verification lock (`SessionCaptureCoordinator.swift:20–365`)

The classic disaster of launching an app: `hotkey spotlight` occasionally fails to pop (permissions or the IME swallows the key), and the queued `text Notes` + `press enter` then blind-types into the Slack chat or code editor the user is currently writing in!

The harder runtime physics: WindowServer window owner names are localized with the system language (Chinese is `"聚焦"`), and **macOS 27.3 moved the Spotlight search bar into `/System/Applications/Siri AI.app` (bundle ID `com.apple.campo`, owner `"Siri"` / `"Siri AI"`)**. On close the window is not destroyed; it goes to `alpha = 0`. A normal Siri floater in the top-right can also interfere.

Skydive's two-stage **Fail-Closed focus-verification lock** fully plugs this hazard:

1. **Pre-hotkey baseline snapshot (Guard 1)**: Before executing `hotkey spotlight`, enumerate `CGWindowListCopyWindowInfo` by running-process bundle ID (`com.apple.Spotlight` and `com.apple.campo`; fall back to the localized name only when there is no PID) and record `preHotkeySpotlightSnapshot`. Apply a strict geometry/layer gate to `com.apple.campo`: `alpha > 0.01`, `layer >= 20`, `width >= 480 && height >= 40`, and horizontal center within `±120 pt` of any display's mid-axis (which directly excludes the ordinary top-right Siri floater).
2. **Incremental check before subsequent keyboard commands (Guard 2)**: After `hotkey spotlight` executes, set `replyState.awaitingSpotlightVerification = true`. Before any later `.text` / `.press` / `.hold` in the same batch (`spotlightGuardedFollowUpCommands`), `verifySpotlightBeforeCommandIfNeeded` polls WindowServer every `25 ms` (up to `350 ms`):
   - Classic Spotlight passes as soon as it is visible;
   - `com.apple.campo` **must present a new window ID that is not in `preHotkeySpotlightSnapshot`** (if the pre-snapshot query itself failed, Fail-Closed returns `false`), so an already-open Siri window is not mistaken for a newly popped Spotlight.
3. **Verification failure fuses the batch**: If no new Spotlight floater appears before timeout, immediately set `abortedBatchOnError = true`, clear the entire remaining queue, report `spotlight.focus_verification_failed`, and return a diagnostic. **Not one character is typed into the wrong target app.**

#### 5. Speculative rapid-press micro-batch watchdog (`RapidPressBurstWatchdog.swift`)

Letting the model aggressively batch consecutive arrow/navigation keys in one turn (`press left` × 5) yields very high throughput. If step 2 already hits a wall or pops a modal, blindly pressing the remaining 3 steps runs off course.

When consecutive rapid unmodified `press` commands in the same batch reach **`>= 3` steps** (`minimumBurstLength = 3`), `RapidPressBurstWatchdog` automatically arms a two-tier fuse:

- **Tier 1 (truncate in 1 step)**: If the foreground external app PID switches before or after any step (`foregroundAppChanged`), abort immediately and discard the entire remaining queue.
- **Tier 2 (truncate on 2 consecutive visual no-ops)**: Compute the local `4×4` maximum block difference (`thumbnailMaxBlockMAD`) from the `SCStream` 32×20 grayscale thumbnail. **2 consecutive steps** `< 3.5` (`defaultNoOpThreshold`) means a wall / no effect. Truncate the remaining keys immediately and report `rapid_press_burst.aborted`!
- **Adapted to 15 fps `SCStream` physics**:
  - Dedupe by monotonic frame `sequence`, and ignore lagging frames whose timestamp is earlier than the current key's start (`reading.timestamp < stepStartedAt`), so a no-op is not falsely recorded;
  - When damage-driven `SCStream` produces no new frame for `>= 95 ms` (`defaultStreamNoDamageIntervalSeconds`, tolerating 60Hz display 5-vsync `83.3 ms` jitter), explicitly record 1 visual-silence no-op.

#### 6. Fail-Fast fuse and the Tier-3 self-heal loop

The `catch` block of `drainPendingCommands` insists on **Fail-Fast**: the moment one command in the batch throws, roll back that failed step's external-action record, set `abortedBatchOnError = true`, **clear every not-yet-executed `pendingCommands`** (later streaming commands of this turn that have not arrived yet are also dropped in `enqueueParsedCommand`), cancel every streaming `ink text1` preview, and collect the canonical `"Use ..."` diagnostic from `SkydiveSystemPrompt.errorUsageHint(for:)` into `replyState.errorDiagnostics`. When the response ends, `shouldContinueAfterResponse()` sees a non-empty error diagnostic, automatically attaches the latest screenshot and the error reason, and enters a continuation turn so the model self-corrects in place.

---

### 3.4 `*** Begin Patch` long-term memory bypass inside a mixed stream

The user casually says "remember that I prefer dark theme by default from now on, then open Settings." A traditional architecture either splits this into two turns, or a memory write blocks the mouse click. Skydive lets the model naturally interleave a VFS patch block inside the **same `reply` text stream**:

```text
Got it. I have remembered your preference and I am opening Settings now.
*** Begin Patch
*** Update File: preferences.md
@@
 - Always reply concisely
+- Prefer dark theme by default
*** End Patch
hotkey spotlight
sleep 250
text System Settings
press enter
```

#### In-stream intercept and async concurrent execution (`DesktopSession.swift:2033–2070` + `ApplyPatchProcessor.swift`)

1. **Sandbox allowlist check (`ApplyPatchProcessor.validateVFSPath`)**: Only 4 classes of relative VFS paths are allowed — `notes.md`, `memory.md`, `preferences.md`, and `task<digits>/notes.md`. Any `/`, `~`, `..`, `\`, or unknown path is rejected (`PatchError.invalidFilePath`).
2. **Long-term memory sanitization and idempotent merge**: Writes to `memory.md` / `preferences.md` run atomically through `VFSMemoryStore.transform`, automatically pass `MemoryConsolidator.sanitizeCandidate` (filter sensitive/noisy content) and `mergeAdditiveLines` (dedupe-append by normalized key, so existing memory is not accidentally overwritten), and are clipped by `defaultMaxEntriesPerFile`. They also emit a `[Memory updated]` incremental notice for the next turn's Tier-2 Header (**0% damage to the Tier-1 Prompt Cache**).
3. **Non-blocking async bypass**: When `ReplyStreamParser` sees `*** End Patch`, it emits `.patchBlock(block)`. `DesktopSession.applyVFSPatchBlock` immediately clears `unactedVoiceBuffer` and starts an independent `Task` registered in `pendingVFSPatchTasks[patchTaskID]`, then **returns immediately** — it does not block later GUI commands such as `hotkey spotlight` from enqueueing and executing!
4. **Three lifecycle consistency guarantees**:
   - **Join at turn close**: After `await runner.value`, `finalizeCurrentResponse()` explicitly does `for task in patchTasks { await task.value }`, so before deciding to continue or end the turn, every VFS patch summary (`replyState.patchSummaries`) and the UI memory list have already been persisted.
   - **Epoch fence**: Each async Patch Task captures `let epoch = turnEpoch` at start. After the write, if `epoch != self.turnEpoch` (a new turn has interrupted), the stale summary/error is never written back into the new turn's `replyState`.
   - **Clear cancels immediately**: When the user clears all memory from the UI (`state.onMemoryCleared`), `DesktopSession` immediately walks and cancels every in-flight `pendingVFSPatchTasks` and clears the `MemoryConsolidator` buffer, so "I just clicked clear and an old async task writes it back" ghost data cannot happen.

---

### 3.5 `turnEpoch` millisecond brake

Whether the user barges in mid-utterance, double-taps `Esc` (`DoubleEscapeDetector`), or physically takes over mouse/keyboard (`PhysicalInputMonitor`), the command interpreter must brake the entire running pipeline within **`<5 ms`** (HTTP/2 `RST_STREAM` at the network layer and voice-merge details are in [`barge-in-and-sse-interruption-architecture.md`](./barge-in-and-sse-interruption-architecture.md)):

```mermaid
flowchart TD
    Trigger["Interrupt source: confirmed voice barge-in / double Esc / physical input takeover / interrupt()"] --> Bump["epochCoordinator.advance()<br/>monotonic UInt64 turnEpoch += 1"]
    Bump -->|"sync-fire every waiter outside NSLock"| Wake["wake every sleepCheckingEpoch in <5ms<br/>(soft sleep / sleep hard / 80ms·30ms pacing /<br/>Spotlight poll / SCStream settle wait)"]
    Bump --> CancelTasks["cancel activeTurnTask / commandRunnerTask / finalizeResponseTask<br/>clear pendingCommands"]
    Bump --> CleanVisual["cancelAllStreamingInkTexts()<br/>(revoke unpromoted streaming capsules and restore stashed old labels)<br/>+ 67ms bottom-narration wipe exit"]
    Bump --> Release["commandExecutor.releaseAllHeldInputs()<br/>atomic reverse release: ordinary keys → mouse buttons → modifiers"]
    Bump --> Fence["async boundary fence<br/>guard !Task.isCancelled, epoch == turnEpoch<br/>stale screenshot / late Patch / continuation self-destruct"]
    Release --> Handoff{"Did this turn execute an external OS action?<br/>(activeTurnExecutedExternalAction)"}
    Handoff -- "No (0 side effects)" --> Unacted["hand to Branch A voice-fragment merge, or clean discard"]
    Handoff -- "Yes (OS was touched)" --> Summary["keep the latest <=5 action summaries<br/>(activeTurnExternalActionDescriptions)<br/>→ next turn Tier-2: Interrupted prior turn executed: ...<br/>+ force a new screenshot, never replay old speech"]
```

The core engineering highlight is the **zero-poll callback wake of `TurnEpochCoordinator` and `sleepCheckingEpoch`** (`AdaptiveWaitController.swift:10–51, 221–262`):

- Every time sleep is entered, a child `sleepTask = Task { try await Task.sleep(nanoseconds:) }` is created, and `{ sleepTask.cancel() }` is registered in the `TurnEpochCoordinator.waiters` dictionary.
- Once `bumpTurnEpoch()` calls `epochCoordinator.advance()`, it atomically increments `_epoch` under the lock, takes every callback, and synchronously runs `sleepTask.cancel()` outside the lock. It does not wait for any 100ms poll tick, so even `sleep 10000 hard` exits within **`<5 ms`**!
- Immediately after, `CommandExecutor.releaseAllHeldInputs()` snapshots and clears `_state.heldKeys` / `_state.heldButtons` under the lock, and sends synthetic key-up events strictly in the order **ordinary keys (reverse) → mouse buttons (reverse) → modifiers (reverse, stripping `CGEventFlags` bit by bit)**. If a drag or a chord is cut mid-way, macOS never keeps a stuck Shift / Command / left mouse button.

---

## 4. Key observables, engineering numbers, and design principles (tech-talk snapshot)

### 4.1 Full-chain latency-milestone telemetry

Skydive stamps a **four-level monotonically increasing latency milestone** on every turn in `DesktopSession` and `TelemetryLogger`, so the bottleneck can be pinned to network TTFT, first visual glyph, or first action execution:

| Milestone event (JSONL `name`) | Key fields | Trigger | What the user feels |
|---|---|---|---|
| `turn.ttf_acknowledge` | `ms_since_turn_start`, `ms_since_speech_stop`, `source` | Fires immediately in `submitPrompt` | The 200ms live dictation HUD confirms "I heard you" |
| `assistant.first_token`<br/>`protocol.ab_timing` (`stage: "first_token"`) | `first_token_ms`, `command_protocol: "skydive_31"`, `schema_prompt_chars` | The first non-empty `response.output_text.delta` arrives | The model has actually started emitting (TTFT) |
| `turn.ttf_meaningful` | `first_visible_glyph_ms`, `kind` (`ink_text1`/`prose`/`label`), `streamed` (`Bool`) | Sub-line narration first word/glyph on screen, or the first glyph of `ink text1` after the colon | **The first meaningful visual information appears on screen** |
| `protocol.ab_timing` (`stage: "first_command_dispatch"`)<br/>`turn.ttf_action` | `first_command_dispatch_ms`, `first_external_action_ms`, `tool` | The first complete command starts dispatch / the first external OS action lands | **The computer actually moves for the first time** |

### 4.2 Core engineering numbers

| Engineering metric | Verified value | Source |
|---|---|---|
| Protocol primitive count | **31** commands + **11** Ink tools + **34** macOS Symbolic HotKeys | `SkydiveAppEvent.Command.Kind`, `SymbolicHotKey` |
| JSON Tool Schema tax | **0 token** (plain-text `reply` protocol embedded in the Tier-1 cached prefix) | `SkydiveSystemPrompt.swift` |
| Visual entrance overlap | **265 ms** (`133 + 65 + 67 ms`, fully parallel with the SSE body stream) | `InkTextPillTiming.default` |
| Consecutive unmodified key pacing | **`~25 ms/key`** (`10ms down + 15ms post-up`, `0 ms` inter-command dedupe) | `DesktopInput.PressPacing.rapidUnmodified` |
| Default mouse-click cost | single click **`~36 ms`** / double click **`~68 ms`**; `fast` move is a **`0 ms`** teleport | `ClickPacing.fast`, `CursorMovementPlan` |
| Soft `sleep` early-exit detection | Enabled at `>= 500 ms`, poll PID + 32×20 MAD every **`100 ms`** (floor `200 ms`) | `EarlyExitWaitDetector` |
| Spotlight focus-lock timeout | Up to **`350 ms`** (poll every `25 ms`), `com.apple.campo` centering tolerance `±120 pt` | `SessionCaptureCoordinator.swift` |
| Speculative burst watchdog | Arms at `>= 3` steps; PID change truncates in **1 step**; local `4×4` MAD `< 3.5` truncates on **2 consecutive steps** | `RapidPressBurstWatchdog.swift` |
| Epoch brake wake latency | **`<5 ms`** (covers `sleep hard`, pacing, Spotlight poll, settle wait) | `TurnEpochCoordinator` + `sleepCheckingEpoch` |
| Hard per-batch command cap | **`100`** commands/turn (default `defaultMaxBatchScreenshots = 1`) | `DesktopSession.swift` |

### 4.3 Six reusable design principles for real-time AI agents

1. **Make the newline the execution boundary. Do not wait for a whole JSON object to close.** In high-frequency, low-latency human-computer collaboration, a line-oriented minimal DSL has an order of magnitude less protocol overhead than JSON tool-calling, and natively unlocks execute-as-you-emit.
2. **If it can be Sub-line, never wait for the newline — but unfinished lines must pass an anti-flicker allowlist.** Visual feedback (narration and `ink text1`) is always valuable earlier than a complete sentence. Hiding the 265ms animation inside the LLM token stream is a free 265ms of perceived speed.
3. **Throughput comes from optimistic batching; safety comes from cheap local signals that fuse in real time.** Do not turn every step into "1 action + 1 screenshot + 1 LLM round trip" out of fear of errors. Let the model batch boldly, and put a millisecond watchdog and Fail-Fast truncation on the client using nearly zero-cost OS signals (foreground PID, WindowServer window snapshots, `SCStream` 32×20 thumbnail MAD).
4. **Decouple control flow from side-effect bypasses, and join only at close.** GUI actions must be strictly FIFO, but long-term memory VFS patches can run async in parallel with mouse and keyboard, joining only at `finalizeCurrentResponse` at turn end. Throughput and consistency both hold.
5. **The cancel primitive must be an event-driven epoch broadcast, not something discovered by polling.** A monotonic `turnEpoch` plus registered callbacks strings every async wait into one net. Any interrupt penetrates the deepest `sleep hard` within `<5 ms`, and stale coroutines exit themselves after every `await`.
6. **Accept model output leniently; execute external side effects strictly.** Conservatively tolerate harmless typesetting noise (backticks, list markers, Title-Case English sentences, narration that forgot a newline). Fail-Closed on out-of-range coordinates, broken arguments, unclosed patches, unreleased modifiers, and a Spotlight that did not pop, and immediately feed a compact `"Use ..."` diagnostic to the next self-heal turn.

---

## Appendix: source modules, key symbols, and telemetry index (`c097ef9`)

| File path | Core symbols | Key contracts and constants |
|---|---|---|
| `swift/Sources/CopilotSkydive/Transport/TerraResponsesClient.swift` | `TerraSSEParser`, `TerraResponsesClient` | Byte-level `byteBuffer: [UInt8]` cross-packet UTF-8 decode; `response.output_text.delta` / `response.completed` / `response.incomplete`; `lastResponseWasIncomplete` triggers `resetServerChain()` |
| `swift/Sources/CopilotSkydive/DesktopControl/DesktopCommandSyntax.swift` | `DesktopCommandSyntax`, `ReplyStreamParser`, `StreamItem`, `PartialLinePreview`, `PartialInkText1Preview` | Dual-format parse of 31 primitives + 11 Ink tools; 27 `retiredLegacyVerbs`; `maxTextUTF16Length = 4096`; `classifyPartialLine` / `parsePartialInkText1` / `stripTrailingAmbiguousInlineCommand` / `splitInlineProseAndCommand` / `unwrapDecoratedCommandCandidate` |
| `swift/Sources/CopilotSkydive/Skydive/SkydiveAppEvent.swift` | `SkydiveAppEvent.Command.Kind`, `CursorSpeedPreset`, `Point`, `Ink` | 31 canonical command enums; `fast` / `balanced` (`1200 pt/s`) / `deliberate` (`650 pt/s`) speed presets; `immediateSpeedThresholdPtPerSec = 6000.0` |
| `swift/Sources/CopilotSkydive/Skydive/DesktopSession.swift` | `ReplyTurnState`, `consumeAssistantDelta`, `updatePartialLineStreamingPreview`, `canStreamInkText1PreviewNow`, `handleParsedStreamItems`, `applyVFSPatchBlock`, `enqueueParsedCommand`, `drainPendingCommands`, `finalizeCurrentResponse`, `shouldContinueAfterResponse`, `interruptActiveTurnSilently` | Four-channel dispatch hub; `pendingCommands` FIFO; `pendingVFSPatchTasks` async bypass and clear-cancel; `defaultMaxCommandsPerBatch = 100`; `externalOSActionCommands` and `observationRequiringCommands` set split; four-level TTF milestone telemetry |
| `swift/Sources/CopilotSkydive/Skydive/AdaptiveWaitController.swift` | `TurnEpochCoordinator`, `EarlyExitWaitDetector`, `sleepCheckingEpoch`, `performAdaptiveSleep`, `SleepExecutionOutcome`, `interCommandSettleNs`, `performPostActionSettleBeforeContinuation` | `<5 ms` epoch wake; `fastPostActionSettleNs = 100ms` / `uiTriggerTransitionSettleNs = 80ms` / `keyboardPacingSettleNs = 30ms`; soft `sleep >= 500ms` polls PID + 32×20 MAD every `100ms` for early exit |
| `swift/Sources/CopilotSkydive/Skydive/SessionCaptureCoordinator.swift` | `SpotlightWindowSnapshot`, `spotlightWindowMatch`, `isSpotlightVisibleAfterHotkey`, `verifySpotlightBeforeCommandIfNeeded`, `shouldSkipIntermediateCapture` | Dual-mode focus lock for `com.apple.Spotlight` + macOS 27.3 `com.apple.campo` (`350ms` timeout / `25ms` poll / `layer >= 20` / `>= 480x40` / `±120pt` centered / Guard 2 new window-ID check) |
| `swift/Sources/CopilotSkydive/Skydive/RapidPressBurstWatchdog.swift` | `RapidPressBurstWatchdog`, `ThumbnailReading`, `AbortDecision` | `minimumBurstLength = 3`; Tier 1 PID change truncates in 1 step; Tier 2 local `4×4` `maxBlockMAD < 3.5` truncates on 2 consecutive steps (includes `sequence` dedupe and a `95ms` silence threshold) |
| `swift/Sources/CopilotSkydive/DesktopControl/DesktopInput.swift` | `CommandExecutor`, `DesktopInput.PressPacing`, `DesktopInput.InputGuard`, `releaseAllHeldInputs` | All execution off the main thread via `VirtualInput.performOffMain`; `rapidUnmodified` (`25ms`) / `standard` (`42ms`) / `boundaryKeyCodes = {36, 48, 53}`; `sleep` cap `60,000 ms`; strict `release`-first and reverse-order atomic release |
| `swift/Sources/CopilotSkydive/DesktopControl/DesktopAction.swift` & `ClickPacing.swift` | `CursorMovementPlan`, `PointerAccelerationProfile`, `PointerController`, `ClickPacing`, `ClickStateTracker` | 60Hz interpolation and a 600pt log curve; drag 8 steps `48ms`; single click `36ms` / double click `68ms`; native `clickState 1→2→3` tracking (`4pt` tolerance) |
| `swift/Sources/CopilotSkydive/DesktopControl/InkTracking.swift`, `InkTextPillAnimation.swift` & `Skydive/DesktopOverlayProjector.swift` | `InkLayer`, `InkTextPillTiming`, `projectStreamingInkText1`, `finalizeStreamingText1`, `cancelStreamingText1` | Per-screen isolated Ink state for 11 tools; `265ms` entrance overlap + C0 continuous typing re-anchor; in-place promotion on the same `UUID`; `stashedTextsByStreamingID` overlapping old-capsule stash and rollback |
| `swift/Sources/CopilotSkydive/Memory/ApplyPatchProcessor.swift` | `ApplyPatchProcessor`, `PatchSummary`, `PatchError` | `*** Begin Patch` / `*** End Patch` parse and sandbox allowlist (`notes.md`, `memory.md`, `preferences.md`, `task<N>/notes.md`); long-term memory sanitization, dedupe-append, and cap clipping |

### Key observability telemetry events

- `turn.ttf_acknowledge` / `turn.ttf_meaningful` / `turn.ttf_action` — three monotonically increasing user-perceived latency milestones.
- `assistant.first_token` / `protocol.ab_timing` — time to first token (`first_token_ms`) and time to first command dispatch (`first_command_dispatch_ms`).
- `tool.call` / `assistant.raw_wire` / `wire.parse_error` / `command_parse_error` — per-command duration, raw wire-protocol trace, and lexical/syntax rejection diagnostics.
- `sleep.executed` — `requested_mode` / `effective_mode` / `requested_ms` / `actual_ms` / `saved_ms` / `early_exited` / `exit_reason`.
- `spotlight.focus_verification_failed` — batch anti-blind-type fuse record when Spotlight did not pop.
- `rapid_press_burst.aborted` — speculative burst watchdog trigger reason (`foreground_app_changed` / `consecutive_visual_no_ops`) and truncated step count.
- `capture.motion_stabilized_settle` — duration of the rapid-keyboard batch-end `SCStream` motion-stabilized early screenshot.
- `vfs_patch_applied` / `vfs_patch_error` — async persist result of an in-stream `*** Begin Patch`.
