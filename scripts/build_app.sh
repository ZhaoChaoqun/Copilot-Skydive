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

# 1. Generate macOS AppIcon.icns using scripts/generate_icon.py
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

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

"$PYTHON_BIN" "$PROJECT_DIR/scripts/generate_icon.py" "$RES_DIR/AppIcon.icns"

# 2. Resolve libpython & venv paths so the signed Mach-O runs Python in-process (preserving macOS TCC identity)
VENV_PYTHON="$PROJECT_DIR/.venv/bin/python3"
if [[ ! -x "$VENV_PYTHON" ]]; then
    VENV_PYTHON="$PYTHON_BIN"
fi
ENTRY_SCRIPT="$PROJECT_DIR/.venv/bin/copilot-skydive"

LIBPYTHON_PATH="$("$PYTHON_BIN" -c '
import os, sys, sysconfig
candidates = []
libdir = sysconfig.get_config_var("LIBDIR") or ""
for key in ("LDLIBRARY", "INSTSONAME", "LIBRARY"):
    name = sysconfig.get_config_var(key)
    if name:
        if os.path.isabs(name):
            candidates.append(name)
        elif libdir:
            candidates.append(os.path.join(libdir, name))
fw = sysconfig.get_config_var("PYTHONFRAMEWORKPREFIX") or ""
if fw and sysconfig.get_config_var("LDLIBRARY"):
    candidates.append(os.path.join(fw, sysconfig.get_config_var("LDLIBRARY")))
base_lib = os.path.join(sys.base_prefix, "lib", f"libpython{sys.version_info.major}.{sys.version_info.minor}.dylib")
candidates.append(base_lib)
for c in candidates:
    if c and os.path.isfile(c) and (c.endswith(".dylib") or "Python.framework" in c):
        print(os.path.realpath(c))
        break
' 2>/dev/null || true)"

if [[ -n "$LIBPYTHON_PATH" ]]; then
    echo "Embedding libpython in-process: $LIBPYTHON_PATH"
else
    echo "WARNING: libpython shared library not found; launcher will use fork/waitpid fallback." >&2
fi

"$PYTHON_BIN" - "$TMP_DIR/config.h" "$PROJECT_DIR" "$LIBPYTHON_PATH" "$VENV_PYTHON" "$ENTRY_SCRIPT" <<'PYEOF'
import json, sys

out_path, project_dir, libpython_path, venv_python, entry_script = sys.argv[1:6]
with open(out_path, "w", encoding="utf-8") as f:
    for name, val in (
        ("PROJECT_DIR", project_dir),
        ("LIBPYTHON_PATH", libpython_path),
        ("VENV_PYTHON", venv_python),
        ("ENTRY_SCRIPT", entry_script),
    ):
        f.write(f"#define {name} {json.dumps(val, ensure_ascii=False)}\n")
PYEOF

# 3. Compile native Mach-O launcher (in-process dlopen(libpython) + Py_BytesMain for macOS TCC bundle identity)
LAUNCHER_C="$TMP_DIR/launcher.c"
cat > "$LAUNCHER_C" <<'EOF'
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#include "config.h"

#ifndef PROJECT_DIR
#error "PROJECT_DIR must be defined"
#endif

typedef int (*py_bytes_main_fn)(int argc, char **argv);

static volatile pid_t g_child_pid = -1;

static void forward_signal(int sig) {
    pid_t pid = g_child_pid;
    if (pid > 0) {
        kill(pid, sig);
    }
}

static void ensure_dir(const char *path) {
    mkdir(path, 0755);
}

static int should_skip_env_key(const char *key) {
    return strcmp(key, "PWD") == 0 ||
           strcmp(key, "OLDPWD") == 0 ||
           strcmp(key, "_") == 0 ||
           strcmp(key, "SHLVL") == 0;
}

static void load_login_env(void) {
    int pipefd[2];
    if (pipe(pipefd) != 0) {
        return;
    }

    pid_t pid = fork();
    if (pid < 0) {
        close(pipefd[0]);
        close(pipefd[1]);
        return;
    }

    if (pid == 0) {
        close(pipefd[0]);
        dup2(pipefd[1], STDOUT_FILENO);
        close(pipefd[1]);
        int devnull = open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            dup2(devnull, STDERR_FILENO);
            if (devnull > 2) close(devnull);
        }
        execl(
            "/bin/zsh",
            "zsh",
            "-lc",
            "printf '__SKYDIVE_ENV_START__\\0'; /usr/bin/env -0",
            (char *)NULL
        );
        _exit(127);
    }

    close(pipefd[1]);

    size_t cap = 65536;
    size_t len = 0;
    char *buf = (char *)malloc(cap);
    if (!buf) {
        close(pipefd[0]);
        waitpid(pid, NULL, 0);
        return;
    }

    for (;;) {
        if (len + 4096 >= cap) {
            size_t next_cap = cap * 2;
            if (next_cap > 4 * 1024 * 1024) {
                break;
            }
            char *grown = (char *)realloc(buf, next_cap);
            if (!grown) {
                break;
            }
            buf = grown;
            cap = next_cap;
        }
        ssize_t n = read(pipefd[0], buf + len, cap - len - 1);
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (n == 0) {
            break;
        }
        len += (size_t)n;
    }
    close(pipefd[0]);

    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {
    }

    buf[len] = '\0';

    const char *marker = "__SKYDIVE_ENV_START__";
    size_t marker_len = strlen(marker);
    size_t pos = 0;
    int found_marker = 0;
    for (size_t i = 0; i + marker_len < len; i++) {
        if (memcmp(buf + i, marker, marker_len) == 0 && buf[i + marker_len] == '\0') {
            pos = i + marker_len + 1;
            found_marker = 1;
            break;
        }
    }

    if (found_marker) {
        while (pos < len) {
            char *entry = buf + pos;
            size_t entry_len = strlen(entry);
            pos += entry_len + 1;
            if (entry_len == 0) {
                continue;
            }
            char *eq = strchr(entry, '=');
            if (!eq || eq == entry) {
                continue;
            }
            *eq = '\0';
            const char *key = entry;
            const char *val = eq + 1;
            if (!should_skip_env_key(key)) {
                setenv(key, val, 1);
            }
        }
    }

    free(buf);
}

static void prepend_standard_path(void) {
    const char *home = getenv("HOME");
    if (!home) home = "/tmp";
    const char *cur = getenv("PATH");
    if (!cur) cur = "/usr/bin:/bin:/usr/sbin:/sbin";

    size_t need = strlen(home) + strlen(cur) + 128;
    char *next_path = (char *)malloc(need);
    if (!next_path) {
        return;
    }
    snprintf(next_path, need, "/opt/homebrew/bin:/usr/local/bin:%s/.local/bin:%s", home, cur);
    setenv("PATH", next_path, 1);
    free(next_path);
}

static int run_fallback_fork(char **py_argv) {
    pid_t child = fork();
    if (child < 0) {
        perror("fork");
        return 1;
    }
    if (child == 0) {
        execv(py_argv[0], py_argv);
        perror("execv");
        _exit(127);
    }

    g_child_pid = child;
    signal(SIGTERM, forward_signal);
    signal(SIGINT, forward_signal);

    int status = 0;
    while (waitpid(child, &status, 0) < 0) {
        if (errno != EINTR) {
            return 1;
        }
    }
    if (WIFEXITED(status)) {
        return WEXITSTATUS(status);
    }
    if (WIFSIGNALED(status)) {
        return 128 + WTERMSIG(status);
    }
    return 1;
}

int main(int argc, char **argv) {
    const char *py_check_expr = NULL;
    for (int i = 1; i < argc; i++) {
        if (strncmp(argv[i], "-psn_", 5) == 0) {
            continue;  // Ignore macOS LaunchServices process serial number flag
        }
        if (strcmp(argv[i], "--py-check") == 0 && i + 1 < argc) {
            py_check_expr = argv[++i];
            break;
        }
    }

    int is_py_check = (py_check_expr != NULL);
    int lock_fd = -1;

    if (!is_py_check) {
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

        lock_fd = open(lock_path, O_CREAT | O_RDWR, 0644);
        if (lock_fd >= 0) {
            if (flock(lock_fd, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK) {
                return 0;  // already running
            }
            int flags = fcntl(lock_fd, F_GETFD);
            if (flags >= 0) fcntl(lock_fd, F_SETFD, flags | FD_CLOEXEC);
        }

        int log_fd = open(log_path, O_CREAT | O_WRONLY | O_APPEND, 0644);
        if (log_fd >= 0) {
            dup2(log_fd, STDOUT_FILENO);
            dup2(log_fd, STDERR_FILENO);
            if (log_fd > 2) close(log_fd);
        }
    }

    load_login_env();
    prepend_standard_path();
    if (!is_py_check) {
        setenv("PYTHONUNBUFFERED", "1", 0);
    }

    if (chdir(PROJECT_DIR) != 0) {
        perror("chdir");
        if (lock_fd >= 0) close(lock_fd);
        return 1;
    }

    char *py_argv[5];
    int py_argc = 0;
    if (is_py_check) {
        py_argv[py_argc++] = (char *)VENV_PYTHON;
        py_argv[py_argc++] = (char *)"-c";
        py_argv[py_argc++] = (char *)py_check_expr;
        py_argv[py_argc] = NULL;
    } else {
        py_argv[py_argc++] = (char *)VENV_PYTHON;
        py_argv[py_argc++] = (char *)ENTRY_SCRIPT;
        py_argv[py_argc++] = (char *)"voice";
        py_argv[py_argc] = NULL;
    }

    if (LIBPYTHON_PATH[0] != '\0') {
        void *handle = dlopen(LIBPYTHON_PATH, RTLD_NOW | RTLD_GLOBAL);
        if (handle != NULL) {
            py_bytes_main_fn py_bytes_main = (py_bytes_main_fn)dlsym(handle, "Py_BytesMain");
            if (py_bytes_main != NULL) {
                int rc = py_bytes_main(py_argc, py_argv);
                if (lock_fd >= 0) close(lock_fd);
                return rc;
            }
            fprintf(stderr, "dlsym(Py_BytesMain) failed: %s\n", dlerror());
        } else {
            fprintf(stderr, "dlopen(%s) failed: %s\n", LIBPYTHON_PATH, dlerror());
        }
    }

    int rc = run_fallback_fork(py_argv);
    if (lock_fd >= 0) close(lock_fd);
    return rc;
}
EOF

/usr/bin/clang -O2 -Wall -Wextra \
    -I"$TMP_DIR" \
    "$LAUNCHER_C" -ldl -o "$MACOS_DIR/CopilotSkydive"

# 4. Info.plist with TCC usage descriptions & accessory UI mode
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

# 5. Sign with a stable identity (preserving macOS TCC Accessibility grants across rebuilds) & register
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
