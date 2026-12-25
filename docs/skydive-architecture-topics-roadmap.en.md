> 🌐 Language: [English](./skydive-architecture-topics-roadmap.en.md) | [简体中文](./skydive-architecture-topics-roadmap.md)

# Copilot Skydive Deep-Dive Architecture Topics Roadmap (5-Way Roundtable Consensus)

> **Scope & Ground Truth**: This document captures the prioritized long-term deep-dive architecture roadmap established by our heterogeneous 5-way engineering roundtable (**GitHub Copilot + Claude Code + OpenAI Codex + Gemini CLI + Grok CLI**). Rather than enumerating features, it systematically plans a set of hardcore technical articles that thoroughly answer **How it is implemented + Why it must be designed this way + Where its counter-examples and boundaries lie (When Not)**.
>
> - **Source Verification Baseline (2026-12-24)**: `ZhaoChaoqun/Copilot-Skydive` `origin/main` (`0eb52fc`, comprising 76 core Swift files under `swift/Sources/CopilotSkydive/`, plus 5 in `CopilotSkydiveEval/` and 1 in `CopilotSkydiveApp/`, totaling 82 source files and 53 test files).
> - **Path Convention**: Core Swift library paths below are relative to `swift/Sources/CopilotSkydive/`; evaluation toolchain and test paths are written as full repository-relative paths and have all been verified to exist.
> - **Companion First Deep Dive Shipped**: The unanimously voted **Top #1 topic** shipped in the same PR: [`docs/why-command-dsl-over-function-calling.md`](./why-command-dsl-over-function-calling.md).

---

## 1. Existing Documentation Landscape & Deduplication Boundaries (Avoid Reinventing the Wheel)

Before proposing new topics, all five participants mapped out every document already merged on `origin/main` as well as concurrent in-flight series docs to guarantee **zero overlap and strong complementarity**:

| # | Existing / In-Flight Document | Status | Core Topics Already Covered (Not Repeated Below) |
|---|---|---|---|
| **A1** | [`docs/dsl-design-and-33-to-31-evolution.md`](./dsl-design-and-33-to-31-evolution.md) | ✅ Merged on `main` | Full 33→31 primitive taxonomy, 1:1 replication mapping against original Skydive, why `drag` and `wait` were retired |
| **A2** | [`docs/streaming-command-interpreter-architecture.md`](./streaming-command-interpreter-architecture.md) | ✅ Merged on `main` | L0–L3 four-layer streaming parser implementation (`ResponsesSSEParser`, `ReplyStreamParser`, FIFO executor, sub-line preview, `TurnEpochCoordinator`) |
| **A3** | [`docs/barge-in-and-sse-interruption-architecture.md`](./barge-in-and-sse-interruption-architecture.md) | ✅ Merged on `main` | Three-stage voice barge-in, HTTP/2 `RST_STREAM` cancellation, `<5 ms` epoch brake, and branching context rollback |
| **A4** | [`docs/multi-agent-roundtable-ai-best-practices.md`](./multi-agent-roundtable-ai-best-practices.md) | ✅ Merged on `main` | 5-way roundtable methodology, parallel bake-offs, adversarial review, and `it2` orchestration practices |
| **A5** | [`docs/cascaded-asr-llm-vs-voice-live-architecture.md`](./cascaded-asr-llm-vs-voice-live-architecture.md) | ✅ Merged on `main` (PR #67) | Client-side Cascaded (standalone Voice Live transcription + direct Responses API) vs. unified Voice Live control-plane ownership and 3-phase migration roadmap |
| **B1** | Event Stream Multiplexing & 4-Surface Projection | 🚧 Parallel series topic | Routing topology from one unified event stream onto Narration Capsule, `ink text1`, Vector/Platter, and Canvas surfaces |

---

## 2. 5-Way Roundtable Consensus Priority Overview (P0 / P1 / P2)

After independently auditing all 76 core Swift modules and live telemetry, the five participants converged on **11 zero-overlap deep-dive architecture topics** (`4 P0 + 4 P1 + 3 P2`) organized along four pillars: **Protocol & Cost (P0-1/2) → Perception & Control Loop (P0-3/4, P1-5) → Verification & Memory (P1-6/7) → Rendering & macOS Systems Physics (P1-8, P2-9/10/11)**.

```mermaid
flowchart TB
    subgraph P0["P0 · Core Architecture Decisions & Bottlenecks (Highest Impact & Trade-Offs)"]
        T1["P0-1 ✅ Shipped in This PR<br/>Command DSL vs Function Calling"]
        T2["P0-2<br/>TPM Economics · Prompt Cache · 429 Chain Protection"]
        T3["P0-3<br/>Unified Visual Coordinates · Multi-Display Fence · HID Calibration"]
        T4["P0-4<br/>Sub-Second TTFT · CoreML Endpointing · Speculative Inference"]
    end

    subgraph P1["P1 · Closed-Loop Safety, Verification, Memory & Native Graphics"]
        T5["P1-5<br/>Open-Loop Batch Safety · Adaptive Waiting · Human Takeover"]
        T6["P1-6<br/>Desktop End-State Verification · Standalone Eval · QA Loop"]
        T7["P1-7<br/>Cache-Preserving VFS Memory Loop & Text-Only Distillation"]
        T8["P1-8<br/>6-Petal Metal Blossom & Strict 0-FPS Discipline"]
    end

    subgraph P2["P2 · macOS Systems Engineering Physics & Escape Hatches"]
        T9["P2-9<br/>ScreenCaptureKit 15fps Physics & Hot-Frame Deduplication"]
        T10["P2-10<br/>Native Floating Overlays & 6-Stage Ink Physics Choreography"]
        T11["P2-11<br/>Low-Token Incremental AX Tree Compression & inspect Trade-Offs"]
    end

    T1 --> T2
    T1 --> T5
    T3 --> T5
    T4 --> T2
    T5 --> T6
    T2 --> T7
    T9 --> T3
    T9 --> T5
    T10 --> T8
    T11 --> T3
```

---

## 3. 5-Way Model Family Voting Matrix

The table below faithfully records each participant's (**GitHub Copilot, Claude Code, OpenAI Codex, Gemini CLI, Grok CLI**) independent priority placement and topic consolidation mapping (`—` indicates the participant did not split it separately or folded it into an adjacent topic):

| ID | Consensus Topic | Target Filename | Copilot | Claude | Codex | Gemini | Grok | Consensus Strength | Status |
|---|---|---|---|---|---|---|---|---|---|
| **P0-1** | **Command DSL vs Function Calling** | [`why-command-dsl-over-function-calling.md`](./why-command-dsl-over-function-calling.md) | **P0 #1** | **P0 #1** | **P0 #1** | **P0 #1** | **P0 #1** | **5/5 Unanimous #1** | ✅ **Shipped in PR** |
| **P0-2** | **TPM Economics, Prompt Cache & 429 Chain Protection** | `tpm-economics-prompt-cache-and-rate-limit-architecture.md` | **P0 #2** | **P0 #3** | **P0 #3** | **P0 #2** | **P0 #3** | **5/5 Unanimous P0** | 📋 Planned |
| **P0-3** | **Unified Visual Coordinates, Multi-Display Fence & HID Calibration** | `visual-coordinates-multidisplay-and-hid-calibration.md` | **P0 #3** | **P0 #4** | **P0 #2** | **P0 #4** | P1 #5 | **5/5 (4×P0)** | 📋 Planned |
| **P0-4** | **Sub-Second TTFT: Edge-Cloud Endpointing + KV Warmup + Isolated Speculation** | `sub-second-ttft-endpointing-and-speculative-asr.md` | **P0 #4** | **P0 #2** | Merged w/ A5 | **P0 #3** | **P0 #4** | **4/5 P0** | 📋 Planned |
| **P1-5** | **Open-Loop Batch Safety, Adaptive Waiting & Human Takeover Boundaries** | `open-loop-batch-safety-and-adaptive-pacing.md` | P1 #5 | P1 #6/#8 | P1 #5 / P2 #9 | P1 #7/#8 | **P0 #2** / P1 #7 / P2 #10 | **5/5 Full Coverage** | 📋 Planned |
| **P1-6** | **Desktop End-State Verification, Standalone Eval & Telemetry-Driven QA Loop** | `ground-truth-eval-and-autonomous-qa-loop.md` | P1 #6 | — | **P0 #4 Strong** | P2 #10 | — | **3/5 (incl. 1×P0)** | 📋 Planned |
| **P1-7** | **Cache-Preserving Cross-Session VFS Memory & Async Text-Only Distillation** | `cache-preserving-vfs-memory-closed-loop.md` | P1 #7 | P2 #9 | P1 #8 | P2 #9 | P1 #6 | **5/5 Full Coverage** | 📋 Planned |
| **P1-8** | **6-Petal Metal Blossom Optical Engine & Strict 0-FPS Hibernation Discipline** | `blossom-metal-optics-and-zero-fps-discipline.md` | P1 #8 | P1 #5 | P2 #10 | P1 #5 | — | **4/5 Coverage** | 📋 Planned |
| **P2-9** | **ScreenCaptureKit 15fps Physics, Hot-Frame Cache & Static-Frame Deduplication** | `screencapturekit-hot-frame-and-capture-physics.md` | P2 #9 | Merged w/ P1-5 | P1 #6 | Merged w/ P1-5 | P1 #8 | **3/5 Standalone** | 📋 Planned |
| **P2-10** | **macOS Native Overlay Engineering & 6-Stage `ink text1` Choreography** | `macos-overlay-windowing-and-zero-tts-choreography.md` | P2 #10 | P1 #7 / P2 #10 | — | P1 #6 | — | **3/5 Coverage** | 📋 Planned |
| **P2-11** | **Low-Token Incremental AX Tree Compression & `inspect` Escape Hatch** | `accessibility-tree-semantic-compression.md` | P2 #11 | — | P1 #7 | Merged w/ P0-3 | P2 #9 | **3/5 Coverage** | 📋 Planned |

> **Consolidation Note**: To prevent fragmented write-ups, all five participants agreed to consolidate tightly coupled mechanisms into single cohesive articles—for example, combining rapid key pacing, `sleep soft/hard` motion settling, `RapidPressBurstWatchdog`, `PhysicalInputMonitor`, `SecureInputFocus`, `confirm` review gating, and `release`-first input semantics into **P1-5**; and folding Grok's proposed 60s `.dormant` voice WebSocket lifecycle and `VoiceCueSoundPlayer` into **P0-4**.

---

## 4. Detailed Topic Specifications (How + Why + Source Index)

### P0 Tier: Highest Architectural Leverage & Decisive Engineering Trade-Offs

#### P0-1 · Why Computer-Use Agents Choose Command DSL Over Function Calling
- **Target File**: [`docs/why-command-dsl-over-function-calling.md`](./why-command-dsl-over-function-calling.md) (✅ **Completed in this PR**)
- **Core Thesis (How + Why)**: Even though Function Calling supports streaming arguments, batched tool calls, and Prompt Caching, why does the inner high-frequency desktop control loop still insist on a plain-text line protocol? Quantitatively argued across six dimensions: multi-step latency & pipeline overlap (live T13 executing 28/40 rapid keys before `response.done`), separate Input/Output/TPM budgets, sub-line semantic commit, strict `call_id` pairing deadlock vs. lock-free Tier-3 self-healing, SFT/RL affinity, and honest counter-examples (when MCP / Function Calling is strictly superior).
- **Core Source Modules**: `DesktopControl/DesktopCommandSyntax.swift`, `Skydive/SkydiveSystemPrompt.swift`, `Skydive/DesktopSession.swift`, `Transport/ResponsesClient.swift`, `Config/TelemetryLogger.swift`.

#### P0-2 · TPM Economics, Prompt Cache Engineering & 429 Chain Protection for Long-Horizon Visual Desktop Agents
- **Proposed File**: `docs/tpm-economics-prompt-cache-and-rate-limit-architecture.md`
- **Core Thesis (How + Why)**:
  - **Why can a single user blow past 50K TPM effortlessly?** Derives the $O(N^2)$ triangular token growth of multi-screenshot history, exposes the production reality that **`cached_tokens` still count 100% against Azure TPM rate-limit buckets** (high cache hit rate saves cost and TTFT, not 429s), and quantifies hidden TPM inflation when omitting `max_output_tokens` causes conservative server-side output reservation.
  - **How it works**: `store: true` + `previous_response_id` delta chaining, `prompt_cache_key` pinning, locking `reasoning.effort = .none` (preventing mid-session KV Cache invalidation), `12→4` in-turn screenshot watermarking + `>=6→2` turn-end compaction, `SleepScreenSnapshot` static-frame deduplication (`[Screen unchanged after sleep]`), transactional `prePrunePrefix` 429 chain-preserving rollback (rolling back failed user input without destroying the healthy prefix), and `ResponsesRateLimitGate` 35–120s global cooldown (simultaneously pausing speculation, KV warmup, and background memory distillation).
- **Core Source Modules**: `Transport/ResponsesClient.swift`, `Transport/ResponsesRateLimitGate.swift`, `Skydive/SessionCaptureCoordinator.swift`, `Memory/MemoryConsolidator.swift`, `swift/Tests/CopilotSkydiveTests/TPMHardeningAndRateLimitTests.swift`.

#### P0-3 · Is the Screen You Saw Still the Screen You're Clicking? Unified Visual Coordinates, Multi-Display Fences & Physical HID Calibration
- **Proposed File**: `docs/visual-coordinates-multidisplay-and-hid-calibration.md`
- **Core Thesis (How + Why)**:
  - **Why might the screen the model reasoned over no longer match reality?** During 1.5–2.5s of multimodal inference, the user may switch displays or plug/unplug monitors; using fragmented coordinate systems across pointer clicks, overlays, AX trees, and secondary displays invites systematic Retina non-1.0 `ptScale` and multi-monitor origin bugs.
  - **How it works**: `1056px` default vision width and a 100% unified picture-pixel grid (`CoordinateResolver`); bottom multi-display thumbnail strip (`MultiDisplayComposition`) with `DisplayFrameFence` **Peek / Commit** generation fencing (rejecting cross-display coordinates until a real frame of the new display is confirmed); `SessionCaptureCoordinator.finalizeCapturedFrame` 4-step atomic frame finalization (preserving the uncomposited clean `backdropCGImage` and updating `activeCapturedDisplayID` last); red crosshair closed-loop calibration (`PointerMarkerAnnotator`); `600pt` logarithmic cursor speed curve + linear drag interpolation (`DesktopAction.swift`); 34 live-resolved `SymbolicHotKeys`.
- **Core Source Modules**: `Capture/CoordinateResolver.swift`, `Capture/MultiDisplayComposition.swift`, `Capture/PointerMarkerAnnotator.swift`, `Skydive/MultiDisplayCoordinator.swift`, `Skydive/SessionCaptureCoordinator.swift`, `DesktopControl/DesktopAction.swift`, `DesktopControl/SymbolicHotKeys.swift`.

#### P0-4 · Sub-Second TTFT Edge-Cloud Latency Engineering: Local CoreML Endpointing, KV Warmup & Isolated Partial-ASR Speculative Inference
- **Proposed File**: `docs/sub-second-ttft-endpointing-and-speculative-asr.md`
- **Core Thesis (How + Why)**:
  - **Why can't cloud-only silence timeouts achieve natural 240ms endpointing?** The first 200–500ms of end-to-end latency is burned waiting to commit an utterance and paying cold KV Prefill.
  - **How it works**: Local CoreML `SileroVADDetector` + 220ms stepped semantic endpointing `SmartTurnDetector` v3.2 (`HybridVoiceActivityDetector` fused with real Mac mic noise-floor modeling); `AzureTranscriptionClient` 60s idle `.dormant` keep-alive and zero-drop `VoiceCueSoundPlayer`; lightweight `store: false` + `max_output_tokens: 16` + zero-image **KV Cache Warmup**; and **zero-context-pollution isolated Partial-ASR speculative inference** (read-only snapshot fork + strict Final transcript promotion gate + 2-strike 35s `SpeculativeCircuitBreaker` + automatic skip at `>=8` retained images).
- **Core Source Modules**: `Audio/HybridVoiceActivityDetector.swift`, `Audio/SileroVADDetector.swift`, `Audio/SmartTurnDetector.swift`, `Audio/AzureTranscriptionClient.swift`, `Audio/VoiceCueSoundPlayer.swift`, `Transport/ResponsesClient.swift`, `Skydive/DesktopSession.swift`, `Config/EnvConfig.swift`.

---

### P1 Tier: Closed-Loop Safety, End-State Verification, Long-Term Memory & Native GPU Rendering

#### P1-5 · Why Open-Loop High-Speed Batching Doesn't Run Blind: Physical Safety Guardrails, Adaptive Motion Settling & Human Takeover Boundaries
- **Proposed File**: `docs/open-loop-batch-safety-and-adaptive-pacing.md`
- **Core Thesis (How + Why)**:
  - **Why can we safely let a model emit 40 consecutive keys in one turn without spraying keystrokes into the wrong window or a password field?** Safety cannot rely on prompt obedience—it must be enforced by physical client-side execution vetoes.
  - **How it works**:
    1. **High-speed pacing & motion settling**: Unmodified rapid press at `~25ms/key` (`10ms` down + `15ms` up, `DesktopInput.swift`); `AdaptiveWaitController` distinguishing soft `sleep <ms>` (`>=500ms` enabling `EarlyExitWaitDetector` via live `SCStream` `32×20` luma MAD + `maxBlockMAD` + foreground PID jump) vs. strict `sleep <ms> hard`;
    2. **Mid-batch emergency brake & window lock**: `RapidPressBurstWatchdog` halting remaining queued keys on foreground PID change or consecutive visual no-ops; `SessionCaptureCoordinator`'s macOS 27.3 `com.apple.campo` / `com.apple.Spotlight` centered-overlay focus verification (`<=350ms`);
    3. **Physical input semantics & human co-driving**: Strict `release`-first anti-stuck-key guard + surrogate-safe UTF-16 chunked Unicode entry + `PeriodSubstitutionGuard` (`DesktopText.swift`); `PhysicalInputMonitor` instant yield on physical mouse/keyboard conflict + 400ms double-`Esc` emergency stop; `SecureInputFocus` password-field hard block; pure geometric multi-display `ActionGate` Dock exclusion; and `confirm MS X,Y`, the sole human-in-the-loop gate among all 31 primitives.
- **Core Source Modules**: `Skydive/AdaptiveWaitController.swift`, `Skydive/RapidPressBurstWatchdog.swift`, `Skydive/SessionCaptureCoordinator.swift`, `Skydive/PhysicalInputMonitor.swift`, `Skydive/SecureInputFocus.swift`, `Skydive/SkydiveActions.swift`, `Skydive/SkydiveAppSession.swift`, `DesktopControl/DesktopInput.swift`, `DesktopControl/DesktopText.swift`, `DesktopControl/ClickPacing.swift`.

#### P1-6 · How Do You Prove the Agent Actually Succeeded? From Tool-OK to Desktop End-State Verification & Telemetry-Driven QA Loop
- **Proposed File**: `docs/ground-truth-eval-and-autonomous-qa-loop.md`
- **Core Thesis (How + Why)**:
  - **Why does "tool returned `ok: true`" ≠ "model claimed done" ≠ "real desktop achieved the user's goal"?** (E.g., PR #66 where the model opened an empty canvas and stopped prematurely, or clicked an older chat thread instead of sending a new message.)
  - **How it works**: Dissects the standalone in-process evaluation suite `CopilotSkydiveEval` (`EvalRunner`, `EvalGrader`, `EvalJudge`, `evals/core_cases.json`, `scripts/run_eval.sh` with isolated temp VFS and `--dry-run`/`--judge`), `TelemetryLogger` structured `events.jsonl` evidence chains, and how pairing with external real-machine observation tooling (native zero-drift A/V capture + deterministic Audio Fixture event replay) builds an unattended regression loop.
- **Core Source Modules**: `swift/Sources/CopilotSkydiveEval/EvalRunner.swift`, `swift/Sources/CopilotSkydiveEval/EvalGrader.swift`, `swift/Sources/CopilotSkydiveEval/EvalJudge.swift`, `swift/Sources/CopilotSkydiveEval/EvalModels.swift`, `evals/core_cases.json`, `scripts/run_eval.sh`, `Config/TelemetryLogger.swift`.

#### P1-7 · Cache-Preserving Cross-Session VFS Memory Loop: Frozen Snapshots, Atomic Patches & Optimistic-Lock Text-Only Distillation
- **Proposed File**: `docs/cache-preserving-vfs-memory-closed-loop.md`
- **Core Thesis (How + Why)**:
  - **Why reject vector databases, and why must user memory inside the Tier-1 System Prompt NEVER be mutated mid-session?** Editing Tier-1 immediately invalidates the entire session's Prompt Cache prefix; meanwhile, unversioned async background writes can resurrect stale preferences that the user just cleared or updated inline.
  - **How it works**: Human-readable Markdown VFS (`memory.md`, `preferences.md`, `notes.md`, `taskN/notes.md`); freezing an untrusted read-only `<user_memory>` snapshot into Tier-1 at session start while routing live edits through atomic `*** Begin Patch` side-writes (`ApplyPatchProcessor`) and Tier-2 `[Memory updated]` delta notices; running background `MemoryConsolidator` strictly off the hot path (`store: false`, `reasoning.effort = none`, `max_output_tokens = 300`, **zero screenshots**), validating `mutationGeneration` optimistic locks to reject stale patches, and honoring `ResponsesRateLimitGate` 429 cooldowns.
- **Core Source Modules**: `Memory/VFSMemoryStore.swift`, `Memory/ApplyPatchProcessor.swift`, `Memory/MemoryConsolidator.swift`, `Skydive/SkydiveSystemPrompt.swift`, `swift/Tests/CopilotSkydiveTests/MemoryClosedLoopTests.swift`.

#### P1-8 · 6-Petal Metal Blossom Real-Time Optical Engine: Continuous Morphing, 21-Tap Flight Motion Blur & Strict 0-FPS Power Discipline
- **Proposed File**: `docs/blossom-metal-optics-and-zero-fps-discipline.md`
- **Core Thesis (How + Why)**:
  - **How does an always-on desktop AI assistant achieve 120Hz liquid-glass optical richness AND silent 0% GPU power when idle?** Continuous idle rendering drains laptop battery, while publishing high-frequency updates on top-level `AppState` triggers catastrophic full-tree SwiftUI re-renders.
  - **How it works**: Clean-room Metal shaders (refractive index `1.47`, crease-free parametric capsule↔6-petal `bloom` contour, silk dye tides & caustics), `BlossomFlexState` elastic glass shoulder bending, `ComposerFlightController` 21-tap GPU directional flight blur, `BlossomAcousticEngine` acoustic envelope mapping, weak-proxy state-tiered `CADisplayLink` scheduling (`.interactive` / `.active` / `.tail` / `.paused`), and leaf-isolated `AudioMeterModel` with hardware noise deadband locking idle states to strictly **0 FPS**.
- **Core Source Modules**: `UI/BlossomMetalSurface.swift`, `UI/BlossomAcousticEngine.swift`, `UI/ComposerFlightController.swift`, `UI/ComposerPanel.swift`, `UI/GrowingComposerEditor.swift`, `UI/AudioMeterModel.swift`, `UI/BlossomStatusPillModel.swift`.

---

### P2 Tier: macOS Systems Engineering Physics & Structured Escape Hatches

#### P2-9 · macOS ScreenCaptureKit Capture Physics: 15 fps Damage-Driven Streams, `.idle` Heartbeats, Hot-Frame Buffering & Static-Frame Deduplication
- **Proposed File**: `docs/screencapturekit-hot-frame-and-capture-physics.md`
- **Core Thesis (How + Why)**:
  - **Why does a static desktop trick naive monitors into thinking a healthy capture stream died?** `SCStream` is a damage-driven ~15 fps stream (`66.7ms` nominal, `83.3ms` 5-vsync jitter) that delivers `imageBuffer == nil` `.idle` callbacks when nothing changes on screen; failing to refresh liveness on `.idle` triggers destructive stream rebuilds during multi-second LLM TTFT.
  - **How it works**: Persistent hot-frame buffering, `.idle` heartbeat refresh (`recordIdleHeartbeat`), monotonic frame `sequence` numbers preventing stale thumbnail reuse, `SCContentFilter` self-PID exclusion & caching, display/resolution rebuilds, native ROI cropping, and `SleepScreenSnapshot` static-frame deduplication.
- **Core Source Modules**: `Capture/ScreenCapture.swift`, `Skydive/SessionCaptureCoordinator.swift`, `Capture/MultiDisplayComposition.swift`.

#### P2-10 · macOS Native Desktop Overlay Engineering & Zero-TTS Visual Choreography
- **Proposed File**: `docs/macos-overlay-windowing-and-zero-tts-choreography.md`
- **Core Thesis (How + Why)**:
  - **Without voice output (Zero-TTS), how do we give users unmistakable state clarity while guaranteeing every transparent overlay never steals focus, never leaks into screenshots, and never pollutes XCTest?**
  - **How it works**: Non-input `NSPanel` iron laws (`.nonactivatingPanel`, `ignoresMouseEvents == true`, `canBecomeKey/Main == false`, `applyOverlaySharingType`); `.stationary` immunity to Show Desktop / Exposé; external-PID-scoped `windowAtAttachment`; zero-padding circular `hitTest` dismiss button (`InkCloseHoverController`); unidirectional `DesktopOverlayProjector` preventing dismissed annotations from resurrecting on display switches; Rec.709 backdrop luminance auto-contrast; Law-of-Cosines G1-continuous concave metaball 6-stage `InkTextPillAnimation` (265ms entrance overlapped with SSE + 67ms left-to-right wipe exit); and below-wallpaper (`kCGDesktopWindowLevel - 1`) zero-pixel XCTest isolation (PR #65).
- **Core Source Modules**: `UI/DesktopCanvasPanel.swift`, `UI/GlassPrimitives.swift`, `UI/InkCloseHoverController.swift`, `UI/NarrationCapsulePanel.swift`, `DesktopControl/InkTextPillAnimation.swift`, `DesktopControl/InkTracking.swift`, `DesktopControl/DesktopDrawingOverlay.swift`, `Skydive/DesktopOverlayProjector.swift`, `swift/Tests/CopilotSkydiveTests/ArchitectureContractTests.swift`.

#### P2-11 · Low-Token Incremental macOS Accessibility Tree Compression & the `inspect` Escape Hatch
- **Proposed File**: `docs/accessibility-tree-semantic-compression.md`
- **Core Thesis (How + Why)**:
  - **Why can't a desktop agent stuff the full AX Tree into every turn, yet can't abandon AX either?** Games, Canvas drawings, and some Electron views are visually clear with sparse AX trees, whereas dense forms and tiny buttons are the exact reverse; serializing the full tree every turn blows through token budgets.
  - **How it works**: Vision-first by default, invoking parameterless `inspect` on demand only when pixels are ambiguous; budgeted DFS traversal, meaningless container collapsing, independent focused-element extraction, same-PID incremental text diffing, and an honest breakdown of the engineering trade-off where set-based diffing drops sibling ordering.
- **Core Source Modules**: `AccessibilitySupport/UIElementTreeTransaction.swift`, `AccessibilitySupport/AccessibilityTreePresentation.swift`, `DesktopControl/DesktopCommandSyntax.swift`, `swift/Tests/CopilotSkydiveTests/AccessibilitySupportTests.swift`.

---

## 5. Recommended Writing & Publishing Cadence

1. **Wave 1 (Protocol & Economics Backbone — Underway)**: **P0-1** (completed in this PR) → **P0-2** (TPM economics & 429 chain protection) → **P0-3** (multi-display coordinates & physical fences) → **P0-4** (sub-second TTFT & isolated speculation). Together with merged A1–A5, these form the complete external tech-talk backbone of Copilot Skydive.
2. **Wave 2 (Closed-Loop Correctness & Engineering Depth)**: **P1-5** (open-loop batch safety) → **P1-6** (end-state verification & Eval loop) → **P1-7** (cache-preserving VFS memory) → **P1-8** (Metal Blossom 0-FPS engine).
3. **Wave 3 (macOS Systems Physics)**: **P2-9** (ScreenCaptureKit physics) → **P2-10** (overlays & Ink choreography) → **P2-11** (incremental AX compression).

> **Shared Writing Discipline**: Every topic article must follow the four hard rules established by this 5-way roundtable—**(1) verify every file path and symbol line-by-line against `origin/main`; (2) ensure every cited telemetry figure is reproducible with its exact measurement definition; (3) explicitly document counter-examples and failure boundaries; (4) never present unmeasured speculation without a controlled A/B comparison as empirical fact.**
