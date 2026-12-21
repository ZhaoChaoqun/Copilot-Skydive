"""Local guard rails, ported from Skydive's `ComputerUseAllowForbiddenTargets` list
(bundle IDs recovered from Skydive 26.1214.1002552 __cstring)."""

from __future__ import annotations

import os

FORBIDDEN_BUNDLE_IDS: dict[str, str] = {
    # password managers
    "com.apple.keychainaccess": "password manager",
    "com.apple.Passwords": "password manager",
    "com.1password.1password": "password manager",
    "com.1password.safari": "password manager",
    "com.bitwarden.desktop": "password manager",
    "com.dashlane.dashlanephonefinal": "password manager",
    "com.lastpass.LastPass": "password manager",
    "com.nordsec.nordpass": "password manager",
    "me.proton.pass.electron": "password manager",
    "me.proton.pass.catalyst": "password manager",
    # terminals (arbitrary code execution)
    "com.apple.Terminal": "terminal",
    "com.googlecode.iterm2": "terminal",
    "dev.warp.Warp-Stable": "terminal",
    "net.kovidgoyal.kitty": "terminal",
    "com.github.wez.wezterm": "terminal",
    "com.mitchellh.ghostty": "terminal",
    "com.raphaelamorim.rio": "terminal",
    "dev.commandline.waveterm": "terminal",
    # system auth / security prompts
    "com.apple.ScreenContinuity": "system security",
    "com.apple.UserNotificationCenter": "system security",
    "com.apple.LocalAuthenticationRemoteService": "system security",
    "com.apple.SecurityAgent": "system security",
}


class Blocked(Exception):
    """Action refused by a local guard rail. `code` follows Skydive's result-code format."""

    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.code = code


def allow_forbidden() -> bool:
    return os.environ.get("SKYDIVE_ALLOW_FORBIDDEN") == "1"


def check_target(app: dict, *, typing: bool, secure_input: bool) -> None:
    if allow_forbidden():
        return
    reason = FORBIDDEN_BUNDLE_IDS.get(app.get("bundle_id", ""))
    if reason:
        raise Blocked(
            "forbidden.target",
            f"Refusing to control {app.get('name') or app['bundle_id']} ({reason}). "
            "Ask the user to do this step themselves.",
        )
    if typing and secure_input:
        raise Blocked(
            "secure.input",
            "Secure keyboard entry is active (likely a password field). "
            "The user must type this themselves.",
        )
