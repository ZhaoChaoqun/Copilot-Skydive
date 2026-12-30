# Copilot Skydive

A pure native Swift macOS 15+ voice-and-vision computer-use copilot: **streaming voice / text input → local Silero VAD + Smart-Turn v3.2 CoreML acoustic endpointing → Azure `responses-direct` multimodal reasoning (`gpt-4.1` `/openai/v1/responses`) → canonical 31-command line-streaming execution → CGEvent + Accessibility control → Liquid Glass overlay**.

Built as a self-contained SwiftPM package (`swift/`) with zero external Swift dependencies and silent visual output (floating Liquid Glass narration capsule, desktop ink annotations, platters, and canvases — zero TTS playback).

## Requirements

- **macOS 15.0+** (Apple Silicon recommended)
- **Swift 6 / Xcode 16+** toolchain (`swift build`, `swift test`, `sips`, `iconutil`, optional `xcrun actool`)
- macOS Privacy & Security grants for `Copilot Skydive.app`:
  - **Screen Recording** (ScreenCaptureKit capture)
  - **Accessibility** (AX tree inspection, `CGEventTap` global hotkey & CGEvent input injection)
  - **Microphone** (streaming voice capture)
  - **Automation / Apple Events** (app activation and desktop actions)

## Quick Start

```bash
# 1. Configure Azure credentials (user runtime .env)
mkdir -p "$HOME/Library/Application Support/CopilotSkydive"
cp .env.example "$HOME/Library/Application Support/CopilotSkydive/.env"
# Edit that .env (leave AZURE_OPENAI_API_KEY empty to use Azure Entra ID via `az login`)
# Or set SKYDIVE_ENV_FILE=/path/to/custom.env per launch.

# 2. (Optional) Download local CoreML voice models (~8 MB Smart-Turn v3.2 + Silero VAD)
./scripts/fetch_smart_turn_model.sh
./scripts/fetch_silero_vad_model.sh

# 3. Build and sign the native macOS .app bundle (installs to ~/Applications/Copilot Skydive.app)
./scripts/build_swift_app.sh

# 4. Launch
open ~/Applications/"Copilot Skydive.app"
```

- Press **`⌃⌥Space`** (configurable via `SKYDIVE_VOICE_HOTKEY`, powered by `CGEventTap` with Carbon fallback) from any app to toggle voice listening, or use the floating composer pill / menu bar icon to send text prompts.
- Pass a custom path to `./scripts/build_swift_app.sh /path/to/CopilotSkydive.app` (with optional `SKYDIVE_SKIP_LSREGISTER=1`) to build without overwriting `~/Applications/Copilot Skydive.app`.
- Icon packaging in `scripts/build_swift_app.sh` uses macOS-native `sips`, `iconutil`, and `xcrun actool` directly against `assets/brand_icon.png` and `assets/brand_mark.png`, and automatically bundles cached `~/.copilot-skydive/models/smart_turn.mlmodelc` and `silero_vad.mlmodelc` when present.

## Pipeline & Configuration

Copilot Skydive runs a streamlined **`responses-direct` + 31-command protocol** pipeline:

- **Voice capture & acoustic endpointing**: capture-only `AudioCaptureEngine` + `AzureTranscriptionClient` (`azure-streaming-asr` over Voice Live v1, auto-language detection by default, with 60s idle `.dormant` WebSocket teardown) paired with on-device **Silero VAD** (`SileroVADDetector`) and **Smart-Turn v3.2 CoreML** (`SmartTurnDetector`).
- **Vision & reasoning**: `ResponsesClient` (`gpt-4.1` over Azure `/openai/v1/responses` SSE with `store: true` + `previous_response_id` delta chaining, 12→4 batch screenshot compaction, aborted-turn tail rollback, `1056px` default capture width via `SKYDIVE_CAPTURE_MAX_WIDTH`, and `SKYDIVE_IMAGE_DETAIL` / `SKYDIVE_RESPONSES_REASONING_EFFORT` controls).
- **Command execution**: `DesktopCommandSyntax` (`ReplyStreamParser`) parses the canonical **31-command protocol** (pointer, keyboard, timing, AX inspection, vector/ink/platter/canvas annotations, and session control) incrementally during streaming, dispatching through `CommandExecutor` + `DesktopSession` with motion-stabilized ScreenCaptureKit capture, `RapidPressBurstWatchdog`, picture-pixel `Last pointer` continuation hints, and optional red crosshair calibration (defaults to `SKYDIVE_POINTER_MARKER=0`; set `1` to enable).

Key runtime environment variables (see `.env.example` for the full list):

- `AZURE_OPENAI_ENDPOINT` / `AZURE_OPENAI_API_KEY`: Azure OpenAI endpoint and optional API key (falls back to Entra ID via `az login` when blank).
- `SKYDIVE_RESPONSES_MODEL`: `/openai/v1/responses` model name (default `gpt-4.1`).
- `SKYDIVE_RESPONSES_REASONING_EFFORT`: base reasoning effort (`none|low|medium|high`, default `none`).
- `SKYDIVE_RESPONSES_MAX_OUTPUT_TOKENS`: sets `max_output_tokens` for each Responses reasoning request (default `1024`, clamped to `16..16384`).
- `SKYDIVE_MAX_CONTINUATION_TURNS`: maximum LLM continuation turns per user request (default `150`; `0` disables the turn cap).
- `SKYDIVE_RESPONSES_IMAGE_WATERMARK_THRESHOLD` / `SKYDIVE_RESPONSES_IMAGE_WATERMARK_RETAIN`: at 12 screenshots, keep the newest 4 by default. A positive `SKYDIVE_RESPONSES_MAX_SCREENSHOTS` selects a sliding window instead. At a completed user-turn boundary, 6 or more images compact to the last 2. Compaction retains the prompt cache key but starts a new server chain because the historical input changed.
- `SKYDIVE_SPECULATIVE_PARTIAL_ASR`: speculation pauses for 35 seconds after two consecutive text mismatches and is skipped with 8 or more retained images. A sleep-only continuation can send `[Screen unchanged after sleep]` instead of a redundant screenshot.
- HTTP 429 or SSE `rate_limit_exceeded` pauses speculation, KV warmup and memory consolidation for 35–120 seconds (clamped from `Retry-After` when requested by the service). A foreground request may retry once before any output, with jitter; server delays above 10 seconds are not retried interactively. Failed inputs are rolled back without invalidating a healthy committed prefix.
- `SKYDIVE_CAPTURE_MAX_WIDTH` / `SKYDIVE_IMAGE_DETAIL`: consistent per-session capture width (`640..1600`, default `1056`) and vision detail (`auto|low|high`, default `auto`).
- `SKYDIVE_TRANSCRIPTION_MODEL` / `SKYDIVE_STT_LANG` / `SKYDIVE_TRANSCRIPTION_VAD`: streaming STT model, optional language override (unset = auto-detect), and endpointing mode (`client_energy|server_vad|azure_semantic_vad|manual`).
- `SKYDIVE_SMART_TURN_TENTATIVE_COMMIT_MS`: trailing silence threshold (default `800` ms; `0` / `off` / `false` / `disabled` disables) at which a tentative cloud ASR commit starts while keeping a parallel continuation guard active up to `smartTurnMaxSilenceMs` (`1200` ms).
- `SKYDIVE_POINTER_MARKER`: annotates post-click/drag screenshots with a red crosshair for optional A/B coordinate calibration (defaults to `0`, disabled by default; set `1` to enable).
- `SKYDIVE_VOICE_HOTKEY=ctrl+opt+space`: global summon hotkey (`⌃⌥Space`).

`.env` configuration follows a deterministic 3-tier priority model (higher tier wins; overriding an endpoint with a different resource without a matching API key automatically clears any inherited lower-tier API key):
1. Process environment (`ProcessInfo.processInfo.environment`)
2. User runtime `.env`: `SKYDIVE_ENV_FILE` (when non-empty in process env), otherwise `~/Library/Application Support/CopilotSkydive/.env`
3. Optional bundled non-secret defaults: app bundle `Resources/.env` (lowest-priority fallback)

Legacy `cwd/.env`, `../.env`, and `CopilotSkydiveProjectDir/.env` auto-loading are not used. `scripts/build_swift_app.sh` omits `CopilotSkydiveProjectDir` from `Info.plist` by default; pass `SKYDIVE_INJECT_PROJECT_DIR=1` only if you explicitly want it injected for local development tooling (never injected when `SKYDIVE_DISTRIBUTION_BUILD=1`).

## Architecture (`swift/`)

| Module (`swift/Sources/`) | Responsibilities |
|---|---|
| `CopilotSkydive/Skydive/` | `DesktopSession`, `SkydiveAppSession`, `SkydiveAppEvent` (31 canonical commands), `SkydiveSystemPrompt`, `SkydiveActions` (`ActionGate`), `MultiDisplayCoordinator`, `RapidPressBurstWatchdog`, `PhysicalInputMonitor` (`DoubleEscapeDetector`), `SecureInputFocus` (`ExternalAppTracker`), `VirtualInput`, `SkydivePermissions`, `AgentCursorView` |
| `CopilotSkydive/DesktopControl/` | `DesktopCommandSyntax` (`ReplyStreamParser`), `DesktopInput` (`CommandExecutor`), `DesktopText`, `DesktopAction` (`PointerController`), `ClickPacing`, `SymbolicHotKeys`, `DesktopDrawing`, `DesktopDrawingOverlay`, `DesktopCanvasWindows`, `InkTracking`, `InkMotion`, `InkTextPillAnimation`, `DrawingLabelLayer`, `NarrationCapsuleController`, `PointerHover`, `DesktopEnvironment`, `DesktopControlError` |
| `CopilotSkydive/Capture/` | Persistent `ScreenCaptureKit` stream & motion-stabilized capture (`ScreenCapture`), `CoordinateResolver`, `MultiDisplayComposition`, `PointerMarkerAnnotator` |
| `CopilotSkydive/Audio/` | Capture-only `AudioCaptureEngine`, `AzureTranscriptionClient` (streaming STT + hybrid VAD + idle dormancy), `SileroVADDetector`, `SmartTurnDetector` (CoreML acoustic endpointing) |
| `CopilotSkydive/Transport/` | `RealtimeTransport`, `ResponsesVoiceDirectTransport`, `ResponsesClient` (`/openai/v1/responses` SSE delta chain & image watermark compaction) |
| `CopilotSkydive/UI/` | Native AppKit + SwiftUI Liquid Glass floating composer pill (`ComposerPanel`), click-through `DesktopCanvasPanel` (ink shapes, labels, platters, floating canvases, hover-close), `NarrationCapsulePanel`, `AppState` & `AudioMeterModel`, `AuxiliaryWindows`, `GlassPrimitives`, `GlobalHotKeyManager` (`CGEventTap` + Carbon fallback), `MenuBarController` |
| `CopilotSkydive/AccessibilitySupport/` | Local Accessibility tree inspection (`AccessibilityTreePresentation`, `UIElementTreeTransaction`) |
| `CopilotSkydive/Memory/` | Markdown VFS memory store (`VFSMemoryStore`, `ApplyPatchProcessor`) |
| `CopilotSkydive/Config/` | `.env` loader (`EnvConfig`), Azure Entra / API key authentication (`AuthProvider`), JSONL telemetry (`TelemetryLogger`) |
| `CopilotSkydiveApp/` & `CopilotSkydiveEval/` | Native app entry point (`CopilotSkydive`) and isolated in-process evaluation runner/grader/judge (`CopilotSkydiveEval`) |

## Testing & Evaluations

Run the Swift build and unit test suite with warnings-as-errors:

```bash
swift build --package-path swift -Xswiftc -warnings-as-errors
swift test --package-path swift -Xswiftc -warnings-as-errors
```

Run the automated end-to-end scenario evaluation suite (`evals/core_cases.json`):

```bash
# Safe offline validation (no external API calls or app side effects)
./scripts/run_eval.sh --dry-run

# Run all core scenarios or filter by case ID (uses isolated temp VFS automatically)
./scripts/run_eval.sh
./scripts/run_eval.sh --case screen-draw-red-circle --no-video
./scripts/run_eval.sh --build --case textedit-new-note --judge
```

## Repository Layout

```text
.
├── .env.example                    # Backend and runtime environment template
├── assets/                         # Master brand icon & UI mark PNGs
├── evals/
│   └── core_cases.json             # Automated scenario evaluation suite
├── scripts/
│   ├── build_swift_app.sh          # Pure macOS native Swift release build, icon/CoreML bundling & signing
│   ├── fetch_silero_vad_model.sh   # Download & compile Silero VAD CoreML model
│   ├── fetch_smart_turn_model.sh   # Download & compile Smart-Turn v3.2 CoreML model
│   └── run_eval.sh                 # Scenario evaluation runner wrapper
└── swift/
    ├── Package.swift               # SwiftPM manifest (macOS 15+, zero external deps)
    ├── Sources/
    │   ├── CopilotSkydive/         # Core library
    │   ├── CopilotSkydiveApp/      # Native macOS .app executable
    │   └── CopilotSkydiveEval/     # Scenario evaluation CLI
    └── Tests/CopilotSkydiveTests/  # Unit & integration test suite
```

