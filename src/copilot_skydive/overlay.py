"""On-screen overlay (Skydive's Glass/Composer layer, simplified).

Two borderless panels, both with NSWindowSharingNone so screenshots never include them
(verified: `screencapture` skips them, so the model never sees its own drawings):

- canvas: full-display, click-through. Click ripples, a halo for the agent pointer, and
  floating cards (short summaries pinned next to on-screen content, like the demo's email
  triage cards).
- hud: top-right panel. Listening/working status, your transcribed words, the model's text
  answer, and a Stop button.

All public methods are thread-safe (marshalled to the AppKit main thread).
"""

from __future__ import annotations

import os
import threading
from typing import Callable

import objc
from AppKit import (
    NSAppearance,
    NSApplication,
    NSApplicationActivationPolicyAccessory,
    NSBackingStoreBuffered,
    NSBezelStyleRounded,
    NSButton,
    NSColor,
    NSFont,
    NSMakeRect,
    NSPanel,
    NSScreen,
    NSStatusWindowLevel,
    NSTextField,
    NSView,
    NSVisualEffectView,
)
from Foundation import NSObject
from PyObjCTools import AppHelper
from Quartz import CABasicAnimation, CAShapeLayer, CATransaction, CGPathCreateWithEllipseInRect

_SHARING_NONE = 0
_JOIN_ALL_SPACES = (1 << 0) | (1 << 4) | (1 << 8)  # canJoinAllSpaces|stationary|fullScreenAuxiliary
_BORDERLESS_NONACTIVATING = 1 << 7


class _Flipped(NSView):
    def isFlipped(self):  # top-left origin, same as CG/global coordinates
        return True


class _StopTarget(NSObject):
    def initWithCallback_(self, cb):
        self = objc.super(_StopTarget, self).init()
        self.cb = cb
        return self

    def stop_(self, sender):
        self.cb()


def _primary_height() -> float:
    return float(NSScreen.screens()[0].frame().size.height)


def _cocoa_rect(x: float, y: float, w: float, h: float):
    """Global CG rect (top-left origin) -> Cocoa screen rect (bottom-left origin)."""
    return NSMakeRect(x, _primary_height() - (y + h), w, h)


def _panel(rect, mouse: bool) -> NSPanel:
    p = NSPanel.alloc().initWithContentRect_styleMask_backing_defer_(
        rect, _BORDERLESS_NONACTIVATING, NSBackingStoreBuffered, False)
    p.setOpaque_(False)
    p.setBackgroundColor_(NSColor.clearColor())
    p.setLevel_(NSStatusWindowLevel)
    p.setIgnoresMouseEvents_(not mouse)
    p.setHasShadow_(False)
    # debug only: SKYDIVE_OVERLAY_CAPTURABLE=1 lets screenshots include the overlay
    p.setSharingType_(1 if os.environ.get("SKYDIVE_OVERLAY_CAPTURABLE") == "1" else _SHARING_NONE)
    p.setCollectionBehavior_(_JOIN_ALL_SPACES)
    p.setHidesOnDeactivate_(False)
    return p


def _label(text: str, size: float, color, width: float, bold: bool = False) -> NSTextField:
    f = NSTextField.wrappingLabelWithString_(text)
    f.setFont_(NSFont.boldSystemFontOfSize_(size) if bold else NSFont.systemFontOfSize_(size))
    f.setTextColor_(color)
    f.setPreferredMaxLayoutWidth_(width)
    f.setSelectable_(False)
    return f


class Overlay:
    HUD_W = 440.0

    def __init__(self, on_stop: Callable[[], None] | None = None,
                 on_quit: Callable[[], None] | None = None) -> None:
        self.on_stop = on_stop or (lambda: None)
        self.on_quit = on_quit or self._default_quit
        self.ready = threading.Event()
        self._display = (0.0, 0.0, 1280.0, 800.0)
        self._cards: list[NSView] = []
        self._assistant = ""
        self._summary_box: NSView | None = None
        self._summary_lbl: NSTextField | None = None
        self._summary_text = ""
        self._summary_gen = 0

    def _default_quit(self) -> None:
        try:
            self.on_stop()
        finally:
            AppHelper.stopEventLoop()
            os._exit(0)

    # ------------------------------------------------------------------ lifecycle (main thread)

    def build(self) -> None:
        app = NSApplication.sharedApplication()
        app.setActivationPolicy_(NSApplicationActivationPolicyAccessory)
        x, y, w, h = self._display
        self.canvas = _panel(_cocoa_rect(x, y, w, h), mouse=False)
        root = _Flipped.alloc().initWithFrame_(NSMakeRect(0, 0, w, h))
        root.setWantsLayer_(True)
        self.canvas.setContentView_(root)
        self.root = root
        self.halo = CAShapeLayer.layer()
        self.halo.setPath_(CGPathCreateWithEllipseInRect(((-14, -14), (28, 28)), None))
        self.halo.setFillColor_(NSColor.colorWithRed_green_blue_alpha_(0.2, 0.55, 1, 0.18).CGColor())
        self.halo.setStrokeColor_(NSColor.colorWithRed_green_blue_alpha_(0.2, 0.55, 1, 0.9).CGColor())
        self.halo.setLineWidth_(2.5)
        self.halo.setHidden_(True)
        root.layer().addSublayer_(self.halo)
        self.canvas.orderFrontRegardless()

        self.hud = _panel(NSMakeRect(0, 0, self.HUD_W, 120), mouse=True)
        fx = NSVisualEffectView.alloc().initWithFrame_(NSMakeRect(0, 0, self.HUD_W, 120))
        fx.setMaterial_(13)  # .hudWindow
        fx.setAppearance_(NSAppearance.appearanceNamed_("NSAppearanceNameVibrantDark"))
        fx.setBlendingMode_(0)  # behindWindow
        fx.setState_(1)  # active
        fx.setWantsLayer_(True)
        fx.layer().setCornerRadius_(14)
        fx.layer().setMasksToBounds_(True)
        self.hud.setContentView_(fx)
        self.fx = fx
        white = NSColor.whiteColor()
        grey = NSColor.colorWithWhite_alpha_(1, 0.6)
        inner = self.HUD_W - 32
        self.status_lbl = _label("Skydive", 12, grey, inner)
        self.user_lbl = _label("", 13, NSColor.colorWithRed_green_blue_alpha_(0.6, 0.8, 1, 1), inner)
        self.text_lbl = _label("", 15, white, inner)
        self.stop_target = _StopTarget.alloc().initWithCallback_(self.on_stop)
        self.stop_btn = NSButton.buttonWithTitle_target_action_("■ 停止", self.stop_target, "stop:")
        self.stop_btn.setBezelStyle_(NSBezelStyleRounded)
        self.quit_target = _StopTarget.alloc().initWithCallback_(self.on_quit)
        self.quit_btn = NSButton.buttonWithTitle_target_action_("✕ 退出", self.quit_target, "stop:")
        self.quit_btn.setBezelStyle_(NSBezelStyleRounded)
        for v in (self.status_lbl, self.user_lbl, self.text_lbl, self.stop_btn, self.quit_btn):
            fx.addSubview_(v)
        self._layout_hud()
        self.hud.orderFrontRegardless()
        self.ready.set()

    def _layout_hud(self) -> None:
        pad, gap, inner = 16.0, 8.0, self.HUD_W - 32
        views = [v for v in (self.status_lbl, self.user_lbl, self.text_lbl) if v.stringValue()]
        sizes = [v.sizeThatFits_((inner, 10_000)) for v in views]
        btn_h = 28.0
        h = pad + sum(s.height for s in sizes) + gap * len(views) + btn_h + pad
        h = min(h, 640.0)
        # stack top-down (fx is not flipped: y grows upward)
        top = h - pad
        for v, s in zip(views, sizes):
            top -= s.height
            v.setFrame_(NSMakeRect(pad, top, inner, s.height))
            top -= gap
        for v in (self.status_lbl, self.user_lbl, self.text_lbl):
            v.setHidden_(v not in views)
        self.quit_btn.setFrame_(NSMakeRect(self.HUD_W - pad - 76, pad - 4, 76, btn_h))
        self.stop_btn.setFrame_(NSMakeRect(self.HUD_W - pad - 76 - 8 - 84, pad - 4, 84, btn_h))
        x, y, w, _ = self._display
        self.hud.setFrame_display_(_cocoa_rect(x + w - self.HUD_W - 24, y + 48, self.HUD_W, h), True)
        self.fx.setFrame_(NSMakeRect(0, 0, self.HUD_W, h))

    # ------------------------------------------------------------------ thread-safe API

    def _ui(self, fn, *args) -> None:
        AppHelper.callAfter(fn, *args)

    def set_display(self, x: float, y: float, w: float, h: float) -> None:
        def go():
            if self._display == (x, y, w, h):
                return
            self._display = (x, y, w, h)
            self.canvas.setFrame_display_(_cocoa_rect(x, y, w, h), True)
            self.root.setFrame_(NSMakeRect(0, 0, w, h))
            self._layout_hud()
        self._ui(go)

    def status(self, text: str) -> None:
        def go():
            self.status_lbl.setStringValue_(text)
            self._layout_hud()
        self._ui(go)

    def user(self, text: str) -> None:
        def go():
            self.user_lbl.setStringValue_(f"🎙 {text}" if text else "")
            self._layout_hud()
        self._ui(go)

    def say(self, text: str, append: bool = False) -> None:
        def go():
            self._assistant = (self._assistant + text) if append else text
            self.text_lbl.setStringValue_(self._assistant[-1800:])
            self._layout_hud()
        self._ui(go)

    def pointer(self, gx: float, gy: float, click: bool = False) -> None:
        """Move the halo to global point (gx, gy); click=True adds a ripple."""
        def go():
            x, y, _, _ = self._display
            lx, ly = gx - x, gy - y
            CATransaction.begin()
            CATransaction.setAnimationDuration_(0.18)
            self.halo.setHidden_(False)
            self.halo.setPosition_((lx, ly))
            CATransaction.commit()
            if click:
                r = CAShapeLayer.layer()
                r.setPath_(CGPathCreateWithEllipseInRect(((-18, -18), (36, 36)), None))
                r.setFillColor_(NSColor.clearColor().CGColor())
                r.setStrokeColor_(NSColor.colorWithRed_green_blue_alpha_(0.2, 0.55, 1, 1).CGColor())
                r.setLineWidth_(3)
                r.setPosition_((lx, ly))
                r.setOpacity_(0)
                self.root.layer().addSublayer_(r)
                grow = CABasicAnimation.animationWithKeyPath_("transform.scale")
                grow.setFromValue_(0.4)
                grow.setToValue_(1.8)
                grow.setDuration_(0.6)
                fade = CABasicAnimation.animationWithKeyPath_("opacity")
                fade.setFromValue_(1.0)
                fade.setToValue_(0.0)
                fade.setDuration_(0.6)
                r.addAnimation_forKey_(grow, "g")
                r.addAnimation_forKey_(fade, "f")
                AppHelper.callLater(0.7, r.removeFromSuperlayer)
        self._ui(go)

    def card(self, text: str, gx: float, gy: float, title: str = "") -> None:
        """Pin a translucent card with its top-left at global point (gx, gy)."""
        def go():
            x, y, w, h = self._display
            cw = 300.0
            body = (f"{title} · {text}" if title else text)
            lbl = _label(body, 15, NSColor.colorWithWhite_alpha_(0.08, 1), cw - 28)
            sz = lbl.sizeThatFits_((cw - 28, 10_000))
            ch = sz.height + 24
            lx = min(max(gx - x, 8), w - cw - 8)
            ly = min(max(gy - y, 8), h - ch - 8)
            box = _Flipped.alloc().initWithFrame_(NSMakeRect(lx, ly, cw, ch))
            box.setWantsLayer_(True)
            box.layer().setBackgroundColor_(NSColor.colorWithWhite_alpha_(1, 0.93).CGColor())
            box.layer().setCornerRadius_(14)
            box.layer().setShadowOpacity_(0.25)
            box.layer().setShadowRadius_(12)
            lbl.setFrame_(NSMakeRect(14, 12, cw - 28, sz.height))
            box.addSubview_(lbl)
            self.root.addSubview_(box)
            self._cards.append(box)
        self._ui(go)

    def hide_pointer(self) -> None:
        def go():
            self.halo.setHidden_(True)
        self._ui(go)

    def summary_card(self, text: str, append: bool = False, done: bool = False,
                     gx: float | None = None, gy: float | None = None,
                     auto_hide_s: float = 10.0) -> None:
        """Skydive-style dark translucent floating card with streaming typing dot and auto-fade."""
        def go():
            self._summary_gen += 1
            gen = self._summary_gen
            self._summary_text = (self._summary_text + text) if append else text
            body = self._summary_text.strip()
            if not body:
                if self._summary_box is not None:
                    self._summary_box.removeFromSuperview()
                    self._summary_box = None
                    self._summary_lbl = None
                return
            shown = body if done else (body + " ●")
            x, y, w, h = self._display
            max_cw = min(540.0, max(320.0, w * 0.34))
            pad_x, pad_y = 20.0, 16.0
            if self._summary_box is None or self._summary_lbl is None:
                box = _Flipped.alloc().initWithFrame_(NSMakeRect(0, 0, 320, 64))
                box.setWantsLayer_(True)
                layer = box.layer()
                layer.setBackgroundColor_(NSColor.colorWithRed_green_blue_alpha_(0.07, 0.07, 0.09, 0.88).CGColor())
                layer.setBorderColor_(NSColor.colorWithWhite_alpha_(1.0, 0.16).CGColor())
                layer.setBorderWidth_(1.0)
                layer.setCornerRadius_(16.0)
                layer.setShadowOpacity_(0.35)
                layer.setShadowRadius_(18.0)
                lbl = _label(shown, 16, NSColor.whiteColor(), max_cw - pad_x * 2)
                box.addSubview_(lbl)
                self.root.addSubview_(box)
                self._summary_box = box
                self._summary_lbl = lbl
            else:
                self._summary_lbl.setStringValue_(shown)
                self._summary_lbl.setPreferredMaxLayoutWidth_(max_cw - pad_x * 2)

            sz = self._summary_lbl.sizeThatFits_((max_cw - pad_x * 2, 10_000))
            cw = max(220.0, min(max_cw, sz.width + pad_x * 2 + 4.0))
            ch = min(h - 80.0, sz.height + pad_y * 2)
            lx = (gx - x) if gx is not None else round(w * 0.28)
            ly = (gy - y) if gy is not None else round(h * 0.22)
            lx = min(max(lx, 16.0), w - cw - 16.0)
            ly = min(max(ly, 16.0), h - ch - 16.0)
            self._summary_box.setAlphaValue_(1.0)
            self._summary_box.setFrame_(NSMakeRect(lx, ly, cw, ch))
            self._summary_lbl.setFrame_(NSMakeRect(pad_x, pad_y, cw - pad_x * 2, ch - pad_y * 2))

            if done and auto_hide_s > 0:
                def _fade():
                    if self._summary_gen != gen or self._summary_box is None:
                        return
                    self._summary_box.removeFromSuperview()
                    self._summary_box = None
                    self._summary_lbl = None
                    self._summary_text = ""

                AppHelper.callLater(auto_hide_s, _fade)
        self._ui(go)

    def clear_summary(self) -> None:
        def go():
            self._summary_gen += 1
            self._summary_text = ""
            if self._summary_box is not None:
                self._summary_box.removeFromSuperview()
                self._summary_box = None
                self._summary_lbl = None
        self._ui(go)

    def clear_cards(self) -> None:
        def go():
            for c in self._cards:
                c.removeFromSuperview()
            self._cards.clear()
        self._ui(go)


def run_app(overlay: Overlay, worker: Callable[[], None]) -> None:
    """Run AppKit on the main thread; `worker` runs in a background thread. Returns when the
    worker finishes (or on Ctrl-C)."""
    NSApplication.sharedApplication()

    def start():
        overlay.build()
        t = threading.Thread(target=_wrap, args=(worker,), daemon=True)
        t.start()

    AppHelper.callAfter(start)
    AppHelper.runEventLoop(installInterrupt=True)


def _wrap(worker: Callable[[], None]) -> None:
    try:
        worker()
    finally:
        AppHelper.callAfter(AppHelper.stopEventLoop)
