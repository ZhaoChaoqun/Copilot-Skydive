> 🌐 Language: [English](./dsl-design-and-33-to-31-evolution.md) | [简体中文](./dsl-design-and-33-to-31-evolution.zh-CN.md)

# Desktop DSL Design Philosophy, Native Swift Replication, and the 33 → 31 Primitive Evolution

> **Scope & Ground Truth**: This document explains why Copilot Skydive uses a minimal, line-oriented plain-text and dual-JSON Desktop DSL instead of generic GUI-agent tool-calling, catalogs all 33 original Skydive native primitives and their exact status in Copilot Skydive, details the native Swift replication architecture, and presents a first-principles postmortem of why we deliberately pruned 2 primitives (`33 → 32 → 31`). All file paths, symbols, command grammars, error cases, and line references are verified directly against `main` (`c097ef9`).

---

## 1. Executive Summary & Design Philosophy

Most GUI agents expose desktop control through generic LLM function-calling schemas: dozens of sprawling JSON tools (`open_app`, `click_element`, `double_click_at`, `drag_and_drop`, `type_and_submit`, `scroll_page`, `focus_window`, `highlight_box`), each carrying nested parameter descriptions, mandatory tool-call envelopes, and mismatched coordinate spaces.

In a live, voice-and-vision desktop copilot running on macOS, generic JSON tool-calling hits four structural walls:

- **Schema token bloat**: Verbose JSON tool schemas inflate the static prompt prefix and force the model to burn output tokens on JSON keys, braces, quotes, and tool call IDs instead of desktop intent.
- **1-tool-per-turn round-trip tax**: Treating every pointer move, click, keystroke, or pause as an isolated tool call turns a 5-step sequence (`hotkey spotlight` → `sleep 250` → `text Notes` → `press enter`) into multiple multimodal LLM round-trips—each paying 500–2000 ms of Time-To-First-Token (TTFT) and a fresh screenshot upload.
- **Coordinate-system fragmentation**: Mouse clicks in logical desktop points, Accessibility trees in top-left global points, overlays in normalized `0..1` ratios, and screenshots in downscaled pixels invite subtle double-scaling and multi-monitor offset bugs.
- **Compound-verb ambiguity**: Offering overlapping macros (`drag` vs `hold` + `move` + `release`, `type_submit` vs `text` + `press enter`, `open_app` vs Spotlight) splits model probability mass and multiplies edge cases in the client state machine.

Copilot Skydive solves all four with a **31-command, line-oriented plain-text DSL** (`reply` format) paired with an isomorphic structured JSON encoding (`appAction` / `skydive_v1`), built around four design pillars:

| Design Pillar | Generic GUI-Agent Tool-Calling | Copilot Skydive Desktop DSL (`skydive_31`) |
|---|---|---|
| **Coordinate Space** | Fragmented across pixels, points, normalized ratios, and AX frames | **100% unified picture-pixel space** (`0..pictureWidth` × `0..pictureHeight`) across every input (`move`, `click`, `confirm`) and every visual overlay (`box`..`label`, `canvas`, `ink`) |
| **Verb Design** | Compound convenience macros (`open_app`, `drag_and_drop`, `type_submit`) | **Orthogonal primitives** (`move` + `click`, `hold` + `move` + `release`, `hotkey spotlight` + `text` + `press enter`); 27 legacy/compound verbs explicitly rejected |
| **Execution & Latency** | Rigid 1-tool-per-turn JSON envelopes; waits for full response completion | **Zero-overhead open-loop batching + streaming line execution** (`ReplyStreamParser` dispatches line-by-line as SSE tokens arrive; streams prose & `ink text1` before `\n`) |
| **Control & Feedback** | Hardcoded app heuristics, heavy AX scraping, or intrusive TTS audio | **Visual-first, 100% app-agnostic control** (zero hardcoded app names, optional `inspect` AX diff escape hatch, native Liquid Glass overlays & pills, **zero TTS**) |

### The Four Pillars in Code

1. **100% Unified Picture-Pixel Coordinate Space**:
   Every spatial argument—whether cursor positioning (`move 640,360`), confirmation anchoring (`confirm 3000 720,450`), vector callouts (`box 400,200,560,248`), Liquid Glass cards (`platter`), floating whiteboards (`canvas`), or freehand `ink` strokes—uses the exact pixel grid of the screenshot the model is looking at (`0..pictureWidth` × `0..pictureHeight`). `DisplayCoordinateSpace` and `CoordinateResolver.resolveStrict(_:in:currentCursor:)` (`swift/Sources/CopilotSkydive/Capture/CoordinateResolver.swift`) perform the single authoritative mapping into CoreGraphics display points, while `SkydiveSystemPrompt.buildSessionPrompt(_:)` (`SkydiveSystemPrompt.swift:154–166`) dynamically converts default stroke widths, platter padding, composer clearance, `ink text1` size, and all 11 Apple Dynamic Type label styles into picture pixels via `display_points_per_pixel`.
2. **Orthogonal Composition Over Compound Verbs**:
   Instead of maintaining brittle compound macros, Skydive composes complex interactions from small orthogonal atoms:
   - Click anywhere: `move X,Y` → `click` (plain `click` intentionally takes **no coordinates**, forcing explicit cursor placement and decoupling aiming from actuation).
   - Straight, curved, modifier-held, or paused drag: `move X1,Y1` → `hold left` → `move X2,Y2 600` → `release`.
   - Launch or switch any app on macOS: `hotkey spotlight` → `sleep 250` → `text AppName` → `press enter`.
   Legacy compound verbs (`open_app`, `open_url`, `focus_window`, `list_windows`, `zoom`, `drag`, `type_text`, `type_submit`, `say`, `done`, `highlight`, `pin_card`, etc.) are explicitly listed in `DesktopCommandSyntax.retiredLegacyVerbs` (`DesktopCommandSyntax.swift:27–33`) so they fail fast with typed errors rather than silently passing as prose.
3. **Zero-Overhead Open-Loop Batching + Streaming Line Execution**:
   - **Dual wire contract**: `SkydiveSystemPrompt.CommandFormat.reply` streams compact plain-text lines (e.g., `press left\npress down\npress left` — ~3 tokens per action), while `.appAction` (`skydive_v1`) accepts equivalent structured JSON objects (`{"command":"press","key":"left"}`). Even inside a `reply` stream, `ReplyStreamParser` accepts single-line JSON `appAction` objects seamlessly.
   - **Continuation vs `stop` semantics**: Rather than imposing magic step-count quotas, the Tier-1 prompt encodes a two-part principle (`SkydiveSystemPrompt.swift:196–201`): batch consecutive predictable actions open-loop (with client-side ~25 ms auto-pacing and visual watchdog safety), omit `stop` at any unseen-UI / modal / app / irreversible boundary so the client captures a fresh screenshot and continues, and emit `stop` exclusively when the task is complete, a single-step request is done, or user input is needed.
4. **Visual-First, App-Agnostic Control (Zero TTS)**:
   Copilot Skydive is a silent visual Liquid Glass copilot. Natural-language progress lines stream into the auto-fading bottom narration capsule, short visual answers stream into fit-content `ink text1` pills with automatic backdrop luminance contrast (`BackdropContrastResolver`), multi-item structured replies use `platter` + `label`, and `inspect` provides an on-demand Accessibility tree diff (`UIElementTreeTransaction` / `AccessibilityTreePresentation`) only when pixel vision alone is ambiguous. `ArchitectureContractTests` statically enforces zero hardcoded app or game names and zero TTS phrasing in `SkydiveSystemPrompt`.

---

## 2. Complete Taxonomy of the Original 33 Native Primitives (`33 → 31`)

Original ChatGPT Skydive defined **33 native desktop command primitives**. Copilot Skydive replicated the full protocol in pure native Swift and then deliberately pruned **2 redundant / clock-mismatched verbs** (`drag` in PR #2 and `wait` in PR #47), arriving at the exact **31 canonical `SkydiveAppEvent.Command.Kind` cases** (`swift/Sources/CopilotSkydive/Skydive/SkydiveAppEvent.swift:10–52`, telemetry protocol tag `skydive_31`):

| Functional Group | Original Count | Active on `main` (`c097ef9`) | Retired Primitives |
|---|---:|---:|---|
| **Group A — Pointer & Motion** | 5 | **4** | `drag` *(PR #2, `508f0dc`)* |
| **Group B — Keyboard, Text & Symbolic Hotkeys** | 5 | **5** | — |
| **Group C — Timing, Confirmation, Inspection & Session Control** | 7 | **6** | `wait` *(PR #47, `aa3810e`)* |
| **Group D — Vector Shapes, Platters, Labels & Floating Canvases** | 13 | **13** *(10 drawings + 3 canvas/ink)* | — |
| **Group E — Task Lifecycle** | 3 | **3** | — |
| **Total** | **33** | **31** | **2** (`drag`, `wait`) |

> **Companion Workspace Notes (`apply_patch`)**: Alongside the 31 executable desktop commands, `ReplyStreamParser` parses multi-line `*** Begin Patch` … `*** End Patch` blocks (`DesktopCommandSyntax.swift:2143–2158`) routed to `ApplyPatchProcessor` / `VFSMemoryStore` for persistent workspace notes (`notes.md`, `memory.md`, `preferences.md`, `taskN/notes.md`). These are document patch envelopes rather than `Command.Kind` primitives.

### Group A — Pointer & Motion (5 → 4)

| Primitive (`Kind`) | Exact `reply` Syntax (and Compact Forms) | Target Desktop Scenario & Semantics | Status (`c097ef9`) |
|---|---|---|---|
| `move` (`.move`) | `move X,Y [SPEED]`<br>`move +DX,-DY [SPEED]`<br>Compact: `moveX,Y [SPEED]` | Absolute picture-pixel or signed relative cursor positioning; `SPEED` accepts preset (`fast`, `balanced`, `deliberate`) or explicit `>= 1` desktop pt/s. Automatically interpolates `.left`/`.right`/`.otherMouseDragged` when a mouse button is held. | **Active** |
| `click` (`.click`) | `click [left\|right\|middle] [1\|2\|3]` | Clicks at the **current cursor location** (explicitly rejects coordinates so aiming stays decoupled in `move`). Inherits active held modifiers; `ClickStateTracker` tracks native multi-click chains; plain left click (`x1`) dismisses desktop annotations/pills underneath. | **Active** |
| `scroll` (`.scroll`) | `scroll DY` / `scroll DY,DX`<br>Compact: `scrollDY` / `scrollDY,DX` | Strict integer pixel-unit vertical (`DY` first) and optional horizontal (`DX`) scrolling via `CGEvent(scrollWheelEvent2Source:units:.pixel)`. | **Active** |
| `angle` (`.angle`) | `angle DEGREES` (`-360..360`) | Rotates the local virtual model cursor presentation (`LocalPointerPresentation`, requires local Mac + local model cursor enabled). | **Active** |
| ~~`drag`~~ | ~~`drag X1,Y1 X2,Y2 [button] [speed]`~~ | Legacy compound drag macro. Replaced by orthogonal `move X1,Y1` → `hold left\|right\|middle` → `move X2,Y2 [SPEED]` → `release`. | **Retired #1** *(PR #2; rejected in `retiredLegacyVerbs` with actionable guidance)* |

### Group B — Keyboard, Text & Symbolic Hotkeys (5)

| Primitive (`Kind`) | Exact `reply` Syntax | Target Desktop Scenario & Semantics | Status (`c097ef9`) |
|---|---|---|---|
| `press` (`.press`) | `press KEY`<br>`press MOD+KEY` | Single keystroke, modified chord (`cmd+shift+left_bracket`), named punctuation (`equal`, `minus`, `left_bracket`, `right_bracket`, `apostrophe`, `semicolon`, `backslash`, `comma`, `slash`, `period`, `grave`), arrows, `f1..f20`, or standalone left/right modifier tap. Enforces strict `release`-first guard (`keyAlreadyHeld`). Rapid unmodified single keys auto-pace at `~25 ms/key`. | **Active** |
| `hold` (`.hold`) | `hold KEY`<br>`hold left\|right\|middle` | Presses and holds a key, modifier (`cmd`, `shift`, `option`, `ctrl`, `fn`, left/right variants), or mouse button until `release`. Rejects double-hold (`keyAlreadyHeld` / `mouseButtonAlreadyHeld`). | **Active** |
| `release` (`.release`) | `release` *(no args)* | Atomically releases every held input in strict reverse-dependency order (**regular keys → mouse buttons → modifier keys**). Mandatory before `text`, `hotkey`, `confirm`, or re-tapping any held key. | **Active** |
| `text` (`.text`) | `text LITERAL` | Layout-independent Unicode text entry up to `4096` UTF-16 code units (`DesktopText.maxLiteralTextUTF16Units`); `\n` maps to Return (`keyCode 36`) and `\t` to Tab (`keyCode 48`). Wrapped in `PeriodSubstitutionGuard` to block macOS double-space period insertion. | **Active** |
| `hotkey` (`.hotkey`) | `hotkey NAME` | Triggers any of the **34 macOS Symbolic HotKeys** (`SymbolicHotKey`), reading live user bindings via `CopySymbolicHotKeys` and `com.apple.symbolichotkeys` with standard Apple fallbacks—plus a direct `CoreDockSendNotification("com.apple.showdesktop.awake")` fast path (and AppKit Finder-activate/hide fallback) for `show_desktop`. | **Active** |

#### All 34 Supported macOS Symbolic HotKeys (`SymbolicHotKeys.swift:9–43`)

| Category | Exact `hotkey <NAME>` Identifiers (Verified `SymbolicHotKey.allCases.count == 34`) |
|---|---|
| **Desktop & Spaces (5)** | `show_desktop` *(CoreDock SPI fast path)*, `mission_control`, `application_windows`, `space_left`, `space_right` |
| **Screenshots (4)** | `screenshot`, `screenshot_to_clipboard`, `screenshot_region`, `screenshot_region_to_clipboard` |
| **Window & Focus Navigation (8)** | `focus_menu_bar`, `focus_dock`, `focus_toolbar`, `focus_floating_window`, `focus_next_window`, `focus_application_window`, `focus_next_control`, `focus_status_items` |
| **System Utilities & Input Sources (8)** | `spotlight`, `spotlight_window`, `look_up_word`, `character_viewer`, `toggle_dock_autohide`, `previous_input_source`, `next_input_source`, `help` |
| **Accessibility & Zoom (9)** | `toggle_full_keyboard_access`, `toggle_zoom`, `zoom_in`, `zoom_out`, `toggle_zoom_smoothing`, `invert_screen`, `increase_contrast`, `decrease_contrast`, `toggle_voice_over` |

### Group C — Timing, Confirmation, Inspection & Session Control (7 → 6)

| Primitive (`Kind`) | Exact `reply` Syntax (and Aliases) | Target Desktop Scenario & Semantics | Status (`c097ef9`) |
|---|---|---|---|
| `sleep` (`.sleep`) | `sleep [MS] [hard]`<br>Compact: `sleepMS [hard]`<br>JSON: `{"command":"sleep","ms":1000,"hard":true}` | Non-negative finite pause (clamped `<= 60,000 ms`). `< 500 ms` sleeps literally; `>= 500 ms` defaults to **soft early-exit** (`EarlyExitWaitDetector`) unless `hard` / `"hard": true` requests strict literal duration. Both modes remain `< 5 ms` epoch-interruptible. | **Active** *(upgraded in PR #47)* |
| ~~`wait`~~ | ~~`wait TIMESTAMP`~~ | Original monotonic host-clock timestamp barrier (seconds) for continuous 30–50 fps video stream sync. | **Retired #2** *(PR #47; removed from `Command.Kind`, falls through safely to `.prose` in `reply` mode)* |
| `confirm` (`.confirm`) | `confirm MS X,Y` | Local-Mac-only timed human review prompt anchored at absolute picture coordinates (`MS > 0`, requires `release` first; managed by `SkydiveAppSession.startConfirmReview`). | **Active** |
| `confirm.cancel` (`.confirmCancel`) | `confirm.cancel`<br>Alias: `confirm cancel` | Dismisses an active pending `confirm` review prompt. | **Active** |
| `inspect` (`.inspect`) | `inspect` *(no args)* | On-demand macOS Accessibility tree snapshot & diff (`UIElementTreeTransaction` + `AccessibilityTreePresentation`) injected into subsequent turn context when visual pixels need semantic disambiguation. | **Active** |
| `stop` (`.stop`) | `stop` *(no args)* | Explicit run terminator: releases any held inputs, ends open-loop continuation, and yields control back to the user. | **Active** |
| `hangup` (`.hangup`) | `hangup` *(no args)* | Releases held inputs and terminates the active Skydive session cleanly. | **Active** |

### Group D — Vector Shapes, Platters, Labels & Floating Canvases (13)

#### D1. Vector & Liquid Glass Annotations (10)

All drawing IDs obey `[a-z0-9_-]` (`<= 64` chars), unique across desktop and canvases (independent per display). Colors accept 26 named colors (`DesktopCommandSyntax.knownColorNames`), `#RRGGBB`, or `#RRGGBBAA`.

| Primitive (`Kind`) | Exact `reply` Syntax (and Aliases) | Target Desktop Scenario & Semantics | Status (`c097ef9`) |
|---|---|---|---|
| `box` (`.box`) | `box X1,Y1,X2,Y2 [COLOR] [fill C] [stroke C] [width N] [id NAME] [canvas CID]` | Non-empty (`X2 > X1, Y2 > Y1`) rectangular UI callout outline on desktop or named canvas. | **Active** |
| `rect` (`.rect`) | `rect X1,Y1,X2,Y2 [COLOR] [fill C] [stroke C] [width N] [id NAME] [canvas CID]` | Structured rectangle primitive sharing the box/rect/fill geometry & option contract. | **Active** |
| `fill` (`.fill`) | `fill X1,Y1,X2,Y2 [COLOR] [fill C] [stroke C] [width N] [id NAME] [canvas CID]` | Filled translucent/opaque highlight region (bare `COLOR` defaults to `fillColor`). | **Active** |
| `line` (`.line`) | `line X1,Y1,X2,Y2 [COLOR] [stroke C] [width N] [id NAME] [canvas CID]` | Directed connector or divider between two distinct endpoints inside picture bounds. | **Active** |
| `circle` (`.circle`) | `circle CX,CY,R [COLOR] [fill C] [stroke C] [width N] [id NAME] [canvas CID]` | Circular emphasis marker (`R > 0`, bounded within picture). | **Active** |
| `arc` (`.arc`) | `arc CX,CY,R,START,END [COLOR] [stroke C] [width N] [id NAME] [canvas CID]` | Partial circular arc (degrees) for diagrams, radial cues, and directional pointers. | **Active** |
| `polyline` (`.polyline`) | `polyline X1,Y1 X2,Y2 ... [COLOR] [stroke C] [width N] [id NAME] [canvas CID]` | Multi-vertex vector path (`>= 2` distinct absolute points) for smooth curves, arrows, and sketches. | **Active** |
| `platter` (`.platter`) | `platter X1,Y1,X2,Y2 [tint COLOR] [radius N] [id NAME] [canvas CID]` | Interactive draggable Liquid Glass rounded backing card (`GlassPlatterPanelView`) for multi-item summaries and checklists. | **Active** |
| `label` (`.label`) | `label X,Y [COLOR] [style STYLE\|size N] [font "NAME"] [emphasized] [id NAME] [canvas CID] : TEXT` | Floating typography label supporting all 11 Apple Dynamic Type `LabelFontStyle`s (`largetitle`, `title1`, `title2`, `title3`, `headline`, `body`, `callout`, `subheadline`, `footnote`, `caption1`, `caption2`), installed font validation, inline SF Symbols (`[[sf:symbol.name]]`), and in-place updates by reusing `id`. | **Active** |
| `annotations.clear` (`.annotationsClear`) | `annotations.clear`<br>Alias: `clear` *(no args)* | Clears all active desktop drawings, labels, platters, and ink on the current display (and interrupts active prose narration). | **Active** |

#### D2. Floating Canvases & 11-Tool Stateful Ink Engine (3)

| Primitive (`Kind`) | Exact `reply` Syntax (and Aliases) | Target Desktop Scenario & Semantics | Status (`c097ef9`) |
|---|---|---|---|
| `canvas` (`.canvas`) | `canvas [open\|close\|focus\|clear\|move\|resize\|rename] [id NAME] [title "T"] [X1,Y1,X2,Y2]` | Manages standalone draggable Liquid Glass whiteboard windows (`DesktopCanvasWindows`, 7 `CanvasOperation`s) for isolated diagrams, math scratchpads, and sketches. | **Active** |
| `canvas.list` (`.canvasList`) | `canvas.list`<br>Alias: `canvas list` *(no args)* | Enumerates open floating canvases with z-order focus tags, titles, and picture bounds. | **Active** |
| `ink` (`.ink`) | `ink <TOOL> ...` or direct `<TOOL> ...`<br>**11 tools** (`SkydiveAppEvent.Ink.Tool`): `pen`, `pen2`..`pen7` *(widths 4.0, 2.5, 6.0, 9.0, 12.0, 16.0, 22.0 pt)*, `eraser`, `bg`, `selection`, `text1`<br>**12 gestures** (`SkydiveAppEvent.Ink.Gesture`): `stroke`, `hold`, `lift`, `move`, `down`, `up`, `on`, `off`, `copy`, `cut`, `paste`, `text` | Freehand drawing (`@1..@10000` speed), erasing, highlighter/pill background (`bg on [COLOR]\|off\|move\|down\|up`), stroke selection & per-display clipboard (`selection down\|move\|up\|copy\|cut\|paste`), and fit-content streaming answer pills (`ink text1 [COLOR] [SIZE] X,Y:TEXT`). | **Active** |

### Group E — Task Lifecycle (3)

| Primitive (`Kind`) | Exact `reply` Syntax | Target Desktop Scenario & Semantics | Status (`c097ef9`) |
|---|---|---|---|
| `task.activate` (`.taskActivate`) | `task.activate ID` | Promotes queued task `ID` (`[a-zA-Z0-9_-]`) to `.active` in `SkydiveAppSession`, demoting any previously active task back to `.queued`. | **Active** |
| `task.dismiss` (`.taskDismiss`) | `task.dismiss ID` | Marks task `ID` as `.dismissed` without running it. | **Active** |
| `task.finish` (`.taskFinish`) | `task.finish [ID]` | Marks `ID` (or the currently active task if omitted) as `.finished` and automatically activates the next `.queued` task if present. | **Active** |

---

## 3. How Copilot Skydive Replicated the DSL in Native Swift

Copilot Skydive implements the entire 31-command protocol in **pure native Swift (macOS 15+, zero external Swift package dependencies)**. Every stage preserves clean separation between **wire parsing**, **turn-epoch execution**, **off-main HID synthesis**, and **unidirectional canonical UI projection**:

```mermaid
flowchart TB
    SSE["Azure /openai/v1/responses<br/>HTTP/2 SSE Token Stream"] --> Parser["DesktopCommandSyntax.ReplyStreamParser<br/>(DesktopCommandSyntax.swift)"]

    Parser -- "Pre-newline partial buffer<br/>classifyPartialLine() / parsePartialInkText1()" --> Preview["DesktopSession.updatePartialLineStreamingPreview()<br/>FIFO Barrier: canStreamInkText1PreviewNow()"]
    Parser -- "Completed lines:<br/>parseReplyLine() / parseAppActionObject()<br/>splitInlineProseAndCommand() / unwrapDecorated()" --> Queue["DesktopSession.drainPendingCommands()<br/>TurnEpochCoordinator + Inter-Command Settle<br/>+ RapidPressBurstWatchdog (2-Tier)"]
    Parser -- "*** Begin Patch ... *** End Patch" --> VFS["ApplyPatchProcessor -> VFSMemoryStore<br/>(notes.md / memory.md / preferences.md)"]

    Preview -- "Prose narration" --> Capsule["NarrationCapsulePanelController<br/>(Auto-fading bottom pill, click-through)"]
    Preview -- "Validated ink text1 colon :" --> InkStream["InkLayer.beginOrUpdateStreamingText1()<br/>(265ms pill entrance overlaps SSE)"]

    Queue --> Exec["CommandExecutor (DesktopInput.swift)<br/>InputGuard (release-first) + SecureInputFocus<br/>+ PhysicalInputMonitor + PointerController"]

    Exec -- "move/click/scroll/press/hold/release/text/hotkey" --> HID["VirtualInput.performOffMain()<br/>Serial .userInteractive queue<br/>CGEvent + PeriodSubstitutionGuard<br/>+ CoreDockSendNotification"]
    Exec -- "sleep [MS] [hard]" --> Adaptive["AdaptiveWaitController.performAdaptiveSleep()<br/>Soft >=500ms: EarlyExitWaitDetector (PID + 32x20 SCStream)<br/>Hard / &lt;500ms: sleepCheckingEpoch (&lt;5ms wake)"]
    Exec -- "box..label, clear, canvas, ink" --> Canonical["Canonical Overlay Authorities<br/>DesktopDrawingOverlay + InkLayer + DesktopCanvasWindows<br/>(Per-display isolated state + atomic resolvePoints)"]
    Exec -- "inspect / confirm / task.*" --> AppSess["SkydiveAppSession + UIElementTreeTransaction<br/>(Task queue, confirm countdown, AX diff)"]

    InkStream --> Canonical
    Canonical -- "Unidirectional Projection<br/>DesktopOverlayProjector" --> AppState["AppState -> DesktopCanvasPanelController<br/>InkOverlayPanel (click-through)<br/>InteractiveOverlayPanel (GlassPlatter + FloatingCanvas)<br/>InkTextPillAnimation (8-stage metaball choreography)"]

    Exec -- "DesktopControlError (74 typed cases)" --> Prompt["SkydiveSystemPrompt<br/>Tier 1 (31-cmd schema) / Tier 2 (Turn header)<br/>Tier 3 (Verbatim 'Use ...' error hints)"]
    Adaptive -- "sleep.executed telemetry" --> Telemetry["TelemetryLogger<br/>(commandProtocol: skydive_31)"]
```

### 3.1 Dual-Protocol Parser & Pre-Newline Streaming Safety (`DesktopCommandSyntax.swift`)

`DesktopCommandSyntax` (`swift/Sources/CopilotSkydive/DesktopControl/DesktopCommandSyntax.swift`) is the single authoritative parser for both wire formats:

- **Line-oriented `reply` parser + compact aliases**: `parseReplyLine(_:pictureBounds:)` recognizes all 31 canonical verbs, compact no-space prefixes (`moveX,Y`, `scrollDY[,DX]`, `sleepMS` via `tryParseCompactPrefix`), aliases (`clear` → `.annotationsClear`, `confirm cancel` → `.confirmCancel`, `canvas list` → `.canvasList`), and all 11 direct ink tool verbs without the `ink ` prefix (`pen`, `pen2..pen7`, `bg`, `eraser`, `selection`, `text1`).
- **Strict `appAction` JSON (`skydive_v1`) parser**: `parseAppActionJSON(_:pictureBounds:)` and `parseAppActionObject(_:pictureBounds:)` map structured JSON payloads onto the identical `SkydiveAppEvent.Command` value type. Inside `ReplyStreamParser.processCompletedLine`, single-line JSON objects carrying `"command"`, `"kind"`, or `"type"` are parsed through the exact same path—including strict type rejection of non-boolean `"hard"` or string/boolean `"ms"` values on `sleep` (`DesktopCommandSyntax.swift:1598–1629`).
- **Prose protection & conservative recovery**:
  - `isCapitalizedEnglishWord(_:)` keeps Title-Case English sentences starting with a command word (e.g., `"Click the button below."`, `"Press enter to continue."`) classified as `.prose` instead of throwing syntax errors.
  - `unwrapDecoratedCommandCandidate(_:)` tolerates minor markdown wrappers (`` `hotkey spotlight` ``, `- move 500,300`, `1. press enter`) **only** when the stripped candidate parses cleanly as a canonical command.
  - `splitInlineProseAndCommand(_:pictureBounds:)` conservatively recovers when brief narration and a canonical command collide on one line (`"我先打开应用。hotkey spotlight"`, `"Opening now. move 400,200"`), requiring a lowercase ASCII command head and restricting freeform `text` splits strictly to explicit sentence terminators (`.cjkSentenceEnding` / `.asciiSentenceTerminator`) so phrases like `"正在检查 text 输入框。"` are never mis-split.
- **Zero-flicker pre-newline streaming (`classifyPartialLine` & `parsePartialInkText1`)**:
  - CJK prose streams immediately; ASCII prose buffers until the first whitespace-delimited token is confirmed not to be in `allNonProseFirstTokens`, a compact command prefix, a dotted namespace, JSON, fence, or `*** Begin Patch`.
  - `stripTrailingAmbiguousInlineCommand` holds back any trailing lowercase command prefix or unclosed quote segment so command syntax never flashes inside the bottom narration pill before `\n`.
  - `parsePartialInkText1` validates `ink text1 [COLOR] [SIZE] X,Y:` strictly through the header colon `:`, unlocking immediate pill animation before the text payload finishes generating.
- **Tolerant `ink pen up` parsing (PR #47, `DesktopCommandSyntax.swift:1370–1400`)**:
  Models occasionally echo brush attributes on pen lift (e.g., `ink pen up red 4 300,400`). For `tool.isPen`, the parser tolerates optional redundant color and positive size tokens before at most **one** point (`!seenPoint`), while preserving strict validation on invalid tokens, `eraser`, `selection`, and zero-arg `ink bg up` (`.bgUpTakesNoArguments`). Coordinate bounds checking on `up` is deferred to `InkLayer` execution so an out-of-bounds endpoint aborts the batch atomically.
- **74 typed `DesktopControlError` diagnostics (`DesktopControlError.swift`)**:
  Every invalid invocation maps to a deterministic `DesktopControlError` (13 pointer, 14 keyboard/text/hotkey, 11 timing/confirm/inspect/task, 8 drawing/canvas, **18 verbatim original Ink diagnostics**, and 10 generic/safety cases), feeding exact Tier-3 `"Use ..."` recovery hints directly back to the model via `SkydiveSystemPrompt.errorUsageHint(for:)`.

### 3.2 Atomic Execution, Input Ledger & Auto-Pacing (`DesktopInput.swift`, `DesktopAction.swift`, `RapidPressBurstWatchdog.swift`)

`CommandExecutor` (`swift/Sources/CopilotSkydive/DesktopControl/DesktopInput.swift`) enforces hardware-level determinism and macOS safety contracts:

- **Off-main HID synthesis (`VirtualInput.performOffMain`)**: All `CGEvent` construction, `CGWarpMouseCursorPosition`, `usleep` pacing, and `CoreDockSendNotification` dispatch execute off `@MainActor` on a dedicated serial `.userInteractive` queue (`com.copilot.skydive.virtual-input`, `VirtualInput.swift:9–29`).
- **Calibrated pointer motion (`PointerController` & `PointerAccelerationProfile`, `DesktopAction.swift`)**:
  - `.fast` (default): `0 ms` instant snap for unheld moves; automatic `defaultDragStepCount = 8` × `6 ms` (`~48 ms`) linear interpolation whenever a mouse button is held so macOS drag recognizers reliably register the gesture.
  - `.balanced` (`1200 pt/s`) and `.deliberate` (`650 pt/s`): logarithmic timing calibrated at `600 pt` (`(600 / rate) * log2(1 + distance / 600)`, clamped `0.04..1.5 s`) with cubic ease-in-out at 60 Hz.
  - Explicit `SPEED >= 1` pt/s: constant-velocity linear 60 Hz interpolation (`distance / speed`, instant snap if unheld and `> 6000 pt/s`).
- **Strict `release`-first input ledger (`DesktopInput.InputGuard`)**:
  Tracks every held key, modifier flag, and mouse button in `DesktopInput.State`. `InputGuard` rejects re-tapping an already-held key (`.keyAlreadyHeld`), double-holding a mouse button (`.mouseButtonAlreadyHeld`), typing text while keys/modifiers are held (`.useReleaseBeforeText`), or invoking `hotkey`/`confirm` while any input is held (`.useReleaseBeforeHotkey` / `.useReleaseBeforeConfirm`).
- **Atomic reverse-dependency release (`CommandExecutor.releaseAllHeldInputs()`, `DesktopInput.swift:927–959`)**:
  Invoked on `release`, `stop`, `hangup`, physical user interrupt (`PhysicalInputMonitor` / `DoubleEscapeDetector`), or voice barge-in. Releases held inputs in strict reverse order: **regular keys** (while modifier flags remain set) → **mouse buttons** (cleanly terminating drags) → **modifier keys** (stripping each `CGEventFlags` bit one by one via `.flagsChanged`).
- **Unicode `text` posting + macOS period-substitution guard (`DesktopText.swift`, `DesktopInput.swift:783–839`)**:
  Tokenizes `\n` → Return and `\t` → Tab, chunks UTF-16 safely without ever splitting a surrogate pair (`DesktopText.chunkUTF16`: 2-unit / `8 ms` natural pacing for `<= 40` UTF-16 units; 20-unit / `6 ms` chunks for longer payloads), guards against `SecureInputFocus.isSecureInputActive()`, and wraps execution in `PeriodSubstitutionGuard.withDisabled`—temporarily disabling global `NSAutomaticPeriodSubstitutionEnabled` and restoring the user's exact preference in `defer`.
- **Rapid unmodified `press` auto-pacing + 2-tier visual no-op watchdog**:
  - `DesktopInput.PressPacing.rapidUnmodified` applies a single deduplicated **~25 ms/key** cadence (`10 ms` key-down + `15 ms` post-key-up settle) for unmodified single non-boundary keys, with `DesktopSession.interCommandSettleNs` contributing `0 ms` between consecutive rapid presses (avoiding double-sleeping). Modified chords and UI-boundary keys (`boundaryKeyCodes = [36, 48, 53]`: Return, Tab, Escape) keep `.standard` pacing (`18 ms` + `24 ms` = `42 ms`) plus `30 ms` inter-command settle; `click` and `hotkey` retain `80 ms` transition settle (`AdaptiveWaitController.swift:56–99`).
  - `RapidPressBurstWatchdog` (`RapidPressBurstWatchdog.swift`) activates on contiguous bursts of `>= 3` rapid unmodified presses:
    - **Tier 1 (1-step immediate abort)**: aborts remaining queued steps the instant the foreground external app PID changes (`foreground_app_changed`).
    - **Tier 2 (2-consecutive-no-ops abort)**: compares `32×20` grayscale luma thumbnails from the 15 fps `SCStream` via `4×4` local `thumbnailMaxBlockMAD < 3.5` (respecting `sequence` progression and a `95 ms` no-damage interval to tolerate 60 Hz 5-vsync `83.3 ms` jitter) and aborts queued presses after 2 consecutive visual no-ops (`consecutive_visual_no_ops`).

### 3.3 Native Liquid Glass Overlay & Ink Engine (`InkTracking.swift`, `DesktopOverlayProjector.swift`, `InkTextPillAnimation.swift`, `DesktopCanvasPanel.swift`)

- **Multi-point atomic path validation & per-display isolation (`InkTracking.swift`, PR #44)**:
  `InkLayer` stores per-display isolated `DisplayInkState` (strokes, `text1` entries, background toggle, selection, and per-display ink clipboard). `resolvePoints(_:startingFrom:)` validates every coordinate and cumulative relative offset against `pictureSize` **before** appending to any stroke across `pen..pen7`, `eraser`, `bg`, and `selection` (`down`/`move`/`up`), guaranteeing all-or-nothing path atomicity on desktop and inside open floating canvases.
- **Unidirectional canonical projection (`DesktopOverlayProjector.swift`)**:
  `DesktopDrawingOverlay`, `InkLayer`, and `DesktopCanvasWindows` are the sole authorities. Every UI dismissal or drag callback (`onFloatingLabelDismissed`, `onShapeGroupDismissed`, `onGlassPlatterDismissed`, `onGlassPlatterMoved`) mutates canonical storage first and projects unidirectionally to `AppState` (`syncDrawingOverlayToAppState`, `syncInkLayerToAppState`, `syncCanvasWindowsToAppState`), guaranteeing zero resurrection across `Display 1 → Display 2 → Display 1` switches.
- **Streaming `ink text1` colon-to-newline overlap (`InkTextPillAnimation.swift`, `DesktopSession.swift`, PR #50)**:
  - Gated by `DesktopSession.canStreamInkText1PreviewNow()` (`DesktopSession.swift:1806–1820`), which enforces a strict FIFO barrier whenever any `.ink`, `.annotationsClear`, `.canvas`, or observation-requiring command is executing or queued.
  - Once the validated header `:` arrives, `InkLayer.beginOrUpdateStreamingText1` mounts a pill with a stable `UUID` (stashing any overlapping formal committed labels in `stashedTextsByStreamingID` so an aborted or errored preview restores prior labels cleanly).
  - `InkTextPillTiming.evaluate(elapsed:characterCount:isStreaming:)` overlaps the **265 ms** entrance choreography (`dotToRing` `133 ms` → `ringHold` `65 ms` → `ringToMiniPill` `67 ms`) with SSE text generation, holding smoothly in `.streaming` with the trailing white dot alive until `\n` calls `finalizeStreamingText1` and completes `.metaballDetach` (`150 ms`) → `.detachedDotHold` (`1.10 s`) → `.detachedDotFadeOut` (`150 ms`) → `.settled` (`0%` idle GPU/CPU cost).
  - `BackdropContrastResolver` samples the uncomposed primary `CGImage` backdrop patch (`Rec.709` threshold `0.35`) so default monochrome pills automatically choose crisp light-on-dark or dark-on-light contrast without mid-sentence flicker.
- **Floating canvases, continuous corner clipping & native shadows (`DesktopCanvasPanel.swift`, `GlassPrimitives.swift`, PR #44)**:
  - Non-input overlay panels (`InkOverlayPanel`, `NarrationCapsuleFloatingPanel`, `AgentCursorPanel`, `TranscriptFeedbackFloatingPanel`) enforce `ignoresMouseEvents == true`, `.borderless` + `.nonactivatingPanel`, `canBecomeKey == false`, `canBecomeMain == false`, and `applyOverlaySharingType(to:)`.
  - Draggable `GlassPlatter` and `FloatingCanvasWindowView` (`cornerRadius = 20`) panels use `InteractiveOverlayPanel` (`canBecomeKey == false`, `canBecomeMain == false`), disable SwiftUI drop shadows via `SkydiveLiquidGlassModifier(..., includeShadow: false)`, clip the `NSHostingView` backing layer with `DesktopCanvasPanelController.applyCornerClip` (`cornerCurve = .continuous`, `masksToBounds = true`), and enable native AppKit `panel.hasShadow = true` + `invalidateShadow()`, completely eliminating rectangular corner spikes on macOS Liquid Glass surfaces.

### 3.4 Contract-Tested Bijection (`Protocol32AndSystemPromptTests.swift` & `ArchitectureContractTests.swift`)

Protocol drift between enum definitions, parsers, executors, and system prompts is prevented by executable contract tests (note: `Protocol32AndSystemPromptTests.swift` retains its historical filename while strictly asserting the live 31-command `skydive_31` contract):

| Contract Suite | Verified Invariants (`main`, `c097ef9`) |
|---|---|
| `Protocol32AndSystemPromptTests` | `SkydiveAppEvent.Command.Kind.allCases.count == 31`; 31/31 round-trip in `reply` (`testAll31CommandsParsedInReplySyntax`) and `appAction` JSON (`testAll31CommandsParsedInAppActionJSON`); 34/34 distinct Apple SymbolicHotKey IDs (`testAll34SymbolicHotKeys`); exact Tier-3 verbatim error strings; strict `release`-first guards (`testCommandExecutorStrictReleaseFirstGuards`); `drag` rejection + orthogonal drag end-to-end; `wait` clean removal + `sleep <ms> hard` bypass & `sleep.executed` telemetry; `commandProtocol == "skydive_31"` (`testProtocolABTimingEmitsSkydive31`). |
| `ArchitectureContractTests` | **Contract 1**: click-through / non-activating / `applyOverlaySharingType` across all non-input `NSPanel`s. **Contract 2**: `Display 1 → Display 2 → Display 1` zero-resurrection across box, pen, label, `ink text1`, and platter. **Contract 3**: 100% app-agnostic prompt, zero magic batch quotas, zero TTS phrases, and `ReplyStreamParser` round-trip of every command in `## Examples`. **Contract 4**: non-1.0 `ptScale = 2.0` single-pass font/coordinate scaling + realistic `0.002` mic floor VAD. **Contract 5**: atomic display-switch finalization order, zero `as? Responses*` downcasts, and zero top-level `AppState` fanout on demoted/audio properties. |

---

## 4. Why We Deliberately Pruned 2 Primitives (`33 → 32 → 31`) — First-Principles Postmortem

Every command in a desktop DSL pays a permanent recurring tax: Tier-1 prompt tokens on every session, branching complexity in both parsers, state-machine invariants in `CommandExecutor`, and decision entropy in the multimodal model. Deleting a bad primitive often *increases* expressiveness while *decreasing* bugs.

```mermaid
flowchart LR
    S33["Original ChatGPT Skydive<br/>33 Native Primitives<br/>(Pointer 5, Keyboard 5, Control 7,<br/>Drawing/Canvas/Ink 13, Task 3)"]
    S33 -- "Pruning #1 (PR #2, 6d0ff9d / 508f0dc)<br/>Remove redundant drag macro;<br/>unify onto interpolated hold + move + release" --> S32["32 Primitives<br/>(Pointer 5 -> 4)"]
    S32 -- "Pruning #2 (PR #47, aa3810e)<br/>Drop clock-mismatched wait TIMESTAMP;<br/>upgrade sleep to sleep MS [hard]" --> S31["Copilot Skydive (skydive_31)<br/>31 Canonical Orthogonal Primitives<br/>(Control 7 -> 6)"]
```

### 4.1 Pruning #1: Removing `drag` (`33 → 32`, PR #2 — `6d0ff9d` / `508f0dc`)

- **Why it existed originally**:
  A convenience macro (`drag X1,Y1 X2,Y2 [button] [speed]`) for point-to-point drag-and-drop.
- **Historical context**:
  Early work (`9b2f8b2`) had already removed the standalone `drag` verb in favor of interpolated `hold` + `move` + `release`, but `drag` was accidentally reintroduced during full-protocol alignment (`360bede`), creating a direct contradiction inside `SkydiveSystemPrompt` between `dragGuidance` (`hold` + timed `move` + `release`) and the Pointer command list. PR #2 (`6d0ff9d`, merged in `508f0dc`) resolved this permanently.
- **Why we cut it**:
  1. **100% redundant with orthogonal primitives**: `move X1,Y1` → `hold left` → `move X2,Y2 600` → `release` expresses every straight drag without introducing a fifth pointer verb.
  2. **Doubled pointer state-machine edge cases**: A separate `executeDrag` duplicated held-button tracking, safety-policy checks, physical interrupt rollback, and `InputGuard` conflict paths (e.g., what happens if `drag` fires while a mouse button is already held, or if the user hits double-Escape mid-drag?).
  3. **Model ambiguity**: Exposing both `drag` and `hold` + `move` + `release` forced the model to choose between two incompatible ways to do the same gesture.
  4. **Removing it made dragging strictly MORE expressive**: Once `CommandExecutor.executeMove` and `CursorMovementPlan.plan` (`DesktopAction.swift:22–73`, `DesktopInput.swift:438–485`) automatically recognized `isDragging = (heldButton != nil)`—interpolating linear 60 Hz `.leftMouseDragged`/`.rightMouseDragged`/`.otherMouseDragged` events for explicit `SPEED` and a crisp 8-step `~48 ms` path even under `.fast` preset—orthogonal composition unlocked three desktop workflows that a two-point `drag` macro cannot express at all:
     - **Multi-waypoint curved drags** (e.g., drawing or navigating around obstacles): `move X1,Y1` → `hold left` → `move X2,Y2 500` → `move X3,Y3 500` → `release`.
     - **Modifier-augmented drags** (e.g., Option-drag to duplicate a file in Finder, Shift-drag to constrain axis): `hold option` → `move X1,Y1` → `hold left` → `move X2,Y2 600` → `release`.
     - **Pause-mid-drag** (e.g., spring-loaded macOS folders or hover-triggered dock/window reveals): `move X1,Y1` → `hold left` → `move X2,Y2 600` → `sleep 800 hard` → `move X3,Y3 600` → `release`.
- **Fail-closed retirement**:
  `drag` remains in `DesktopCommandSyntax.retiredLegacyVerbs` and throws `DesktopControlError.unsupportedCommand("drag")` across `parseReplyLine`, `parseCommandLine`, `parseAppActionJSON`, and `ReplyStreamParser`, returning an immediately actionable Tier-3 hint:
  > `"Unsupported Skydive command drag. Compose drags with move X1,Y1, hold left|right|middle, move X2,Y2 [SPEED], then release."`

### 4.2 Pruning #2: Removing `wait TIMESTAMP` and Upgrading `sleep <ms> [hard]` (`32 → 31`, PR #47 — `aa3810e`)

- **Why `wait TIMESTAMP` existed originally**:
  Original ChatGPT Skydive operated over a continuous **30–50 fps WebRTC H.264 video stream** where every inbound frame carried a monotonic host clock timestamp (`TIMESTAMP` in seconds). In that continuous-clock architecture, `wait TIMESTAMP` let the model align an action to a precise future point on the shared video clock.
- **Why we cut `wait`**:
  1. **Transport clock-model mismatch**: Copilot Skydive runs a turn-based single-screenshot HTTP/2 SSE `/openai/v1/responses` pipeline with ~500–2000 ms multimodal TTFT. By the time a model reads `Monotonic time` / `Frame time` from the Tier-2 header and streams back `wait TIMESTAMP`, an absolute deadline computed from the screenshot timestamp has almost always already expired—making absolute clock waiting structurally unworkable.
  2. **Zero real-world invocations**: Across **all 30 live sessions recorded on December 24**, `wait` was invoked **0 times**, yet it still consumed Tier-1 system prompt tokens, parser/executor branches, `Command.waitTimestamp` storage, and two dedicated error cases (`invalidWaitTimestamp`, `waitTimestampTooLarge`).
  3. **Prose-safe removal**: Unlike `drag`, `"wait"` was intentionally **omitted** from `DesktopCommandSyntax.retiredLegacyVerbs` (`Protocol32AndSystemPromptTests.swift:1207–1215`) because ordinary English narration routinely starts with the word `"wait"`. In `reply` mode, `parseReplyLine("wait 123.4")` safely degrades to `.prose`, while strict `parseCommandLine` throws `.expectedSkydiveAppCommand` and JSON `parseAppActionObject` throws `.unsupportedCommand("wait")`.
- **How we redesigned timing with zero heuristics (`sleep <ms> [hard]`)**:
  Before PR #47, `AdaptiveWaitController` implicitly applied `EarlyExitWaitDetector` to **every** `sleep >= 500 ms`. That cut latency dramatically on app launches and web page loads, but silently broke intentional user-requested slow pacing (e.g., *"press every 1 second"*), timed waits, and timed `hold` durations—because each keystroke produced a visual change followed by quiet frames, causing the detector to exit a `sleep 1000` after ~300 ms!

  Instead of adding brittle prompt-intent heuristics to guess when the user "really meant" a full wait, we adopted **frequency-optimal explicit semantics**:

| Timing Case | Syntax (`reply` / JSON) | `EarlyExitWaitDetector` | Actual Wait Behavior | `<5 ms` Epoch Interruptible? | Share of Traffic |
|---|---|---|---|---|---|
| **Short pause (`< 500 ms`)** | `sleep 250`<br>`{"command":"sleep","ms":250}` | Disabled (`effectiveHard = true`) | Exact literal sleep (`250 ms`) | Yes (`sleepCheckingEpoch`) | High (Spotlight / focus settle) |
| **Default long wait (`>= 500 ms`)** | `sleep 1500`<br>`{"command":"sleep","ms":1500}` | **Enabled** (`effectiveHard = false`, 100 ms poll: foreground PID + 32×20 `SCStream` MAD) | Returns early once transition settles (`>= 200 ms` floor, capped at `1500 ms`) | Yes (`sleepCheckingEpoch`) | **~95%+** *(zero extra tokens!)* |
| **Strict literal delay** | `sleep 1000 hard`<br>`{"command":"sleep","ms":1000,"hard":true}` | **Bypassed** (`effectiveHard = true`, zero PID/thumbnail polling) | Exact literal duration (`1000 ms`) for slow pacing, fixed intervals, and timed `hold`s | **Yes** (`sleepCheckingEpoch` wakes in `<5 ms` on barge-in / abort) | **~5%** *(explicit 1-token opt-out)* |
| ~~**Absolute clock barrier**~~ | ~~`wait TIMESTAMP`~~ | — | **Removed** *(PR #47; 0 uses across 30 Dec 24 live sessions)* | — | **0%** |

  Every executed sleep emits a structured `sleep.executed` telemetry record (`AdaptiveWaitController.swift:295–305`, `DesktopSession.swift:897, 931`) with `requested_mode`, `effective_mode`, `requested_ms`, `actual_ms`, `saved_ms`, `early_exited`, and `exit_reason` (`completed` | `early_exit` | `cancelled`), making soft-vs-hard time savings directly observable in production logs.

---

## 5. Key DSL Design Lessons (Tech-Talk Takeaways)

1. **Orthogonality beats convenience macros.**
   Removing `drag` deleted redundant parser/executor branches and resolved a prompt contradiction—while making dragging *strictly more capable* (curved multi-waypoint drags, modifier-held drags, and mid-drag pauses) through interpolated `hold` + `move` + `release`.
2. **Match timing primitives to your transport's clock model.**
   Primitives copied verbatim from another transport fail silently when the underlying clock changes. Continuous 30–50 fps WebRTC video justifies absolute `wait TIMESTAMP`; turn-based HTTP/2 SSE with ~2 s TTFT belongs to relative durations paired with visual settle detection.
3. **Optimize defaults for the 95% path with a 1-token explicit opt-out for the 5% path—never guess with heuristics.**
   Keeping plain `sleep <ms>` soft-adaptive saves tokens and latency on almost every UI transition, while `sleep <ms> hard` gives the model a crisp, unambiguous contract for slow pacing and timed holds without ever sacrificing `<5 ms` interruptibility.
4. **Unify coordinate spaces ruthlessly.**
   Binding every pointer action, review prompt, vector callout, Liquid Glass platter, floating canvas, and `ink` stroke to one picture-pixel coordinate grid—and dynamically expressing prompt typography metrics in that same grid—eliminates entire classes of Retina and multi-display scaling bugs.
5. **Enforce protocol–prompt–executor bijection in executable contract tests.**
   A DSL lives in four places at once: the enum, the dual parsers, the executor, and the system prompt. As our brief accidental reintroduction of `drag` in `360bede` proved, only deterministic unit tests asserting exact counts, round-trip parsing of prompt examples, and error hints keep all four layers locked in sync.

---

## Appendix: Verified Implementation & Contract Reference (`c097ef9`)

| Module Path | Key Symbols | Verified Contracts & Constants |
|---|---|---|
| `swift/Sources/CopilotSkydive/Skydive/SkydiveAppEvent.swift` | `SkydiveAppEvent.Command.Kind`, `CursorSpeedPreset`, `MoveSpeed`, `Point`, `Placement`, `Style`, `CanvasOperation`, `Ink.Tool`, `Ink.Gesture` | Exactly **31** `Command.Kind` cases (`4` Pointer, `5` Keyboard/Text/Hotkey, `6` Control, `10` Drawing, `3` Canvas/Ink, `3` Task); `11` `Ink.Tool`s; `12` `Ink.Gesture`s; `7` `CanvasOperation`s; `hardSleep: Bool` |
| `swift/Sources/CopilotSkydive/DesktopControl/DesktopCommandSyntax.swift` | `DesktopCommandSyntax`, `retiredLegacyVerbs`, `parseReplyLine`, `parseAppActionJSON`, `parseAppActionObject`, `splitInlineProseAndCommand`, `classifyPartialLine`, `parsePartialInkText1`, `ReplyStreamParser` | Dual `reply` + `skydive_v1` JSON parser; 27 retired legacy verbs (including `drag`, excluding `wait`); compact prefixes (`moveX,Y`, `scrollDY[,DX]`, `sleepMS`); `ink pen up` attribute tolerance (`!seenPoint`); `maxTextUTF16Length = 4096` |
| `swift/Sources/CopilotSkydive/DesktopControl/DesktopControlError.swift` | `DesktopControlError`, `drawingUsageHint(for:)` | **74** typed error cases (incl. **18** verbatim original Ink diagnostics) producing exact Tier-3 `"Use ..."` hints; `.unsupportedCommand("drag")` guides to `move` → `hold` → `move` → `release` |
| `swift/Sources/CopilotSkydive/DesktopControl/SymbolicHotKeys.swift` | `SymbolicHotKey`, `SymbolicHotKeyDispatcher` | **34** macOS Symbolic HotKeys with unique Apple IDs (`CopySymbolicHotKeys` + `com.apple.symbolichotkeys` + fallbacks) |
| `swift/Sources/CopilotSkydive/DesktopControl/DesktopInput.swift` | `DesktopInput`, `InputGuard`, `PressPacing`, `CommandExecutor`, `releaseAllHeldInputs()` | Strict `release`-first guards; `rapidUnmodified` (`10ms` + `15ms` = `~25ms/key`), `standard` (`18ms` + `24ms`), `boundaryKeyCodes = [36, 48, 53]`; atomic release order: regular keys → mouse buttons → modifiers; sleep clamped `<= 60,000 ms` |
| `swift/Sources/CopilotSkydive/DesktopControl/DesktopAction.swift` | `CursorMovementPlan`, `PointerAccelerationProfile`, `PointerController` | `fast` (`0ms` unheld / `8`-step `~48ms` drag), `balanced` (`1200 pt/s`), `deliberate` (`650 pt/s`) @ `600pt` log curve; explicit `SPEED >= 1` 60 Hz linear interpolation |
| `swift/Sources/CopilotSkydive/DesktopControl/DesktopText.swift` | `DesktopText`, `DesktopText.Layout`, `PeriodSubstitutionGuard`, `TypeTextToken` | `maxLiteralTextUTF16Units = 4096`, `shortTextNaturalTypingThreshold = 40`, `unicodeChunkSize = 20`, surrogate-pair-safe `chunkUTF16`, `NSAutomaticPeriodSubstitutionEnabled` guard |
| `swift/Sources/CopilotSkydive/Skydive/VirtualInput.swift` | `VirtualInput.performOffMain`, `postMouseDrag`, `postUnicodeChunk`, `triggerShowDesktop` | Off-main serial `.userInteractive` queue (`com.copilot.skydive.virtual-input`); `CoreDockSendNotification` `"com.apple.showdesktop.awake"` fast path + AppKit fallback |
| `swift/Sources/CopilotSkydive/Capture/CoordinateResolver.swift` | `CoordinateValue`, `CoordinateSpec`, `DisplayCoordinateSpace`, `CoordinateResolver.resolveStrict` | Authoritative unified picture-pixel ↔ CoreGraphics display-point projection |
| `swift/Sources/CopilotSkydive/Skydive/AdaptiveWaitController.swift` | `TurnEpochCoordinator`, `EarlyExitWaitDetector`, `SleepExecutionOutcome`, `performAdaptiveSleep`, `sleepCheckingEpoch`, `interCommandSettleNs` | Soft early-exit `>= 500ms` (`100ms` poll, `200ms` floor, `macroJumpThreshold = 8.0`, `settleThreshold = 2.2`); `hard` / `<500ms` bypass; `<5ms` epoch wake; `sleep.executed` telemetry fields |
| `swift/Sources/CopilotSkydive/Skydive/RapidPressBurstWatchdog.swift` | `RapidPressBurstWatchdog` | Activates at `>= 3` consecutive rapid presses; Tier-1 foreground PID abort; Tier-2 `2` consecutive visual no-ops (`thumbnailMaxBlockMAD < 3.5`, `95ms` `SCStream` no-damage interval) |
| `swift/Sources/CopilotSkydive/DesktopControl/InkTracking.swift` | `InkLayer`, `DisplayInkState`, `InkStroke`, `InkText`, `BackdropContrastResolver` | 11-tool stateful Ink engine; atomic `resolvePoints`; streaming `ink text1` stash/restore (`beginOrUpdateStreamingText1`, `finalizeStreamingText1`, `cancelStreamingText1`); Rec.709 threshold `0.35` |
| `swift/Sources/CopilotSkydive/DesktopControl/DesktopDrawingOverlay.swift` & `DrawingLabelLayer.swift` | `DesktopDrawingOverlay`, `DrawingLabelLayer`, `LabelFontStyle` | Canonical vector/platter/label registry; unique `[a-z0-9_-]` IDs; 11 Apple Dynamic Type styles (`largetitle..caption2`); inline `[[sf:...]]` SF Symbols |
| `swift/Sources/CopilotSkydive/DesktopControl/DesktopCanvasWindows.swift` & `UI/DesktopCanvasPanel.swift` | `DesktopCanvasWindows`, `DesktopCanvasPanelController`, `InkOverlayPanel`, `InteractiveOverlayPanel`, `applyCornerClip` | 7 canvas operations; click-through `InkOverlayPanel`; interactive non-activating `GlassPlatter` & `FloatingCanvasWindowView` (`cornerRadius = 20`) with continuous corner clip + native `hasShadow = true` |
| `swift/Sources/CopilotSkydive/DesktopControl/InkTextPillAnimation.swift` & `Skydive/DesktopOverlayProjector.swift` | `InkTextPillPhase`, `InkTextPillTiming`, `DesktopSession.wireOverlayAppStateCallbacks` | 8-stage pill choreography (`265ms` entrance overlapped with SSE); unidirectional canonical → `AppState` projection |
| `swift/Sources/CopilotSkydive/Skydive/SkydiveAppSession.swift` | `SkydiveAppSession`, `TaskItem`, `PendingConfirmReview`, `Inspection` | Task lifecycle (`task.activate`, `task.dismiss`, `task.finish`) + `confirm`/`confirm.cancel` state machine |
| `swift/Sources/CopilotSkydive/Skydive/SkydiveSystemPrompt.swift` | `SkydiveSystemPrompt`, `buildSessionPrompt`, `buildTurnHeader`, `errorUsageHint` | Tier-1 dynamic pixel-metric scaling (31 cmds, 34 hotkeys, 11 label styles, 11 ink tools, zero TTS, app-agnostic), Tier-2 turn header, Tier-3 verbatim hints |
| `swift/Tests/CopilotSkydiveTests/Protocol32AndSystemPromptTests.swift` & `ArchitectureContractTests.swift` | `Protocol32AndSystemPromptTests`, `ArchitectureContractTests` | Executable 31-command bijection, 34 hotkeys, `drag`/`wait` retirement, `sleep [hard]` & telemetry, Contracts 1–5 |

### Key Observability Telemetry Events

- `protocol_timing` (`commandProtocol: "skydive_31"`, `stage`: `"first_token"` / `"first_command_dispatch"`, `latencyMs`, `schemaPromptChars`) — tracks streaming latency under the 31-command protocol (`DesktopSession.swift:1760–1765, 2163–2168`).
- `sleep.executed` (`requested_mode`, `effective_mode`, `requested_ms`, `actual_ms`, `saved_ms`, `early_exited`, `exit_reason`) — quantifies soft early-exit savings vs strict `sleep hard` compliance (`AdaptiveWaitController.swift:295–305`, `DesktopSession.swift:897, 931`).
- `turn.ttf_meaningful` (`kind`: `"ink_text1"` / `"prose"`, `streamed: true`) — measures time to first visible user-facing streaming output overlapped with SSE generation (`DesktopSession.swift:1853, 1865`).
