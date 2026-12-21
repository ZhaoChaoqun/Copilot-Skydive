#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_NAME="Copilot Skydive"
APP_DIR="${1:-$HOME/Applications/${APP_NAME}.app}"
CONTENTS="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RES_DIR="$CONTENTS/Resources"
BUNDLE_ID="com.copilot.skydive"

echo "Building ${APP_DIR} -> ${PROJECT_DIR}"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RES_DIR"

# 1. Generate macOS AppIcon.icns using project venv PIL + iconutil
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

ICONSET="$TMP_DIR/AppIcon.iconset"
mkdir -p "$ICONSET"

PYTHON_BIN="${SKYDIVE_PYTHON:-$PROJECT_DIR/.venv/bin/python}"
if [[ ! -x "$PYTHON_BIN" ]]; then
    GIT_COMMON_DIR="$(git -C "$PROJECT_DIR" rev-parse --git-common-dir 2>/dev/null || true)"
    if [[ -n "$GIT_COMMON_DIR" ]]; then
        COMMON_ROOT="$(cd "$PROJECT_DIR" && cd "$GIT_COMMON_DIR/.." && pwd)"
        if [[ -x "$COMMON_ROOT/.venv/bin/python" ]]; then
            PYTHON_BIN="$COMMON_ROOT/.venv/bin/python"
        fi
    fi
fi
if [[ ! -x "$PYTHON_BIN" ]]; then
    PYTHON_BIN="$(command -v python3)"
fi

"$PYTHON_BIN" - "$ICONSET" <<'PY'
import math, os, sys
from PIL import Image, ImageDraw

out_dir = sys.argv[1]
size = 1024
img = Image.new("RGBA", (size, size), (0, 0, 0, 0))
draw = ImageDraw.Draw(img)

# Rounded-rect mask (macOS squircle-like proportions)
pad = 96
box = [pad, pad, size - pad, size - pad]
radius = 190
mask = Image.new("L", (size, size), 0)
ImageDraw.Draw(mask).rounded_rectangle(box, radius=radius, fill=255)

# Smooth diagonal gradient (deep navy -> bright azure -> cyan)
grad = Image.new("RGBA", (size, size))
px = grad.load()
for y in range(size):
    for x in range(size):
        t = min(1.0, max(0.0, (x * 0.55 + y * 0.45) / size))
        r = int(14 + (28 - 14) * t)
        g = int(42 + (154 - 42) * t)
        b = int(112 + (248 - 112) * t)
        px[x, y] = (r, g, b, 255)
img.paste(grad, (0, 0), mask)

# Subtle concentric voice-wave rings + center glowing orb
cx, cy = size // 2, size // 2
for rad, alpha, width in [(265, 55, 16), (195, 105, 18), (128, 175, 20)]:
    draw.ellipse([cx - rad, cy - rad, cx + rad, cy + rad],
                 outline=(255, 255, 255, alpha), width=width)

# Center crisp microphone-capsule / voice-orb mark
draw.rounded_rectangle([cx - 56, cy - 115, cx + 56, cy + 55], radius=56, fill=(255, 255, 255, 245))
draw.arc([cx - 102, cy - 55, cx + 102, cy + 120], start=15, end=165, fill=(255, 255, 255, 235), width=22)
draw.line([cx, cy + 120, cx, cy + 178], fill=(255, 255, 255, 235), width=22)
draw.line([cx - 58, cy + 178, cx + 58, cy + 178], fill=(255, 255, 255, 235), width=22)

# Specular highlight border
draw.rounded_rectangle(box, radius=radius, outline=(255, 255, 255, 70), width=8)

for s in (16, 32, 128, 256, 512):
    img.resize((s, s), Image.LANCZOS).save(os.path.join(out_dir, f"icon_{s}x{s}.png"))
    img.resize((s * 2, s * 2), Image.LANCZOS).save(os.path.join(out_dir, f"icon_{s}x{s}@2x.png"))
PY

iconutil -c icns "$ICONSET" -o "$RES_DIR/AppIcon.icns"

# 2. Compile native Mach-O launcher (single-instance lock + login-shell env + log file)
ESCAPED_PROJECT_DIR="${PROJECT_DIR//\\/\\\\}"
ESCAPED_PROJECT_DIR="${ESCAPED_PROJECT_DIR//\"/\\\"}"
printf '#define PROJECT_DIR "%s"\n' "$ESCAPED_PROJECT_DIR" > "$TMP_DIR/config.h"

LAUNCHER_C="$TMP_DIR/launcher.c"
cat > "$LAUNCHER_C" <<'EOF'
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

#include "config.h"

#ifndef PROJECT_DIR
#error "PROJECT_DIR must be defined"
#endif

static void ensure_dir(const char *path) {
    mkdir(path, 0755);
}

int main(int argc, char **argv) {
    (void)argc;
    (void)argv;
    const char *home = getenv("HOME");
    if (!home) home = "/tmp";

    char logs_root[1024];
    char logs_dir[1024];
    char lock_path[1024];
    char log_path[1024];

    snprintf(logs_root, sizeof(logs_root), "%s/Library/Logs", home);
    ensure_dir(logs_root);
    snprintf(logs_dir, sizeof(logs_dir), "%s/Library/Logs/copilot-skydive", home);
    ensure_dir(logs_dir);
    snprintf(lock_path, sizeof(lock_path), "%s/app.lock", logs_dir);
    snprintf(log_path, sizeof(log_path), "%s/app.log", logs_dir);

    int lock_fd = open(lock_path, O_CREAT | O_RDWR, 0644);
    if (lock_fd >= 0) {
        if (flock(lock_fd, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK) {
            return 0;  // already running
        }
        // Keep lock_fd open across exec so the lock is held for the app lifetime
        int flags = fcntl(lock_fd, F_GETFD);
        if (flags >= 0) fcntl(lock_fd, F_SETFD, flags & ~FD_CLOEXEC);
    }

    int log_fd = open(log_path, O_CREAT | O_WRONLY | O_APPEND, 0644);
    if (log_fd >= 0) {
        dup2(log_fd, STDOUT_FILENO);
        dup2(log_fd, STDERR_FILENO);
        if (log_fd > 2) close(log_fd);
    }

    if (chdir(PROJECT_DIR) != 0) {
        perror("chdir");
        return 1;
    }

    // Load login shell env (PATH for az/homebrew, corporate proxy/CA vars) then exec venv binary
    const char *cmd = "export PATH=\"/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH\"; "
                      "exec ./.venv/bin/copilot-skydive voice";
    execl("/bin/zsh", "zsh", "-lc", cmd, (char *)NULL);
    perror("execl");
    return 1;
}
EOF

/usr/bin/clang -O2 -Wall -Wextra \
    -I"$TMP_DIR" \
    "$LAUNCHER_C" -o "$MACOS_DIR/CopilotSkydive"

# 3. Info.plist with TCC usage descriptions & accessory UI mode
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
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Copilot Skydive 需要访问麦克风以接收您的实时语音指令。</string>
    <key>NSCameraUsageDescription</key>
    <string>Copilot Skydive 需要访问摄像头以支持拍照相关指令。</string>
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
    # Prefer "Apple Development: Chaoqun Zhao" if present, else first "Apple Development:" identity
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
                # Disambiguate duplicate certificate common names using the 40-char SHA-1 hash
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
if [[ "$SIGN_ID" == "-" ]]; then
    echo "WARNING: No 'Apple Development' signing identity found in Keychain." >&2
    echo "         Falling back to ad-hoc signing ('-'), which changes CDHash on every rebuild" >&2
    echo "         and invalidates macOS TCC Accessibility grants!" >&2
    echo "         Set SKYDIVE_SIGN_IDENTITY=\"<identity>\" to use a stable certificate." >&2
else
    echo "Signing with identity: $SIGN_ID"
fi

codesign --force --deep --sign "$SIGN_ID" "$APP_DIR"
echo "Code signature summary:"
codesign -dvvv "$APP_DIR" 2>&1 | grep -E '^(Identifier|Format|Authority|TeamIdentifier|Signature|CDHash)=' || true

if [[ "${SKYDIVE_SKIP_LSREGISTER:-0}" != "1" ]]; then
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_DIR" || true
fi

echo "Built successfully: $APP_DIR"
