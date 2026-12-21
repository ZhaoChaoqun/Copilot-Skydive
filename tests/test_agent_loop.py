"""Unit tests for Session C agent loop, closed-loop feedback, auto-escalation, and UI tools."""

from __future__ import annotations

import asyncio
import json
import os
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

from PIL import Image

from copilot_skydive import actions, cli, desktop, grounding, realtime, voice


def _fake_geo() -> desktop.Geometry:
    return desktop.Geometry(
        screen_w=1920,
        screen_h=1080,
        img_w=1920,
        img_h=1080,
        ox=0.0,
        oy=0.0,
    )


def _fake_image() -> Image.Image:
    return Image.new("RGB", (1920, 1080), color=(30, 30, 30))


class _FakeOverlay:
    def __init__(self) -> None:
        self.statuses: list[str] = []
        self.pointers: list[tuple[float, float, bool]] = []
        self.cards: list[tuple[str, float, float, str]] = []
        self.cleared_cards = 0

    def status(self, text: str) -> None:
        self.statuses.append(text)

    def pointer(self, x: float, y: float, click: bool = False) -> None:
        self.pointers.append((x, y, click))

    def card(self, text: str, x: float, y: float, title: str = "") -> None:
        self.cards.append((text, x, y, title))

    def clear_cards(self) -> None:
        self.cleared_cards += 1

    def user(self, text: str) -> None:
        pass

    def say(self, text: str, append: bool = False) -> None:
        pass

    def summary_card(self, text: str, append: bool = False, done: bool = False) -> None:
        pass

    def clear_summary(self) -> None:
        pass


def _make_fake_ui_tree() -> types.ModuleType:
    mod = types.ModuleType("copilot_skydive.ui_tree")
    mod.inspect_ui = mock.MagicMock(
        return_value={
            "ok": True,
            "app": "Microsoft Teams",
            "window_title": "Calendar",
            "focused": {"id": 3, "role": "AXTextField", "title": "Search"},
            "elements": [
                {"id": 12, "role": "AXButton", "title": "聊天", "center": [16, 47]},
                {"id": 15, "role": "AXTextField", "title": "Search", "center": [500, 32]},
            ],
            "text": "#12 AXButton '聊天' (16,47)\n#15 AXTextField 'Search' (500,32)",
        }
    )
    mod.get_cached_element = mock.MagicMock(
        side_effect=lambda pid, elem_id: (
            {"id": 12, "role": "AXButton", "title": "聊天", "center": [16, 47]}
            if elem_id == 12
            else None
        )
    )
    mod.element_at = mock.MagicMock(
        return_value={"id": 7, "role": "AXGroup", "title": "Activity"}
    )
    mod.list_menus = mock.MagicMock(
        return_value=[{"menu": "File", "items": ["New Window", "Close"]}]
    )
    mod.click_menu = mock.MagicMock(
        return_value={"ok": True, "output": "clicked File > New Window"}
    )
    return mod


class TestDefaultsAndPrompts(unittest.TestCase):
    def test_default_vad_silence_is_450ms(self) -> None:
        ov = _FakeOverlay()
        sess = voice.VoiceSession(ov, log=lambda *_: None)
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("SKYDIVE_VAD_SILENCE_MS", None)
            os.environ.pop("SKYDIVE_VAD", None)
            sess._backend = "voicelive"
            td_vl = sess._build_turn_detection()
            self.assertEqual(td_vl["type"], "azure_semantic_vad")
            self.assertEqual(td_vl["silence_duration_ms"], 450)

            sess._backend = "realtime"
            td_rt = sess._build_turn_detection()
            self.assertEqual(td_rt["type"], "server_vad")
            self.assertEqual(td_rt["silence_duration_ms"], 450)

    def test_default_keep_screenshots_is_2(self) -> None:
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("SKYDIVE_KEEP_SCREENSHOTS", None)
            self.assertEqual(voice.actions_keep(), 2)
        if "SKYDIVE_KEEP_SCREENSHOTS" not in os.environ:
            self.assertEqual(realtime.KEEP_SCREENSHOTS, 2)

    def test_session_tools_include_new_ui_tools_and_click_element_id(self) -> None:
        voice_tools = {t["name"]: t for t in voice.VoiceSession._session_tools()}
        rt_tools = {t["name"]: t for t in realtime._session_config()["tools"]}
        for name in ("inspect_ui", "menu_action", "manage_windows"):
            self.assertIn(name, voice_tools)
            self.assertIn(name, rt_tools)
        click_props = voice_tools["click"]["parameters"]["properties"]
        self.assertIn("element_id", click_props)
        self.assertEqual(click_props["element_id"]["type"], "integer")

    def test_prompts_are_unrestricted_and_general_purpose(self) -> None:
        for prompt in (voice.VOICE_PROMPT, realtime.SYSTEM_PROMPT):
            for expected in ("inspect_ui", "menu_action", "manage_windows", "ui_changed", "no_effect"):
                self.assertIn(expected, prompt)
            for forbidden in (
                "off-limits",
                "Terminals, password managers, and system security dialogs are blocked",
                "Never enter passwords",
            ):
                self.assertNotIn(forbidden, prompt)


class TestAccessibilityPreflight(unittest.IsolatedAsyncioTestCase):
    async def test_preflight_warns_and_prompts_when_accessibility_missing(self) -> None:
        ov = _FakeOverlay()
        sess = voice.VoiceSession(ov, log=lambda *_: None)
        prompt_mock = mock.MagicMock(return_value=False)
        with (
            mock.patch.object(
                desktop, "permissions", return_value={"accessibility": False, "screen_recording": True}
            ),
            mock.patch.object(desktop, "prompt_accessibility", prompt_mock, create=True),
            mock.patch.object(voice.telemetry, "event") as ev_mock,
        ):
            perms = await sess._check_permissions()

        self.assertFalse(perms["accessibility"])
        self.assertTrue(sess._accessibility_missing)
        prompt_mock.assert_called_once()
        self.assertIn(voice._ACCESSIBILITY_WARNING, ov.statuses)
        ev_mock.assert_any_call(
            "startup.permissions", accessibility=False, screen_recording=True
        )

    async def test_preflight_clean_when_accessibility_granted(self) -> None:
        ov = _FakeOverlay()
        sess = voice.VoiceSession(ov, log=lambda *_: None)
        prompt_mock = mock.MagicMock(return_value=True)
        with (
            mock.patch.object(
                desktop, "permissions", return_value={"accessibility": True, "screen_recording": True}
            ),
            mock.patch.object(desktop, "prompt_accessibility", prompt_mock, create=True),
            mock.patch.object(voice.telemetry, "event") as ev_mock,
        ):
            perms = await sess._check_permissions()

        self.assertTrue(perms["accessibility"])
        self.assertFalse(sess._accessibility_missing)
        prompt_mock.assert_not_called()
        self.assertNotIn(voice._ACCESSIBILITY_WARNING, ov.statuses)
        ev_mock.assert_any_call(
            "startup.permissions", accessibility=True, screen_recording=True
        )


class TestCancellationRace(unittest.IsolatedAsyncioTestCase):
    async def test_cancel_during_resolve_never_clicks_or_draws_pointer(self) -> None:
        ov = _FakeOverlay()
        sess = voice.VoiceSession(ov, log=lambda *_: None)
        geo = _fake_geo()
        im = _fake_image()
        guard = actions.InterruptGuard()

        async def slow_resolve(*args, **kwargs):
            await asyncio.sleep(0.01)
            sess.cancel.set()
            return {"target": "聊天", "x": 14, "y": 131}

        with (
            mock.patch.object(actions, "resolve", side_effect=slow_resolve),
            mock.patch.object(actions, "execute") as exec_mock,
        ):
            res = await sess._run_one("click", {"target": "聊天"}, geo, im, 42, guard)

        self.assertEqual(res["status"], "error")
        self.assertEqual(res["code"], "user.interrupted")
        exec_mock.assert_not_called()
        self.assertEqual(ov.pointers, [])

    async def test_cancel_during_escalation_resolve_never_reexecutes(self) -> None:
        ov = _FakeOverlay()
        sess = voice.VoiceSession(ov, log=lambda *_: None)
        geo = _fake_geo()
        im = _fake_image()
        guard = actions.InterruptGuard()
        call_n = 0

        async def fake_resolve(name, args, frame, g, pid, escalate=False, exclude_coords=None):
            nonlocal call_n
            call_n += 1
            if not escalate:
                grounding.last_source = "holo:holo3-35b"
                return {"target": "聊天", "x": 14, "y": 131}
            sess.cancel.set()
            grounding.last_source = "chat:gpt-5.4"
            return {"target": "聊天", "x": 16, "y": 47}

        with (
            mock.patch.object(actions, "resolve", side_effect=fake_resolve),
            mock.patch.object(actions, "execute", return_value={"status": "ok", "output": "clicked"}) as exec_mock,
            mock.patch.object(desktop, "frame_stamp", return_value=1),
            mock.patch.object(desktop, "wait_settled_info", return_value=(120.0, False)),
            mock.patch.object(actions, "hit_element_at", return_value={"role": "AXGroup", "title": "Wrong"}),
        ):
            res = await sess._run_one("click", {"target": "聊天"}, geo, im, 42, guard)

        self.assertEqual(call_n, 2)
        self.assertEqual(exec_mock.call_count, 1)
        self.assertEqual(len(ov.pointers), 1)
        self.assertEqual(res["status"], "error")
        self.assertEqual(res["code"], "user.interrupted")


class TestClosedLoopFeedbackAndEscalation(unittest.IsolatedAsyncioTestCase):
    async def test_no_effect_feedback_includes_ui_changed_hit_and_warning(self) -> None:
        ov = _FakeOverlay()
        sess = voice.VoiceSession(ov, log=lambda *_: None)
        geo = _fake_geo()
        im = _fake_image()
        guard = actions.InterruptGuard()
        hit_info = {"id": 7, "role": "AXButton", "title": "22"}

        async def fake_resolve(name, args, frame, g, pid, escalate=False, exclude_coords=None):
            grounding.last_source = "chat:gpt-5.4"
            return {"target": "23", "x": 100, "y": 200}

        with (
            mock.patch.object(actions, "resolve", side_effect=fake_resolve),
            mock.patch.object(actions, "execute", return_value={"status": "ok", "output": "clicked at (100, 200)"}),
            mock.patch.object(desktop, "frame_stamp", return_value=1),
            mock.patch.object(desktop, "wait_settled_info", return_value=(120.0, False)),
            mock.patch.object(actions, "hit_element_at", return_value=hit_info),
        ):
            res = await sess._run_one("click", {"target": "23"}, geo, im, 42, guard)

        self.assertEqual(res["status"], "no_effect")
        self.assertIs(res["ui_changed"], False)
        self.assertEqual(res["hit_element"], hit_info)
        self.assertIn("Do NOT assume this succeeded", res["warning"])
        self.assertIn((100, 200), sess.failed_coords["23"])

    async def test_holo_click_no_effect_auto_escalates_once_and_succeeds(self) -> None:
        ov = _FakeOverlay()
        sess = voice.VoiceSession(ov, log=lambda *_: None)
        geo = _fake_geo()
        im = _fake_image()
        guard = actions.InterruptGuard()
        resolve_calls: list[dict] = []

        async def fake_resolve(name, args, frame, g, pid, escalate=False, exclude_coords=None):
            resolve_calls.append({"escalate": escalate, "exclude_coords": exclude_coords})
            if not escalate:
                grounding.last_source = "holo:holo3-35b"
                return {"target": "聊天", "x": 14, "y": 131}
            grounding.last_source = "chat:gpt-5.4"
            return {"target": "聊天", "x": 16, "y": 47}

        hit_seq = [
            {"id": 5, "role": "AXButton", "title": "活动"},
            {"id": 12, "role": "AXButton", "title": "聊天"},
        ]

        with (
            mock.patch.object(actions, "resolve", side_effect=fake_resolve),
            mock.patch.object(
                actions,
                "execute",
                side_effect=lambda n, a, g, gd: {"status": "ok", "output": f"clicked ({a['x']},{a['y']})"},
            ) as exec_mock,
            mock.patch.object(desktop, "frame_stamp", side_effect=[1, 2]),
            mock.patch.object(desktop, "wait_settled_info", side_effect=[(120.0, False), (95.0, True)]),
            mock.patch.object(actions, "hit_element_at", side_effect=hit_seq),
            mock.patch.object(
                desktop,
                "frontmost_app",
                return_value={"name": "Microsoft Teams", "window_title": "Chat", "pid": 42},
            ),
            mock.patch.object(voice.telemetry, "event") as ev_mock,
        ):
            res = await sess._run_one("click", {"target": "聊天"}, geo, im, 42, guard)

        self.assertEqual(len(resolve_calls), 2)
        self.assertFalse(resolve_calls[0]["escalate"])
        self.assertTrue(resolve_calls[1]["escalate"])
        self.assertEqual(resolve_calls[1]["exclude_coords"], [(14, 131)])
        self.assertEqual(exec_mock.call_count, 2)
        self.assertEqual(exec_mock.call_args_list[0].args[1]["x"], 14)
        self.assertEqual(exec_mock.call_args_list[0].args[1]["y"], 131)
        self.assertEqual(exec_mock.call_args_list[1].args[1]["x"], 16)
        self.assertEqual(exec_mock.call_args_list[1].args[1]["y"], 47)
        self.assertEqual(res["status"], "ok")
        self.assertIs(res["ui_changed"], True)
        self.assertIs(res["escalated"], True)
        self.assertEqual(res["hit_element"], hit_seq[1])
        self.assertEqual(res["frontmost_after"], 'Microsoft Teams — "Chat"')
        ev_mock.assert_any_call(
            "action.escalate", target="聊天", failed_xy=[14, 131], hit=hit_seq[0]
        )

    async def test_holo_escalation_skips_reclick_if_new_coord_within_8px(self) -> None:
        ov = _FakeOverlay()
        sess = voice.VoiceSession(ov, log=lambda *_: None)
        geo = _fake_geo()
        im = _fake_image()
        guard = actions.InterruptGuard()

        async def fake_resolve(name, args, frame, g, pid, escalate=False, exclude_coords=None):
            if not escalate:
                grounding.last_source = "holo:holo3-35b"
                return {"target": "聊天", "x": 14, "y": 131}
            grounding.last_source = "chat:gpt-5.4"
            return {"target": "聊天", "x": 16, "y": 134}  # ~3.6 px away

        with (
            mock.patch.object(actions, "resolve", side_effect=fake_resolve),
            mock.patch.object(actions, "execute", return_value={"status": "ok"}) as exec_mock,
            mock.patch.object(desktop, "frame_stamp", return_value=1),
            mock.patch.object(desktop, "wait_settled_info", return_value=(100.0, False)),
            mock.patch.object(actions, "hit_element_at", return_value={"role": "AXGroup"}),
        ):
            res = await sess._run_one("click", {"target": "聊天"}, geo, im, 42, guard)

        self.assertEqual(exec_mock.call_count, 1)
        self.assertEqual(res["status"], "no_effect")
        self.assertIs(res["ui_changed"], False)
        self.assertNotIn("escalated", res)

    async def test_holo_escalation_at_most_once_and_accumulates_failed_coords(self) -> None:
        ov = _FakeOverlay()
        sess = voice.VoiceSession(ov, log=lambda *_: None)
        geo = _fake_geo()
        im = _fake_image()
        guard = actions.InterruptGuard()
        resolve_calls: list[dict] = []

        async def fake_resolve(name, args, frame, g, pid, escalate=False, exclude_coords=None):
            resolve_calls.append({"escalate": escalate, "exclude_coords": exclude_coords})
            if not escalate:
                grounding.last_source = "holo:holo3-35b"
                return {"target": "聊天", "x": 14, "y": 131}
            grounding.last_source = "chat:gpt-5.4"
            return {"target": "聊天", "x": 16, "y": 47}

        with (
            mock.patch.object(actions, "resolve", side_effect=fake_resolve),
            mock.patch.object(actions, "execute", return_value={"status": "ok"}) as exec_mock,
            mock.patch.object(desktop, "frame_stamp", side_effect=[1, 2]),
            mock.patch.object(desktop, "wait_settled_info", side_effect=[(120.0, False), (120.0, False)]),
            mock.patch.object(actions, "hit_element_at", return_value={"role": "AXGroup"}),
        ):
            res = await sess._run_one("click", {"target": "聊天"}, geo, im, 42, guard)

        self.assertEqual(len(resolve_calls), 2)
        self.assertEqual(exec_mock.call_count, 2)
        self.assertEqual(res["status"], "no_effect")
        self.assertIs(res["ui_changed"], False)
        self.assertIs(res["escalated"], True)
        self.assertEqual(sess.failed_coords["聊天"], [(14, 131), (16, 47)])

    async def test_run_calls_surfaces_no_effect_and_refreshes_screenshot(self) -> None:
        ov = _FakeOverlay()
        sess = voice.VoiceSession(ov, log=lambda *_: None)
        geo = _fake_geo()
        im = _fake_image()
        sess.frame = (geo, im, 42)
        sent_items: list[dict] = []

        class _FakeRT:
            async def add_item(self, item: dict) -> None:
                sent_items.append(item)

        sess.rt = _FakeRT()
        no_effect_res = {
            "status": "no_effect",
            "ui_changed": False,
            "hit_element": {"id": 5, "role": "AXButton", "title": "活动"},
            "warning": actions.NO_EFFECT_HINT,
        }

        with (
            mock.patch.object(desktop, "cursor", return_value=(100.0, 100.0)),
            mock.patch.object(sess, "_run_one", new=mock.AsyncMock(return_value=no_effect_res)),
            mock.patch.object(sess, "_screenshot_item", new=mock.AsyncMock()) as shot_mock,
            mock.patch.object(sess, "_respond", new=mock.AsyncMock()) as resp_mock,
            mock.patch.object(voice.local_ground, "invalidate_ax_cache") as inv_mock,
            mock.patch.object(voice.local_ground, "pre_ax_async"),
            mock.patch.object(desktop, "frame_stamp", return_value=1),
        ):
            await sess._run_calls([
                {"call_id": "call_1", "name": "click", "arguments": json.dumps({"target": "聊天"})}
            ])

        self.assertEqual(len(sent_items), 1)
        payload = json.loads(sent_items[0]["output"])
        self.assertEqual(payload["status"], "no_effect")
        self.assertIs(payload["ui_changed"], False)
        inv_mock.assert_called_once()
        shot_mock.assert_awaited_once_with(fresh=False)
        resp_mock.assert_awaited_once()


class TestNewToolsAndResolve(unittest.IsolatedAsyncioTestCase):
    async def test_inspect_ui_menu_action_manage_windows_and_element_id_click(self) -> None:
        fake_ui_tree = _make_fake_ui_tree()
        ov = _FakeOverlay()
        sess = voice.VoiceSession(ov, log=lambda *_: None)
        geo = _fake_geo()
        im = _fake_image()
        guard = actions.InterruptGuard()

        list_windows_mock = mock.MagicMock(
            return_value=[
                {
                    "name": "Microsoft Teams",
                    "bundle_id": "com.microsoft.teams2",
                    "pid": 42,
                    "window_title": "Chat",
                    "window_id": 101,
                    "bounds": [0, 0, 1440, 900],
                    "display_index": 0,
                }
            ]
        )
        focus_window_mock = mock.MagicMock(
            return_value={"ok": True, "output": "focused Microsoft Teams"}
        )

        with (
            mock.patch.dict(sys.modules, {"copilot_skydive.ui_tree": fake_ui_tree}),
            mock.patch.object(desktop, "list_windows", list_windows_mock, create=True),
            mock.patch.object(desktop, "focus_window", focus_window_mock, create=True),
            mock.patch.object(desktop, "frame_stamp", return_value=1),
            mock.patch.object(desktop, "wait_settled_info", return_value=(50.0, True)),
            mock.patch.object(
                desktop,
                "frontmost_app",
                return_value={"name": "Microsoft Teams", "window_title": "Chat", "pid": 42},
            ),
            mock.patch.object(actions, "execute", return_value={"status": "ok", "output": "clicked"}) as exec_mock,
            mock.patch.object(grounding, "locate") as locate_mock,
        ):
            # 1. inspect_ui
            r_inspect = await sess._run_one(
                "inspect_ui", {"query": "聊天", "max_elements": 40}, geo, im, 42, guard
            )
            self.assertEqual(r_inspect["status"], "ok")
            self.assertEqual(r_inspect["count"], 2)
            self.assertEqual(r_inspect["app"], "Microsoft Teams")
            fake_ui_tree.inspect_ui.assert_called_once_with(
                42, geo, max_elements=40, region=None, query="聊天"
            )

            # 2. menu_action list + click
            r_mlist = await sess._run_one("menu_action", {"action": "list"}, geo, im, 42, guard)
            self.assertEqual(r_mlist["status"], "ok")
            self.assertEqual(r_mlist["count"], 1)

            r_mclick = await sess._run_one(
                "menu_action", {"action": "click", "path": "File > New Window"}, geo, im, 42, guard
            )
            self.assertEqual(r_mclick["status"], "ok")
            self.assertIs(r_mclick["ui_changed"], True)
            fake_ui_tree.click_menu.assert_called_once_with(42, "File > New Window")

            # 3. manage_windows list + focus
            r_wlist = await sess._run_one("manage_windows", {"action": "list"}, geo, im, 42, guard)
            self.assertEqual(r_wlist["status"], "ok")
            self.assertEqual(r_wlist["count"], 1)

            r_wfocus = await sess._run_one(
                "manage_windows",
                {"action": "focus", "app": "Microsoft Teams", "title_contains": "Chat"},
                geo,
                im,
                42,
                guard,
            )
            self.assertEqual(r_wfocus["status"], "ok")
            self.assertIs(r_wfocus["ui_changed"], True)
            self.assertEqual(r_wfocus["frontmost_after"], 'Microsoft Teams — "Chat"')
            focus_window_mock.assert_called_once_with("Microsoft Teams", title_contains="Chat")

            # 4. click(element_id=12) and click(target="#12") resolve from ui_tree cache without grounding.locate
            r_click_id = await sess._run_one("click", {"element_id": 12}, geo, im, 42, guard)
            self.assertEqual(r_click_id["status"], "ok")
            self.assertEqual(exec_mock.call_args_list[0].args[1]["x"], 16)
            self.assertEqual(exec_mock.call_args_list[0].args[1]["y"], 47)

            r_click_hash = await sess._run_one("click", {"target": "#12"}, geo, im, 42, guard)
            self.assertEqual(r_click_hash["status"], "ok")
            self.assertEqual(exec_mock.call_args_list[1].args[1]["x"], 16)
            self.assertEqual(exec_mock.call_args_list[1].args[1]["y"], 47)
            locate_mock.assert_not_called()

    async def test_resolve_forwards_escalate_and_exclude_coords_when_supported(self) -> None:
        geo = _fake_geo()
        im = _fake_image()
        captured: dict = {}

        async def new_locate(frame, target, *, geo=None, pid=0, escalate=False, exclude_coords=None):
            captured.update({"escalate": escalate, "exclude_coords": exclude_coords})
            return (16, 47)

        with mock.patch.object(grounding, "locate", new=new_locate):
            res = await actions.resolve(
                "click",
                {"target": "聊天"},
                im,
                geo,
                42,
                escalate=True,
                exclude_coords=[(14, 131)],
            )
        self.assertEqual((res["x"], res["y"]), (16, 47))
        self.assertTrue(captured["escalate"])
        self.assertEqual(captured["exclude_coords"], [(14, 131)])

    async def test_resolve_premerge_signature_guard_drops_unsupported_kwargs(self) -> None:
        geo = _fake_geo()
        im = _fake_image()

        async def legacy_locate(frame, target, *, geo=None, pid=0):
            return (16, 47)

        with mock.patch.object(grounding, "locate", new=legacy_locate):
            res = await actions.resolve(
                "click",
                {"target": "聊天"},
                im,
                geo,
                42,
                escalate=True,
                exclude_coords=[(14, 131)],
            )
        self.assertEqual((res["x"], res["y"]), (16, 47))


class TestRealtimeRunTask(unittest.IsolatedAsyncioTestCase):
    async def test_run_task_dispatches_ui_tools_and_surfaces_closed_loop_feedback(self) -> None:
        fake_ui_tree = _make_fake_ui_tree()
        geo = _fake_geo()
        im = _fake_image()
        sent_items: list[dict] = []

        responses = iter([
            {
                "status": "completed",
                "output": [
                    {
                        "type": "function_call",
                        "call_id": "c1",
                        "name": "inspect_ui",
                        "arguments": json.dumps({"query": "聊天"}),
                    },
                    {
                        "type": "function_call",
                        "call_id": "c2",
                        "name": "click",
                        "arguments": json.dumps({"target": "聊天"}),
                    },
                ],
            },
            {
                "status": "completed",
                "output": [
                    {
                        "type": "function_call",
                        "call_id": "c3",
                        "name": "finish",
                        "arguments": json.dumps({"success": True, "summary": "Opened chat"}),
                    }
                ],
            },
        ])

        class _FakeRT:
            def __init__(self, ws) -> None:
                self.usage = {"input_tokens": 10, "output_tokens": 5}

            async def expect(self, kind: str) -> dict:
                return {"type": kind}

            async def send(self, payload: dict) -> None:
                pass

            async def add_item(self, item: dict) -> None:
                sent_items.append(item)

            async def delete_item(self, item_id: str) -> None:
                pass

            async def respond_with_recovery(self) -> dict:
                return next(responses)

        class _FakeWS:
            async def __aenter__(self):
                return self

            async def __aexit__(self, exc_type, exc, tb):
                return False

        async def fake_resolve(name, args, frame, g, pid, escalate=False, exclude_coords=None):
            if not escalate:
                grounding.last_source = "holo:holo3-35b"
                return {"target": "聊天", "x": 14, "y": 131}
            grounding.last_source = "chat:gpt-5.4"
            return {"target": "聊天", "x": 16, "y": 47}

        with (
            mock.patch.dict(sys.modules, {"copilot_skydive.ui_tree": fake_ui_tree}),
            mock.patch.object(realtime, "_target", return_value=("wss://example.test/rt", {})),
            mock.patch.object(realtime, "connect", return_value=_FakeWS()),
            mock.patch.object(realtime, "Realtime", _FakeRT),
            mock.patch.object(desktop, "cursor", return_value=(100.0, 100.0)),
            mock.patch.object(desktop, "capture_frame", return_value=(b"\xff\xd8\xff", geo, im)),
            mock.patch.object(
                desktop,
                "frontmost_app",
                return_value={"name": "Microsoft Teams", "window_title": "Chat", "pid": 42},
            ),
            mock.patch.object(desktop, "frame_stamp", side_effect=[1, 2]),
            mock.patch.object(desktop, "wait_settled_info", side_effect=[(120.0, False), (80.0, True)]),
            mock.patch.object(actions, "observation_text", return_value="Display 1920x1080"),
            mock.patch.object(actions, "resolve", side_effect=fake_resolve),
            mock.patch.object(actions, "execute", return_value={"status": "ok", "output": "clicked"}),
            mock.patch.object(desktop, "move"),
            mock.patch("copilot_skydive.local_ground.pre_ocr_async"),
            mock.patch("copilot_skydive.local_ground.invalidate_ax_cache"),
        ):
            desktop.last_ocr_image = None
            task_res = await realtime.run_task("Open chat in Teams", max_steps=5, log=lambda *_: None)

        self.assertTrue(task_res.success)
        outputs = {
            it["call_id"]: json.loads(it["output"])
            for it in sent_items
            if it.get("type") == "function_call_output"
        }
        self.assertEqual(outputs["c1"]["status"], "ok")
        self.assertEqual(outputs["c1"]["count"], 2)
        self.assertEqual(outputs["c2"]["status"], "ok")
        self.assertIs(outputs["c2"]["ui_changed"], True)
        self.assertIs(outputs["c2"]["escalated"], True)
        self.assertIn("hit_element", outputs["c2"])


class TestVoicePreferencesAndCli(unittest.TestCase):
    def test_resolve_voice_enabled_precedence_and_persistence(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            prefs = Path(td) / "prefs.json"
            base_env = {"SKYDIVE_PREFS_PATH": str(prefs)}
            with mock.patch.dict(os.environ, base_env, clear=False):
                os.environ.pop("SKYDIVE_VOICE", None)
                os.environ.pop("SKYDIVE_TEXT_ONLY", None)

                # Missing prefs -> default True
                self.assertIsNone(voice.load_voice_enabled())
                self.assertTrue(voice.resolve_voice_enabled())

                # Corrupt JSON is fail-safe -> None / default True
                prefs.write_text("{corrupt json", encoding="utf-8")
                self.assertIsNone(voice.load_voice_enabled())
                self.assertTrue(voice.resolve_voice_enabled())

                # Saving preserves unrelated keys and persists boolean
                prefs.write_text(json.dumps({"other": 123}), encoding="utf-8")
                self.assertTrue(voice.save_voice_enabled(False))
                self.assertIs(voice.load_voice_enabled(), False)
                saved = json.loads(prefs.read_text(encoding="utf-8"))
                self.assertEqual(saved["other"], 123)
                self.assertIs(saved["voice_enabled"], False)
                self.assertFalse(voice.resolve_voice_enabled())

                # audio_file test mode stays unmuted unless explicitly overridden
                self.assertTrue(voice.resolve_voice_enabled(None, audio_file="sample.pcm"))
                self.assertFalse(voice.resolve_voice_enabled(False, audio_file="sample.pcm"))

                # Env overrides prefs.json
                with mock.patch.dict(os.environ, {"SKYDIVE_VOICE": "1"}):
                    self.assertTrue(voice.resolve_voice_enabled())
                    # Explicit CLI flag overrides env
                    self.assertFalse(voice.resolve_voice_enabled(False))

                with mock.patch.dict(os.environ, {"SKYDIVE_VOICE": "0"}):
                    self.assertFalse(voice.resolve_voice_enabled())
                    self.assertTrue(voice.resolve_voice_enabled(True))

                self.assertTrue(voice.save_voice_enabled(True))
                with mock.patch.dict(os.environ, {"SKYDIVE_TEXT_ONLY": "1"}):
                    self.assertFalse(voice.resolve_voice_enabled())
                    self.assertTrue(voice.resolve_voice_enabled(True))

    def test_cli_voice_flags_and_status_voice_enabled(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            prefs = Path(td) / "prefs.json"
            with mock.patch.dict(os.environ, {"SKYDIVE_PREFS_PATH": str(prefs)}, clear=False):
                os.environ.pop("SKYDIVE_VOICE", None)
                os.environ.pop("SKYDIVE_TEXT_ONLY", None)
                voice.save_voice_enabled(False)

                with (
                    mock.patch.object(desktop, "permissions", return_value={"accessibility": True, "screen_recording": True}),
                    mock.patch.object(desktop, "geometry", return_value=_fake_geo()),
                    mock.patch.object(desktop, "frontmost_app", return_value={"name": "Finder", "pid": 1}),
                ):
                    st = cli.status()
                self.assertIs(st["voice_enabled"], False)

                # CLI --text-only, --no-voice, --voice, and omitted flag forward to voice.main
                for argv, expected in (
                    (["copilot-skydive", "voice", "--text-only"], False),
                    (["copilot-skydive", "voice", "--no-voice"], False),
                    (["copilot-skydive", "voice", "--voice"], True),
                    (["copilot-skydive", "voice"], None),
                ):
                    with (
                        mock.patch.object(sys, "argv", argv),
                        mock.patch.object(voice, "main") as vm,
                    ):
                        cli.main()
                    vm.assert_called_once_with(None, False, voice_enabled=expected)


if __name__ == "__main__":
    unittest.main()
