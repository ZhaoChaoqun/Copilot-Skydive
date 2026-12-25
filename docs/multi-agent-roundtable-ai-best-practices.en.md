> 🌐 Language: [English](./multi-agent-roundtable-ai-best-practices.en.md) | [简体中文](./multi-agent-roundtable-ai-best-practices.md)

# Multi-Agent Roundtable & Parallel Bake-Off Engineering Best Practices

> **Scope and factual baseline**: This document records the **multi-model-family AI engineering collaboration system** the Copilot Skydive team forged through real, high-intensity iteration — covering the core methodology, six battle reports with full PR/commit evidence, the `bash + it2 CLI + local JSONL/SQLite` zero-focus-steal substrate, the abundant-compute dual-track model of **isolated competitive implementation (Parallel Bake-Off) + single-author / multi-reviewer**, and four standardized playbooks plus anti-pattern red lines.
>
> Every PR number, commit SHA, Swift path and line number, test count, and tool implementation in this document has been checked against `ZhaoChaoqun/Copilot-Skydive` `origin/main` (`96b36a6`) and the global skill `~/.copilot/skills/multi-agent-roundtable/SKILL.md` plus `scripts/roundtable_helper.py`.
>
> Companion deep-dive architecture docs: [`barge-in-and-sse-interruption-architecture.md`](./barge-in-and-sse-interruption-architecture.md) · [`cascaded-asr-llm-vs-voice-live-architecture.md`](./cascaded-asr-llm-vs-voice-live-architecture.md) · [`dsl-design-and-33-to-31-evolution.md`](./dsl-design-and-33-to-31-evolution.md) · [`streaming-command-interpreter-architecture.md`](./streaming-command-interpreter-architecture.md)

---

## The one-sentence picture: why a single agent hits a ceiling, and why a multi-model-family roundtable produces an order-of-magnitude jump

> **Letting one model family write the code and then review its own code is self-confirmation inside the same reasoning basin. Organizing GitHub Copilot, Claude Code, OpenAI Codex, Gemini CLI, and Grok CLI into an adversarial engineering team is what actually breaks structural blind spots — and tears out concurrency, protocol, and cache landmines that are almost impossible to reproduce after they ship, before the code lands on `main`.**

### Three structural blind spots of single-agent self-review

1. **Shared priors and blind-spot resonance**: Boundary conditions the same model skipped at generation time (out-of-order arrival across async streams, language-level protocol-witness dispatch semantics, or a hidden cache-break cost) tend to be waved through at self-review along the same mental shortcut.
2. **Path dependence of the first abstraction**: If a single agent picks a heavy abstraction in round one (for example a `ignoringSupersededResponseEvents` flag plus a `Task.yield()` barrier to plug a concurrency hole), later patches almost always stack more patches on the wrong foundation instead of tearing it down for a cleaner model.
3. **Limited cross-modal and cross-repo vision**: Different CLI toolchains show sharply **asymmetric strengths** in long-context architecture reasoning, video frame extraction / multimodal forensics, verbatim cross-repo protocol reconciliation, low-level language audits, and lateral design divergence.

### Five-party heterogeneous collaboration topology

| Role | Tool / model family | Strength shown in practice | Typical division of labor |
|---|---|---|---|
| **Host / Moderator & Builder** | **GitHub Copilot** (primary coordination session + isolated `worktree` coding sub-sessions) | Global architecture threading, **1-second hard fact check** (against `origin/main`, telemetry, CI), isolated `worktree` landing, synthesis of multi-party disagreement, and design subtraction | Chair the roundtable, prepare the shared fact pack, puncture hallucinations, dispatch convergent fixes, gate the final merge |
| **State-machine and lifecycle hunter** | **Claude Code** | Long-context state-machine reasoning, P0 blocking finds on async cancel / re-entrancy paths, structural cleanliness | Round-1 independent review, Parallel Bake-Off contestant, architecture-tradeoff debater |
| **Cold empiricist and low-level deminer** | **OpenAI Codex** | Cross-repo protocol source reconciliation, token/cache quantitative accounting, video frame-extraction forensics, Swift dispatch semantics, and a **30-second high-density incremental final check** | Round-1/2/3 adversarial re-review, batch screen-recording audits, cross-modal forensics, contestant |
| **Wide divergence and alternative perspective** | **Gemini CLI** | Large-window lateral scan, divergent alternative interaction / architecture ideas (must be paired with the host's hard fact check to block stale-worktree hallucinations) | Four-party design roundtable, open exploration, Bake-Off alternative-architecture contestant |
| **Independent verification backup** | **Grok CLI** (`grok-build`) | Extra heterogeneous perspective and read-only `plan` audit backup (strict **honest attribution**: a timeout is recorded as non-attendance) | Supplementary roundtable perspective, independent comparative review |

### This week's quantified battle results (`ZhaoChaoqun/Copilot-Skydive` · PR #44 – #55)

Over the past week the team ran this system across the Copilot Skydive repo and shipped **PR #44 – #55** at high frequency (8 hard feature/performance PRs and 3 systematic architecture-doc PRs), holding **0 warnings, 0 test failures, and 0 production rollbacks** at that pace:

```text
Test scale and quality baseline (swift build / swift test -Xswiftc -warnings-as-errors throughout):
Before PR #44 (~420) ─▶ PR #44 (425) ─▶ PR #45 (427) ─▶ PR #47 (445) ─▶ PR #50 (456) ─▶ PR #51 (473) ─▶ PR #53 draft (497) ─▶ PR #53 three-round final (506 / 506)
                                                                                                                           ▲
                                                                                                      1 P0 + 9 P1 + 1 Swift dispatch landmine blocked before a single PR merged
```

| PR | Merge commit | Theme and delivery | Core multi-agent roundtable / review contribution |
|---|---|---|---|
| **#44** | `cd8f970` | Multi-point `ink pen` clipping, Canvas corner burrs, and Composer 116pt crop fix | Cross-agent verification of the `ptScale = 2.0` regression baseline (425 tests green) |
| **#45** | `be2571f` | Cross-session Memory read/write loop, async consolidator, and Memory management page | Held the Tier-1 frozen snapshot so Prompt Cache and inline-patch epoch safety stayed intact (427 tests) |
| **#47** | `aa3810e` | Unacted-voice merge, `sleep [hard]` (`32→31`, `wait` removed), **macOS 27.3 Spotlight**, and `ink pen up` | **Batch audit of 30 on-device recordings** directly caught `com.apple.campo`, saving ~2.5s on every app open (445 tests) |
| **#48** | `cd0113d` | 220ms stepped Smart-Turn probe and Partial ASR shadow telemetry (TTFT-1) | Strict file-isolated parallel landing, merged with 0 conflicts (447 tests) |
| **#49** | `ec5c24b` | 1-token isolated Tier-1 KV Cache warmup (cold-start first-turn TTFT) | Zero state crosstalk with the live session, guarded by 6 offline contract tests |
| **#50** | `19cb024` | `ink text1` and narration sub-line streaming render + 200ms live transcript HUD (TTFT-3) | Review incidentally found 3 transport/session hygiene hazards and fed them straight into PR #53 for a root fix (456 tests) |
| **#51** | `03d81f1` | Parse the Voice Live `intermediate` field + `confirmed+provisional` double buffer | **Cross-repo protocol source reconciliation** found the missed parse of `json["intermediate"]` (473 tests) |
| **#52 / #54 / #55** | `c097ef9` / `fc61d6a` / `853f19c` | Barge-In & SSE cancellation, 33→31 DSL evolution, Streaming Command Interpreter architecture docs | Line-by-line check of `main` symbols, constants, and control flow; deposited a teachable, auditable engineering knowledge base |
| **#53** | `96b36a6` | Isolated Partial ASR speculative inference + Final verification gate (TTFT-4) | **Three-round adversarial re-review, the flagship case**: `35f12af` → `b08116a` → `4ce9ceb` → `dd37bc3` (**506 / 506**) |

---

## 1. Six real battle reports (iron evidence, all traceable to real PRs and commits)

### Battle report 1 (flagship): PR #53 TTFT-4 three-round adversarial re-review — complementary catches and a 30-second demining

**Task background**: PR #53 (squash merge `96b36a6`) implements **TTFT-4 isolated Partial ASR speculative inference and a Final verification gate**. When the user pauses ≥160ms at the end of an utterance and the partial transcript is stable, an isolated HTTP/2 speculative request is fired early. When the authoritative Final transcript arrives, a gate decides either **promote with zero duplicate submit (HIT)** or **`RST_STREAM` discard and fall back (MISS)**. The change spans five high-concurrency core modules: `AzureTranscriptionClient.swift`, `TerraVoiceDirectTransport.swift`, `TerraResponsesClient.swift`, `RealtimeTransport.swift`, and `DesktopSession.swift`.

The first implementation, `35f12af`, already **compiled with 0 warnings and 497 tests green**. A single-agent self-review would almost certainly have merged it. After Claude Code × Codex ran a parallel adversarial re-review, three relay rounds stripped the fatal hazards sitting in deep water:

```mermaid
flowchart TD
    C0["First commit 35f12af<br/>497 tests green · 0 warnings<br/>(single-agent self-review: looks mergeable)"] --> R1

    subgraph R1["Round 1 · parallel independent full first review (Claude Code × Codex)"]
        direction LR
        CL1["Claude Code independent catch<br/>[P0] cancelled promote blindly calls unscoped cancelResponse()<br/>kills Turn B and permanently sticks the session in .thinking"]
        CX1["Codex independent catch (almost zero overlap with Claude!)<br/>[P1] lossy normalize() reuse: '输入 1.5' false-hits '输入 1/5'<br/>[P1] pendingCancelledFinalCount cross-utterance FIFO kills the prior sentence<br/>[P1] speculative pre-call to syncPictureGeometry triggers resetServerChain() early"]
    end

    R1 -->|"1 P0 + 6 P1 + 3 P2 merged into one convergent fix"| C1["Fix commit b08116a<br/>scoped cancel · strictPromotionKey · item_id set · read-only geometry check"]
    C1 --> R2

    subgraph R2["Round 2 · incremental re-review git show b08116a"]
        direction LR
        CL2["Claude Code: confirms the fix, gives a pass"]
        CX2["Codex sharp stop [P0/P1]:<br/>Task.yield() is not an AsyncStream queue barrier!<br/>+ activeUtteranceID can be overwritten by a late partial from an old utterance<br/>+ text mismatch concurrent with a window switch must check context invariants first"]
    end

    R2 -->|"architecture subtraction: delete the fragile Task.yield() barrier entirely"| C2["Fix commit 4ce9ceb<br/>end-to-end monotonic responseGeneration: UInt64<br/>+ stoppedOrSupersededUtteranceIDs + context check first"]
    C2 --> R3

    subgraph R3["Round 3 · 30-second venomous final check git show 4ce9ceb (the classic moment)"]
        CX3["Codex spots a Swift dispatch pit in one 30-second glance:<br/>TerraResponsesClient.setVersionedEventHandler omitted async!<br/>the protocol extension has a same-name async default<br/>-> dispatch through any RealtimeTransport can hit the default<br/>and silently drop responseGeneration to nil!"]
    end

    R3 -->|"1-minute precise defuse + a real existential end-to-end test"| C3["Final commit dd37bc3 -> squash 96b36a6<br/>explicit async + TerraVoiceDirectTransport existential test<br/>506 / 506 green · zero-regression merge to main"]
```

#### Technical evidence from the three review rounds

1. **Round 1 (`35f12af` → `b08116a`): the P0/P1 finds from the two models barely overlap and are highly complementary**
   - **Claude Code's P0 (lifecycle race)**: When an old speculative turn is interrupted by new speech while promotion is in flight, `promotePendingSpeculativeTurn` blindly calls unscoped `cancelResponse()`, which cuts down the **Turn B** that just took over and permanently sticks `DesktopSession` in `.thinking`. The fix adds handle-ID-scoped cancellation `cancelPromotedSpeculativeResponse(id:)` on `RealtimeTransport` (`RealtimeTransport.swift:129`).
   - **Three entirely different P1 landmines Codex caught on its own**:
     - **Lossy text-normalization false hits**: The first version reused `PartialASRShadowEvaluator.normalize()`, which was designed for shadow telemetry and strips punctuation and case. That made `"输入 1.5"` false-hit `"输入 1/5"`, `"输入 A/B"` false-hit `"输入 A.B"`, and `"type Hello"` false-hit `"type HELLO!"`. `b08116a` adds a dedicated strict comparator `strictPromotionKey(_:)` / `matchesForSpeculativePromotion(partial:final:)` (`AzureTranscriptionClient.swift:391–406`) that **trims only leading/trailing whitespace and terminal punctuation**. Internal punctuation, code symbols, and case must match exactly.
     - **Cross-utterance out-of-order cancel misfire**: The first version used an integer counter `pendingCancelledFinalCount: Int` to skip a late final of a cancelled sentence. In the scenario `A cancelled → B starts speaking → out-of-order return`, it could kill the prior sentence and let the cancelled one through. `b08116a` upgrades this to an `item_id`-exact scope set `cancelledUtteranceIDs` threaded from `AzureTranscriptionClient` through to `DesktopSession`.
     - **Speculative launch pollutes the main cache chain**: The first version called `syncTransportPictureGeometryIfNeeded` before speculative start, which rewrote live `instructions` early and triggered `TerraResponsesClient.resetServerChain()`. Even a final MISS had already punched through the main session's Azure Prompt Cache. `b08116a` switches to a pure read-only check `matchesSyncedPictureGeometry(...)` (`RealtimeTransport.swift:112`). On geometry mismatch it emits `speculative.skipped` and abandons speculation, with **100% zero side effects**.

2. **Round 2 (`b08116a` → `4ce9ceb`): delete the fragile `Task.yield()` barrier and subtract down to a monotonic epoch**
   - Claude Code re-reviewed `b08116a` and was ready to merge. Codex held the line on the newly introduced `ignoringSupersededResponseEvents` + `Task.yield()` drain trick: **Swift `Task.yield()` yields the current executor once. It is not a deterministic barrier for an `AsyncStream` async event queue.** Under load, Turn A's late events can still leak into Turn B after the barrier is removed.
   - The team did not stack more sleeps or locks on `Task.yield()`. It **subtracted**: `4ce9ceb` deletes `ignoringSupersededResponseEvents` and `Task.yield()` entirely and carries a monotonic `responseGeneration: UInt64` end to end on `RealtimeTransport` (`reserveResponseGeneration()` + `setVersionedEventHandler`). In `DesktopSession`, one line — `if let gen = responseGeneration, gen != activeResponseGeneration` — deterministically drops every stale event. It also introduces `stoppedOrSupersededUtteranceIDs` to lock `activeUtteranceID`, and moves context-invariant checks (window / display / memory version) ahead of the strict text compare.

3. **Round 3 (`4ce9ceb` → `dd37bc3`): a 30-second venomous final check defuses a Swift protocol-witness dispatch landmine**
   - Right before squash merge, we spent **30 seconds** letting Codex scan `git show 4ce9ceb`. Codex immediately spotted an extremely sharp Swift language-mechanism trap:

```swift
// Transport/RealtimeTransport.swift:83 & 150
public protocol RealtimeTransport: Sendable {
    func setVersionedEventHandler(_ handler: @escaping @Sendable (RealtimeEvent, UInt64?) -> Void) async
}
public extension RealtimeTransport {
    // The default implementation silently wipes responseGeneration to nil!
    func setVersionedEventHandler(_ handler: @escaping @Sendable (RealtimeEvent, UInt64?) -> Void) async {
        await setEventHandler { event in handler(event, nil) }
    }
}

// In 4ce9ceb, TerraResponsesClient was first written with a synchronous signature (async omitted).
// Dispatch through the existential `any RealtimeTransport` can hit the default extension
// and silently degrade generation to nil!
// dd37bc3 explicitly adds async at Transport/TerraResponsesClient.swift:1684:
public func setVersionedEventHandler(_ handler: @escaping @Sendable (RealtimeEvent, UInt64?) -> Void) async {
    self.versionedEventHandler = handler
}
```

   - `dd37bc3` fills in `async` within one minute and adds a real existential-erasure end-to-end test at `TTFT4SpeculativePartialASRTests.swift:2396`, `testRealtimeTransportExistentialDeliversNonNilResponseGenerationThroughTerraResponsesAndTerraVoiceDirect`. It verifies that after both `TerraResponsesClient` and the production composite `TerraVoiceDirectTransport` are erased to `any RealtimeTransport`, the live turn stream and the speculative promote stream both deliver a non-`nil` `responseGeneration` with 100% fidelity.
   - **Picture the miss**: if this landmine had reached production, it would show up as "an old reply crosstalks under an occasional concurrency race" — no compiler error, no log anomaly, almost impossible to reproduce stably in the field. **A 30-second incremental final check saved weeks of ghost-bug hunting.**

---

### Battle report 2: TTFT architecture roundtable — a 2-minute quantitative falsification that blocked a 14.2× cache anti-optimization

- **Background and the initial intuition**: At the TTFT optimization roundtable, the host proposed a hypothesis that sounded "very reasonable" — tighten the batch screenshot watermark of `TerraConversationWindow` (`TerraResponsesClient.swift:149–150`) from **`imageWatermarkThreshold = 24, imageWatermarkRetainCount = 8`** to **`14 → 6`**. The intuition was that keeping fewer historical screenshots would shrink multimodal input size and cut per-turn TTFT and cost.
- **Codex's cold accounting falsification**: Codex did not stay in intuition. It quantitatively accounted against the `resetServerChain()` logic at `TerraResponsesClient.swift:1513`:
  - Azure `/openai/v1/responses` relies on the `previous_response_id` incremental prefix chain for steady-state high cache hits. A normal incremental turn only sends the small uncached delta for that turn, about **1,054 tokens**;
  - Every watermark batch trim rewrites the history message array and calls `resetServerChain()`, breaking the server incremental chain and forcing the next turn to retransmit the full prefix. Uncached input instantly spikes to **15,014 tokens (a 14.2× blow-up)**!
  - Tightening from `24 → 8` (break and retransmit once every 16 new images) to `14 → 6` (break and retransmit once every 8 new images) doubles the break-and-retransmit frequency. It does not save money. It sharply raises average uncached cost and periodic cold-start spike latency on long sessions.
- **Result**: A 2-minute roundtable, driven by **evidence-based quantitative counter-evidence**, rejected a clever-looking anti-optimization and held the `24 → 8` batch watermark invariant.

---

### Battle report 3: verbatim cross-repo protocol reconciliation — caught Voice Live dropping `json["intermediate"]` (PR #51 · `03d81f1`)

- **Pain**: After Copilot Skydive integrated Azure Voice Live v1 streaming transcription (`mai-transcribe-2-streaming`), live client captions and Partial ASR shadow telemetry often lost intermediate candidate text. It looked like network jitter or the server occasionally not sending packets.
- **Cross-repo break-in**: Codex placed the Swift client `AzureTranscriptionClient.swift` side by side with the upstream Voice Live server repo `voice-agent-orchestrator` (`server/websocket_handler.py` and `docs/transcription/standalone-transcription-user-guide.md`) and caught the on-site evidence immediately:
  - The server-sent `conversation.item.input_audio_transcription.intermediate` event puts the draft text in the **`"intermediate"`** key;
  - The client previously only tried `transcript` / `delta` / `text`, and silently dropped the real `json["intermediate"]`!
- **Landing (PR #51 · `03d81f1`)**:
  - At `AzureTranscriptionClient.swift:1464`, prefer `json["intermediate"] as? String` (preserving meaningful leading spaces such as `" safari"` and the empty string `""` used to clear a draft);
  - Extract a client/transport-shared `StreamingPartialTranscriptBuffer` (`AzureTranscriptionClient.swift:253`) that aligns server semantics with an exact **`confirmedPrefix + provisionalSuffix`** double-buffer model (`delta` appends to `confirmedPrefix` and clears the old `provisionalSuffix`; `intermediate` overwrites `provisionalSuffix`). Tests rose to 473/473, laying the foundation for PR #50 live captions and PR #53 speculative inference.

---

### Battle report 4: batch audit of 30 on-device recordings — uncovered the macOS 27.3 Spotlight secret and saved ~2.5s on every app open (PR #47 · `aa3810e`)

- **Pain**: In daily on-device use, "open some app" often felt like a 2-second freeze after `hotkey spotlight` before typing continued. A single log line could not show the whole picture.
- **Batch forensics**: Codex audited **30 real recordings and telemetry bundles** in one pass and pulled a stark set of statistics:
  - Spotlight popup visibility checks (Guard 2) failed **12 / 15** times in total;
  - Worse, whenever `hotkey spotlight` was immediately followed by a later command (such as `text Notes`), the failure rate was **12 / 12 = 100%**. Every case burned the full timeout window and triggered an extra retransmission observation turn.
- **Digging into macOS 27.3 runtime physics**: Tracing the WindowServer window list showed that **macOS 27.3** had quietly moved the Spotlight search bar out of the old process `com.apple.Spotlight` (Chinese-locale owner `"聚焦"`) and into **`/System/Applications/Siri AI.app`** (bundle ID **`com.apple.campo`**, owner `"Siri"` / `"Siri AI"`, Layer 23)! The old verifier did not recognize `com.apple.campo`, so it timed out with a false negative every time.
- **Landing (PR #47 · `aa3810e`)**: `SessionCaptureCoordinator.swift:139–245` now accepts both classic `com.apple.Spotlight` and macOS 27.3 `com.apple.campo`, plus two anti-false-positive fences — (1) centered wide search-bar geometry (`layer >= 20`, `alpha > 0.01`, `width >= 480`, `height >= 40`, `|midX - screen.midX| <= 120pt`); (2) a `SpotlightWindowSnapshot` window-ID set difference before and after the hotkey (Fail-Closed, so an unrelated resident Siri window is not mistaken for Spotlight). **One fix saves about 2.5 seconds on every app open.**

---

### Battle report 5: four-party Composer UI roundtable — video frame extraction + Metal source break-in + a 1-second hallucination puncture

- **Scene**: The team wanted to upgrade the liquid-glass motion of the top floating Composer capsule, and convened a four-party roundtable (Copilot + Claude Code + Codex + Gemini CLI) on "what exactly differs between the Copilot Skydive Composer and the original ChatGPT Skydive Composer, and how to replicate it at high value-for-cost."
- **Two textbook set pieces**:
  1. **Codex cross-modal forensics + Metal shader break-in**: Codex frame-extracted the original tutorial video to analyze state transitions, and also read the original shader source **`BlossomSurface.metal:174`** in detail. The conclusion overturned the team's expectation — the original does **not** expensively sample underlying desktop pixels in real time (backdrop sampling). It only applies UV/phase offsets to internal procedural pigment. That finding instantly cut the replication from a "heavy cross-process desktop refraction pipeline" down to a lightweight native shader, and precisely called out the original's interaction-legibility advantage of "status hint + one-tap stop capsule."
  2. **Host Copilot punctures a Gemini hallucination in 1 second**: In the same round, Gemini CLI had read a stale worktree cache and confidently claimed the repo "already contains `GlassChimes.swift`," then designed a sound/visual coupling scheme on that basis. Host Copilot searched the `origin/main` file tree in 1 second and confirmed on the spot that `GlassChimes.swift` does not exist, intercepting the hallucination before the first line of code was written.
- **Core lesson**: The value of a multi-agent roundtable is never "four people vote and the minority yields." It is **heterogeneous concurrent exploration (video / source / divergence) + host hard fact-checking (ground-truth gating)**.

---

### Battle report 6: one-click empowerment across sessions — 1 minute to revive a sibling session, `CI technical-debt governance`

- **On site**: A sibling project session running in parallel on the same machine, **`CI technical-debt governance`** (branch `zhaochaoqun-ci-trustworthiness-baseline`), was about to start a multi-agent roundtable on a CI trustworthiness baseline, but mistakenly used the `computer-use` MCP to click iTerm2 windows. It hit the macOS permission wall (`client is not authorized to use this service`) and wedged completely.
- **One-click breakout**: We handed the already-proven **`bash + it2 CLI + local JSONL`** communication scheme and the packaged `roundtable_helper.py` across sessions. The multi-party roundtable was **running within 1 minute**, then quickly converged and split into four parallel CI-governance PRs (PR-A/B/C/D) advancing together.
- **Reuse proof**: This collaboration substrate is fully decoupled from any specific programming language or business repo. It works out of the box for a Swift macOS desktop client and for large Python/YAML CI infrastructure governance alike.

---

## 2. Substrate selection: why we insist on `bash + it2 CLI + local JSONL/SQLite`, and refuse `computer-use` and `cli resume`

Whether a multi-agent roundtable can become a high-frequency daily practice **depends 80% on whether the communication substrate is stable**. After stepping on every pit of pixel clicking and process file locks, we locked in a dual-channel architecture: **control plane `it2` Unix socket RPC + data plane read-only parse of local JSONL/SQLite**.

### Hard comparison of three transport schemes

| Transport | Stability and determinism | Steals focus? | Permission / file-lock risk | Output text integrity | Human real-time visibility | Engineering verdict |
|---|---|---|---|---|---|---|
| **`bash` + `it2` CLI + local JSONL/SQLite** | **Deterministic socket RPC** (direct to `~/Library/Application Support/iTerm2/private/socket`) | **Zero focus steal** (silent interaction with background tabs) | No `computer-use` authorization; **zero active-writer file-lock conflicts** | **100% untruncated** (reads each agent's native on-disk session store) | Humans can switch tabs any time to watch or interject | **The only recommendation (always use)** |
| `computer-use` MCP | Extremely fragile (pixel coordinates, window Z-order, IME/paste timing all depend on luck) | Strongly steals focus and fights the user for mouse and keyboard | Frequent `client is not authorized to use this service` | Screen OCR, or a TUI-cropped terminal viewport | Interrupts the user's current desktop work | **Forbidden for terminal agents** |
| `codex exec resume` / `claude --resume` | A second new process contends for the same session file | No | Easily triggers `already has an active writer` / `thread-store conflict`, or forks the session off the visible tab | Output is available only after the child process exits | Loses the live TUI real-time process | **Fallback only when there is no live tab** |

> **Restricted-sandbox note**: If a Copilot session runs in a command sandbox that cannot reach `~/Library/Application Support/iTerm2/private/socket`, the correct move is to request execution of `it2` outside the sandbox. **Do not fall back to `computer-use`.**

### Control-plane / data-plane split

```mermaid
flowchart LR
    Mod["Host / Moderator<br/>GitHub Copilot<br/>(roundtable_helper.py)"]

    subgraph Control["Control plane · write input & liveness check (zero focus steal)"]
        IT2["~/.local/bin/it2 CLI"] --> Sock["Unix Socket RPC<br/>~/Library/Application Support/iTerm2/private/socket"]
        Sock --> T1["Tab: Claude Code<br/>(bypassPermissions)"]
        Sock --> T2["Tab: Codex<br/>(-a never -s read-only)"]
        Sock --> T3["Tab: Gemini CLI<br/>(--approval-mode plan)"]
        Sock --> T4["Tab: Grok CLI<br/>(--permission-mode plan)"]
    end

    subgraph Data["Data plane · 100% untruncated read-only fetch (zero active-writer lock conflict)"]
        S1["~/.claude/projects/*/*.jsonl<br/>(message.role == 'assistant')"]
        S2["~/.codex/sessions/*/*/*/*.jsonl<br/>(response_item / agent_message)"]
        S3["~/.gemini/tmp/*/chats/session-*.jsonl<br/>(type == 'gemini')"]
        S4["~/.grok/agent-host/sessions/*/session.sqlite<br/>(URI mode=ro · cursorDiskKV agentKv:blob:*)"]
    end

    Mod -->|"send --message-file<br/>(dynamic paste delay + CR enter protection)"| IT2
    Mod -.->|"screen --lines 40<br/>(only to confirm Working state)"| IT2
    T1 -.->|"native on-disk write"| S1
    T2 -.->|"native on-disk write"| S2
    T3 -.->|"native on-disk write"| S3
    T4 -.->|"native on-disk write"| S4
    S1 -->|"read-jsonl --agent claude"| Mod
    S2 -->|"read-jsonl --agent codex"| Mod
    S3 -->|"read-jsonl --agent gemini"| Mod
    S4 -->|"read-jsonl --agent grok"| Mod
```

### Four engineering details hidden in `roundtable_helper.py`

1. **Codex v0.180+ multiline paste submit protection**: When the Codex TUI pastes a long multiline prompt, sending `\r` immediately tends to leave the whole text stuck in the input box, unsubmitted. `roundtable_helper.py send` applies two protections: strip the trailing newline, scale the post-paste wait by payload length as `min(1.8, 0.35 + len(text) / 3000.0)` seconds, then send `\r` (with `--extra-enter` as a second-enter insurance), then use `screen` to confirm the TUI has entered `Working (...)`.
2. **The terminal viewport is for liveness only, never for reading a long report**: The TUI status bar, auto-wrap, and the user scrolling back (`New activity · ↓ Back to bottom`) all truncate `it2 session read`. Therefore **always use `screen` only to judge "is it done," and `read-jsonl` to fetch the 100% complete untruncated text**. Grok uses a SQLite read-only URI `file:<path>?mode=ro`, which never blocks the process that is writing.
3. **Three-dot diff iron rule (`git diff origin/main...HEAD`)**: When dispatching a PR review to a read-only reviewer, **you must pass the local `worktree` absolute path** (Codex under `-s read-only` has no network and cannot call `gh pr diff`), and **you must specify the three-dot merge-base diff `git diff origin/main...HEAD`** (or a single commit `git show <SHA>`). **A two-dot `git diff origin/main` is forbidden** — otherwise sibling PR code that landed on `origin/main` after the branch was cut will be misread by the reviewer as "this PR deleted someone else's feature"!
4. **Cross-project tab isolation red line**: One developer machine often runs roundtables for several repos in parallel (for example `Copilot-Skydive` and `voice-agent-orchestrator`). Before sending any message, run `roundtable_helper.py list` and pair exactly by tab name, repo name, and `--hint <session-uuid-prefix>`. **Never blindly send to "the first claude tab in the list."**

---

## 3. The abundant-compute dual-track collaboration model (Abundant-Token Operating Model)

> **Core paradigm shift: do not flatten a heterogeneous multi-model team back into single-agent serial trial-and-error just to save a few tokens.**
>
> With compute abundant today, one concurrency ghost bug that leaks to production, or one architecture rework that goes off course, consumes orders of magnitude more engineer attention and debug time than running 3 agents in parallel. The goal is not "get the first draft that compiles as fast as possible." It is to spend **parallel compute to buy the simplest, most elegant upper-bound solution with zero boundary defects**.

### Dual-track decision routing

```mermaid
flowchart TD
    Task["New engineering task arrives"] --> Q{"Is there a unique deterministic answer?<br/>(pure docs / config tweak / a precisely locked spec)"}
    Q -->|"No (non-trivial feature / perf / concurrent state machine / UX / no prior design doc)"| TrackA
    Q -->|"Yes (deterministic fast lane)"| TrackB

    subgraph TrackA["Default main track · multi-agent isolated bake-off (Parallel Bake-Off · Playbook D)"]
        A1["2–4 heterogeneous models each open an independent git worktree<br/>(same origin/main · same problem statement · internal design not locked)"]
        A2["Everyone gets a clean compile / zero-warning tests / benchmark"]
        A3["Objective scorecard + cross-agent blind read of every diff<br/>(simplicity · minimized state surface · boundary safety · measured metrics)"]
        A4["Golden rule: pick 1 most elegant chassis as the sole winning branch<br/>selectively absorb runner-up boundary defenses and tests · never line-merge PRs!"]
        A5["30-second Round-2 delta final check -> squash merge -> delete losing worktrees"]
        A1 --> A2 --> A3 --> A4 --> A5
    end

    subgraph TrackB["Deterministic fast lane · single author + multi-reviewer (Playbook B)"]
        B1["1 isolated worktree coding agent produces the first version"]
        B2["2–3 heterogeneous read-only reviewers run a parallel first review<br/>(git diff origin/main...HEAD + 3–4 adversarial foci)"]
        B3["Design re-evaluation and subtraction -> one convergent fix bundle<br/>(reuse hot context and incremental compile cache)"]
        B4["20–40 second Round-2 delta re-review (git show FIX_SHA) -> squash merge"]
        B1 --> B2 --> B3 --> B4
    end
```

### Why "default main track = Parallel Bake-Off" has a higher ceiling than "one author, then patch"

| Dimension | Traditional single agent writes in a silo + multi-round patches | Default main track: multi-agent isolated bake-off (Parallel Bake-Off · Playbook D) | Deterministic fast lane: single author + multi-reviewer (Playbook B) |
|---|---|---|---|
| **Applicable tasks** | Only tiny personal experiments | **Non-trivial features, performance/TTFT engineering, concurrency/state machines, UX interaction, open problems with no fixed design doc** | Pure doc PRs, config/manifest, one-line fixes, landing a precisely locked spec |
| **Breadth of abstraction search** | Locked into the first model's initial abstraction basin | 2–4 model families explore sharply different underlying abstractions in parallel and naturally find the **simplest chassis** | One writer lands fast; multiple reviewers cover boundaries |
| **Wall-clock time** | Multi-round serial rework, and patches stack slower and slower | Concurrent execution = **1 round of wall-clock** for 2–4 complete runnable solutions | Shortest wall-clock (avoids pointless aggregation wait from multiple writers on a deterministic task) |
| **Code evolution shape** | Easily becomes patches on patches (flags + `Task.yield()`) | Pick the single most elegant chassis + **absorb the sharpest boundary defenses and tests from the other branches** | 4-step design re-evaluation that subtracts + a 30-second incremental final check |
| **Merge discipline** | N/A | **Line-by-line git merge of two overlapping PRs is forbidden.** The sole winner merges; losing worktrees are `git worktree remove --force` on the spot | Squash merge + immediately archive the working sub-session |

---

## 4. Four battle playbooks and the anti-pattern list (Playbooks & Guardrails)

### Four standardized playbook lookup matrix

| Playbook | Trigger | Core standard actions | Key foolproof mechanism |
|---|---|---|---|
| **Playbook A · architecture / design roundtable** | Hard design tradeoffs, TTFT/latency investigations, cross-repo protocol changes, root-cause disputes | (1) **Evidence First**: collect real line numbers / telemetry / benchmarks into a shared fact pack → (2) Round 1 concurrent independent proposals that actively try to **falsify the host's hypothesis** → (3) emit a `Copilot \| Claude \| Codex \| Verdict` vote matrix → (4) if not converged, at most 1 extra round of 2-sentence cross-examination to lock the decision | No empty talk; no fabricated consensus; if still undecided after 2 rounds, hand the real tradeoff to a human |
| **Playbook B · adversarial PR review + delta re-review** | Last line of defense before every non-trivial code PR merges | (1) pass the local `worktree` absolute path + `git diff origin/main...HEAD` + 3–4 adversarial foci (concurrent re-entrancy / rollback atomicity / dirty input / zero regression) → (2) dedupe, merge, and run a **4-step design re-evaluation** → (3) dispatch one convergent fix list to the hot sub-session → (4) Round-2 reviews only **`git show <FIX_SHA>` (20–40 seconds)** → squash merge | Never use a two-dot diff; Round-2 never re-reviews the full text; a newly found low-level hazard may add a 30-second Round-3 final check (see battle report 1) |
| **Playbook C · 30-minute watermark incremental auto-audit** | Humans run irregular on-device tests; the background must auto-find regressions and file issues | (1) maintain `recording-audit-watermark.json` → (2) hang `save_session_automation` to scan every 30 minutes for new recordings with mtime > 15s → (3) **zero-noise short circuit**: 0 new bundles exits in 1 line and disturbs no tab → (4) if there are new bundles, concurrent read-only `explore` + Claude/Codex (including key video frame extraction) → dedupe against open issues/PRs, drop manual operations, file a structured issue, and advance the watermark | Zero-noise short circuit prevents spam; dedupe against open issues/PRs first to prevent duplicate tickets |
| **Playbook D · multi-agent isolated bake-off (Parallel Bake-Off)** | Non-trivial development with no prior design doc and high openness (**default main track**) | (1) for each model family, create an independent `/tmp/bakeoff-<slug>-<peer>` worktree from `origin/main` → (2) feed an identical problem definition and zero-warning verification commands (do not prescribe the internal implementation) → (3) collect hard metrics + mutual scoring → (4) **single winning chassis + selectively harvest tests/defenses** + Round-2 delta final check → squash merge and delete losing worktrees | Never share a working copy; never touch the primary checkout; **never line-merge two overlapping PRs** |

### Five non-negotiable disciplines and anti-pattern red lines (Anti-Patterns & Guardrails)

| # | Iron rule to hold (Do) | Fatal anti-pattern (Don't) | Real counterexample / lesson |
|---|---|---|---|
| **1** | **Evidence First (hard evidence before the roundtable opens)**: Collect code line numbers, server-side comparisons, telemetry stats, or benchmark numbers as the shared foundation, then invite debate. | Toss a vague question and let 4 agents improvise from impression, then pick the sentence that "sounds nicest" and call it decided. | In battle report 2, without the `resetServerChain()` quantitative account of `1,054 → 15,014`, the team would have changed `24→8` to `14→6` on intuition. |
| **2** | **Honest attribution; never fabricate consensus**: Explicitly list each participant's real status and disagreements. When one reviewer brings hard data against the majority, highlight the disagreement and let evidence decide. | Grok timed out and the write-up still says "five parties unanimously agreed"; or a sharp P0 objection is softened into a "minor suggestion" for a harmonious picture. | If Grok times out, it must be recorded as **"4/5 attended (Grok timed out, no reply)"**. In PR #53 Round 2, Claude had already passed but Codex independently stopped the merge, blocking the `Task.yield()` hazard. |
| **3** | **After every review round, do "design re-evaluation and subtraction" first**: On receiving review comments, ask: (1) Is it elegant enough? (2) Why did this attract so many comments (did old patches stack complexity)? (3) Can half the code be deleted for a stronger invariant? (4) Low-impact nitpicks get an evidence reply and Won't fix. | Robotically accept every review comment and stack `if`s, flags, and `Task.yield()` on a fragile foundation. | PR #53 `4ce9ceb` deleted `ignoringSupersededResponseEvents` + `Task.yield()` and switched to monotonic `responseGeneration: UInt64`. The code got shorter, and determinism jumped an order of magnitude. |
| **4** | **Strictly read-only reviewers; never pollute the primary worktree**: Reviewers in the primary local clone always run in read-only permission mode. All code writes, builds, and tests stay strictly isolated in an independent `git worktree`. | Let multiple terminal agents edit files, switch branches, and run `git checkout` inside the primary repo checkout at the same time, stirring the worktree into soup. | Codex uses `-a never -s read-only`, Gemini uses `--approval-mode plan`, Grok uses `--permission-mode plan`. Write access is opened only in independent `/tmp/bakeoff-*` worktrees during a bake-off. |
| **5** | **Host 1-second hard fact check + two-round debate cap**: Any filename, symbol, or API behavior a peer mentions must be checked against `origin/main` immediately. Debate on the same issue does not exceed 2 rounds (unless brand-new empirical evidence appears). | Trust a model's confident file citations and accept them wholesale, or let two agents reply to each other forever on the same aesthetic tradeoff. | In battle report 5, Gemini read a stale worktree and claimed `GlassChimes.swift` existed. The host checked `origin/main` in 1 second and punctured it on the spot. Zero hallucination entered the design. |

---

## Appendix: 3-minute reproduction cheat sheet (Quick-Start Cheat Sheet)

### 1. Start four read-only review peers in new iTerm2 tabs (`Cmd+T`)

```bash
# OpenAI Codex (strict read-only sandbox, zero approval popups)
codex -a never -s read-only -C "<ABSOLUTE_REPO_OR_WORKTREE_PATH>"

# Claude Code (interactive read-only collaboration, paired with bypassPermissions in ~/.claude/settings.json)
cd "<ABSOLUTE_REPO_OR_WORKTREE_PATH>" && claude

# Gemini CLI (read-only plan mode, auto-trust the workspace)
cd "<ABSOLUTE_REPO_OR_WORKTREE_PATH>" && gemini --approval-mode plan --skip-trust

# Grok CLI (grok-build read-only plan permission mode)
grok --cwd "<ABSOLUTE_REPO_OR_WORKTREE_PATH>" --permission-mode plan
```

### 2. The daily four moves of `roundtable_helper.py`

```bash
HELPER=~/.copilot/skills/multi-agent-roundtable/scripts/roundtable_helper.py

# 1. Discover all active iTerm2 tabs (confirm project ownership; strictly prevent cross-project crosstalk)
python3 "$HELPER" list

# 2. Deliver a long prompt with zero escape error (auto-handles Codex multiline paste delay and \r submit)
python3 "$HELPER" send --session "<ITERM2_SESSION_ID>" --message-file /tmp/roundtable_prompt.txt

# 3. Fast liveness check (confirm Working progress, or that it has finished)
python3 "$HELPER" screen --session "<ITERM2_SESSION_ID>" --lines 40

# 4. Fetch the final complete reply from local persistent storage, 100% untruncated
python3 "$HELPER" read-jsonl --agent claude [--hint "<session-uuid-prefix>"]
python3 "$HELPER" read-jsonl --agent codex  [--hint "<session-uuid-prefix>"]
python3 "$HELPER" read-jsonl --agent gemini [--hint "<session-uuid-prefix>"]
python3 "$HELPER" read-jsonl --agent grok   [--hint "<session-uuid-prefix>"]
```

### 3. One-shot setup of a Parallel Bake-Off isolated competitive-implementation matrix (Playbook D)

```bash
git -C "<PRIMARY_REPO>" fetch origin main
git -C "<PRIMARY_REPO>" worktree add -b "bakeoff/<slug>-claude" "/tmp/bakeoff-<slug>-claude" origin/main
git -C "<PRIMARY_REPO>" worktree add -b "bakeoff/<slug>-codex"  "/tmp/bakeoff-<slug>-codex"  origin/main
git -C "<PRIMARY_REPO>" worktree add -b "bakeoff/<slug>-gemini" "/tmp/bakeoff-<slug>-gemini" origin/main
git -C "<PRIMARY_REPO>" worktree add -b "bakeoff/<slug>-grok"   "/tmp/bakeoff-<slug>-grok"   origin/main

# After reviewing the sole winner and squash-merging, cleanly destroy losing worktrees and temp branches:
git -C "<PRIMARY_REPO>" worktree remove --force "/tmp/bakeoff-<slug>-<loser>"
git -C "<PRIMARY_REPO>" branch -D "bakeoff/<slug>-<loser>"
```
