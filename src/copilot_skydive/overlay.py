"""Native macOS Liquid Glass overlay & interactive pill composer for Copilot Skydive.

Architecture:
- Full-display click-through canvas panel (`NSWindowSharingNone` unless
  `SKYDIVE_OVERLAY_CAPTURABLE=1`) hosting the crisp vector agent pointer, click ink-ring
  ripples, target highlight outlines, pinned Liquid Glass callout cards, and the dark
  obsidian streaming answer card.
- Top-center floating frosted-glass pill composer (`NSPanel`, non-activating until the user
  explicitly clicks into the text field) with two visual states (Idle / Active), an animated
  4-dot audio equalizer, and up to two stacked click-through frosted micro-chips directly
  below it.
- Native macOS menu bar `NSStatusItem` with a monochrome template badge icon and quick
  controls (status header, show/hide composer, stop, quit).

All public `Overlay` methods are thread-safe (marshalled to the AppKit main thread).
Pure layout, status classification, and waveform math helpers are exported at module level
for headless unit testing.
"""

from __future__ import annotations

import math
import os
import threading
from dataclasses import dataclass
from typing import Callable, Sequence

import objc
from AppKit import (
    NSAnimationContext,
    NSAppearance,
    NSAppearanceNameVibrantLight,
    NSApplication,
    NSApplicationActivationPolicyAccessory,
    NSAttributedString,
    NSBackingStoreBuffered,
    NSBezierPath,
    NSColor,
    NSCompositingOperationDestinationOut,
    NSControlStateValueOff,
    NSControlStateValueOn,
    NSFocusRingTypeNone,
    NSFont,
    NSFontAttributeName,
    NSFontWeightMedium,
    NSFontWeightRegular,
    NSFontWeightSemibold,
    NSForegroundColorAttributeName,
    NSGraphicsContext,
    NSImage,
    NSLineBreakByTruncatingTail,
    NSLineCapStyleRound,
    NSLineJoinStyleRound,
    NSMakePoint,
    NSMakeRect,
    NSMenu,
    NSMenuItem,
    NSMutableAttributedString,
    NSMutableParagraphStyle,
    NSPanel,
    NSParagraphStyleAttributeName,
    NSScreen,
    NSStatusBar,
    NSStatusWindowLevel,
    NSTextField,
    NSVariableStatusItemLength,
    NSView,
    NSVisualEffectBlendingModeBehindWindow,
    NSVisualEffectMaterialPopover,
    NSVisualEffectStateActive,
    NSVisualEffectView,
    NSWorkspace,
)
from Foundation import NSObject, NSRunLoop, NSRunLoopCommonModes, NSTimer
from PyObjCTools import AppHelper
from Quartz import (
    CABasicAnimation,
    CAMediaTimingFunction,
    CAShapeLayer,
    CATransaction,
    CGContextBeginTransparencyLayer,
    CGContextEndTransparencyLayer,
    CGPathAddLineToPoint,
    CGPathCloseSubpath,
    CGPathCreateMutable,
    CGPathCreateWithEllipseInRect,
    CGPathCreateWithRoundedRect,
    CGPathMoveToPoint,
    CGRectMake,
    CGSizeMake,
    kCAMediaTimingFunctionEaseOut,
)

# ------------------------------------------------------------------ pure geometry & state helpers

Rect = tuple[float, float, float, float]

PILL_MIN_W = 276.0
PILL_MAX_W = 360.0
PILL_H = 38.0
PILL_RADIUS = 19.0
PILL_TOP_GAP = 10.0
DEFAULT_TOP_INSET = 38.0

CHIP_H = 26.0
CHIP_RADIUS = 13.0
CHIP_GAP = 6.0
CHIP_PAD_X = 12.0
CHIP_MIN_W = 64.0
CHIP_MAX_W = 360.0
MAX_CHIPS = 2

WAVE_NUM_DOTS = 4
WAVE_DOT_W = 3.5
WAVE_DOT_GAP = 4.5
WAVE_MIN_H = 3.5
WAVE_MAX_H = 14.0
WAVE_FPS = 25.0

_SHARING_NONE = 0
_JOIN_ALL_SPACES = (1 << 0) | (1 << 4) | (1 << 8)  # canJoinAllSpaces|stationary|fullScreenAuxiliary
_BORDERLESS_NONACTIVATING = 1 << 7


@dataclass(frozen=True)
class StatusInfo:
    """Normalized classification of a raw status message for pill, chip, and menu bar."""

    mode: str  # idle | listening | thinking | acting | warning | error | stopped
    is_active: bool
    show_chip: bool
    chip_text: str
    tone: str  # neutral | active | warning | error
    menu_label: str


def classify_status(text: str) -> StatusInfo:
    """Classify a status string into composer state, micro-chip visibility, tone, and menu label."""
    raw = (text or "").strip()
    low = raw.lower()

    if not raw or low in ("idle", "ready", "skydive", "standby") or raw in ("就绪", "待命"):
        return StatusInfo(
            mode="idle",
            is_active=False,
            show_chip=False,
            chip_text="",
            tone="neutral",
            menu_label="Copilot Skydive · 就绪",
        )

    if (
        raw.startswith("⌨")
        or "纯文字模式" in raw
        or "语音已关" in raw
        or "text-only" in low
    ):
        return StatusInfo(
            mode="idle",
            is_active=False,
            show_chip=False,
            chip_text="",
            tone="neutral",
            menu_label="Copilot Skydive · 纯文字模式（语音已关）",
        )

    if raw.startswith("■") or "已停止" in raw or low.startswith("stopped") or low == "stop":
        detail = raw.lstrip("■").strip()
        return StatusInfo(
            mode="stopped",
            is_active=False,
            show_chip=bool(detail),
            chip_text=raw if detail else "",
            tone="neutral",
            menu_label="Copilot Skydive · 已停止",
        )

    if (
        raw.startswith("出错")
        or raw.startswith("错误")
        or "出错" in raw
        or "error" in low
        or "failed" in low
        or "麦克风" in raw
    ):
        return StatusInfo(
            mode="error",
            is_active=False,
            show_chip=True,
            chip_text=raw,
            tone="error",
            menu_label="Copilot Skydive · 出错",
        )

    if (
        raw.startswith("⚠")
        or "警告" in raw
        or "warning" in low
        or "过滤" in raw
        or "不完整" in raw
    ):
        return StatusInfo(
            mode="warning",
            is_active=True,
            show_chip=True,
            chip_text=raw,
            tone="warning",
            menu_label="Copilot Skydive · 提示",
        )

    if (
        raw.startswith("⚙")
        or any(k in raw for k in ("扫描", "点击", "输入", "执行", "滚动", "快捷键"))
        or any(k in low for k in ("running", "clicking", "typing", "acting", "executing"))
    ):
        return StatusInfo(
            mode="acting",
            is_active=True,
            show_chip=True,
            chip_text=raw,
            tone="active",
            menu_label="Copilot Skydive · 执行中",
        )

    if (
        raw.startswith("◌")
        or any(k in raw for k in ("思考", "连接"))
        or any(k in low for k in ("thinking", "connecting", "planning"))
    ):
        return StatusInfo(
            mode="thinking",
            is_active=True,
            show_chip=True,
            chip_text=raw,
            tone="active",
            menu_label="Copilot Skydive · 思考中",
        )

    if (
        raw.startswith("●")
        or "正在聆听" in raw
        or "正在听" in raw
        or "聆听" in raw
        or "listening" in low
    ):
        return StatusInfo(
            mode="listening",
            is_active=True,
            show_chip=False,
            chip_text="",
            tone="active",
            menu_label="Copilot Skydive · 聆听中",
        )

    short = raw[:16] + ("…" if len(raw) > 16 else "")
    return StatusInfo(
        mode="acting",
        is_active=True,
        show_chip=True,
        chip_text=raw,
        tone="neutral",
        menu_label=f"Copilot Skydive · {short}",
    )


def compute_top_inset(
    display: Rect,
    visible_frame_top_inset: float | None = None,
    default_inset: float = DEFAULT_TOP_INSET,
) -> float:
    """Compute safe top inset below the macOS menu bar / notch for `display`."""
    _ = display
    if visible_frame_top_inset is None:
        return float(default_inset)
    return max(0.0, float(visible_frame_top_inset))


def compute_pill_frame(
    display: Rect,
    text_width: float = 0.0,
    top_inset: float | None = None,
    active: bool = False,
) -> Rect:
    """Compute global CG top-left frame `(x, y, w, h)` for the centered floating pill composer."""
    dx, dy, dw, _dh = display
    # Left/right padding + control cluster width inside the capsule
    chrome = 93.0 if active else 57.0
    desired = max(PILL_MIN_W, min(PILL_MAX_W, float(text_width) + chrome + 14.0))
    max_avail = max(180.0, dw - 32.0)
    pw = min(desired, max_avail)
    px = dx + round((dw - pw) * 0.5)
    py = dy + compute_top_inset(display, top_inset) + PILL_TOP_GAP
    return (float(px), float(py), float(pw), float(PILL_H))


def compute_chip_frames(
    pill_frame: Rect,
    display: Rect,
    chip_widths: Sequence[float],
    gap: float = CHIP_GAP,
    chip_h: float = CHIP_H,
    pad_x: float = CHIP_PAD_X,
    min_w: float = CHIP_MIN_W,
    max_w: float = CHIP_MAX_W,
    max_chips: int = MAX_CHIPS,
) -> list[Rect]:
    """Compute stacked centered micro-chip frames directly beneath `pill_frame`."""
    px, py, pw, ph = pill_frame
    dx, _dy, dw, _dh = display
    center_x = px + pw * 0.5
    avail_max = max(min_w, min(max_w, dw - 32.0))
    frames: list[Rect] = []
    for idx, content_w in enumerate(list(chip_widths)[:max_chips]):
        cw = max(min_w, min(avail_max, float(content_w) + pad_x * 2.0))
        cx = round(center_x - cw * 0.5)
        cx = min(max(cx, dx + 16.0), dx + dw - cw - 16.0)
        cy = py + ph + gap + idx * (chip_h + gap)
        frames.append((float(cx), float(cy), float(cw), float(chip_h)))
    return frames


def compute_summary_frame(
    display: Rect,
    content_size: tuple[float, float],
    gx: float | None = None,
    gy: float | None = None,
    pill_bottom_y: float | None = None,
) -> Rect:
    """Compute global CG frame `(x, y, w, h)` for the dark obsidian answer card.

    Defaults to upper-left-center (`x ~= 20%`, `y >= 115pt` and safely below `pill_bottom_y`)
    so it never overlaps the top-center pill + micro-chip stack.
    """
    dx, dy, dw, dh = display
    pad_x, pad_y = 18.0, 16.0
    max_cw = min(520.0, max(300.0, dw * 0.34))
    cw = max(220.0, min(max_cw, float(content_size[0]) + pad_x * 2.0 + 4.0))
    cw = min(cw, max(180.0, dw - 32.0))
    max_ch = max(54.0, dh - 96.0)
    ch = min(max_ch, max(54.0, float(content_size[1]) + pad_y * 2.0))

    safe_top = dy + 115.0
    if pill_bottom_y is not None:
        safe_top = max(safe_top, float(pill_bottom_y) + 16.0)

    target_x = float(gx) if gx is not None else (dx + round(dw * 0.20))
    target_y = float(gy) if gy is not None else safe_top

    lx = min(max(target_x, dx + 16.0), dx + dw - cw - 16.0)
    ly = min(max(target_y, dy + 16.0), dy + dh - ch - 16.0)
    return (float(lx), float(ly), float(cw), float(ch))


def compute_wave_heights(
    level: float,
    phase: float,
    mode: str = "listening",
    num_dots: int = WAVE_NUM_DOTS,
    min_h: float = WAVE_MIN_H,
    max_h: float = WAVE_MAX_H,
) -> list[float]:
    """Compute vertical capsule heights for the 4-dot animated equalizer/waveform indicator."""
    if num_dots <= 0:
        return []
    lvl = max(0.0, min(1.0, float(level)))
    span = max(0.0, float(max_h) - float(min_h))

    if mode in ("idle", "stopped", "error"):
        return [float(min_h)] * num_dots

    heights: list[float] = []
    if mode in ("thinking", "acting", "warning"):
        for i in range(num_dots):
            pulse = 0.5 + 0.5 * math.sin(phase - i * 0.85)
            h = min_h + span * (0.14 + 0.52 * pulse)
            heights.append(max(min_h, min(max_h, h)))
        return heights

    # Listening mode: reactive voice equalizer when speaking, calm micro-breath when quiet
    for i in range(num_dots):
        profile = 0.68 + 0.32 * math.sin(math.pi * (i + 0.5) / num_dots)
        if lvl <= 0.03:
            breath = 0.5 + 0.5 * math.sin(phase * 0.7 - i * 0.8)
            h = min_h + span * 0.14 * breath
        else:
            energy = lvl ** 0.72
            osc = 0.66 + 0.34 * math.sin(phase * 1.85 + i * 1.25)
            h = min_h + span * energy * profile * osc
        heights.append(max(min_h, min(max_h, h)))
    return heights


# ------------------------------------------------------------------ AppKit / Quartz helpers


def _primary_height() -> float:
    screens = NSScreen.screens()
    if not screens:
        return 800.0
    return float(screens[0].frame().size.height)


def _cocoa_rect(x: float, y: float, w: float, h: float):
    """Global CG rect (top-left origin) -> Cocoa screen rect (bottom-left origin)."""
    return NSMakeRect(x, _primary_height() - (y + h), w, h)


def _find_screen_top_inset(display: Rect) -> float | None:
    """Resolve menu bar + notch top inset from the matching NSScreen.visibleFrame()."""
    screens = NSScreen.screens()
    if not screens:
        return None
    ph = float(screens[0].frame().size.height)
    dx, dy, dw, dh = display
    for scr in screens:
        f = scr.frame()
        vf = scr.visibleFrame()
        sx = float(f.origin.x)
        sy = ph - float(f.origin.y + f.size.height)
        sw = float(f.size.width)
        sh = float(f.size.height)
        if (
            abs(sx - dx) <= 4.0
            and abs(sy - dy) <= 4.0
            and abs(sw - dw) <= 4.0
            and abs(sh - dh) <= 4.0
        ):
            top_inset = float((f.origin.y + f.size.height) - (vf.origin.y + vf.size.height))
            return max(0.0, top_inset)
    return None


def _capsule_mask_image(width: float, height: float, radius: float) -> NSImage:
    """Create a resolution-independent rounded-capsule mask image for NSVisualEffectView."""
    w = max(1.0, float(width))
    h = max(1.0, float(height))
    r = min(float(radius), w * 0.5, h * 0.5)

    def _draw(rect) -> bool:
        NSColor.clearColor().setFill()
        NSBezierPath.fillRect_(rect)
        NSColor.blackColor().setFill()
        path = NSBezierPath.bezierPathWithRoundedRect_xRadius_yRadius_(rect, r, r)
        path.fill()
        return True

    return NSImage.imageWithSize_flipped_drawingHandler_((w, h), False, _draw)


def _build_menubar_icon() -> NSImage:
    """Draw a Retina-crisp 18x18pt monochrome template icon (rounded badge + sky-wing cutout)."""

    def _draw(rect) -> bool:
        ctx = NSGraphicsContext.currentContext()
        if ctx is None:
            return False
        cg = ctx.CGContext()
        CGContextBeginTransparencyLayer(cg, None)
        ctx.saveGraphicsState()
        try:
            # Rounded-square 15x15pt badge centered in 18x18pt canvas
            badge = NSBezierPath.bezierPathWithRoundedRect_xRadius_yRadius_(
                NSMakeRect(1.5, 1.5, 15.0, 15.0), 4.0, 4.0
            )
            NSColor.blackColor().setFill()
            badge.fill()

            # Punch out crisp stylized downward double sky-wing chevron inside isolated layer
            ctx.setCompositingOperation_(NSCompositingOperationDestinationOut)
            NSColor.blackColor().setStroke()

            main_wing = NSBezierPath.bezierPath()
            main_wing.setLineWidth_(2.05)
            main_wing.setLineCapStyle_(NSLineCapStyleRound)
            main_wing.setLineJoinStyle_(NSLineJoinStyleRound)
            main_wing.moveToPoint_(NSMakePoint(4.9, 9.5))
            main_wing.lineToPoint_(NSMakePoint(9.0, 5.6))
            main_wing.lineToPoint_(NSMakePoint(13.1, 9.5))
            main_wing.stroke()

            upper_wing = NSBezierPath.bezierPath()
            upper_wing.setLineWidth_(1.6)
            upper_wing.setLineCapStyle_(NSLineCapStyleRound)
            upper_wing.setLineJoinStyle_(NSLineJoinStyleRound)
            upper_wing.moveToPoint_(NSMakePoint(6.6, 12.6))
            upper_wing.lineToPoint_(NSMakePoint(9.0, 10.3))
            upper_wing.lineToPoint_(NSMakePoint(11.4, 12.6))
            upper_wing.stroke()
        finally:
            ctx.restoreGraphicsState()
            CGContextEndTransparencyLayer(cg)
        return True

    img = NSImage.imageWithSize_flipped_drawingHandler_((18.0, 18.0), False, _draw)
    img.setTemplate_(True)
    return img


def _build_pointer_path():
    """Original minimalist macOS-style vector pointer arrow with tip at (0, 0)."""
    path = CGPathCreateMutable()
    CGPathMoveToPoint(path, None, 0.0, 0.0)
    CGPathAddLineToPoint(path, None, 0.0, 19.5)
    CGPathAddLineToPoint(path, None, 4.6, 15.1)
    CGPathAddLineToPoint(path, None, 8.2, 22.2)
    CGPathAddLineToPoint(path, None, 10.8, 20.9)
    CGPathAddLineToPoint(path, None, 7.3, 13.9)
    CGPathAddLineToPoint(path, None, 13.6, 13.6)
    CGPathCloseSubpath(path)
    return path


def _panel(rect, mouse: bool, shadow: bool = False, interactive: bool = False) -> NSPanel:
    cls = _ComposerPanel if interactive else NSPanel
    p = cls.alloc().initWithContentRect_styleMask_backing_defer_(
        rect, _BORDERLESS_NONACTIVATING, NSBackingStoreBuffered, False
    )
    p.setOpaque_(False)
    p.setBackgroundColor_(NSColor.clearColor())
    p.setLevel_(NSStatusWindowLevel)
    p.setIgnoresMouseEvents_(not mouse)
    p.setHasShadow_(shadow)
    if interactive:
        p.setBecomesKeyOnlyIfNeeded_(True)
    # debug only: SKYDIVE_OVERLAY_CAPTURABLE=1 lets screenshots include the overlay
    p.setSharingType_(1 if os.environ.get("SKYDIVE_OVERLAY_CAPTURABLE") == "1" else _SHARING_NONE)
    p.setCollectionBehavior_(_JOIN_ALL_SPACES)
    p.setHidesOnDeactivate_(False)
    return p


def _attributed_body(
    text: str,
    size: float,
    color,
    line_spacing: float = 4.0,
    weight: float = NSFontWeightRegular,
    title: str = "",
) -> NSAttributedString:
    para = NSMutableParagraphStyle.alloc().init()
    para.setLineSpacing_(line_spacing)
    if title:
        out = NSMutableAttributedString.alloc().init()
        title_font = NSFont.systemFontOfSize_weight_(size, NSFontWeightSemibold)
        body_font = NSFont.systemFontOfSize_weight_(size, weight)
        title_attrs = {
            NSFontAttributeName: title_font,
            NSForegroundColorAttributeName: color,
            NSParagraphStyleAttributeName: para,
        }
        body_attrs = {
            NSFontAttributeName: body_font,
            NSForegroundColorAttributeName: NSColor.colorWithWhite_alpha_(0.22, 1.0),
            NSParagraphStyleAttributeName: para,
        }
        out.appendAttributedString_(
            NSAttributedString.alloc().initWithString_attributes_(f"{title}\n", title_attrs)
        )
        out.appendAttributedString_(
            NSAttributedString.alloc().initWithString_attributes_(text, body_attrs)
        )
        return out

    font = NSFont.systemFontOfSize_weight_(size, weight)
    attrs = {
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: color,
        NSParagraphStyleAttributeName: para,
    }
    return NSAttributedString.alloc().initWithString_attributes_(text, attrs)


def _wrapping_label(width: float) -> NSTextField:
    f = NSTextField.wrappingLabelWithString_("")
    f.setPreferredMaxLayoutWidth_(width)
    f.setSelectable_(False)
    f.setDrawsBackground_(False)
    f.setBordered_(False)
    return f


# ------------------------------------------------------------------ custom AppKit views & delegates


class _FlippedView(NSView):
    def isFlipped(self):
        return True


class _ComposerPanel(NSPanel):
    def canBecomeKeyWindow(self):
        return True

    def canBecomeMainWindow(self):
        return False

    def mouseDown_(self, event):
        ov = getattr(self, "_overlay", None)
        if ov is not None:
            ov._focus_input_field()
        objc.super(_ComposerPanel, self).mouseDown_(event)


class _GlassCapsuleView(NSView):
    """Frosted Liquid Glass capsule surface tint, top specular edge, hairline border, and focus ring."""

    def initWithFrame_radius_tintAlpha_borderAlpha_(
        self, frame, radius: float, tint_alpha: float, border_alpha: float
    ):
        self = objc.super(_GlassCapsuleView, self).initWithFrame_(frame)
        if self is None:
            return None
        self._radius = float(radius)
        self._tint_alpha = float(tint_alpha)
        self._border_alpha = float(border_alpha)
        self._focused = False
        return self

    def isFlipped(self):
        return True

    def hitTest_(self, point):
        return None

    def setFocused_(self, focused: bool):
        flag = bool(focused)
        if self._focused != flag:
            self._focused = flag
            self.setNeedsDisplay_(True)

    def drawRect_(self, dirty_rect):
        b = self.bounds()
        w, h = float(b.size.width), float(b.size.height)
        if w <= 2.0 or h <= 2.0:
            return
        r = min(self._radius, w * 0.5, h * 0.5)

        # Translucent frosted white tint
        fill_path = NSBezierPath.bezierPathWithRoundedRect_xRadius_yRadius_(b, r, r)
        NSColor.colorWithWhite_alpha_(1.0, self._tint_alpha).setFill()
        fill_path.fill()

        # Subtle top inner glass specular highlight
        if w > r * 2.0:
            hi = NSBezierPath.bezierPath()
            hi.moveToPoint_(NSMakePoint(r * 0.85, 1.0))
            hi.lineToPoint_(NSMakePoint(w - r * 0.85, 1.0))
            hi.setLineWidth_(1.0)
            NSColor.colorWithWhite_alpha_(1.0, 0.85).setStroke()
            hi.stroke()

        # Outer border or active macOS blue focus ring
        if self._focused:
            inset = 1.0
            ring_r = max(1.0, r - inset)
            ring = NSBezierPath.bezierPathWithRoundedRect_xRadius_yRadius_(
                NSMakeRect(inset, inset, w - inset * 2.0, h - inset * 2.0), ring_r, ring_r
            )
            ring.setLineWidth_(1.75)
            NSColor.colorWithRed_green_blue_alpha_(
                66.0 / 255.0, 133.0 / 255.0, 244.0 / 255.0, 0.78
            ).setStroke()
            ring.stroke()
        else:
            inset = 0.5
            rim_r = max(1.0, r - inset)
            rim = NSBezierPath.bezierPathWithRoundedRect_xRadius_yRadius_(
                NSMakeRect(inset, inset, w - inset * 2.0, h - inset * 2.0), rim_r, rim_r
            )
            rim.setLineWidth_(1.0)
            NSColor.colorWithWhite_alpha_(0.0, self._border_alpha).setStroke()
            rim.stroke()


class _MicButtonView(NSView):
    """Minimal monochrome vector microphone button (26x26pt), with muted slash state."""

    def initWithFrame_callback_(self, frame, cb: Callable[[], None]):
        self = objc.super(_MicButtonView, self).initWithFrame_(frame)
        if self is None:
            return None
        self._cb = cb
        self._pressed = False
        self._muted = False
        self.setToolTip_("点击开启语音")
        return self

    def isFlipped(self):
        return True

    def acceptsFirstMouse_(self, event):
        return True

    def setMuted_(self, muted: bool):
        flag = bool(muted)
        self._muted = flag
        self.setToolTip_(
            "语音已关闭（纯文字模式），点击开启语音" if flag else "点击开启语音"
        )
        self.setNeedsDisplay_(True)

    def mouseDown_(self, event):
        self._pressed = True
        self.setNeedsDisplay_(True)

    def mouseUp_(self, event):
        was_pressed = self._pressed
        self._pressed = False
        self.setNeedsDisplay_(True)
        if not was_pressed:
            return
        pt = self.convertPoint_fromView_(event.locationInWindow(), None)
        b = self.bounds()
        if 0.0 <= pt.x <= b.size.width and 0.0 <= pt.y <= b.size.height:
            self._cb()

    def drawRect_(self, dirty_rect):
        b = self.bounds()
        cx = float(b.size.width) * 0.5
        cy = float(b.size.height) * 0.5

        if self._muted:
            bg = NSBezierPath.bezierPathWithOvalInRect_(NSMakeRect(0.5, 0.5, 25.0, 25.0))
            NSColor.colorWithRed_green_blue_alpha_(
                0.86, 0.30, 0.25, 0.16 if self._pressed else 0.09
            ).setFill()
            bg.fill()
        elif self._pressed:
            bg = NSBezierPath.bezierPathWithOvalInRect_(NSMakeRect(0.5, 0.5, 25.0, 25.0))
            NSColor.colorWithWhite_alpha_(0.0, 0.09).setFill()
            bg.fill()

        if self._muted:
            ink = NSColor.colorWithRed_green_blue_alpha_(
                0.42 if self._pressed else 0.48,
                0.42 if self._pressed else 0.48,
                0.46 if self._pressed else 0.52,
                0.92,
            )
        else:
            ink = NSColor.colorWithRed_green_blue_alpha_(
                0.14 if self._pressed else 0.227,
                0.14 if self._pressed else 0.227,
                0.16 if self._pressed else 0.235,
                1.0,
            )
        ink.setFill()
        ink.setStroke()

        # Mic capsule
        cap = NSBezierPath.bezierPathWithRoundedRect_xRadius_yRadius_(
            NSMakeRect(cx - 2.6, cy - 6.8, 5.2, 8.6), 2.6, 2.6
        )
        cap.fill()

        # Cradle U-arc (flipped coords: top is smaller y, bottom is larger y)
        arc = NSBezierPath.bezierPath()
        arc.setLineWidth_(1.5)
        arc.setLineCapStyle_(NSLineCapStyleRound)
        arc.appendBezierPathWithArcWithCenter_radius_startAngle_endAngle_clockwise_(
            NSMakePoint(cx, cy - 0.6), 5.0, 12.0, 168.0, False
        )
        arc.stroke()

        # Stem + base
        stem = NSBezierPath.bezierPath()
        stem.setLineWidth_(1.5)
        stem.setLineCapStyle_(NSLineCapStyleRound)
        stem.moveToPoint_(NSMakePoint(cx, cy + 4.4))
        stem.lineToPoint_(NSMakePoint(cx, cy + 7.2))
        stem.moveToPoint_(NSMakePoint(cx - 2.8, cy + 7.2))
        stem.lineToPoint_(NSMakePoint(cx + 2.8, cy + 7.2))
        stem.stroke()

        if self._muted:
            # Subtle light halo + crisp warm coral diagonal slash
            halo = NSBezierPath.bezierPath()
            halo.setLineWidth_(3.2)
            halo.setLineCapStyle_(NSLineCapStyleRound)
            halo.moveToPoint_(NSMakePoint(cx - 6.8, cy - 6.4))
            halo.lineToPoint_(NSMakePoint(cx + 6.8, cy + 6.4))
            NSColor.colorWithWhite_alpha_(1.0, 0.78).setStroke()
            halo.stroke()

            slash = NSBezierPath.bezierPath()
            slash.setLineWidth_(1.75)
            slash.setLineCapStyle_(NSLineCapStyleRound)
            slash.moveToPoint_(NSMakePoint(cx - 6.8, cy - 6.4))
            slash.lineToPoint_(NSMakePoint(cx + 6.8, cy + 6.4))
            NSColor.colorWithRed_green_blue_alpha_(
                0.78 if self._pressed else 0.84,
                0.24 if self._pressed else 0.29,
                0.21 if self._pressed else 0.25,
                0.94,
            ).setStroke()
            slash.stroke()


class _StopButtonView(NSView):
    """Circular solid obsidian Stop button (26x26pt) with centered white rounded square."""

    def initWithFrame_callback_(self, frame, cb: Callable[[], None]):
        self = objc.super(_StopButtonView, self).initWithFrame_(frame)
        if self is None:
            return None
        self._cb = cb
        self._pressed = False
        return self

    def isFlipped(self):
        return True

    def acceptsFirstMouse_(self, event):
        return True

    def mouseDown_(self, event):
        self._pressed = True
        self.setNeedsDisplay_(True)

    def mouseUp_(self, event):
        was_pressed = self._pressed
        self._pressed = False
        self.setNeedsDisplay_(True)
        if not was_pressed:
            return
        pt = self.convertPoint_fromView_(event.locationInWindow(), None)
        b = self.bounds()
        if 0.0 <= pt.x <= b.size.width and 0.0 <= pt.y <= b.size.height:
            self._cb()

    def drawRect_(self, dirty_rect):
        b = self.bounds()
        w, h = float(b.size.width), float(b.size.height)
        inset = 0.8 if self._pressed else 0.0
        circle = NSBezierPath.bezierPathWithOvalInRect_(
            NSMakeRect(inset, inset, w - inset * 2.0, h - inset * 2.0)
        )
        shade = 0.16 if self._pressed else 0.078
        NSColor.colorWithRed_green_blue_alpha_(shade, shade, shade + 0.008, 1.0).setFill()
        circle.fill()

        sq = 8.0
        sq_rect = NSMakeRect((w - sq) * 0.5, (h - sq) * 0.5, sq, sq)
        stop_icon = NSBezierPath.bezierPathWithRoundedRect_xRadius_yRadius_(sq_rect, 2.0, 2.0)
        NSColor.whiteColor().setFill()
        stop_icon.fill()


class _WaveformView(NSView):
    """Clickable 4-dot animated equalizer/waveform indicator that toggles voice OFF/ON."""

    def initWithFrame_(self, frame):
        return self.initWithFrame_callback_(frame, None)

    def initWithFrame_callback_(self, frame, cb: Callable[[], None] | None):
        self = objc.super(_WaveformView, self).initWithFrame_(frame)
        if self is None:
            return None
        self._cb = cb
        self._pressed = False
        self._voice_enabled = True
        self._heights: list[float] = [WAVE_MIN_H] * WAVE_NUM_DOTS
        self.setToolTip_("点击关闭语音（切为纯文字模式）")
        return self

    def isFlipped(self):
        return True

    def acceptsFirstMouse_(self, event):
        return True

    def setVoiceEnabled_(self, enabled: bool):
        flag = bool(enabled)
        self._voice_enabled = flag
        self.setToolTip_(
            "点击关闭语音（切为纯文字模式）" if flag else "语音已关闭，点击开启语音"
        )

    def mouseDown_(self, event):
        if self._cb is None:
            return
        self._pressed = True
        self.setNeedsDisplay_(True)

    def mouseUp_(self, event):
        was_pressed = self._pressed
        self._pressed = False
        self.setNeedsDisplay_(True)
        if not was_pressed or self._cb is None:
            return
        pt = self.convertPoint_fromView_(event.locationInWindow(), None)
        b = self.bounds()
        if 0.0 <= pt.x <= b.size.width and 0.0 <= pt.y <= b.size.height:
            self._cb()

    def setHeights_(self, heights):
        self._heights = list(heights)
        self.setNeedsDisplay_(True)

    def drawRect_(self, dirty_rect):
        b = self.bounds()
        w, h = float(b.size.width), float(b.size.height)
        if self._pressed:
            bg = NSBezierPath.bezierPathWithRoundedRect_xRadius_yRadius_(
                NSMakeRect(0.5, 1.0, w - 1.0, h - 2.0), 8.0, 8.0
            )
            NSColor.colorWithWhite_alpha_(0.0, 0.09).setFill()
            bg.fill()
        n = len(self._heights)
        if n == 0:
            return
        total_w = n * WAVE_DOT_W + (n - 1) * WAVE_DOT_GAP
        start_x = (w - total_w) * 0.5
        NSColor.colorWithRed_green_blue_alpha_(
            58.0 / 255.0, 58.0 / 255.0, 60.0 / 255.0, 0.92
        ).setFill()
        for i, dh in enumerate(self._heights):
            bh = max(WAVE_MIN_H, min(h - 2.0, float(dh)))
            x = start_x + i * (WAVE_DOT_W + WAVE_DOT_GAP)
            y = (h - bh) * 0.5
            r = WAVE_DOT_W * 0.5
            pill = NSBezierPath.bezierPathWithRoundedRect_xRadius_yRadius_(
                NSMakeRect(x, y, WAVE_DOT_W, bh), r, r
            )
            pill.fill()


class _DotIndicatorView(NSView):
    """Subtle tinted 6.5pt status dot shown inside Chip 2."""

    def initWithFrame_(self, frame):
        self = objc.super(_DotIndicatorView, self).initWithFrame_(frame)
        if self is None:
            return None
        self._tone = "neutral"
        return self

    def isFlipped(self):
        return True

    def setTone_(self, tone: str):
        if self._tone != tone:
            self._tone = tone
            self.setNeedsDisplay_(True)

    def drawRect_(self, dirty_rect):
        colors = {
            "active": (37.0 / 255.0, 99.0 / 255.0, 235.0 / 255.0, 0.92),
            "warning": (217.0 / 255.0, 119.0 / 255.0, 6.0 / 255.0, 0.95),
            "error": (220.0 / 255.0, 38.0 / 255.0, 38.0 / 255.0, 0.95),
            "neutral": (82.0 / 255.0, 82.0 / 255.0, 91.0 / 255.0, 0.80),
        }
        r, g, b, a = colors.get(self._tone, colors["neutral"])
        d = 6.5
        bounds = self.bounds()
        ox = (float(bounds.size.width) - d) * 0.5
        oy = (float(bounds.size.height) - d) * 0.5
        dot = NSBezierPath.bezierPathWithOvalInRect_(NSMakeRect(ox, oy, d, d))
        NSColor.colorWithRed_green_blue_alpha_(r, g, b, a).setFill()
        dot.fill()


class _ComposerTextField(NSTextField):
    """Borderless editable field that reliably gains key focus (and IME) on click."""

    def initWithFrame_overlay_(self, frame, overlay: "Overlay"):
        self = objc.super(_ComposerTextField, self).initWithFrame_(frame)
        if self is None:
            return None
        self._overlay = overlay
        return self

    def acceptsFirstMouse_(self, event):
        return True

    def mouseDown_(self, event):
        self._overlay._begin_text_activation()
        objc.super(_ComposerTextField, self).mouseDown_(event)


class _ComposerTextDelegate(NSObject):
    """Handles typing resize, Return submit, Escape cancel/stop, and focus ring state."""

    def initWithOverlay_(self, overlay: "Overlay"):
        self = objc.super(_ComposerTextDelegate, self).init()
        if self is None:
            return None
        self._overlay = overlay
        return self

    def controlTextDidBeginEditing_(self, notification):
        self._overlay._on_text_focus_change(True)

    def controlTextDidEndEditing_(self, notification):
        self._overlay._on_text_focus_change(False)

    def controlTextDidChange_(self, notification):
        self._overlay._layout_composer()

    def control_textView_doCommandBySelector_(self, control, textView, commandSelector):
        sel = (
            commandSelector.decode("utf-8", errors="ignore")
            if isinstance(commandSelector, bytes)
            else str(commandSelector)
        )
        if sel == "insertNewline:":
            if textView is not None and textView.hasMarkedText():
                return False
            self._overlay._handle_text_submit()
            return True
        if sel == "cancelOperation:":
            self._overlay._handle_escape()
            return True
        return False


class _CallbackTarget(NSObject):
    """Retained Objective-C target dispatching to a zero-arg Python callable."""

    def initWithCallback_(self, cb: Callable[[], None]):
        self = objc.super(_CallbackTarget, self).init()
        if self is None:
            return None
        self._cb = cb
        return self

    def fire_(self, sender):
        self._cb()


# ------------------------------------------------------------------ micro-chip helper wrapper


class _ChipSlot:
    """Manages one click-through frosted micro-chip panel stacked under the pill."""

    def __init__(self, has_dot: bool = False) -> None:
        self.has_dot = has_dot
        self.panel = _panel(NSMakeRect(0, 0, 120, CHIP_H), mouse=False, shadow=True)
        self.fx = NSVisualEffectView.alloc().initWithFrame_(NSMakeRect(0, 0, 120, CHIP_H))
        self.fx.setMaterial_(NSVisualEffectMaterialPopover)
        self.fx.setAppearance_(NSAppearance.appearanceNamed_(NSAppearanceNameVibrantLight))
        self.fx.setBlendingMode_(NSVisualEffectBlendingModeBehindWindow)
        self.fx.setState_(NSVisualEffectStateActive)
        self.fx.setWantsLayer_(True)
        self.fx.layer().setCornerRadius_(CHIP_RADIUS)
        self.fx.layer().setMasksToBounds_(True)
        self.panel.setContentView_(self.fx)

        self.surface = _GlassCapsuleView.alloc().initWithFrame_radius_tintAlpha_borderAlpha_(
            NSMakeRect(0, 0, 120, CHIP_H), CHIP_RADIUS, 0.88, 0.08
        )
        self.fx.addSubview_(self.surface)

        self.dot: _DotIndicatorView | None = None
        if has_dot:
            self.dot = _DotIndicatorView.alloc().initWithFrame_(NSMakeRect(10, 6, 10, 14))
            self.fx.addSubview_(self.dot)

        self.label = NSTextField.labelWithString_("")
        self.label.setFont_(NSFont.systemFontOfSize_weight_(12.0, NSFontWeightMedium))
        self.label.setTextColor_(
            NSColor.colorWithRed_green_blue_alpha_(29.0 / 255.0, 29.0 / 255.0, 31.0 / 255.0, 1.0)
        )
        self.label.setLineBreakMode_(NSLineBreakByTruncatingTail)
        self.label.setSelectable_(False)
        self.label.setDrawsBackground_(False)
        self.label.setBordered_(False)
        self.fx.addSubview_(self.label)

        self._mask_key: tuple[int, int] | None = None
        self.visible = False

    def measure_content_width(self, text: str) -> float:
        self.label.setStringValue_(text)
        sz = self.label.sizeThatFits_((CHIP_MAX_W, CHIP_H))
        dot_extra = 12.0 if self.has_dot else 0.0
        return float(sz.width) + dot_extra

    def show_at(self, frame: Rect, text: str, tone: str = "neutral") -> None:
        cx, cy, cw, ch = frame
        self.label.setStringValue_(text)
        if self.dot is not None:
            self.dot.setTone_(tone)
        self.panel.setFrame_display_(_cocoa_rect(cx, cy, cw, ch), True)
        self.fx.setFrame_(NSMakeRect(0.0, 0.0, cw, ch))
        self.surface.setFrame_(NSMakeRect(0.0, 0.0, cw, ch))

        key = (int(round(cw)), int(round(ch)))
        if key != self._mask_key:
            self.fx.setMaskImage_(_capsule_mask_image(cw, ch, CHIP_RADIUS))
            self._mask_key = key

        text_x = CHIP_PAD_X
        if self.dot is not None:
            self.dot.setFrame_(NSMakeRect(CHIP_PAD_X - 2.0, (ch - 14.0) * 0.5, 10.0, 14.0))
            text_x = CHIP_PAD_X + 12.0
        text_w = max(20.0, cw - text_x - CHIP_PAD_X)
        # Vertically center 12pt single-line label inside 26pt capsule (AppKit non-flipped fx)
        lbl_h = 16.0
        self.label.setFrame_(NSMakeRect(text_x, (ch - lbl_h) * 0.5 - 0.5, text_w, lbl_h))
        self.panel.orderFrontRegardless()
        self.panel.invalidateShadow()
        self.visible = True

    def hide(self) -> None:
        if self.visible:
            self.panel.orderOut_(None)
            self.visible = False


# ------------------------------------------------------------------ main Overlay class


class Overlay:
    """Thread-safe macOS Liquid Glass floating pill composer, menu bar icon, and canvas overlay."""

    HUD_W = PILL_MAX_W

    def __init__(
        self,
        on_stop: Callable[[], None] | None = None,
        on_quit: Callable[[], None] | None = None,
        on_text_submit: Callable[[str], None] | None = None,
        on_toggle_mic: Callable[[], None] | None = None,
    ) -> None:
        self.on_stop = on_stop or (lambda: None)
        self.on_quit = on_quit or self._default_quit
        self.on_text_submit = on_text_submit
        self.on_toggle_mic = on_toggle_mic
        self.ready = threading.Event()

        self._display: Rect = (0.0, 0.0, 1280.0, 800.0)
        self._built = False
        self._composer_visible = True
        self._voice_enabled = True
        self._active = False
        self._text_focused = False
        self._prev_app = None
        self._audio_level = 0.0
        self._smoothed_level = 0.0
        self._wave_phase = 0.0
        self._wave_timer: NSTimer | None = None

        self._status_info: StatusInfo = classify_status("")
        self._user_text = ""
        self._assistant = ""
        self._pill_frame: Rect = compute_pill_frame(self._display)
        self._chips_bottom_y: float = self._pill_frame[1] + self._pill_frame[3]
        self._pill_mask_key: tuple[int, int] | None = None

        self._cards: list[NSView] = []
        self._summary_box: NSView | None = None
        self._summary_lbl: NSTextField | None = None
        self._summary_text = ""
        self._summary_gen = 0
        self._highlight_layer: CAShapeLayer | None = None
        self._highlight_gen = 0
        self._pointer_visible = False

        # Strong references to ObjC delegates / targets / status item
        self._targets: list[NSObject] = []
        self._wave_timer_target: _CallbackTarget | None = None
        self._status_item = None
        self._status_menu = None
        self._menu_status_item = None
        self._menu_voice_item = None

    def _default_quit(self) -> None:
        try:
            self._invoke_stop()
        finally:
            AppHelper.stopEventLoop()
            os._exit(0)

    def _invoke_stop(self) -> None:
        if self.on_stop is not None:
            self.on_stop()

    def _invoke_quit(self) -> None:
        if self.on_quit is not None:
            self.on_quit()
        else:
            self._default_quit()

    def _invoke_toggle_mic(self) -> None:
        if self.on_toggle_mic is not None:
            self.on_toggle_mic()
        else:
            self._apply_voice_enabled_on_main(not self._voice_enabled)
            self._set_active_on_main(self._voice_enabled)

    def _retain_target(self, cb: Callable[[], None]) -> _CallbackTarget:
        t = _CallbackTarget.alloc().initWithCallback_(cb)
        self._targets.append(t)
        return t

    # ------------------------------------------------------------------ lifecycle (main thread)

    def build(self) -> None:
        app = NSApplication.sharedApplication()
        app.setActivationPolicy_(NSApplicationActivationPolicyAccessory)

        x, y, w, h = self._display

        # 1. Full-display click-through annotation canvas
        self.canvas = _panel(_cocoa_rect(x, y, w, h), mouse=False, shadow=False)
        root = _FlippedView.alloc().initWithFrame_(NSMakeRect(0.0, 0.0, w, h))
        root.setWantsLayer_(True)
        self.canvas.setContentView_(root)
        self.root = root

        # Crisp vector agent pointer arrow (tip at local origin)
        ptr = CAShapeLayer.layer()
        ptr.setPath_(_build_pointer_path())
        ptr.setFillColor_(NSColor.colorWithRed_green_blue_alpha_(0.07, 0.08, 0.10, 0.96).CGColor())
        ptr.setStrokeColor_(NSColor.colorWithWhite_alpha_(1.0, 0.96).CGColor())
        ptr.setLineWidth_(1.35)
        ptr.setLineJoin_("round")
        ptr.setShadowColor_(NSColor.blackColor().CGColor())
        ptr.setShadowOpacity_(0.36)
        ptr.setShadowRadius_(4.0)
        ptr.setShadowOffset_(CGSizeMake(0.0, 2.0))
        ptr.setZPosition_(50.0)
        ptr.setHidden_(True)
        root.layer().addSublayer_(ptr)
        self._pointer_layer = ptr
        self.halo = ptr  # backward-compatible attribute alias
        self.canvas.orderFrontRegardless()

        # 2. Top-center floating frosted-glass pill composer
        self.hud = _panel(
            NSMakeRect(0.0, 0.0, PILL_MIN_W, PILL_H),
            mouse=True,
            shadow=True,
            interactive=True,
        )
        self.hud._overlay = self
        fx = NSVisualEffectView.alloc().initWithFrame_(NSMakeRect(0.0, 0.0, PILL_MIN_W, PILL_H))
        fx.setMaterial_(NSVisualEffectMaterialPopover)
        fx.setAppearance_(NSAppearance.appearanceNamed_(NSAppearanceNameVibrantLight))
        fx.setBlendingMode_(NSVisualEffectBlendingModeBehindWindow)
        fx.setState_(NSVisualEffectStateActive)
        fx.setWantsLayer_(True)
        fx.layer().setCornerRadius_(PILL_RADIUS)
        fx.layer().setMasksToBounds_(True)
        self.hud.setContentView_(fx)
        self.fx = fx

        self._pill_surface = _GlassCapsuleView.alloc().initWithFrame_radius_tintAlpha_borderAlpha_(
            NSMakeRect(0.0, 0.0, PILL_MIN_W, PILL_H), PILL_RADIUS, 0.78, 0.11
        )
        fx.addSubview_(self._pill_surface)

        # Borderless editable text field inside pill
        self._text_delegate = _ComposerTextDelegate.alloc().initWithOverlay_(self)
        tf = _ComposerTextField.alloc().initWithFrame_overlay_(
            NSMakeRect(16.0, 8.0, 200.0, 22.0), self
        )
        tf.setBordered_(False)
        tf.setBezeled_(False)
        tf.setDrawsBackground_(False)
        tf.setFocusRingType_(NSFocusRingTypeNone)
        tf.setFont_(NSFont.systemFontOfSize_weight_(14.0, NSFontWeightRegular))
        tf.setTextColor_(
            NSColor.colorWithRed_green_blue_alpha_(29.0 / 255.0, 29.0 / 255.0, 31.0 / 255.0, 1.0)
        )
        tf.setDelegate_(self._text_delegate)
        cell = tf.cell()
        if cell is not None:
            cell.setUsesSingleLineMode_(True)
            cell.setScrollable_(True)
            cell.setWraps_(False)
        self.input_field = tf
        fx.addSubview_(tf)

        # Idle state right control: monochrome vector Microphone button (with muted slash state)
        self._mic_btn = _MicButtonView.alloc().initWithFrame_callback_(
            NSMakeRect(0.0, 0.0, 26.0, 26.0), self._invoke_toggle_mic
        )
        self._mic_btn.setMuted_(not self._voice_enabled)
        fx.addSubview_(self._mic_btn)

        # Active state right controls: clickable 4-dot animated equalizer + solid dark Stop button
        self._wave_view = _WaveformView.alloc().initWithFrame_callback_(
            NSMakeRect(0.0, 0.0, 28.0, 26.0), self._invoke_toggle_mic
        )
        self._wave_view.setVoiceEnabled_(self._voice_enabled)
        self._wave_view.setHidden_(True)
        fx.addSubview_(self._wave_view)

        self._stop_btn = _StopButtonView.alloc().initWithFrame_callback_(
            NSMakeRect(0.0, 0.0, 26.0, 26.0), self._invoke_stop
        )
        self._stop_btn.setToolTip_("停止当前操作 / 关闭语音")
        self._stop_btn.setHidden_(True)
        fx.addSubview_(self._stop_btn)

        # 3. Stacked floating micro-chips directly below the pill
        self._chip_user = _ChipSlot(has_dot=False)
        self._chip_status = _ChipSlot(has_dot=True)

        # 4. Native macOS Menu Bar status item
        self._build_status_item()

        self._built = True
        self._mic_btn.setHidden_(self._active)
        self._wave_view.setHidden_(not self._active)
        self._stop_btn.setHidden_(not self._active)
        self._sync_voice_menu_item()
        self._update_placeholder()
        self._update_focus_ring()
        if self._active:
            self._start_wave_timer()
        self._layout_composer()
        self.hud.orderFrontRegardless()
        self.ready.set()

    def _build_status_item(self) -> None:
        bar = NSStatusBar.systemStatusBar()
        item = bar.statusItemWithLength_(NSVariableStatusItemLength)
        btn = item.button()
        if btn is not None:
            btn.setImage_(_build_menubar_icon())
            btn.setToolTip_("Copilot Skydive")

        menu = NSMenu.alloc().initWithTitle_("Copilot Skydive")
        menu.setAutoenablesItems_(False)

        header = NSMenuItem.alloc().initWithTitle_action_keyEquivalent_(
            self._status_info.menu_label, None, ""
        )
        header.setEnabled_(False)
        menu.addItem_(header)
        menu.addItem_(NSMenuItem.separatorItem())

        t_toggle = self._retain_target(self._toggle_composer_visible)
        mi_toggle = NSMenuItem.alloc().initWithTitle_action_keyEquivalent_(
            "显示 / 隐藏悬浮条", "fire:", ""
        )
        mi_toggle.setTarget_(t_toggle)
        mi_toggle.setEnabled_(True)
        menu.addItem_(mi_toggle)

        t_voice = self._retain_target(self._invoke_toggle_mic)
        mi_voice = NSMenuItem.alloc().initWithTitle_action_keyEquivalent_(
            "语音监听（麦克风已开）", "fire:", ""
        )
        mi_voice.setTarget_(t_voice)
        mi_voice.setEnabled_(True)
        menu.addItem_(mi_voice)

        t_stop = self._retain_target(self._invoke_stop)
        mi_stop = NSMenuItem.alloc().initWithTitle_action_keyEquivalent_(
            "停止当前操作", "fire:", ""
        )
        mi_stop.setTarget_(t_stop)
        mi_stop.setEnabled_(True)
        menu.addItem_(mi_stop)

        menu.addItem_(NSMenuItem.separatorItem())

        t_quit = self._retain_target(self._invoke_quit)
        mi_quit = NSMenuItem.alloc().initWithTitle_action_keyEquivalent_(
            "退出 Copilot Skydive", "fire:", ""
        )
        mi_quit.setTarget_(t_quit)
        mi_quit.setEnabled_(True)
        menu.addItem_(mi_quit)

        item.setMenu_(menu)
        self._status_item = item
        self._status_menu = menu
        self._menu_status_item = header
        self._menu_voice_item = mi_voice
        self._sync_voice_menu_item()

    # ------------------------------------------------------------------ composer state & layout (main thread)

    def _sync_voice_menu_item(self) -> None:
        item = self._menu_voice_item
        if item is None:
            return
        if self._voice_enabled:
            item.setState_(NSControlStateValueOn)
            item.setTitle_("语音监听（麦克风已开）")
        else:
            item.setState_(NSControlStateValueOff)
            item.setTitle_("语音监听（已关闭 · 纯文字模式）")

    def _apply_voice_enabled_on_main(self, enabled: bool) -> None:
        flag = bool(enabled)
        self._voice_enabled = flag
        if self._built:
            self._mic_btn.setMuted_(not flag)
            self._wave_view.setVoiceEnabled_(flag)
        self._sync_voice_menu_item()
        self._update_placeholder()
        if not flag and self._status_info.mode == "listening":
            self._status_info = classify_status("⌨ 纯文字模式（语音已关）")
            if self._menu_status_item is not None:
                self._menu_status_item.setTitle_(self._status_info.menu_label)
            self._set_active_on_main(False)
            self._layout_chips()

    def _placeholder_text(self) -> str:
        if not self._voice_enabled and not self._active:
            return "纯文字模式：输入指令按回车…"
        if not self._voice_enabled and self._active:
            return "输入新指令按回车…"
        if self._active:
            return "说话或输入指令…"
        return "点击麦克风或输入指令…"

    def _update_placeholder(self) -> None:
        if not self._built:
            return
        text = self._placeholder_text()
        attrs = {
            NSFontAttributeName: NSFont.systemFontOfSize_weight_(14.0, NSFontWeightRegular),
            NSForegroundColorAttributeName: NSColor.colorWithRed_green_blue_alpha_(
                122.0 / 255.0, 122.0 / 255.0, 128.0 / 255.0, 1.0
            ),
        }
        self.input_field.setPlaceholderAttributedString_(
            NSAttributedString.alloc().initWithString_attributes_(text, attrs)
        )

    def _begin_text_activation(self) -> None:
        front = NSWorkspace.sharedWorkspace().frontmostApplication()
        if front is not None and int(front.processIdentifier()) != os.getpid():
            self._prev_app = front
        NSApplication.sharedApplication().activateIgnoringOtherApps_(True)
        if self._built:
            self.hud.makeKeyAndOrderFront_(None)

    def _focus_input_field(self) -> None:
        self._begin_text_activation()
        if self._built:
            self.hud.makeFirstResponder_(self.input_field)

    def _restore_prev_app(self) -> None:
        prev = self._prev_app
        self._prev_app = None
        if prev is not None:
            try:
                if not prev.isTerminated():
                    prev.activateWithOptions_(0)
            except Exception:  # noqa: BLE001 - best-effort focus restore
                pass

    def _update_focus_ring(self) -> None:
        if not self._built:
            return
        voice_active = self._active and (
            self._status_info.mode == "listening" and self._smoothed_level > 0.08
        )
        self._pill_surface.setFocused_(self._text_focused or voice_active)

    def _on_text_focus_change(self, focused: bool) -> None:
        self._text_focused = focused
        self._update_focus_ring()

    def _handle_text_submit(self) -> None:
        if not self._built:
            return
        text = str(self.input_field.stringValue() or "").strip()
        self.input_field.setStringValue_("")
        self.hud.makeFirstResponder_(None)
        self._text_focused = False
        self._update_focus_ring()
        self._layout_composer()
        self._restore_prev_app()
        if text and self.on_text_submit is not None:
            self.on_text_submit(text)

    def _handle_escape(self) -> None:
        if not self._built:
            return
        self.hud.makeFirstResponder_(None)
        self._text_focused = False
        self._update_focus_ring()
        self._restore_prev_app()
        self._invoke_stop()

    def _toggle_composer_visible(self) -> None:
        self._composer_visible = not self._composer_visible
        if not self._built:
            return
        if self._composer_visible:
            self.hud.orderFrontRegardless()
            self._layout_chips()
        else:
            self.hud.orderOut_(None)
            self._chip_user.hide()
            self._chip_status.hide()

    def _start_wave_timer(self) -> None:
        if self._wave_timer is not None:
            return
        if self._wave_timer_target is None:
            self._wave_timer_target = self._retain_target(self._tick_wave)
        timer = NSTimer.timerWithTimeInterval_target_selector_userInfo_repeats_(
            1.0 / WAVE_FPS, self._wave_timer_target, "fire:", None, True
        )
        NSRunLoop.mainRunLoop().addTimer_forMode_(timer, NSRunLoopCommonModes)
        self._wave_timer = timer

    def _stop_wave_timer(self) -> None:
        if self._wave_timer is not None:
            self._wave_timer.invalidate()
            self._wave_timer = None
        if self._built:
            self._wave_view.setHeights_([WAVE_MIN_H] * WAVE_NUM_DOTS)

    def _tick_wave(self) -> None:
        if not self._active or not self._built:
            self._stop_wave_timer()
            return
        # Smoothly track incoming audio RMS level (fast attack, smooth decay)
        if self._audio_level > self._smoothed_level:
            self._smoothed_level = 0.55 * self._audio_level + 0.45 * self._smoothed_level
        else:
            self._smoothed_level = 0.22 * self._audio_level + 0.78 * self._smoothed_level
        self._wave_phase += 0.22
        wave_mode = self._status_info.mode if self._status_info.is_active else "listening"
        heights = compute_wave_heights(self._smoothed_level, self._wave_phase, mode=wave_mode)
        self._wave_view.setHeights_(heights)
        self._update_focus_ring()

    def _set_active_on_main(self, active: bool) -> None:
        flag = bool(active)
        if self._active == flag:
            if flag and self._wave_timer is None and self._built:
                self._start_wave_timer()
            return
        self._active = flag
        if not self._built:
            return
        self._mic_btn.setHidden_(flag)
        self._wave_view.setHidden_(not flag)
        self._stop_btn.setHidden_(not flag)
        self._update_placeholder()
        if flag:
            self._start_wave_timer()
        else:
            self._audio_level = 0.0
            self._smoothed_level = 0.0
            self._stop_wave_timer()
        self._update_focus_ring()
        self._layout_composer()

    def _measure_input_text_width(self) -> float:
        text = str(self.input_field.stringValue() or "")
        if not text:
            return 0.0
        font = NSFont.systemFontOfSize_weight_(14.0, NSFontWeightRegular)
        astr = NSAttributedString.alloc().initWithString_attributes_(
            text, {NSFontAttributeName: font}
        )
        return float(astr.size().width)

    def _layout_composer(self) -> None:
        if not self._built:
            return
        top_inset = _find_screen_top_inset(self._display)
        text_w = self._measure_input_text_width()
        frame = compute_pill_frame(
            self._display,
            text_width=text_w,
            top_inset=top_inset,
            active=self._active,
        )
        self._pill_frame = frame
        px, py, pw, ph = frame

        self.hud.setFrame_display_(_cocoa_rect(px, py, pw, ph), True)
        self.fx.setFrame_(NSMakeRect(0.0, 0.0, pw, ph))
        self._pill_surface.setFrame_(NSMakeRect(0.0, 0.0, pw, ph))

        key = (int(round(pw)), int(round(ph)))
        if key != self._pill_mask_key:
            self.fx.setMaskImage_(_capsule_mask_image(pw, ph, PILL_RADIUS))
            self._pill_mask_key = key

        # Position controls inside non-flipped fx view (y=0 at bottom)
        btn_y = (ph - 26.0) * 0.5
        right_edge = pw - 7.0
        if self._active:
            stop_x = right_edge - 26.0
            wave_x = stop_x - 8.0 - 28.0
            self._stop_btn.setFrame_(NSMakeRect(stop_x, btn_y, 26.0, 26.0))
            self._wave_view.setFrame_(NSMakeRect(wave_x, btn_y, 28.0, 26.0))
            field_w = max(80.0, wave_x - 16.0 - 8.0)
        else:
            mic_x = right_edge - 26.0
            self._mic_btn.setFrame_(NSMakeRect(mic_x, btn_y, 26.0, 26.0))
            field_w = max(80.0, mic_x - 16.0 - 8.0)

        tf_h = 20.0
        self.input_field.setFrame_(NSMakeRect(16.0, (ph - tf_h) * 0.5 - 0.5, field_w, tf_h))
        self.hud.invalidateShadow()
        self._layout_chips()

    def _layout_chips(self) -> None:
        if not self._built:
            return
        if not self._composer_visible:
            self._chip_user.hide()
            self._chip_status.hide()
            self._chips_bottom_y = self._pill_frame[1] + self._pill_frame[3]
            return

        active_chips: list[tuple[_ChipSlot, str, str, float]] = []
        if self._user_text:
            w = self._chip_user.measure_content_width(self._user_text)
            active_chips.append((self._chip_user, self._user_text, "neutral", w))
        if self._status_info.show_chip and self._status_info.chip_text:
            w = self._chip_status.measure_content_width(self._status_info.chip_text)
            active_chips.append(
                (self._chip_status, self._status_info.chip_text, self._status_info.tone, w)
            )

        frames = compute_chip_frames(
            self._pill_frame,
            self._display,
            [item[3] for item in active_chips],
        )

        shown_slots: set[_ChipSlot] = set()
        bottom_y = self._pill_frame[1] + self._pill_frame[3]
        for (slot, text, tone, _w), rect in zip(active_chips, frames):
            slot.show_at(rect, text, tone=tone)
            shown_slots.add(slot)
            bottom_y = max(bottom_y, rect[1] + rect[3])

        for slot in (self._chip_user, self._chip_status):
            if slot not in shown_slots:
                slot.hide()

        self._chips_bottom_y = bottom_y

    # ------------------------------------------------------------------ thread-safe public API

    def _ui(self, fn, *args) -> None:
        AppHelper.callAfter(fn, *args)

    def set_display(self, x: float, y: float, w: float, h: float) -> None:
        def go():
            new_disp = (float(x), float(y), float(w), float(h))
            if self._display == new_disp:
                return
            self._display = new_disp
            if not self._built:
                return
            self.canvas.setFrame_display_(_cocoa_rect(*new_disp), True)
            self.root.setFrame_(NSMakeRect(0.0, 0.0, new_disp[2], new_disp[3]))
            self._layout_composer()

        self._ui(go)

    def status(self, text: str) -> None:
        def go():
            info = classify_status(text)
            self._status_info = info
            if info.mode in ("idle", "stopped") and self._user_text == "…":
                self._user_text = ""
            if self._menu_status_item is not None:
                self._menu_status_item.setTitle_(info.menu_label)
            self._set_active_on_main(info.is_active)
            self._layout_chips()

        self._ui(go)

    def user(self, text: str) -> None:
        def go():
            self._user_text = (text or "").strip()
            self._layout_chips()

        self._ui(go)

    def say(self, text: str, append: bool = False) -> None:
        def go():
            self._assistant = (self._assistant + text) if append else text

        self._ui(go)

    def set_audio_level(self, level: float) -> None:
        clamped = max(0.0, min(1.0, float(level)))

        def go():
            self._audio_level = clamped

        self._ui(go)

    def set_voice_enabled(self, enabled: bool) -> None:
        flag = bool(enabled)

        def go():
            self._apply_voice_enabled_on_main(flag)

        self._ui(go)

    def set_listening(self, active: bool) -> None:
        def go():
            flag = bool(active)
            if flag:
                if not self._status_info.is_active:
                    self._status_info = classify_status("● 正在聆听…")
            else:
                if self._status_info.is_active:
                    self._status_info = classify_status(
                        "⌨ 纯文字模式（语音已关）" if not self._voice_enabled else ""
                    )
            if self._menu_status_item is not None:
                self._menu_status_item.setTitle_(self._status_info.menu_label)
            self._set_active_on_main(flag)
            self._layout_chips()

        self._ui(go)

    def pointer(self, gx: float, gy: float, click: bool = False) -> None:
        """Glide the vector pointer arrow to global point `(gx, gy)`; `click=True` adds a double ink-ring ripple."""

        def go():
            if not self._built:
                return
            dx, dy, _, _ = self._display
            lx, ly = float(gx) - dx, float(gy) - dy

            if not self._pointer_visible:
                # Reveal immediately at target without flying across the display from (0, 0)
                CATransaction.begin()
                CATransaction.setDisableActions_(True)
                self._pointer_layer.setPosition_((lx, ly))
                self._pointer_layer.setHidden_(False)
                CATransaction.commit()
                self._pointer_visible = True
            else:
                CATransaction.begin()
                CATransaction.setAnimationDuration_(0.16)
                CATransaction.setAnimationTimingFunction_(
                    CAMediaTimingFunction.functionWithName_(kCAMediaTimingFunctionEaseOut)
                )
                self._pointer_layer.setPosition_((lx, ly))
                CATransaction.commit()

            if click:
                timing = CAMediaTimingFunction.functionWithName_(kCAMediaTimingFunctionEaseOut)

                # Outer deep-ink ring
                outer = CAShapeLayer.layer()
                outer.setPath_(CGPathCreateWithEllipseInRect(((-18.0, -18.0), (36.0, 36.0)), None))
                outer.setFillColor_(NSColor.clearColor().CGColor())
                outer.setStrokeColor_(
                    NSColor.colorWithRed_green_blue_alpha_(
                        20.0 / 255.0, 24.0 / 255.0, 34.0 / 255.0, 0.85
                    ).CGColor()
                )
                outer.setLineWidth_(2.2)
                outer.setPosition_((lx, ly))
                outer.setOpacity_(0.0)
                outer.setZPosition_(45.0)
                self.root.layer().addSublayer_(outer)

                o_grow = CABasicAnimation.animationWithKeyPath_("transform.scale")
                o_grow.setFromValue_(0.35)
                o_grow.setToValue_(1.85)
                o_grow.setDuration_(0.55)
                o_grow.setTimingFunction_(timing)
                o_fade = CABasicAnimation.animationWithKeyPath_("opacity")
                o_fade.setFromValue_(0.95)
                o_fade.setToValue_(0.0)
                o_fade.setDuration_(0.55)
                o_fade.setTimingFunction_(timing)
                outer.addAnimation_forKey_(o_grow, "g")
                outer.addAnimation_forKey_(o_fade, "f")

                # Inner sky-blue pulse ring
                inner = CAShapeLayer.layer()
                inner.setPath_(CGPathCreateWithEllipseInRect(((-13.0, -13.0), (26.0, 26.0)), None))
                inner.setFillColor_(
                    NSColor.colorWithRed_green_blue_alpha_(
                        59.0 / 255.0, 130.0 / 255.0, 246.0 / 255.0, 0.14
                    ).CGColor()
                )
                inner.setStrokeColor_(
                    NSColor.colorWithRed_green_blue_alpha_(
                        59.0 / 255.0, 130.0 / 255.0, 246.0 / 255.0, 0.90
                    ).CGColor()
                )
                inner.setLineWidth_(1.8)
                inner.setPosition_((lx, ly))
                inner.setOpacity_(0.0)
                inner.setZPosition_(44.0)
                self.root.layer().addSublayer_(inner)

                i_grow = CABasicAnimation.animationWithKeyPath_("transform.scale")
                i_grow.setFromValue_(0.25)
                i_grow.setToValue_(1.40)
                i_grow.setDuration_(0.48)
                i_grow.setTimingFunction_(timing)
                i_fade = CABasicAnimation.animationWithKeyPath_("opacity")
                i_fade.setFromValue_(0.88)
                i_fade.setToValue_(0.0)
                i_fade.setDuration_(0.48)
                i_fade.setTimingFunction_(timing)
                inner.addAnimation_forKey_(i_grow, "g")
                inner.addAnimation_forKey_(i_fade, "f")

                AppHelper.callLater(0.62, outer.removeFromSuperlayer)
                AppHelper.callLater(0.62, inner.removeFromSuperlayer)

        self._ui(go)

    def hide_pointer(self) -> None:
        def go():
            self._pointer_visible = False
            if self._built:
                self._pointer_layer.setHidden_(True)

        self._ui(go)

    def highlight_rect(
        self, gx: float, gy: float, gw: float, gh: float, duration_s: float = 1.8
    ) -> None:
        """Draw a crisp rounded target focus outline around `(gx, gy, gw, gh)` and fade out cleanly."""

        def go():
            if not self._built or gw <= 0.0 or gh <= 0.0:
                return
            self._highlight_gen += 1
            gen = self._highlight_gen

            if self._highlight_layer is not None:
                self._highlight_layer.removeFromSuperlayer()
                self._highlight_layer = None

            dx, dy, dw, dh = self._display
            lx = max(2.0, min(dw - 4.0, float(gx) - dx))
            ly = max(2.0, min(dh - 4.0, float(gy) - dy))
            lw = max(4.0, min(dw - lx - 2.0, float(gw)))
            lh = max(4.0, min(dh - ly - 2.0, float(gh)))
            cr = min(8.0, lw * 0.5, lh * 0.5)

            layer = CAShapeLayer.layer()
            layer.setFrame_(CGRectMake(lx, ly, lw, lh))
            layer.setPath_(CGPathCreateWithRoundedRect(CGRectMake(0.0, 0.0, lw, lh), cr, cr, None))
            layer.setStrokeColor_(
                NSColor.colorWithRed_green_blue_alpha_(
                    28.0 / 255.0, 31.0 / 255.0, 38.0 / 255.0, 0.90
                ).CGColor()
            )
            layer.setFillColor_(
                NSColor.colorWithRed_green_blue_alpha_(
                    59.0 / 255.0, 130.0 / 255.0, 246.0 / 255.0, 0.06
                ).CGColor()
            )
            layer.setLineWidth_(1.8)
            layer.setZPosition_(35.0)
            layer.setOpacity_(1.0)
            self.root.layer().addSublayer_(layer)
            self._highlight_layer = layer

            fade_in = CABasicAnimation.animationWithKeyPath_("opacity")
            fade_in.setFromValue_(0.0)
            fade_in.setToValue_(1.0)
            fade_in.setDuration_(0.12)
            layer.addAnimation_forKey_(fade_in, "in")

            def _fade_out():
                if self._highlight_gen != gen or self._highlight_layer is not layer:
                    return
                CATransaction.begin()
                CATransaction.setAnimationDuration_(0.28)
                layer.setOpacity_(0.0)
                CATransaction.commit()

                def _remove():
                    if self._highlight_layer is layer:
                        layer.removeFromSuperlayer()
                        self._highlight_layer = None

                AppHelper.callLater(0.32, _remove)

            AppHelper.callLater(max(0.1, float(duration_s)), _fade_out)

        self._ui(go)

    def card(self, text: str, gx: float, gy: float, title: str = "") -> None:
        """Pin a frosted light Liquid Glass callout card with its top-left at `(gx, gy)`."""

        def go():
            if not self._built:
                return
            dx, dy, dw, dh = self._display
            cw = min(300.0, max(200.0, dw - 32.0))
            pad_x, pad_y = 14.0, 12.0
            lbl = _wrapping_label(cw - pad_x * 2.0)
            lbl.setAttributedStringValue_(
                _attributed_body(
                    text,
                    size=13.5,
                    color=NSColor.colorWithRed_green_blue_alpha_(
                        29.0 / 255.0, 29.0 / 255.0, 31.0 / 255.0, 1.0
                    ),
                    line_spacing=3.5,
                    title=title,
                )
            )
            sz = lbl.sizeThatFits_((cw - pad_x * 2.0, 10_000.0))
            ch = min(dh - 32.0, float(sz.height) + pad_y * 2.0)
            lx = min(max(float(gx) - dx, 12.0), dw - cw - 12.0)
            ly = min(max(float(gy) - dy, 12.0), dh - ch - 12.0)

            box = _FlippedView.alloc().initWithFrame_(NSMakeRect(lx, ly, cw, ch))
            box.setWantsLayer_(True)
            layer = box.layer()
            layer.setBackgroundColor_(NSColor.colorWithWhite_alpha_(1.0, 0.93).CGColor())
            layer.setBorderColor_(NSColor.colorWithWhite_alpha_(0.0, 0.09).CGColor())
            layer.setBorderWidth_(1.0)
            layer.setCornerRadius_(14.0)
            layer.setShadowColor_(NSColor.blackColor().CGColor())
            layer.setShadowOpacity_(0.22)
            layer.setShadowRadius_(14.0)
            layer.setShadowOffset_(CGSizeMake(0.0, 4.0))
            lbl.setFrame_(NSMakeRect(pad_x, pad_y, cw - pad_x * 2.0, ch - pad_y * 2.0))
            box.addSubview_(lbl)
            self.root.addSubview_(box)
            self._cards.append(box)

        self._ui(go)

    def clear_cards(self) -> None:
        def go():
            for c in self._cards:
                c.removeFromSuperview()
            self._cards.clear()

        self._ui(go)

    def summary_card(
        self,
        text: str,
        append: bool = False,
        done: bool = False,
        gx: float | None = None,
        gy: float | None = None,
        auto_hide_s: float = 10.0,
    ) -> None:
        """Dark obsidian floating answer card with streaming typing dot and smooth alpha fade."""

        def go():
            if not self._built:
                return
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
            dx, dy, dw, _dh = self._display
            pad_x, pad_y = 18.0, 16.0
            max_inner_w = min(520.0, max(300.0, dw * 0.34)) - pad_x * 2.0

            if self._summary_box is None or self._summary_lbl is None:
                box = _FlippedView.alloc().initWithFrame_(NSMakeRect(0.0, 0.0, 320.0, 64.0))
                box.setWantsLayer_(True)
                layer = box.layer()
                layer.setBackgroundColor_(
                    NSColor.colorWithRed_green_blue_alpha_(
                        22.0 / 255.0, 24.0 / 255.0, 30.0 / 255.0, 0.94
                    ).CGColor()
                )
                layer.setBorderColor_(NSColor.colorWithWhite_alpha_(1.0, 0.10).CGColor())
                layer.setBorderWidth_(1.0)
                layer.setCornerRadius_(14.0)
                layer.setShadowColor_(NSColor.blackColor().CGColor())
                layer.setShadowOpacity_(0.38)
                layer.setShadowRadius_(22.0)
                layer.setShadowOffset_(CGSizeMake(0.0, 6.0))
                lbl = _wrapping_label(max_inner_w)
                box.addSubview_(lbl)
                self.root.addSubview_(box)
                self._summary_box = box
                self._summary_lbl = lbl

            self._summary_lbl.setPreferredMaxLayoutWidth_(max_inner_w)
            self._summary_lbl.setAttributedStringValue_(
                _attributed_body(
                    shown,
                    size=15.0,
                    color=NSColor.colorWithWhite_alpha_(0.98, 1.0),
                    line_spacing=4.5,
                )
            )
            sz = self._summary_lbl.sizeThatFits_((max_inner_w, 10_000.0))
            card_x, card_y, cw, ch = compute_summary_frame(
                self._display,
                (float(sz.width), float(sz.height)),
                gx=gx,
                gy=gy,
                pill_bottom_y=self._chips_bottom_y,
            )
            lx = card_x - dx
            ly = card_y - dy

            self._summary_box.setAlphaValue_(1.0)
            self._summary_box.setFrame_(NSMakeRect(lx, ly, cw, ch))
            self._summary_lbl.setFrame_(
                NSMakeRect(pad_x, pad_y, cw - pad_x * 2.0, ch - pad_y * 2.0)
            )

            if done and auto_hide_s > 0.0:
                def _begin_fade():
                    if self._summary_gen != gen or self._summary_box is None:
                        return
                    box_ref = self._summary_box
                    NSAnimationContext.beginGrouping()
                    NSAnimationContext.currentContext().setDuration_(0.35)
                    box_ref.animator().setAlphaValue_(0.0)
                    NSAnimationContext.endGrouping()

                    def _finish_remove():
                        if self._summary_gen != gen or self._summary_box is not box_ref:
                            return
                        box_ref.removeFromSuperview()
                        self._summary_box = None
                        self._summary_lbl = None
                        self._summary_text = ""

                    AppHelper.callLater(0.38, _finish_remove)

                AppHelper.callLater(float(auto_hide_s), _begin_fade)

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

