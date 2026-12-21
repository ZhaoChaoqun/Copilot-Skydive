#!/usr/bin/env bash
set -euo pipefail

# Downloads Smart-Turn v3.2 CoreML (BSD-2-Clause, converted from pipecat-ai/smart-turn-v3)
# into ~/.copilot-skydive/models/smart_turn.mlmodelc (kept outside git).
#
# Usage:
#   scripts/fetch_smart_turn_model.sh [--force] [target_models_dir]

REPO_ID="aufklarer/Smart-Turn-v3.2-CoreML"
BASE_URL="https://huggingface.co/${REPO_ID}/resolve/main"

FORCE=0
TARGET_MODELS_DIR=""
for arg in "$@"; do
    case "$arg" in
        --force|-f)
            FORCE=1
            ;;
        -h|--help)
            echo "Usage: $0 [--force] [target_models_dir]"
            echo "Default target_models_dir: \${SKYDIVE_MODELS_DIR:-\$HOME/.copilot-skydive/models}"
            exit 0
            ;;
        *)
            TARGET_MODELS_DIR="$arg"
            ;;
    esac
done

MODELS_DIR="${TARGET_MODELS_DIR:-${SKYDIVE_MODELS_DIR:-$HOME/.copilot-skydive/models}}"
MODEL_DIR="${MODELS_DIR}/smart_turn.mlmodelc"

# Expected SHA-256 digests for LFS binary assets in aufklarer/Smart-Turn-v3.2-CoreML (main).
WEIGHTS_SHA256="b6295316741a0149e1fcab7cdf030e1b9bfb0eef778207accee91a2a9703a39c"
COREMLDATA_SHA256="9245ac99889c9d738cba6c89da9e851fd16488bf8effbc15a109d06b401c9383"
ANALYTICS_SHA256="1646746d0029e78d26be065e62602d4f89e51013ec238b653adf7d7d21057f89"

FILES=(
    "smart_turn.mlmodelc/coremldata.bin"
    "smart_turn.mlmodelc/model.mil"
    "smart_turn.mlmodelc/analytics/coremldata.bin"
    "smart_turn.mlmodelc/weights/weight.bin"
    "config.json"
    "LICENSE"
)

sha256_of() {
    shasum -a 256 "$1" | awk '{print $1}'
}

verify_installed() {
    local root="$1"
    local mdir="${root}/smart_turn.mlmodelc"
    [[ -f "${mdir}/coremldata.bin" ]] || return 1
    [[ -f "${mdir}/model.mil" ]] || return 1
    [[ -f "${mdir}/analytics/coremldata.bin" ]] || return 1
    [[ -f "${mdir}/weights/weight.bin" ]] || return 1
    [[ -f "${root}/config.json" ]] || return 1
    [[ -f "${root}/LICENSE" ]] || return 1

    [[ "$(sha256_of "${mdir}/weights/weight.bin")" == "$WEIGHTS_SHA256" ]] || return 1
    [[ "$(sha256_of "${mdir}/coremldata.bin")" == "$COREMLDATA_SHA256" ]] || return 1
    [[ "$(sha256_of "${mdir}/analytics/coremldata.bin")" == "$ANALYTICS_SHA256" ]] || return 1
    return 0
}

if [[ "$FORCE" -eq 0 ]] && verify_installed "$MODELS_DIR"; then
    echo "Smart-Turn v3.2 CoreML already installed and verified at: ${MODEL_DIR}"
    exit 0
fi

curl_clean_env() {
    env -u SSL_CERT_FILE \
        -u CURL_CA_BUNDLE \
        -u HTTPS_PROXY \
        -u HTTP_PROXY \
        -u https_proxy \
        -u http_proxy \
        -u ALL_PROXY \
        -u all_proxy \
        /usr/bin/curl "$@"
}

download_with_curl() {
    local rel_path="$1"
    local dest="$2"
    local url="${BASE_URL}/${rel_path}"
    mkdir -p "$(dirname "$dest")"

    # Corporate Macs often configure SSL_CERT_FILE / HTTPS_PROXY for a local PyPI shim
    # (127.0.0.1:8899 / pypi-shim), which breaks macOS LibreSSL curl against huggingface.co.
    if [[ "${SSL_CERT_FILE:-}" == *"pypi-shim"* || "${HTTPS_PROXY:-}" == "http://127.0.0.1:8899" ]]; then
        if curl_clean_env -fSL --retry 3 --retry-delay 2 --connect-timeout 15 "$url" -o "$dest"; then
            return 0
        fi
    fi

    if curl -fSL --retry 3 --retry-delay 2 --connect-timeout 15 "$url" -o "$dest" 2>/dev/null; then
        return 0
    fi

    curl_clean_env -fSL --retry 3 --retry-delay 2 --connect-timeout 15 "$url" -o "$dest"
}

download_with_hf_hub() {
    local staging="$1"
    local py_bin
    py_bin="$(command -v python3 || true)"
    [[ -n "$py_bin" ]] || return 1
    "$py_bin" - "$REPO_ID" "$staging" <<'PY'
import sys
from huggingface_hub import snapshot_download

repo_id, local_dir = sys.argv[1], sys.argv[2]
snapshot_download(
    repo_id=repo_id,
    local_dir=local_dir,
    allow_patterns=["smart_turn.mlmodelc/**", "config.json", "LICENSE"],
)
PY
}

mkdir -p "$MODELS_DIR"
STAGING_DIR="$(mktemp -d "${MODELS_DIR}/.smart_turn_download.XXXXXX")"
cleanup() {
    rm -rf "$STAGING_DIR"
}
trap cleanup EXIT

echo "Fetching Smart-Turn v3.2 CoreML (${REPO_ID}) -> ${MODEL_DIR}"

CURL_OK=1
for rel in "${FILES[@]}"; do
    echo "  downloading ${rel} ..."
    if ! download_with_curl "$rel" "${STAGING_DIR}/${rel}"; then
        CURL_OK=0
        break
    fi
done

if [[ "$CURL_OK" -eq 0 ]]; then
    echo "Direct curl download failed; attempting huggingface_hub fallback..." >&2
    rm -rf "${STAGING_DIR:?}"/*
    if ! download_with_hf_hub "$STAGING_DIR"; then
        echo "ERROR: Failed to download ${REPO_ID} via both curl and huggingface_hub." >&2
        exit 1
    fi
fi

if ! verify_installed "$STAGING_DIR"; then
    echo "ERROR: Downloaded Smart-Turn v3.2 CoreML failed integrity verification (missing files or SHA-256 mismatch)." >&2
    exit 1
fi

rm -rf "$MODEL_DIR"
mv "${STAGING_DIR}/smart_turn.mlmodelc" "$MODEL_DIR"
mv "${STAGING_DIR}/config.json" "${MODELS_DIR}/config.json"
mv "${STAGING_DIR}/LICENSE" "${MODELS_DIR}/LICENSE"

echo "Installed and verified Smart-Turn v3.2 CoreML at: ${MODEL_DIR}"
du -sh "$MODEL_DIR"
