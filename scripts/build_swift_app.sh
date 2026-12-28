#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SWIFT_DIR="$PROJECT_DIR/swift"
APP_NAME="Copilot Skydive"
APP_DIR="${1:-$HOME/Applications/${APP_NAME}.app}"
CONTENTS="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RES_DIR="$CONTENTS/Resources"
BUNDLE_ID="com.copilot.skydive"

echo "Building pure native Swift ${APP_DIR} -> ${PROJECT_DIR}"

# 1. Build Release Mach-O binary via SwiftPM (zero Python runtime, zero external Swift deps)
swift build --package-path "$SWIFT_DIR" -c release --product CopilotSkydive
SWIFT_BIN_DIR="$(swift build --package-path "$SWIFT_DIR" -c release --show-bin-path)"
SWIFT_BIN="$SWIFT_BIN_DIR/CopilotSkydive"
if [[ ! -x "$SWIFT_BIN" ]]; then
    echo "ERROR: Compiled binary not found at $SWIFT_BIN" >&2
    exit 1
fi

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RES_DIR"
cp "$SWIFT_BIN" "$MACOS_DIR/CopilotSkydive"
chmod +x "$MACOS_DIR/CopilotSkydive"

# Copy SwiftPM resource bundles (e.g. CopilotSkydive_CopilotSkydive.bundle) into Contents/Resources
for res_bundle in "$SWIFT_BIN_DIR"/*.bundle; do
    if [[ -d "$res_bundle" ]]; then
        cp -R "$res_bundle" "$RES_DIR/"
    fi
done

# 2. Package BrandIcon.png, AppIcon.icns, and Assets.car using macOS native tools only (sips + iconutil + actool)
ICON_TMP_DIR=""
cleanup_icon_tmp() {
    if [[ -n "$ICON_TMP_DIR" && -d "$ICON_TMP_DIR" ]]; then
        rm -rf "$ICON_TMP_DIR"
    fi
}
trap cleanup_icon_tmp EXIT

# A full-color app tile cannot double as a monochrome status item (or vice versa).
BRAND_MARK_SRC="$PROJECT_DIR/assets/brand_mark.png"
if [[ -f "$BRAND_MARK_SRC" ]]; then
    cp "$BRAND_MARK_SRC" "$RES_DIR/BrandIcon.png"
fi

BRAND_ICON_SRC="$PROJECT_DIR/assets/brand_icon.png"
if [[ -f "$BRAND_ICON_SRC" ]]; then
    ICON_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/skydive-icon.XXXXXX")"
    SCALED_DIR="$ICON_TMP_DIR/scaled"
    ICONSET_DIR="$ICON_TMP_DIR/AppIcon.iconset"
    XCASSETS_DIR="$ICON_TMP_DIR/BrandAppIcon.xcassets"
    APPICONSET_DIR="$XCASSETS_DIR/AppIcon.appiconset"
    mkdir -p "$SCALED_DIR" "$ICONSET_DIR" "$APPICONSET_DIR"

    for px in 16 32 64 128 256 512 1024; do
        sips -z "$px" "$px" "$BRAND_ICON_SRC" --out "$SCALED_DIR/${px}.png" >/dev/null
    done

    for base in 16 32 128 256 512; do
        px2=$((base * 2))
        cp "$SCALED_DIR/${base}.png" "$ICONSET_DIR/icon_${base}x${base}.png"
        cp "$SCALED_DIR/${px2}.png" "$ICONSET_DIR/icon_${base}x${base}@2x.png"
        cp "$SCALED_DIR/${base}.png" "$APPICONSET_DIR/icon_${base}x${base}@1x.png"
        cp "$SCALED_DIR/${px2}.png" "$APPICONSET_DIR/icon_${base}x${base}@2x.png"
    done

    iconutil -c icns "$ICONSET_DIR" -o "$RES_DIR/AppIcon.icns"

    cat > "$XCASSETS_DIR/Contents.json" <<'JSON'
{
  "info": {
    "author": "xcode",
    "version": 1
  }
}
JSON

    cat > "$APPICONSET_DIR/Contents.json" <<'JSON'
{
  "images": [
    { "filename": "icon_16x16@1x.png",   "idiom": "mac", "scale": "1x", "size": "16x16" },
    { "filename": "icon_16x16@2x.png",   "idiom": "mac", "scale": "2x", "size": "16x16" },
    { "filename": "icon_32x32@1x.png",   "idiom": "mac", "scale": "1x", "size": "32x32" },
    { "filename": "icon_32x32@2x.png",   "idiom": "mac", "scale": "2x", "size": "32x32" },
    { "filename": "icon_128x128@1x.png", "idiom": "mac", "scale": "1x", "size": "128x128" },
    { "filename": "icon_128x128@2x.png", "idiom": "mac", "scale": "2x", "size": "128x128" },
    { "filename": "icon_256x256@1x.png", "idiom": "mac", "scale": "1x", "size": "256x256" },
    { "filename": "icon_256x256@2x.png", "idiom": "mac", "scale": "2x", "size": "256x256" },
    { "filename": "icon_512x512@1x.png", "idiom": "mac", "scale": "1x", "size": "512x512" },
    { "filename": "icon_512x512@2x.png", "idiom": "mac", "scale": "2x", "size": "512x512" }
  ],
  "info": {
    "author": "xcode",
    "version": 1
  }
}
JSON

    ACTOOL_BIN="$(xcrun --find actool 2>/dev/null || true)"
    if [[ -z "$ACTOOL_BIN" && -x "/Applications/Xcode.app/Contents/Developer/usr/bin/actool" ]]; then
        ACTOOL_BIN="/Applications/Xcode.app/Contents/Developer/usr/bin/actool"
    fi
    if [[ -n "$ACTOOL_BIN" ]]; then
        "$ACTOOL_BIN" \
            --compile "$RES_DIR" \
            --platform macosx \
            --minimum-deployment-target 15.0 \
            --app-icon AppIcon \
            --output-partial-info-plist "$ICON_TMP_DIR/partial.plist" \
            "$XCASSETS_DIR" >/dev/null 2>&1 || echo "WARNING: actool failed; keeping AppIcon.icns fallback" >&2
    fi
fi

# 2b. Bundle cached Smart-Turn v3.2 CoreML model when present (kept outside git)
SMART_TURN_SRC="${SKYDIVE_SMART_TURN_MODEL_PATH:-$HOME/.copilot-skydive/models/smart_turn.mlmodelc}"
if [[ -d "$SMART_TURN_SRC" && -f "$SMART_TURN_SRC/coremldata.bin" && -f "$SMART_TURN_SRC/weights/weight.bin" ]]; then
    echo "Bundling Smart-Turn v3.2 CoreML model -> $RES_DIR/smart_turn.mlmodelc"
    cp -R "$SMART_TURN_SRC" "$RES_DIR/smart_turn.mlmodelc"
else
    echo "Note: Smart-Turn CoreML model not cached at $SMART_TURN_SRC (run scripts/fetch_smart_turn_model.sh to enable local acoustic turn-taking)."
fi

# 2c. Bundle cached Silero VAD CoreML model when present (kept outside git)
SILERO_VAD_SRC="${SKYDIVE_SILERO_VAD_MODEL_PATH:-$HOME/.copilot-skydive/models/silero_vad.mlmodelc}"
if [[ -d "$SILERO_VAD_SRC" && -f "$SILERO_VAD_SRC/coremldata.bin" && -f "$SILERO_VAD_SRC/weights/weight.bin" ]]; then
    echo "Bundling Silero VAD CoreML model -> $RES_DIR/silero_vad.mlmodelc"
    cp -R "$SILERO_VAD_SRC" "$RES_DIR/silero_vad.mlmodelc"
else
    echo "Note: Silero VAD CoreML model not cached at $SILERO_VAD_SRC (run scripts/fetch_silero_vad_model.sh to enable neural local VAD)."
fi

# 2d. Bundle cached CAM++ v2 CoreML speaker embedding models when present (kept outside git)
SPEAKER_MODELS_ROOT="${SKYDIVE_SPEAKER_EMBEDDING_MODELS_DIR:-${SKYDIVE_MODELS_DIR:-$HOME/.copilot-skydive/models}}"
CAMPPLUS_PREP_SRC="${SPEAKER_MODELS_ROOT}/CamPlusPreprocessor_v2.mlmodelc"
CAMPPLUS_EMBED_SRC="${SPEAKER_MODELS_ROOT}/CamPlusPlus_v2.mlmodelc"
if [[ -d "$CAMPPLUS_PREP_SRC" && -f "$CAMPPLUS_PREP_SRC/coremldata.bin" && -f "$CAMPPLUS_PREP_SRC/weights/weight.bin" \
   && -d "$CAMPPLUS_EMBED_SRC" && -f "$CAMPPLUS_EMBED_SRC/coremldata.bin" && -f "$CAMPPLUS_EMBED_SRC/weights/weight.bin" ]]; then
    echo "Bundling CAM++ v2 CoreML speaker embedding models -> $RES_DIR"
    cp -R "$CAMPPLUS_PREP_SRC" "$RES_DIR/CamPlusPreprocessor_v2.mlmodelc"
    cp -R "$CAMPPLUS_EMBED_SRC" "$RES_DIR/CamPlusPlus_v2.mlmodelc"
else
    echo "Note: CAM++ v2 CoreML models not cached under $SPEAKER_MODELS_ROOT (run scripts/fetch_speaker_embedding_model.sh to enable on-device speaker embeddings)."
fi

# 3. Info.plist with TCC usage descriptions, Dock icon support & project .env hint
cat > "$CONTENTS/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleExecutable</key>
    <string>CopilotSkydive</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIconName</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.2.0</string>
    <key>CFBundleVersion</key>
    <string>2</string>
    <key>CopilotSkydiveProjectDir</key>
    <string>${PROJECT_DIR}</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Copilot Skydive 需要访问麦克风以接收您的实时语音指令。</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>Copilot Skydive 需要屏幕录制权限以理解当前屏幕内容。</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>Copilot Skydive 需要控制其他应用以协助执行桌面操作。</string>
</dict>
</plist>
EOF

# 4. Sign with a stable identity (preserving macOS TCC Accessibility grants across rebuilds) & register
select_sign_identity() {
    if [[ -n "${SKYDIVE_SIGN_IDENTITY:-}" ]]; then
        printf '%s\n' "$SKYDIVE_SIGN_IDENTITY"
        return 0
    fi
    local identities=""
    identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    local chosen_line=""
    chosen_line="$(printf '%s\n' "$identities" | grep -E '"Apple Development:' | head -n 1 || true)"
    if [[ -z "$chosen_line" ]]; then
        chosen_line="$(printf '%s\n' "$identities" | grep -E '"Apple Development:' | head -n 1 || true)"
    fi
    if [[ -n "$chosen_line" ]]; then
        local name=""
        name="$(printf '%s\n' "$chosen_line" | sed -nE 's/^[[:space:]]*[0-9]+\)[[:space:]]+[0-9A-Fa-f]{40}[[:space:]]+"([^"]+)".*/\1/p')"
        if [[ -n "$name" ]]; then
            local count=""
            count="$(printf '%s\n' "$identities" | grep -Fc "\"$name\"" || true)"
            if [[ "$count" -gt 1 ]]; then
                printf '%s\n' "$chosen_line" | sed -nE 's/^[[:space:]]*[0-9]+\)[[:space:]]+([0-9A-Fa-f]{40})[[:space:]].*/\1/p'
            else
                printf '%s\n' "$name"
            fi
            return 0
        fi
    fi
    printf '%s\n' "-"
}

SIGN_ID="$(select_sign_identity)"
codesign --force --deep --sign "$SIGN_ID" "$APP_DIR"
codesign -dvvv "$APP_DIR" 2>&1 | grep -E '^(Identifier|Format|Authority|TeamIdentifier|Signature|CDHash)=' || true

if [[ "${SKYDIVE_SKIP_LSREGISTER:-0}" != "1" ]]; then
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_DIR" || true
fi

echo "Built pure native Swift app successfully: $APP_DIR"
ls -lh "$MACOS_DIR/CopilotSkydive"
