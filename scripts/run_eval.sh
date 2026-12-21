#!/usr/bin/env bash
set -euo pipefail

# Run Copilot Skydive automated scenario evaluations.
#
# Usage:
#   ./scripts/run_eval.sh                           # Run all cases in evals/core_cases.json
#   ./scripts/run_eval.sh --case screen-draw-red-circle
#   ./scripts/run_eval.sh --case teams-calendar-thursday --no-video --judge
#   ./scripts/run_eval.sh --dry-run                 # Safe offline validation (no API/apps/messages)
#   ./scripts/run_eval.sh --build --case textedit-new-note

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

SUITE_PATH="$REPO_ROOT/evals/core_cases.json"
OUT_DIR=""
CASES=()
NO_VIDEO=0
JUDGE=0
DRY_RUN=0
REBUILD=0
CUSTOM_BIN=""

usage() {
  cat <<'EOF'
Usage: ./scripts/run_eval.sh [options]

Options:
  --suite <path>     Path to eval suite JSON (default: evals/core_cases.json)
  --case <id>        Run only matching case ID (repeatable or comma-separated)
  --out <dir>        Output directory (default: ~/Desktop/copilot-skydive-evals/run-<timestamp>/)
  --no-video         Disable per-case screencapture video recording
  --judge            Enable multimodal VLM judge (gracefully skips if unconfigured)
  --dry-run          Run offline validation without calling external APIs or apps
  --build            Rebuild & re-sign ~/Applications/Copilot Skydive.app before running
  --bin <path>       Explicit path to CopilotSkydive binary
  -h, --help         Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --suite)
      SUITE_PATH="$2"
      shift 2
      ;;
    --case)
      CASES+=("$2")
      shift 2
      ;;
    --out|--eval-out)
      OUT_DIR="$2"
      shift 2
      ;;
    --no-video)
      NO_VIDEO=1
      shift
      ;;
    --judge)
      JUDGE=1
      shift
      ;;
    --dry-run|--eval-dry-run)
      DRY_RUN=1
      shift
      ;;
    --build)
      REBUILD=1
      shift
      ;;
    --bin)
      CUSTOM_BIN="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ "$REBUILD" -eq 1 ]]; then
  echo "Rebuilding signed Copilot Skydive.app..."
  "$REPO_ROOT/scripts/build_swift_app.sh"
fi

if [[ -n "$CUSTOM_BIN" ]]; then
  BIN="$CUSTOM_BIN"
elif [[ -x "$HOME/Applications/Copilot Skydive.app/Contents/MacOS/CopilotSkydive" ]]; then
  # Prefer the signed .app binary so macOS Accessibility & Screen Recording TCC grants apply.
  BIN="$HOME/Applications/Copilot Skydive.app/Contents/MacOS/CopilotSkydive"
elif [[ -x "$REPO_ROOT/swift/.build/release/CopilotSkydive" ]]; then
  BIN="$REPO_ROOT/swift/.build/release/CopilotSkydive"
elif [[ -x "$REPO_ROOT/swift/.build/debug/CopilotSkydive" ]]; then
  BIN="$REPO_ROOT/swift/.build/debug/CopilotSkydive"
else
  echo "CopilotSkydive binary not found. Building signed app first..."
  "$REPO_ROOT/scripts/build_swift_app.sh"
  BIN="$HOME/Applications/Copilot Skydive.app/Contents/MacOS/CopilotSkydive"
fi

if [[ ! -x "$BIN" ]]; then
  echo "Error: Binary is not executable: $BIN" >&2
  exit 1
fi

ARGS=("--eval" "$SUITE_PATH")
if [[ -n "$OUT_DIR" ]]; then
  ARGS+=("--eval-out" "$OUT_DIR")
fi
for c in "${CASES[@]+"${CASES[@]}"}"; do
  ARGS+=("--case" "$c")
done
if [[ "$NO_VIDEO" -eq 1 ]]; then
  ARGS+=("--no-video")
fi
if [[ "$JUDGE" -eq 1 ]]; then
  ARGS+=("--judge")
fi
if [[ "$DRY_RUN" -eq 1 ]]; then
  ARGS+=("--eval-dry-run")
fi

echo "Launching: $BIN ${ARGS[*]}"
exec "$BIN" "${ARGS[@]}"
