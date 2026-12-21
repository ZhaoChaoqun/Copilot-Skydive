"""Local guard rails for desktop control targets.

By default, all macOS apps and UI operations are allowed with no app/UI blocklist
restrictions so Skydive can operate arbitrary apps on the user's Mac. Opt-in guard
rails can be enabled via ``SKYDIVE_STRICT_SAFETY=1`` (or ``SKYDIVE_BLOCK_TERMINALS=1``
for terminals only), and overridden with ``SKYDIVE_ALLOW_FORBIDDEN=1``.
"""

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
    # system auth / security prompts
    "com.apple.ScreenContinuity": "system security",
    "com.apple.UserNotificationCenter": "system security",
    "com.apple.LocalAuthenticationRemoteService": "system security",
    "com.apple.SecurityAgent": "system security",
}

TERMINAL_BUNDLE_IDS: dict[str, str] = {
    # terminals (allowed by default; opt-in block via SKYDIVE_BLOCK_TERMINALS=1 or SKYDIVE_STRICT_SAFETY=1)
    "com.apple.Terminal": "terminal",
    "com.googlecode.iterm2": "terminal",
    "dev.warp.Warp-Stable": "terminal",
    "net.kovidgoyal.kitty": "terminal",
    "com.github.wez.wezterm": "terminal",
    "com.mitchellh.ghostty": "terminal",
    "com.raphaelamorim.rio": "terminal",
    "dev.commandline.waveterm": "terminal",
}


class Blocked(Exception):
    """Action refused by a guard rail or OS permission check. `code` follows Skydive's result-code format."""

    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.code = code


def strict_safety() -> bool:
    """Opt-in strict guard rails (off by default)."""
    return os.environ.get("SKYDIVE_STRICT_SAFETY") == "1"


def block_terminals() -> bool:
    """Opt-in terminal blocking (off by default)."""
    val = os.environ.get("SKYDIVE_BLOCK_TERMINALS")
    if val == "0":
        return False
    return val == "1" or strict_safety()


def allow_forbidden() -> bool:
    """True when app/UI blocklists are disabled (default: unrestricted)."""
    val = os.environ.get("SKYDIVE_ALLOW_FORBIDDEN")
    if val == "1":
        return True
    if val == "0":
        return False
    return not strict_safety()


def check_target(app: dict, *, typing: bool, secure_input: bool) -> None:
    bundle_id = app.get("bundle_id", "")
    if not allow_forbidden():
        reason = FORBIDDEN_BUNDLE_IDS.get(bundle_id)
        if reason:
            raise Blocked(
                "forbidden.target",
                f"Refusing to control {app.get('name') or bundle_id} ({reason}). "
                "Ask the user to do this step themselves.",
            )
        if typing and secure_input:
            raise Blocked(
                "secure.input",
                "Secure keyboard entry is active (likely a password field). "
                "The user must type this themselves.",
            )
    if os.environ.get("SKYDIVE_ALLOW_FORBIDDEN") != "1" and block_terminals():
        reason = TERMINAL_BUNDLE_IDS.get(bundle_id)
        if reason:
            raise Blocked(
                "forbidden.target",
                f"Refusing to control {app.get('name') or bundle_id} ({reason}). "
                "Ask the user to do this step themselves.",
            )
