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

# Sign the DMG itself when the app was signed with a non-adhoc certificate
APP_AUTHORITY="$(codesign -dvvv "$STAGE_APP" 2>&1 | sed -nE 's/^Authority=(.+)$/\1/p' | head -n 1 || true)"
if [[ -n "${SKYDIVE_SIGN_IDENTITY:-}" && "$SKYDIVE_SIGN_IDENTITY" != "-" ]]; then
    echo "Signing DMG with SKYDIVE_SIGN_IDENTITY..."
    codesign --force --sign "$SKYDIVE_SIGN_IDENTITY" --timestamp "$DMG_PATH"
elif [[ -n "$APP_AUTHORITY" ]]; then
    echo "Signing DMG with detected authority: $APP_AUTHORITY"
    codesign --force --sign "$APP_AUTHORITY" --timestamp "$DMG_PATH"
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
