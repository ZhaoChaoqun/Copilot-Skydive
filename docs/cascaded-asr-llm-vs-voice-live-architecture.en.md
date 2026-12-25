> 🌐 Language: [English](./cascaded-asr-llm-vs-voice-live-architecture.en.md) | [简体中文](./cascaded-asr-llm-vs-voice-live-architecture.md)

# Choosing a Voice and Vision Orchestration Architecture for Copilot Skydive: Client-Owned Cascaded (Standalone ASR + Direct Responses API Access) vs. Unified Voice Live

> **Scope and evidence**: This document records the consensus of a five-way engineering roundtable (GitHub Copilot + Claude Code + OpenAI Codex + Gemini CLI + Grok CLI) on the real-time voice and vision architecture for Copilot Skydive. It addresses three engineering questions: **(1) Why choose a cascaded pipeline built into the client over a unified Voice Live session today? (2) What P0/P1/P2 changes would `voice-agent-orchestrator` and the public protocol need before we could move back to unified Voice Live? (3) What would mark the strategic turning point, and what quantitative acceptance gates and three-stage rollout would govern the migration?**
>
> - **Source review baseline (2026-12-24)**: `Copilot-Skydive` `origin/main` (`cad38b8`, including TPM chain protection and the speculation circuit breaker in PR #62, plus PR #65 and PR #66); `voice-agent-orchestrator` (VAO for short) `origin/main` (`dbc7a8365` / `4782ba21f`).
> - **Production telemetry**: The local device log `events-20261224.jsonl`, with detailed reconciliation of two complete sessions on real hardware, `054f2e37` and `5f1ef3af`.
> - **Path conventions**: Swift paths below are relative to `swift/Sources/CopilotSkydive/`. VAO Python paths are relative to `src/voice_agent_orchestrator/` (`configs/` and `docs/` are relative to the VAO repository root). The local VAO source reflects the repository's mainline implementation. It does not establish that every Azure production region has deployed the same capabilities.
>
> Other architecture deep dives in this series: [`barge-in-and-sse-interruption-architecture.md`](./barge-in-and-sse-interruption-architecture.md) · [`dsl-design-and-33-to-31-evolution.md`](./dsl-design-and-33-to-31-evolution.md) · [`streaming-command-interpreter-architecture.md`](./streaming-command-interpreter-architecture.md) · [`multi-agent-roundtable-ai-best-practices.md`](./multi-agent-roundtable-ai-best-practices.md)

---

## Executive Summary and Key Clarifications

### 1. A fact to establish first: we already use Azure Voice Live

Copilot Skydive still runs **100% on Azure**. We have neither bypassed Voice Live nor built a replacement: ASR uses the standalone Azure Voice Live transcription endpoint, and the LLM connects directly to the Azure Foundry Responses API.

```text
ASR（Azure Voice Live 独立转录端点）:
  wss://<resource>.cognitiveservices.azure.com/voice-live/realtime?api-version=v1&intent=transcription
  model = mai-transcribe-2-streaming

LLM（Azure Foundry Responses API 直连）:
  POST https://<resource>.openai.azure.com/openai/v1/responses
  model = gpt-6.1-terra (SSE, store=true, previous_response_id, prompt_cache_key)
```

Source references: `Audio/AzureTranscriptionClient.swift:898–969`, `Transport/TerraVoiceDirectTransport.swift:164–208`, `Transport/TerraResponsesClient.swift:1014–1021`, `Config/EnvConfig.swift:350–365,428–469`.

**The architectural question has always been who owns the control plane for desktop tasks, not whether to use Voice Live**:

- **Current split architecture (Client-Owned Cascaded)**: Voice Live handles only standalone streaming transcription (`intent=transcription`). The native macOS client (`DesktopSession` + `TerraResponsesClient` + `SessionCaptureCoordinator`) **manages conversation context, the visual frame lifecycle and the Prompt Cache chain, decides when to commit speculative responses or preempt work by canceling it, and controls transactions with desktop side effects**.
- **Alternative (Unified Voice Live Cascaded)**: A single `/voice-live/realtime` WebSocket fronts a `CascadedPipeline` (`pipelines/cascaded.py`) that handles speech, screenshots, LLM inference and conversation history together.

**Consensus of the five participants**:
1. **Today (Phase 1)**: Retain the split architecture of **standalone Voice Live transcription + direct client access to the Foundry Responses API**. Continue improving client telemetry, image watermarks, the speculation circuit breaker and regression tests with real audio fixtures.
2. **Medium term (Phase 2)**: Extend `voice-agent-orchestrator` and the public protocol with the P0/P1 primitives the desktop agent needs, as detailed in Part B. Priorities include forwarding streaming ASR with manual endpointing, stateful Responses chaining, image-block pruning and two-phase speculative commits. Add a **Voice Live Shadow Backend** behind the `RealtimeTransport` protocol to compare both paths on identical inputs.
3. **Long term (Phase 3)**: The strategic turning point is **a single model that interleaves native real-time audio and video processing with reasoning (Native Audio+Video-in → Thinking + DSL Out)**. Once all quantitative gates pass, migrate in controlled stages: `5% → 25% → 100%`.

---

### 2. Seven corrections to the 2026-12-21 notes (do not reuse superseded claims)

On 2026-12-24, a line-by-line review of the latest `Copilot-Skydive` and `voice-agent-orchestrator` source identified **7 claims in the earlier notes that the current code contradicts or that need qualification**. The table below is the source of truth for the rest of this document. **The superseded claims must not be carried forward.**

| # | Claim in the 2026-12-21 notes (outdated or imprecise) | Facts verified against the 2026-12-24 source (authoritative baseline) | Key source references |
|---|---|---|---|
| **1** | “Voice Live does not support text-only Zero-TTS and always requires speech synthesis.” | **Voice Live already supports Zero-TTS (`output_modalities: ["text"]`)**. With `session.modalities == {"text"}` the synthesizer is unset. Setting `response.modalities == {"text"}` for a single turn also sets `suppress_audio` and forwards only text deltas. The real gap is that **the default session profile still targets voice conversations** (default `{"audio","text"}`, automatic `create_response`, a single-active-response lock, teardown after 900s of inactivity and tool projection). TTS can be disabled. | `types/ga_interface_types.py:1588–1605`<br>`pipelines/cascaded_helpers/speech_output_coordinator.py:120`<br>`pipelines/cascaded_helpers/response_generator.py:1784–1799,3657–3666` |
| **2** | “Voice Live supports neither `conversation.item.delete` nor multiple images.” | **Cascaded implements `conversation.item.delete` for entire messages and supports multiple images via `input_image` + `detail`**. Although the base class at `pipelines/interface.py:467–474` still throws an unsupported-operation exception, the WebSocket dispatcher and Cascaded `ConversationItemHandler` do delete entire messages. The gap is **the inability to replace an individual `input_image` content block with an archive marker**. Deleting the entire message also destroys the anchors for user intent and execution results. | `server/websocket_server.py:4502–4526`<br>`pipelines/cascaded_helpers/conversation_items.py:672–707,773–779`<br>`rtclient/models.py:253–267`, `types/context.py:94–135`<br>`components/chat_bot/chat_responses.py:748–769` |
| **3** | “Cascaded / Bridge do not support `response.cancel`.” | **Both Cascaded and Bridge implement `response.cancel`**, including targeted cancellation and timeout handling. Canceling a Cascaded response also stops TTS. The obstacle to speculative inference and immediate preemption is **the admission lock that allows only one active response** (`conversation_already_has_active_response`), not a missing cancellation API. | `pipelines/cascaded.py:4393–4427`<br>`pipelines/cascaded_helpers/response_lifecycle.py:208–232`<br>`pipelines/bridge_pipeline.py:1244–1284` |
| **4** | “Voice Live has no speculative inference mechanism at all.” | **VAO already has infrastructure for EOU-driven speculation**. When `try_start_speculative_llm_call` sees `output.eou_status == "speculative"` with automatic responses enabled, it copies the context, starts inference early and supports promotion. The gap is that **MAI partial ASR results neither enter `ChatContext` nor trigger the LLM**, so this path cannot support Skydive's joint speculation on a stable partial transcript and a read-only screenshot from the client. | `pipelines/cascaded_helpers/response_generator.py:1988–2044,2187–2209`<br>`docs/transcription/mai-transcribe-2-phase3-internal-processing.md:234–238` |
| **5** | “`store=False` means a 0% Prompt Cache hit rate, and a high hit rate prevents 429s.” | **Both claims are imprecise**: ① `store=False` does not rule out implicit prefix caching by the underlying model. What is missing is explicit control over incremental chaining with `previous_response_id`, routing via `prompt_cache_key` and the watermarks that trigger batch pruning. ② **Azure still counts `cached_tokens` against the TPM rate limit**. Sessions on real devices with 90%+ cache hit rates still encounter 429s. Monitor cache hits, cost and TPM throttling separately. | `components/chat_bot/chat_responses.py:430,841–878`<br>`events-20261224.jsonl` (`054f2e37` / `5f1ef3af`) |
| **6** | “Skydive dynamically switches `reasoning.effort` (`none ↔ low`) on each turn in production.” | **Production currently fixes `reasoning.effort` at `.none`**. `TerraResponsesClient.recommendedEffort` always returns `.none`. Its comments explicitly state that switching `none → low → none` mid-session drops the Azure server-side KV Prompt Cache hit rate to 0%, adding `+600–1,500 ms` per turn. At the `response.create` layer, VAO Cascaded rejects the `reasoning` parameter outright. | `Transport/TerraResponsesClient.swift:1357–1377`<br>`pipelines/cascaded.py:396–404,4186–4197` |
| **7** | “Local transcription goes dormant after `900s`, the client includes `recall_screen` / `run_bash`, and the region is hardcoded to `japaneast`.” | **The client's default transcription dormancy timeout is `60s`** (`900s` is the VAO server watchdog `DEFAULT_SESSION_IDLE_TIMEOUT_S`). Neither `recall_screen` nor `run_bash` belongs to the current contract of 31 canonical commands. The client configures the region dynamically through `EnvConfig.azureEndpoint` and normalizes `.cognitiveservices.azure.com` to `.openai.azure.com`. The repository does not hardcode `japaneast`. Also, the 2026-12-21 figures of `1,564 ms vs 1,848 ms` are historical benchmarks for direct request modes. They must not be cited as formal end-to-end A/B results for Voice Live vs. direct access. | `Config/EnvConfig.swift:552–561`<br>`Audio/AzureTranscriptionClient.swift:69,95`<br>`types/defaults.py:593`<br>`Transport/TerraResponsesClient.swift:1275,1327–1330` |

---

## Part A — 10 Decisive Reasons in the Source for Choosing Client-Owned Cascaded Today

Start with the overall topology to see who owns the control plane in each architecture:

```mermaid
flowchart TB
    subgraph Split["Current architecture: standalone Voice Live transcription + Client-Owned Cascaded"]
        direction TB
        MIC1["Microphone 24kHz PCM16"] --> VAD1["Local CoreML Silero VAD<br/>+ 220ms stepped Smart-Turn v3.2"]
        VAD1 -->|"append during speech<br/>Smart-Turn triggers commit"| ASR1["Azure Voice Live standalone transcription<br/>intent=transcription<br/>mai-transcribe-2-streaming"]
        ASR1 -->|"Partial / Final"| DS1["DesktopSession<br/>(31-command streaming interpreter · Zero-TTS · epoch-based stop)"]
        SCR1["ScreenCaptureKit<br/>(MAD static-frame deduplication · 1056px)"] --> DS1
        MEM1["VFS Memory<br/>(frozen Tier-1 snapshot)"] --> DS1
        DS1 -->|"store=true + previous_response_id<br/>+ prompt_cache_key + 12→4 watermark"| TERRA1["Foundry Responses API<br/>gpt-6.1-terra (HTTP/2 SSE)"]
        TERRA1 -->|"Line and partial-line deltas"| DS1
        DS1 -->|"Off-Main CGEvent + Liquid Glass"| OS1["Actual final macOS desktop state"]
        OS1 -->|"5–20 rounds of vision-only feedback"| SCR1
    end

    subgraph Unified["Alternative: Unified Voice Live Cascaded (pipelines/cascaded.py)"]
        direction TB
        MIC2["Microphone PCM16"] --> WS2["Single WS /voice-live/realtime<br/>(900s session watchdog)"]
        WS2 --> BUF2["AudioProcessor PassThrough<br/>Buffers until commit by default when turn_detection=null"]
        BUF2 --> PIPE2["CascadedPipeline<br/>Single-active-response lock · full ChatContext replay"]
        PIPE2 --> BOT2["OpenAIResponsesChatBot<br/>store=false · no previous_response_id / cache key"]
        BOT2 --> UP2["Upstream LLM<br/>(gpt-6.1-terra not registered in model-config)"]
        UP2 --> PIPE2
        PIPE2 -->|"Optional TTS/Avatar · tool projection"| WS2
    end
```

### A1. [New P0 finding] The two `turn_detection=null` paths are not equivalent: unified Cascaded buffers audio by default, eliminating streaming ASR overlap and the speculation window

This is the most consequential new finding from our line-by-line audit across both repositories. **It matters more than the latency of an extra network hop.**

Engineering discussions often start from this assumption: “Set `turn_detection` to `null` in Unified Voice Live Cascaded, keep Smart-Turn local on the client and send `input_audio_buffer.commit`, and speech recognition will have exactly the same timing as it does today.” **The source proves otherwise**:

```mermaid
flowchart LR
    subgraph Standalone["A. Current standalone transcription proxy (pipelines/transcription.py)"]
        direction LR
        S1["input_audio_buffer.append<br/>(during speech)"] --> S2["_proxy.push_audio(audio)<br/>Stream immediately to MAI"]
        S2 --> S3["Continuous output during speech<br/>delta / intermediate"]
        S3 --> S4["Smart-Turn triggers commit<br/>→ _proxy.commit()"]
        S4 --> S5["Final arrives quickly<br/>(ASR computation already overlapped with speech)"]
    end

    subgraph CascadedNoVAD["B. Unified Cascaded + turn_detection=null (default path)"]
        direction LR
        C1["input_audio_buffer.append<br/>(during speech)"] --> C2["PassThrough(buffer_audio=True)<br/>because never_buffer_audio=False and vad_type=='none'"]
        C2 --> C3["Audio stays buffered in memory<br/>No streaming overlap during speech"]
        C3 --> C4["Client sends commit<br/>→ _input_buffer.flush()"]
        C4 --> C5["Recognizer receives the entire segment only at the end<br/>Shorter partial speculation window and higher first-turn latency"]
    end
```

- **Current standalone transcription proxy (streaming overlap)**:
  - On the client, `Audio/AzureTranscriptionClient.swift:1986–2028` continuously sends `decision.chunksToSend` once Silero detects speech, then sends a separate `input_audio_buffer.commit` at the end of the utterance.
  - In VAO at `pipelines/transcription.py:724–745`, `_process_manual_proxy_audio` handles each `append` by calling `await self._proxy.push_audio(audio)` directly and handles `commit` separately by calling `await self._proxy.commit()` (`pipelines/turn_based_transcription.py:1736–1766,1806–1809` dispatches to the streaming proxy for the selected model). **ASR computation overlaps with the user's speech, so stable partial transcripts can arrive while the user is still speaking.**
- **Unified Voice Live Cascaded path (buffered until the end of the utterance by default)**:
  - When `components/audio_processor/processor_chain_factory.py:817–833` builds the processor chain for Cascaded, it always passes **`never_buffer_audio=False`**.
  - In the same file, `:956–968` determines whether to buffer: `buffer_audio = not options.never_buffer_audio and options.vad_type == "none"`. As a result, whenever server-side VAD is off (`turn_detection=null`), `PassThrough` (`components/audio_processor/audio_primitives.py:682,710–725`) enables `buffer_audio=True` and holds the entire utterance in a local buffer.
  - Only when the client sends a manual `commit` does `components/audio_processor/pipelines/cascade.py:223–242` call `await self._input_buffer.flush(item_id=item_id)` to flush the entire audio segment to the recognizer at once.
  - VAO's own design document, `docs/transcription/mai-transcribe-2-phase3-internal-processing.md:339`, states this explicitly: *“Local-VAD mode uploads audio during speech; no-VAD mode forwards the buffered segment before client COMMIT finalization.”*

| Audio path | Streams audio to ASR during speech | Client Smart-Turn controls the end of the utterance | Stable partial transcripts can trigger speculation during speech |
|---|---|---|---|
| Current standalone MAI streaming transcription proxy | ✅ Streams during speech (`push_audio`) | ✅ | ✅ |
| Unified Cascaded + `turn_detection=null` (current behavior) | ❌ Buffers until commit, then calls `flush` | ✅ | ❌ Window severely compressed |
| Unified Cascaded + server-side VAD | ✅ | ❌ Server controls endpointing (default 500ms of silence) | ❌ MAI partials neither enter `ChatContext` nor trigger the LLM |

**Conclusion**: Carrying `turn_detection=null` over unchanged to unified Cascaded would turn recognition that now runs in parallel with speech into a serial wait at the end of the utterance. It would also eliminate the TTFT-4 window for speculation on partial ASR results. All five participants elevated this issue to **migration priority P0-1**.

---

### A2. Fundamentally different execution topologies: a multi-round visual Observe–Act control loop vs. a turn-based voice conversation

| Dimension | Unified Voice Live conversation mode | Copilot Skydive desktop agent |
|---|---|---|
| **Inputs** | Continuous speech, conversation messages | Speech + dynamic desktop screenshots + AX diffs + window/display state + feedback on side effects of the previous step |
| **Outputs** | Speech audio (default), text, Function Tool, Avatar | A 31-command line-oriented plain-text DSL, `ink text1` visual capsules streamed a partial line at a time, Liquid Glass overlays (**Zero-TTS**) |
| **Basic unit of work** | Speech Turn → Single Response | 1 User Turn → **5–20 vision-only rounds in an Observe–Act feedback loop** |
| **Interruption semantics** | Cancel the response and truncate TTS audio at the playback position (`truncated_audio_end_ms`) | `<5 ms` epoch-based stop (`TurnEpochCoordinator`), discard queued commands, release held keys and mouse buttons in reverse order, and distinguish rollback before any side effects from handoff after partial execution |
| **Success criterion** | The model finishes generating a reply | **The actual final state of the macOS desktop** satisfies the user's intent (e.g., the window has focus, text is saved to disk or the drawing is complete) |

- At `Skydive/DesktopSession.swift:3847`, `finalizeCurrentResponse` waits for the FIFO command queue to drain and all asynchronous VFS patches to be written to disk after each model SSE stream ends. If no `stop` has appeared and an external action or recoverable error occurred, the client immediately starts the next cycle: stabilize the frame, capture the screen, assemble the Tier-2 header and request another round of vision-only inference.
- Voice Live already supports suppressing speech synthesis via `output_modalities: ["text"]`, but the default loop of a unified session still assumes “one spoken turn → one assistant reply.” A single spoken instruction can generate 10+ rounds of vision-only feedback that require neither further speech recognition nor TTS. Routing all those rounds through a voice orchestrator adds an extra hop for state synchronization and serialization.

---

### A3. Executing a 31-command, line-oriented plain-text DSL as it streams vs. the round-trip cost of JSON tool calling

Copilot Skydive replaces the JSON function calling typical of GUI agents with a compact **line-oriented plain-text protocol with 31 primitives** (see [`dsl-design-and-33-to-31-evolution.md`](./dsl-design-and-33-to-31-evolution.md) and [`streaming-command-interpreter-architecture.md`](./streaming-command-interpreter-architecture.md)):

- **0 tokens of JSON Schema overhead**: `Skydive/SkydiveAppEvent.swift:10–52` and `Skydive/SkydiveSystemPrompt.swift:69,195–223` specify how natural-language narration and compact commands such as `move 640,360`, `click`, `hotkey spotlight`, `sleep 250`, `text Notes`, `press enter` and `ink text1 ...:正文` (where the Chinese placeholder stands for the body text) share a single plain-text SSE stream. A step takes only ~3 tokens.
- **Streaming execution at line and partial-line granularity**: In `DesktopControl/DesktopCommandSyntax.swift`, the `ReplyStreamParser` dispatches real OS actions as each `\n` arrives, without waiting for the full response to close. Even before the `\n` arrives, `classifyPartialLine` / `parsePartialInkText1` drive the bottom narration capsule and the `ink text1` capsule's 265ms entrance animation in parallel (TTFT-3).
- **Mismatch with Voice Live tool projection**: `components/chat_bot/chat_responses.py:604–615` maps session tools to standard Responses `function` tool calls. Running frequent multi-step desktop operations through conventional function-calling round trips would require a complete JSON object at each step and multiply the 500–2,000 ms multimodal TTFT cost (the 1-tool-per-turn round-trip penalty). Even if the client uses only `response.output_text.delta`, the server must avoid sentence buffering or rewriting for spoken delivery and preserve newlines, spaces and `*** Begin Patch` boundaries exactly.

---

### A4. Prompt Cache, incremental chaining with `previous_response_id` and production cache measurements

**Keep these three independent mechanisms distinct**:

| Mechanism | Actual engineering benefit | What you must **not** assume |
|---|---|---|
| `previous_response_id` chaining | The client sends only new items after `syncedItemCount` and reuses the server-side conversation chain, avoiding retransmission of historical Base64 screenshots in each request body. | Historical tokens still count toward billing and TPM quotas; they do not become free. |
| `prompt_cache_key` (≤64 characters) | Provides a routing affinity hint for the frozen Tier-1 system prompt + `<user_memory>` + stable prefix. | A 100% hit rate is not guaranteed. Changing the prefix or switching `reasoning.effort` can still invalidate the cache. |
| Batch pruning of visual history | Limits context length and curbs quadratic growth in token and TPM usage over long sessions. | When pruning changes the historical prefix, the client must explicitly call `resetServerChain()` to rebuild the chain. |

**Current client implementation (`Transport/TerraResponsesClient.swift:1606–1658`)**:

```json
{
  "model": "gpt-6.1-terra",
  "instructions": "<frozen Tier-1 system prompt + user_memory snapshot>",
  "input": "<only new delta items after syncedItemCount>",
  "stream": true,
  "store": true,
  "previous_response_id": "<last healthy server response id>",
  "prompt_cache_key": "<stable conversation key (<=64 chars)>",
  "reasoning": { "effort": "none" },
  "max_output_tokens": 1024
}
```

**Current VAO implementation (`components/chat_bot/chat_responses.py`)**:
- `:430` sets `_uses_local_response_state = language_model.uses_responses_api`.
- `:875–876` in `_add_reasoning_params` hardcodes **`request["store"] = False`**.
- At `:632–670, 841–868, 1265–1274`, VAO first applies its local pruning policy to `ChatContext` on each turn, then **rebuilds the entire context as `input`** and resends it upstream. Nowhere in the file does it send `previous_response_id` or forward `prompt_cache_key`.

#### Production cache measurements (recalculated from `events-20261224.jsonl`)

**1. On-device session `054f2e37` (9 consecutive steps in a desktop task)**:

| Step | Input Tokens | Cached Tokens | Cache hit rate per step |
|---:|---:|---:|---:|
| 1 | 3,483 | 2,340 | 67.18% |
| 2 | 4,438 | 3,480 | 78.41% |
| 4 | 6,266 | 5,333 | 85.11% |
| 6 | 8,094 | 7,193 | 88.87% |
| 8 | 10,213 | 9,281 | 90.87% |
| 9 | 11,144 | 10,210 | **91.62%** |
| **Total across 9 steps** | **65,454** | **56,626** | **86.51%** |

**2. On-device session `5f1ef3af` (aggregate of 42 requests with usage data in a long chain)**:
- Total `input_tokens`: **786,210**
- Total `cached_tokens`: **709,229**
- **Weighted cache hit rate: 90.21%**; **median per-request hit rate: 94.39%**.

> **Engineering caution**: Even the session above with a 90%+ hit rate encountered HTTP 429 in practice. **Azure Prompt Cache significantly reduces TTFT and the unit cost of input, but `cached_tokens` still count toward the deployment's TPM (Tokens Per Minute) admission quota**. A high hit rate alone offers no protection. Use the image watermarks in A5 below to keep the absolute volume of `input_tokens` under strict control.

---

### A5. Semantics-aware image watermarks and static-frame deduplication: `12→4` / `>=6→2` / MAD `< 2.0` vs. coarse truncation from the start of history

A single desktop screenshot at the default width of `1056px` (`Config/EnvConfig.swift:634–643`) costs `~930` tokens. In a complex GUI task spanning 15–20 steps, cumulative input volume and TPM grow quadratically without fine-grained management of visual context. PR #62 introduced three layers of control on the client:

| Policy layer | Exact behavior and thresholds | Source references |
|---|---|---|
| **In-task batch watermark (`12 → 4`)** | While a task runs, the client strictly appends new items to preserve the cached prefix. When the retained screenshot count reaches `12`, it replaces the oldest images in place in one batch with the text marker `[previous screenshot archived]` and keeps only the latest `4` images. This refreshes the KV cache roughly once every 8 images, avoiding the cache misses caused by dropping the oldest item at every step of a sliding window. | `Transport/TerraResponsesClient.swift:143–152,327–361,2245–2270` |
| **Proactive compaction at turn end (`≥ 6 → 2`)** | When a user turn completes normally and the client returns to idle (`completeActiveTurn` → `compactAfterCompletedTurn()`), a retained screenshot count of `≥ 6` triggers compaction to the latest `2` images. The client deliberately calls `resetServerChain()` to free up TPM capacity for the next instruction. | `Transport/TerraResponsesClient.swift:2404–2416`<br>`Skydive/DesktopSession.swift:4150–4153` |
| **Static-frame deduplication for `sleep`-only batches (MAD `< 2.0`)** | `SleepScreenSnapshot` checks for an exact match in display ID, screen rectangle, DPI scaling, foreground PID, window ID and window frame. If these match and the maximum block-wise mean absolute difference between thumbnails (`thumbnailMaxBlockMAD`) is **`< 2.0`**, the client sends `[Screen unchanged after sleep]` instead of attaching a new JPEG, saving ~930 tokens and the work of encoding and uploading a frame. | `Skydive/SessionCaptureCoordinator.swift:369–415`<br>`Skydive/DesktopSession.swift:4101–4130` |
| **Speculation image budget (skip at `≥ 8`)** | `speculativeSkipReason` skips speculation on partial ASR results when `activeImageCount >= 8` or during a rate-limit cooldown. This keeps a speculative miss in an image-heavy context from triggering TPM throttling. | `Transport/TerraResponsesClient.swift:2399–2402` |

**The gap in VAO today**: Voice Live can delete an entire message with `conversation.item.delete` and supports basic truncation policies (`components/chat_bot/history_truncation.py:277–308` supports `auto`, `disabled`, `last_messages` and `retention_ratio`). However, **it cannot replace a specific image content part with placeholder text**. Deleting the whole message removes the user's instruction and the command execution summary along with it. A sliding window that truncates the oldest messages would repeatedly break the cached prefix as each step adds another image.

---

### A6. Overlapping computation across layers from TTFT-1 through TTFT-4, with on-device latency measurements

The client controls four pipelines: microphone input, local CoreML models, screen capture and HTTP/2 SSE. This lets it reduce end-to-end latency at four levels. In implementation order, the changes landed as TTFT-1 in PR #48, KV Warmup in PR #49, TTFT-3 in PR #50 and TTFT-4 in PR #53:

| Optimization | Core mechanism and exact parameters | Source references | How VAO currently differs |
|---|---|---|---|
| **TTFT-1 · Stepped local endpointing** | 24kHz mono PCM16 in 40ms chunks. CoreML **Silero VAD v6.2.0** + **Smart-Turn v3.2**: early endpointing after **220ms** of silence at high confidence (`≥ 0.92`), a standard probe at **340ms** (`≥ 0.50`), a recheck after 150ms, a hard cap of 1200ms and protection for faint speech onsets. With 40ms chunks the probes actually fire at about 240ms / 360ms. | `Audio/AudioEngine.swift:85–86`<br>`Audio/SileroVADDetector.swift:51`<br>`Audio/HybridVoiceActivityDetector.swift:141,166–169,745–782`<br>`Config/EnvConfig.swift:478–479` | In VAO, `types/defaults.py:796–813` defaults to **500ms** of silence for both Server VAD and Azure Semantic VAD (200ms is only a legacy fallback setting). The public standalone transcription model at `types/ga_transcription_interface_types.py:188–206,231–240` declares only `server_vad` / `null`. After cloud VAD detects the endpoint, the service must still commit and wait asynchronously for the final transcript (`components/speech_recognition/speech_recognition_realtime_transcription_session.py:56–70,267–288`). |
| **TTFT-2 · Tier-1 KV Prefix Warmup** (PR #49) | At speech onset the client sends a lightweight warmup request with `stream=false, store=false, max_output_tokens=16` and no screenshot. It uses exactly the same `(model, instructions, prompt_cache_key, reasoning)` prefix as a regular request without writing to the main conversation chain. It skips warmup automatically if the prefix is already warm or a real request is underway. | `Transport/TerraResponsesClient.swift:1019,1766–1790,1812–1818,1886–1924` | VAO's `pipelines/cascaded.py:2704–2708` and `components/chat_bot/chat_responses.py:1193–1222` call `warmup_connection_models_list()`. This only eliminates the connection cold start and **does not prefill the KV prefix for the actual request**. |
| **TTFT-3 · Streaming visual output before a line is complete** (PR #50) | Bottom narration appears with the first character. As soon as the colon in `ink text1` arrives, the 265ms liquid capsule entrance animation starts in parallel with character-by-character rendering. On `response.incomplete`, the client automatically discards the truncated final line to prevent malformed commands. | `Skydive/DesktopSession.swift:2952–2997,3663–3678` | VAO supports `response.output_text.delta` (`types/ga_interface_types.py:1184–1190`), but we still need to verify the timing of unbuffered forwarding and whether incomplete-response boundaries survive intact. |
| **TTFT-4 · Isolated speculation combining partial ASR and a desktop snapshot** (PR #53) | When the idle client detects a stable partial transcript (text stability and trailing silence both `≥ 160ms`), it uses an isolated conversation window snapshot to send a **read-only screenshot + partial text** directly over a separate SSE stream. It buffers all output and prohibits external actions. When the final transcript arrives, the client performs a 0ms local check of `(frontmostPID, frontmostWindowID, liveDisplayID, memoryRevision, strictPromotionKey)`, then either promotes the response atomically or discards it with a targeted `RST_STREAM`. | `Audio/AzureTranscriptionClient.swift:373,386,622–635`<br>`Skydive/DesktopSession.swift:1990–2035,2201–2257,2493–2569`<br>`Transport/TerraResponsesClient.swift:2437–2548,2633–2649` | VAO's `try_start_speculative_llm_call` depends on `eou_status == "speculative"`, and MAI partials do not enter `ChatContext`. More fundamentally, **the server cannot capture the client's screen and foreground window state in real time at the instant the user pauses**. |

```mermaid
sequenceDiagram
    autonumber
    participant U as User
    participant A as Voice Live standalone transcription<br/>(MAI Streaming)
    participant C as DesktopSession<br/>(local context checks)
    participant T as Terra Responses API<br/>(gpt-6.1-terra)
    participant D as macOS desktop

    U->>A: Continuous speech (stream via push_audio while speaking)
    A-->>C: delta / intermediate (text stability and trailing silence >= 160ms)
    Note over C: Check idle state · no cooldown · activeImageCount < 8<br/>Freeze read-only screenshot + window identity snapshot
    C->>T: [Isolated speculative stream] Partial text + read-only screenshot (main chain unchanged)
    T-->>C: SSE delta (buffer only, no external actions, no writes to main history)
    U->>A: Smart-Turn detects endpoint at 220ms → commit
    A-->>C: completed final transcript
    alt strictPromotionKey and (PID, WindowID, DisplayID, memoryRevision) all match
        C->>C: Atomic promotion (check version, reject failed/truncated streams, transfer ownership)
        C->>D: Replay buffered deltas in order and execute confirmed commands as they stream
    else Transcript changed or foreground window/display switched
        C->>T: Target speculative ID with URLSessionDataTask.cancel() (HTTP/2 RST_STREAM)
        C->>T: Start a regular request with the final text (recapture screen if needed)
    end
```

> **Cost and isolation boundaries**: Before promotion, TTFT-4 guarantees **100% isolation from the client's main conversation history, memory and external desktop side effects**. It does **not** imply zero cloud computation or zero TPM usage.

#### On-device latency measurements (recalculated from `events-20261224.jsonl` · session `5f1ef3af`)

| Latency milestone | Valid samples | Median | Engineering interpretation |
|---|---:|---:|---|
| Local endpoint latency (Silero + Smart-Turn) | 21 | **255.9 ms** | Close to the theoretical limit imposed by the 220ms stepped threshold and alignment to 40ms frames |
| `commit` → final ASR result returned | 19 | **322.8 ms** | Time to finish recognition after overlapping speech and standalone streaming transcription |
| Last voiced audio → final ASR result received | 19 | **619.7 ms** | Total time for the speech front end to finish processing |
| **Terra first token (multimodal time to first token)** | 44 | **1,975.8 ms** | **The single largest bottleneck on the current end-to-end critical path** |
| Shadow speculative lead | 19 | **371.0 ms** | Typical amount of work that can overlap within the speculation window |

In that same session, the 2 speculative hits started **1,147.2 ms** and **346.8 ms** early. There were also **13 `text_mismatch` events and 1 cancellation**. This historical session used the old 24-image watermark and serves as a baseline from before PR #62. The measurements establish two points: **① Speculation delivers substantial, measurable latency savings. ② Without the client's circuit breaker after 2 consecutive mismatches (`Skydive/DesktopSession.swift:1950–1969`) and its `activeImageCount >= 8` gate, speculation amplifies TPM consumption.** Only the client-side feedback loop currently coordinates these controls at millisecond granularity.

---

### A7. Generation-based preemption, lock-free interruption, and transactional rollback with `prePrunePrefix` to preserve the response chain on 429s

When users frequently interrupt the agent and quotas fluctuate, the desktop agent needs a single transaction boundary with four guarantees: **the old stream becomes invalid immediately, the new stream can start without waiting for the old connection to drain, background inference can never execute desktop actions without authorization, and a 429 preserves the warm response chain**:

- **Client-side preemption by generation and cancellation of individual streams**:
  - Direct calls to the Responses API bypass the Voice Live session-level busy lock. The client still maintains a single foreground execution stream and supports safe preemption through monotonically increasing `responseGeneration` and `conversationStateVersion` values and a separate ID for speculative inference (`Transport/TerraResponsesClient.swift:2283–2298,2384–2393`, `Skydive/DesktopSession.swift:2552–2569`).
  - To cancel an in-flight stream, the client calls `URLSessionDataTask.cancel()`, which sends a single HTTP/2 `RST_STREAM` and keeps the underlying TCP + TLS 1.3 + HTTP/2 connection pool alive (see [`barge-in-and-sse-interruption-architecture.md`](./barge-in-and-sse-interruption-architecture.md)). Local cancellation is extremely fast, but it cannot guarantee that remote computation stops within 0 ms or undo a physical click that has already taken effect.
- **Custom `prePrunePrefix` rollback to preserve the response chain on 429s and a global cooldown gate (PR #62)**:
  - If appending a turn triggers batch pruning at the `12→4` image watermark, `syncChainAfterWindowAppend` (`Transport/TerraResponsesClient.swift:2245–2259`) takes an extra step **before** calling `resetServerChain()`: it saves a snapshot of the healthy pre-pruning state, `(window, lastServerResponseID)`, in `prePrunePrefix`;
  - If the request then encounters an HTTP 429 or an SSE `rate_limit_exceeded` event (`:3177–3180,3463–3467`), `rollbackInFlightResponseItems(rateLimited: true)` (`:1536–1565`) removes only the failed turn’s unsynced user items and uncached screenshots. It also **automatically restores `prePrunePrefix`**, preserving the warm chain’s `lastServerResponseID` and `syncedItemCount` (telemetry: `preserved_chain: true`);
  - Only if the stream has emitted no tokens and `Retry-After ≤ 10s` does the client allow up to 1 retry within the same generation (`:3075–3114`);
  - The shared `TerraRateLimitGate` (`Transport/TerraRateLimitGate.swift:3–53`) immediately starts a `35–120s` cooldown (clamping the server’s `Retry-After` to this range). To prevent a retry storm, it **pauses work across modules**: TTFT-4 speculative inference, Tier-1 KV Warmup, and image-free background runs of `MemoryConsolidator` (`Memory/MemoryConsolidator.swift:427–493`).
- **Where VAO falls short today**:
  - At `pipelines/cascaded.py:4198–4210`, if `_lifecycle.is_busy()` is true or a response is queued, VAO immediately rejects new requests with **`conversation_already_has_active_response`**. Even `conversation: "none"` cannot bypass this busy lock (`pipelines/cascaded_helpers/conversation_context.py:278–334`). Bridge likewise rejects overlapping calls (`pipelines/bridge_pipeline.py:1056–1068`).
  - Although `components/chat_bot/chat_responses.py:1396–1427,1679–1689` already detects SSE rate limits and supports failover when there is no output yet and an alternate target is available, client retries, Voice Live failover, and underlying SDK retries can easily **multiply requests across layers** unless they share a single transaction boundary. The client also lacks the precise control it needs to “roll back only the failed tail items and preserve `previous_response_id`.”

---

### A8. Rollout cadence for frontier computer-use models and per-turn control of generation parameters

- **Coupling between model registration and discovery**:
  - In VAO’s `configs/model-config.json:5–10,689–694,855–869`, the managed defaults and lifecycle tables include `gpt-5.6-terra`, `gpt-6-sol`, `gpt-6.1-sol`, and `gpt-6-luna`, but **`gpt-6.1-terra` is not yet registered natively** (only `configs/byom-model-pricing.json` lists a price for `gpt-6.1-terra-2026-10-26`).
  - VAO already supports the `byom-responses` route (`server/websocket_server.py:3078–3099`) and `AzureSpeechResponsesCascadedPipeline` (`pipelines/cascaded.py:5579–5591`). However, in the unified, managed pipeline, new models are still subject to registry requirements, billing meters, the v1 allowlist, and regional release schedules. Direct access to the Foundry Responses API lets the client switch models the day a deployment becomes available.
  - VAO’s `MultimodalCascadedPipeline` (`pipelines/cascaded.py:5605,5662`) targets omni/flash models with `model_input_type = "audio"` and explicitly disables speculative LLM inference. It cannot replace the “JPEG at every step + plain-text DSL” path.
- **Limits on per-turn parameter control**:
  - At `pipelines/cascaded.py:396–404,4186–4197`, `_unsupported_cascaded_response_control` **explicitly rejects `response.create` requests that specify `reasoning` (with `unsupported_response_parameter`) or `parallel_tool_calls`**;
  - Changing the session-level `reasoning_effort` triggers a rebuild of the entire chat adapter (`_LIVE_TEXT_MODEL_FIELDS`, `pipelines/cascaded.py:463–471`);
  - The response-local options in `pipelines/cascaded_helpers/response_generator.py:3469–3481` do not currently forward a per-turn `max_output_tokens` value, and `components/chat_bot/chat_responses.py:858–859` uses the `_max_completion_tokens` value saved at configuration time. To avoid excessive TPM reservations when Azure admits requests, the client needs different output budgets for foreground requests (`1024`) and KV Warmup (`16`). It cannot set both in the same session.

---

### A9. Decoupling lifecycles for an always-on desktop agent: no context loss at the 60 s local dormancy threshold or the 900 s server timeout

A desktop copilot often runs all day. After half an hour of silence, a user might suddenly give a follow-up instruction that depends on what the agent saw earlier:

- **Session coupling in Unified Voice Live Cascaded**: `types/defaults.py:593` defines the global watchdog setting `DEFAULT_SESSION_IDLE_TIMEOUT_S = 900.0`. On timeout, VAO closes the connection with `session_idle_timeout` (`server/websocket_server.py:660,2237,4744–4749` → `session.close()`, `server/live_websocket_handler.py:793`). Although VAO supports upstream AOAI reconnection and mechanisms such as `server/live_session_registry.py:1–12`, a standard Cascaded client cannot automatically resume the full desktop task context without loss after a disconnect.
- **Full separation in the current split architecture**:
  - By default, the client (`Audio/AzureTranscriptionClient.swift:69,95,1629–1645,1698–1723` and `Config/EnvConfig.swift:552–561`) automatically disconnects the transcription WebSocket after **60 seconds** of silence and enters the `.dormant` state. This eliminates idle audio traffic. The client also handles the occasional 900 s `session_idle_timeout` from the server by transitioning to `.dormant`;
  - During dormancy, local CoreML Silero VAD and the pre-roll buffer stay active at low cost. As soon as speech begins, the client reconnects within seconds and replays the pre-roll so the first word is never clipped;
  - **Crucially**, even opening and closing the transcription socket 100 times leaves the `TerraResponsesClient` conversation window, the `previous_response_id` response chain, and the Tier-1 `<user_memory>` snapshot untouched.

---

### A10. Eliminating the extra orchestrator hop and retaining end-to-end control of TPM and observability

- **One fewer hop for large frames**: Every 1.5–2.5 seconds, the high-frequency GUI control loop produces a `50–120 KB` Base64-encoded JPEG. The client uses `EnvConfig.azureEndpoint` to connect directly to the target deployment region (for example, a low-latency deployment in Japan East; the region is not hard-coded). This avoids JSON reserialization, in-memory copies of large frames, head-of-line blocking on a shared connection, and proxy latency in the Voice Live orchestration layer.
- **Managing the image lifecycle and tracking usage together on the client**: The client emits structured telemetry directly at millisecond resolution: `terra.rate_limited`, `terra.aborted_turn_rollback`, `terra.previous_response_id_fallback`, `terra.image_watermark_pruned`, `continuation.sleep_screenshot_deduped`, `speculative.outcome`, `speculative.skipped`, and `turn.ttf_*`. VAO’s `resource_management/transaction.py` already records `input_image_tokens`. But when the server manages images at coarse granularity, the client cannot skip uploads for unchanged frames. On a 429 rollback, it also cannot remove exactly the uncached images from its accounting while preserving the response chain prefix.

---

## Part B — Roadmap for migrating to Voice Live (`voice-agent-orchestrator` + public protocol extensions)

> **Protocol status**: All JSON Schema additions, new fields (such as `desktop_agent` and `execution`), and new events (such as `response.speculation.ready` / `response.promote` / `conversation.context.compact`) in this section are **proposed extensions for a future migration, not part of the current public Voice Live GA API**.
>
> **Coordinated changes across 6 layers**: At `types/ga_interface_types.py:761,1588`, VAO enforces **`extra="forbid"`** on external models. Adding a field to the public protocol therefore requires coordinated changes across all 6 layers. Updating only the documentation or SDK types is insufficient:
> 1. External GA schema (`types/ga_interface_types.py`)
> 2. Internal domain models (`types/interface_types.py`)
> 3. Bidirectional GA ↔ Internal converters
> 4. WebSocket dispatch and parameter validation (`server/websocket_server.py`)
> 5. Pipeline and ChatBot execution paths (`pipelines/cascaded.py`, `components/chat_bot/chat_responses.py`, and related modules)
> 6. Compatibility tests to catch any regressions for existing voice clients (isolate new behavior behind the optional `desktop_agent` profile to preserve default voice conversation behavior)

### B1. Priorities and exact module mapping in `voice-agent-orchestrator`

#### P0 — Migration blockers (migrating before all are in place would cause severe regressions or make features unavailable)

| ID | Change | Exact `voice-agent-orchestrator` files and modules | Core acceptance criteria |
|---|---|---|---|
| **P0-1** | **Decouple manual endpointing from streaming ASR (resolve the `turn_detection=null` buffering trap)** | `components/audio_processor/processor_chain_factory.py:817–829,956–968`<br>`components/audio_processor/audio_primitives.py:682–725`<br>`components/audio_processor/pipelines/cascade.py:223–242` | Introduce `audio_delivery: "stream_before_commit"`: when the client takes over endpointing (`turn_detection=null`), allow `never_buffer_audio=True` and stream audio to the recognizer throughout the utterance. A manual `commit` should only trigger finalization at the end of the utterance, restoring the overlap between speech and ASR and the window for partial transcripts. |
| **P0-2** | **Stateful continuation of the foreground Responses chain and cache key forwarding** | `components/chat_bot/chat_responses.py:430,632–670,841–878,1265–1274` | Support `context.mode = "responses_chain"`: remove the hard-coded `store = False` setting, use `synced_item_count` to send only incremental `input`, and forward `prompt_cache_key` (≤64) and `previous_response_id`. In the public protocol, prefer opaque `context_revision` / `checkpoint_id` values to keep the upstream provider’s internal response IDs private. |
| **P0-3** | **Concurrent responses with explicit ownership, preemption by generation, and per-turn parameter forwarding** | `pipelines/cascaded.py:396–404,4186–4244`<br>`pipelines/cascaded_helpers/response_lifecycle.py:208–232,304–316`<br>`pipelines/cascaded_helpers/response_generator.py:3469–3481`<br>`pipelines/bridge_pipeline.py:1056–1068` | ① Allow concurrent execution in a foreground lane (`foreground`) and an isolated speculative lane (`speculative`) instead of rejecting all overlaps with `conversation_already_has_active_response`; ② support nonblocking preemption and cancellation by ID/generation, and discard stale previews without raising `response_cancel_not_active`; ③ allow `response.create` to specify `reasoning` and `max_output_tokens` and pass them through as **immutable per-call parameters** (never temporarily overwrite and restore values on a shared adapter, as this could leak settings across concurrent calls). |
| **P0-4** | **Two-phase commit for speculative inference with partial ASR results + a desktop snapshot** | `components/speech_recognition/speech_recognition_realtime_transcription_session.py:267–288,573–575`<br>`pipelines/cascaded_helpers/response_generator.py:1988–2044,2187–2209` | Let the client start an isolated speculative stream with a stable partial transcript and a read-only screenshot. Before promotion, never modify the foreground `ChatContext`, advance the response chain, or invoke external tools. When the client validates the context and sends `response.promote`, promote the stream atomically and seamlessly join buffered deltas to live deltas. |
| **P0-5** | **Semantic pruning of image content parts and batch compaction at image watermarks** | `types/context.py:94–135`<br>`components/chat_bot/history_truncation.py:277–308,408–443`<br>`pipelines/cascaded_helpers/conversation_items.py:672–707` | Add `conversation.context.compact` and support content-part replacement: in historical messages, replace only `input_image` blocks with `[previous screenshot archived]` in place, preserving user instructions and command execution summaries. Support batch compaction at the `12→4` image watermark during tasks and `≥6→2` compaction at the end of a turn. Explicitly report the `chain_reset` status and new `context_revision`. |
| **P0-6** | **Rollback that preserves the response chain on 429s and a single transaction boundary for retries** | `components/chat_bot/chat_responses.py:1396–1427,1679–1689`<br>`pipelines/cascaded_helpers/response_lifecycle.py` | On an upstream 429, send a structured `error` (including `code=rate_limit_exceeded` and `retry_after_ms`) **without disconnecting the session**. Roll back the failed turn’s unsynced user items and images and **preserve the healthy `previous_response_id` (including rollback equivalent to `prePrunePrefix`)**. If there has been no output and `retry_after_ms ≤ 10000`, allow at most 1 retry by a single layer. Otherwise, do not retry. Never compound retries across the client, orchestrator, and SDK. A 429 on a speculative stream terminates only the preview and reports the cooldown state. |
| **P0-7** | **Native registration of `gpt-6.1-terra` and negotiation of the `desktop_agent` profile** | `configs/model-config.json:5–10,689–694,855–869`<br>`server/websocket_server.py:3078–3099`<br>`types/ga_interface_types.py:746–794,1581–1606` | Register `gpt-6.1-terra` natively (including the default `reasoning_effort`, lifecycle, meter, and v1 allowlist). During the transition, allow the `desktop_agent` profile to pass through to Responses via `byom-responses` without inadvertently triggering the `session_thinking_token_budget` restriction for omni models (`pipelines/cascaded.py:6022–6037`). The profile defaults to `output_modalities: ["text"]`, allocates no TTS synthesizer, and injects no default function tools. |

#### P1 — Achieving parity in user experience, cost, and always-on operation

| ID | Change | Key design points |
|---|---|---|
| **P1-1** | **A true KV prefix warmup primitive** | Supplement the existing `warmup_connection_models_list()` with an independently cancellable `session.warmup_cache` (perform a real prefix prefill with a 1-token request, `max_output_tokens: 16`, and `store: false`). Meter it separately, keep it out of `ChatContext`, and honor the 429 cooldown gate. |
| **P1-2** | **Optimized visual uploads and priority scheduling over WebSocket** | Support references to pre-uploaded frames (`frame_id`, original dimensions, display ID, and content version) and reuse of the last acknowledged frame. Prioritize audio frames, cancellations, and control events over large JPEGs on the WebSocket (or provide a separate upload channel for visual frames) to eliminate head-of-line blocking by large frames. |
| **P1-3** | **Connection dormancy and response chain recovery across connections** | Use `server/live_session_registry.py` as a model for implementing `session.resume` and short-lived checkpoint recovery tokens. Allow the audio WebSocket to disconnect proactively after 60 s of silence and enter dormancy (zero audio traffic). For up to 30 minutes, use the token and last acknowledged sequence number to restore the original `ChatContext` and warm Responses chain within seconds, preventing context loss at the 900 s idle timeout. |
| **P1-4** | **Parity in granular end-to-end usage accounting and observability** | Include `cached_tokens`, `reasoning_tokens`, `input_image_tokens`, whether the response continued the chain, the speculative outcome (`promoted \| discarded`), usage for discarded work, and, for 429s, `retry_after_ms` in every turn’s response and terminal event. |
| **P1-5** | **Preserve the plain-text DSL verbatim** | Under the `desktop_agent` profile, pass `response.output_text.delta` through without any buffering. Never apply punctuation or number normalization intended for speech synthesis. Preserve line breaks, indentation, JSON, and `*** Begin Patch` boundaries exactly. |

#### P2 — Full integration (a lasting competitive advantage over Client-Owned Cascaded)

1. **A single native model that interleaves real-time audio and video processing with reasoning (Native Audio+Video-in → Thinking + DSL Out)**: In a single forward pass, ingest microphone audio and screen video streams, interpret intonation and urgency, filter out background chatter, and stream the 31-primitive DSL directly. This eliminates the serial delay of “waiting for ASR Final before starting the LLM” (neither the current `gpt-live-*` models billed by speech duration nor `MultimodalCascadedPipeline` supports this architecture yet).
2. **A native incremental screen video track**: Replace polling for discrete Base64 JPEGs with a low-latency video stream (dynamic ROI, delta encoding for changed regions, keyframe prioritization, and coordinate mapping). Retire `SleepScreenSnapshot` only once the model supports native frame differencing.
3. **Independent background task lifecycles and two-system routing**: Follow VAO’s existing `components/chat_bot/copilot_tasks.py:542–550,588–605` to isolate foreground GUI execution from background memory consolidation and planning. Combine this with `enable_two_system_routing` (`pipelines/cascaded.py:5532–5551`) so a fast model performs actions and a more capable model reviews them, both using the same task checkpoint.
4. **An acknowledgment protocol for action-level side effects**: Have the client report the `action_id`, actual execution result, and change in desktop state so the server can resume idempotently after a disconnect (the DSL executor that performs physical actions always stays on the user’s Mac; the cloud orchestrator only coordinates decisions).

---

### B2. Draft additions to the public protocol (Proposed Extensions — not part of the current GA API)

Three sets of additions fulfill the desktop agent contract while preserving compatibility with existing v1 events and fields (`response.create`, `response.cancel`, `response.output_text.delta`, `output_modalities`, `session.truncation`):

#### Proposal 1: Extend `session.update` with the `desktop_agent` capability profile

```json
{
  "type": "session.update",
  "session": {
    "type": "realtime",
    "model": "gpt-6.1-terra",
    "output_modalities": ["text"],
    "audio": {
      "input": {
        "transcription": {
          "model": "mai-transcribe-2-streaming"
        },
        "turn_detection": null
      }
    },
    "desktop_agent": {
      "enabled": true,
      "audio_delivery": "stream_before_commit",
      "response_admission": "client_controlled",
      "context": {
        "mode": "responses_chain",
        "store": true,
        "prompt_cache_key": "desktop-session-42"
      },
      "vision": {
        "image_high_watermark": 12,
        "image_retain_count": 4,
        "turn_end_threshold": 6,
        "turn_end_retain_count": 2
      },
      "speculation": {
        "enabled": true,
        "max_pending": 1,
        "publish_before_commit": false
      }
    }
  }
}
```

#### Proposal 2: Execution lanes and immutable per-turn controls for `response.create`

```json
{
  "type": "response.create",
  "response": {
    "output_modalities": ["text"],
    "reasoning": {
      "effort": "none"
    },
    "max_output_tokens": 1024,
    "execution": {
      "lane": "speculative",
      "client_turn_id": "turn-42",
      "generation": 108,
      "base_context_revision": 27,
      "utterance_id": "utt-17",
      "frame_id": "frame-903",
      "memory_revision": 6
    }
  }
}
```

#### Proposal 3: Events for two-phase speculative commit and image content-part compaction

| Event name (proposed) | Direction | Protocol semantics and invariants |
|---|---|---|
| `response.speculation.ready` | Server → Client | The speculative stream is established or has buffered deltas. The client may only buffer them and must never execute external actions. |
| `response.promote` | Client → Server | The final transcript and the client’s desktop snapshot (PID / WindowID / DisplayID / memoryRevision) match the candidate exactly. The client requests atomic promotion. |
| `response.promoted` | Server → Client | The server has validated `base_context_revision` and committed atomically. It returns the new `context_revision` and foreground response ID, delivering buffered deltas followed by live deltas in order. |
| `response.discard` | Client → Server | Discard an unpromoted candidate and abort the upstream request without modifying the foreground context (return success idempotently for an already invalid preview, without raising `response_cancel_not_active`). |
| `response.discarded` | Server → Client | Confirm that the candidate is fully invalidated and that no more deltas will be delivered for the old `generation`. |
| `conversation.context.compact` | Client → Server | Specify `base_context_revision`, the number of images to retain, and the placeholder. Atomically archive older screenshots at the image content-part level. |
| `conversation.context.compacted` | Server → Client | Return the new `context_revision`, the remaining image count, and `chain_reset: bool`. |

**Mandatory safety guarantees (Contract Invariants)**:
- **Before Promote**: The foreground `ChatContext` and the foreground Responses chain must remain unchanged. No external tools may run, no Memory writes may occur, and no executable DSL may be released;
- **At Promote**: Both the server’s `base_context_revision` check and the client’s local desktop context check must pass. The client always has the final say on whether the desktop window and screen still match;
- **After Discard / Preempt**: Both server and client must drop late deltas from any generation older than the latest `generation`. These deltas must never trigger actions in a different generation.

---

## Part C — Strategic turning points and quantitative gates for a three-phase migration

### C1. The strategic turning point is breaking the serial latency equation, not “making one fewer HTTP call”

The current critical path to the first action in a voice-driven desktop GUI is:

```text
T_first_action ≈ T_endpoint + T_ASR_final + T_LLM_first_token + T_command_assembly + T_execution - T_effective_overlap
```

On-device telemetry for `5f1ef3af` shows:
- Speech finalization (`T_endpoint + T_ASR_final`): median **619.7 ms**;
- Time to first token for multimodal inference (`T_LLM_first_token`): median **1,975.8 ms**.

This means that **as long as both systems use the same “standalone ASR → text/screenshots → standalone LLM” cascade, moving Client-Owned Cascaded unchanged to the Voice Live server and cutting the 620 ms speech finalization stage to its theoretical minimum still cannot bring the same `gpt-6.1-terra` model into the `< 1s` range. The extra orchestration hop and loss of fine-grained client control would actually make performance worse.**

**Four strategic turning points that would justify returning to Unified Voice Live Cascaded**:

1. **Model capability (the strongest turning point)**: Azure Foundry / Voice Live introduces **a single computer-use model that natively ingests real-time audio and continuous video, interleaves reasoning with input processing, and directly emits the 31-primitive DSL**. The model understands intent and changes on the screen as the user speaks, eliminating the serial wait for ASR Final and repeated uploads of individual JPEGs.
2. **Caching and incremental vision**: Once P0/P1 are fully implemented, the server uses regional affinity, a resident KV cache, and incremental visual encoding to match or exceed the direct path’s cache hit rate while reducing total cost and TPM per task on real tasks with long response chains and 8–12 images.
3. **Concurrency and failure semantics**: Test with injected 429s, speculative misses, mid-stream preemption and cancellation, and reconnection after dormancy at 60 s/900 s. The system matches the client’s transaction logic on all three counts: foreground response chain retention, zero unintended actions, and guarantees against duplicate execution.
4. **Product requirements**: If a future product requires robust full-duplex voice conversation, ultra-low-latency interruption and truncation of spoken output, Avatar, or cross-device/SIP session coordination, and these capabilities must share a session with the visual control loop, unified orchestration becomes an asset rather than a liability.

---

### C2. Quantitative criteria for migration (Migration Acceptance Gate)

The following are **proposed release criteria, not current measurements**. Compare all metrics using **the same set of anonymized audio fixtures recorded on real devices, identical initial desktop states, the same model deployment, and equivalent TPM quotas**. Report cold starts, warm caches, long response chains, and voice interruptions separately. **Exclude all runs with task failures, incorrect actions, erroneous refusals, or premature termination from performance scores**:

| Acceptance dimension | Metric | Mandatory migration thresholds (all must pass) |
|---|---|---|
| **End-to-end latency to first action** | `last_voiced → first_action` (first correct external action) | **P50 ≤ 1.5 s** and **P95 ≤ 2.5 s** |
| **Net gain over direct access** | Relative to the current Client-Owned Cascaded baseline | **P50 improves by ≥ 20%** (or sustained GUI throughput in “correct steps per minute” increases by **≥ 20%**). For a like-for-like model replacement, the P50 overhead of the extra orchestrator hop must be `< 100 ms` or offset by optimizations available only on the server. |
| **Preemption and cancellation safety** | External desktop actions triggered by the old `generation` after cancellation/interruption | **0** (zero tolerance) |
| **Speculative inference isolation** | External desktop actions triggered by a speculative stream without `promote` | **0** (zero tolerance) |
| **Task completion quality** | End-to-end task success rate (core evaluation suite) | **Non-inferior to the baseline** (regression margin ≤ 1 percentage point). Rates of incorrect segmentation and dropped words in short utterances must not exceed the baseline. |
| **Cost and TPM parity** | Total cost / TPM per successful task and cache hit rate on long response chains | Cost must not exceed the baseline, with a target reduction of **≥ 20%**. For tasks with 8–12 images, the gap in `cached_tokens / input_tokens` relative to the direct baseline must be **≤ 3 percentage points**. |
| **Continuity through failures and long-running sessions** | Injected 429s, brief network outages, and recovery from dormancy at 60 s/900 s | **0 duplicate side effects**. Retention rates for healthy context and the response chain must match the current `prePrunePrefix` mechanism. |

---

### C3. Three-phase rollout (Phase 1 → Phase 2 Shadow → Phase 3 Canary)

```mermaid
flowchart LR
    P1["Phase 1 · Production improvements (current)<br/>Standalone Voice Live transcription + Terra Direct<br/>Improve telemetry · Image watermarks · Speculative inference circuit breaker · Audio Fixture QA"]
    P2["Phase 2 · Voice Live Shadow Backend<br/>Add a shadow implementation under RealtimeTransport<br/>Replay the same Audio Fixture + screen recording sequence<br/>No external actions · Separate quota budget"]
    P3["Phase 3 · Controlled canary migration<br/>5% → 25% → 100% of user sessions<br/>Switch backends only at user turn boundaries<br/>Retain one-click rollback to Terra Direct"]

    P1 -->|"VAO merges P0-1 ~ P0-7"| P2
    P2 -->|"C2: all 7 quantitative gates pass"| P3
```

- **Phase 1 — Keep improving Client-Owned Cascaded (current production)**: Continue using Voice Live `mai-transcribe-2-streaming` for standalone transcription and `TerraResponsesClient` to call `gpt-6.1-terra` directly for visual reasoning. Keep expanding the on-device Audio Fixture regression suite and structured usage records to establish an immutable baseline for future A/B testing.
- **Phase 2 — Voice Live Shadow Backend under the `RealtimeTransport` protocol**: Follow the repository’s “Protocol-first transport dispatch” rule. Add an experimental Unified Voice Live Cascaded backend behind the abstraction in `Transport/RealtimeTransport.swift` and validate it in shadow mode by replaying the same anonymized audio fixtures and recorded screen sequences. **Hard requirement: the shadow stream must never perform real desktop actions and must use a separate quota budget**. Focus on four critical questions: ① Does MAI actually transcribe as the user speaks with manual `commit`? ② How much latency does the orchestrator add to a single vision-only continuation? ③ How do cache hits, usage, and response chain preservation on 429s hold up on long chains with multiple images? ④ Are speculative inference, preemption and cancellation, and recovery from dormancy consistent end to end?
- **Phase 3 — Controlled canary rollout after all gates pass (`5% → 25% → 100%`)**: Gradually increase the share of sessions routed to the new backend, **switch backends only at clean user turn boundaries**, and retain a fast rollback path to Terra Direct for the long term. **Never switch backends and replay a step after it has triggered an external side effect but before the final desktop state has been confirmed**.

---

## Conclusion

**The client retains control of desktop execution as Voice Live develops more powerful orchestration for multimodal inference. These roles complement each other and give us the best division of responsibility at each stage.**

Until Voice Live supports streaming ASR forwarding with manual endpointing (P0-1), stateful Responses chain continuation and cache keys (P0-2), concurrent responses with explicit ownership and two-phase speculative commit (P0-3/P0-4), image watermark compaction at the content-part level (P0-5), rollback that preserves the response chain on 429s (P0-6), and native `gpt-6.1-terra` registration (P0-7), the current split architecture of **standalone Voice Live transcription + direct client access to the Responses API** has a decisive engineering advantage in latency to first action, prompt cache stability, TPM control, and desktop action safety. Once Unified Voice Live Cascaded with a native real-time audio and video reasoning model passes every quantitative gate in Part C, we can use the `RealtimeTransport` protocol boundary and three-phase rollout for a smooth migration.
