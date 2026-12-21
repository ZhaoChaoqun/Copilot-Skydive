"""Unit tests for Copilot Skydive Liquid Glass overlay geometry, state machine, API, and icon generator."""

from __future__ import annotations

import importlib.util
import inspect
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

from PIL import Image

from copilot_skydive import overlay as ov_mod
from copilot_skydive.overlay import (
    CHIP_GAP,
    CHIP_H,
    CHIP_MAX_W,
    CHIP_MIN_W,
    DEFAULT_TOP_INSET,
    PILL_H,
    PILL_MAX_W,
    PILL_MIN_W,
    PILL_TOP_GAP,
    WAVE_MAX_H,
    WAVE_MIN_H,
    Overlay,
    classify_status,
    compute_chip_frames,
    compute_pill_frame,
    compute_summary_frame,
    compute_top_inset,
    compute_wave_heights,
    run_app,
)

REPO_ROOT = Path(__file__).resolve().parent.parent
ICON_SCRIPT = REPO_ROOT / "scripts" / "generate_icon.py"


def _load_icon_module():
    spec = importlib.util.spec_from_file_location("generate_icon", ICON_SCRIPT)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class TestPillLayout(unittest.TestCase):
    def test_centered_primary_display_default_inset(self) -> None:
        disp = (0.0, 0.0, 1440.0, 900.0)
        x, y, w, h = compute_pill_frame(disp)
        self.assertEqual(w, PILL_MIN_W)
        self.assertEqual(h, PILL_H)
        self.assertAlmostEqual(x + w * 0.5, 720.0, places=1)
        self.assertEqual(y, DEFAULT_TOP_INSET + PILL_TOP_GAP)

    def test_notched_and_external_top_insets(self) -> None:
        disp = (0.0, 0.0, 1512.0, 982.0)
        self.assertEqual(compute_top_inset(disp, None), DEFAULT_TOP_INSET)
        self.assertEqual(compute_top_inset(disp, 37.0), 37.0)
        self.assertEqual(compute_top_inset(disp, 25.0), 25.0)
        self.assertEqual(compute_top_inset(disp, 0.0), 0.0)
        self.assertEqual(compute_top_inset(disp, -10.0), 0.0)

        _, y_notch, _, _ = compute_pill_frame(disp, top_inset=37.0)
        _, y_ext, _, _ = compute_pill_frame(disp, top_inset=25.0)
        self.assertEqual(y_notch, 47.0)
        self.assertEqual(y_ext, 35.0)

    def test_multi_display_negative_and_positive_origins(self) -> None:
        left_disp = (-1920.0, -120.0, 1920.0, 1080.0)
        lx, ly, lw, lh = compute_pill_frame(left_disp, top_inset=25.0)
        self.assertAlmostEqual(lx + lw * 0.5, -960.0, places=1)
        self.assertEqual(ly, -120.0 + 25.0 + PILL_TOP_GAP)
        self.assertEqual(lh, PILL_H)

        right_disp = (1512.0, 0.0, 2560.0, 1440.0)
        rx, ry, rw, _ = compute_pill_frame(right_disp, top_inset=24.0)
        self.assertAlmostEqual(rx + rw * 0.5, 1512.0 + 1280.0, places=1)
        self.assertEqual(ry, 34.0)

    def test_smooth_growth_with_typing_and_active_chrome(self) -> None:
        disp = (0.0, 0.0, 1440.0, 900.0)
        _, _, w_empty, _ = compute_pill_frame(disp, text_width=0.0, active=False)
        _, _, w_mid_idle, _ = compute_pill_frame(disp, text_width=240.0, active=False)
        _, _, w_mid_active, _ = compute_pill_frame(disp, text_width=240.0, active=True)
        _, _, w_huge, _ = compute_pill_frame(disp, text_width=900.0, active=True)

        self.assertEqual(w_empty, PILL_MIN_W)
        self.assertGreater(w_mid_idle, PILL_MIN_W)
        self.assertGreater(w_mid_active, w_mid_idle)
        self.assertEqual(w_huge, PILL_MAX_W)

    def test_narrow_display_clamps_width(self) -> None:
        narrow = (0.0, 0.0, 240.0, 600.0)
        x, _, w, _ = compute_pill_frame(narrow, text_width=500.0)
        self.assertLessEqual(w, 240.0 - 32.0)
        self.assertGreaterEqual(x, 16.0)


class TestChipLayout(unittest.TestCase):
    def test_stacked_chips_centered_below_pill(self) -> None:
        disp = (0.0, 0.0, 1440.0, 900.0)
        pill = compute_pill_frame(disp, top_inset=37.0)
        self.assertEqual(compute_chip_frames(pill, disp, []), [])

        frames = compute_chip_frames(pill, disp, [120.0, 210.0, 90.0])
        # Capped at max 2 visible chips
        self.assertEqual(len(frames), 2)

        pill_cx = pill[0] + pill[2] * 0.5
        for idx, (cx, cy, cw, ch) in enumerate(frames):
            self.assertEqual(ch, CHIP_H)
            self.assertAlmostEqual(cx + cw * 0.5, pill_cx, places=1)
            expected_y = pill[1] + pill[3] + CHIP_GAP + idx * (CHIP_H + CHIP_GAP)
            self.assertEqual(cy, expected_y)

    def test_chip_width_bounds_and_multidisplay_clamp(self) -> None:
        disp = (-1280.0, 0.0, 1280.0, 800.0)
        pill = compute_pill_frame(disp)
        frames = compute_chip_frames(pill, disp, [5.0, 900.0])
        self.assertEqual(frames[0][2], CHIP_MIN_W)
        self.assertEqual(frames[1][2], CHIP_MAX_W)
        for cx, _, cw, _ in frames:
            self.assertGreaterEqual(cx, -1280.0 + 16.0)
            self.assertLessEqual(cx + cw, -16.0)


class TestSummaryLayout(unittest.TestCase):
    def test_default_position_never_overlaps_pill_and_chips(self) -> None:
        disp = (0.0, 0.0, 1440.0, 900.0)
        pill = compute_pill_frame(disp, top_inset=38.0)
        chips = compute_chip_frames(pill, disp, [160.0, 180.0])
        chips_bottom = chips[-1][1] + chips[-1][3]

        sx, sy, sw, sh = compute_summary_frame(
            disp,
            (320.0, 120.0),
            pill_bottom_y=chips_bottom,
        )
        self.assertGreaterEqual(sy, 115.0)
        self.assertGreater(sy, chips_bottom)
        self.assertAlmostEqual(sx, round(1440.0 * 0.20), delta=2.0)
        self.assertGreaterEqual(sw, 220.0)
        self.assertGreaterEqual(sh, 54.0)

    def test_explicit_position_clamped_within_secondary_display(self) -> None:
        disp = (1920.0, 100.0, 1600.0, 900.0)
        sx, sy, sw, sh = compute_summary_frame(disp, (300.0, 150.0), gx=9999.0, gy=-500.0)
        self.assertLessEqual(sx + sw, 1920.0 + 1600.0 - 16.0)
        self.assertGreaterEqual(sy, 100.0 + 16.0)


class TestStatusClassification(unittest.TestCase):
    def test_idle_and_quiet_listening_hide_chip(self) -> None:
        for txt in ("", "   ", "就绪", "Skydive", "Ready"):
            info = classify_status(txt)
            self.assertEqual(info.mode, "idle")
            self.assertFalse(info.is_active)
            self.assertFalse(info.show_chip)

        for txt in ("● 正在聆听…", "● 正在聆听… 直接说话", "● 正在听…", "Listening..."):
            info = classify_status(txt)
            self.assertEqual(info.mode, "listening")
            self.assertTrue(info.is_active)
            self.assertFalse(info.show_chip)
            self.assertIn("聆听中", info.menu_label)

    def test_thinking_acting_warning_error_stopped(self) -> None:
        think = classify_status("◌ 思考中…")
        self.assertEqual(think.mode, "thinking")
        self.assertTrue(think.is_active)
        self.assertTrue(think.show_chip)
        self.assertEqual(think.tone, "active")

        conn = classify_status("连接中…")
        self.assertEqual(conn.mode, "thinking")
        self.assertTrue(conn.show_chip)

        act = classify_status("⚙︎ click Submit")
        self.assertEqual(act.mode, "acting")
        self.assertTrue(act.is_active)
        self.assertTrue(act.show_chip)
        self.assertEqual(act.tone, "active")

        warn = classify_status("⚠︎ 内容被服务端过滤，已移除并重试…")
        self.assertEqual(warn.mode, "warning")
        self.assertTrue(warn.is_active)
        self.assertTrue(warn.show_chip)
        self.assertEqual(warn.tone, "warning")

        err = classify_status("出错：connection timeout")
        self.assertEqual(err.mode, "error")
        self.assertFalse(err.is_active)
        self.assertTrue(err.show_chip)
        self.assertEqual(err.tone, "error")

        mic_err = classify_status("麦克风/音频出错：no input device")
        self.assertEqual(mic_err.mode, "error")
        self.assertFalse(mic_err.is_active)

        stopped_reason = classify_status("■ 用户停止")
        self.assertEqual(stopped_reason.mode, "stopped")
        self.assertFalse(stopped_reason.is_active)
        self.assertTrue(stopped_reason.show_chip)

        stopped_bare = classify_status("■")
        self.assertEqual(stopped_bare.mode, "stopped")
        self.assertFalse(stopped_bare.show_chip)

    def test_text_only_status_classifies_as_clean_idle(self) -> None:
        info = classify_status("⌨ 纯文字模式（语音已关）")
        self.assertEqual(info.mode, "idle")
        self.assertFalse(info.is_active)
        self.assertFalse(info.show_chip)
        self.assertEqual(info.chip_text, "")
        self.assertEqual(info.tone, "neutral")
        self.assertIn("纯文字模式（语音已关）", info.menu_label)


class TestWaveHeights(unittest.TestCase):
    def test_bounds_and_idle_flat(self) -> None:
        self.assertEqual(compute_wave_heights(0.8, 1.0, mode="idle"), [WAVE_MIN_H] * 4)
        self.assertEqual(compute_wave_heights(0.8, 1.0, mode="stopped"), [WAVE_MIN_H] * 4)
        self.assertEqual(compute_wave_heights(0.8, 1.0, mode="error"), [WAVE_MIN_H] * 4)

        for lvl in (-1.0, 0.0, 0.35, 1.0, 5.0):
            for mode in ("listening", "thinking", "acting"):
                hs = compute_wave_heights(lvl, phase=0.9, mode=mode)
                self.assertEqual(len(hs), 4)
                for h in hs:
                    self.assertGreaterEqual(h, WAVE_MIN_H)
                    self.assertLessEqual(h, WAVE_MAX_H)

    def test_listening_reacts_to_audio_level_and_thinking_waves(self) -> None:
        quiet = compute_wave_heights(0.0, phase=0.5, mode="listening")
        loud = compute_wave_heights(0.9, phase=0.5, mode="listening")
        self.assertGreater(sum(loud), sum(quiet) + 12.0)

        t0 = compute_wave_heights(0.0, phase=0.0, mode="thinking")
        t1 = compute_wave_heights(0.0, phase=1.5, mode="thinking")
        self.assertNotEqual(t0, t1)
        self.assertGreater(max(t0), WAVE_MIN_H + 2.0)


class TestOverlayAPI(unittest.TestCase):
    def test_backward_compatible_public_api_and_dynamic_callbacks(self) -> None:
        ov = Overlay()
        self.assertIsInstance(ov.ready, threading.Event)
        self.assertTrue(callable(run_app))

        required_methods = [
            "build",
            "set_display",
            "status",
            "user",
            "say",
            "pointer",
            "hide_pointer",
            "highlight_rect",
            "card",
            "clear_cards",
            "summary_card",
            "clear_summary",
            "set_audio_level",
            "set_listening",
            "set_voice_enabled",
        ]
        for name in required_methods:
            self.assertTrue(callable(getattr(ov, name, None)), f"Missing Overlay.{name}")

        sig = inspect.signature(Overlay.__init__)
        for param in ("on_stop", "on_quit", "on_text_submit", "on_toggle_mic"):
            self.assertIn(param, sig.parameters)

        # Verify dynamic callback reassignment (pattern used by voice.py)
        calls: list[str] = []
        ov.on_stop = lambda: calls.append("stop")
        ov.on_toggle_mic = lambda: calls.append("mic")
        ov._invoke_stop()
        ov._invoke_toggle_mic()
        self.assertEqual(calls, ["stop", "mic"])

    def test_voice_enabled_syncs_menu_item_mic_button_and_placeholder(self) -> None:
        import AppKit

        AppKit.NSApplication.sharedApplication()
        ov = Overlay()
        ov._voice_enabled = True
        ov._active = False
        self.assertEqual(ov._placeholder_text(), "点击麦克风或输入指令…")
        ov._active = True
        self.assertEqual(ov._placeholder_text(), "说话或输入指令…")

        # Attach real AppKit views/menu item without showing windows or starting runloop
        mic_toggles: list[str] = []
        mic_btn = ov_mod._MicButtonView.alloc().initWithFrame_callback_(
            AppKit.NSMakeRect(0.0, 0.0, 26.0, 26.0), lambda: mic_toggles.append("mic")
        )
        wave_view = ov_mod._WaveformView.alloc().initWithFrame_callback_(
            AppKit.NSMakeRect(0.0, 0.0, 28.0, 26.0), lambda: mic_toggles.append("wave")
        )
        menu_item = AppKit.NSMenuItem.alloc().initWithTitle_action_keyEquivalent_("", None, "")
        ov._mic_btn = mic_btn
        ov._wave_view = wave_view
        ov._menu_voice_item = menu_item
        ov._menu_status_item = AppKit.NSMenuItem.alloc().initWithTitle_action_keyEquivalent_("", None, "")

        # Simulate turning voice OFF while in idle/listening
        ov._active = False
        ov._apply_voice_enabled_on_main(False)
        self.assertFalse(ov._voice_enabled)
        self.assertEqual(menu_item.state(), AppKit.NSControlStateValueOff)
        self.assertEqual(menu_item.title(), "语音监听（已关闭 · 纯文字模式）")
        self.assertEqual(ov._placeholder_text(), "纯文字模式：输入指令按回车…")

        # Simulate built mic & waveform views receiving setMuted_/setVoiceEnabled_
        mic_btn.setMuted_(True)
        self.assertTrue(mic_btn._muted)
        self.assertIn("纯文字模式", str(mic_btn.toolTip()))
        wave_view.setVoiceEnabled_(True)
        self.assertIn("关闭语音", str(wave_view.toolTip()))

        # Turning voice back ON syncs checkmark and title
        ov._apply_voice_enabled_on_main(True)
        self.assertTrue(ov._voice_enabled)
        self.assertEqual(menu_item.state(), AppKit.NSControlStateValueOn)
        self.assertEqual(menu_item.title(), "语音监听（麦克风已开）")

        # Verify _MicButtonView renders muted slash without error
        rep = AppKit.NSBitmapImageRep.alloc().initWithBitmapDataPlanes_pixelsWide_pixelsHigh_bitsPerSample_samplesPerPixel_hasAlpha_isPlanar_colorSpaceName_bytesPerRow_bitsPerPixel_(
            None, 52, 52, 8, 4, True, False, AppKit.NSCalibratedRGBColorSpace, 0, 0
        )
        rep.setSize_((26.0, 26.0))
        ctx = AppKit.NSGraphicsContext.graphicsContextWithBitmapImageRep_(rep)
        AppKit.NSGraphicsContext.saveGraphicsState()
        AppKit.NSGraphicsContext.setCurrentContext_(ctx)
        mic_btn.drawRect_(AppKit.NSMakeRect(0.0, 0.0, 26.0, 26.0))
        AppKit.NSGraphicsContext.restoreGraphicsState()
        # Diagonal coral slash passes through center (13pt -> 26px)
        center = rep.colorAtX_y_(26, 26)
        self.assertGreater(center.redComponent(), center.blueComponent() + 0.25)

    def test_menubar_template_icon_and_cutout_transparency(self) -> None:
        import AppKit

        AppKit.NSApplication.sharedApplication()
        icon = ov_mod._build_menubar_icon()
        self.assertTrue(icon.isTemplate())
        self.assertEqual((icon.size().width, icon.size().height), (18.0, 18.0))

        # Draw over a vivid red background to verify cutout reveals red rather than erasing it
        rep = AppKit.NSBitmapImageRep.alloc().initWithBitmapDataPlanes_pixelsWide_pixelsHigh_bitsPerSample_samplesPerPixel_hasAlpha_isPlanar_colorSpaceName_bytesPerRow_bitsPerPixel_(
            None, 36, 36, 8, 4, True, False, AppKit.NSCalibratedRGBColorSpace, 0, 0
        )
        rep.setSize_((18.0, 18.0))
        ctx = AppKit.NSGraphicsContext.graphicsContextWithBitmapImageRep_(rep)
        AppKit.NSGraphicsContext.saveGraphicsState()
        AppKit.NSGraphicsContext.setCurrentContext_(ctx)
        AppKit.NSColor.colorWithRed_green_blue_alpha_(1.0, 0.0, 0.0, 1.0).setFill()
        AppKit.NSBezierPath.fillRect_(AppKit.NSMakeRect(0.0, 0.0, 18.0, 18.0))
        icon.drawInRect_(AppKit.NSMakeRect(0.0, 0.0, 18.0, 18.0))
        AppKit.NSGraphicsContext.restoreGraphicsState()

        # Corner outside 15x15 badge stays red; opaque badge area becomes dark; chevron cutout shows red
        corner = rep.colorAtX_y_(1, 1)
        self.assertGreater(corner.redComponent(), 0.9)
        badge_px = rep.colorAtX_y_(6, 6)
        self.assertLess(badge_px.redComponent(), 0.2)
        # Center of lower chevron apex (x=9pt -> 18px, y_cocoa=5.6pt -> top-down y=36-11.2=25px)
        cutout_px = rep.colorAtX_y_(18, 25)
        self.assertGreater(cutout_px.redComponent(), 0.8)
        self.assertGreater(cutout_px.alphaComponent(), 0.95)


class TestIconGenerator(unittest.TestCase):
    def test_generate_app_icon_image_layers_and_alpha(self) -> None:
        mod = _load_icon_module()
        with self.assertRaises(ValueError):
            mod.generate_app_icon_image(0)

        img = mod.generate_app_icon_image(size=256)
        self.assertIsInstance(img, Image.Image)
        self.assertEqual(img.mode, "RGBA")
        self.assertEqual(img.size, (256, 256))

        # Far outer corners are transparent outside the ~82% squircle
        self.assertEqual(img.getpixel((0, 0))[3], 0)
        self.assertEqual(img.getpixel((255, 0))[3], 0)

        # Frosted sky/silver-ice tile region near upper-left inside squircle is bright & blue-tinted
        r, g, b, a = img.getpixel((52, 52))
        self.assertEqual(a, 255)
        self.assertGreater(r, 200)
        self.assertGreater(b, r)

        # Central deep-midnight (#141D2E) sky-wing chevron stroke is present around center-bottom apex
        # Primary apex is at y ~= 0.5 + 0.096 = 0.596 -> ~152px on 256px canvas
        mr, mg, mb, ma = img.getpixel((128, 152))
        self.assertEqual(ma, 255)
        self.assertLess(mr, 60)
        self.assertLess(mg, 70)
        self.assertLess(mb, 90)

    def test_build_icns_and_cli_execution(self) -> None:
        mod = _load_icon_module()
        with tempfile.TemporaryDirectory(prefix="test_skydive_icns_") as tmp:
            tmp_path = Path(tmp)
            icns_path = tmp_path / "AppIcon.icns"
            preview_path = tmp_path / "preview.png"

            result = mod.build_icns(icns_path, preview_png=preview_path)
            self.assertEqual(result, icns_path)
            self.assertTrue(icns_path.exists())
            self.assertTrue(preview_path.exists())
            self.assertEqual(icns_path.read_bytes()[:4], b"icns")
            self.assertGreater(icns_path.stat().st_size, 10_000)

            with Image.open(preview_path) as prev:
                self.assertEqual(prev.size, (1024, 1024))
                self.assertEqual(prev.mode, "RGBA")

            # Also verify standalone CLI entry point
            cli_icns = tmp_path / "cli_out.icns"
            cli_png = tmp_path / "cli_preview.png"
            proc = subprocess.run(
                [sys.executable, str(ICON_SCRIPT), str(cli_icns), "--preview", str(cli_png)],
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual(proc.returncode, 0)
            self.assertTrue(cli_icns.exists())
            self.assertEqual(cli_icns.read_bytes()[:4], b"icns")
            self.assertTrue(cli_png.exists())


if __name__ == "__main__":
    unittest.main()
