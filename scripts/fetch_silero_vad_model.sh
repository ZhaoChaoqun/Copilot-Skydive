#!/usr/bin/env bash
set -euo pipefail

# Downloads Silero VAD Unified v6.0.0 CoreML (MIT License, 32ms streaming 16kHz model
# with 64-sample context + LSTM hidden/cell state, converted by FluidInference from
# snakers4/silero-vad) into ~/.copilot-skydive/models/silero_vad.mlmodelc (kept outside git).
#
# Usage:
#   scripts/fetch_silero_vad_model.sh [--force] [target_models_dir]

REPO_ID="FluidInference/silero-vad-coreml"
REMOTE_SUBDIR="silero-vad-unified-v6.0.0.mlmodelc"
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
MODEL_DIR="${MODELS_DIR}/silero_vad.mlmodelc"

# Expected SHA-256 digests for LFS binary assets in FluidInference/silero-vad-coreml (main).
WEIGHTS_SHA256="853cf34740d3f5061f977ebe2976f7c921b064261c9c4753b3a1196f2dba42b4"
COREMLDATA_SHA256="f460dcdf796b19c04bc38ab6e69601831f634e5e74d499487f0c8fe17ca12f0f"
ANALYTICS_SHA256="2141be60ea0adf7acb1232fbcfaffb2be308ae02e6672d3762aedf36611ea9fd"

FILES=(
    "coremldata.bin"
    "metadata.json"
    "model.mil"
    "analytics/coremldata.bin"
    "weights/weight.bin"
)

sha256_of() {
    shasum -a 256 "$1" | awk '{print $1}'
}

verify_installed() {
    local mdir="$1"
    [[ -f "${mdir}/coremldata.bin" ]] || return 1
    [[ -f "${mdir}/metadata.json" ]] || return 1
    [[ -f "${mdir}/model.mil" ]] || return 1
    [[ -f "${mdir}/analytics/coremldata.bin" ]] || return 1
    [[ -f "${mdir}/weights/weight.bin" ]] || return 1

    [[ "$(sha256_of "${mdir}/weights/weight.bin")" == "$WEIGHTS_SHA256" ]] || return 1
    [[ "$(sha256_of "${mdir}/coremldata.bin")" == "$COREMLDATA_SHA256" ]] || return 1
    [[ "$(sha256_of "${mdir}/analytics/coremldata.bin")" == "$ANALYTICS_SHA256" ]] || return 1
    return 0
}

if [[ "$FORCE" -eq 0 ]] && verify_installed "$MODEL_DIR"; then
    echo "Silero VAD CoreML already installed and verified at: ${MODEL_DIR}"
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
    local url="${BASE_URL}/${REMOTE_SUBDIR}/${rel_path}"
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

mkdir -p "$MODELS_DIR"
STAGING_DIR="$(mktemp -d "${MODELS_DIR}/.silero_vad_download.XXXXXX")"
cleanup() {
    rm -rf "$STAGING_DIR"
}
trap cleanup EXIT

echo "Fetching Silero VAD CoreML (${REPO_ID}/${REMOTE_SUBDIR}) -> ${MODEL_DIR}"

for rel in "${FILES[@]}"; do
    echo "  downloading ${rel} ..."
    download_with_curl "$rel" "${STAGING_DIR}/${rel}"
done

if ! verify_installed "$STAGING_DIR"; then
    echo "ERROR: Downloaded Silero VAD CoreML failed SHA-256 verification." >&2
    exit 1
fi

chmod -R a+rX "$STAGING_DIR"
rm -rf "$MODEL_DIR"
mv "$STAGING_DIR" "$MODEL_DIR"
echo "Silero VAD CoreML installed and verified at: ${MODEL_DIR}"
