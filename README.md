# Copilot Skydive

A pure native Swift macOS 15+ voice-and-vision computer-use copilot: **streaming voice / text input → local Smart-Turn v3.2 CoreML acoustic endpointing → Azure `terra-direct` multimodal reasoning (`gpt-6.1-terra` `/openai/v1/responses`) → `Skydive-Wire v1` line-streaming execution → CGEvent + Accessibility control → Liquid Glass overlay**.

Built as a single self-contained SwiftPM executable (`swift/`) with zero external Swift dependencies, zero Python runtime, and zero TTS playback (all responses render quietly on the floating Liquid Glass HUD platter).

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
# 1. Configure Azure credentials
cp .env.example .env
# Edit .env (leave AZURE_OPENAI_API_KEY empty to use Azure Entra ID via `az login`)

# 2. (Optional) Download Smart-Turn v3.2 CoreML acoustic endpointing model (~8 MB)
./scripts/fetch_smart_turn_model.sh

# 3. Build and sign the native macOS .app bundle (installs to ~/Applications/Copilot Skydive.app)
./scripts/build_swift_app.sh

# 4. Launch
open ~/Applications/"Copilot Skydive.app"
```

- Press **`⌥⇧Space`** (configurable via `SKYDIVE_VOICE_HOTKEY`, powered by `CGEventTap` with Carbon fallback) from any app to toggle voice listening, or use the floating composer pill / menu bar icon to send text prompts.
- Pass a custom path to `./scripts/build_swift_app.sh /path/to/CopilotSkydive.app` (with optional `SKYDIVE_SKIP_LSREGISTER=1`) to build without overwriting `~/Applications/Copilot Skydive.app`.
- Icon packaging in `scripts/build_swift_app.sh` uses macOS-native `sips`, `iconutil`, and `xcrun actool` directly against `assets/brand_icon.png` and `assets/brand_mark.png`, and automatically bundles `~/.copilot-skydive/models/smart_turn.mlmodelc` when present.

## Pipeline & Configuration

Copilot Skydive runs a single streamlined **`terra-direct` + `Skydive-Wire v1`** pipeline:

- **Voice capture & acoustic endpointing**: capture-only `AudioCaptureEngine` + `AzureTranscriptionClient` (`mai-transcribe-2-streaming` over Voice Live v1, auto-language detection by default) paired with local on-device **Smart-Turn v3.2 CoreML** (`SmartTurnDetector`) for natural pause vs. end-of-turn detection.
- **Vision & reasoning**: `TerraResponsesClient` (`gpt-6.1-terra` over Azure `/openai/v1/responses` SSE with `store: true` + `previous_response_id` delta chaining, two-tier `1024px/q65` default and `1600px/q82` escalation / ROI `zoom`, and dynamic reasoning effort via `SKYDIVE_TERRA_REASONING_EFFORT`).
- **Command execution**: `Skydive-Wire v1` line-streaming DSL (`SkydiveWire`) dispatches commands line-by-line during token streaming and returns settled post-action screenshots with optional red crosshair self-calibration (`SKYDIVE_POINTER_MARKER=1`).

Key runtime environment variables (see `.env.example` for the full list):

- `AZURE_OPENAI_ENDPOINT` / `AZURE_OPENAI_API_KEY`: Azure OpenAI endpoint and optional API key (falls back to Entra ID via `az login` when blank).
- `SKYDIVE_TERRA_MODEL`: `/openai/v1/responses` model name (default `gpt-6.1-terra`).
- `SKYDIVE_TERRA_REASONING_EFFORT`: base reasoning effort (`none|low|medium|high`, default `none` with automatic escalation on retries).
- `SKYDIVE_TRANSCRIPTION_MODEL` / `SKYDIVE_STT_LANG` / `SKYDIVE_TRANSCRIPTION_VAD`: streaming STT model, optional language override (unset = auto-detect), and endpointing mode (`client_energy|server_vad|azure_semantic_vad|manual`).
- `SKYDIVE_POINTER_MARKER=1`: annotates post-click/drag screenshots with a red crosshair for coordinate calibration.
- `SKYDIVE_VOICE_HOTKEY=opt+shift+space`: global summon hotkey (`⌥⇧Space`).

`.env` files are loaded in priority order (process environment overrides files): current working directory, parent directory, app bundle `Resources/.env`, `CopilotSkydiveProjectDir/.env`, and `~/Library/Application Support/CopilotSkydive/.env`.

## Architecture (`swift/`)

| Module (`swift/Sources/CopilotSkydive/`) | Responsibilities |
|---|---|
| `Agent/` | `AgentSession`, `TerraVoiceDirectTransport`, `TerraResponsesClient`, `RealtimeTransport`, `SkydiveWire` DSL parser/prompt, `TaskStateMachine`, `ToolSchemas`, `CoordinateResolver` |
| `Audio/` | Capture-only `AudioCaptureEngine`, `AzureTranscriptionClient` (streaming STT), `SmartTurnDetector` (CoreML acoustic endpointing), `GlassChimes` |
| `Capture/` & `Vision/` | Persistent ScreenCaptureKit stream (`ScreenCapture`), `PointerMarkerAnnotator`, `FrameMotionDetector`, `AdaptiveSettleTracker` |
| `Grounding/` | Local Accessibility tree inspection (`AXInspector`) and element coordinate/landing summaries |
| `Desktop/` | `DesktopActions` (CGEvent mouse/keyboard, Unicode input, focus restoration), `ActionGate` (forbidden-target & Secure Input safety fences), `Permissions` |
| `UI/` | Native AppKit + SwiftUI Liquid Glass floating composer pill, click-through `DesktopCanvasPanel` (cards, highlights, drawn shapes), `AgentCursorPanel`, `GlobalHotKeyManager` (`CGEventTap` + Carbon fallback), `MenuBarController`, `BrandMarkView` |
| `Storage/` & `Telemetry/` | Local SQLite3 task database (`TaskStore`), Markdown VFS memory (`VFSMemoryStore`), 6-clock JSONL telemetry (`TelemetryLogger`), automatic screen recording & HTML session replay (`SessionRecorder`, `SessionReportBuilder`) |
| `Eval/` & `Config/` | Isolated in-process scenario evaluation runner/grader/judge (`EvalRunner`, `EvalGrader`, `EvalJudge`), `.env` loader (`EnvConfig`), Azure Entra / API key authentication (`AuthProvider`) |

## Testing & Evaluations

Run the Swift unit test suite with warnings-as-errors:

```bash
cd swift && swift build --build-tests -Xswiftc -warnings-as-errors && swift test -Xswiftc -warnings-as-errors
```

Run the automated end-to-end scenario evaluation suite (`evals/core_cases.json`):

```bash
# Safe offline validation (no external API calls or app side effects)
./scripts/run_eval.sh --dry-run

# Run all core scenarios or filter by case ID (uses isolated temp DB/VFS automatically)
./scripts/run_eval.sh
./scripts/run_eval.sh --case screen-draw-red-circle --no-video
./scripts/run_eval.sh --build --case textedit-new-note --judge
```

## Repository Layout

```text
.
├── .env.example                 # Backend and runtime environment template
├── assets/                      # Master brand icon & UI mark PNGs
├── evals/
│   └── core_cases.json          # Automated scenario evaluation suite
├── scripts/
│   ├── build_swift_app.sh       # Pure macOS native Swift release build, icon/CoreML bundling & signing
│   ├── fetch_smart_turn_model.sh # Download & compile Smart-Turn v3.2 CoreML model
│   └── run_eval.sh              # Scenario evaluation runner wrapper
└── swift/
    ├── Package.swift            # SwiftPM manifest (macOS 15+, zero external deps)
    ├── Sources/CopilotSkydive/
    └── Tests/CopilotSkydiveTests/
```

