#!/usr/bin/env bash
set -euo pipefail

# Downloads CAM++ v2 CoreML speaker embedding models (converted by FluidInference from
# FunASR iic/speech_campplus_sv_zh-cn_16k-common) into ~/.copilot-skydive/models (kept outside git):
#   - CamPlusPreprocessor_v2.mlmodelc (FP32 / CPU: waveform [1, 400..960000] -> features [1, T, 80])
#   - CamPlusPlus_v2.mlmodelc         (FP32 / CPU+GPU: feats [1, 32..5998, 80] -> embedding [1, 192])
#
# Usage:
#   scripts/fetch_speaker_embedding_model.sh [--force] [target_models_dir]

REPO_ID="FluidInference/campplus-coreml"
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
PREPROCESSOR_SUBDIR="CamPlusPreprocessor_v2.mlmodelc"
EMBEDDER_SUBDIR="CamPlusPlus_v2.mlmodelc"
PREPROCESSOR_DIR="${MODELS_DIR}/${PREPROCESSOR_SUBDIR}"
EMBEDDER_DIR="${MODELS_DIR}/${EMBEDDER_SUBDIR}"

# Expected SHA-256 digests for verified assets in FluidInference/campplus-coreml (main, v2).
PREPROCESSOR_WEIGHTS_SHA256="24c77ee75e17819622b3a69eeaccd57c6f6f05b0f5747c807a6540f032d3f1fb"
PREPROCESSOR_COREMLDATA_SHA256="a455197a14ef8f53a4ef8bc10a0b255660c124618b0c256b8b158896c3bb0e3d"
PREPROCESSOR_ANALYTICS_SHA256="79a870e41d4cb1681d8a6d971f6df7958c06b7532ff5dfe7a6d554a5c18a775d"
PREPROCESSOR_MODEL_MIL_SHA256="5361a74b04fc56879ed8cc46dba654658d5b6e409b789c862e4edd5e223d453a"

EMBEDDER_WEIGHTS_SHA256="3e5bafbc3d3faa94aff8c72afd22ffae97ce31d87ce70c000585e055cd776c18"
EMBEDDER_COREMLDATA_SHA256="6412f16c728165dfbefce470359665ab94e3c0b7784d25febdd58faed035edab"
EMBEDDER_ANALYTICS_SHA256="d0c5e0bf34974549ebc42431a49122d5cc05222a750a864ae53b9d9f625e0d5a"
EMBEDDER_MODEL_MIL_SHA256="6f0506e4e7f01a0f8cf68bb9ba5f02f75ed2184b7d79c4264db3b1a734cb0e2a"

FILES=(
    "${PREPROCESSOR_SUBDIR}/coremldata.bin"
    "${PREPROCESSOR_SUBDIR}/model.mil"
    "${PREPROCESSOR_SUBDIR}/metadata.json"
    "${PREPROCESSOR_SUBDIR}/analytics/coremldata.bin"
    "${PREPROCESSOR_SUBDIR}/weights/weight.bin"
    "${EMBEDDER_SUBDIR}/coremldata.bin"
    "${EMBEDDER_SUBDIR}/model.mil"
    "${EMBEDDER_SUBDIR}/metadata.json"
    "${EMBEDDER_SUBDIR}/analytics/coremldata.bin"
    "${EMBEDDER_SUBDIR}/weights/weight.bin"
)

sha256_of() {
    shasum -a 256 "$1" | awk '{print $1}'
}

verify_model_bundle() {
    local mdir="$1"
    local weights_sha="$2"
    local coremldata_sha="$3"
    local analytics_sha="$4"
    local model_mil_sha="$5"

    [[ -f "${mdir}/coremldata.bin" ]] || return 1
    [[ -f "${mdir}/model.mil" ]] || return 1
    [[ -f "${mdir}/metadata.json" ]] || return 1
    [[ -f "${mdir}/analytics/coremldata.bin" ]] || return 1
    [[ -f "${mdir}/weights/weight.bin" ]] || return 1

    [[ "$(sha256_of "${mdir}/weights/weight.bin")" == "$weights_sha" ]] || return 1
    [[ "$(sha256_of "${mdir}/coremldata.bin")" == "$coremldata_sha" ]] || return 1
    [[ "$(sha256_of "${mdir}/analytics/coremldata.bin")" == "$analytics_sha" ]] || return 1
    [[ "$(sha256_of "${mdir}/model.mil")" == "$model_mil_sha" ]] || return 1
    return 0
}

verify_installed() {
    local root="$1"
    verify_model_bundle \
        "${root}/${PREPROCESSOR_SUBDIR}" \
        "$PREPROCESSOR_WEIGHTS_SHA256" \
        "$PREPROCESSOR_COREMLDATA_SHA256" \
        "$PREPROCESSOR_ANALYTICS_SHA256" \
        "$PREPROCESSOR_MODEL_MIL_SHA256" || return 1

    verify_model_bundle \
        "${root}/${EMBEDDER_SUBDIR}" \
        "$EMBEDDER_WEIGHTS_SHA256" \
        "$EMBEDDER_COREMLDATA_SHA256" \
        "$EMBEDDER_ANALYTICS_SHA256" \
        "$EMBEDDER_MODEL_MIL_SHA256" || return 1

    return 0
}

if [[ "$FORCE" -eq 0 ]] && verify_installed "$MODELS_DIR"; then
    echo "CAM++ v2 CoreML speaker embedding models already installed and verified at: ${MODELS_DIR}"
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
    allow_patterns=[
        "CamPlusPreprocessor_v2.mlmodelc/**",
        "CamPlusPlus_v2.mlmodelc/**",
    ],
)
PY
}

mkdir -p "$MODELS_DIR"
STAGING_DIR="$(mktemp -d "${MODELS_DIR}/.campplus_v2_download.XXXXXX")"
cleanup() {
    rm -rf "$STAGING_DIR"
}
trap cleanup EXIT

echo "Fetching CAM++ v2 CoreML speaker embedding models (${REPO_ID}) -> ${MODELS_DIR}"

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
    echo "ERROR: Downloaded CAM++ v2 CoreML models failed integrity verification (missing files or SHA-256 mismatch)." >&2
    exit 1
fi

chmod -R a+rX "${STAGING_DIR}/${PREPROCESSOR_SUBDIR}" "${STAGING_DIR}/${EMBEDDER_SUBDIR}"

rm -rf "$PREPROCESSOR_DIR" "$EMBEDDER_DIR"
mv "${STAGING_DIR}/${PREPROCESSOR_SUBDIR}" "$PREPROCESSOR_DIR"
mv "${STAGING_DIR}/${EMBEDDER_SUBDIR}" "$EMBEDDER_DIR"

echo "Installed and verified CAM++ v2 CoreML speaker embedding models at: ${MODELS_DIR}"
du -sh "$PREPROCESSOR_DIR" "$EMBEDDER_DIR"
