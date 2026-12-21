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
SWIFT_BIN="$(swift build --package-path "$SWIFT_DIR" -c release --show-bin-path)/CopilotSkydive"
if [[ ! -x "$SWIFT_BIN" ]]; then
    echo "ERROR: Compiled binary not found at $SWIFT_BIN" >&2
    exit 1
fi

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RES_DIR"
cp "$SWIFT_BIN" "$MACOS_DIR/CopilotSkydive"
chmod +x "$MACOS_DIR/CopilotSkydive"

# 2. Generate macOS AppIcon (Assets.car + AppIcon.icns) and bundle BrandIcon.png for unified UI badges
PYTHON_BIN="${SKYDIVE_PYTHON:-$PROJECT_DIR/.venv/bin/python}"
if [[ ! -x "$PYTHON_BIN" ]] || ! "$PYTHON_BIN" -c "import PIL" 2>/dev/null; then
    PYTHON_BIN="$(command -v python3 || true)"
fi
if [[ -n "$PYTHON_BIN" && -f "$PROJECT_DIR/assets/brand_icon_source.jpeg" && -f "$PROJECT_DIR/scripts/import_brand_icon.py" ]]; then
    "$PYTHON_BIN" "$PROJECT_DIR/scripts/import_brand_icon.py" \
        "$PROJECT_DIR/assets/brand_icon_source.jpeg" \
        --out-png "$PROJECT_DIR/assets/brand_icon.png" \
        --out-mark-png "$RES_DIR/BrandIcon.png" \
        --icns "$RES_DIR/AppIcon.icns" \
        --assets-dir "$RES_DIR"
    cp "$RES_DIR/BrandIcon.png" "$PROJECT_DIR/assets/brand_mark.png"
elif [[ -n "$PYTHON_BIN" && -f "$PROJECT_DIR/assets/brand_icon.png" && -f "$PROJECT_DIR/scripts/import_brand_icon.py" ]]; then
    "$PYTHON_BIN" "$PROJECT_DIR/scripts/import_brand_icon.py" \
        "$PROJECT_DIR/assets/brand_icon.png" \
        --out-mark-png "$RES_DIR/BrandIcon.png" \
        --icns "$RES_DIR/AppIcon.icns" \
        --assets-dir "$RES_DIR"
elif [[ -n "$PYTHON_BIN" && -f "$PROJECT_DIR/scripts/generate_icon.py" ]]; then
    "$PYTHON_BIN" "$PROJECT_DIR/scripts/generate_icon.py" "$RES_DIR/AppIcon.icns" --assets-dir "$RES_DIR" || true
fi

# 2b. Bundle cached Smart-Turn v3.2 CoreML model when present (kept outside git)
SMART_TURN_SRC="${SKYDIVE_SMART_TURN_MODEL_PATH:-$HOME/.copilot-skydive/models/smart_turn.mlmodelc}"
if [[ -d "$SMART_TURN_SRC" && -f "$SMART_TURN_SRC/coremldata.bin" && -f "$SMART_TURN_SRC/weights/weight.bin" ]]; then
    echo "Bundling Smart-Turn v3.2 CoreML model -> $RES_DIR/smart_turn.mlmodelc"
    cp -R "$SMART_TURN_SRC" "$RES_DIR/smart_turn.mlmodelc"
else
    echo "Note: Smart-Turn CoreML model not cached at $SMART_TURN_SRC (run scripts/fetch_smart_turn_model.sh to enable local acoustic turn-taking)."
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
    chosen_line="$(printf '%s\n' "$identities" | grep -E '"Apple Development: Chaoqun Zhao' | head -n 1 || true)"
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
