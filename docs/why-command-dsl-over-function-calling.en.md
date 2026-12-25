> 🌐 Language: [English](./why-command-dsl-over-function-calling.en.md) | [简体中文](./why-command-dsl-over-function-calling.md)

# Why a Computer-Use Agent Chooses a Command DSL Instead of Function Calling — Starting from 40 Keystrokes, 124 Tokens, and 33ms to First Command

> **Scope and factual baseline**: This document is the **Top #1 architecture-decision topic** unanimously advanced by a five-party heterogeneous engineering roundtable (**GitHub Copilot + Claude Code + OpenAI Codex + Gemini CLI + Grok CLI**) (see the roadmap [`docs/skydive-architecture-topics-roadmap.md`](./skydive-architecture-topics-roadmap.md)).
>
> In one real desktop 2048 session, Copilot Skydive generated **40 directional key commands** in a **single model response**, consuming only **124 output tokens** in total. **34.0 ms** after the first text token arrived, the client dispatched the first key. When the cloud model finished generating (`response.done`), **28 keys (70%) had already executed successfully on macOS**. That raises a question much deeper than "which of plain text and JSON is shorter": **while the model is still thinking about the next actions, why must the computer stop and wait for it to finish an entire JSON block?**
>
> - **Source-review baseline (2026-12-24)**: `ZhaoChaoqun/Copilot-Skydive` `origin/main` (`0eb52fc`, 76 core Swift files).
> - **On-device telemetry basis**: the complete local on-device session log `5f1ef3af/events.jsonl` (`gpt-6.1-terra`, `reasoning.effort = none`, `schema_prompt_chars = 8,723`, 42 billed `terra.usage` responses, 44 paired `protocol.ab_timing` timing samples).
> - **Boundary with sibling docs**: the 31-primitive taxonomy and the `33→31` pruning history are in [`dsl-design-and-33-to-31-evolution.md`](./dsl-design-and-33-to-31-evolution.md); L0–L3 parser state-machine details are in [`streaming-command-interpreter-architecture.md`](./streaming-command-interpreter-architecture.md); voice barge-in and `RST_STREAM` rollback are in [`barge-in-and-sse-interruption-architecture.md`](./barge-in-and-sse-interruption-architecture.md). This document focuses on **the architecture-decision argument for the protocol choice itself, the quantitative ledger, and the counterexample boundary**.

---

## 0. The core verdict: continuous physical control vs an RPC transaction model

Traditional JSON Function Calling (and the higher-level ecosystem protocol MCP) is born for **discrete business RPC**:

```text
Function Calling / MCP home field (low frequency · heavy transaction · strong structured receipt):
  look up order status / create a calendar meeting / read and write a database / open a GitHub PR / call an enterprise ERP API
```

A real-time multimodal desktop agent (Computer-Use Agent) faces a fundamentally different **high-frequency continuous physical control loop**:

```text
Desktop Computer-Use home field (high frequency · short actions · preemptible at any time):
  observe the screen → move the pointer → click → type → wait briefly → consecutive keys
          → sync streaming narration / in-place visual drawing → barge-in by user speech at any time → observe and correct again
```

So the first-principles optimization target of protocol selection is not "how tidy JSON looks." It is:

> **How many correct, effective, millisecond-interruptible desktop actions are completed per unit time, and how many model round trips, output decodes, and TPM billings a real task costs.**

### Current architecture verdict (`0eb52fc` source facts)

- **Desktop high-frequency inner loop**: a line-oriented bare-text **`reply` Command DSL** (31 orthogonal primitives, protocol tag `skydive_31`). The Azure `/openai/v1/responses` request body **does not carry a native `"tools"` field** (`Transport/TerraResponsesClient.swift:1638–1658`), and an integration test hard-asserts `XCTAssertNil(bodies[0]["tools"])` (`swift/Tests/CopilotSkydiveTests/TerraDirectIntegrationTests.swift:925`).
- **Single-line JSON compatibility fallback**: the same parser `DesktopCommandSyntax.ReplyStreamParser` natively accepts single-line `appAction` / `skydive_v1` JSON objects (`DesktopControl/DesktopCommandSyntax.swift:1478,2210`) as a format fallback on the same executor. No second engine is required.
- **External business outer loop (counterexample boundary)**: SaaS/enterprise APIs outside the desktop, with auth, idempotent audit, or open third-party dynamic discovery, **must be handled by Function Calling / MCP**. They must not be stuffed into the 31 desktop primitives.

### Six-dimension architecture decision table

| Evaluation dimension | Bare-text Command DSL (`reply`) | JSON Function Calling / MCP | Five-party synthesis |
|---|---|---|---|
| **1. Multi-step latency and pipeline overlap** | A complete first line `\n` enters the FIFO; decode and execute overlap concurrently (on-device median dispatch `+33.35 ms`) | Per-action calls pay $N$× RTT; a batch tool still must define an incremental boundary and partial-commit semantics | **DSL clearly wins on high-frequency desktop sequences** |
| **2. Token and schema ledger** | Eliminates a separate `tools[]` definition (all rules packed into an `8,723 chars` cacheable prefix); output is extremely dense (`3.10 tok/action`) | A stable `tools[]` can partially benefit from Prompt Cache, but Azure still charges `cached_tokens` at 100% of TPM; output envelopes and `function_call_output` echoes cannot be cached | **General-sequence DSL wins; a specialized batch tool can be shorter than the DSL (see the §2.3 counterexample)** |
| **3. Single-stream multiplexing and sub-line commit** | One `output_text` losslessly interleaves 5 heterogeneous loads on `\n` / `:` / `*** Begin Patch`; revocable visuals render early | `content` and `tool_calls` channels are split; unclosed JSON cannot safely separate narration, visual preview, and side effects | **DSL significantly lowers real-time multimodal UI protocol complexity** |
| **4. Error recovery and physical interrupt** | No `call_id` hard-pairing debt; `RST_STREAM`, Fail-Fast batch abort, and half-line truncation have zero deadlock; Tier-3 one-line correction | `function_call` ↔ `function_call_output` forces a 1:1 `call_id` close. Interrupt/skip easily triggers HTTP 400 or pollutes the context with tombstones | **DSL is more robust under high-interruption desktop use; static parameter validation is where FC wins** |
| **5. SFT / RL post-training affinity** | Plain text, no vendor-locked special tokens, short-sequence action programs, unified screenshot pixel coordinates | General models are already deeply fine-tuned on JSON FC and Strict Schema | **DSL has potential trajectory-density and portability advantages (do not claim a dedicated fine-tune without evidence)** |
| **6. Open ecosystem and business integration** | A closed, refined, orthogonal set of 31 primitives; adding a primitive raises decision entropy | Dynamic tool discovery, OAuth permission boundaries, strongly typed nested objects, and structured receipts | **Function Calling / MCP strictly wins** |

---

## 1. Dimension 1: multi-step latency and pipeline overlap — eliminating the "1-tool-per-turn round-trip tax"

### 1.1 Fairly define four comparison baselines first (no straw men)

When discussing Function Calling latency, **the weakest "per-action serial call" must not be the only target**. Real engineering has at least four schemes:

| Comparison baseline | Model output form | Earliest execution boundary | Main cost |
|---|---|---|---|
| **Scheme A: per-action Function Calling** | 1 `function_call` per turn | One tool completes → new screenshot → LLM inference again | $N$ action steps pay $N$ multimodal TTFTs and $N$ screenshot TPMs |
| **Scheme B: batch Function Calling** | `execute_actions(actions: [...])` | By default wait for the whole JSON to close and validate; streaming increments need a custom partial-JSON state machine | Coarse commit granularity; single-step interrupt and partial-receipt semantics are complex |
| **Scheme C: single-line JSONL (`appAction`)** | One `{"command":"..."}` per line | Single-line JSON object closes + `\n` | Keeps the line boundary, but still pays the JSON key/quote/escape tax |
| **Scheme D: Skydive Command DSL (`reply`)** | One minimal plain-text primitive per line | **A complete first line `\n` enters the FIFO**; `ink text1` can start the visual entrance after `:` | Depends on a strict client lexer and runtime guards |

> **Key recognition**: Function Calling is not physically forbidden from batching or streaming. The real engineering dividend of the DSL is that **it makes "line-boundary commit + decode-while-execute" the zero-friction default, at extremely low protocol complexity**.

### 1.2 Mathematical model and timeline of pipeline overlap

Let one turn contain $N$ predictable actions, first-token latency be $F$, decode time of command $i$ be $D_i$, OS execution time be $E_i$, and batch-end settle plus observation time be $O$:

- **Execute only after the full response closes (Batch-then-Execute)**:
  $$T_{\text{batch}} = F + \sum_{i=1}^{N} D_i + \sum_{i=1}^{N} E_i + O$$
- **Streaming line-by-line decode-while-execute (Streaming Line-by-Line)**:
  $$\text{Ready}_i = F + \sum_{k=1}^{i} D_k, \qquad \text{Finish}_i = \max(\text{Ready}_i,\; \text{Finish}_{i-1}) + E_i, \qquad T_{\text{stream}} = \text{Finish}_N + O$$

When command decode speed is on the same order as the OS execution beat (unmodified rapid press `~25 ms/key`, `DesktopInput.swift:164–165`: `10 ms` down + `15 ms` up), most execution time is hidden directly inside the model decode window:

```mermaid
sequenceDiagram
    participant M as gpt-6.1-terra (SSE)
    participant P as ReplyStreamParser
    participant E as DesktopSession FIFO
    participant OS as macOS Desktop

    M->>P: "hotkey spotlight\n"
    P->>E: enqueue hotkey immediately
    E->>OS: send Cmd+Space (open Spotlight)
    M->>P: "sleep 250\n"
    P->>E: queue sleep 250
    M->>P: "text Notes\n"
    P->>E: queue text (350ms Spotlight focus check prepended)
    M->>P: "press enter\n"
    P->>E: queue press enter
    Note over M,OS: while the model is still emitting lines 3–4, Spotlight has already popped on screen
    E->>OS: verify com.apple.campo window visible → type Notes → enter
    OS-->>M: batch-end settled screenshot + execution receipt
```

Source anchors: `DesktopControl/DesktopCommandSyntax.swift:2100–2158`, `Skydive/DesktopSession.swift:3364–3475`, `Skydive/AdaptiveWaitController.swift:104–130,309–340`.

### 1.3 On-device quantitative evidence 1: 44 paired response latencies (`5f1ef3af/events.jsonl`)

In the real session `5f1ef3af`, **37 of 42 billed responses (88.1%) were single-turn multi-action batches**. For all **44 paired** `protocol.ab_timing` events, compute `first_command_dispatch_ms - first_token_ms` per response and take percentiles (P90 uses nearest-rank):

| Timing metric (`5f1ef3af`, `TelemetryLogger.swift:162–176`) | Sample size $n$ | P50 | P90 | Meaning |
|---|---:|---:|---:|---|
| Request sent → first text token (`first_token_ms`) | 44 | `1,975.75 ms` | `2,295.6 ms` | The end-to-end main bottleneck is cloud multimodal TTFT |
| Request sent → first command dispatch (`first_command_dispatch_ms`) | 44 | `2,058.25 ms` | `2,377.8 ms` | Physical execution starts extremely fast after the model's first glyph |
| **Per-response delta: first token → first command dispatch** | **44** | **`33.35 ms`** | **`233.3 ms`** | **The first-line command is extremely short; it crosses `\n` and dispatches in tens of milliseconds** |
| Subset whose first command is `press` | 19 | **`17.0 ms`** | **`47.6 ms`** | A single-key primitive is only ~3 tokens, almost zero decode queue |

Typical on-device single-turn records (each is a single LLM RTT):

| On-device step (`5f1ef3af`) | Raw model output (`assistant.raw_wire`) | Output tokens | First token → first command dispatch / visual milestone | Minimum cost if Scheme A per-action FC |
|---|---|---:|---|---|
| **Turn 1 · launch Teams** (L15–20) | `我来打开 Teams 并给你自己发消息。hotkey spotlight\nsleep 250\ntext Microsoft Teams\npress enter` | 51 | Narration on screen at `+18.6 ms`; because the first line has no newline and is stuck together, the first command dispatches at `+527.5 ms` | 4 multimodal RTTs (`~7.2s`) + 4 screenshots |
| **Turn 1 · click the entry** (L40–46) | `move 1042,28\nclick` | 13 | **`+33.3 ms`** (`1,883.0 → 1,916.3 ms`) starts moving the mouse | 2 RTTs (`~3.6s`) |
| **Turn 1 · send a message** (L83–90) | `move 508,527\nclick\ntext 晚上好\npress enter` | 21 | **`+12.7 ms`** (`1,831.9 → 1,844.6 ms`) starts moving the mouse | 4 RTTs (`~7.2s`) + 4 screenshots |
| **Turn 1 · visual answer** (L105–111) | `ink text1 white 10 600,560:已给你自己发送“晚上好”。\nstop` | 27 | Dispatch at `+192.9 ms` (`1,824.4 → 2,017.3 ms`) (execution itself is only a few milliseconds) | Must split the text modality + an extra end tool call |

### 1.4 On-device quantitative evidence 2: the T13 record — 28 of 40 keys (70%) finished before the model finished speaking

Direct reconciliation of `5f1ef3af/events.jsonl` lines `734–782` (Turn 13, continuous directional control of 2048):

| Log line | Event name | Measured value | Note |
|---:|---|---|---|
| `734` | `ws.event` (`response.created`) | Turn 13 starts | A single Responses SSE response |
| `736` | `protocol.ab_timing` (`first_token`) | `3,296.7 ms` | First text token received |
| `737` | `protocol.ab_timing` (`first_command_dispatch`) | `3,330.7 ms` | **Only `+34.0 ms` after the first token**, the first `press left` is dispatched |
| `738` | `turn.ttf_action` | `3,389.8 ms` | Milestone: the first external OS action lands |
| `739–766` | `tool.call` (`press`, `ok: true`) | **28 successful executions** | Cumulative recorded execution time **`810.0 ms`** |
| `767` | `terra.usage` | **124 output tokens** | Input `21,889` (cache hit `20,691`, **94.5%**) |
| `768` | `ws.event` (`response.done`) | Model generation ends | At this moment **28 / 40 (70.0%)** actions have already executed |
| `769` | `assistant.raw_wire` | `419 bytes` (40 lines of `press`) | Average **`3.10` output tokens / action** |
| `771–782` | Remaining `tool.call` (`press`, `ok: true`) | Completes the remaining **12** | Total recorded execution time of all 40 keys **`1,135.9 ms`** |

Cross-summary of **all 12 pure 40-directional-key responses** in that session (excluding the L258 batch whose first line carries `clear` and consumes `126` tokens):
- **`480`** directional commands were generated in total. All 12 batches' output usage is **exactly `124` output tokens**;
- Before each batch's own `response.done` arrived, **`217 / 480` (45.2%)** keys had already executed successfully and been logged (including L258, 13 batches, that is `234 / 520 = 45.0%`; L407 triggered the watchdog emergency stop at step 4).

> **Strict-scope statement**: `810.0 ms` is the sum of execution durations of the 28 actions already logged before the model finished. It is evidence of the physical fact that "decode and OS execution overlap substantially." It should not be equated directly to absolute wall-clock saved versus an arbitrary Function Calling implementation (and this data comes from a game continuous-control task that includes user interrupts; it measures pipeline overlap, not game clear rate).

---

## 2. Dimension 2: the token and JSON Schema tax — three separate ledgers

The industry often states "DSL saves tokens" too loosely, and even wrongly claims "DSL has zero schema cost." The five-party roundtable insists on **splitting three independent ledgers**:

```text
Total input  = static protocol/tool definition (cacheable prefix) + dynamic screenshot context + dialogue history + environment receipts
Total output = action parameters + serialization envelope + natural-language narration
TPM consumed = (uncached input + cached input × 100% [Azure accounting]) + reserved/actual output
```

### 2.1 Input ledger: Prompt Cache can offset price and TTFT, but it cannot offset the Azure TPM tax

- **The DSL also has a prompt cost**: Skydive arranges the syntax of 31 commands, 34 Symbolic HotKeys, coordinate and drawing metrics, examples, and VFS memory rules together in a static Tier-1 System Prompt (`SkydiveSystemPrompt.swift:191–315`). Across the on-device session `5f1ef3af`, all 88 `protocol.ab_timing` records stably log **`schema_prompt_chars = 8,723`** (`DesktopSession.swift:479`). The first turn's total input, including the first screenshot, is only `3,489` tokens. The session-wide 42-turn weighted Prompt Cache hit rate is **`90.21%`** (`709,229 / 786,210`).
- **The real tax of Function Calling `tools[]`**: Even if the 31 desktop primitives are written as a compact Strict JSON Schema, just 4 minimal tools with no natural-language description (`move`/`click`/`text`/`press`) already occupy **`665 bytes`**. A full 31 tools (including `ink`'s 11 brushes, `canvas`'s 7 sub-actions, color/font/direction enums, and `description`) typically inflates to `4,500–7,500` tokens.
- **The decisive watershed**: If one looks only at unit price and TTFT, a stable `tools[]` can also enter Prompt Cache. **Under Azure OpenAI's rate-limit billing model, `cached_tokens` still count 100% against the TPM quota.** In a 20-step visual task, an extra `~4,500` prefix schema tokens burn an extra **`+90,000 TPM`** over 20 turns and push a single user straight into HTTP 429.
- **A hidden input tax — retired-verb entropy**: `DesktopCommandSyntax.retiredLegacyVerbs` (`DesktopCommandSyntax.swift:27–33`) explicitly bans 27 compound/historical verbs (such as `open_app`, `drag`, `type_submit`, `vfs_write`, `recall_screen`), so they do not levy a permanent tax on prefix length and model policy decision entropy.

### 2.2 Output ledger (uncacheable, hits decode time directly) and the history-echo tax

Output tokens **are paid every turn, cannot be cached, and every extra token is one more autoregressive decode beat**. Across the 42 on-device turns of `5f1ef3af`, DSL output tokens are extremely compact: **minimum `7`, median `29.0`, maximum `361`** (leaving PR #62's `max_output_tokens = 1024` with ample headroom).

In addition, Function Calling must echo a `function_call_output` structured envelope for every `call_id` on the next turn. In a 20-step continuous task, those structured receipts keep amplifying input and TPM through multi-turn history triangulation.

### 2.3 Recomputable serialization experiments (including an honest counterexample)

#### Experiment A: a typical 4-step interaction (from `SkydiveSystemPrompt.swift:245–248`)

```text
# Command DSL (51 UTF-8 bytes)
move 640,90
click
text quarterly report
press enter
```

Compared with semantically equivalent general JSONL (`{"command":"move","x":640,"y":90}\n...`), general batch JSON (`{"actions":[...]}`), and a full 4-call `function_call` envelope carrying `type` / `call_id` / `name` / `arguments`:

| Encoding | UTF-8 bytes (excluding trailing newline) | Multiple vs DSL | Byte delta vs DSL |
|---|---:|---:|---:|
| **Command DSL (`reply`)** | **51 bytes** | **1.00×** | Baseline |
| Single-line JSONL (`appAction`) | 132 bytes | 2.59× | DSL reduces **61.4%** |
| General batch JSON arguments (`{"actions":[...]}`) | 146 bytes | 2.86× | DSL reduces **65.1%** |
| 4 full `function_call` envelopes (the measured 4-step launch: 50 characters vs 373 characters) | ~370+ bytes | ~7.5× | Envelope inflation of 7× or more |

#### Experiment B: the real T13 40-directional-key sequence (including an honest counterexample!)

| Encoding (the same T13 40-key sequence) | UTF-8 bytes | Multiple vs DSL | Note |
|---|---:|---:|---|
| **Command DSL (line-by-line `press left`, etc.)** | **419 bytes** | **1.00×** | Real Terra usage **`124` output tokens** (`3.10 tok/action`) |
| Single-line JSONL (40 lines of `{"command":"press","key":"..."}`) | 1,299 bytes | 3.10× | DSL reduces **67.7%** |
| General batch JSON (`{"actions":[...]}`) | 1,313 bytes | 3.13× | DSL reduces **68.1%** |
| **Counterexample: specialized batch tool `{"keys":["left",...]}`** | **270 bytes** | **0.64×** | **35.6% fewer bytes than the general DSL!** |

> **This counterexample is extremely valuable**: if you tailor a specialized batch tool for one specific task (such as `press_sequence`), a compact JSON array can be shorter than a line-by-line DSL. **But the moment that batch tool must support mid-sequence stop, per-step error attribution, foreground-focus-change interception, interleaving with other actions (`move` / `sleep` / `ink`), and partial-success receipts, the batch tool rapidly inflates into another custom instruction language and interpreter** — less clean than a unified orthogonal 31-primitive DSL.

> **Scope held strictly (do not write a byte ratio as a token ratio)**: the `61.4%–68.1%` figures above are strictly recomputable **UTF-8 byte reductions**. The real 40-step action measured `124` output tokens on `gpt-6.1-terra`. **Because the repo has not yet run a same-model, same-task native Function Calling two-arm comparison, this document does not reuse the earlier document's unverified "saves 60%–75% generation tokens" number** (see the §7 correction table and the four-arm Bake-Off design).

---

## 3. Dimension 3: single-stream semantic incremental commit and `ink text1` colon sub-line streaming

Supporting streaming is not unique to a DSL — modern Responses APIs can also stream `response.function_call_arguments.delta`. **What Command DSL makes hard for JSON tool-calling to replicate elegantly is packing "5 heterogeneous semantics with different side-effect grades" into the same text stream, and giving each its own optimal commit boundary**:

| In-stream semantic channel | Frame delimiter / recognition condition | Earliest consumable moment | External side effects allowed? | Core implementation |
|---|---|---|---|---|
| **1. Natural-language narration** | Ordinary text line with a non-command prefix | **Sub-line preview before newline** (withhold the trailing command-ambiguity prefix) | ❌ Revocable bottom capsule only | `DesktopCommandSyntax.classifyPartialLine` (`:1901`) |
| **2. In-place screen answer (`ink text1`)** | Legal header + colon `:` | **Start the 265ms liquid entrance and render glyph by glyph the instant the colon arrives** (after the FIFO barrier check) | ❌ Revocable on-screen ink preview only | `parsePartialInkText1` (`:1858`) + `canStreamInkText1PreviewNow` (`DesktopSession.swift:3081`) + `InkTextPillAnimation.swift:92–148` |
| **3. Desktop control actions** | Complete legal command line + `\n` | **Enter the FIFO only after a complete line commits** | ✅ Real OS keyboard/mouse / annotations | `ReplyStreamParser.feed` (`:2100–2158`) + `drainPendingCommands` (`DesktopSession.swift:3390`) |
| **4. Long-term memory patch** | `*** Begin Patch` … `*** End Patch` | Async persist after the whole block closes and the path allowlist passes (does not block the action FIFO) | ✅ Sandboxed VFS file write | `ReplyStreamParser` (`:2143–2158`) + `ApplyPatchProcessor.swift` |
| **5. Termination control** | Complete line `stop` / `hangup` | **Set `terminationQueued = true` the instant it is enqueued, blocking every later stream item** | 🛑 Termination control | `DesktopSession.swift:3371–3380` (PR #66) |

The design philosophy is one sentence:

> **Revocable visual feedback may paint ahead of the newline boundary. Irrevocable desktop physical side effects must hold the valid commit boundary.**

For example, the model emits this single text stream:

```text
我找到需要修改的位置了。
move 420,260
click
ink text1 white 12 480,320:这里填写项目名称。
stop
```

- Under JSON tool-calling, the model must switch back and forth between `content` and `tool_calls`. And because JSON strings force escaping of double quotes `\"`, backslashes `\\`, and newlines `\n`, typing code/paths into a `text` command, or emitting a multiline diff inside `*** Begin Patch`, very easily hits an escape truncation.
- Under the `reply` DSL, `canStreamInkText1PreviewNow()` (`DesktopSession.swift:3081–3095`) precisely intercepts preceding not-yet-executed `.ink` / `.annotationsClear` / `.canvas` / observation commands, so a sub-line preview does not race ahead and overwrite the canvas. Meanwhile `unwrapDecoratedCommandCandidate` (`:2255`) and `splitInlineProseAndCommand` (`:236`) can automatically rescue Markdown backticks or newline-less sticking that a weak reasoning tier occasionally emits (for example the on-device `5f1ef3af` L20 `我来打开 Teams 并给你自己发消息。hotkey spotlight` and L130 `给你画一朵花。canvas open title "一朵花" 270,80,790,530`).
- **Honestly recorded measured boundary**: a command stuck on the same line cannot be pre-executed. It can be dispatched only after that line ends and is split (this is the direct reason the L15–17 first-command dispatch lags the first glyph by `527.5 ms`). JSON, if it misses a single quote or brace, avalanches the parse of the entire tool-call batch.

---

## 4. Dimension 4: error recovery, physical interrupt, and the self-heal protocol (lock-free Tier-3 vs `call_id` deadlock)

Start from a fact that is extremely plain and hits the point:

```json
{"command": "click"}
```

This tool call **100% satisfies Strict JSON Schema** — and it can still click a system dialog that popped 50 milliseconds ago and covered the target button.

### 4.1 Five error classes a desktop agent faces: Strict Schema covers less than one of them

| Error class | Typical scene | Can Strict JSON Schema solve it? | Copilot Skydive runtime mechanism and source anchor |
|---|---|---|---|
| **1. Syntax and argument errors** | Illegal coordinates, missing arguments, calling a retired verb | Partially (constrains field types and enums) | Strict lexical check + `retiredLegacyVerbs` + Tier-3 `errorUsageHint` (`SkydiveSystemPrompt.swift:433`) |
| **2. Input state-machine errors** | `text` while `Cmd` is held | ❌ Cannot see the OS live held state | `CommandExecutor` forces a `release`-first guard (`DesktopInput.swift:226–252,790,847`) |
| **3. Environment-mutation errors** | The user switches screens or hot-plugs a display while the model is thinking | ❌ Cannot see physical screen changes | `DisplayFrameFence` generation fence (`MultiDisplayCoordinator.swift:62–155,436`) |
| **4. In-batch invalidation / focus drift** | Foreground app switches mid-way through 40 keys | ❌ Every argument in the batch was legal at generation time | `RapidPressBurstWatchdog` stops the remaining queue in a beat (`RapidPressBurstWatchdog.swift:11,136–161`) |
| **5. Business end-state not reached** | Opened an empty canvas named "一朵花" and never drew the flower | ❌ The canvas-create call itself fully succeeded | Continuation arbitration `shouldContinueAfterResponse` (`DesktopSession.swift:3950–4053`, PR #66) + visual end-state verification |

### 4.2 Function Calling's `call_id` hard-pairing state machine can deadlock

In the Responses / Chat Completions protocol, every time the model emits a `function_call(call_id)`, the context **forces** the client to strictly fill the matching `function_call_output(call_id)` on the next turn. In a high-frequency real-time desktop scene, the following four events are **the norm, not the exception**:

1. **Voice barge-in**: HTTP/2 `RST_STREAM` cancels the stream when the SSE stream has just emitted 2 `tool_call`s;
2. **Double-`Esc` physical emergency stop or human takeover**: `PhysicalInputMonitor` terminates execution at step 2 of the batch;
3. **Fail-Fast batch abort**: a 4-step batch hits focus drift or a `release`-first error at step 2 and actively discards steps 3–4;
4. **`response.incomplete` network/length truncation**: the last tool call is broken.

Under Function Calling, if the client misses any registered or mid-way-skipped `call_id`, the next API call returns **`HTTP 400: No tool output found for function call`** and collapses the whole session chain. The client is forced to synthesize large numbers of fake `"cancelled"` / `"skipped"` tombstone outputs and stuff them into history, continuously polluting model attention and cache.

### 4.3 Command DSL's lock-free self-heal and on-device Fail-Fast evidence

Because a bare-text command line has no protocol-level `call_id` binding debt, Copilot Skydive's error recovery compresses into an extremely simple loop:

- **Mid-stream cancel has zero debt**: `RST_STREAM` plus `rollbackInFlightResponseItems` (`TerraResponsesClient.swift:1536`) rolls back the uncommitted tail;
- **Half-line truncation has zero pollution**: on `response.incomplete`, `discardIncompleteTrailingBuffer()` (`DesktopCommandSyntax.swift:2160`) discards the broken trailing line. Legal actions that already landed complete are unaffected;
- **In-batch Fail-Fast + precise Tier-3 correction**: the moment a single command fails or the watchdog fires, set `abortedBatchOnError = true` (`DesktopSession.swift:3671`) and clear the remaining pending queue. `shouldContinueAfterResponse` (`:3950`) automatically continues, and the next turn's Tier-2 header injects `Command errors:` (`:4434`) plus one refined usage hint (such as `"Use release before text when any keys or modifiers are held."`) with a latest real screenshot. The model can switch path and self-heal at a glance.

**On-device Fail-Fast evidence** (`5f1ef3af/events.jsonl:415`):

```json
{
  "turn": 5,
  "name": "rapid_press_burst.aborted",
  "reason": "foreground_app_changed",
  "executed_steps": 4,
  "aborted_steps": 11
}
```

The directional-key sequence the model generated was 100% syntactically legal. At step 4 the foreground app switched. The client runtime exercised final veto and instantly discarded the remaining 11 unexecuted keys — those 11 keys were not mistyped into the newly focused window, and 11 fake `function_call_output` tombstones did not have to be forged for the 11 discarded actions.

This also points to a **three-layer decoupling principle** that crosses any specific encoding:

```mermaid
flowchart LR
    W["Wire format<br/>(Command DSL / JSONL / Function Calling)"] --> AST["Unified canonical Command AST<br/>(SkydiveAppEvent.Command · 31 primitives)"]
    AST --> G["Pre-execution physical-state guards<br/>(release-first · DisplayFence · Spotlight lock · Watchdog)"]
    G --> EX["Off-main desktop executor<br/>(CommandExecutor · VirtualInput.performOffMain)"]
    EX --> V["Independent visual and end-state verification<br/>(post-action settled screenshot · AX · Eval)"]
    V -->|"end state not reached / diagnostic non-empty"| R["Tier-2 feedback + Tier-3 correction → continuation replan"]
    R --> W
```

**The serialization protocol on the far left can be replaced. The runtime guards in the middle and the end-state verification on the far right cannot be omitted.**

---

## 5. Dimension 5: SFT / RL post-training affinity (strictly separate "format facts" from "hypotheses awaiting verification")

On model post-training, the five-party roundtable specifically emphasizes **academic and engineering honesty**:

> **Fact-boundary statement**: On `origin/main` (`0eb52fc`), what we can confirm is Skydive's 31-command prompt contract, the client streaming parser, and the on-device execution traces of `gpt-6.1-terra`. **We have no internal training evidence that can assert `gpt-6.1-terra` was privately fine-tuned specifically on these 31 text lines.** This section therefore states only **structural affinity facts at the format level**, and lists training gains as verifiable hypotheses and a data contract.

### 5.1 Structural affinity advantages of a compact bare-text DSL

1. **Vendor-unlocked general text continuation**: An action is an ordinary UTF-8 text line. It does not depend on a particular inference vendor's private tool-call special control tokens. When the base model changes, only the stable Tier-1 prefix grammar needs to migrate. It is not hard-coupled to a particular API's tool protocol.
2. **High-density action trajectories and orthogonal probability mass**: Each atomic keyboard/mouse operation is only 3–6 tokens (T13 measured `3.10 tok/action`). After deleting 27 near-synonym compound macros, policy probability mass concentrates on orthogonal atoms (`move` + `click`, `hold` + `move` + `release`). The same context window can hold a longer `Observation → Action Script → Observation` trajectory. In the RL stage this shortens the credit-assignment path and lowers policy-gradient variance.
3. **Unified coordinates and zero mode-switch friction**: All clicks, annotations, and canvases share one screenshot pixel grid. Narration, actions, ink, and VFS patches share one text token distribution. The model does not have to keep switching between natural-language decoding and strict JSON constrained decoding. Together with locked `reasoning.effort = none` (`TerraResponsesClient.swift:1360–1367`), the entire latency budget is given to action throughput.

### 5.2 The opposing hypothesis (a real tradeoff that must not be ignored)

- Frontier general models have already received massive JSON Function Calling and Strict Structured Output post-training, and are naturally good at obeying JSON Schema constraints;
- A custom plain-text DSL needs clearer Tier-1 few-shot examples to stabilize boundary formats (such as the `ink text1` colon syntax and the ban on single-line sticking);
- Longer open-loop action batches raise throughput and also amplify correlation of adjacent wrong actions (the client Watchdog and Fail-Fast must cover this).

### 5.3 A suggested future AST-centric post-training data contract

To keep future high-quality desktop trajectory assets from being locked to any single wire protocol, use a canonical **Command AST** as the sole source of truth and render multi-protocol views from it:

```json
{
  "observation_id": "frame_023",
  "goal": "在搜索框输入指定内容并提交",
  "action": { "kind": "press", "key": "enter" },
  "wire_dsl": "press enter",
  "wire_json": { "command": "press", "key": "enter" },
  "execution_ok": true,
  "screen_changed": true,
  "goal_verified": true,
  "next_observation_id": "frame_024"
}
```

---

## 6. Dimension 6: honest counterexamples and architecture boundaries — when is Function Calling / MCP strictly better?

A good architecture document must draw the boundary honestly, and must not deify a scenario-specific optimum into a universal religion.

First separate three layers that are often conflated:
- **Command DSL**: a compact **expression language** for continuous actions;
- **Function Calling**: an **inference-interface mechanism** by which the model emits structured tool calls;
- **MCP (Model Context Protocol)**: an **open ecosystem protocol** for cross-system tool and resource discovery and secure invocation.

The three are not mutually exclusive. They can be combined orthogonally. The table below draws a clear engineering selection line:

| Typical business and interaction scene | Recommended protocol | Why this choice is required |
|---|---|---|
| High-frequency keyboard/mouse, drag, continuous stepping in games/design software | **Command DSL** | Actions are strictly serial FIFO, sub-line/line-level low latency, high-frequency interruptible, and share a pixel grid with screenshots |
| Real-time on-screen `ink` annotation, whiteboard vector drawing | **Command DSL** | Streaming entrance preview starts right after the colon, zero JSON escaping, flat and compact geometry parameters |
| Process narration + visual answer + local actions interleaved in one stream | **Command DSL** | Presentation and side-effect barriers are arbitrated directly inside one text stream |
| Query orders, inventory, a database, or an authoritative metric | **Function Calling / MCP** | An authoritative structured data source exists; clicking a GUI to query a database is slow and fragile |
| Create a calendar meeting, mutate a CRM/ticket business object | **Function Calling / MCP** | Needs deeply nested parameters, strong enum constraints, an idempotency key, and an authoritative structured receipt |
| Enterprise knowledge retrieval, multi-system cross-app API workflows | **MCP + Function Calling** | Tens to hundreds of third-party tools need runtime dynamic discovery, standardized OAuth, and audit logs |
| Batch-process hundreds of records of the same repeated business operation | **Specialized batch API / Function Calling** | Go straight through a structured batch interface; avoid meaningless GUI physical simulation |
| High-risk payment, deleting production data, submitting an external approval | **Controlled business API + explicit authorization** | Permission isolation, server-side validation, and non-repudiable audit must be independent of the model's output text format |
| A specific base model that stably supports only JSON output | **Existing single-line `appAction` JSON** | Reuse the existing `ReplyStreamParser` fallback channel; no second executor |

> Two in-repo proofs already on hand: `vfs_read` / `vfs_write` have been retired and replaced by in-stream `*** Begin Patch`; `recall_screen` has been retired and handed to client watermark auto-management — showing that as long as something belongs to the local low-latency loop, even if it "looks like a tool," Skydive did not make it a native `function_call`.

### Recommended long-term evolution architecture: dual execution planes (Future Evolution)

> **Status label**: the dual execution planes below are a long-term evolution recommendation for the future. **They are not an implementation already landed in `0eb52fc`** (the current version focuses on the desktop inner loop).

```mermaid
flowchart TD
    U["User voice / text goal"] --> M["Multimodal reasoning model"]
    M --> R{"Execution-plane router"}

    R -->|"must go through a visual UI and continuous physical control"| DSL["Hot path: Streaming Command DSL<br/>(31 orthogonal primitives · line-level streaming · FIFO)"]
    R -->|"an authoritative, authenticatable, auditable business interface already exists"| FC["Business plane: Function Calling / MCP<br/>(dynamic tool discovery · Strict Schema · OAuth)"]

    DSL --> E["Local Desktop Executor<br/>(off-main CGEvent · liquid-glass overlay)"]
    FC --> API["MCP Server / Enterprise Business API"]

    E --> V["Screenshot / AX / physical end state"]
    API --> S["Structured result / idempotency receipt"]

    V --> J["Unified goal end-state verifier"]
    S --> J
    J --> M
```

One routing rule:

> **When a task must be completed through an interface a human eye can see, prefer the desktop Command DSL. When the system already provides a reliable, clearly authorized, auditable semantic API, do not detour through clicking a GUI — go straight to Function Calling / MCP.**

---

## 7. Next falsifiable experiment (four-arm Protocol Bake-Off) and correction of historical wording

### 7.1 Current instrumentation inventory and four-arm comparison design

`Config/TelemetryLogger.swift:162–176` already instruments `protocol.ab_timing` (including `stage`, `command_protocol`, `schema_prompt_chars`, `first_token_ms`, `first_command_dispatch_ms`), and `swift/Tests/CopilotSkydiveTests/Protocol32AndSystemPromptTests.swift:1174–1199` covers the instrumentation contract test. **But `DesktopSession.swift:2980,3466` currently always reports `"skydive_31"`. A cross-protocol on-device two-arm / four-arm measurement has not been run yet.**

To keep this document's core claims **fully falsifiable**, the following **four-arm Protocol Bake-Off** is recommended:

| Experiment arm | Wire protocol | Core comparison question |
|---|---|---|
| **Arm A** | Current plain-text `reply` Command DSL | Production baseline |
| **Arm B** | Compact single-line JSONL (`appAction` / `skydive_v1`) | Hold line-level streaming fixed; isolate the pure JSON serialization format cost |
| **Arm C** | Native Function Calling (31 tools, multiple calls allowed in one response) | Measure native tool protocol under real model affinity, TPM, and interruption |
| **Arm D** | A single batched Function Calling `execute_actions(actions: [...])` | Measure whether a batch tool can offset the 31-tool schema and round-trip cost |

- **Controlled conditions**: share the same model deployment/region/`reasoning.effort = none`, the same initial screenshot and task, the same underlying Command AST and executor, and the same safety guards and end-state verification rules. Measure cold cache and hot cache separately. Recommended coverage: **8 Audio Fixture scenarios × 4 protocols × 10 random crosses = 320 paired experiments**.
- **Core acceptance metrics (11)**: `time_to_first_valid_action`, `time_to_first_effect`, `time_to_first_meaningful_visual`, `actions_before_response_done`, `output_tokens_per_effective_action`, `uncached_input_tokens_per_task`, `model_roundtrips_per_success`, `parse_error_rate`, `wrong_target_rate`, `post_cancel_action_count`, `verified_success_per_dollar`.
- **Protocol-migration trigger gate**: If a future generation of native multimodal models has dedicated Computer-Use action tokens that, without sacrificing interrupt safety and semantic interleaving, stably bring "P50 latency of the first executable increment" below the current "first-line `\n` + `25 ms` injection," and the combined cost per successful task is better, switch decisively. **Until then, keep the `reply` Command DSL as the desktop hot-path baseline protocol.**

### 7.2 Explicit correction of four overly absolute statements in earlier in-repo docs

To keep the Copilot Skydive architecture-doc library at high engineering credibility, the five-party roundtable explicitly records the following four wording calibrations (converge them when older docs are updated):

| Earlier overly absolute wording | Calibrated rigorous engineering wording |
|---|---|
| "Function Calling must do one LLM round trip per action" | **Per-action serial orchestration** pays $N$× RTT. Batch tools and multi-tool calls can relieve round trips, but they introduce incremental commit, partial abort, and `call_id` state-machine complexity |
| "Command DSL has zero schema cost" | Skydive **does not send a separate `tools[]` JSON Schema**, but the 31-primitive protocol still occupies `8,723 chars` of static Tier-1 System Prompt (highly cacheable, and it avoids the TPM amplification of a much larger `tools[]`) |
| "DSL saves 60%–75% generation tokens versus JSON tool calls" (originally at `streaming-command-interpreter-architecture.md:137`) | On two representative sequences, DSL reduces **`61.4%–68.1%` UTF-8 bytes** versus general JSONL / batch JSON. The 40-step on-device measurement is `124` output tokens (`3.10 tok/action`). **The real token-saving ratio on the same model in a two-arm measurement awaits the four-arm Bake-Off.** A specialized batch tool can beat a general DSL on pure byte density |
| "DSL naturally matches `gpt-6.1-terra` post-training better" | A unified orthogonal line protocol has a clear format-level trajectory-density advantage and zero vendor lock-in, but **current repo source cannot prove the target model was specially fine-tuned on these 31 commands** |

---

> **Series navigation**: [`skydive-architecture-topics-roadmap.md`](./skydive-architecture-topics-roadmap.md) · [`dsl-design-and-33-to-31-evolution.md`](./dsl-design-and-33-to-31-evolution.md) · [`streaming-command-interpreter-architecture.md`](./streaming-command-interpreter-architecture.md) · [`barge-in-and-sse-interruption-architecture.md`](./barge-in-and-sse-interruption-architecture.md) · [`cascaded-asr-llm-vs-voice-live-architecture.md`](./cascaded-asr-llm-vs-voice-live-architecture.md) · [`multi-agent-roundtable-ai-best-practices.md`](./multi-agent-roundtable-ai-best-practices.md)
