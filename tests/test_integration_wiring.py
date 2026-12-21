"""Cross-module integration wiring tests covering A+B+C+D subsystems.

Validates:
- End-to-end imports and cross-module contracts across desktop, safety, ui_tree,
  local_ground, grounding, actions, voice, realtime, overlay, and demo_tools.
- VoiceSession <-> Overlay wiring: on_text_submit / submit_text, on_toggle_mic /
  toggle_mic, live RMS audio level forwarding & throttling, and highlight_rect.
- scripts/build_app.sh -> scripts/generate_icon.py invocation & syntax check.
"""
from __future__ import annotations

import asyncio
import inspect
import os
import struct
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from PIL import Image

from copilot_skydive import (
    actions,
    demo_tools,
    desktop,
    grounding,
    local_ground,
    overlay,
    realtime,
    safety,
    ui_tree,
    voice,
)


REPO_ROOT = Path(__file__).resolve().parents[1]


class _RichFakeOverlay:
    """Fake Overlay implementing the full Session D Overlay contract."""

    def __init__(self) -> None:
        self.statuses: list[str] = []
        self.users: list[str] = []
        self.says: list[tuple[str, bool]] = []
        self.levels: list[float] = []
        self.listening_states: list[bool] = []
        self.voice_enabled_states: list[bool] = []
        self.highlights: list[tuple[float, float, float, float]] = []
        self.pointers: list[tuple[float, float, bool]] = []
        self.hidden_pointer_calls = 0
        self.cleared_summaries = 0
        self.displays: list[tuple[float, float, float, float]] = []

    def set_display(self, x: float, y: float, w: float, h: float) -> None:
        self.displays.append((x, y, w, h))

    def status(self, text: str) -> None:
        self.statuses.append(text)

    def user(self, text: str) -> None:
        self.users.append(text)

    def say(self, text: str, append: bool = False) -> None:
        self.says.append((text, append))

    def set_audio_level(self, level: float) -> None:
        self.levels.append(level)

    def set_listening(self, active: bool) -> None:
        self.listening_states.append(active)

    def set_voice_enabled(self, enabled: bool) -> None:
        self.voice_enabled_states.append(enabled)

    def highlight_rect(self, gx: float, gy: float, gw: float, gh: float, duration_s: float = 1.8) -> None:
        del duration_s
        self.highlights.append((gx, gy, gw, gh))

    def pointer(self, gx: float, gy: float, click: bool = False) -> None:
        self.pointers.append((gx, gy, click))

    def hide_pointer(self) -> None:
        self.hidden_pointer_calls += 1

    def card(self, *args, **kwargs) -> None:  # noqa: ANN002, ANN003
        pass

    def clear_cards(self) -> None:
        pass

    def summary_card(self, *args, **kwargs) -> None:  # noqa: ANN002, ANN003
        pass

    def clear_summary(self) -> None:
        self.cleared_summaries += 1


class _FakeRealtime:
    def __init__(self) -> None:
        self.sent: list[dict] = []
        self.added_items: list[dict] = []
        self.deleted_items: list[str] = []

    async def send(self, payload: dict) -> None:
        self.sent.append(payload)

    async def add_item(self, item: dict) -> None:
        self.added_items.append(item)

    async def delete_item(self, item_id: str) -> None:
        self.deleted_items.append(item_id)


def _pcm16_constant(amplitude: int, samples: int = 960) -> bytes:
    return struct.pack(f"<{samples}h", *([amplitude] * samples))


class CrossModuleContractTests(unittest.TestCase):
    def test_unrestricted_safety_defaults(self) -> None:
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("SKYDIVE_ALLOW_FORBIDDEN", None)
            os.environ.pop("SKYDIVE_BLOCK_TERMINALS", None)
            self.assertTrue(safety.allow_forbidden())
            self.assertFalse(safety.block_terminals())
            # Terminal, System Settings, Keychain Access must all be allowed by default
            safety.check_target({"bundle_id": "com.apple.Terminal", "name": "Terminal"}, typing=True, secure_input=False)
            safety.check_target(
                {"bundle_id": "com.apple.systempreferences", "name": "System Settings"},
                typing=True,
                secure_input=True,
            )
            safety.check_target(
                {"bundle_id": "com.apple.keychainaccess", "name": "Keychain Access"},
                typing=True,
                secure_input=True,
            )

    def test_overlay_and_desktop_public_contracts(self) -> None:
        sig = inspect.signature(overlay.Overlay.__init__)
        for param in ("on_stop", "on_quit", "on_text_submit", "on_toggle_mic"):
            self.assertIn(param, sig.parameters)
        for method in (
            "set_display",
            "status",
            "user",
            "say",
            "set_audio_level",
            "set_listening",
            "set_voice_enabled",
            "highlight_rect",
            "pointer",
            "hide_pointer",
            "card",
            "clear_cards",
            "summary_card",
            "clear_summary",
        ):
            self.assertTrue(callable(getattr(overlay.Overlay, method, None)), f"Overlay.{method} missing")

        # Fallback capture_frame must accept `fresh` keyword matching sck_capture.capture_frame
        cap_sig = inspect.signature(desktop.capture_frame)
        self.assertIn("fresh", cap_sig.parameters)

    def test_session_tools_have_unique_names_and_cover_subsystems(self) -> None:
        tools = voice.VoiceSession._session_tools()
        names = [t["name"] for t in tools]
        self.assertEqual(len(names), len(set(names)), f"duplicate tool names: {names}")
        for expected in ("click", "type_text", "press_keys", "read_text", "inspect_ui", "menu_action", "show_card"):
            self.assertIn(expected, names)
        for demo_tool in demo_tools.TOOLS:
            self.assertIn(demo_tool["name"], names)
        # Ensure realtime module is importable and exports Realtime class
        self.assertTrue(hasattr(realtime, "Realtime"))

    def test_resolve_propagates_grounding_last_box_for_element_id_and_local_ground(self) -> None:
        geo = desktop.Geometry(screen_w=1440, screen_h=900, img_w=1440, img_h=900, ox=0, oy=0)
        im = Image.new("RGB", (1440, 900), (255, 255, 255))

        fake_el = {
            "id": 5,
            "role": "AXButton",
            "label": "Save",
            "value": "",
            "selected": False,
            "focused": False,
            "enabled": True,
            "x": 160,
            "y": 220,
            "bbox": [100, 200, 220, 240],
        }
        with mock.patch.object(ui_tree, "get_cached_element", return_value=fake_el):
            resolved = asyncio.run(actions.resolve("click", {"element_id": 5}, im, geo, pid=123))
        self.assertEqual(resolved["x"], 160)
        self.assertEqual(resolved["y"], 220)
        self.assertEqual(grounding.last_box, (100.0, 200.0, 220.0, 240.0))

        # Local grounding match also sets grounding.last_box via local_ground.last_box
        def _fake_local_locate(*args, **kwargs):  # noqa: ANN002, ANN003
            local_ground.last_box = (300.0, 400.0, 380.0, 430.0)
            return ((340, 415), "ax:button")

        with mock.patch.object(local_ground, "locate", side_effect=_fake_local_locate):
            xy = asyncio.run(grounding.locate(im, "Submit", geo=geo, pid=123))
        self.assertEqual(xy, (340, 415))
        self.assertEqual(grounding.last_source, "ax:button")
        self.assertEqual(grounding.last_box, (300.0, 400.0, 380.0, 430.0))


class VoiceOverlayWiringTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self._prefs = Path(self._tmp.name) / "prefs.json"
        self._env_patch = mock.patch.dict(
            os.environ,
            {"SKYDIVE_PREFS_PATH": str(self._prefs)},
            clear=False,
        )
        self._env_patch.start()
        os.environ.pop("SKYDIVE_VOICE", None)
        os.environ.pop("SKYDIVE_TEXT_ONLY", None)

    def tearDown(self) -> None:
        self._env_patch.stop()
        self._tmp.cleanup()

    def test_pcm_rms_level_and_throttling(self) -> None:
        self.assertEqual(voice.pcm_rms_level(b""), 0.0)
        self.assertEqual(voice.pcm_rms_level(b"\x00" * 960), 0.0)
        soft = voice.pcm_rms_level(_pcm16_constant(1200))
        loud = voice.pcm_rms_level(_pcm16_constant(14000))
        self.assertGreater(soft, 0.0)
        self.assertGreater(loud, soft)
        self.assertLessEqual(loud, 1.0)

        ov = _RichFakeOverlay()
        s = voice.VoiceSession(ov)
        # First call emits; immediate second call is throttled
        lvl1 = s._emit_audio_level(_pcm16_constant(5000))
        lvl2 = s._emit_audio_level(_pcm16_constant(5000))
        self.assertIsNotNone(lvl1)
        self.assertIsNone(lvl2)
        self.assertEqual(len(ov.levels), 1)
        # Force bypasses throttle; muted emits 0.0
        s.muted = True
        lvl3 = s._emit_audio_level(_pcm16_constant(5000), force=True)
        self.assertEqual(lvl3, 0.0)
        self.assertEqual(ov.levels[-1], 0.0)

    def test_toggle_mic_updates_overlay_and_gates_audio_append(self) -> None:
        ov = _RichFakeOverlay()
        s = voice.VoiceSession(ov)
        s.rt = _FakeRealtime()

        # Initially unmuted: _append forwards audio
        asyncio.run(s._append(_pcm16_constant(2000, samples=160)))
        self.assertEqual(len(s.rt.sent), 1)
        self.assertEqual(s.rt.sent[0]["type"], "input_audio_buffer.append")

        # Toggle mute ON
        listening = s.toggle_mic()
        self.assertFalse(listening)
        self.assertTrue(s.muted)
        self.assertEqual(ov.voice_enabled_states[-1], False)
        self.assertEqual(ov.listening_states[-1], False)
        self.assertEqual(ov.levels[-1], 0.0)
        self.assertIs(voice.load_voice_enabled(), False)

        # While muted, _append does NOT send audio to realtime
        asyncio.run(s._append(_pcm16_constant(4000, samples=160)))
        self.assertEqual(len(s.rt.sent), 1)

        # Toggle mute OFF
        listening = s.toggle_mic()
        self.assertTrue(listening)
        self.assertFalse(s.muted)
        self.assertEqual(ov.voice_enabled_states[-1], True)
        self.assertEqual(ov.listening_states[-1], True)
        self.assertIs(voice.load_voice_enabled(), True)

        asyncio.run(s._append(_pcm16_constant(4000, samples=160)))
        self.assertEqual(len(s.rt.sent), 2)

    def test_text_only_mode_does_not_open_mic_and_executes_submit_text(self) -> None:
        import sys
        import types

        class _TrackingStream:
            entries = 0
            exits = 0
            active = 0

            def __init__(self, *args, **kwargs) -> None:  # noqa: ANN002, ANN003
                self.kwargs = kwargs

            def __enter__(self):
                _TrackingStream.entries += 1
                _TrackingStream.active += 1
                return self

            def __exit__(self, exc_type, exc, tb):
                _TrackingStream.exits += 1
                _TrackingStream.active -= 1
                return False

        fake_sd = types.SimpleNamespace(RawInputStream=_TrackingStream)

        async def _scenario() -> None:
            ov = _RichFakeOverlay()
            s = voice.VoiceSession(ov, voice_enabled=False)
            self.assertTrue(s.muted)
            s.loop = asyncio.get_running_loop()
            s.rt = _FakeRealtime()

            geo = desktop.Geometry(screen_w=1440, screen_h=900, img_w=1440, img_h=900, ox=0, oy=0)
            im = Image.new("RGB", (1440, 900), (240, 240, 240))
            fake_pkt = {
                "ts": 0.0,
                "stamp": 1,
                "geo": geo,
                "im": im,
                "pid": 42,
                "obs": "frontmost: Finder",
                "b64": "AAAA",
                "bytes": 4,
                "send_dim": "1440x900",
            }

            with (
                mock.patch.dict(sys.modules, {"sounddevice": fake_sd}),
                mock.patch.object(voice.VoiceSession, "_prepare_frame_sync", return_value=fake_pkt),
                mock.patch.object(desktop, "cursor", return_value=(100.0, 100.0)),
                mock.patch.object(desktop, "frontmost_app", return_value={"name": "Finder", "pid": 42}),
            ):
                feeder = asyncio.create_task(s._feed_audio())
                try:
                    await asyncio.sleep(0.03)
                    # Hardware mic stream must NOT be opened while in text-only mode
                    self.assertEqual(_TrackingStream.entries, 0)
                    self.assertEqual(_TrackingStream.active, 0)

                    # Text submission still works cleanly in text-only mode
                    s.submit_text("列出当前窗口")
                    await asyncio.sleep(0.05)
                    if s._text_task is not None:
                        await s._text_task
                    self.assertIn("列出当前窗口", ov.users)
                    self.assertEqual([m["type"] for m in s.rt.sent], ["response.create"])
                    self.assertEqual(_TrackingStream.entries, 0)

                    # Finishing text turn returns to text-only idle without opening mic
                    s.response_active = False
                    s._set_idle_or_listening()
                    self.assertEqual(ov.statuses[-1], voice._TEXT_ONLY_STATUS)
                    self.assertEqual(ov.voice_enabled_states[-1], False)
                    self.assertEqual(_TrackingStream.entries, 0)

                    # Toggle voice ON -> opens hardware mic stream & persists
                    s.set_voice_enabled(True)
                    await asyncio.sleep(0.03)
                    self.assertEqual(_TrackingStream.entries, 1)
                    self.assertEqual(_TrackingStream.active, 1)
                    self.assertIs(voice.load_voice_enabled(), True)
                    self.assertEqual(ov.voice_enabled_states[-1], True)

                    # Toggle voice OFF -> immediately closes stream, clears buffer, persists & syncs UI
                    s.set_voice_enabled(False)
                    await asyncio.sleep(0.03)
                    if s._clear_task is not None:
                        await s._clear_task
                    self.assertEqual(_TrackingStream.exits, 1)
                    self.assertEqual(_TrackingStream.active, 0)
                    self.assertIn({"type": "input_audio_buffer.clear"}, s.rt.sent)
                    self.assertIs(voice.load_voice_enabled(), False)
                    self.assertEqual(ov.voice_enabled_states[-1], False)
                    self.assertEqual(ov.statuses[-1], voice._TEXT_ONLY_STATUS)

                    # Toggle voice back ON -> reopens hardware mic stream cleanly
                    s.set_voice_enabled(True)
                    await asyncio.sleep(0.03)
                    self.assertEqual(_TrackingStream.entries, 2)
                    self.assertEqual(_TrackingStream.active, 1)
                finally:
                    feeder.cancel()
                    await asyncio.gather(feeder, return_exceptions=True)

            self.assertEqual(_TrackingStream.active, 0)

        asyncio.run(_scenario())

    def test_request_stop_while_idle_mutes_and_sets_stopped_status(self) -> None:
        ov = _RichFakeOverlay()
        s = voice.VoiceSession(ov)
        s.request_stop()
        self.assertTrue(s.muted)
        self.assertEqual(ov.listening_states[-1], False)
        self.assertIn("■ 已停止", ov.statuses)

    def test_submit_text_runs_full_realtime_turn_and_interrupts_active_response(self) -> None:
        async def _scenario() -> None:
            ov = _RichFakeOverlay()
            s = voice.VoiceSession(ov)
            s.loop = asyncio.get_running_loop()
            s.rt = _FakeRealtime()
            s.response_active = True

            geo = desktop.Geometry(screen_w=1440, screen_h=900, img_w=1440, img_h=900, ox=0, oy=0)
            im = Image.new("RGB", (1440, 900), (240, 240, 240))
            fake_pkt = {
                "ts": 0.0,
                "stamp": 1,
                "geo": geo,
                "im": im,
                "pid": 42,
                "obs": "frontmost: Finder",
                "b64": "AAAA",
                "bytes": 4,
                "send_dim": "1440x900",
            }

            with (
                mock.patch.object(voice.VoiceSession, "_prepare_frame_sync", return_value=fake_pkt),
                mock.patch.object(desktop, "cursor", return_value=(100.0, 100.0)),
            ):
                # Blank input is ignored
                s.submit_text("   ")
                await asyncio.sleep(0.02)
                self.assertEqual(len(s.rt.sent), 0)

                # Real prompt submits via call_soon_threadsafe
                s.submit_text("打开系统设置")
                await asyncio.sleep(0.05)
                if s._text_task is not None:
                    await s._text_task

            self.assertIn("打开系统设置", ov.users)
            self.assertGreaterEqual(ov.cleared_summaries, 1)
            self.assertIn("◌ 思考中…", ov.statuses)

            # Active response was cancelled first, then response.create was triggered
            sent_types = [m["type"] for m in s.rt.sent]
            self.assertEqual(sent_types, ["response.cancel", "response.create"])
            self.assertTrue(s.response_active)

            # Screenshot observation item + user input_text item were added in order
            self.assertEqual(len(s.rt.added_items), 2)
            self.assertEqual(s.rt.added_items[0]["content"][1]["type"], "input_image")
            self.assertEqual(
                s.rt.added_items[1],
                {
                    "type": "message",
                    "role": "user",
                    "content": [{"type": "input_text", "text": "打开系统设置"}],
                },
            )

        asyncio.run(_scenario())

    def test_click_forwards_bounding_box_to_overlay_highlight_rect(self) -> None:
        async def _scenario() -> None:
            ov = _RichFakeOverlay()
            s = voice.VoiceSession(ov)
            geo = desktop.Geometry(screen_w=1000, screen_h=500, img_w=500, img_h=250, ox=100, oy=50)
            im = Image.new("RGB", (500, 250), (255, 255, 255))
            guard = actions.InterruptGuard()

            async def _fake_resolve(name, args, im_arg, geo_arg, pid_arg, **kwargs):  # noqa: ANN001, ANN003
                del name, args, im_arg, geo_arg, pid_arg, kwargs
                grounding.last_source = "ax:button"
                grounding.last_box = (50.0, 25.0, 100.0, 50.0)
                return {"x": 75.0, "y": 37.5, "button": "left", "clicks": 1}

            with (
                mock.patch.object(actions, "resolve", side_effect=_fake_resolve),
                mock.patch.object(actions, "execute", return_value={"status": "ok"}),
                mock.patch.object(desktop, "frame_stamp", return_value=1),
                mock.patch.object(desktop, "wait_settled_info", return_value=(12.0, True)),
                mock.patch.object(actions, "hit_element_at", return_value="AXButton"),
            ):
                res = await s._run_one("click", {"target": "OK"}, geo, im, 99, guard)

            self.assertEqual(res["status"], "ok")
            # Picture coords (50..100, 25..50) scale 2x + offset (100, 50) => screen (200, 100, 100, 50)
            self.assertEqual(ov.highlights, [(200.0, 100.0, 100.0, 50.0)])
            self.assertEqual(ov.pointers, [(250.0, 125.0, True)])

        asyncio.run(_scenario())


class BuildAppScriptWiringTests(unittest.TestCase):
    def test_build_app_invokes_generate_icon_and_has_valid_bash_syntax(self) -> None:
        script = REPO_ROOT / "scripts" / "build_app.sh"
        text = script.read_text(encoding="utf-8")
        self.assertIn('"$PYTHON_BIN" "$PROJECT_DIR/scripts/generate_icon.py" "$RES_DIR/AppIcon.icns"', text)
        self.assertNotIn("iconutil -c icns", text)
        self.assertIn("Apple Development", text)
        self.assertIn("CDHash", text)

        res = subprocess.run(["bash", "-n", str(script)], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, f"bash -n failed: {res.stderr}")

    def test_generate_icon_cli_produces_icns_and_preview_png(self) -> None:
        gen_script = REPO_ROOT / "scripts" / "generate_icon.py"
        with tempfile.TemporaryDirectory() as td:
            icns_path = Path(td) / "AppIcon.icns"
            png_path = Path(td) / "preview.png"
            py = REPO_ROOT / ".venv" / "bin" / "python"
            res = subprocess.run(
                [str(py), str(gen_script), str(icns_path), "--preview", str(png_path)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res.returncode, 0, f"generate_icon.py failed: {res.stderr}\n{res.stdout}")
            self.assertTrue(icns_path.exists() and icns_path.stat().st_size > 1024)
            self.assertTrue(png_path.exists())
            with Image.open(png_path) as preview:
                self.assertEqual(preview.size, (1024, 1024))


if __name__ == "__main__":
    unittest.main()
