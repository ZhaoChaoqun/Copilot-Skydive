#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_NAME="Copilot Skydive"
VERSION="${SKYDIVE_VERSION:-0.2.0}"
OUT_DIR="${1:-$PROJECT_DIR/dist}"
DMG_NAME="Copilot-Skydive-${VERSION}-beta.dmg"
DMG_PATH="${OUT_DIR%/}/${DMG_NAME}"

STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/skydive-beta-dmg.XXXXXX")"
cleanup() {
    if [[ -n "${STAGE_DIR:-}" && -d "$STAGE_DIR" ]]; then
        rm -rf "$STAGE_DIR"
    fi
}
trap cleanup EXIT

mkdir -p "$OUT_DIR"
STAGE_APP="$STAGE_DIR/${APP_NAME}.app"

echo "Building distribution app bundle into staging directory..."
SKYDIVE_DISTRIBUTION_BUILD=1 \
SKYDIVE_SKIP_LSREGISTER=1 \
    "$SCRIPT_DIR/build_swift_app.sh" "$STAGE_APP"

# Verify CopilotSkydiveProjectDir was omitted from the distribution Info.plist
if grep -q "CopilotSkydiveProjectDir" "$STAGE_APP/Contents/Info.plist"; then
    echo "ERROR: Distribution Info.plist unexpectedly contains CopilotSkydiveProjectDir!" >&2
    exit 1
fi

ln -s /Applications "$STAGE_DIR/Applications"

cat > "$STAGE_DIR/README-内测安装说明.txt" <<'TXT'
Copilot Skydive macOS 内测安装说明
====================================

1. 安装到「应用程序」文件夹（必须）
   请将「Copilot Skydive.app」拖入同目录的「Applications」快捷方式（/Applications）。
   切勿直接在 DMG 镜像内或 ~/Downloads 目录双击运行，否则 macOS App Translocation
   会导致「屏幕录制」与「辅助功能」权限在重启后失效。

2. 若首次打开提示“无法验证开发者”（非公证内部证书签名时）
   如当前内测包使用内部开发证书签名且未走 Apple 公证，请在终端执行以下一行命令解除隔离属性后重新打开：

       xattr -dr com.apple.quarantine "/Applications/Copilot Skydive.app"

3. 首次启动权限引导
   打开 /Applications/Copilot Skydive.app 后，按照内置引导依次开启：
   - 屏幕录制（首次开启后按提示退出并重新打开一次生效）
   - 辅助功能
   - 麦克风（可选，可选择「暂不使用语音（仅文字模式）」）

如遇系统权限异常或升级后旧副本冲突，可点击顶部菜单栏图标 ->「引导与支持」->「重置引导与系统权限（TCC）」。
TXT

rm -f "$DMG_PATH"
echo "Creating macOS DMG: $DMG_PATH"
hdiutil create \
    -volname "$APP_NAME" \
    -srcfolder "$STAGE_DIR" \
    -ov \
    -format UDZO \
    "$DMG_PATH"

# Sign the DMG itself using an unambiguous 40-char SHA-1 identity (matching build_swift_app.sh).
# Only pass --timestamp for Developer ID (or SKYDIVE_HARDENED_RUNTIME=1) so local/offline dev DMG builds succeed.
pick_identity_sha1() {
    local identities="$1"
    local pattern="$2"
    local chosen_line=""
    chosen_line="$(printf '%s\n' "$identities" | grep -E "$pattern" | head -n 1 || true)"
    if [[ -z "$chosen_line" ]]; then
        return 1
    fi
    printf '%s\n' "$chosen_line" | sed -nE 's/^[[:space:]]*[0-9]+\)[[:space:]]+([0-9A-Fa-f]{40})[[:space:]].*/\1/p'
}

select_dmg_sign_identity() {
    if [[ -n "${SKYDIVE_SIGN_IDENTITY:-}" ]]; then
        printf '%s\n' "$SKYDIVE_SIGN_IDENTITY"
        return 0
    fi
    local identities=""
    identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    local sha1=""
    if sha1="$(pick_identity_sha1 "$identities" '"Developer ID Application:')" && [[ -n "$sha1" ]]; then
        printf '%s\n' "$sha1"
        return 0
    fi
    if sha1="$(pick_identity_sha1 "$identities" '"Apple Development:')" && [[ -n "$sha1" ]]; then
        printf '%s\n' "$sha1"
        return 0
    fi
    printf '%s\n' ""
}

is_developer_id_identity() {
    local candidate="$1"
    if [[ "$candidate" == "Developer ID Application:"* ]]; then
        return 0
    fi
    if [[ "$candidate" =~ ^[0-9A-Fa-f]{40}$ ]]; then
        local match=""
        match="$(security find-identity -v -p codesigning 2>/dev/null | grep -i "$candidate" | grep -F "Developer ID Application:" || true)"
        [[ -n "$match" ]] && return 0
    fi
    return 1
}

DMG_SIGN_ID="$(select_dmg_sign_identity)"
if [[ -n "$DMG_SIGN_ID" && "$DMG_SIGN_ID" != "-" ]]; then
    DMG_CODESIGN_ARGS=(--force --sign "$DMG_SIGN_ID")
    if is_developer_id_identity "$DMG_SIGN_ID" || [[ "${SKYDIVE_HARDENED_RUNTIME:-0}" == "1" ]]; then
        DMG_CODESIGN_ARGS+=(--timestamp)
    fi
    echo "Signing DMG with identity: $DMG_SIGN_ID"
    codesign "${DMG_CODESIGN_ARGS[@]}" "$DMG_PATH"
fi

# Optional Apple notarization + stapling when SKYDIVE_NOTARY_PROFILE is configured
if [[ -n "${SKYDIVE_NOTARY_PROFILE:-}" ]]; then
    echo "Submitting DMG to Apple Notary Service (profile: $SKYDIVE_NOTARY_PROFILE)..."
    xcrun notarytool submit "$DMG_PATH" --keychain-profile "$SKYDIVE_NOTARY_PROFILE" --wait
    echo "Stapling notarization ticket to DMG..."
    xcrun stapler staple "$DMG_PATH"
    xcrun stapler validate "$DMG_PATH"
else
    echo "Note: SKYDIVE_NOTARY_PROFILE not set; skipping notarization & stapling."
fi

echo "Beta DMG packaged successfully: $DMG_PATH"
ls -lh "$DMG_PATH"
