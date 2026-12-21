"""macOS desktop capture and input injection (the `DesktopCapture` + `DesktopControl` layer).

Coordinate model (same idea as Skydive's "picture coordinates"): the model only ever sees
a downscaled screenshot of the *main display*; every coordinate it sends back is a pixel
in that picture. `Geometry` converts picture pixels <-> screen points.
"""

from __future__ import annotations

import ctypes
import io
import math
import os
import re
import subprocess
import tempfile
import time
from dataclasses import dataclass
from typing import Any

import Quartz
from AppKit import (
    NSApplicationActivateAllWindows,
    NSApplicationActivateIgnoringOtherApps,
    NSPasteboard,
    NSPasteboardItem,
    NSPasteboardTypeString,
    NSRunningApplication,
    NSWorkspace,
)
from Foundation import NSData
from PIL import Image

from . import safety

MAX_WIDTH = int(os.environ.get("SKYDIVE_MAX_WIDTH", "960"))
JPEG_QUALITY = int(os.environ.get("SKYDIVE_JPEG_QUALITY", "64"))
_PASTE_LENGTH_THRESHOLD = 20
_PASTE_SETTLE_S = 0.08

_AS = ctypes.cdll.LoadLibrary(
    "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices"
)
_AS.AXIsProcessTrusted.restype = ctypes.c_bool
_CG = ctypes.cdll.LoadLibrary("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
_CG.CGPreflightScreenCaptureAccess.restype = ctypes.c_bool
_CG.CGRequestScreenCaptureAccess.restype = ctypes.c_bool
_CARBON = ctypes.cdll.LoadLibrary("/System/Library/Frameworks/Carbon.framework/Carbon")
_CARBON.IsSecureEventInputEnabled.restype = ctypes.c_bool


# --------------------------------------------------------------------------- geometry


@dataclass(frozen=True)
class Geometry:
    screen_w: float  # target display, points
    screen_h: float
    img_w: int  # picture sent to the model, pixels
    img_h: int
    ox: float = 0.0  # display origin in global points (multi-monitor)
    oy: float = 0.0

    @property
    def scale(self) -> float:
        return self.screen_w / self.img_w

    def to_screen(self, x: float, y: float) -> tuple[float, float]:
        """Picture pixels -> global screen points (clamped to the target display)."""
        sx = min(max(float(x) * self.scale, 0.0), self.screen_w - 1)
        sy = min(max(float(y) * self.scale, 0.0), self.screen_h - 1)
        return self.ox + sx, self.oy + sy

    def to_image(self, sx: float, sy: float) -> tuple[int, int]:
        """Global screen points -> picture pixels (may fall outside the picture)."""
        return round((sx - self.ox) / self.scale), round((sy - self.oy) / self.scale)


def displays() -> list[tuple[float, float, float, float]]:
    """(x, y, w, h) of active displays in global points; main display first."""
    err, ids, n = Quartz.CGGetActiveDisplayList(16, None, None)
    main = Quartz.CGMainDisplayID()
    ids = sorted(ids[:n], key=lambda d: d != main)
    out = []
    for d in ids:
        b = Quartz.CGDisplayBounds(d)
        out.append((float(b.origin.x), float(b.origin.y), float(b.size.width), float(b.size.height)))
    return out


def _display_at(x: float, y: float):
    for d in displays():
        if d[0] <= x < d[0] + d[2] and d[1] <= y < d[1] + d[3]:
            return d
    return None


def geometry() -> Geometry:
    """Target display: SKYDIVE_DISPLAY = front (default: display holding the frontmost window,
    else the pointer) | cursor | main | <index>."""
    mode = os.environ.get("SKYDIVE_DISPLAY", "front")
    ds = displays()
    d = None
    if mode.isdigit():
        d = ds[int(mode)] if int(mode) < len(ds) else None
    elif mode == "front":
        b = frontmost_app().get("bounds")
        if b:
            d = _display_at(b[0] + b[2] / 2, b[1] + b[3] / 2)
    if d is None and mode in ("front", "cursor"):
        d = _display_at(*cursor())
    if d is None:
        d = ds[0]
    x, y, w, h = d
    img_w = int(min(MAX_WIDTH, w))
    return Geometry(w, h, img_w, round(h * img_w / w), x, y)


# --------------------------------------------------------------------------- permissions / state


def permissions() -> dict:
    return {
        "screen_recording": bool(_CG.CGPreflightScreenCaptureAccess()),
        "accessibility": bool(_AS.AXIsProcessTrusted()),
    }


def prompt_accessibility() -> bool:
    """Trigger the macOS Accessibility prompt if needed and return current trust status."""
    try:
        import ApplicationServices as AS

        return bool(AS.AXIsProcessTrustedWithOptions({AS.kAXTrustedCheckOptionPrompt: True}))
    except Exception:  # noqa: BLE001 - safe fallback if PyObjC ApplicationServices unavailable
        return permissions()["accessibility"]


def prompt_screen_recording() -> bool:
    """Trigger the macOS Screen Recording prompt if needed and return current access status."""
    try:
        return bool(_CG.CGRequestScreenCaptureAccess())
    except Exception:  # noqa: BLE001 - safe fallback if CoreGraphics call fails
        return permissions()["screen_recording"]


def require_accessibility() -> None:
    """Raise safety.Blocked if this process lacks macOS Accessibility permission."""
    if not permissions()["accessibility"]:
        raise safety.Blocked(
            "permission.accessibility",
            "macOS Accessibility permission is not granted for this process. "
            "Enable it in System Settings → Privacy & Security → Accessibility "
            "and restart Copilot Skydive.",
        )


def secure_input_enabled() -> bool:
    """True while a password field (or similar) holds Secure Event Input."""
    return bool(_CARBON.IsSecureEventInputEnabled())


def _display_index_for(x: float, y: float, ds: list[tuple[float, float, float, float]]) -> int:
    for idx, d in enumerate(ds):
        if d[0] <= x < d[0] + d[2] and d[1] <= y < d[1] + d[3]:
            return idx
    return 0


def list_windows() -> list[dict[str, Any]]:
    """List on-screen normal (layer 0) windows with owner, bundle ID, bounds, and display index."""
    opts = Quartz.kCGWindowListOptionOnScreenOnly | Quartz.kCGWindowListExcludeDesktopElements
    raw_windows = Quartz.CGWindowListCopyWindowInfo(opts, Quartz.kCGNullWindowID) or []
    ds = displays()
    bundle_cache: dict[int, str] = {}
    out: list[dict[str, Any]] = []
    for w in raw_windows:
        if w.get("kCGWindowLayer", 1) != 0:
            continue
        name = str(w.get("kCGWindowOwnerName", "") or "")
        if not name.strip():
            continue
        b = w.get("kCGWindowBounds")
        if not b:
            continue
        bx = float(b.get("X", 0.0))
        by = float(b.get("Y", 0.0))
        bw = float(b.get("Width", 0.0))
        bh = float(b.get("Height", 0.0))
        if bw <= 0 or bh <= 0:
            continue
        pid = int(w.get("kCGWindowOwnerPID", 0))
        if pid not in bundle_cache:
            app = NSRunningApplication.runningApplicationWithProcessIdentifier_(pid) if pid else None
            bundle_cache[pid] = (
                str(app.bundleIdentifier()) if app and app.bundleIdentifier() else ""
            )
        cx, cy = bx + bw / 2.0, by + bh / 2.0
        out.append({
            "name": name,
            "bundle_id": bundle_cache[pid],
            "pid": pid,
            "window_title": str(w.get("kCGWindowName", "") or ""),
            "window_id": int(w.get("kCGWindowNumber", 0)),
            "bounds": (bx, by, bw, bh),
            "display_index": _display_index_for(cx, cy, ds),
        })
    return out


def frontmost_app() -> dict:
    """Owner of the top-most normal window. NSWorkspace.frontmostApplication goes stale in
    processes without a run loop (like an MCP stdio server), so ask the window server."""
    opts = Quartz.kCGWindowListOptionOnScreenOnly | Quartz.kCGWindowListExcludeDesktopElements
    for w in Quartz.CGWindowListCopyWindowInfo(opts, Quartz.kCGNullWindowID) or []:
        if w.get("kCGWindowLayer", 1) != 0:
            continue
        pid = int(w.get("kCGWindowOwnerPID", 0))
        app = NSRunningApplication.runningApplicationWithProcessIdentifier_(pid)
        return {
            "name": str(w.get("kCGWindowOwnerName", "")),
            "bundle_id": str(app.bundleIdentifier()) if app and app.bundleIdentifier() else "",
            "pid": pid,
            "window_title": str(w.get("kCGWindowName", "") or ""),
            "bounds": tuple(float(b[k]) for k in ("X", "Y", "Width", "Height"))
            if (b := w.get("kCGWindowBounds")) else None,
        }
    return {"name": "", "bundle_id": "", "pid": 0, "window_title": "", "bounds": None}


def cursor() -> tuple[float, float]:
    p = Quartz.CGEventGetLocation(Quartz.CGEventCreate(None))
    return float(p.x), float(p.y)


# --------------------------------------------------------------------------- capture

last_ocr_image: tuple[Image.Image, Geometry] | None = None  # (screen-point-sized frame, geo)


def capture() -> tuple[bytes, Geometry]:
    """Screenshot of the target display (cursor included), downscaled to picture size, JPEG."""
    jpeg, geo, _ = capture_frame()
    return jpeg, geo


def capture_frame(fresh: bool | None = None) -> tuple[bytes, Geometry, Image.Image]:
    """Like capture() but also returns the decoded picture (used for grounding)."""
    del fresh  # screencapture always grabs a fresh frame
    import time as _t

    from . import telemetry

    t0 = _t.perf_counter()
    geo = geometry()
    t1 = _t.perf_counter()
    fd, path = tempfile.mkstemp(suffix=".png", prefix="skydive-")
    os.close(fd)
    try:
        r = subprocess.run(
            ["screencapture", "-x", "-C", "-t", "png",
             f"-R{geo.ox:.0f},{geo.oy:.0f},{geo.screen_w:.0f},{geo.screen_h:.0f}", path],
            capture_output=True,
            timeout=15,
        )
        t2 = _t.perf_counter()
        if r.returncode != 0 or os.path.getsize(path) == 0:
            raise RuntimeError(
                "screencapture failed. Grant Screen Recording to the app hosting this process "
                "in System Settings → Privacy & Security. " + r.stderr.decode(errors="ignore")
            )
        with Image.open(path) as im:
            global last_ocr_image
            # point-resolution copy: measured best OCR accuracy/latency trade-off (~350 ms)
            last_ocr_image = (im.convert("RGB").resize((int(geo.screen_w), int(geo.screen_h)),
                                                       Image.LANCZOS), geo)
            im = last_ocr_image[0].resize((geo.img_w, geo.img_h), Image.LANCZOS)
            t3 = _t.perf_counter()
            buf = io.BytesIO()
            im.save(buf, "JPEG", quality=JPEG_QUALITY, optimize=True)
        t4 = _t.perf_counter()
        telemetry.event("capture", ms=round((t4 - t0) * 1000, 1), ok=True,
                        geometry_ms=round((t1 - t0) * 1000, 1),
                        screencapture_ms=round((t2 - t1) * 1000, 1),
                        decode_resize_ms=round((t3 - t2) * 1000, 1),
                        jpeg_ms=round((t4 - t3) * 1000, 1),
                        jpeg_bytes=len(buf.getvalue()), img=f"{geo.img_w}x{geo.img_h}",
                        display=f"{geo.ox:.0f},{geo.oy:.0f},{geo.screen_w:.0f}x{geo.screen_h:.0f}")
        return buf.getvalue(), geo, im
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass


# --------------------------------------------------------------------------- mouse


def _post(ev) -> None:
    Quartz.CGEventPost(Quartz.kCGHIDEventTap, ev)


_BUTTONS = {
    "left": (Quartz.kCGEventLeftMouseDown, Quartz.kCGEventLeftMouseUp,
             Quartz.kCGEventLeftMouseDragged, Quartz.kCGMouseButtonLeft),
    "right": (Quartz.kCGEventRightMouseDown, Quartz.kCGEventRightMouseUp,
              Quartz.kCGEventRightMouseDragged, Quartz.kCGMouseButtonRight),
    "middle": (Quartz.kCGEventOtherMouseDown, Quartz.kCGEventOtherMouseUp,
               Quartz.kCGEventOtherMouseDragged, Quartz.kCGMouseButtonCenter),
}


def _glide(x: float, y: float, ev_type=Quartz.kCGEventMouseMoved, button=Quartz.kCGMouseButtonLeft,
           duration: float | None = None) -> None:
    """Fast eased pointer motion (Skydive fast preset: <=80 ms)."""
    x0, y0 = cursor()
    dist = math.hypot(x - x0, y - y0)
    if dist < 4.0 and ev_type == Quartz.kCGEventMouseMoved:
        _post(Quartz.CGEventCreateMouseEvent(None, ev_type, (x, y), button))
        return
    if duration is None:
        duration = min(0.08, 0.015 + 0.015 * math.log1p(dist / 20))
    steps = max(2, int(duration / 0.01))
    for i in range(1, steps + 1):
        t = i / steps
        e = t * t * (3 - 2 * t)  # smoothstep
        ev = Quartz.CGEventCreateMouseEvent(None, ev_type, (x0 + (x - x0) * e, y0 + (y - y0) * e), button)
        _post(ev)
        time.sleep(duration / steps)


def move(x: float, y: float) -> None:
    require_accessibility()
    _glide(x, y)


def restore_cursor(x: float, y: float) -> None:
    """Quickly return the pointer to the user's pre-task position (Skydive-style courtesy)."""
    try:
        cx, cy = cursor()
        if math.hypot(x - cx, y - cy) < 4.0:
            return
        Quartz.CGWarpMouseCursorPosition((float(x), float(y)))
        _post(Quartz.CGEventCreateMouseEvent(None, Quartz.kCGEventMouseMoved, (float(x), float(y)),
                                             Quartz.kCGMouseButtonLeft))
    except Exception:  # noqa: BLE001 - cosmetic courtesy
        pass


def click(x: float, y: float, button: str = "left", count: int = 1, modifiers: list[str] | None = None) -> None:
    require_accessibility()
    down_t, up_t, _, btn = _BUTTONS[button]
    flags = _mod_flags(modifiers or [])
    _glide(x, y)
    time.sleep(0.01)
    n = max(1, count)
    for i in range(1, n + 1):
        for t in (down_t, up_t):
            ev = Quartz.CGEventCreateMouseEvent(None, t, (x, y), btn)
            Quartz.CGEventSetIntegerValueField(ev, Quartz.kCGMouseEventClickState, i)
            if flags:
                Quartz.CGEventSetFlags(ev, flags)
            _post(ev)
            time.sleep(0.01)
        if i < n:
            time.sleep(0.02)


def drag(points: list[tuple[float, float]], button: str = "left") -> None:
    require_accessibility()
    down_t, up_t, drag_t, btn = _BUTTONS[button]
    _glide(*points[0])
    _post(Quartz.CGEventCreateMouseEvent(None, down_t, points[0], btn))
    time.sleep(0.04)
    for p in points[1:]:
        _glide(*p, ev_type=drag_t, button=btn)
    time.sleep(0.03)
    _post(Quartz.CGEventCreateMouseEvent(None, up_t, points[-1], btn))


def scroll(x: float, y: float, dx: int = 0, dy: int = 0) -> None:
    """dy > 0 scrolls DOWN (content moves up), dx > 0 scrolls RIGHT. Units: screen points."""
    require_accessibility()
    cx, cy = cursor()
    if math.hypot(x - cx, y - cy) > 12.0:
        _glide(x, y)
    remaining_y, remaining_x = -int(dy), -int(dx)
    while remaining_y or remaining_x:  # chunk so apps see a natural wheel stream
        sy = max(-180, min(180, remaining_y))
        sx = max(-180, min(180, remaining_x))
        _post(Quartz.CGEventCreateScrollWheelEvent(None, Quartz.kCGScrollEventUnitPixel, 2, sy, sx))
        remaining_y -= sy
        remaining_x -= sx
        if remaining_y or remaining_x:
            time.sleep(0.008)


# --------------------------------------------------------------------------- keyboard

KEYCODES: dict[str, int] = {
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11,
    "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21,
    "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31,
    "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42,
    ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
    "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51,
    "escape": 53, "esc": 53, "forwarddelete": 117, "home": 115, "end": 119, "pageup": 116,
    "pagedown": 121, "left": 123, "right": 124, "down": 125, "up": 126,
    "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
    "f9": 101, "f10": 109, "f11": 103, "f12": 111,
}
_MODS: dict[str, tuple[int, int]] = {  # name -> (flag, keycode)
    "cmd": (Quartz.kCGEventFlagMaskCommand, 55),
    "shift": (Quartz.kCGEventFlagMaskShift, 56),
    "alt": (Quartz.kCGEventFlagMaskAlternate, 58),
    "ctrl": (Quartz.kCGEventFlagMaskControl, 59),
    "fn": (Quartz.kCGEventFlagMaskSecondaryFn, 63),
}
_MOD_ALIASES = {"command": "cmd", "meta": "cmd", "super": "cmd", "option": "alt", "opt": "alt",
                "control": "ctrl"}


def _norm_mod(m: str) -> str:
    m = m.strip().lower()
    return _MOD_ALIASES.get(m, m)


def _mod_flags(mods: list[str]) -> int:
    flags = 0
    for m in mods:
        m = _norm_mod(m)
        if m not in _MODS:
            raise ValueError(f"unknown modifier {m!r}")
        flags |= _MODS[m][0]
    return flags


def press(combo: str) -> None:
    """Key chord like 'cmd+l', 'cmd+shift+4', 'return', 'down'."""
    require_accessibility()
    parts = [p for p in combo.replace(" ", "").lower().split("+") if p]
    if not parts:
        raise ValueError("empty key combo")
    *mods, key = parts
    mods = [_norm_mod(m) for m in mods]
    if key not in KEYCODES:
        raise ValueError(f"unknown key {key!r}; known: {', '.join(sorted(KEYCODES))}")
    flags = _mod_flags(mods)
    for m in mods:  # physical modifier downs: some apps ignore flags alone
        ev = Quartz.CGEventCreateKeyboardEvent(None, _MODS[m][1], True)
        Quartz.CGEventSetFlags(ev, flags)
        _post(ev)
    for down in (True, False):
        ev = Quartz.CGEventCreateKeyboardEvent(None, KEYCODES[key], down)
        Quartz.CGEventSetFlags(ev, flags)
        _post(ev)
        time.sleep(0.01)
    for m in reversed(mods):
        ev = Quartz.CGEventCreateKeyboardEvent(None, _MODS[m][1], False)
        _post(ev)
    time.sleep(0.015)


def _snapshot_pasteboard(pb) -> tuple[list[dict[Any, bytes]], str | None]:
    saved_items: list[dict[Any, bytes]] = []
    items_fn = getattr(pb, "pasteboardItems", None)
    if callable(items_fn):
        for item in items_fn() or []:
            entry: dict[Any, bytes] = {}
            for ptype in item.types() or []:
                data = item.dataForType_(ptype)
                if data is not None:
                    entry[ptype] = bytes(data)
            if entry:
                saved_items.append(entry)
    fallback_str: str | None = pb.stringForType_(NSPasteboardTypeString)
    return saved_items, fallback_str


def _restore_pasteboard(pb, saved_items: list[dict[Any, bytes]], fallback_str: str | None) -> None:
    pb.clearContents()
    if saved_items:
        restored = []
        for entry in saved_items:
            item = NSPasteboardItem.alloc().init()
            for ptype, raw in entry.items():
                item.setData_forType_(NSData.dataWithBytes_length_(raw, len(raw)), ptype)
            restored.append(item)
        ok = pb.writeObjects_(restored)
        if ok is False and fallback_str is not None:
            pb.clearContents()
            pb.setString_forType_(fallback_str, NSPasteboardTypeString)
    elif fallback_str is not None:
        pb.setString_forType_(fallback_str, NSPasteboardTypeString)


def _paste_segment(segment: str) -> None:
    pb = NSPasteboard.generalPasteboard()
    saved_items, fallback_str = _snapshot_pasteboard(pb)
    try:
        pb.clearContents()
        pb.setString_forType_(segment, NSPasteboardTypeString)
        press("cmd+v")
        time.sleep(_PASTE_SETTLE_S)
    finally:
        _restore_pasteboard(pb, saved_items, fallback_str)


def _type_unicode(segment: str) -> None:
    for ch in segment:
        n = len(ch.encode("utf-16-le")) // 2
        for down in (True, False):
            ev = Quartz.CGEventCreateKeyboardEvent(None, 0, down)
            Quartz.CGEventKeyboardSetUnicodeString(ev, n, ch)
            _post(ev)
        time.sleep(0.002)


def type_text(text: str) -> None:
    """Types arbitrary Unicode (CJK, emoji) reliably across native and Electron/WebView apps.

    Uses clipboard paste with backup/restore for non-ASCII or long segments (>20 chars) unless
    SKYDIVE_PASTE_INPUT=0, while preserving '\\n' -> Return and '\\t' -> Tab semantics.
    """
    require_accessibility()
    if not text:
        return
    paste_mode = os.environ.get("SKYDIVE_PASTE_INPUT", "1").strip().lower()
    normalized = text.replace("\r\n", "\n").replace("\r", "\n")
    for part in re.split(r"([\n\t])", normalized):
        if not part:
            continue
        if part == "\n":
            press("return")
            continue
        if part == "\t":
            press("tab")
            continue
        should_paste = paste_mode != "0" and (
            paste_mode == "always"
            or not part.isascii()
            or len(part) > _PASTE_LENGTH_THRESHOLD
        )
        if should_paste:
            _paste_segment(part)
        else:
            _type_unicode(part)


# --------------------------------------------------------------------------- apps


def _find_running_app(app_name: str):
    needle = app_name.strip().lower()
    if not needle:
        return None
    apps = NSWorkspace.sharedWorkspace().runningApplications() or []
    exact: list[tuple[int, int, Any]] = []
    partial: list[tuple[int, Any]] = []
    for app in apps:
        name = str(app.localizedName() or "").lower()
        bid = str(app.bundleIdentifier() or "").lower()
        bundle_name = ""
        bundle_fn = getattr(app, "bundleURL", None)
        url = bundle_fn() if callable(bundle_fn) else None
        if url is not None:
            comp_fn = getattr(url, "lastPathComponent", None)
            if callable(comp_fn):
                bundle_name = str(comp_fn() or "").lower().removesuffix(".app")
        pol_fn = getattr(app, "activationPolicy", None)
        policy = int(pol_fn()) if callable(pol_fn) else 0
        if needle in (name, bid, bundle_name):
            exact.append((policy, len(bid), app))
        elif policy == 0 and (needle in name or needle in bid or needle in bundle_name):
            partial.append((len(name or bundle_name), app))
    if exact:
        exact.sort(key=lambda item: (item[0], item[1]))
        return exact[0][2]
    if partial:
        partial.sort(key=lambda item: item[0])
        return partial[0][1]
    return None


def _raise_ax_window(pid: int, title_contains: str) -> str | None:
    try:
        import ApplicationServices as AS
    except Exception:  # noqa: BLE001
        return None
    needle = title_contains.lower()
    ax_app = AS.AXUIElementCreateApplication(pid)
    try:
        AS.AXUIElementSetMessagingTimeout(ax_app, 1.0)
    except Exception:  # noqa: BLE001
        pass
    err, wins = AS.AXUIElementCopyAttributeValue(ax_app, "AXWindows", None)
    if err != 0 or not wins:
        return None
    for win in wins:
        t_err, title = AS.AXUIElementCopyAttributeValue(win, "AXTitle", None)
        if t_err == 0 and title and needle in str(title).lower():
            try:
                m_err, minimized = AS.AXUIElementCopyAttributeValue(win, "AXMinimized", None)
                if m_err == 0 and minimized:
                    AS.AXUIElementSetAttributeValue(win, "AXMinimized", False)
            except Exception:  # noqa: BLE001
                pass
            AS.AXUIElementPerformAction(win, "AXRaise")
            AS.AXUIElementSetAttributeValue(win, "AXMain", True)
            return str(title)
    return None


def focus_window(app_name: str, title_contains: str | None = None) -> dict[str, Any]:
    """Activate a running app (or launch it) and optionally raise a window matching title_contains."""
    if not app_name or not app_name.strip():
        raise ValueError("app_name must not be empty")
    app = _find_running_app(app_name)
    if app is None:
        open_app(app_name)
        time.sleep(0.15)
        app = _find_running_app(app_name)

    matched_title: str | None = None
    pid = 0
    if app is not None:
        pid = int(app.processIdentifier())
        unhide_fn = getattr(app, "unhide", None)
        hidden_fn = getattr(app, "isHidden", None)
        if callable(hidden_fn) and callable(unhide_fn) and hidden_fn():
            unhide_fn()
        if title_contains and permissions()["accessibility"]:
            matched_title = _raise_ax_window(pid, title_contains)
        opts = (
            NSApplicationActivateIgnoringOtherApps
            if matched_title is not None
            else (NSApplicationActivateIgnoringOtherApps | NSApplicationActivateAllWindows)
        )
        app.activateWithOptions_(opts)
        time.sleep(0.1)

    front = frontmost_app()
    if pid and front.get("pid") == pid:
        if matched_title and not front.get("window_title"):
            front = dict(front, window_title=matched_title)
        return front
    if matched_title is not None and app is not None:
        bounds = None
        for w in list_windows():
            if w["pid"] == pid and title_contains and title_contains.lower() in w["window_title"].lower():
                bounds = w["bounds"]
                break
        return {
            "name": str(app.localizedName() or app_name),
            "bundle_id": str(app.bundleIdentifier() or ""),
            "pid": pid,
            "window_title": matched_title,
            "bounds": bounds,
        }
    if front.get("pid"):
        return front
    if app is not None:
        return {
            "name": str(app.localizedName() or app_name),
            "bundle_id": str(app.bundleIdentifier() or ""),
            "pid": pid,
            "window_title": matched_title or "",
            "bounds": None,
        }
    return front


def open_app(name: str) -> None:
    args = ["open", "-b", name] if name.count(".") >= 2 and " " not in name else ["open", "-a", name]
    r = subprocess.run(args, capture_output=True, timeout=20)
    if r.returncode != 0:
        raise RuntimeError(r.stderr.decode(errors="ignore").strip() or f"cannot open {name}")


def open_url(url: str) -> None:
    if not url.startswith(("http://", "https://")):
        raise ValueError("only http(s) URLs are allowed")
    subprocess.run(["open", url], check=True, timeout=20)


# --------------------------------------------------------------------------- grounding aid


def draw_grid(im: Image.Image, step: int = 100) -> Image.Image:
    """Overlay a labelled coordinate grid (picture pixels). Realtime models estimate raw
    coordinates poorly; reading them off a ruler is far more accurate."""
    from PIL import ImageDraw, ImageFont

    im = im.convert("RGB").copy()
    overlay = Image.new("RGBA", im.size, (0, 0, 0, 0))
    d = ImageDraw.Draw(overlay)
    try:
        font = ImageFont.truetype("/System/Library/Fonts/Menlo.ttc", 12)
    except OSError:
        font = ImageFont.load_default()
    w, h = im.size
    for x in range(step, w, step):
        d.line([(x, 0), (x, h)], fill=(255, 0, 80, 70), width=1)
        for y in (2, h - 16):
            d.rectangle([x + 1, y, x + 30, y + 14], fill=(255, 255, 255, 190))
            d.text((x + 3, y), str(x), fill=(200, 0, 60, 255), font=font)
    for y in range(step, h, step):
        d.line([(0, y), (w, y)], fill=(255, 0, 80, 70), width=1)
        for x in (2, w - 34):
            d.rectangle([x, y + 1, x + 30, y + 15], fill=(255, 255, 255, 190))
            d.text((x + 2, y + 1), str(y), fill=(200, 0, 60, 255), font=font)
    return Image.alpha_composite(im.convert("RGBA"), overlay).convert("RGB")


# Fast path: ScreenCaptureKit stream (~17 ms warm vs ~255 ms for `screencapture`).
# SKYDIVE_CAPTURE=screencapture restores the subprocess path above.
if os.environ.get("SKYDIVE_CAPTURE", "sck") == "sck":
    from .sck_capture import capture_frame  # noqa: E402,F811


def warm_capture() -> None:
    """Start the capture stream early so the first turn doesn't pay the ~150 ms cold start."""
    if os.environ.get("SKYDIVE_CAPTURE", "sck") == "sck":
        from . import sck_capture

        sck_capture.warm()


def capture_pil(fresh: bool = False) -> tuple[Image.Image, Geometry]:
    """Fast point-resolution PIL grab (skips downscale & JPEG encode when SCK is active)."""
    if os.environ.get("SKYDIVE_CAPTURE", "sck") == "sck":
        from . import sck_capture

        return sck_capture.capture_pil(fresh=fresh)
    _, geo, im = capture_frame()
    return (last_ocr_image[0] if last_ocr_image else im), geo


def frame_stamp():
    """Snapshot of the current screen frame (for wait_settled). None when not using SCK."""
    if os.environ.get("SKYDIVE_CAPTURE", "sck") == "sck":
        from . import sck_capture

        return sck_capture.frame_stamp()
    return None


def wait_settled_info(before=None, **kwargs) -> tuple[float, bool]:
    """Wait adaptively for UI animations/repaints to settle after an action (SCK) or sleep 350 ms.
    Returns (elapsed_ms, pixels_changed)."""
    if os.environ.get("SKYDIVE_CAPTURE", "sck") == "sck":
        from . import sck_capture

        return sck_capture.wait_settled_info(before=before, **kwargs)
    time.sleep(0.35)
    return 350.0, True


def wait_settled(before=None, **kwargs) -> float:
    """Wait adaptively for UI animations/repaints to settle after an action (SCK) or sleep 350 ms."""
    return wait_settled_info(before=before, **kwargs)[0]
