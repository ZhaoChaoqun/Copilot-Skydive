"""Unit tests for ui_tree, local_ground upgrades, and grounding escalation."""

from __future__ import annotations

import asyncio
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import ApplicationServices as AS
from PIL import Image

from copilot_skydive import desktop, grounding, local_ground, safety, telemetry, ui_tree


class _Pt:
    def __init__(self, x: float, y: float):
        self.x = x
        self.y = y


class _Sz:
    def __init__(self, width: float, height: float):
        self.width = width
        self.height = height


class _MockAXNode:
    """In-memory stand-in for an AXUIElement."""

    def __init__(
        self,
        role: str,
        *,
        title: str | None = None,
        description: str | None = None,
        placeholder: str | None = None,
        value=None,
        help_text: str | None = None,
        pos: tuple[float, float] | None = None,
        size: tuple[float, float] | None = None,
        enabled: bool | None = True,
        selected: bool | None = None,
        focused: bool | None = None,
        children: list[_MockAXNode] | None = None,
        cmd_char: str | None = None,
        cmd_mods: int | None = None,
        extra: dict | None = None,
    ):
        self.attrs: dict = {"AXRole": role}
        if title is not None:
            self.attrs["AXTitle"] = title
        if description is not None:
            self.attrs["AXDescription"] = description
        if placeholder is not None:
            self.attrs["AXPlaceholderValue"] = placeholder
        if value is not None:
            self.attrs["AXValue"] = value
        if help_text is not None:
            self.attrs["AXHelp"] = help_text
        if pos is not None:
            self.attrs["AXPosition"] = ("pt", _Pt(*pos))
        if size is not None:
            self.attrs["AXSize"] = ("sz", _Sz(*size))
        if enabled is not None:
            self.attrs["AXEnabled"] = enabled
        if selected is not None:
            self.attrs["AXSelected"] = selected
        if focused is not None:
            self.attrs["AXFocused"] = focused
        if cmd_char is not None:
            self.attrs["AXMenuItemCmdChar"] = cmd_char
        if cmd_mods is not None:
            self.attrs["AXMenuItemCmdModifiers"] = cmd_mods
        if extra:
            self.attrs.update(extra)
        self.children: list[_MockAXNode] = list(children or [])
        self.attrs["AXChildren"] = self.children
        for child in self.children:
            child.attrs["AXParent"] = self


def _make_ax_patches(
    *,
    trusted: bool = True,
    app_node: _MockAXNode | None = None,
    hit_node: _MockAXNode | None = None,
    press_log: list[_MockAXNode] | None = None,
    set_log: list[tuple[object, str, object]] | None = None,
    press_err: int = 0,
):
    def _copy_attr(el, name, _unused):
        if isinstance(el, _MockAXNode) and name in el.attrs:
            return 0, el.attrs[name]
        return -25212, None

    def _get_val(val, kind, _unused):
        if isinstance(val, tuple) and len(val) == 2:
            tag, obj = val
            if tag == "pt" and kind == AS.kAXValueCGPointType:
                return True, obj
            if tag == "sz" and kind == AS.kAXValueCGSizeType:
                return True, obj
        return False, None

    def _set_attr(el, name, val):
        if set_log is not None:
            set_log.append((el, name, val))
        return 0

    def _at_pos(_app, _x, _y, _unused):
        if hit_node is None:
            return -25212, None
        return 0, hit_node

    def _perform(el, action):
        if action == "AXPress" and press_log is not None:
            press_log.append(el)
        return press_err

    return [
        mock.patch.object(AS, "AXIsProcessTrusted", return_value=trusted),
        mock.patch.object(AS, "AXUIElementCreateApplication", return_value=app_node),
        mock.patch.object(AS, "AXUIElementCopyAttributeValue", side_effect=_copy_attr),
        mock.patch.object(AS, "AXValueGetValue", side_effect=_get_val),
        mock.patch.object(AS, "AXUIElementSetAttributeValue", side_effect=_set_attr),
        mock.patch.object(AS, "AXUIElementCopyElementAtPosition", side_effect=_at_pos),
        mock.patch.object(AS, "AXUIElementPerformAction", side_effect=_perform),
    ]


class LocalGroundUpgradeTests(unittest.TestCase):
    def setUp(self):
        local_ground.invalidate_ax_cache()
        with ui_tree._ui_cache_lock:
            ui_tree._ui_cache.clear()
        with ui_tree._electron_ax_lock:
            ui_tree._electron_ax_ts.clear()
        self.geo = desktop.Geometry(screen_w=960.0, screen_h=600.0, img_w=960, img_h=600)
        self.im = Image.new("RGB", (960, 600), "white")

    def tearDown(self):
        local_ground.invalidate_ax_cache()

    def _locate_with_ax(self, target: str, cands: list[local_ground.Candidate], pid: int = 4242):
        with (
            mock.patch.object(desktop, "last_ocr_image", None),
            mock.patch.object(desktop, "frame_stamp", return_value=None),
            mock.patch.object(local_ground, "ax_elements", return_value=cands),
            mock.patch.object(local_ground, "ocr_cached", return_value=[]),
        ):
            return local_ground.locate(self.im, target, geo=self.geo, pid=pid)

    def test_search_fuzzy_and_placeholder_matching(self):
        cands = [
            local_ground.Candidate("搜索或询问 Copilot (⌘ E)", (300, 10, 724, 42), "AXComboBox"),
            local_ground.Candidate("聊天", (4, 35, 28, 59), "AXCheckBox"),
            local_ground.Candidate("日历", (4, 75, 28, 99), "AXCheckBox"),
        ]
        hit_zh = self._locate_with_ax("搜索", cands)
        self.assertIsNotNone(hit_zh)
        self.assertEqual(hit_zh[0], (512, 26))
        self.assertIn("AXComboBox", hit_zh[1])

        local_ground.invalidate_ax_cache()
        hit_en = self._locate_with_ax("search bar", cands)
        self.assertIsNotNone(hit_en)
        self.assertEqual(hit_en[0], (512, 26))

    def test_calendar_day_matching_and_spatial_disambiguation(self):
        cands = [
            local_ground.Candidate("23, 12 月, 2026", (100, 200, 124, 224), "AXButton"),
            local_ground.Candidate("24, 12 月, 2026", (130, 200, 154, 224), "AXButton"),
            local_ground.Candidate("Team Sync 10:00 到 11:00", (400, 200, 700, 260), "AXButton"),
        ]
        hit = self._locate_with_ax("23", cands)
        self.assertIsNotNone(hit)
        self.assertEqual(hit[0], (112, 212))
        self.assertIn("AXButton", hit[1])

        # With a duplicate "23" on the right timeline, spatial hint selects left mini calendar
        local_ground.invalidate_ax_cache()
        cands_dup = cands + [local_ground.Candidate("23", (680, 90, 704, 114), "AXButton")]
        self.assertIsNone(self._locate_with_ax("23", cands_dup))
        local_ground.invalidate_ax_cache()
        hit_left = self._locate_with_ax("23 in left mini calendar", cands_dup)
        self.assertIsNotNone(hit_left)
        self.assertEqual(hit_left[0], (112, 212))

        # Digit boundary guard: "20" must not match the year "2026" inside "23, 12 月, 2026"
        local_ground.invalidate_ax_cache()
        self.assertIsNone(self._locate_with_ax("20", cands))

    def test_search_intent_does_not_hijack_unrelated_button(self):
        cands = [
            local_ground.Candidate("搜索或询问 Copilot (⌘ E)", (300, 10, 724, 42), "AXComboBox"),
            local_ground.Candidate("搜索设置", (80, 180, 160, 210), "AXButton"),
        ]
        hit = self._locate_with_ax('"搜索设置" button', cands)
        self.assertIsNotNone(hit)
        self.assertEqual(hit[0], (120, 195))
        self.assertIn("AXButton", hit[1])

    def test_chat_checkbox_matches_button_hint_over_static_text(self):
        cands = [
            local_ground.Candidate("聊天", (4, 35, 28, 59), "AXCheckBox"),
            local_ground.Candidate("聊天", (200, 40, 260, 60), "AXStaticText"),
        ]
        hit = self._locate_with_ax('"聊天" button', cands)
        self.assertIsNotNone(hit)
        self.assertEqual(hit[0], (16, 47))
        self.assertIn("AXCheckBox", hit[1])

    def test_cached_element_id_resolution_and_stale_miss(self):
        with ui_tree._ui_cache_lock:
            el12 = {"id": 12, "role": "AXCheckBox", "label": "聊天", "x": 16, "y": 47, "bbox": [4, 35, 28, 59]}
            ui_tree._ui_cache[777] = (ui_tree.time.monotonic(), {12: el12}, [el12])

        with mock.patch.object(local_ground, "ocr_cached") as mock_ocr:
            hit = local_ground.locate(self.im, "#12", geo=self.geo, pid=777)
            self.assertEqual(hit, ((16, 47), "ax:id"))
            mock_ocr.assert_not_called()

            # Missing ID must NOT fall through to OCR matching the number "999"
            miss = local_ground.locate(self.im, "#999", geo=self.geo, pid=777)
            self.assertIsNone(miss)
            mock_ocr.assert_not_called()

    def test_ambiguous_fuzzy_returns_none_unless_spatially_disambiguated(self):
        cands = [
            local_ground.Candidate("Send message", (120, 300, 200, 330), "AXButton"),
            local_ground.Candidate("Send file", (720, 300, 800, 330), "AXButton"),
        ]
        self.assertIsNone(self._locate_with_ax("Send", cands))
        local_ground.invalidate_ax_cache()
        hit_left = self._locate_with_ax("Send on the left", cands)
        self.assertIsNotNone(hit_left)
        self.assertEqual(hit_left[0], (160, 315))

    def test_ax_elements_and_calendar_call_enable_electron_ax(self):
        win = _MockAXNode("AXWindow", title="Teams", children=[])
        app = _MockAXNode("AXApplication", title="Microsoft Teams", extra={"AXFocusedWindow": win})
        set_log: list[tuple[object, str, object]] = []
        patches = _make_ax_patches(trusted=True, app_node=app, set_log=set_log)
        for p in patches:
            p.start()
        try:
            local_ground.ax_elements(5050, self.geo)
            attrs_set = [name for _, name, _ in set_log]
            self.assertIn("AXEnhancedUserInterface", attrs_set)
            self.assertIn("AXManualAccessibility", attrs_set)

            with ui_tree._electron_ax_lock:
                ui_tree._electron_ax_ts.clear()
            set_log.clear()
            local_ground.ax_structured_calendar(5051, self.geo)
            attrs_set2 = [name for _, name, _ in set_log]
            self.assertIn("AXEnhancedUserInterface", attrs_set2)
            self.assertIn("AXManualAccessibility", attrs_set2)
        finally:
            for p in reversed(patches):
                p.stop()


class GroundingEscalationTests(unittest.TestCase):
    def setUp(self):
        self.im = Image.new("RGB", (960, 600), "white")

    def test_escalate_skips_holo_forces_refine_and_includes_exclude_coords(self):
        prompts_seen: list[str] = []

        async def fake_chat(dep: str, im: Image.Image, prompt: str) -> str:
            self.assertEqual(dep, "gpt-5.4")
            prompts_seen.append(prompt)
            if len(prompts_seen) == 1:
                return '{"x": 20, "y": 50}'
            # Stage 2: 2.5x zoomed crop around (20, 50) -> x0=0, y0=0 -> crop (40, 118) => full (16, 47)
            return '{"x": 40, "y": 118}'

        async def fail_holo(*_args, **_kwargs):
            raise AssertionError("_holo should be skipped when escalate=True and chat backend exists")

        prev_tel = telemetry._current
        try:
            with tempfile.TemporaryDirectory() as tmpdir:
                with (
                    mock.patch.dict(os.environ, {
                        "SKYDIVE_GROUNDER": "holo:mlx-community/Holo-3.1-4B-4bit,chat:gpt-5.4",
                        "SKYDIVE_GROUNDER_REFINE": "0",
                        "SKYDIVE_TELEMETRY": "1",
                        "SKYDIVE_TELEMETRY_DIR": tmpdir,
                    }),
                    mock.patch.object(grounding, "_chat", side_effect=fake_chat),
                    mock.patch.object(grounding, "_holo", side_effect=fail_holo),
                    mock.patch.object(local_ground, "locate") as mock_local,
                ):
                    tel = telemetry.start("test")
                    xy = asyncio.run(
                        grounding.locate(
                            self.im,
                            "聊天",
                            escalate=True,
                            exclude_coords=[(14, 131)],
                        )
                    )
                    mock_local.assert_not_called()

                self.assertEqual(xy, (16, 47))
                self.assertEqual(grounding.last_source, "chat:gpt-5.4")
                self.assertEqual(len(prompts_seen), 2)
                self.assertIn("[(14, 131)]", prompts_seen[0])
                self.assertIn("avoid these previously failed coordinates", prompts_seen[0])
                self.assertIn("2.5x zoomed crop", prompts_seen[1])
                # Excluded point (14, 131) falls inside crop (0..480, 0..270) -> mapped to crop coords (35, 328)
                self.assertIn("[(35, 328)]", prompts_seen[1])

                # Check telemetry span recorded escalate=True
                recs = [json.loads(line) for line in Path(tel.path).read_text(encoding="utf-8").splitlines()]
                ground_recs = [r for r in recs if r["name"] == "ground"]
                self.assertEqual(len(ground_recs), 1)
                self.assertTrue(ground_recs[0]["escalate"])
                self.assertEqual(ground_recs[0]["source"], "chat:gpt-5.4")
        finally:
            telemetry._current = prev_tel

    def test_default_non_escalated_uses_holo_first(self):
        async def fake_holo(repo: str, _im: Image.Image, _target: str) -> tuple[int, int]:
            return (16, 47)

        async def fail_chat(*_args, **_kwargs):
            raise AssertionError("_chat should not be called when holo succeeds without escalate")

        with (
            mock.patch.dict(os.environ, {"SKYDIVE_GROUNDER": "holo:mlx-community/Holo-3.1-4B-4bit,chat:gpt-5.4"}),
            mock.patch.object(grounding, "_holo", side_effect=fake_holo),
            mock.patch.object(grounding, "_chat", side_effect=fail_chat),
            mock.patch.object(local_ground, "locate", return_value=None),
        ):
            xy = asyncio.run(grounding.locate(self.im, "聊天"))
            self.assertEqual(xy, (16, 47))
            self.assertEqual(grounding.last_source, "holo:mlx-community/Holo-3.1-4B-4bit")

    def test_escalate_with_holo_only_does_not_crash(self):
        async def fake_holo(repo: str, _im: Image.Image, _target: str) -> tuple[int, int]:
            self.assertEqual(repo, "mlx-community/Holo-3.1-4B-4bit")
            return (16, 47)

        with (
            mock.patch.dict(os.environ, {"SKYDIVE_GROUNDER": "holo:mlx-community/Holo-3.1-4B-4bit"}),
            mock.patch.object(grounding, "_holo", side_effect=fake_holo),
        ):
            xy = asyncio.run(
                grounding.locate(
                    self.im,
                    "聊天",
                    escalate=True,
                    exclude_coords=[(14, 131)],
                )
            )
            self.assertEqual(xy, (16, 47))


class UiTreeTests(unittest.TestCase):
    def setUp(self):
        with ui_tree._ui_cache_lock:
            ui_tree._ui_cache.clear()
        with ui_tree._electron_ax_lock:
            ui_tree._electron_ax_ts.clear()
        self.geo = desktop.Geometry(screen_w=960.0, screen_h=600.0, img_w=960, img_h=600)

    def test_enable_electron_ax_caches_and_swallows_errors(self):
        app = _MockAXNode("AXApplication", title="NativeApp")
        set_log: list[tuple[object, str, object]] = []
        patches = _make_ax_patches(trusted=True, app_node=app, set_log=set_log)
        for p in patches:
            p.start()
        try:
            ui_tree.enable_electron_ax(8080)
            self.assertEqual(len(set_log), 2)
            # Second call within TTL is cached (no extra AX calls)
            ui_tree.enable_electron_ax(8080)
            self.assertEqual(len(set_log), 2)
        finally:
            for p in reversed(patches):
                p.stop()

        # Errors from AXUIElementSetAttributeValue are safely swallowed
        with (
            mock.patch.object(AS, "AXIsProcessTrusted", return_value=True),
            mock.patch.object(AS, "AXUIElementCreateApplication", return_value=app),
            mock.patch.object(AS, "AXUIElementSetAttributeValue", side_effect=RuntimeError("boom")),
        ):
            ui_tree.enable_electron_ax(8081)

    def test_inspect_ui_permission_denied(self):
        with mock.patch.object(AS, "AXIsProcessTrusted", return_value=False):
            res = ui_tree.inspect_ui(1234, self.geo)
        self.assertFalse(res["ok"])
        self.assertEqual(res["code"], "permission.accessibility")
        self.assertEqual(res["elements"], [])
        self.assertEqual(res["text"], "")
        self.assertIsNone(res["focused"])

    def test_inspect_ui_formats_dedupes_caches_and_filters(self):
        chat_txt = _MockAXNode("AXStaticText", value="聊天", pos=(4, 35), size=(24, 24))
        chat_cb = _MockAXNode(
            "AXCheckBox", title="聊天", value=0, pos=(4, 35), size=(24, 24), children=[chat_txt]
        )
        search_box = _MockAXNode(
            "AXComboBox",
            placeholder="搜索或询问 Copilot (⌘ E)",
            value="",
            focused=True,
            pos=(300, 10),
            size=(424, 32),
        )
        cal_date = _MockAXNode(
            "AXButton", description="23, 12 月, 2026", pos=(100, 200), size=(24, 24)
        )
        date_hdr = _MockAXNode("AXStaticText", value="2026年12月21日", pos=(250, 70), size=(120, 20))
        offscreen = _MockAXNode("AXButton", title="Hidden", pos=(1200, 700), size=(40, 20))

        win = _MockAXNode(
            "AXWindow",
            title="Calendar",
            children=[search_box, chat_cb, cal_date, date_hdr, offscreen],
        )
        app = _MockAXNode(
            "AXApplication",
            title="Microsoft Teams",
            extra={"AXFocusedWindow": win, "AXFocusedUIElement": search_box},
        )
        set_log: list[tuple[object, str, object]] = []
        patches = _make_ax_patches(trusted=True, app_node=app, set_log=set_log)
        for p in patches:
            p.start()
        try:
            res = ui_tree.inspect_ui(2026, self.geo)
            self.assertTrue(res["ok"])
            self.assertEqual(res["app"], "Microsoft Teams")
            self.assertEqual(res["window_title"], "Calendar")
            self.assertIsNotNone(res["focused"])
            self.assertEqual(res["focused"]["role"], "AXComboBox")
            self.assertEqual(res["focused"]["label"], "搜索或询问 Copilot (⌘ E)")
            self.assertEqual((res["focused"]["x"], res["focused"]["y"]), (512, 26))

            # Offscreen button excluded; overlapping AXStaticText "聊天" deduped into AXCheckBox
            labels = [el["label"] for el in res["elements"]]
            self.assertNotIn("Hidden", labels)
            self.assertEqual(labels.count("聊天"), 1)
            self.assertEqual(len(res["elements"]), 4)
            self.assertIn("Window: Calendar", res["text"])
            self.assertIn('AXComboBox "搜索或询问 Copilot (⌘ E)" (512,26)', res["text"])
            self.assertIn('AXCheckBox "聊天" (16,47)', res["text"])

            # Cached IDs match elements
            for el in res["elements"]:
                cached = ui_tree.get_cached_element(2026, el["id"])
                self.assertEqual(cached["label"], el["label"])
                self.assertEqual((cached["x"], cached["y"]), (el["x"], el["y"]))

            # Query filter
            qres = ui_tree.inspect_ui(2026, self.geo, query="copilot")
            self.assertEqual(len(qres["elements"]), 1)
            self.assertEqual(qres["elements"][0]["role"], "AXComboBox")

            # Region filter [x0, y0, x1, y1]
            rres = ui_tree.inspect_ui(2026, self.geo, region=[0, 0, 50, 100])
            self.assertEqual([e["label"] for e in rres["elements"]], ["聊天"])
        finally:
            for p in reversed(patches):
                p.stop()

    def test_element_at_climbs_parent_and_falls_back_to_cache(self):
        icon = _MockAXNode("AXImage", pos=(8, 39), size=(16, 16))
        wrapper = _MockAXNode("AXGroup", pos=(6, 37), size=(20, 20), children=[icon])
        chat_cb = _MockAXNode("AXCheckBox", title="聊天", value=0, pos=(4, 35), size=(24, 24), children=[wrapper])
        app = _MockAXNode("AXApplication", title="Microsoft Teams")

        patches = _make_ax_patches(trusted=True, app_node=app, hit_node=icon)
        for p in patches:
            p.start()
        try:
            hit = ui_tree.element_at(3001, self.geo, 16, 47)
            self.assertIsNotNone(hit)
            self.assertEqual(hit["role"], "AXCheckBox")
            self.assertEqual(hit["label"], "聊天")
            self.assertEqual((hit["x"], hit["y"]), (16, 47))
        finally:
            for p in reversed(patches):
                p.stop()

        # Fallback to nearest cached element within 16px when CopyElementAtPosition yields nothing
        with ui_tree._ui_cache_lock:
            cached_el = {"id": 1, "role": "AXCheckBox", "label": "聊天", "value": "0", "x": 16, "y": 47}
            ui_tree._ui_cache[3002] = (ui_tree.time.monotonic(), {1: cached_el}, [cached_el])

        patches_none = _make_ax_patches(trusted=True, app_node=app, hit_node=None)
        for p in patches_none:
            p.start()
        try:
            hit_cached = ui_tree.element_at(3002, self.geo, 22, 52)
            self.assertIsNotNone(hit_cached)
            self.assertEqual(hit_cached["label"], "聊天")
            # Too far (>16px) returns None
            self.assertIsNone(ui_tree.element_at(3002, self.geo, 100, 100))
        finally:
            for p in reversed(patches_none):
                p.stop()

        # Untrusted Accessibility returns None
        with mock.patch.object(AS, "AXIsProcessTrusted", return_value=False):
            self.assertIsNone(ui_tree.element_at(3002, self.geo, 16, 47))

    def test_list_menus_and_click_menu(self):
        mail_item = _MockAXNode("AXMenuItem", title="Mail", cmd_char="M", cmd_mods=1, enabled=True)
        share_menu = _MockAXNode("AXMenu", children=[mail_item])
        share_item = _MockAXNode("AXMenuItem", title="Share", enabled=True, children=[share_menu])

        new_win = _MockAXNode("AXMenuItem", title="New Window", cmd_char="N", cmd_mods=1, enabled=True)
        disabled_item = _MockAXNode("AXMenuItem", title="Close All", cmd_char="W", cmd_mods=0, enabled=False)
        sep = _MockAXNode("AXMenuItem", title="", enabled=False)
        file_menu = _MockAXNode("AXMenu", children=[new_win, sep, disabled_item, share_item])
        file_top = _MockAXNode("AXMenuBarItem", title="File", children=[file_menu])

        find_item = _MockAXNode("AXMenuItem", title="Find…", cmd_char="E", cmd_mods=0, enabled=True)
        edit_menu = _MockAXNode("AXMenu", children=[find_item])
        edit_top = _MockAXNode("AXMenuBarItem", title="Edit", children=[edit_menu])

        apple_top = _MockAXNode("AXMenuBarItem", title="Apple", children=[])
        menubar = _MockAXNode("AXMenuBar", children=[apple_top, file_top, edit_top])
        app = _MockAXNode("AXApplication", title="DemoApp", extra={"AXMenuBar": menubar})

        press_log: list[_MockAXNode] = []
        patches = _make_ax_patches(trusted=True, app_node=app, press_log=press_log)
        for p in patches:
            p.start()
        try:
            menus = ui_tree.list_menus(4001)
            by_path = {m["path"]: m for m in menus}
            self.assertIn("File > New Window", by_path)
            self.assertEqual(by_path["File > New Window"]["shortcut"], "⇧⌘N")
            self.assertTrue(by_path["File > New Window"]["enabled"])
            self.assertIn("File > Share > Mail", by_path)
            self.assertEqual(by_path["File > Share > Mail"]["shortcut"], "⇧⌘M")
            self.assertIn("Edit > Find…", by_path)
            self.assertEqual(by_path["Edit > Find…"]["shortcut"], "⌘E")
            self.assertNotIn("File > Close All", by_path)
            self.assertFalse(any(p.startswith("Apple") for p in by_path))

            # Click exact path (case-insensitive)
            res = ui_tree.click_menu(4001, "file > new window")
            self.assertEqual(res, {"ok": True, "path": "File > New Window"})
            self.assertEqual(press_log, [new_win])

            # Click submenu via "/" and substring fallback
            press_log.clear()
            res2 = ui_tree.click_menu(4001, "Edit/find")
            self.assertEqual(res2, {"ok": True, "path": "Edit > Find…"})
            self.assertEqual(press_log, [find_item])

            # Disabled item raises Blocked("target.not_found")
            with self.assertRaises(safety.Blocked) as ctx_dis:
                ui_tree.click_menu(4001, "File > Close All")
            self.assertEqual(ctx_dis.exception.code, "target.not_found")

            # Missing item raises Blocked("target.not_found")
            with self.assertRaises(safety.Blocked) as ctx_miss:
                ui_tree.click_menu(4001, "File > Nonexistent")
            self.assertEqual(ctx_miss.exception.code, "target.not_found")
        finally:
            for p in reversed(patches):
                p.stop()

        # Untrusted Accessibility raises Blocked("permission.accessibility")
        with mock.patch.object(AS, "AXIsProcessTrusted", return_value=False):
            with self.assertRaises(safety.Blocked) as ctx_perm:
                ui_tree.click_menu(4001, "File > New Window")
            self.assertEqual(ctx_perm.exception.code, "permission.accessibility")

    def test_live_readonly_inspect_ui_smoke(self):
        """Read-only smoke test: never clicks or changes focus, just ensures live AX does not crash."""
        front = desktop.frontmost_app()
        pid = int(front.get("pid") or 0)
        geo = desktop.geometry()
        res = ui_tree.inspect_ui(pid, geo, max_elements=15)
        self.assertIsInstance(res, dict)
        for key in ("ok", "app", "window_title", "focused", "elements", "text"):
            self.assertIn(key, res)
        if res["ok"]:
            self.assertIsInstance(res["elements"], list)
            self.assertIsInstance(res["text"], str)


if __name__ == "__main__":
    unittest.main()
