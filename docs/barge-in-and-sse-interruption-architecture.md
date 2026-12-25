> 🌐 Language: [English](./barge-in-and-sse-interruption-architecture.md) | [简体中文](./barge-in-and-sse-interruption-architecture.zh-CN.md)

# Voice Barge-In, HTTP/2 SSE Cancellation, and Context Recovery Architecture

> **Scope & Ground Truth**: This document explains how Copilot Skydive handles real-time voice interruption across its streaming ASR, HTTP/2 SSE multimodal reasoning, local desktop execution, and long-term memory pipelines. All file paths, symbols, constants, and control flows are verified against `main` (`03d81f1`).

---

## Executive Summary

Interrupting a voice-driven desktop vision agent is fundamentally harder than interrupting a voice chatbot. A desktop agent simultaneously manages a live 24 kHz microphone stream, a multi-megabyte vision-and-action prompt prefix cached on Azure `/openai/v1/responses`, an in-flight streaming HTTP/2 SSE response, queued `CGEvent` keyboard/mouse inputs, adaptive `sleep` waits, and an asynchronous long-term memory consolidator (`memory.md` / `preferences.md`).

Copilot Skydive solves this with a **three-stage, two-plane interruption architecture**:

1. **Stage 1 — Speech Onset (`.speechStarted`): "Pre-Capture, Don't Kill."** Speech onset never cancels an active SSE turn. When idle, it snapshots frontmost app identity, pre-captures a fresh screenshot, and pre-warms the pooled HTTP/2 socket and Tier-1 KV Cache. When a turn is active, interruption waits for a finalized transcript gated by both local VAD near-field acoustics (`0.015` RMS) and `ActiveTurnBargeInGuard` (`0.024` active-turn RMS + soft-voice control bypass + bilingual filler rejection).
2. **Stage 2 — Confirmed Interrupt: Surgical HTTP/2 `RST_STREAM` + `<5 ms` Epoch Brake.** Cancelling the active Swift `Task` calls `URLSessionDataTask.cancel()` inside `ResponsesURLSessionStreamBridge`, emitting an HTTP/2 `RST_STREAM` for that single logical stream while keeping the pooled TCP + TLS 1.3 + HTTP/2 connection warm (`0 ms` re-handshake). Locally, `TurnEpochCoordinator.advance()` wakes `sleepCheckingEpoch` (`sleep` / `sleep hard`) in `<5 ms`, aborts queued commands, and atomically releases held inputs (**keys → mouse buttons → modifiers**).
3. **Stage 3 — Branching Context Recovery.** Depending on whether the interrupted turn had already produced external side effects, `DesktopSession` branches cleanly between **side-effect-free rollback + voice coalescing** (`rollbackInFlightResponseItems()` + `UnactedVoiceFragmentBuffer`, or clean discard + trajectory exclusion on explicit cancel) and **partial-execution handoff** (`TurnState.interruptedActionsSummary` + fresh post-action screenshot, zero voice replay).

---

## 1. The Core Problem: Three Ways Naive Voice Interruption Breaks Desktop Vision Agents

In a textbook voice assistant, "barge-in" is implemented as a single edge trigger: *VAD detects energy → abort current generation → start new turn*. Applied to a multimodal macOS computer-use agent, that naive pattern fails in three predictable, high-cost ways:

### Failure Mode 1: False Barge-In (Acoustic & Conversational Collateral Damage)

A real laptop microphone sits next to a mechanical keyboard in an open office. Coughs, keystrokes, distant coworker speech, and brief conversational backchannels (`"嗯"`, `"是的，然后"`, `"um, yeah, okay"`) routinely trip raw energy or even neural VAD detectors.

- If raw `.speechStarted` kills an active turn, a single cough or background voice aborts an in-flight multi-step desktop workflow mid-stride.
- Conversely, raising a single flat energy threshold high enough to block office chatter breaks intentional soft-spoken emergency stops like `"停"` or `"forget it"`.

### Failure Mode 2: Connection & Prompt Cache Thrashing

Multimodal desktop turns carry a large, stable Tier-1 system prompt plus rolling visual context over Azure OpenAI's `/openai/v1/responses` API (`store: true` + `previous_response_id` delta chaining + `prompt_cache_key`). Naive interruption destroys latency from both ends:

- **Transport thrashing**: Invalidating or tearing down the underlying `URLSession` / TCP socket on cancellation forces the replacement turn to pay a full cold **TCP SYN/ACK + TLS 1.3 handshake + HTTP/2 SETTINGS negotiation** (1–2 full WAN RTTs) before the first request byte even reaches inference.
- **Prompt Cache poisoning**: Leaving an aborted turn's user message, orphan uncached `input_image`, or truncated partial assistant text inside `ResponsesConversationWindow` either corrupts the client's view of `syncedItemCount` (breaking the `previous_response_id` delta chain and forcing a full-window resend) or sends stale, un-acted screenshots into future turns, collapsing steady-state Azure Prompt Cache prefix hit rates.

### Failure Mode 3: Swallowed User Intent vs. Duplicate Execution (and Memory Poisoning)

Desktop users speak faster than multimodal Time-To-First-Token (TTFT). During a 500–1500 ms TTFT window, two opposite failure modes collide:

- **Swallowed intent**: The user says `"慢一点"` (still awaiting TTFT, zero actions executed), immediately adds `"上右"`, then `"下"`. If each interrupt simply discards the previous un-acted voice turn, `"慢一点"` and `"上右"` vanish silently.
- **Duplicate execution**: The user says `"上"`, the agent already executes `press up`, and then the user interrupts with `"左"`. If the client blindly replays earlier voice text across turns that already touched the OS, the agent executes `"上"` twice.
- **Memory poisoning**: The user says `"记住以后默认用英文"` (an explicit memory cue), realizes they misspoke before any action executes, and immediately says `"算了"`. If the cancelled un-acted turn still gets appended to `MemoryConsolidator` trajectories, a cancelled preference leaks permanently into `memory.md` / `preferences.md`.

---

## 2. End-to-End Architecture Overview

Copilot Skydive separates real-time interruption into **two loosely coupled planes** bridged by `ResponsesVoiceDirectTransport` (`swift/Sources/CopilotSkydive/Transport/ResponsesVoiceDirectTransport.swift`):

| Plane | Core Components | Responsibilities |
|---|---|---|
| **Audio / ASR Plane** | `AudioCaptureEngine`, `HybridVoiceActivityDetector`, `SileroVADCoreMLDetector`, `SmartTurnCoreMLPredictor`, `AzureTranscriptionClient` | 24 kHz mono PCM16 capture, 3-stage local VAD + CoreML semantic end-of-turn detection, near-field peak RMS rejection (`0.015`), streaming Voice Live v1 transcription (`azure-streaming-asr`), `SpeechUtteranceMetrics` propagation |
| **Vision / Action Plane** | `ResponsesVoiceDirectTransport`, `ResponsesClient`, `ResponsesURLSessionStreamBridge`, `ResponsesConversationWindow`, `DesktopSession`, `ActiveTurnBargeInGuard`, `UnactedVoiceFragmentBuffer`, `TurnEpochCoordinator`, `CommandExecutor` (`DesktopInput`), `MemoryConsolidator` | Non-destructive onset pre-capture & socket/KV prewarm, active-turn acoustic+lexical barge-in gating, HTTP/2 `RST_STREAM` single-stream abort, `<5 ms` epoch wake + held-input release, `ResponsesConversationWindow` tail rollback, Branch A/B context recovery |

```mermaid
sequenceDiagram
    autonumber
    participant Mic as AudioCaptureEngine<br/>(24kHz PCM16)
    participant VAD as HybridVoiceActivityDetector<br/>(Silero + Smart-Turn)
    participant ASR as AzureTranscriptionClient<br/>(Voice Live v1 WS)
    participant Transport as ResponsesVoiceDirectTransport
    participant Session as DesktopSession<br/>(Guard + Buffer + Epoch)
    participant SSE as ResponsesClient<br/>+ ResponsesURLSessionStreamBridge
    participant Input as CommandExecutor<br/>(DesktopInput)

    Note over Mic,Input: Turn 1 — Idle Speech Onset (Pre-Capture, Don't Kill)
    Mic->>VAD: 40ms PCM16 chunks
    VAD->>ASR: didStartSpeech (RMS >= 0.004 + Silero >= 0.50)
    ASR-->>Transport: .speechStarted
    Transport->>SSE: scheduleBackgroundPrewarm()<br/>(HTTP/2 socket + Tier-1 KV warmup)
    Transport-->>Session: .speechStarted (hasActiveTurn == false)
    Session->>Session: SpeechOnsetSnapshot + async captureLatestFrame -> prewarmedFrame
    VAD->>ASR: Smart-Turn EOU (220ms@0.92 or 340ms@0.50)<br/>+ peakRMS >= 0.015 -> commit
    ASR-->>Session: .userTranscript("慢一点", isFinal: true, metrics)
    Session->>SSE: sendUserText(..., triggerResponse: true)
    SSE->>SSE: POST /openai/v1/responses (HTTP/2 Stream #1)

    Note over Mic,Input: Turn 2 — Overlapping Barge-In While Turn 1 Is Active
    Mic->>VAD: User speaks again during Turn 1 TTFT / execution
    VAD->>ASR: didStartSpeech
    ASR-->>Transport: .speechStarted
    Transport-->>Session: .speechStarted (hasActiveTurn == true -> NO-OP, do NOT cancel Stream #1)
    VAD->>ASR: Smart-Turn EOU + peakRMS >= 0.015 -> commit
    ASR-->>Session: .userTranscript("上右", isFinal: true, metrics)

    Note over Session: ActiveTurnBargeInGuard.evaluate()
    alt Rejected (far_field_ghost / low_energy_during_active_turn / filler_fragment)
        Session->>Session: Log voice.barge_in_ignored; Turn 1 continues untouched
    else Allowed (explicit_control_command / directional_command / substantive_near_field)
        Session->>Session: interruptActiveTurnSilently() + bumpTurnEpoch() (<5ms wake)
        Session->>Input: releaseAllHeldInputs() (keys -> mouse -> modifiers)
        Session->>Session: Branch A (UnactedVoiceFragmentBuffer) or Branch B (interruptedActionsSummary)
        Session->>SSE: sendUserText(effectivePrompt, attachedJPEG, triggerResponse: true)
        SSE->>SSE: cancelResponse(): dataTask.cancel() -> HTTP/2 RST_STREAM (Stream #1)<br/>Keep pooled URLSession TCP+TLS alive + rollbackInFlightResponseItems()
        SSE->>SSE: POST /openai/v1/responses (HTTP/2 Stream #3 on hot socket, 0ms re-handshake)
    end
```

---

## 3. Stage 1 — Speech Onset (`.speechStarted`): "Pre-Capture, Don't Kill"

### 3.1 Deliberate Separation of Speech Onset from Turn Cancellation

When the user begins speaking, `AzureTranscriptionClient` emits `.speechStarted` (`swift/Sources/CopilotSkydive/Audio/AzureTranscriptionClient.swift:1583, 1849`). Neither layer on the path treats this event as a kill switch:

- **`ResponsesVoiceDirectTransport.handleTranscriptionEvent` (`ResponsesVoiceDirectTransport.swift:730–739`)**:
  Marks `isVoiceSpeechActive = true`, resets `StreamingPartialTranscriptBuffer`, triggers `scheduleBackgroundPrewarm(includeConnectionPrewarm: true, connectionMaxIdleSeconds: 45, forceRestart: false)` to keep the HTTP/2 socket and Tier-1 KV Cache hot while the user is still talking, and forwards `.speechStarted`. **It never calls `responsesClient.cancelResponse()`.**
- **`DesktopSession.handleRealtimeEvent(.speechStarted)` (`DesktopSession.swift:1517–1539`)**:
  Opens with `guard !hasActiveTurn else { return }`.
  - **When idle (`hasActiveTurn == false`)**: interrupts any auto-fading narration capsule (`state.requestNarrationInterrupt(.newVoiceTurn)`), records a `SpeechOnsetSnapshot` capturing the exact frontmost app `(pid, name, bundleID)` at speech onset (preventing target-app drift if the user moves their mouse while speaking), and starts a background `speechOnsetTask` calling `captureLatestFrame(forceFresh: true)` into `prewarmedFrame`. If any external OS action fires before submission, `recordExternalOSActionExecuted()` advances `lastExternalActionAt` and invalidates stale pre-captures (`onsetCaptureStartedAt >= lastExternalActionAt`).
  - **When a turn is already active (`hasActiveTurn == true`)**: `.speechStarted` (and intermediate/delta partial transcripts at `DesktopSession.swift:1598–1599`) returns immediately without touching the active HTTP/2 SSE stream, command runner, or `speechOnsetSnapshot`.

> **Why this matters**: Speculatively cancelling an in-flight turn on `.speechStarted` optimizes for the rare case at the expense of the common case—every ambient noise burst, cough, or short far-field voice fragment would kill real work and throw away already-computed tokens. Waiting ~220–340 ms for Smart-Turn endpointing + ASR confirmation gives us both acoustic utterance metrics and the actual words before spending an interrupt.

### 3.2 Two-Layer Acoustic & Lexical Gating

Before an overlapping voice utterance can interrupt an active turn, it must pass **two sequential, independent gates**:

#### Layer 1 — Pre-ASR Local VAD & Acoustic Endpointing (`HybridVoiceActivityDetector`)

Defined in `swift/Sources/CopilotSkydive/Audio/HybridVoiceActivityDetector.swift` (with CoreML models in `SileroVADDetector.swift` and `SmartTurnDetector.swift` and defaults in `EnvConfig.swift:470–474`):

| Stage | Mechanism | Verified Default Thresholds | What It Blocks / Optimizes |
|---|---|---|---|
| **1. Cheap RMS Pre-Gate** | `shouldRunNeuralSpeechDetector` + `effectiveNeuralOnsetRMSFloorLocked()` | `sileroRMSPreGateThreshold = 0.004` (`≈ -48 dBFS`); adaptive neural onset floor `max(noiseFloorRMS * 1.6, min(minUtterancePeakRMS * 0.65, 0.010))`; energy fallback `speechStartThreshold = 0.018`, `maxOnsetCrestFactor = 4.5` | Skips CoreML inference on room silence (~`0.002` Mac mic noise floor) and rejects crisp keyboard-click impulses (`crestFactor > 4.5`). |
| **2. CoreML Silero VAD** | `SileroVADCoreMLDetector` (`SpeechActivityDetector`) | `sileroStartThreshold = 0.50`, `sileroStopThreshold = 0.35`, `neuralMinSpeechMs = 80`, `neuralMinOnsetFrames = 1` | Distinguishes human speech from non-speech transient noise while allowing crisp single-syllable directional commands (`"上"`, `"下"`, ~100–200 ms) to commit. |
| **3. CoreML Smart-Turn v3.2 + Near-Field Floor** | `SmartTurnCoreMLPredictor` (`AcousticTurnPredictor`) + `finalizeEndingUtterance` | Early stepped probe: `earlySmartTurnMinSilenceMs = 220` ms at `earlySmartTurnThreshold = 0.92` (skipped if `utterancePeakRMS < minUtterancePeakRMS`); standard probe: `smartTurnProbeSilenceMs = 340` ms at `smartTurnThreshold = 0.50`; re-check every `150` ms; hard cap `smartTurnMaxSilenceMs = 1200` ms; near-field floor `EnvConfig.defaultVADMinUtterancePeakRMS = 0.015` | Cuts turn-end latency on crisp complete commands without cutting off mid-thought pauses. Utterances with `metrics.peakRMS < 0.015` set `rejectedAsFarField = true`, `shouldCommit = false`, `shouldClearBuffer = true`, and never emit `.speechStopped` or hit ASR. |

Every committed utterance carries its `SpeechUtteranceMetrics(peakRMS, meanRMS, speechDurationMs, frameCount)` through `AzureTranscriptionClient` → `ResponsesVoiceDirectTransport` → `DesktopSession.handleRealtimeEvent(.userTranscript)`.

#### Layer 2 — Active-Turn Acoustic & Lexical Gate (`ActiveTurnBargeInGuard`)

Evaluated **strictly when `hasActiveTurn == true`** (`DesktopSession.swift:1550–1571`; idle sessions accept every non-empty transcript without invoking the guard). Implementation lives in `swift/Sources/CopilotSkydive/Skydive/ActiveTurnBargeInGuard.swift`.

Evaluation executes in deterministic priority order:

1. **Normalization (`normalizedSegments`)**: Lowercases text, strips apostrophes (`'` / `’`), and splits on punctuation/symbols/whitespace (`"don't send"` → `["dont", "send"]`). Empty results return `.ignore(reason: "empty_after_normalization")`.
2. **Base Near-Field Ghost Floor (`minUtterancePeakRMS = 0.015`)**: If `utteranceMetrics` is present and `peakRMS < 0.015`, **even explicit control or directional words are rejected** (`.ignore(reason: "far_field_ghost")`). Distant office voices saying `"stop"` or `"up"` cannot hijack the active session.
3. **Soft-Voice Control & Directional Bypass (`0.015 <= peakRMS < 0.024`)**:
   - **Explicit control/cancel commands** (`isExplicitControlCommand` → `.allow(reason: "explicit_control_command")`): matches exact bilingual stop/cancel/speed/switch commands (`"停"`, `"停一下"`, `"算了"`, `"取消"`, `"别发了"`, `"不要执行"`, `"慢点"`, `"快点"`, `"stop"`, `"cancel"`, `"abort"`, `"pause"`, `"wait"`, `"nevermind"`, `"forget it"`, `"undo"`, etc.), short Chinese control prefixes (`<= 10` chars), short English control starters (`<= 3` words), and everything accepted by `isExplicitCancelOrStopUtterance(_:)`.
   - **Leading interjection stripping** (`matchesAfterStrippingInterjections`): strips up to **2** leading interjections—Chinese (`"嗯"`, `"啊"`, `"诶"`, `"先"`, `"快"`) or English (`"oh"`, `"hey"`, `"no"`, `"please"`)—without ever reducing an utterance to empty, so natural urgent phrases like `"先停一下"`, `"oh, please stop"`, and `"oh, forget it"` still qualify for soft-voice bypass.
   - **Directional commands** (`isDirectionalCommand` → `.allow(reason: "directional_command")`): `"上"`, `"下"`, `"左"`, `"右"`, `"往上"`..`"向右"`, `"up"`, `"down"`, `"left"`, `"right"`, `"goup"`..`"goright"`.
4. **Stricter Active-Turn Near-Field Gate (`activeTurnMinPeakRMS = 0.024`)**: Any non-command utterance during an active turn with `peakRMS < 0.024` (`EnvConfig.defaultVADActiveTurnMinPeakRMS`) returns `.ignore(reason: "low_energy_during_active_turn")`.
5. **Conversational Filler / Backchannel Rejection (`isFillerOnly`)**: Utterances `<= 16` chars composed strictly of English or Chinese filler tokens (`"um"`, `"uh"`, `"yeah"`, `"okay"`, `"嗯"`, `"好的"`, `"是的"`, `"然后"`, `"因为"`, etc.) return `.ignore(reason: "filler_fragment")`. A small dynamic-programming splitter (`isSingleFillerSegment`, length `2...8` chars) decomposes unspaced Chinese ASR concatenations like `"是的然后"`, `"因为因为"`, and `"嗯好的"` so multi-token backchannels never slip through.
6. **Substantive Near-Field Allow**: Anything surviving steps 1–5 returns `.allow(reason: "substantive_near_field")` and triggers Stage 2.

#### Narrow English `"don't"` / `"do not"` Cancel Classification

A subtle bilingual edge case occurs when differentiating **explicit cancel** (which must discard buffered voice fragments and abort) from **pacing/coaching instructions** (which must coalesce and steer the agent):

- `ActiveTurnBargeInGuard.isExplicitCancelOrStopUtterance(_:)` (`ActiveTurnBargeInGuard.swift:135–177`) intentionally does **not** treat every `"don't ..."` phrase as a cancel.
- Instead, when the first segment is `"dont"` (or first two are `"do", "not"`, up to 4 segments total), the immediately following verb must belong to the narrow action-prohibition set `cancelNegatedActionVerbsEN`:
  ```swift
  send, click, do, run, type, press, submit, post,
  delete, touch, move, open, execute, continue
  ```
- **Result**:
  - `"don't send"`, `"don't click that"`, `"do not run"`, `"forget it"`, `"oh, forget it"`, `"算了"`, `"不要执行"` → **Explicit cancel** (`true`) — passes soft-voice bypass at `0.020` RMS **and** discards buffered un-acted fragments.
  - `"don't go so fast"`, `"do not go too fast"`, `"don't rush"`, `"慢一点"`, `"不要太快"`, `"click the stop button"` → **NOT cancel** (`false`) — never wipes buffered voice context and is preserved as active user coaching.

Ignored active-turn transcripts emit structured `voice.barge_in_ignored` telemetry (`reason`, `text_preview`, `peak_rms`, `mean_rms`, `duration_ms`) while leaving the active turn completely undisturbed.

---

## 4. Stage 2 — Confirmed Interrupt: Surgical HTTP/2 `RST_STREAM` + `<5 ms` Epoch Brake

Once a barge-in transcript passes `ActiveTurnBargeInGuard` (or the user triggers an explicit emergency stop via `DesktopSession.interrupt()` / `DoubleEscapeDetector` in `PhysicalInputMonitor.swift`), Copilot Skydive executes two tightly synchronized brakes: **network stream cancellation** and **local execution cancellation**.

### 4.1 Surgical HTTP/2 `RST_STREAM` Without Tearing Down the Pooled Socket

`ResponsesClient` (`swift/Sources/CopilotSkydive/Transport/ResponsesClient.swift`) owns a single long-lived `ResponsesURLSessionStreamBridge` (`lines 811–1009`) backed by a persistent `URLSession` (`timeoutIntervalForRequest = 60`, `timeoutIntervalForResource = 300`, `.reloadIgnoringLocalCacheData`).

When `submitPrompt` launches the replacement turn, `ResponsesClient.sendUserText` (`lines 2108–2110, 2135–2137`) detects the in-flight response (`isPreparingResponse || activeStreamTask != nil || !inFlightResponseAppendedIndices.isEmpty`) and awaits `cancelResponse()` (`lines 2213–2219`) before appending the new turn:

```swift
public func cancelResponse() async {
    activeStreamGeneration &+= 1
    isPreparingResponse = false
    activeStreamTask?.cancel()
    activeStreamTask = nil
    rollbackInFlightResponseItems()
}
```

Tracing `activeStreamTask?.cancel()` down into `ResponsesURLSessionStreamBridge.execute(_:)` (`lines 840–876`):

1. `withTaskCancellationHandler`'s `onCancel` closure marks `cancelEntry(forTaskID: dataTask.taskIdentifier)` (guarding against pre-resume races via `cancelledBeforeStart`) and immediately calls `dataTask.cancel()`.
2. Simultaneously, `streamContinuation.onTermination` (`lines 852–854`) also cancels `dataTask` if the SSE consumer loop terminates early.
3. Under HTTP/2 (negotiated via ALPN with Azure OpenAI endpoints), Apple's `URLSession` / `CFNetwork` translates `URLSessionDataTask.cancel()` into an HTTP/2 **`RST_STREAM` (`CANCEL`)** frame targeting **only that single logical stream ID**.
4. **Crucially, `cancelResponse()` NEVER calls `streamBridge?.invalidate()`.** Full `URLSession` invalidation (`invalidateAndCancel()`) happens strictly on explicit `disconnect()` (`lines 1584–1593`) or inside `resetConnectionPoolForRetry()` (`lines 2597–2607`) when a genuine socket-level error (`ECONNRESET`, `.networkConnectionLost`, `.cannotConnectToHost`, `.timedOut`) occurs before the first delta.

| Cancellation Strategy | Wire-Level Action | Next Turn Transport Overhead | Risk of Stale SSE Deltas |
|---|---|---|---|
| **Naive: Tear down `URLSession` / socket** | TCP `FIN`/`RST` closes transport | **Cold re-handshake**: TCP SYN/ACK (1 RTT) + TLS 1.3 handshake (1 RTT) + HTTP/2 `SETTINGS` before `POST` | Eliminated, at the cost of 1–2 WAN RTTs on every barge-in |
| **Skydive: `URLSessionDataTask.cancel()` on pooled `ResponsesURLSessionStreamBridge`** | HTTP/2 **`RST_STREAM`** on aborted stream ID only; pooled TCP + TLS 1.3 connection stays open | **Hot pooled stream (`0 ms` re-handshake)**: next `POST /openai/v1/responses` immediately opens a new odd HTTP/2 stream ID on the live socket | Eliminated by `activeStreamGeneration` monotonic guard + `AsyncThrowingStream` termination |

### 4.2 `<5 ms` Local Epoch Brake (`TurnEpochCoordinator` + `sleepCheckingEpoch`)

Cancelling the network stream alone is not enough: the agent may currently be mid-batch inside `drainPendingCommands`, paused inside a `sleep 3000 hard` command, waiting on inter-command settle (`80 ms` after `click`/`hotkey`, `30 ms` between keyboard actions), or waiting on SCStream post-action motion stabilization.

`AdaptiveWaitController.swift` (`swift/Sources/CopilotSkydive/Skydive/AdaptiveWaitController.swift:10–51, 221–262`) implements a lock-protected, off-MainActor-safe epoch primitive:

- **`TurnEpochCoordinator`**:
  - Holds a monotonic `UInt64` `_epoch` and a waiter map `[UInt64: @Sendable () -> Void]`.
  - `DesktopSession.bumpTurnEpoch()` calls `epochCoordinator.advance()`, which atomically increments `_epoch`, drains all registered cancel callbacks under `NSLock`, and invokes every callback immediately outside the lock.
- **`DesktopSession.sleepCheckingEpoch(nanoseconds:expectedEpoch:coordinator:)`**:
  - Wraps `Task.sleep(nanoseconds:)` in a child `sleepTask` registered with `coordinator.registerCancelHandler(expectedEpoch:)` **and** `withTaskCancellationHandler`.
  - Because `advance()` cancels `sleepTask` synchronously on epoch bump without waiting for a poll tick, **every active sleep wakes in `<5 ms`**—including:
    - Soft `sleep MS` (`>= 500 ms`, `EarlyExitWaitDetector` polling frontmost PID + 32×20 `SCStream` luma thumbnail MAD every `100 ms`),
    - Strict **`sleep MS hard`** (and `< 500 ms` sleeps in `performAdaptiveSleep`, which disable visual early-exit so slow-pace timing holds exact duration while remaining `<5 ms` interruptible on barge-in!),
    - Inter-command transition sleeps (`waitInterCommandSettleIfNeeded`),
    - Post-action settle and motion stabilization (`performPostActionSettleBeforeContinuation`).
- **Epoch fencing across every async boundary**:
  `runUserTurn`, `drainPendingCommands`, `applyVFSPatchBlock`, `finalizeCurrentResponse`, and `sendContinuationTurn` all check `guard !Task.isCancelled, epoch == turnEpoch else { return }` before and after every `await`. Stale screenshot captures, delayed VFS patch completions, or late `response.done` continuation timers from an old epoch silently self-terminate and cannot leak into the new turn.
- **Atomic held-input release (`CommandExecutor.releaseAllHeldInputs()`, `DesktopInput.swift:927–959`)**:
  Called inside both `interruptActiveTurnSilently()` and `interrupt()`. Under lock, it snapshots and clears `_state.heldKeys` and `_state.heldButtons`, then posts synthetic release events in strict reverse-dependency order:
  1. **Regular keys** (reversed, while existing modifier flags are still active),
  2. **Mouse buttons** (reversed, ending any in-progress drag cleanly),
  3. **Modifier keys** (reversed, stripping each `CGEventFlags` bit one by one via `isModifierFlagsChanged: true`).
  No interrupted drag or shortcut can ever leave macOS with a stuck Shift/Command key or held mouse button.

---

## 5. Stage 3 — Branching Context Recovery

After stopping the old turn, the single most critical design question is: **What should the model see in the replacement turn?**

In `DesktopSession.submitPrompt(_:source:speechOnset:)` (`DesktopSession.swift:1103–1163`), Skydive evaluates a strict, side-effect-aware predicate **before** clearing turn flags:

```swift
let previousWasUnactedVoiceTurn =
    hasActiveTurn
    && currentTurnInputSource == "voice"
    && !activeTurnExecutedExternalAction
    && replyState.patchSummaries.isEmpty
    && !activeTurnAppliedLongTermMemoryPatch
    && !activeTurnAppliedAnyVFSPatch
    && pendingVFSPatchTasks.isEmpty
```

> **Subtle invariant**: `externalOSActionCommands` (`DesktopSession.swift:135–137`) is `[.move, .click, .scroll, .press, .hold, .release, .text, .hotkey]`. Notice that `sleep` is **not** an external OS action—if a turn only ran `sleep` (zero external actions, zero VFS patches) before being interrupted by a new voice utterance, it still satisfies `previousWasUnactedVoiceTurn` so the user's earlier spoken intent is preserved instead of swallowed.

```mermaid
flowchart TD
    Start(["Confirmed Voice Barge-In<br/>(passed ActiveTurnBargeInGuard)"]) --> CheckBranch{"previousWasUnactedVoiceTurn?<br/>(!activeTurnExecutedExternalAction<br/>AND no VFS patches / pending patch tasks)"}

    CheckBranch -- "YES — Branch A<br/>(Zero External Side Effects)" --> SkipTraj["interruptActiveTurnSilently(skipTrajectoryRecord: true)<br/>bumpTurnEpoch() (<5ms) + releaseAllHeldInputs()"]
    SkipTraj --> CheckCancel{"isExplicitCancelOrStopUtterance(latest)?<br/>(e.g. '停', '算了', '取消', 'forget it', 'don't send')"}

    CheckCancel -- "YES — Sub-branch A1<br/>(Explicit Cancel)" --> DiscardBuf["unactedVoiceBuffer.clearAndCount()<br/>Log voice.unacted_discarded<br/>Excluded from MemoryConsolidator trajectories<br/>(memory.md / preferences.md never poisoned)"]
    DiscardBuf --> RollbackA1["ResponsesClient.cancelResponse():<br/>HTTP/2 RST_STREAM + rollbackInFlightResponseItems()<br/>Excise orphan uncached screenshot;<br/>preserve previous_response_id + syncedItemCount"]
    RollbackA1 --> SendA1["Send clean cancel utterance only<br/>on hot pooled HTTP/2 socket"]

    CheckCancel -- "NO — Sub-branch A2<br/>(Follow-up / Self-Correction)" --> RecordBuf["unactedVoiceBuffer.record(previousRawVoicePrompt)<br/>(FIFO max 4 fragments, 10.0s TTL;<br/>never records cancel phrases)"]
    RecordBuf --> ComposeBuf["composePrompt():<br/>[Earlier unexecuted voice]: frag1 | frag2<br/>[Latest voice]: latest<br/>Log voice.unacted_coalesced"]
    ComposeBuf --> RollbackA2["ResponsesClient.cancelResponse():<br/>HTTP/2 RST_STREAM + rollbackInFlightResponseItems()<br/>Excise orphan uncached screenshot;<br/>preserve previous_response_id + syncedItemCount"]
    RollbackA2 --> SendA2["Send coalesced layered prompt<br/>on hot pooled HTTP/2 socket"]

    CheckBranch -- "NO — Branch B<br/>(Partial External Actions or VFS Patch Executed)" --> KeepTraj["interruptActiveTurnSilently(skipTrajectoryRecord: false)<br/>Record interrupted trajectory<br/>bumpTurnEpoch() (<5ms) + releaseAllHeldInputs()"]
    KeepTraj --> ClearBufB["unactedVoiceBuffer.clear()<br/>(NO old voice replay — prevents duplicate execution)"]
    ClearBufB --> SummaryB["handleInterruptedExternalActionsIfNeeded():<br/>Invalidate prewarmedFrame;<br/>capture last <= 5 compact action descriptions"]
    SummaryB --> CaptureB["runUserTurn():<br/>Force fresh post-action screenshot<br/>+ Tier-2 header: TurnState.interruptedActionsSummary<br/>('Interrupted prior turn executed: ...')"]
    CaptureB --> SendB["ResponsesClient.cancelResponse() (RST_STREAM)<br/>+ send fresh state and latest voice on hot HTTP/2 socket"]
```

### 5.1 Branch A — Interrupted Turn Had Zero External Side Effects

When the aborted turn has not mutated the desktop or VFS memory yet (typically interrupted during TTFT, during narration streaming, or during a `sleep`-only phase), Skydive performs **clean rollback on both the wire and memory planes**:

1. **Orphan Screenshot & Chain Rollback (`ResponsesClient.rollbackInFlightResponseItems()`, `ResponsesClient.swift:1434–1462`)**:
   - Every item appended to `ResponsesConversationWindow` for the in-flight turn (its user turn text, attached uncached `input_image`, and any partial assistant output) is tracked by index in `inFlightResponseAppendedIndices`.
   - On `cancelResponse()`, `rollbackInFlightResponseItems()` filters strictly to `indices >= syncedItemCount` (never touching already-committed prefix history) and removes those unsynced tail items in place, clamping `committedItemCount` while **preserving `lastServerResponseID` and `syncedItemCount`**.
   - Telemetry records `responses.aborted_turn_rollback` (`rolled_back_items`, `rolled_back_images`, `retained_items`, `preserved_chain`).
   - Because `lastServerResponseID` and `syncedItemCount` remain untouched and `appendOnlyIntact` stays `true`, the replacement turn's `buildRequestPayloadWithChain` (`lines 1474–1519`) still sends only the strict new delta chained off `previous_response_id`—keeping the Azure Prompt Cache prefix strictly monotonic and preserving steady-state (~95%) KV cache reuse.

2. **Bounded Voice Fragment Recovery (`UnactedVoiceFragmentBuffer`, `ActiveTurnBargeInGuard.swift:364–434`)**:
   - Maintains up to `defaultMaxFragments = 4` `UnactedVoiceFragment(text:capturedAt:)` entries with a sliding TTL of `defaultMaxWindowSeconds = 10.0` seconds.
   - **Sub-branch A1 — Explicit Cancel / Stop (`"停"`, `"算了"`, `"取消"`, `"forget it"`, `"don't send"`)**:
     - `unactedVoiceBuffer.clearAndCount()` discards all pending un-acted fragments and emits `voice.unacted_discarded`.
     - Because `interruptActiveTurnSilently(skipTrajectoryRecord: previousWasUnactedVoiceTurn)` cleared the aborted turn's trajectory fields instead of calling `recordActiveTurnTrajectoryIfNonEmpty(interrupted: true)`, an aborted preference utterance such as `"记住以后默认用英文"` immediately followed by `"算了"` **never enters `unconsolidatedTrajectories`**, so `MemoryConsolidator` can never distill a cancelled preference into `memory.md` or `preferences.md`.
     - Cancel utterances themselves are also never recorded into `UnactedVoiceFragmentBuffer`, so a subsequent turn after `"算了"` (e.g., `"上"`) starts completely clean.
   - **Sub-branch A2 — Rapid Follow-Up or Self-Correction (e.g., `"慢一点"` → `"上右"` → `"下"`)**:
     - The aborted turn's raw voice text is recorded via `unactedVoiceBuffer.record(fragment:at:now:)` (pruning entries older than `10.0 s` and capping at `4` fragments).
     - `composePrompt(latestVoice:now:)` renders a structured two-layer prompt and logs `voice.unacted_coalesced`:
       ```text
       [Earlier unexecuted voice]: 慢一点 | 上右
       [Latest voice]: 下
       ```
     - Keeping earlier fragments separated from `[Latest voice]` gives the model full context for additive chains (`"慢一点"` + `"上右"` + `"下"`) while preserving clear recency priority when the user self-corrects.
     - As soon as a subsequent turn actually executes an external OS action (`DesktopSession.swift:1880–1882`), applies a VFS patch (`DesktopSession.swift:1731`), finishes normally (`completeActiveTurn`), switches to text input, or receives `interrupt()`, `unactedVoiceBuffer` is immediately cleared.

### 5.2 Branch B — Interrupted Turn Already Executed Partial External Actions

The moment the prior turn has executed at least one external OS action (`activeTurnExecutedExternalAction == true`, e.g. `press up` already fired) or touched VFS memory (`activeTurnAppliedAnyVFSPatch` / `pendingVFSPatchTasks`), rolling back voice text would create a dangerous reality mismatch:

1. **Zero Voice Replay**: `previousWasUnactedVoiceTurn` evaluates to `false`, so `unactedVoiceBuffer.clear()` runs and the old voice prompt is **never** coalesced into the new turn. Saying `"左"` after `"上"` already executed `press up` will never re-trigger `press up`.
2. **Real Post-Action State Handoff (`TurnState.interruptedActionsSummary`)**:
   - `handleInterruptedExternalActionsIfNeeded()` (`DesktopSession.swift:1321–1334`) invalidates any stale `prewarmedFrame` (`invalidatePrewarmedFrames()`) and condenses the last up to 5 compact descriptions (`activeTurnExternalActionDescriptions.suffix(5)`, e.g. `"press up"` or `"hotkey spotlight, text Notes"`) into `lastInterruptedActionSummary`.
   - `runUserTurn` (`DesktopSession.swift:1410–1455`) sees `prewarmedFrame == nil`, captures a **fresh post-action screenshot** (`captureLatestFrame(forceFresh: true)`), and passes `consumeInterruptedActionSummary()` into `buildTier2TurnHeader(...)` → `SkydiveSystemPrompt.TurnState.interruptedActionsSummary`.
   - `SkydiveSystemPrompt.buildTurnHeader(_:)` (`SkydiveSystemPrompt.swift:379–381`) injects a concise factual line directly into the Tier-2 header:
     ```text
     Interrupted prior turn executed: press up
     ```
   - The model receives both the exact actions that already landed on macOS and the fresh screenshot showing their real visual outcome, enabling seamless continuation from ground truth.
3. **Accurate Trajectory Recording**: `skipTrajectoryRecord` is `false`, so `recordActiveTurnTrajectoryIfNonEmpty(interrupted: true)` preserves the partial execution record for telemetry and fallback-retry pattern learning.

---

## 6. Key Design Principles & Tech-Talk Takeaways

1. **Decouple logical cancellation from physical transport.**
   Aborting an LLM generation should send an HTTP/2 `RST_STREAM` for one `URLSessionDataTask`, not nuke the underlying TCP + TLS 1.3 connection pool. Reserve `URLSession.invalidateAndCancel()` strictly for `disconnect()` and genuine socket-level faults.
2. **Gate interruption at the semantic + acoustic boundary, never raw energy.**
   Use `.speechStarted` to *prepare* (frontmost app snapshot, pre-screenshot, socket/KV prewarm), not to *kill*. Combining local neural endpointing (Silero VAD + stepped Smart-Turn + `0.015` RMS floor) with an active-turn lexical/acoustic guard (`0.024` RMS + soft-voice control bypass + narrow `"don't"` verb classification) eliminates false barge-ins without sacrificing crisp emergency stops.
3. **Separate side-effect-free rollback from partial-execution handoff.**
   A turn interrupted before touching the OS is safely reversible and benefits from bounded voice coalescing (`UnactedVoiceFragmentBuffer`). Once a single `CGEvent` or VFS patch lands, never replay old voice intent—invalidate pre-captures, shoot a fresh frame, and hand off ground truth via `TurnState.interruptedActionsSummary`.
4. **Preserve Prompt Cache prefix monotonicity across aborts.**
   Rolling back only unsynced tail indices (`>= syncedItemCount`) on cancellation excises orphan uncached screenshots without disturbing `lastServerResponseID` or `syncedItemCount`, keeping Azure Prompt Cache hits high even under rapid conversational turn-taking.
5. **Never let cancelled intent poison long-term memory.**
   When an un-acted voice turn is overridden or cancelled (`"记住以后默认用英文"` → `"算了"`), explicitly bypass `MemoryConsolidator` trajectory recording so aborted thoughts never harden into persistent `memory.md` / `preferences.md` rules.

---

## Appendix: Verified Implementation & Telemetry Reference (`03d81f1`)

| Module Path | Key Symbols | Verified Contracts & Constants |
|---|---|---|
| `swift/Sources/CopilotSkydive/Audio/HybridVoiceActivityDetector.swift` | `HybridVoiceActivityDetector`, `SpeechUtteranceMetrics`, `Decision` | `sileroRMSPreGateThreshold = 0.004`, `sileroStartThreshold = 0.50`, `sileroStopThreshold = 0.35`, `neuralMinSpeechMs = 80`, `earlySmartTurnMinSilenceMs = 220`, `earlySmartTurnThreshold = 0.92`, `smartTurnProbeSilenceMs = 340`, `smartTurnThreshold = 0.50`, `smartTurnRecheckIntervalMs = 150`, `smartTurnMaxSilenceMs = 1200`, `minUtterancePeakRMS = 0.015`, `rejectedAsFarField` |
| `swift/Sources/CopilotSkydive/Audio/SileroVADDetector.swift` | `SileroVADCoreMLDetector`, `SpeechActivityDetector` | CoreML frame-level neural speech classifier |
| `swift/Sources/CopilotSkydive/Audio/SmartTurnDetector.swift` | `SmartTurnCoreMLPredictor`, `AcousticTurnPredictor`, `TurnAudioRingBuffer` | CoreML Smart-Turn v3.2 semantic end-of-turn predictor |
| `swift/Sources/CopilotSkydive/Audio/AzureTranscriptionClient.swift` | `AzureTranscriptionClient`, `AzureTranscriptionEvent`, `StreamingPartialTranscriptBuffer` | Voice Live v1 WebSocket (`azure-streaming-asr`), emits `.speechStarted`, `.speechStopped`, `.completed(..., metrics:)` |
| `swift/Sources/CopilotSkydive/Config/EnvConfig.swift` | `EnvConfig` | `defaultVADMinUtterancePeakRMS = 0.015`, `defaultVADActiveTurnMinPeakRMS = 0.024`, `defaultSmartTurnEarlyMinSilenceMs = 220`, `defaultSmartTurnEarlyThreshold = 0.92` |
| `swift/Sources/CopilotSkydive/Skydive/ActiveTurnBargeInGuard.swift` | `ActiveTurnBargeInGuard`, `isExplicitCancelOrStopUtterance(_:)`, `UnactedVoiceFragmentBuffer` | Active-turn RMS (`0.024`) + ghost floor (`0.015`) + soft-voice control/directional bypass + `cancelNegatedActionVerbsEN` + filler DP; buffer `defaultMaxFragments = 4`, `defaultMaxWindowSeconds = 10.0` |
| `swift/Sources/CopilotSkydive/Skydive/AdaptiveWaitController.swift` | `TurnEpochCoordinator`, `DesktopSession.bumpTurnEpoch()`, `sleepCheckingEpoch`, `performAdaptiveSleep`, `EarlyExitWaitDetector` | `<5 ms` epoch wake for soft `sleep` (`>= 500 ms`, `100 ms` poll), strict `sleep hard`, inter-command settle (`80 ms` / `30 ms`), and post-action settle (`100 ms`) |
| `swift/Sources/CopilotSkydive/DesktopControl/DesktopInput.swift` | `CommandExecutor.executeSleep(_:)`, `CommandExecutor.releaseAllHeldInputs()` | Clamped `<= 60,000 ms` sleep dispatch; atomic release order: regular keys → mouse buttons → modifiers |
| `swift/Sources/CopilotSkydive/Transport/ResponsesVoiceDirectTransport.swift` | `ResponsesVoiceDirectTransport`, `handleTranscriptionEvent(_:)` | Bridges Audio/ASR + Vision/Action planes; `.speechStarted` prewarms HTTP/2 socket & Tier-1 KV Cache without cancelling active SSE |
| `swift/Sources/CopilotSkydive/Transport/ResponsesClient.swift` | `ResponsesClient`, `ResponsesURLSessionStreamBridge`, `ResponsesConversationWindow`, `cancelResponse()`, `rollbackInFlightResponseItems()` | `URLSessionDataTask.cancel()` → HTTP/2 `RST_STREAM` on persistent `URLSession`; tail-only rollback preserving `lastServerResponseID` + `syncedItemCount` |
| `swift/Sources/CopilotSkydive/Skydive/DesktopSession.swift` | `SpeechOnsetSnapshot`, `externalOSActionCommands`, `submitPrompt`, `interruptActiveTurnSilently`, `handleInterruptedExternalActionsIfNeeded`, `interrupt`, `drainPendingCommands` | Orchestrates Stage 1 onset pre-capture, Stage 2 epoch brake, Stage 3 Branch A/B recovery, and `MemoryConsolidator` trajectory exclusion |
| `swift/Sources/CopilotSkydive/Skydive/SkydiveSystemPrompt.swift` | `SkydiveSystemPrompt.TurnState`, `buildTurnHeader(_:)` | Renders `Interrupted prior turn executed: <summary>` from `TurnState.interruptedActionsSummary` |
| `swift/Sources/CopilotSkydive/Memory/MemoryConsolidator.swift` | `MemoryConsolidator`, `MemoryTrajectoryRecord`, `MemoryConsolidationTrigger` | Distills non-skipped trajectories into persistent `memory.md` and `preferences.md` |

### Key Observability Telemetry Events

- `voice.barge_in_ignored` — emitted by `DesktopSession` when `ActiveTurnBargeInGuard` rejects an active-turn transcript (`reason`, `text_preview`, `peak_rms`, `mean_rms`, `duration_ms`).
- `voice.unacted_coalesced` — emitted when Branch A merges `1...4` earlier un-acted voice fragments (`fragment_count`).
- `voice.unacted_discarded` — emitted when an explicit cancel/stop utterance discards pending un-acted voice fragments (`reason: "explicit_cancel"`, `discarded_count`).
- `responses.aborted_turn_rollback` — emitted by `ResponsesClient.rollbackInFlightResponseItems()` (`rolled_back_items`, `rolled_back_images`, `retained_items`, `preserved_chain`).
- `sleep.executed` — emitted with `requested_mode`, `effective_mode`, `requested_ms`, `actual_ms`, `saved_ms`, `early_exited`, and `exit_reason` (`completed` / `early_exit` / `cancelled`).
