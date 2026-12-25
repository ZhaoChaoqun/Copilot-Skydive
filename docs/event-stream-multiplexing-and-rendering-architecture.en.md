> 🌐 Language: [English](./event-stream-multiplexing-and-rendering-architecture.en.md) | [简体中文](./event-stream-multiplexing-and-rendering-architecture.md)

# Event Stream Multiplexing & 4-Surface Rendering: Parsing and Demultiplexing a Single Stream in Real Time

> **Scope and sources**: This document draws on the consensus of a five-way roundtable (Copilot + Claude + Codex + Gemini + Grok). It explains how Copilot Skydive uses Azure Foundry’s `/openai/v1/responses` endpoint and a single plain-text `response.output_text.delta` SSE character stream to carry 5 kinds of semantic payloads. The client uses generation isolation, two levels of incremental parsing, a FIFO execution barrier, and an 8-stage pure function for continuation decisions to demultiplex the output and route it to four independent visual and audio rendering surfaces.
>
> All Swift file paths (relative to `swift/Sources/CopilotSkydive/` unless otherwise noted), type and method symbols, constant thresholds, window levels, and line numbers were verified line by line against `ZhaoChaoqun/Copilot-Skydive` at `origin/main` (**`cad38b8`**, which fully incorporates PRs #59 / #61 / #62 / #65 / #66). The measured end-to-end timings come from archived session **`5f1ef3af`** (`events.jsonl`) on a physical device.
>
> Related architectural deep dives: [`barge-in-and-sse-interruption-architecture.md`](./barge-in-and-sse-interruption-architecture.md) · [`dsl-design-and-33-to-31-evolution.md`](./dsl-design-and-33-to-31-evolution.md) · [`streaming-command-interpreter-architecture.md`](./streaming-command-interpreter-architecture.md) · [`multi-agent-roundtable-ai-best-practices.md`](./multi-agent-roundtable-ai-best-practices.md)

---

## The design principle in one sentence and three essential distinctions

> **Copilot Skydive separates control over computation, previews, execution, persistence, and task completion: the model continuously emits intended actions, narration, on-screen answers, and memory patches in one plain-text SSE stream; the client decides when to preview a partial line, queue an action for execution, write to disk concurrently, take a fresh screenshot and continue, or finish the task.**

Three architectural boundaries are easy to misunderstand:

1. **“Single-stream multiplexing” refers to the output stream of a single active model response**. The transport uses two connections: a Voice Live v1 ASR WebSocket (`AzureTranscriptionClient`) and Responses SSE over HTTP/2 (`TerraResponsesClient`). This document focuses on how **a single plain-text `response.output_text.delta` stream** on the latter connection carries 5 distinct kinds of content.
2. **The 5 kinds of output do not correspond to 5 `StreamItem` cases, and `response.done` does not mean the user’s task is complete**. The parser’s `DesktopCommandSyntax.StreamItem` enum has only 4 cases (`.command` / `.proseLine` / `.patchBlock` / `.error`). Formal visual answers on screen (`ink text1` or `platter` + `label`) are a semantic subset of `.command`. When `response.completed` arrives over the network, the client is often still draining its FIFO queue and applying VFS patches asynchronously.
3. **“Four rendering surfaces” means four distinct responsibilities, not four model streams or exactly four `NSPanel` instances**. Each surface uses multiple nonactivating `NSPanel` instances and leaf-level observable models to separate click-through content from interactive elements. The surfaces keep their data strictly isolated and occupy distinct layers so they never compete for the same visual area.

---

## 1. Why multiplex a single plain-text SSE stream? How do three prompt tiers control the flow?

### 1.1 Transport contract and three protocol layers

Copilot Skydive uses the Azure Foundry Responses API (`POST /openai/v1/responses`) for multimodal inference. `Transport/TerraResponsesClient.swift:1638–1658` constructs a non-speculative request with the following structure:

```json
{
  "model": "gpt-6.1-terra",
  "instructions": "<Tier-1 静态会话契约>",
  "input": "<Tier-2 动态帧头 + 用户语音/文本 + 截图>",
  "stream": true,
  "store": true,
  "prompt_cache_key": "<conversation-key>",
  "previous_response_id": "<健康已提交前缀 ID>",
  "reasoning": { "effort": "none" },
  "max_output_tokens": 1024
}
```

Three protocol layers play distinct roles along this path:

| Protocol layer | Encoding | Responsibility |
|---|---|---|
| **HTTP/2 transport** | SSE byte stream | Reuses a persistent connection to stream network chunks and supports immediate cancellation of an individual stream via `RST_STREAM` |
| **SSE events** | JSON frames | Encapsulates `response.created`, `response.output_text.delta`, `response.output_text.done`, `response.completed`, `response.incomplete`, and `response.failed` |
| **Model content** | Line-oriented plain-text DSL (`reply`) | Interleaves narration, commands drawn from 31 primitives, on-screen visual answers, and VFS memory patches |

```text
data: {"type":"response.output_text.delta","delta":"我来打开"}

data: {"type":"response.output_text.delta","delta":" Teams。\nhotkey spot"}

data: {"type":"response.output_text.delta","delta":"light\nsleep 250\ntext Microsoft Teams\npress enter\n"}
```

**SSE network chunks, LLM tokens, multibyte UTF-8 characters, and DSL lines all have independent boundaries.** The client must make no assumptions about where any chunk ends.

### 1.2 Why move away from JSON function calling with multiple tools?

| Dimension | Conventional JSON tool calling (31 function tools) | Single-stream plain-text line protocol (`CommandFormat.reply`) |
|---|---|---|
| **Time to first visual / first action** | Deserialization and execution must wait until the entire nested JSON argument object is closed | **Partial-line previews** (render narration on the first character and `ink text1` as soon as the colon arrives) + **the first `\n` triggers `CGEvent` dispatch** |
| **Token density and caching** | Every turn carries JSON schemas for 31 tools, verbose keys, and `tool_call_id` | The 31 primitives together require a Tier-1 protocol of only `~8,723 chars`. A single `move 508,527\nclick` step takes just ~12 output tokens, with a steady-state prompt cache hit rate of **90%+** |
| **Frequent small batches of actions** | Often falls back to 1 tool per turn or runs into limits imposed by the tool batching format | Natively supports successive small batches (e.g., `hotkey spotlight` → `sleep 250` → `text` → `press enter` or repeated arrow keys) |
| **Interleaving different types of content** | Requires repeatedly splitting output across channels such as `content` and `tool_calls` | **Seamless interleaving in a single stream**: narration, OS control, desktop annotations, and VFS memory patches share the same output stream |
| **Structural validation and compatibility** | The schema enforces strict constraints on the server | The client handles strict syntax validation and Tier-3 correction. The code also retains support for both `.appAction` and `skydive_v1` JSON formats (`SkydiveSystemPrompt.swift:68–72, 210–217`, `DesktopCommandSyntax.swift:2205–2217`). Even in a `reply` stream, a valid single line of JSON can parse into the same internal `Command` type |

### 1.3 How three prompt tiers control the stream (`Skydive/SkydiveSystemPrompt.swift`)

**The prompt constrains what the model should produce. The client decides what it can preview or execute and which output can end the task.**

| Tier | Source entry points and line numbers | Lifetime and caching | Flow control |
|---|---|---|---|
| **Tier-1 static session contract** | `buildSessionPrompt(_:)`<br/>`SkydiveSystemPrompt.swift:153–334` | The prefix stays stable throughout the session. It reloads only when display geometry, the cursor speed preset, user instructions, or the cold-start `<user_memory>` snapshot changes. **Routine screenshot changes never call `setInstructions`**, keeping the Azure prompt cache hit rate at 90%+ | Defines the 31 canonical primitives, the `Output contract (reply)` (`:195–208`), a uniform coordinate system in which 100% of coordinates use screenshot pixels, font size conversion via `display_points_per_pixel`, rules for batching and yielding at boundaries (no hardcoded app names or arbitrary step counts), the explicit `stop`/`hangup` termination contract, and the `*** Begin Patch` syntax for VFS patches |
| **Tier-2 dynamic header for each turn** | `buildTurnHeader(_:)`<br/>`SkydiveSystemPrompt.swift:338–429`<br/>`DesktopSession.swift:4350` | Assembled dynamically in `input` for each user request or continuation, leaving the static Tier-1 prefix intact | Supplies `Date` / `Time` / `Monotonic time` / `Frame time`, `Input: voice \| text`, `Picture` dimensions, `Composer rect`, `Round-trip time`, `Held inputs`, `Interrupted prior turn executed`, `Confirmed commands`, incremental `[Memory updated]` notifications, and a `Focused UI` accessibility (AX) summary. **PR #66 added (`:391–394`)**: `Active canvases (hidden from screenshot; draw inside bounds)` and a reminder to bind commands explicitly with `canvas <id>` |
| **Tier-3 error-triggered correction** | `errorUsageHint(for:)`<br/>`SkydiveSystemPrompt.swift:433–435`<br/>`DesktopSession.swift:3266–3273, 4431–4435` | **No token overhead during normal operation**: appends `Command errors:` only on a parsing or execution failure | Includes `DesktopControlError.errorDescription` (a precise `"Use ..."` usage hint) in the next turn’s input so the model can correct the specific error without embedding an entire error manual in the static prompt |

> **Why must Tier-2 report the current `Composer rect` and `Active canvases` dynamically?**
> When building the ScreenCaptureKit content filter, `Capture/ScreenCapture.swift:871–873` excludes Copilot Skydive’s own windows so the HUD and canvases do not obscure the model’s view. Because these overlays are invisible in the input screenshot, the client must explicitly pass each active canvas’s ID, title, focus state, and pixel bounds in the Tier-2 header and remind the model to bind vector shapes, `platter`, and `label` explicitly with `canvas <id>` (`SkydiveSystemPrompt.swift:391–394`, PR #66).

---

## 2. The 5 kinds of payloads the LLM can interleave in one SSE stream

`DesktopControl/DesktopCommandSyntax.swift:2088–2093` defines the 4 `StreamItem` cases committed on a newline. Together with the pre-newline `PartialLinePreview` (`:1833–1837`), they handle the **5 kinds of semantic payloads** the LLM can interleave in a single text stream:

```swift
public enum PartialLinePreview: Equatable, Sendable {
    case none
    case inkText1(PartialInkText1Preview)
    case prose(String)
}

public enum StreamItem: Equatable, Sendable {
    case command(SkydiveAppEvent.Command)
    case proseLine(String)
    case patchBlock(String)
    case error(line: String, error: DesktopControlError)
}
```

### 2.1 The five kinds of semantic payloads at a glance

| # | Semantic category | Wire format examples | Parser output (`DesktopCommandSyntax.swift`) | Downstream routing and implications for completion |
|---|---|---|---|---|
| **1** | **Executable commands (31 canonical primitives)** | `move 640,90`<br/>`click`<br/>`hotkey spotlight`<br/>`canvas open title "一朵花" 270,80,790,530`<br/>`stop` / `hangup` | Emits `StreamItem.command(Command)` (`:2089, 2224`) on a newline. Supports the compact forms `moveX,Y` / `scrollDY` / `sleepMS`, the alias `clear` (`annotations.clear`), and 11 Ink tool verbs that can be used directly | Queued for execution in `pendingCommands`, a FIFO with a single consumer. Commands send real OS input, manipulate desktop vectors or canvases, or control turn termination |
| **2** | **Natural-language narration of progress (prose)** | `我来打开 Teams 并给你自己发消息。` (“I’ll open Teams and send you a message in your own chat.”)<br/>`Checking the window.` | Emits `PartialLinePreview.prose(String)` (`:1836, 1962`) before the newline and `StreamItem.proseLine(String)` (`:2090, 2243`) on the newline | **Routes only to surface 2 (the narration capsule at the bottom, which fades out automatically)**. Since PR #65, narration must **never** appear in the top status capsule (surface 1). It **does not count as formal evidence of task completion** (PR #66) |
| **3** | **Formal visual answers on screen** | `ink text1 white 10 600,560:已给你自己发送“晚上好”。` (“I sent ‘Good evening’ to your own chat.”)<br/>or a multi-item card using `platter` + `label` | For `ink text1`, emits `PartialLinePreview.inkText1` (`:1835, 1858–1893`) as soon as the colon arrives, then reuses the same `UUID` to commit it as `StreamItem.command(.ink)` on a newline. `platter`/`label` also produce `.command` | Routes to **surface 3 (desktop ink and glass backplates)**. Nonempty `ink text1` or `label` content goes into `visualReplyTexts` and sets `currentTurnHasFormalVisualAnswer = true` (`platter` alone produces no `visualReplyTexts`) |
| **4** | **VFS patch blocks for long-term memory** | `*** Begin Patch`<br/>`*** Add File: preferences.md`<br/>`+...`<br/>`*** End Patch` | The state machine collects the entire block into `StreamItem.patchBlock(String)` (`:2091, 2182–2201`). It never reaches the command FIFO or the narration capsule | Routes through the asynchronous `applyVFSPatchBlock` (`DesktopSession.swift:3324–3362`) → `ApplyPatchProcessor.validateVFSPath` (`Memory/ApplyPatchProcessor.swift:78–99`) for a sandboxed disk write, then joins the other work at the `finalizeCurrentResponse` barrier |
| **5** | **Joined narration and commands, and lines with parse errors** | Joined: `给你画一朵花。canvas open title "一朵花" 270,80,790,530`<br/>Decorated: `` `hotkey spotlight` `` / `- move 500,300`<br/>Invalid: `click 500,300` | `unwrapDecoratedCommandCandidate` (`:2229, 2255`) strips formatting. `splitInlineProseAndCommand` (`:236–295, 2237`) splits the line losslessly into `[.proseLine, .command]`. Invalid commands produce `StreamItem.error` (`:2092, 2246`) | Joined lines are routed to both destinations without losing content. Errors are recorded in `errorDiagnostics` and `wire.parse_error`, automatically triggering continuation and Tier-3 correction |

### 2.2 Quick reference for all 31 canonical primitives (`Skydive/SkydiveAppEvent.swift:10–52`)

| Category | Count | Canonical commands (`SkydiveAppEvent.Command.Kind`) |
|---|---:|---|
| Pointer / Mouse | 4 | `move`, `click`, `scroll`, `angle` |
| Keyboard / Text | 5 | `press`, `hold`, `release`, `text`, `hotkey` (supports 34 macOS Symbolic HotKeys) |
| Timing / Review / Control | 6 | `sleep` (supports `hard`), `confirm`, `confirm.cancel`, `inspect`, `stop`, `hangup` |
| Vector & Glass Annotations | 10 | `box`, `rect`, `fill`, `line`, `circle`, `arc`, `polyline`, `platter`, `label`, `annotations.clear` (alias `clear`) |
| Canvas & Ink | 3 | `canvas` (7 operations: `open`/`close`/`focus`/`clear`/`move`/`resize`/`rename`), `canvas.list`, `ink` (11 tools: `pen`..`pen7`/`bg`/`eraser`/`selection`/`text1`) |
| Task Lifecycle | 3 | `task.activate`, `task.dismiss`, `task.finish` |
| **Total** | **31** | The 27 legacy or compound verbs listed in `retiredLegacyVerbs` are explicitly rejected. English sentences in title case (e.g., `"Click the button below."`) remain `.prose` |

### 2.3 Interleaving all five types on one stream and enforcing the VFS sandbox

A single valid response can contain narration, a memory patch, vector graphics, a visual answer, and a terminator. Here the agent says it will remember the preference and mark it on screen, records the preference for key conclusions in Simplified Chinese, and confirms “I’ve remembered your preference”:

```text
我会记住这个偏好，并在屏幕上标出来。
*** Begin Patch
*** Add File: preferences.md
+- 用户偏好：重要结论使用简体中文。
*** End Patch
circle 530,305,75 cyan width 4
ink text1 white 12 460,410:已记住你的偏好。
stop
```

- **Demultiplexing during parsing**: The parser emits, in order, `.proseLine` (→ surface 2) → `.patchBlock` (→ separate asynchronous `pendingVFSPatchTasks`) → `.command(.circle)` (→ FIFO → surface 3) → `.command(.ink)` (→ the FIFO barrier holds the preview triggered by the colon until earlier commands finish, then streams it to surface 3) → `.command(.stop)` (→ locks on enqueue).
- **VFS path allowlist** (`Memory/ApplyPatchProcessor.swift:78–99`): The only permitted paths are `notes.md`, `memory.md`, `preferences.md`, and `task<N>/notes.md`. The validator strictly blocks absolute paths, `/`, `~`, `..`, and `\`.
- **Concurrency and transaction boundaries**: VFS patches and the desktop command FIFO **run concurrently without sharing a queue**, but `finalizeCurrentResponse` (`DesktopSession.swift:3883–3891`) waits for `commandRunnerTask` and all `pendingVFSPatchTasks` to finish before deciding whether to continue.

---

## 3. Transport and generation isolation (no cross-talk, no reordering, millisecond emergency stops)

### 3.1 Complete path from the underlying byte stream to demultiplexing in the session

```mermaid
flowchart TD
    ASR_WS["Azure Voice Live v1 ASR<br/>(WebSocket)"] --> AZ["AzureTranscriptionClient"]
    LLM_SSE["Azure Foundry Responses API<br/>(HTTP/2 SSE)"] --> SSE["L0: TerraSSEParser<br/>(byteBuffer assembles UTF-8 frames across packets)"]
    SSE --> TRC["TerraResponsesClient (actor)<br/>activeStreamGeneration · Speculative · 429 chain protection"]
    AZ --> VDT["TerraVoiceDirectTransport<br/>AsyncStream&lt;ChildEvent&gt; single event pump"]
    TRC --> VDT
    VDT -->|"(RealtimeEvent, responseGeneration: UInt64?)"| DS["DesktopSession (@MainActor)<br/>handleRealtimeEvent(:responseGeneration:)"]
    DS --> GATE{"Generation gate &amp; speculative replay gate<br/>gen == activeResponseGeneration?"}
    GATE -->|"Response event from an older generation"| DROP["Discard silently"]
    GATE -->|"During replay after speculative promotion"| DEF["Buffer in deferredPostPromoteEvents<br/>Flush in order after replay"]
    GATE -->|"Current active response / voice event"| PARSER["L1: ReplyStreamParser<br/>feed(delta) + currentPartialPreview()"]
    PARSER -->|"Preview before newline"| PRE["PartialLinePreview<br/>.prose / .inkText1"]
    PARSER -->|"Commit on newline"| ITEM["StreamItem<br/>.command / .proseLine / .patchBlock / .error"]
    ITEM -->|"command"| FIFO["pendingCommands FIFO<br/>+ terminationQueued lock"]
    ITEM -->|"patchBlock"| VFS["pendingVFSPatchTasks<br/>(ApplyPatchProcessor runs asynchronously in parallel)"]
    ITEM -->|"error"| DIAG["errorDiagnostics → Tier-3"]
    FIFO --> FIN["finalizeCurrentResponse join barrier"]
    VFS --> FIN
    DIAG --> FIN
    FIN --> CONT{"8-stage shouldContinueAfterResponse()"}
    CONT -->|"true"| NEXT["Fresh screenshot + Tier-2 header → continue"]
    CONT -->|"false"| END["completeActiveTurn() finishes the turn"]
```

### 3.2 Byte-level UTF-8 framing and duplicate prevention in event mapping

1. **Reassembling UTF-8 across packets without corruption** (`Transport/TerraResponsesClient.swift:469–541`): `TerraSSEParser` keeps a raw `[UInt8]` buffer named `byteBuffer`, scans byte by byte for LF / CR / CRLF, and decodes UTF-8 only at complete line boundaries. It automatically strips the UTF-8 BOM from the first line and ignores `:` heartbeat comments. As a result, a 3-byte Chinese character or a 4-byte emoji split across TCP packets never turns into `U+FFFD`.
2. **Unified event pump** (`Transport/RealtimeTransport.swift:61–85`, `Transport/TerraVoiceDirectTransport.swift:13, 837, 947`): `TerraVoiceDirectTransport` consumes events from both ASR and the LLM through a single `AsyncStream<ChildEvent>`. ASR uses two internal buffers (`confirmedPrefix + provisionalSuffix`) to handle `delta`/`intermediate`/`completed`, while LLM events pass `responseGeneration: UInt64?` through unchanged.
3. **Two key rules prevent duplicate execution and false reports of success**:
   - **Preventing duplicate execution** (`DesktopSession.swift:2971–2999`): Receipt of any `.assistantTextDelta` sets `replyState.receivedTextDelta = true`. A subsequent `.assistantTextDone(fullText)` only records the full text and **never feeds it back into `ReplyStreamParser`** (the full text serves as a fallback only if no delta arrived).
   - **`[DONE]` does not mean the task succeeded** (`TerraResponsesClient.swift:2784, 3294, 3461–3525`): The stream reader tracks `turnReceivedTerminalEvent`. If none of `response.completed` / `response.incomplete` / `response.failed` has arrived by the time the reader encounters `[DONE]` or EOF, it immediately treats the stream as abnormally interrupted. This prevents a truncated stream from being mistaken for task completion.

### 3.3 Five safeguards for concurrency and generation isolation

#### Safeguard 1: Four ownership identifiers and a monotonic `responseGeneration` fence
The client maintains 4 independent ownership identifiers at different levels of granularity (plus `commandRunnerTaskID` / `finalizeResponseTaskID` to prevent an old task’s `defer` from inadvertently clearing the active task):

| Ownership identifier | Scope | What it isolates |
|---|---|---|
| `turnEpoch` | An entire user task initiated by voice or text | Immediately invalidates any `sleep`, screen capture, or continuation from the previous execution when the user barges in or presses Esc |
| `responseGeneration` (`UInt64`) | A single `/openai/v1/responses` request | Prevents late HTTP/2 SSE events from an older stream from affecting the new response |
| `utteranceID` / `itemID` | A single ASR utterance | Keeps late partial or final transcripts of a canceled or stopped utterance out of the next one |
| `streamingInkTextID` (`UUID`) | A single streaming `ink text1` capsule | Keeps the preview in place from the colon until the newline commits the text, without restarting the entrance animation |

Before sending the request, `TerraResponsesClient.reserveResponseGeneration()` (`TerraResponsesClient.swift:1717`) reserves a strictly increasing `UInt64` value and stores it in `activeStreamGeneration` (`:1086, 2386, 2956`) and `DesktopSession.activeResponseGeneration` (`DesktopSession.swift:1622–1623`). `DesktopSession.handleRealtimeEvent(_:responseGeneration:)` (`:2614–2652`) applies the following mandatory check to 6 kinds of response events (`.responseCreated` / `.assistantTextDelta` / `.assistantTextDone` / `.responseDone` / `.responseIncomplete` / `.error`):

```swift
guard hasActiveTurn, gen == activeResponseGeneration else { return }
```

- **Background ASR errors never cancel the wrong turn (PR #65)**: Transcription errors from `TerraVoiceDirectTransport` carry no `responseGeneration` (`nil`) and have the prefix `Transcription error:` (`RealtimeTransport.swift:75`). They go to a dedicated handler, `handleTranscriptionError(_:)` (`DesktopSession.swift:3022`), and never interrupt the active LLM or desktop turn.
- **Scope of the guarantee**: `responseGeneration` **keeps events associated with their own response**. Within a generation, the transport’s single-consumer event pump preserves arrival order. The code has no additional buffer at the `@MainActor` entry point to reorder individual deltas by sequence number.

#### Safeguard 2: TTFT-4 speculative buffering → atomic promotion → ordered replay of `deferredPostPromoteEvents`

When the user pauses briefly at the end of an utterance (the partial transcript has been stable for ≥160ms and no task is active), the client starts speculative inference early on an isolated value copy of `TerraConversationWindow`. **The model gets a head start on computation but never gets early permission to act on the desktop.**

```mermaid
sequenceDiagram
    participant ASR as MAI Transcribe 2
    participant DS as DesktopSession
    participant TRC as TerraResponsesClient
    participant PARSER as ReplyStreamParser

    ASR->>DS: stablePartialTranscript
    DS->>TRC: startSpeculativeResponse (value copy of conversationWindow)
    Note over TRC: Isolated bufferedDeltas, 0 side effects, no changes to the active chain
    ASR->>DS: userTranscript (Final)
    alt All strict checks pass (PID / WindowID / DisplayID / memoryRev / strictKey / stateVersion)
        DS->>DS: isReplayingPromotedSpeculative = true
        DS->>TRC: promoteSpeculativeResponse(id:)
        Note over DS: Buffer incoming live SSE events in deferredPostPromoteEvents during replay
        TRC-->>DS: SpeculativePromotionSnapshot (assign active generation)
        DS->>PARSER: Replay responseCreated + bufferedDeltas (+ terminal event) in order
        DS->>DS: isReplayingPromotedSpeculative = false, flush deferredPostPromoteEvents in order
        TRC-->>DS: Forward subsequent live deltas directly to the parser
    else A check fails (e.g., text_mismatch)
        DS->>TRC: discardSpeculativeResponse(id:) (RST_STREAM, 0 changes to the active chain)
        DS->>TRC: Send non-speculative request for the final transcript (new generation)
    end
```

Key implementation sites: `DesktopSession.swift:377–378, 2439–2455, 2597–2623`, `TerraResponsesClient.swift:2506–2649`. If a new utterance interrupts promotion, `cancelPromotedSpeculativeResponse(id:)` (`TerraResponsesClient.swift:2642`) scopes cancellation strictly to the matching `UUID` so it never cancels the turn that just took over.

#### Safeguard 3: PR #66 blocks further stream items as soon as `.stop` / `.hangup` enters the queue (two-phase `terminationQueued` lock)

`DesktopSession.swift:515–520` defines two phases of termination:

```swift
var stoppedByControlCommand = false
var hungUpByControlCommand = false
var terminationQueued = false
var hasTerminatedByControlCommand: Bool {
    stoppedByControlCommand || hungUpByControlCommand
}
var isLockedAgainstFurtherStreamItems: Bool {
    hasTerminatedByControlCommand || terminationQueued
}
```

| Phase | Trigger | Accept new `StreamItem` / `PartialPreview`? | Keep executing commands already in the FIFO? |
|---|---|---|---|
| **Normal operation** | Default | Yes | Yes |
| **Phase 1 · Lock on enqueue** (`terminationQueued = true`) | As soon as `enqueueParsedCommand` (`DesktopSession.swift:3377–3379`) queues `.stop`/`.hangup` | **No** — immediately blocks all trailing commands, `.patchBlock`, `.proseLine`, `.error`, and streaming previews in the same delta and all subsequent deltas (`:3097–3100, 3207–3274`) | **Yes** — all valid commands ahead of `.stop` (e.g., `move` → `click` → `ink text1`) run to completion |
| **Phase 2 · Lock on execution** (`stoppedByControlCommand` / `hungUpByControlCommand = true`) | `drainPendingCommands` (`:3597–3608`) actually executes `.stop`/`.hangup` | **No** | **No** — immediately clears the queue and exits the runner |

> **Three distinct meanings of “stop”**: When the model issues `stop`, the current task is complete and the client keeps listening for speech. When it issues `hangup`, the task ends and the voice session closes. When the user clicks **Stop** in the top status capsule, `stopAll()` (`DesktopSession.swift:1384`) cancels in-flight tasks, stops recording, and returns the capsule to Idle. A model-issued `stop` does not forcibly disconnect the SSE stream. The client still receives the terminal network event and records `terra.usage` for accounting, but it never consumes any executable content that follows the command.

#### Safeguard 4: Safely discarding a truncated final line on `response.incomplete`

When a response reaches `max_output_tokens` (default `1024`) or a network issue occurs, and the response ends with `response.incomplete`, `finalizeCurrentResponse(incomplete: true)` (`DesktopSession.swift:3847–3857`) does **not** call `parser.finish()`. Instead, it:
1. Immediately cancels any `ink text1` preview still streaming (`cancelActiveStreamingInkTextPreviewIfAny()`).
2. Calls `replyState.parser.discardIncompleteTrailingBuffer()` (`DesktopCommandSyntax.swift:2160–2177`) to clear the unterminated `lineBuffer` and any unclosed `patchLines`. This prevents a truncated `click right` from being executed as `click`.
3. Applies the `telemetry.keepText` redaction policy and writes a `response.incomplete_trailing_discarded` audit entry. The client retains and executes all complete commands that ended in a newline before truncation.

#### Safeguard 5: Rollback to protect the response chain on 429 (PR #62) and emergency stops via `turnEpoch`

- **Protecting the chain on 429 / `rate_limit_exceeded`** (`Transport/TerraRateLimitGate.swift:3–22`, `TerraResponsesClient.swift:1142, 1538–1558`): When rate limiting takes effect, the client pauses speculative inference, warmup, and memory consolidation for 35–120s. It restores `prePrunePrefix` to roll back only the failed in-flight input items, preserving the valid `lastServerResponseID` and the Azure prompt cache prefix in full.
- **Emergency stops in milliseconds** (`DesktopSession.swift:1384–1488`): The client advances `turnEpoch` (taking `<5 ms` to wake all `sleep` / `sleep hard` calls), atomically releases all held keys, mouse buttons, and modifiers in reverse order, and calls `cancelResponse()` to advance `activeStreamGeneration` and send an HTTP/2 `RST_STREAM`. One limitation is critical: **cancellation can only prevent actions that have not happened yet. It cannot automatically undo real clicks or keystrokes already delivered to macOS.** The client later tells the model which actions actually ran via `Interrupted prior turn executed` in the Tier-2 header.

---

## 4. Two-level streaming parser and execution pipeline (separate permissions to preview and execute)

For each nonempty SSE `delta`, `DesktopSession.consumeAssistantDelta(_:)` (`DesktopSession.swift:3068–3073`) drives both levels of parsing in succession:

```swift
private func consumeAssistantDelta(_ delta: String) {
    guard !delta.isEmpty else { return }
    let items = replyState.parser.feed(delta)       // Level 2：遇 \n 固化提交 StreamItem
    handleParsedStreamItems(items)
    updatePartialLineStreamingPreview()              // Level 1：换行前零副作用安全预览
}
```

### 4.1 Level 1 · Partial-line previews before a newline (`currentPartialPreview()` → `classifyPartialLine()`)

The implementation is in `DesktopCommandSyntax.swift:1833–1963, 2115`. Before a newline, the parser allows only two types of **100% unambiguous** visual content on screen. It silently buffers everything else (`.none`) so raw commands never flash in the UI:

| Example `lineBuffer` before a newline | `PartialLinePreview` result | Decision rule and safety rationale |
|---|---|---|
| `mo` / `sl` / `ink` / `Opening` | `.none` | No whitespace has yet delimited the first ASCII word, so the parser waits to resolve the ambiguity before displaying anything |
| `move 500,` / `sleep 1000` / `ink pen down` | `.none` | The first word matches `allNonProseFirstTokens` (31 canonical verbs + `clear` + 11 ink verbs + 27 retired verbs), a compact command prefix, or a dotted namespace |
| `*** Begin Pat` / `` ``` `` / `{"command":` / `- move` / `1. press` | `.none` | The first character is `*` / `` ` `` / `{` / `-` / `•` or an ASCII digit. This prevents patches, code fences, JSON, or commands in lists from flashing on screen |
| `我来打开` / `Opening Teams` | `.prose(...)` | An initial CJK or full-width character identifies narration, or the parser has established that an ASCII sentence does not start with a command verb |
| `给你画一朵花。canv` | `.prose("给你画一朵花。")` | `stripTrailingAmbiguousInlineCommand` (`:1992–2041`) conservatively holds back a possible command prefix appended to the line or an unclosed quotation at the end |
| `ink text1 white 10 600,560` | `.none` | The colon `:` has not arrived, so the anchor and parameter header are not yet final |
| `ink text1 white 10 600,560:` | `.inkText1` (empty body) | `parsePartialInkText1` (`:1858–1893`) validates the color, font size, and coordinates and confirms that the colon has arrived. The client immediately allocates a `UUID` and starts the **265ms entrance animation**, which runs while the model generates the rest of the SSE text |
| `ink text1 white 10 600,560:已给你` | `.inkText1` (incremental body) | Reuses the same `streamingInkTextID` to update the text incrementally in place without ever restarting the entrance animation |

**Preserving identity and restoring state on cancellation**: `DesktopSession.swift:3105–3135, 3232–3259` works with `DesktopControl/InkTracking.swift:817–883` to provide three guarantees: (1) When a streaming preview starts, the client saves any existing committed labels whose bounds overlap the preview and automatically restores them if the preview is interrupted or truncated. (2) When a newline finalizes the text, `handleParsedStreamItems` hands the same `matchedStreamingID` to the committed `.ink` command for a seamless transition. (3) If the user dismisses the capsule while text is still streaming, the client sets `dismissedStreamingText1 = true` (`:3233–3237`) so the committed command cannot reopen the capsule when it arrives.

### 4.2 Level 2 · Committing on a newline and splitting inline narration from commands (`feed(_:)`)

`ReplyStreamParser.processCompletedLine(_:)` (`DesktopCommandSyntax.swift:2178–2255`) processes each completed line in strict priority order:

1. **Markdown code fences**: On `` ``` ``, toggle `insideCodeFence` and discard the fence line.
2. **VFS patch state machine**: Start collecting lines at `*** Begin Patch`. At `*** End Patch`, assemble the block and emit `.patchBlock`.
3. **Single-line JSON `appAction` compatibility** (`:2205–2217`): If the line starts with `{`, ends with `}`, and contains `"command"`/`"kind"`/`"type"`, use `parseAppActionObject`.
4. **Standard parsing of the 31 primitives** (`parseReplyLine`): On success, emit `.command` immediately.
5. **Stripping formatting added by models with low reasoning effort** (`unwrapDecoratedCommandCandidate`, `:2229, 2255`): Strip a list prefix (`- ` / `1. `) or inline backticks (`` `...` ``) and emit `.command` only if the result passes strict parsing as a valid command.
6. **Splitting inline narration from a command** (`splitInlineProseAndCommand`, `:236–295, 2237`): In a common real-world failure, the model omits a newline and joins narration and a command on the same line (e.g., Issue #64: `"给你画一朵花。canvas open title \"一朵花\" 270,80,790,530"`). Scan for candidate boundaries at CJK or ASCII sentence-ending punctuation, clause punctuation, or whitespace following a CJK character. Split the line without losing content **only if the suffix starts with a valid lowercase ASCII verb and the entire suffix passes `parseCommandLine` validation** (with additional syntax checks for `text` / `stop` / `canvas` to avoid incorrectly splitting ordinary English sentences). Emit `[.proseLine, .command]` to the two destinations.
7. **Fallback**: Emit `.proseLine` for any remaining valid line that does not begin with a command verb and `.error(line:error:)` for commands with invalid arguments.

### 4.3 Why is the `canStreamInkText1PreviewNow()` FIFO execution barrier necessary?

Suppose the model emits these lines in succession in a single response, with the final line reading “This is the new answer”:

```text
clear
ink text1 white 12 400,200:这是新的答案
```

If `clear` has just entered the queue and has not finished executing, the client risks erasing the freshly streamed answer by rendering the `ink text1` on the second line too early: `clear` may run just a millisecond later. Similarly, if a preceding `click` or `canvas open` is changing the foreground window or canvas coordinates, rendering too early can place the text in the wrong location or bind it to the wrong PID.

To prevent this, `DesktopSession.canStreamInkText1PreviewNow()` (`DesktopSession.swift:3081–3095`) enforces a strict **FIFO preview barrier**:
- If `abortedBatchOnError` or `isLockedAgainstFurtherStreamItems` is true, previews are disabled.
- If the command currently executing (`replyState.executingCommandKind`) or any entry in `pendingCommands` is one of **`.ink` / `.annotationsClear` / `.canvas` / `.stop` / `.hangup` or the 12 `observationRequiringCommands`**, defer the `ink text1` preview.
- As soon as the queue drains, `drainPendingCommands` (`DesktopSession.swift:3686–3695`) automatically resets the execution state with `executingCommandKind = nil` and immediately calls `updatePartialLineStreamingPreview()` again before returning. The deferred `ink text1` can then expand at once, in strict FIFO order.

### 4.4 Single-consumer FIFO, fail-fast behavior, and `RapidPressBurstWatchdog`

- **Serial queue with one consumer** (`DesktopSession.swift:3364–3465`): `enqueueParsedCommand` appends `(rawLine, command, streamingInkTextID)` to `pendingCommands`. A single `commandRunnerTask` consumes the entries in order, subject to `defaultMaxCommandsPerBatch = 100` (`:111`) and `defaultMaxContinuationTurns = 60` (`:110`, with `0` meaning unlimited). The runner releases Composer focus before each keyboard command sent to the OS and checks that the `com.apple.campo` window is centered after the Spotlight hotkey.
- **Fail-fast behavior and error classification** (`DesktopSession.swift:3261–3274, 3671–3681`):
  - **Execution errors**: If any command throws, the runner sets `abortedBatchOnError = true`, immediately discards the remaining queued commands, cancels the streaming `ink text1` preview, and records diagnostics in `errorDiagnostics`. This prevents blind clicks in an unknown UI state but **does not** roll back VFS patches already running independently in parallel.
  - **Parse errors**: The parser records a syntax error on a single line in `.error` and `errorDiagnostics` to guide Tier-3 recovery on the next turn. This does not necessarily abort valid commands already queued earlier in the same batch.
- **`RapidPressBurstWatchdog`** (`Skydive/RapidPressBurstWatchdog.swift:11–21`, `DesktopSession.swift:3439–3447`): For bursts of `>= 3` consecutive `press` commands without modifiers (e.g., rapid arrow key presses), the watchdog provides two local safeguards. **Tier 1**: Abort immediately if the foreground app PID changes. **Tier 2**: On a 32×20 luminance thumbnail divided into 4×4 blocks, if `2` consecutive checks report a maximum block MAD below `3.5` (including a `95ms` timeout when `SCStream` has no new `sequence`; at 60 Hz this allows for 5 vsync intervals of frame jitter, or `83.3ms`), trigger `rapid_press_burst.aborted`, discard the remaining keystrokes, and pass the diagnostics to the next turn for a fresh observation.

### 4.5 PR #66 · The 8-level continuation decision in the pure function `shouldContinueAfterResponse()`

When the SSE stream delivers `response.completed` or `response.incomplete`, `finalizeCurrentResponse` (`DesktopSession.swift:3847–3925`) proceeds in this order: **finalize or discard the parser’s trailing line → persist `assistant.raw_wire` / `assistant.reply` to disk → `await commandRunnerTask` → `await pendingVFSPatchTasks` → validate `turnEpoch` → call the pure function `shouldContinueAfterResponse(...)`**.

The implementation at `DesktopSession.swift:3950–4027` evaluates the rules in strict priority order from top to bottom and returns on the first match:

| Priority | Condition in the source (`DesktopSession.swift:3959–3989`) | Return value | Rationale |
|---:|---|:---:|---|
| **1** | `stoppedByControlCommand \|\| hungUpByControlCommand` | **`false`** | The model explicitly ended the turn. Finish immediately. |
| **2** | `!errorDiagnostics.isEmpty` | **`true`** | A parse or execution error occurred, or the watchdog tripped. Continue with Tier-3 diagnostics so the model can recover. |
| **3** | Contains any of the `observationRequiringCommands` (12 external observation/input primitives: `move`/`click`/`scroll`/`press`/`hold`/`release`/`text`/`hotkey`/`sleep`/`confirm`/`inspect`/`canvas.list`, `:131–133`) | **`true`** | The external desktop state may have changed. Capture a fresh screenshot for feedback. (For a batch containing only `sleep`, if the app, window, and geometry are unchanged and block MAD is `< 2.0`, the client can send just the text `[Screen unchanged after sleep]` to avoid a redundant screenshot.) |
| **4** | `executedCommands.isEmpty` (0 commands) | **`false`** | A natural language reply alone needs no continuation. |
| **5** | Contains `.taskFinish` | **`hasActiveTask`** | Continue if the task stack has automatically activated the next subtask; otherwise finish. |
| **6** | `hasActiveInkTool \|\| hasUnclosedInkGesture` (`down`/`hold`/`move` without a matching `up`/`lift`) → **`true`**; if all commands are `canvas close` → **`false`** | **`true` / `false`** | Continue to finish an open ink gesture. If the only cleanup is closing canvases, finish immediately. |
| **7** | `!visualReplyTexts.isEmpty` (a nonempty `ink text1` or `label` serves as a formal visual answer) | **Whether a preparatory command follows the answer** | Only if **the last formal visual answer** is followed by a command matching `isNonTerminalPrepCommand` (`canvas open/clear/focus/move/resize/rename`, `annotations.clear`, `task.activate/dismiss`, `angle`, `confirm.cancel`, `ink bg/eraser/selection`, or an unclosed `pen`) does the function return `true`. Otherwise it returns `false` to avoid an unnecessary RTT. |
| **8** | Other local, canvas, or drawing commands without a terminating `stop` (fallback `return true`) | **`true`** | **Core fix in PR #66**: Removes the implicit assumption that any prose means the task is complete. Outputs such as `给你画一朵花。canvas open ...` or a lone `platter` / `clear` require another turn to continue drawing, even when accompanied by narration. |

**Typical decisions at a glance**:

| Actual output this turn | Matching rule | Continue? |
|---|---|:---:|
| Narration only (0 commands) | Rule 4 | No |
| `旁白 + canvas open` (narration followed by a command to open a canvas, as in Issue #64) | **Rule 8 (fixed in PR #66)** | **Yes** |
| `canvas close` | Rule 6 | No |
| `旁白 + clear` (narration followed by a clear command) / `platter` alone | Rule 8 | Yes |
| `ink text1 ...:答案` (a text answer) / `platter + label` | Rule 7 (no trailing preparatory command) | No |
| `ink text1 ...:答案` (a text answer) + `canvas open` | Rule 7 (trailing preparatory command) | Yes |
| `click` + `ink text1` (no `stop`) | Rule 3 | Yes |
| `click` + `ink text1` + `stop` | Rule 1 | No |

---

## 5. Client architecture: demultiplexing to four rendering surfaces (as of PR #65 + PR #66)

Demultiplexing takes place in the state projection layer of `DesktopSession` and `DesktopOverlayProjector`, not in the window compositing layer. Each of the four rendering surfaces subscribes to a strictly isolated data model and has its own AppKit window hierarchy:

```mermaid
flowchart TB
    SSE["Single SSE text stream<br/>(ReplyStreamParser)"] --> DS["DesktopSession<br/>(sole event arbiter)"]
    AUDIO["Silero VAD / Smart-Turn<br/>MAI ASR / AudioMeterModel"] --> DS

    DS -->|"SkydiveHUDMode · isMuted<br/>blossomStatus.taskTitle (command verbs only)<br/>AudioMeterModel (60Hz updates isolated at the leaf)"| S1["Surface 1 · 6-petal Metal blossom + minimal status capsule at the top<br/>ComposerPanel (.floating · .stationary)<br/>Never consumes prose narration"]
    DS -->|"publishProseNarration<br/>streamingAnswerIsProse · Revision · InterruptNonce"| S2["Surface 2 · Auto-fading narration capsule at the bottom<br/>NarrationCapsulePanel (.floating · always click-through)<br/>Progress narration only · two exit modes: 67ms/220ms"]
    DS -->|"InkLayer · DesktopDrawingOverlay<br/>DesktopCanvasWindows → DesktopOverlayProjector"| S3["Surface 3 · Desktop ink / vectors / glass platters / standalone canvases<br/>InkOverlayPanel · Canvas (.floating-1) · Platter (.floating-2)<br/>Formal visual answers · cross-display migration · visibility by PID"]
    DS -->|"agentCursor* · clickRipples<br/>Voice start/stop and interruption events"| S4["Surface 4 · Independent agent cursor + Aurora rings + sound cues<br/>AgentCursorPanel (.screenSaver)<br/>Aurora (drawn on InkOverlay) · VoiceCueSoundPlayer (WAV)"]

    S1 -->|"Stop / Unmute clicks"| DS
    S3 -->|"UI drag / clear / close callbacks<br/>(update canonical models first, then project one way)"| CANON["Canonical Models<br/>(DrawingOverlay / InkLayer / CanvasWindows)"]
    CANON --> S3

    DS -->|"patchBlock"| VFS["VFSMemoryStore (no visible surface)"]
    DS -->|"VirtualInput.performOffMain"| OS["macOS HID / CGEvent"]
```

### Responsibilities, data sources, and isolation across the four surfaces

| Rendering surface | Core modules and source locations | Window levels (`NSWindow.Level`) and Exposé behavior | Exclusive data sources | Excluded content and behavior |
|---|---|---|---|---|
| **Surface 1 · 6-petal blossom + status capsule at the top** | `UI/ComposerPanel.swift`<br/>`UI/BlossomStatusPillModel.swift`<br/>`UI/BlossomMetalSurface.swift`<br/>`UI/ComposerFlightController.swift` | Main, status, and button panels: `.floating`; flight carrier: `.statusBar`. **All use `.stationary`** (unaffected by Show Desktop). Under `XCTest`, `resolveOverlayWindowLevel` lowers them to `desktopWindow - 1`. | `SkydiveHUDMode`, `isMuted`, `AudioMeterModel` (updates isolated at the leaf), `BlossomStatusPillModel.setCommandTaskTitle` | **Must never read `streamingAnswer` / `prose` narration** (fully decoupled in PR #65) or Chinese debug strings from `statusText` |
| **Surface 2 · Auto-fading narration capsule at the bottom** | `UI/NarrationCapsulePanel.swift`<br/>`DesktopControl/NarrationCapsuleController.swift`<br/>`Skydive/DesktopOverlayProjector.swift:509–514` | Main panel: `.floating` with `ignoresMouseEvents = true` permanently. The close button appears on hover in a separate `24×24pt` panel at `.floating + 1`. Uses `.stationary`. | **Consumes only** `state.streamingAnswerIsProse && !trimmed.isEmpty` + `streamingAnswerRevision` + `narrationInterruptEvent` | Must never display raw command lines or mirror a formal `ink text1` visual answer |
| **Surface 3 · Desktop ink / vectors / glass platters / standalone canvases** | `Skydive/DesktopOverlayProjector.swift`<br/>`UI/DesktopCanvasPanel.swift`<br/>`DesktopControl/InkTextPillAnimation.swift`<br/>`DesktopControl/InkTracking.swift` | `InkOverlayPanel` (`.floating`, full-screen and click-through), standalone canvases at `.floating - 1` (`:98`), glass platters at `.floating - 2` (`:462`). All use `.stationary`. | `DesktopDrawingOverlay`, `DesktopCanvasWindows`, `InkLayer` (one-way projection via `DesktopOverlayProjector`) | Does not display the persistent system dictation state or the progress narration shown at the bottom |
| **Surface 4 · Agent cursor + Aurora rings + sound cues** | `Skydive/AgentCursorView.swift`<br/>`UI/AuroraClickEffectView.swift`<br/>`UI/InkOverlayViews.swift:41–56`<br/>`Audio/VoiceCueSoundPlayer.swift` | `AgentCursorPanel` uses the highest level, `.screenSaver` (`:174`), is always click-through, and uses `.stationary`. Aurora rings are drawn on `InkOverlayPanel`. Sound cues have no window. | `agentCursorTarget` / `Angle` / `ClickPulse`, `clickRipples`, voice start/stop and interruption events | Does not parse the text stream or take keyboard focus |

---

### 5.1 Surface 1: 6-petal Metal blossom + minimal status capsule at the top (key safeguards in PR #65)

1. **4 integrated states and on-demand pausing at 0 FPS** (`ComposerPanel.swift:472–490`, `BlossomMetalSurface.swift:233, 1106–1129`):
   - `Idle` (`248×44pt`) and `Composing`, which adapts to multiple lines, use the native `NSGlassEffectView` (0 FPS).
   - `Listening` (cyan) and `Working` (blue-violet) switch to a `68pt` Metal blossom with a continuous 6-petal outline (formula: `0.5 + 0.5 * cos(6 * angle)`). During silence, the renderer automatically pauses `CVDisplayLink` to drop to 0 FPS. A separate leaf object, `AudioMeterModel` (`AppState.swift:109`), drives the animation in response to volume without ever triggering the top-level `AppState` publisher `objectWillChange`.
2. **Minimal status capsule with two floating panels and a persistent Stop button** (`ComposerPanel.swift:815–900`, `BlossomStatusPillModel.swift:43–101`):
   - The main glass text panel, `BlossomStatusPillFloatingPanel`, permanently sets `ignoresMouseEvents = true` (`:867`). The interactive `BlossomStatusControlsFloatingPanel` uses tight circular hit areas with zero padding and contains only **Stop** (plus **Unmute** when muted, `:898–900`).
   - `BlossomStatusPillPresentation.resolve` returns only `hidden` / `Listening` / `Muted` / `Working` (with a short command description). When `hasError == true`, the main panel expands downward to reveal `errorMicroPill` (`288×28pt`), with the status capsule positioned `8pt` below it. **Stop and Unmute remain visible and clickable in every error state**.
3. **PR #65 eliminates duplicate narration at the top**:
   - `DesktopOverlayProjector.publishProseNarrationWithBackdropContrast` (`:509–514`) publishes only through `state.publishProseNarration(...)`. The production path **no longer calls** `blossomStatus.setProseTaskTitle` (retained only for unit tests).
   - Only `drainPendingCommands` (`DesktopSession.swift:3457`) updates the text at the top, using `setCommandTaskTitle(for:)` (`BlossomStatusPillModel.swift:143–178, 200–209`) to display concise, factual action phrases such as `Opening Spotlight` / `Moving pointer` / `Clicking` / `Typing` / `Annotating`. The commands `sleep` / `stop` / `hangup` return `nil` and leave the title intact. Each `.responseCreated` calls `beginResponseTurn()` to clear the previous title.
4. **PR #65 uses a synchronous `StatusPillStateSnapshot` to eliminate Combine’s `willSet` lag** (`ComposerPanel.swift:702–709, 1375–1396, 1511–1518, 1681–1735`):
   - The Combine publisher for SwiftUI’s `@Published` fires during **`willSet`**, invoking `.sink` synchronously before the new value reaches the stored property. Inside `.sink` on the main thread, reading `state.phase` / `state.isVoiceActive` / `state.isMuted` directly therefore returns **the previous frame’s state**, which can cause the status capsule to disappear, appear in the wrong place, or lag by one update.
   - PR #65 introduces an immutable value snapshot, `StatusPillStateSnapshot`, containing `phase`/`isVoiceActive`/`isMuted`/`isTextComposing`/`hasError`/`hotkeyLabel`. The `combineLatest` operator builds the snapshot and passes it synchronously to `syncStatusPillPanels(stateSnapshot: snapshot)` (with `taskTitleDidChange` supplying `taskTitleOverride`), eliminating the Combine `willSet` race.
5. **PR #65 keeps Listening cyan on `.speechStopped`, adds `.stationary`, and makes XCTest invisible on the desktop**:
   - The handler at `DesktopSession.swift:2730–2756` no longer turns the petals purple immediately on `.speechStopped`. It keeps them cyan in `Listening` and starts a 5s Final watchdog. The session enters `.thinking` only on a genuine nonempty Final or promotion of speculative inference, eliminating purple/cyan flicker caused by coughs or keystrokes.
   - The main panel, status capsule, interactive buttons, and flight carrier all set `.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]` (`ComposerPanel.swift:816, 866, 899`, `ComposerFlightController.swift:457`) so Exposé / Show Desktop does not move them. For every panel, `resolveOverlayWindowLevel` (`UI/GlassPrimitives.swift:705–711`) lowers the level under `XCTest` to `CGWindowLevelForKey(.desktopWindow) - 1` (below the wallpaper), so background unit tests change 0 pixels on the physical desktop.

---

### 5.2 Surface 2: Auto-fading narration capsule at the bottom (`NarrationCapsulePanel` + `NarrationCapsuleController`)

1. **Strict data isolation and in-place replacement of a single line** (`AppState.swift:65–100`, `NarrationCapsulePanel.swift:606–659`):
   - The capsule consumes text only when `state.streamingAnswerIsProse && !trimmed.isEmpty`. A monotonically increasing `streamingAnswerRevision` distinguishes identical text in consecutive turns, and a monotonic `narrationInterruptEvent.nonce` signals immediate interruptions. Successive sentences of narration replace each other in place and never accumulate into a chat history.
2. **Black-and-white contrast that adapts to background brightness** (`InkTracking.swift:1474–1492`, `NarrationCapsulePanel.swift:163–184`):
   - `BackdropContrastResolver.resolveNarrationUsesLightPill` samples relative luminance in the latest background screenshot at the normalized anchor `(0.46, 0.82)` (corresponding to a bottom edge `68pt` above the Dock). For `luma < 0.35`, it renders black text on a pure white `#FFFFFF` background. For `luma >= 0.35` or when no valid screenshot is available, it renders white text on a pure black `#000000` background.
3. **Always click-through, with context-dependent dwell times and two exit modes** (`NarrationCapsulePanel.swift:430–465`, `NarrationCapsuleController.swift:4–120`):
   - The main capsule permanently sets `ignoresMouseEvents = true`. Only on hover does it show a close button at `floating + 1`, sized `24×24pt`.
   - **Dwell policy**: The capsule stays visible throughout streaming. If this turn already has a formal visual answer, it stays for **`~2.20s`** (`1.40s` for the trailing dot animation + a `0.80s` grace period). After an ordinary action completes, the duration adapts according to `clamp(2.50 + chars × 0.04, 2.50, 4.50)s`. In a multistep task with no new narration, the hard limit is `4.50s`. Moving the pointer away starts a `0.80s` grace period.
   - **Two exit modes**: A natural timeout uses **`.naturalTimeout` (a `220ms` fade-out with `4pt` Gaussian blur and a scale reduction to `0.96`)**. A new utterance, a new task, a double press of Esc, `clear`, or manual dismissal triggers **`.activeInterrupt` (reusing `LeftToRightWipeMask` for a `67ms` left-to-right wipe)**.

---

### 5.3 Surface 3: Desktop ink, vector graphics, glass platters, and standalone canvases

1. **One-way projection from canonical models and UI write-back** (`DesktopOverlayProjector.swift`, `DesktopCanvasPanel.swift`):
   - `DesktopDrawingOverlay` (vectors/Label/Platter), `DesktopCanvasWindows` (standalone canvases), and `InkLayer` (freehand drawing/selections/ink text) are the sole sources of truth. The `DesktopOverlayProjector` projects them in one direction to `AppState`.
   - Every user interaction in the UI (dragging, clearing, or closing a floating canvas; dragging or closing a glass platter; dismissing a label) must update the canonical model first and then repeat the projection. PR #66 completes synchronization for native canvas Clear/Move/Close actions so deleted elements cannot reappear when switching displays or on the next sync.
2. **Full `InkTextPillAnimation` lifecycle** (`DesktopControl/InkTextPillAnimation.swift:15–95`):
   The file header summarizes 6 stages, but the enum in the code distinguishes **7 animated phases + a static `.settled` phase with rendering paused**:

   | Phase (`InkTextPillPhase`) | Default duration | Visual sequence and performance characteristics |
   |---|---:|---|
   | `dotToRing` → `ringHold` → `ringToMiniPill` | `133 + 65 + 67 = 265 ms` | Blurred dot → hollow ring → mini capsule with a white dot on the right. **In live streaming mode, this runs in parallel with SSE generation after the colon.** |
   | `streaming` | `120–1150 ms` (`52 字/s`, in characters per second) | Reveals the text from left to right. As long as `isStreaming == true`, the capsule stays in the streaming phase so the dot cannot detach early. |
   | `metaballDetach` → `detachedDotHold` → `detachedDotFadeOut` | `150 + 1100 + 150 = 1400 ms` | The white dot moves right, stretching out a concave liquid metaball neck with G1 continuity. The dot detaches, holds for `1.10s`, then shrinks, blurs, and fades out. |
   | `settled` | Remains still | Pauses `TimelineView` (**0% idle GPU/CPU usage**) until the next utterance or left click triggers a `67ms` wipe. |

3. **`windowAtAttachment` visibility by PID and cross-display `displayID` migration**:
   - `AppState.isAttachmentVisible(attachedAppPID:activeExternalAppPID:)` (`AppState.swift:337–343`): A desktop overlay bound to an external app PID is visible only when that app is in the foreground. Unbound overlays are globally visible. This is **visibility filtering by external app PID**, not physical tracking of individual windows by `windowID`.
   - **Cross-display synchronization and canvas ink migration** (`SessionCaptureCoordinator.swift:864–879`, `DesktopOverlayProjector.swift:87–151`, `InkTracking.swift:596–670`): When the user drags a standalone canvas to another display, `onFloatingCanvasMoved` identifies the destination display in real time, recomputes its `DisplayCoordinateSpace`, and updates the canvas’s `displayID` and pixel rectangle. At the same time, it calls `inkLayer.migrateCanvasInk(...)` to migrate all ink strokes and text on that canvas together using normalized coordinates.

---

### 5.4 Surface 4: Independent agent cursor, Aurora click rings, and nonblocking sound cues

1. **Independent agent cursor** (`Skydive/AgentCursorView.swift:37–61, 167–183`, `DesktopSession.swift:898–935`):
   - At the highest level, `.screenSaver`, a dedicated `AgentCursorPanel` (always click-through, nonactivating, `.stationary`) supports movement along a 600pt logarithmic speed curve and rotation via `angle`. A click triggers a press pulse: the cursor scales down to `0.82`, holds for `35ms`, then springs back with `response = 0.13s`.
2. **Aurora click rings** (`UI/AuroraClickEffectView.swift:95–187, 403`, `UI/InkOverlayViews.swift:41–56`, `UI/OverlayModels.swift:21–52`):
   - **Key architectural distinction**: The agent cursor has its own panel. Aurora / Spark (default `1.05s`) and Classic (`0.85s`) click rings, by contrast, are drawn by `AuroraClickEffectOverlayView` **on the full-screen, click-through `InkOverlayPanel`**. Both use the same `onCursorClicked` event source. The rings adapt their palette to the brightness of the target window and add a moving glow along its edges.
3. **Nonblocking sound cues that simulate tactile feedback** (`Audio/VoiceCueSoundPlayer.swift:34–82`, `DesktopSession.swift:864–893, 1322, 1413–1418`):
   - The player synthesizes PCM16 WAV data algorithmically in memory and uses `NSSound(data:)` on a background serial queue for nonblocking, one-shot playback, avoiding any `AVAudioEngine` stalls. It defines three cues at voice state transitions: `startListening` (a rising `80ms` two-tone sound), `stopListening` (a falling `150ms` two-tone sound), and `interrupt` (a muted `110ms` double pulse). The `stopAll()` method ensures that at most one cue plays at a time.
   - **Preserving the first syllable**: During cue playback (`visualMeterGuardSeconds`: `90ms / 120ms / 160ms`), the guard suppresses only the volume meter in the Blossom at the top to keep the meter from reacting to the cue itself. It **never discards raw upstream PCM16 audio frames**, so short voice commands such as “up” and “left” are not lost just as the microphone opens. (Note: This module simulates tactile feedback through sound and visuals. It does not currently call the hardware Taptic Engine vibration API.)

---

## 6. End-to-end event timeline in milliseconds (on-device recording `5f1ef3af`, Turn 1 vs. Turn 2)

All the data below was checked line by line against the on-device archive `copilot-auto-5f1ef3af-20261224-214343/events.jsonl` (lines 1–134).

> **Recording baseline**: This archive predates the merge of PR #65 / #66. All timings, token counts, and verbatim model wire data in this document are **actual observations from the historical run**. The notes on `cad38b8` below explicitly distinguish what happened in that run from the current rules in `cad38b8`.

### 6.1 Main example · Turn 1 (“Open Teams and send myself a message saying ‘Good evening’”)

The entire task took **9 model responses, 22 atomic commands, and `22,660.4 ms` in total**. The Prompt Cache hit rate climbed to **`92.0%`** in the final response (`10,307 / 11,203` input tokens). The screenshot count stayed below the threshold throughout (9 `< 12`), so the cache was cleared 0 times.

```mermaid
sequenceDiagram
    autonumber
    participant Mic as Silero + Smart-Turn
    participant ASR as MAI Transcribe 2
    participant SSE as Terra Responses SSE
    participant DS as DesktopSession + Parser
    participant S12 as Surface 1 (Blossom) / Surface 2 (Narration)
    participant S34 as Surface 3 (Ink) / Surface 4 (Cursor + OS)

    Mic->>ASR: 5520ms speech + 240ms trailing silence<br/>Smart-Turn infer=4.06ms, prob=0.9854 (early commit, endpoint=244.1ms)
    ASR-->>DS: Final (commit→Final=380ms; speculative result discarded due to text_mismatch)
    DS->>S12: turn.start (ack=0.8ms / 397.5ms after speech_stop)<br/>Surface 1 switches to Working, Surface 2 wipes previous narration
    DS->>SSE: POST /responses (1056×594 JPEG + Tier-2 header of 736 chars)
    SSE-->>DS: delta "我" (first_token=1524.3ms)
    DS->>S12: Just +18.6ms (1542.9ms) → Surface 2 starts streaming Chinese narration<br/>(at cad38b8, Surface 1 retains minimal Working status without duplicating narration)
    SSE-->>DS: Joined line "...发消息。hotkey spotlight\nsleep 250\ntext Microsoft Teams\npress enter"
    DS->>DS: splitInlineProseAndCommand splits into [.proseLine, .command(hotkey)]
    DS->>S34: first_command_dispatch=2051.8ms → FIFO immediately executes hotkey spotlight
    SSE-->>DS: response.done (input=3489, cached=2340=67%, output=51)
    Note over DS,S34: SSE has ended, FIFO continues executing steps 1..4<br/>first_external_action=2315.8ms (hotkey 246.4ms → sleep 250 → text 112.2ms → enter 60ms)
    loop Response 2 .. Response 8 (7 continuation rounds with visual feedback)
        DS->>SSE: Fresh screenshot + incremental Tier-2 continuation (cache hit rate rises to 90%+)
        SSE-->>DS: move / click / text / press microbatch
        DS->>S34: Surface 4 cursor path + Aurora rings / Surface 1 switches to Clicking / Typing
    end
    DS->>SSE: Request for Response 9
    SSE-->>DS: "ink" (1824.4ms) → "ink text1 white 10 600,560:已给你自己发送“晚上好”。\nstop"
    DS->>S34: Colon passes FIFO barrier → Surface 3 expands capsule (step 21: 2.6ms)
    DS->>DS: Enqueuing "stop" sets terminationQueued=true → execute step 22 (0.9ms)
    DS->>S12: shouldContinueAfterResponse matches Rule 1 → false<br/>turn.end (22660.4ms, cached=10307/11203=92.0%) → return to Listening
```

#### Turn 1: Raw timing evidence in milliseconds and precise reference points

| Log lines | Telemetry event | Measured value | Timing reference (specified separately for each metric) |
|---:|---|---:|---|
| 5 | `smart_turn.probe` | `trailing_silence=240ms`, `infer=4.06ms`, `prob=0.9854` | Local CoreML endpoint decision (`early_stepped_commit=true`) |
| 6 | `vad.utterance_metrics` | `duration=5520ms`, `endpoint_latency=244.1ms` | Start of trailing silence → VAD endpoint decision |
| 7–8 | `voice.partial_shadow_eval` / `speculative.outcome` | `commit_to_final=380ms`, `last_voiced_to_final=587.3ms`, `text_mismatch` | Speculative inference missed; result discarded with 0 impact on the main request |
| 11 | `turn.ttf_acknowledge` | `ms_since_turn_start = 0.8ms` (`ms_since_speech_stop = 397.5ms`) | `turn.start` / `speechStopped` |
| 14–15 | `assistant.first_token` / `protocol.ab_timing` | `preview="我"`, **`first_token_ms = 1,524.3ms`** | Dispatch of the non-speculative Responses request (`turnPromptSentAt`) |
| 16 | `turn.ttf_meaningful` | `kind="prose"`, `streamed=true`, **`first_visible_glyph_ms = 1,542.9ms`** | `turn.start` → client publishes the first character of narration (not the time the GPU displays it) |
| 17 | `protocol.ab_timing` | `tool="hotkey"`, **`first_command_dispatch_ms = 2,051.8ms`** | `turnPromptSentAt` → dispatch of the first complete command |
| 18–21 | `terra.usage` / `response.done` / `assistant.raw_wire` | `input=3489 (cached=2340)`, `output=51`, `chars=79` | **The network response ended before desktop execution finished** |
| 22–27 | `turn.ttf_action` / `tool.call` (step 1..4) | **`first_external_action_ms = 2,315.8ms`** (`hotkey` 246.4ms / `sleep` 290.9ms / `text` 112.2ms / `press` 60.0ms) | `turn.start` → first successful external action |
| 104–109 | Response 9, terminal state (`ink text1` + `stop`) | `first_token=1,824.4ms`, `first_command_dispatch=2,017.3ms`, `ink=2.6ms`, `stop=0.9ms`, **`cached=10,307 / 11,203 (92.0%)`** | Dispatch of the request for Response 9; only `27 output tokens` |
| 113 | `turn.end` | `status="completed"`, **`elapsed_ms = 22,660.4ms`** | End-to-end elapsed time for the entire user task |

Subtracting only timestamps that share the same reference point gives two key measures of pipeline overlap:
- **First text → first command dispatch**: `2,051.8 - 1,524.3 = 527.5 ms` (the first `hotkey spotlight` was already queued and running while the model was still generating the next three command lines).
- **First meaningful narration published → first external action completed**: `2,315.8 - 1,542.9 = 772.9 ms` (nearly 0.8 seconds before the first desktop action finished, the user saw progress in Chinese on Surface 2).

### 6.2 Reference case · Turn 2 (Issue #64 → PR #66 fixes early termination with narration and a blank canvas)

Immediately afterward, at `13:44:14Z` (lines 114–134 of `events.jsonl`), the user said, “Could you please draw me a really beautiful flower?”

1. **VAD and speculative inference**: At 240ms of silence, Smart-Turn chose `hold` (`prob=0.6836`). At 360ms, it chose `commit` (`prob=0.8525`, `endpoint_latency=364.3ms`). Speculative inference had a `544.4ms` head start, but `text_mismatch` forced a fallback to a non-speculative request.
2. **Recorded narration and command joined on one line** (lines 125–133): The model’s entire output contained just **45 characters and zero newlines**:
   ```text
   给你画一朵花。canvas open title "一朵花" 270,80,790,530
   ```
   - `first_token_ms = 1,860.5 ms` (first character: `"给"`), `turn.ttf_meaningful = 1,880.2 ms` (Surface 2 streams the narration while the parser withholds the trailing command attached to it).
   - `splitInlineProseAndCommand` splits the line losslessly into `.proseLine("给你画一朵花。")` (“I’ll draw you a flower,” sent to Surface 2) and `.command(canvas open ...)` (`first_command_dispatch = 2,377.8 ms`, with `23.9 ms` of execution time to open a floating canvas on Surface 3).
3. **Historical behavior vs. behavior at `cad38b8` (PR #66)**:
   - **Historical binary** (log line 134): Because `prose` was present and `canvas` was a local command, the old rule incorrectly marked the task complete. At `2,498.5 ms` it emitted `turn.end (status=completed)`, leaving the user with a blank canvas.
   - **Current `cad38b8`**: No `stop` and no formal visual answer in text → `shouldContinueAfterResponse` matches **Rule 8 and returns `true`** → the client automatically captures a fresh screenshot and adds the following to the Tier-2 frame header: `Active canvases: canvas_1 [focused] "一朵花" (270,80,790,530)` and a `canvas <id>` binding hint → the model starts drawing the flower on the next turn.

The full suite of automated regression tests is in `swift/Tests/CopilotSkydiveTests/Issue64CanvasContinuationAndClearTests.swift` (`:381` continuation after narration + `canvas open`, `:615` isolation of a targeted `canvas clear`, `:739` blocking late commands after `stop`, `:790` blocking a patch after `stop` in the same delta, `:859` clipboard ownership across canvases, `:900` canvas ownership across displays, `:958` native canvas UI synchronization, `:1092` validation of extreme coordinates, `:1145` preventing an interrupted, unclosed `ink pen` gesture from leaking into the next turn).

---

## 7. Architectural invariants (12 mandatory engineering rules)

All future changes and code reviews (`adversarial-review`) must uphold these 12 architectural invariants:

| # | Architectural invariant | Authoritative implementation | Consequence of a violation |
|---:|---|---|---|
| **1** | **Speculative inference must never gain desktop execution privileges before promotion** | `TerraResponsesClient.swift:2506–2649`, `DesktopSession.swift:2439–2623` | Unintended desktop clicks before the user finishes speaking; contamination of the main Prompt Cache chain |
| **2** | **Response events from earlier generations must never affect the current turn** | `DesktopSession.swift:2614–2652` (`responseGeneration` + `turnEpoch`) | Stale SSE commands can execute unexpectedly after barge-in or rapid follow-up questions |
| **3** | **Ordinary commands must never execute before their terminating newline** | `DesktopCommandSyntax.swift:1901–1963, 2124–2136` | A partial command can leak into narration or be misinterpreted as the wrong action |
| **4** | **A streaming `ink text1` preview must never bypass the execution barrier for preceding commands** | `DesktopSession.swift:3081–3095, 3686–3695` (`canStreamInkText1PreviewNow`) | A pending `clear` can immediately erase a freshly streamed answer, or the answer can appear on the wrong canvas |
| **5** | **Each streaming `ink text1` must retain a single `UUID` from the colon through finalization** | `DesktopSession.swift:3105–3135, 3232–3259`, `InkTracking.swift:817–883` | The newline can restart the 265ms entrance animation and cause a flash, or a capsule dismissed by the user can reappear |
| **6** | **Enqueuing `.stop`/`.hangup` must block all subsequent payloads immediately** | `DesktopSession.swift:515–520, 3207–3274, 3377–3379` (`terminationQueued`) | Commands or patches following `stop` in the same delta or in a late delta can still execute |
| **7** | **`response.incomplete` must discard any unterminated trailing line and partial patch** | `DesktopSession.swift:3847–3857`, `DesktopCommandSyntax.swift:2160–2177` | Truncation at `max_output_tokens` can turn `click right` into a left `click` |
| **8** | **Response finalization must wait for both the command FIFO and all asynchronous VFS patches to finish** | `DesktopSession.swift:3883–3891` | The client can capture a screenshot and continue or end the turn before the actions finish |
| **9** | **Progress narration alone must never establish task completion** | `DesktopSession.swift:3950–4027` (8-level `shouldContinueAfterResponse`) | Local preparatory actions such as `prose + canvas open` can end the turn prematurely, leaving a blank canvas |
| **10** | **The top status capsule on Surface 1 and bottom narration on Surface 2 must remain strictly decoupled** | `DesktopOverlayProjector.swift:509–514`, `ComposerPanel.swift:702–709, 1375–1396` | Narration can appear twice, at the top and bottom, or Combine’s `willSet` lag can make the status capsule flicker |
| **11** | **Desktop overlay interactions must update the canonical models before projecting them in one direction** | `DesktopOverlayProjector.swift:87–151`, `DesktopCanvasPanel.swift` | Closed or cleared canvases, labels, or ink can reappear when switching displays or on the next sync |
| **12** | **Background ASR errors and sound cues must never abort active tasks or lose the first syllable** | `DesktopSession.swift:864–893, 2730–2756, 3022`, `VoiceCueSoundPlayer.swift:34–82` | A cough or brief network outage can interrupt a desktop task, or the microphone activation cue can swallow the first syllable of a command |
