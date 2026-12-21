# Copilot Skydive

A pure native Swift macOS 15+ voice-and-vision computer-use copilot: **full-duplex voice / text input → low-latency multimodal reasoning → local AX + Vision grounding → CGEvent execution → Liquid Glass overlay**.

Built as a single self-contained SwiftPM executable (`swift/`) with zero external Swift dependencies and zero Python runtime.

## Requirements

- **macOS 15.0+** (Apple Silicon recommended)
- **Swift 6 / Xcode 16+** toolchain (`swift build`, `swift test`, `sips`, `iconutil`, optional `xcrun actool`)
- macOS Privacy & Security grants for `Copilot Skydive.app`:
  - **Screen Recording** (ScreenCaptureKit capture)
  - **Accessibility** (AX tree inspection & CGEvent input injection)
  - **Microphone** (real-time voice input)
  - **Automation / Apple Events** (app activation and desktop actions)

## Quick Start

```bash
# 1. Configure credentials and backend
cp .env.example .env
# Edit .env (leave API key empty to use Azure Entra ID via `az login`)

# 2. Build and sign the native macOS .app bundle (installs to ~/Applications/Copilot Skydive.app)
./scripts/build_swift_app.sh

# 3. Launch
open ~/Applications/"Copilot Skydive.app"
```

- Press **`⌥⇧Space`** (configurable via `SKYDIVE_VOICE_HOTKEY`) from any app to toggle voice listening, or use the floating composer pill / menu bar icon to send text prompts.
- Pass a custom path to `./scripts/build_swift_app.sh /path/to/CopilotSkydive.app` (with optional `SKYDIVE_SKIP_LSREGISTER=1`) to build without overwriting `~/Applications/Copilot Skydive.app`.
- Icon packaging in `scripts/build_swift_app.sh` uses macOS-native `sips`, `iconutil`, and `xcrun actool` directly against `assets/brand_icon.png` and `assets/brand_mark.png`.

## Backends & Command Protocol

Copilot Skydive supports multiple multimodal backends via `SKYDIVE_BACKEND`:

| Backend (`SKYDIVE_BACKEND`) | Transport & Pipeline |
|---|---|
| `responses-direct` *(aliases: `responses`, `azure-responses`, `responses-direct`)* | Ultra-low-latency direct path: standalone streaming STT (`AzureTranscriptionClient`) + Azure `/openai/v1/responses` SSE (`ResponsesClient`), defaulting to **Skydive-Wire** v1 line-streaming DSL (`SKYDIVE_COMMAND_PROTOCOL=wire`) with sliding screenshot cache (`SKYDIVE_RESPONSES_MAX_SCREENSHOTS`) and dynamic reasoning effort (`SKYDIVE_RESPONSES_REASONING_EFFORT`). |
| `voicelive` *(default)* | Azure Voice Live / OpenAI Realtime WebSocket (`RealtimeClient`). |
| `gptlive` | Azure Foundry native GPT Live (`GptLiveClient`). |

Key protocol & runtime options (see `.env.example` for the full list):

- `SKYDIVE_COMMAND_PROTOCOL`: `wire` (Skydive-Wire v1 line-streaming DSL; default on `responses-direct`) or `function_call` (default on Realtime backends).
- `SKYDIVE_FAST_PATH=1`: local zero-model fast path (`FastPathCommandRouter`) for simple commands such as scroll, undo, tab switch, or refresh.
- `SKYDIVE_OUTPUT_AUDIO=0`: silent text/visual copilot mode by default (`1` enables server TTS playback).
- `SKYDIVE_POINTER_MARKER=1`: annotates post-click/drag screenshots with a red crosshair for self-calibration.
- `SKYDIVE_VOICE_HOTKEY=opt+shift+space`: global Carbon summon hotkey (`⌥⇧Space`).

`.env` files are loaded in priority order (process environment overrides files): current working directory, parent directory, app bundle `Resources/.env`, `CopilotSkydiveProjectDir/.env`, and `~/Library/Application Support/CopilotSkydive/.env`.

## Architecture (`swift/`)

| Module (`swift/Sources/CopilotSkydive/`) | Responsibilities |
|---|---|
| `Agent/` | `AgentSession`, `ResponsesVoiceDirectTransport`, `ResponsesClient`, `RealtimeClient`, `GptLiveClient`, `SkydiveWire` DSL parser/encoder, `FastPathCommandRouter`, `TaskStateMachine`, `ToolSchemas` |
| `Audio/` | Full-duplex VPIO hardware-AEC `AudioEngine`, `AzureTranscriptionClient`, `PCMPlaybackQueue`, `GlassChimes` |
| `Capture/` & `Vision/` | Persistent ScreenCaptureKit stream (`ScreenCapture`), Apple `VisionOCR`, `PointerMarkerAnnotator`, 4-layer `TieredVisionPipeline` (`FrameMotionDetector`, `VisionBudgetController`, `PriorityTransportQueue`) |
| `Grounding/` | Local Accessibility tree (`AXInspector`) + Apple Vision OCR matching (`ElementGrounder`) with optional cloud VLM fallback (`CloudGrounder`) |
| `Desktop/` | `DesktopActions` (CGEvent mouse/keyboard, Unicode paste, focus restoration), `ActionGate` (forbidden-target & Secure Input safety fences), `Permissions` |
| `UI/` | Native AppKit + SwiftUI + Metal Liquid Glass floating composer pill, click-through `DesktopCanvasPanel`, `SubmittedInkOverlay`, `AgentCursorPanel`, `MenuBarController`, `BrandMarkView` |
| `Storage/` & `Telemetry/` | Local SQLite3 task & memory database (`TaskStore`), 6-clock JSONL telemetry (`TelemetryLogger`), automatic screen recording and HTML session replay (`SessionRecorder`, `SessionReportBuilder`) |
| `Eval/` & `Config/` | In-process scenario evaluation runner/grader/judge (`EvalRunner`, `EvalGrader`, `EvalJudge`), `.env` loader (`EnvConfig`), Azure Entra / API key authentication (`AuthProvider`) |

## Testing & Evaluations

Run the Swift unit test suite:

```bash
cd swift && swift test
```

Run the automated end-to-end scenario evaluation suite (`evals/core_cases.json`):

```bash
# Safe offline validation (no external API calls or app side effects)
./scripts/run_eval.sh --dry-run

# Run all core scenarios or filter by case ID
./scripts/run_eval.sh
./scripts/run_eval.sh --case screen-draw-red-circle --no-video
./scripts/run_eval.sh --build --case textedit-new-note --judge
```

## Repository Layout

```text
.
├── .env.example               # Backend and runtime environment template
├── assets/                    # Master brand icon & UI mark PNGs
├── evals/
│   └── core_cases.json        # Automated scenario evaluation suite
├── scripts/
│   ├── build_swift_app.sh     # Pure macOS native Swift release build, icon packaging, and signing
│   └── run_eval.sh            # Scenario evaluation runner wrapper
└── swift/
    ├── Package.swift          # SwiftPM manifest (macOS 15+, zero external deps)
    ├── Sources/CopilotSkydive/
    └── Tests/CopilotSkydiveTests/
```

