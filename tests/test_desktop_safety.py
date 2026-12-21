"""Unit tests for desktop OS permissions, reliable text input, window focus, and safety policy.

All macOS GUI, Accessibility, Quartz, and NSPasteboard calls are mocked — tests never touch the
live clipboard or post real OS events.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

from copilot_skydive import desktop, safety


class _FakePasteboardItem:
    def __init__(self, data_by_type: dict[str, bytes] | None = None):
        self._data: dict[str, bytes] = dict(data_by_type or {})

    def types(self) -> list[str]:
        return list(self._data.keys())

    def dataForType_(self, ptype: str) -> bytes | None:
        return self._data.get(ptype)

    def setData_forType_(self, data, ptype: str) -> bool:
        self._data[ptype] = bytes(data)
        return True


class _FakePasteboardItemClass:
    @classmethod
    def alloc(cls):
        return cls()

    def init(self):
        return _FakePasteboardItem()


class _FakePasteboard:
    def __init__(self, items: list[_FakePasteboardItem] | None = None, text: str | None = None):
        self._items: list[_FakePasteboardItem] = list(items or [])
        self._text: str | None = text
        if not self._items and text is not None:
            self._items = [_FakePasteboardItem({desktop.NSPasteboardTypeString: text.encode("utf-8")})]
        self.written_texts: list[str] = []

    def pasteboardItems(self):
        return list(self._items)

    def stringForType_(self, ptype: str) -> str | None:
        if ptype == desktop.NSPasteboardTypeString:
            for item in self._items:
                raw = item.dataForType_(ptype)
                if raw is not None:
                    return raw.decode("utf-8")
            return self._text
        return None

    def clearContents(self) -> int:
        self._items = []
        self._text = None
        return 1

    def setString_forType_(self, text: str, ptype: str) -> bool:
        if ptype == desktop.NSPasteboardTypeString:
            self.written_texts.append(text)
            self._text = text
            self._items = [_FakePasteboardItem({ptype: text.encode("utf-8")})]
        return True

    def writeObjects_(self, objects) -> bool:
        self._items = list(objects)
        self._text = None
        return True


class _FakeURL:
    def __init__(self, component: str):
        self._component = component

    def lastPathComponent(self) -> str:
        return self._component


class _FakeRunningApp:
    def __init__(
        self,
        name: str,
        bundle_id: str,
        pid: int,
        *,
        bundle_component: str | None = None,
        policy: int = 0,
        hidden: bool = False,
    ):
        self._name = name
        self._bundle_id = bundle_id
        self._pid = pid
        self._url = _FakeURL(bundle_component) if bundle_component else None
        self._policy = policy
        self._hidden = hidden
        self.activated_options: list[int] = []
        self.unhidden = False

    def localizedName(self) -> str:
        return self._name

    def bundleIdentifier(self) -> str:
        return self._bundle_id

    def processIdentifier(self) -> int:
        return self._pid

    def bundleURL(self):
        return self._url

    def activationPolicy(self) -> int:
        return self._policy

    def isHidden(self) -> bool:
        return self._hidden

    def unhide(self) -> None:
        self.unhidden = True
        self._hidden = False

    def activateWithOptions_(self, opts: int) -> bool:
        self.activated_options.append(opts)
        return True


class TestAccessibility(unittest.TestCase):
    def test_require_accessibility_blocks_when_untrusted(self) -> None:
        with mock.patch.object(
            desktop, "permissions", return_value={"screen_recording": True, "accessibility": False}
        ):
            with self.assertRaises(safety.Blocked) as ctx:
                desktop.require_accessibility()
        self.assertEqual(ctx.exception.code, "permission.accessibility")
        self.assertIn("System Settings", str(ctx.exception))

    def test_require_accessibility_passes_when_trusted(self) -> None:
        with mock.patch.object(
            desktop, "permissions", return_value={"screen_recording": True, "accessibility": True}
        ):
            desktop.require_accessibility()

    def test_prompt_accessibility_calls_ax_with_prompt_option(self) -> None:
        fake_as = types.SimpleNamespace(
            kAXTrustedCheckOptionPrompt="AXTrustedCheckOptionPrompt",
            AXIsProcessTrustedWithOptions=mock.Mock(return_value=True),
        )
        with mock.patch.dict(sys.modules, {"ApplicationServices": fake_as}):
            self.assertTrue(desktop.prompt_accessibility())
        fake_as.AXIsProcessTrustedWithOptions.assert_called_once_with(
            {"AXTrustedCheckOptionPrompt": True}
        )

    def test_prompt_screen_recording_calls_cg_request(self) -> None:
        with mock.patch.object(desktop._CG, "CGRequestScreenCaptureAccess", return_value=True) as req:
            self.assertTrue(desktop.prompt_screen_recording())
        req.assert_called_once_with()

    def test_prompt_screen_recording_falls_back_on_error(self) -> None:
        with (
            mock.patch.object(
                desktop._CG, "CGRequestScreenCaptureAccess", side_effect=OSError("cg failed")
            ),
            mock.patch.object(
                desktop, "permissions", return_value={"screen_recording": False, "accessibility": True}
            ),
        ):
            self.assertFalse(desktop.prompt_screen_recording())

    def test_prompt_accessibility_falls_back_on_error(self) -> None:
        fake_as = types.SimpleNamespace(
            kAXTrustedCheckOptionPrompt="AXTrustedCheckOptionPrompt",
            AXIsProcessTrustedWithOptions=mock.Mock(side_effect=RuntimeError("boom")),
        )
        with (
            mock.patch.dict(sys.modules, {"ApplicationServices": fake_as}),
            mock.patch.object(
                desktop,
                "permissions",
                return_value={"screen_recording": True, "accessibility": False},
            ),
        ):
            self.assertFalse(desktop.prompt_accessibility())

    def test_input_actions_refuse_to_post_events_without_accessibility(self) -> None:
        fake_pb_cls = mock.Mock()
        with (
            mock.patch.object(
                desktop,
                "permissions",
                return_value={"screen_recording": True, "accessibility": False},
            ),
            mock.patch.object(desktop, "_post") as post_mock,
            mock.patch.object(desktop, "NSPasteboard", fake_pb_cls),
        ):
            for fn, args in [
                (desktop.click, (100.0, 200.0)),
                (desktop.move, (100.0, 200.0)),
                (desktop.drag, ([(10.0, 10.0), (50.0, 50.0)],)),
                (desktop.scroll, (100.0, 200.0, 0, 120)),
                (desktop.press, ("return",)),
                (desktop.type_text, ("你好",)),
            ]:
                with self.subTest(action=fn.__name__):
                    with self.assertRaises(safety.Blocked) as ctx:
                        fn(*args)
                    self.assertEqual(ctx.exception.code, "permission.accessibility")
            post_mock.assert_not_called()
            fake_pb_cls.generalPasteboard.assert_not_called()

    def test_restore_cursor_remains_best_effort(self) -> None:
        with (
            mock.patch.object(
                desktop,
                "permissions",
                return_value={"screen_recording": True, "accessibility": False},
            ),
            mock.patch.object(desktop, "cursor", side_effect=RuntimeError("no cursor")),
        ):
            desktop.restore_cursor(10.0, 20.0)


class TestTypeText(unittest.TestCase):
    def _patch_env(self, pb: _FakePasteboard, extra_env: dict[str, str] | None = None):
        env = {"SKYDIVE_PASTE_INPUT": "1"}
        if extra_env:
            env.update(extra_env)
        return (
            mock.patch.dict(os.environ, env, clear=False),
            mock.patch.object(
                desktop,
                "permissions",
                return_value={"screen_recording": True, "accessibility": True},
            ),
            mock.patch.object(
                desktop,
                "NSPasteboard",
                types.SimpleNamespace(generalPasteboard=lambda: pb),
            ),
            mock.patch.object(desktop, "NSPasteboardItem", _FakePasteboardItemClass),
            mock.patch.object(
                desktop,
                "NSData",
                types.SimpleNamespace(dataWithBytes_length_=lambda raw, _n: bytes(raw)),
            ),
            mock.patch.object(desktop.time, "sleep"),
        )

    def test_cjk_uses_clipboard_paste_and_restores_rich_item(self) -> None:
        orig_item = _FakePasteboardItem({
            desktop.NSPasteboardTypeString: "原始剪贴板".encode("utf-8"),
            "public.html": b"<b>keep</b>",
        })
        pb = _FakePasteboard(items=[orig_item])
        p_env, p_perm, p_pb, p_item, p_data, p_sleep = self._patch_env(pb)
        with p_env, p_perm, p_pb, p_item, p_data, p_sleep, mock.patch.object(
            desktop, "press"
        ) as press_mock:
            desktop.type_text("由梦")

        press_mock.assert_called_once_with("cmd+v")
        self.assertEqual(pb.written_texts, ["由梦"])
        self.assertEqual(pb.stringForType_(desktop.NSPasteboardTypeString), "原始剪贴板")
        restored_items = pb.pasteboardItems()
        self.assertEqual(len(restored_items), 1)
        self.assertEqual(restored_items[0].dataForType_("public.html"), b"<b>keep</b>")

    def test_cjk_with_newline_pastes_then_presses_return(self) -> None:
        pb = _FakePasteboard(text="before")
        p_env, p_perm, p_pb, p_item, p_data, p_sleep = self._patch_env(pb)
        with p_env, p_perm, p_pb, p_item, p_data, p_sleep, mock.patch.object(
            desktop, "press"
        ) as press_mock:
            desktop.type_text("你好\n")

        self.assertEqual(press_mock.call_args_list, [mock.call("cmd+v"), mock.call("return")])
        self.assertEqual(pb.written_texts, ["你好"])
        self.assertEqual(pb.stringForType_(desktop.NSPasteboardTypeString), "before")

    def test_tab_and_newline_delimiters_preserved(self) -> None:
        pb = _FakePasteboard(text="saved")
        p_env, p_perm, p_pb, p_item, p_data, p_sleep = self._patch_env(pb)
        with p_env, p_perm, p_pb, p_item, p_data, p_sleep, mock.patch.object(
            desktop, "press"
        ) as press_mock:
            desktop.type_text("由梦\t你好\n")

        self.assertEqual(
            press_mock.call_args_list,
            [mock.call("cmd+v"), mock.call("tab"), mock.call("cmd+v"), mock.call("return")],
        )
        self.assertEqual(pb.written_texts, ["由梦", "你好"])
        self.assertEqual(pb.stringForType_(desktop.NSPasteboardTypeString), "saved")

    def test_long_ascii_uses_clipboard_paste(self) -> None:
        pb = _FakePasteboard(text="keep me")
        long_text = "this is a long ascii string over 20 chars"
        p_env, p_perm, p_pb, p_item, p_data, p_sleep = self._patch_env(pb)
        with (
            p_env,
            p_perm,
            p_pb,
            p_item,
            p_data,
            p_sleep,
            mock.patch.object(desktop, "press") as press_mock,
            mock.patch.object(desktop, "_post") as post_mock,
        ):
            desktop.type_text(long_text)

        press_mock.assert_called_once_with("cmd+v")
        post_mock.assert_not_called()
        self.assertEqual(pb.written_texts, [long_text])
        self.assertEqual(pb.stringForType_(desktop.NSPasteboardTypeString), "keep me")

    def test_short_ascii_uses_unicode_keystrokes_without_touching_pasteboard(self) -> None:
        pb = _FakePasteboard(text="untouched")
        p_env, p_perm, p_pb, p_item, p_data, p_sleep = self._patch_env(pb)
        with (
            p_env,
            p_perm,
            p_pb,
            p_item,
            p_data,
            p_sleep,
            mock.patch.object(desktop, "press") as press_mock,
            mock.patch.object(desktop, "_post") as post_mock,
            mock.patch.object(desktop.Quartz, "CGEventCreateKeyboardEvent", return_value="ev"),
            mock.patch.object(desktop.Quartz, "CGEventKeyboardSetUnicodeString"),
        ):
            desktop.type_text("hello")

        press_mock.assert_not_called()
        self.assertEqual(post_mock.call_count, 10)  # 5 chars * (down + up)
        self.assertEqual(pb.written_texts, [])
        self.assertEqual(pb.stringForType_(desktop.NSPasteboardTypeString), "untouched")

    def test_paste_disabled_via_env_uses_keystrokes(self) -> None:
        pb = _FakePasteboard(text="untouched")
        p_env, p_perm, p_pb, p_item, p_data, p_sleep = self._patch_env(
            pb, {"SKYDIVE_PASTE_INPUT": "0"}
        )
        with (
            p_env,
            p_perm,
            p_pb,
            p_item,
            p_data,
            p_sleep,
            mock.patch.object(desktop, "press") as press_mock,
            mock.patch.object(desktop, "_post") as post_mock,
            mock.patch.object(desktop.Quartz, "CGEventCreateKeyboardEvent", return_value="ev"),
            mock.patch.object(desktop.Quartz, "CGEventKeyboardSetUnicodeString"),
        ):
            desktop.type_text("由梦")

        press_mock.assert_not_called()
        self.assertEqual(post_mock.call_count, 4)  # 2 chars * (down + up)
        self.assertEqual(pb.written_texts, [])

    def test_clipboard_restored_even_when_paste_raises(self) -> None:
        pb = _FakePasteboard(text="must survive")
        p_env, p_perm, p_pb, p_item, p_data, p_sleep = self._patch_env(pb)
        with (
            p_env,
            p_perm,
            p_pb,
            p_item,
            p_data,
            p_sleep,
            mock.patch.object(desktop, "press", side_effect=RuntimeError("paste failed")),
        ):
            with self.assertRaises(RuntimeError):
                desktop.type_text("由梦")

        self.assertEqual(pb.stringForType_(desktop.NSPasteboardTypeString), "must survive")

    def test_empty_clipboard_stays_empty_after_paste(self) -> None:
        pb = _FakePasteboard()
        p_env, p_perm, p_pb, p_item, p_data, p_sleep = self._patch_env(pb)
        with p_env, p_perm, p_pb, p_item, p_data, p_sleep, mock.patch.object(
            desktop, "press"
        ) as press_mock:
            desktop.type_text("由梦")

        press_mock.assert_called_once_with("cmd+v")
        self.assertIsNone(pb.stringForType_(desktop.NSPasteboardTypeString))
        self.assertEqual(pb.pasteboardItems(), [])


class TestWindows(unittest.TestCase):
    def test_list_windows_filters_and_assigns_display_index(self) -> None:
        raw_windows = [
            # Valid window on display 0
            {
                "kCGWindowLayer": 0,
                "kCGWindowOwnerName": "Microsoft Teams",
                "kCGWindowOwnerPID": 1001,
                "kCGWindowName": "Chat | You Meng",
                "kCGWindowNumber": 42,
                "kCGWindowBounds": {"X": 100, "Y": 50, "Width": 1200, "Height": 800},
            },
            # Valid window on display 1
            {
                "kCGWindowLayer": 0,
                "kCGWindowOwnerName": "Google Chrome",
                "kCGWindowOwnerPID": 1002,
                "kCGWindowName": "Docs",
                "kCGWindowNumber": 99,
                "kCGWindowBounds": {"X": 1600, "Y": 100, "Width": 1000, "Height": 700},
            },
            # Filtered: non-zero layer
            {
                "kCGWindowLayer": 25,
                "kCGWindowOwnerName": "Control Center",
                "kCGWindowOwnerPID": 1003,
                "kCGWindowName": "Menu",
                "kCGWindowNumber": 100,
                "kCGWindowBounds": {"X": 0, "Y": 0, "Width": 100, "Height": 24},
            },
            # Filtered: empty owner name
            {
                "kCGWindowLayer": 0,
                "kCGWindowOwnerName": "",
                "kCGWindowOwnerPID": 1004,
                "kCGWindowName": "Ghost",
                "kCGWindowNumber": 101,
                "kCGWindowBounds": {"X": 0, "Y": 0, "Width": 100, "Height": 100},
            },
            # Filtered: zero width
            {
                "kCGWindowLayer": 0,
                "kCGWindowOwnerName": "Finder",
                "kCGWindowOwnerPID": 1005,
                "kCGWindowName": "Zero",
                "kCGWindowNumber": 102,
                "kCGWindowBounds": {"X": 0, "Y": 0, "Width": 0, "Height": 500},
            },
        ]

        pid_to_bundle = {1001: "com.microsoft.teams2", 1002: "com.google.Chrome"}

        def fake_running_app(pid: int):
            bid = pid_to_bundle.get(pid)
            return types.SimpleNamespace(bundleIdentifier=lambda: bid) if bid else None

        with (
            mock.patch.object(desktop.Quartz, "CGWindowListCopyWindowInfo", return_value=raw_windows),
            mock.patch.object(
                desktop,
                "displays",
                return_value=[(0.0, 0.0, 1440.0, 900.0), (1440.0, 0.0, 1920.0, 1080.0)],
            ),
            mock.patch.object(
                desktop,
                "NSRunningApplication",
                types.SimpleNamespace(runningApplicationWithProcessIdentifier_=fake_running_app),
            ),
        ):
            wins = desktop.list_windows()

        self.assertEqual(len(wins), 2)
        self.assertEqual(
            wins[0],
            {
                "name": "Microsoft Teams",
                "bundle_id": "com.microsoft.teams2",
                "pid": 1001,
                "window_title": "Chat | You Meng",
                "window_id": 42,
                "bounds": (100.0, 50.0, 1200.0, 800.0),
                "display_index": 0,
            },
        )
        self.assertEqual(wins[1]["name"], "Google Chrome")
        self.assertEqual(wins[1]["bundle_id"], "com.google.Chrome")
        self.assertEqual(wins[1]["display_index"], 1)

    def test_focus_window_activates_running_app_and_raises_ax_window(self) -> None:
        helper_app = _FakeRunningApp(
            "Microsoft Teams WebView", "com.microsoft.teams2.helper", 2001, policy=2
        )
        main_app = _FakeRunningApp(
            "Microsoft Teams", "com.microsoft.teams2", 2000, bundle_component="Microsoft Teams.app", policy=0
        )
        fake_ws = types.SimpleNamespace(runningApplications=lambda: [helper_app, main_app])

        win_cal = object()
        win_chat = object()
        ax_actions: list[tuple[object, str]] = []
        ax_sets: list[tuple[object, str, object]] = []

        def fake_copy_attr(el, attr, _unused):
            if el == "ax-app-2000" and attr == "AXWindows":
                return (0, [win_cal, win_chat])
            if el is win_cal and attr == "AXTitle":
                return (0, "Calendar | Microsoft Teams")
            if el is win_chat and attr == "AXTitle":
                return (0, "Chat | You Meng")
            if attr == "AXMinimized":
                return (0, False)
            return (-25212, None)

        fake_as = types.SimpleNamespace(
            AXUIElementCreateApplication=lambda pid: f"ax-app-{pid}",
            AXUIElementSetMessagingTimeout=lambda _el, _t: 0,
            AXUIElementCopyAttributeValue=fake_copy_attr,
            AXUIElementPerformAction=lambda el, act: ax_actions.append((el, act)) or 0,
            AXUIElementSetAttributeValue=lambda el, attr, val: ax_sets.append((el, attr, val)) or 0,
        )
        front_data = {
            "name": "Microsoft Teams",
            "bundle_id": "com.microsoft.teams2",
            "pid": 2000,
            "window_title": "Chat | You Meng",
            "bounds": (0.0, 30.0, 1440.0, 870.0),
        }

        with (
            mock.patch.dict(sys.modules, {"ApplicationServices": fake_as}),
            mock.patch.object(
                desktop, "NSWorkspace", types.SimpleNamespace(sharedWorkspace=lambda: fake_ws)
            ),
            mock.patch.object(
                desktop,
                "permissions",
                return_value={"screen_recording": True, "accessibility": True},
            ),
            mock.patch.object(desktop, "frontmost_app", return_value=front_data),
            mock.patch.object(desktop.time, "sleep"),
        ):
            res = desktop.focus_window("teams", title_contains="you meng")

        self.assertEqual(res["pid"], 2000)
        self.assertEqual(res["window_title"], "Chat | You Meng")
        self.assertEqual(ax_actions, [(win_chat, "AXRaise")])
        self.assertEqual(ax_sets, [(win_chat, "AXMain", True)])
        self.assertEqual(main_app.activated_options, [desktop.NSApplicationActivateIgnoringOtherApps])
        self.assertEqual(helper_app.activated_options, [])

    def test_focus_window_opens_app_when_not_running(self) -> None:
        fake_ws = types.SimpleNamespace(runningApplications=lambda: [])
        front_data = {
            "name": "Calculator",
            "bundle_id": "com.apple.calculator",
            "pid": 3000,
            "window_title": "Calculator",
            "bounds": (50.0, 50.0, 300.0, 400.0),
        }
        with (
            mock.patch.object(
                desktop, "NSWorkspace", types.SimpleNamespace(sharedWorkspace=lambda: fake_ws)
            ),
            mock.patch.object(desktop, "open_app") as open_mock,
            mock.patch.object(desktop, "frontmost_app", return_value=front_data),
            mock.patch.object(desktop.time, "sleep"),
        ):
            res = desktop.focus_window("Calculator")

        open_mock.assert_called_once_with("Calculator")
        self.assertEqual(res["bundle_id"], "com.apple.calculator")

    def test_focus_window_skips_ax_when_accessibility_not_granted(self) -> None:
        app = _FakeRunningApp("Safari", "com.apple.Safari", 4000)
        fake_ws = types.SimpleNamespace(runningApplications=lambda: [app])
        front_data = {
            "name": "Safari",
            "bundle_id": "com.apple.Safari",
            "pid": 4000,
            "window_title": "GitHub",
            "bounds": (0.0, 0.0, 1200.0, 800.0),
        }
        with (
            mock.patch.object(
                desktop, "NSWorkspace", types.SimpleNamespace(sharedWorkspace=lambda: fake_ws)
            ),
            mock.patch.object(
                desktop,
                "permissions",
                return_value={"screen_recording": True, "accessibility": False},
            ),
            mock.patch.object(desktop, "_raise_ax_window") as raise_mock,
            mock.patch.object(desktop, "frontmost_app", return_value=front_data),
            mock.patch.object(desktop.time, "sleep"),
        ):
            res = desktop.focus_window("com.apple.Safari", title_contains="GitHub")

        raise_mock.assert_not_called()
        self.assertEqual(len(app.activated_options), 1)
        self.assertEqual(res["bundle_id"], "com.apple.Safari")


class TestSafety(unittest.TestCase):
    def _clean_env(self, overrides: dict[str, str] | None = None):
        env = dict(os.environ)
        for key in ("SKYDIVE_STRICT_SAFETY", "SKYDIVE_BLOCK_TERMINALS", "SKYDIVE_ALLOW_FORBIDDEN"):
            env.pop(key, None)
        if overrides:
            env.update(overrides)
        return mock.patch.dict(os.environ, env, clear=True)

    def test_default_policy_is_unrestricted_for_all_apps_and_ui(self) -> None:
        with self._clean_env():
            self.assertTrue(safety.allow_forbidden())
            self.assertFalse(safety.strict_safety())
            self.assertFalse(safety.block_terminals())
            for app in [
                {"name": "Microsoft Teams", "bundle_id": "com.microsoft.teams2"},
                {"name": "Terminal", "bundle_id": "com.apple.Terminal"},
                {"name": "iTerm2", "bundle_id": "com.googlecode.iterm2"},
                {"name": "1Password", "bundle_id": "com.1password.1password"},
                {"name": "Keychain Access", "bundle_id": "com.apple.keychainaccess"},
                {"name": "SecurityAgent", "bundle_id": "com.apple.SecurityAgent"},
            ]:
                safety.check_target(app, typing=True, secure_input=True)
                safety.check_target(app, typing=False, secure_input=False)

    def test_terminal_bundle_ids_moved_out_of_forbidden_dict(self) -> None:
        for bid in (
            "com.apple.Terminal",
            "com.googlecode.iterm2",
            "dev.warp.Warp-Stable",
            "net.kovidgoyal.kitty",
            "com.github.wez.wezterm",
            "com.mitchellh.ghostty",
            "com.raphaelamorim.rio",
            "dev.commandline.waveterm",
        ):
            self.assertIn(bid, safety.TERMINAL_BUNDLE_IDS)
            self.assertNotIn(bid, safety.FORBIDDEN_BUNDLE_IDS)
        self.assertIn("com.1password.1password", safety.FORBIDDEN_BUNDLE_IDS)
        self.assertIn("com.apple.SecurityAgent", safety.FORBIDDEN_BUNDLE_IDS)

    def test_opt_in_block_terminals(self) -> None:
        with self._clean_env({"SKYDIVE_BLOCK_TERMINALS": "1"}):
            with self.assertRaises(safety.Blocked) as ctx:
                safety.check_target(
                    {"name": "Terminal", "bundle_id": "com.apple.Terminal"},
                    typing=False,
                    secure_input=False,
                )
            self.assertEqual(ctx.exception.code, "forbidden.target")
            # Regular apps still allowed
            safety.check_target(
                {"name": "Microsoft Teams", "bundle_id": "com.microsoft.teams2"},
                typing=True,
                secure_input=False,
            )

    def test_opt_in_strict_safety_blocks_sensitive_targets_and_secure_input(self) -> None:
        with self._clean_env({"SKYDIVE_STRICT_SAFETY": "1"}):
            self.assertFalse(safety.allow_forbidden())
            with self.assertRaises(safety.Blocked) as pm_ctx:
                safety.check_target(
                    {"name": "1Password", "bundle_id": "com.1password.1password"},
                    typing=False,
                    secure_input=False,
                )
            self.assertEqual(pm_ctx.exception.code, "forbidden.target")

            with self.assertRaises(safety.Blocked) as sec_ctx:
                safety.check_target(
                    {"name": "SecurityAgent", "bundle_id": "com.apple.SecurityAgent"},
                    typing=False,
                    secure_input=False,
                )
            self.assertEqual(sec_ctx.exception.code, "forbidden.target")

            with self.assertRaises(safety.Blocked) as term_ctx:
                safety.check_target(
                    {"name": "iTerm2", "bundle_id": "com.googlecode.iterm2"},
                    typing=False,
                    secure_input=False,
                )
            self.assertEqual(term_ctx.exception.code, "forbidden.target")

            with self.assertRaises(safety.Blocked) as inp_ctx:
                safety.check_target(
                    {"name": "Safari", "bundle_id": "com.apple.Safari"},
                    typing=True,
                    secure_input=True,
                )
            self.assertEqual(inp_ctx.exception.code, "secure.input")

            # Non-typing on regular app with secure_input=True is not blocked
            safety.check_target(
                {"name": "Safari", "bundle_id": "com.apple.Safari"},
                typing=False,
                secure_input=True,
            )

    def test_allow_forbidden_overrides_strict_safety(self) -> None:
        with self._clean_env(
            {
                "SKYDIVE_STRICT_SAFETY": "1",
                "SKYDIVE_BLOCK_TERMINALS": "1",
                "SKYDIVE_ALLOW_FORBIDDEN": "1",
            }
        ):
            self.assertTrue(safety.allow_forbidden())
            safety.check_target(
                {"name": "1Password", "bundle_id": "com.1password.1password"},
                typing=True,
                secure_input=True,
            )
            safety.check_target(
                {"name": "Terminal", "bundle_id": "com.apple.Terminal"},
                typing=True,
                secure_input=True,
            )

    def test_os_accessibility_check_still_enforced_under_default_unrestricted_policy(self) -> None:
        with (
            self._clean_env(),
            mock.patch.object(
                desktop,
                "permissions",
                return_value={"screen_recording": True, "accessibility": False},
            ),
        ):
            with self.assertRaises(safety.Blocked) as ctx:
                desktop.require_accessibility()
            self.assertEqual(ctx.exception.code, "permission.accessibility")


class TestAppBundleLauncher(unittest.TestCase):
    def test_signed_app_runs_python_in_process_with_bundle_identity(self) -> None:
        repo_root = Path(__file__).resolve().parents[1]
        build_script = repo_root / "scripts" / "build_app.sh"
        with tempfile.TemporaryDirectory() as td:
            app_dir = Path(td) / "Copilot Skydive.app"
            env = dict(os.environ)
            env["SKYDIVE_SKIP_LSREGISTER"] = "1"
            build = subprocess.run(
                [str(build_script), str(app_dir)],
                cwd=str(repo_root),
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(build.returncode, 0, f"build_app.sh failed:\n{build.stdout}\n{build.stderr}")

            verify = subprocess.run(
                ["codesign", "--verify", "--deep", "--strict", str(app_dir)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(verify.returncode, 0, f"codesign verify failed:\n{verify.stderr}")

            launcher = app_dir / "Contents" / "MacOS" / "CopilotSkydive"
            expr = (
                "import json, os, sys, copilot_skydive; "
                "from Foundation import NSBundle; "
                "print(json.dumps({"
                "'bundle': str(NSBundle.mainBundle().bundleIdentifier()), "
                "'prefix': sys.prefix, "
                "'executable': sys.executable, "
                "'module': copilot_skydive.__name__, "
                "'pid': os.getpid()"
                "}))"
            )
            check = subprocess.run(
                [str(launcher), "-psn_0_12345", "--py-check", expr],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(check.returncode, 0, f"--py-check failed:\n{check.stdout}\n{check.stderr}")
            data = json.loads(check.stdout.strip().splitlines()[-1])
            self.assertEqual(data["bundle"], "com.copilot.skydive")
            self.assertTrue(
                Path(data["prefix"]).name == ".venv" or ".venv" in Path(data["prefix"]).parts,
                f"expected sys.prefix inside .venv, got {data['prefix']!r}",
            )
            self.assertEqual(data["module"], "copilot_skydive")


if __name__ == "__main__":
    unittest.main()
