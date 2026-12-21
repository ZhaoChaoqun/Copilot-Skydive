"""Extra agent tools for the Skydive demo flows: screenshot a region (-> file + clipboard), record a
short screen video, put a file on the clipboard for cmd+v attaching, and grab a webcam frame.

    TOOLS                      OpenAI Realtime GA function tools ({"type": "function", ...})
    await run(name, args, ctx) -> {"status": "ok"|"error", "code"?, "output"?}

`ctx` carries the latest observation: `geo` (desktop.Geometry), `im` (the picture the model saw),
`pid` (frontmost app) and optionally `cancel` (asyncio.Event; a set event stops a recording early).
Use `Ctx(geo, im, pid, cancel)`, a dict, a (geo, im, pid) tuple or any object with those attributes;
missing pieces are captured on demand. File-producing tools return the absolute path as `output`.

Nothing here posts mouse/keyboard events: the agent pastes with its own `press_keys cmd+v`.
Captures stay local (~/Pictures/Skydive, ~/Movies/Skydive); nothing is uploaded except the webcam
frame the caller chooses to send to the model (see `image_item`).
"""

from __future__ import annotations

import asyncio
import base64
import io
import os
import re
import signal
import threading
import time
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from typing import Any

from PIL import Image

from . import desktop, grounding, safety, telemetry

# ----------------------------------------------------------------------------- schemas

_WHERE = {
    "target": {"type": "string", "description": "Element to capture (optional; omit for full display)."},
    "region": {"type": "array", "items": {"type": "number"}, "minItems": 4, "maxItems": 4},
}

TOOLS: list[dict[str, Any]] = [
    {
        "type": "function",
        "name": "screenshot_region",
        "description": "Screenshot element/region to PNG + clipboard (paste with cmd+v).",
        "parameters": {
            "type": "object",
            "properties": {**_WHERE, "pad": {"type": "integer", "minimum": 0, "maximum": 400}},
        },
    },
    {
        "type": "function",
        "name": "record_screen",
        "description": "Record screen/region for `seconds` to .mov + clipboard (paste with cmd+v).",
        "parameters": {
            "type": "object",
            "properties": {
                "seconds": {"type": "integer", "minimum": 1, "maximum": 15},
                **_WHERE,
                "copy_to_clipboard": {"type": "boolean"},
            },
            "required": ["seconds"],
        },
    },
    {
        "type": "function",
        "name": "copy_file_to_clipboard",
        "description": "Put a user file (Desktop/Documents/Downloads/Pictures/Movies) on clipboard for cmd+v.",
        "parameters": {
            "type": "object",
            "properties": {"path": {"type": "string"}},
            "required": ["path"],
        },
    },
    {
        "type": "function",
        "name": "camera_snapshot",
        "description": "Take a webcam photo and attach it to the conversation.",
        "parameters": {"type": "object", "properties": {}},
    },
]

NAMES: frozenset[str] = frozenset(t["name"] for t in TOOLS)


# ----------------------------------------------------------------------------- context / results


@dataclass
class Ctx:
    geo: desktop.Geometry | None = None
    im: Image.Image | None = None
    pid: int = 0
    cancel: asyncio.Event | None = None


def _ctx(ctx: Any) -> Ctx:
    if isinstance(ctx, Ctx):
        return ctx
    if ctx is None:
        return Ctx()
    if isinstance(ctx, tuple):
        geo, im, pid = (tuple(ctx) + (None, None, 0))[:3]
        return Ctx(geo, im, int(pid or 0))
    get = ctx.get if isinstance(ctx, dict) else (lambda k, d=None: getattr(ctx, k, d))
    return Ctx(get("geo"), get("im"), int(get("pid") or 0), get("cancel"))


def _fail(code: str, message: str) -> safety.Blocked:
    return safety.Blocked(code, message)


async def run(name: str, args: dict[str, Any] | None, ctx: Any = None) -> dict[str, Any]:
    """Execute one demo tool. Never raises (except CancelledError); errors become result codes."""
    handler = _HANDLERS.get(name)
    if handler is None:
        return {"status": "error", "code": "unknown.tool", "output": f"unknown tool {name!r}"}
    args = dict(args or {})
    with telemetry.span(f"tool.{name}", target=args.get("target")) as tm:
        try:
            out = await handler(args, _ctx(ctx), tm)
            result: dict[str, Any] = {"status": "ok"}
            if out:
                result["output"] = out
        except safety.Blocked as b:
            result = {"status": "error", "code": b.code, "output": str(b)}
        except (ValueError, KeyError, TypeError) as e:
            result = {"status": "error", "code": "invalid.args", "output": str(e)}
        except Exception as e:  # noqa: BLE001 - surfaced to the model, not swallowed
            result = {"status": "error", "code": "exec.failed", "output": f"{type(e).__name__}: {e}"}
        tm.update(status=result["status"], code=result.get("code"))
        return result


# ----------------------------------------------------------------------------- files


def pictures_dir() -> Path:
    return Path(os.environ.get("SKYDIVE_PICTURES_DIR") or Path.home() / "Pictures" / "Skydive")


def movies_dir() -> Path:
    return Path(os.environ.get("SKYDIVE_MOVIES_DIR") or Path.home() / "Movies" / "Skydive")


def _new_path(folder: Path, prefix: str, ext: str) -> str:
    """macOS-style name ('Screenshot 2026-12-18 at 22.03.05.png'): it becomes the attachment name."""
    folder.mkdir(parents=True, exist_ok=True)
    stem = f"{prefix} {datetime.now():%Y-%m-%d at %H.%M.%S}"
    p, n = folder / f"{stem}{ext}", 2
    while p.exists():
        p, n = folder / f"{stem} ({n}){ext}", n + 1
    return str(p)


# ----------------------------------------------------------------------------- clipboard


def clipboard_image(png: bytes) -> None:
    """Image data (PNG + TIFF), like macOS's own screenshot-to-clipboard: pastes inline everywhere."""
    from AppKit import (NSBitmapImageRep, NSPasteboard, NSPasteboardItem, NSPasteboardTypePNG,
                        NSPasteboardTypeTIFF)
    from Foundation import NSData

    data = NSData.dataWithBytes_length_(png, len(png))
    item = NSPasteboardItem.alloc().init()
    item.setData_forType_(data, NSPasteboardTypePNG)
    rep = NSBitmapImageRep.imageRepWithData_(data)
    if rep is not None and (tiff := rep.TIFFRepresentation()) is not None:
        item.setData_forType_(tiff, NSPasteboardTypeTIFF)
    pb = NSPasteboard.generalPasteboard()
    pb.clearContents()
    if not pb.writeObjects_([item]):
        raise RuntimeError("could not write the image to the clipboard")


def clipboard_file(path: str) -> None:
    """File reference (public.file-url), like Finder's cmd+c: cmd+v attaches the file."""
    from AppKit import NSPasteboard
    from Foundation import NSURL

    pb = NSPasteboard.generalPasteboard()
    pb.clearContents()
    if not pb.writeObjects_([NSURL.fileURLWithPath_(path)]):
        raise RuntimeError("could not write the file to the clipboard")


def _allowed_roots() -> list[Path]:
    env = os.environ.get("SKYDIVE_CLIPBOARD_ROOTS")
    if env:
        return [Path(p).expanduser().resolve() for p in env.split(os.pathsep) if p]
    h = Path.home()
    return [p.resolve() for p in (pictures_dir(), movies_dir(), h / "Desktop", h / "Documents",
                                  h / "Downloads", h / "Pictures", h / "Movies")]


def _check_shareable(path: str) -> Path:
    """Only user-content folders, no hidden files: on-screen text must not be able to talk the
    agent into attaching ~/.ssh/id_ed25519 to an email."""
    p = Path(os.path.expanduser(path))
    if not p.is_absolute():
        raise ValueError("path must be absolute")
    real = p.resolve()
    for root in _allowed_roots():
        try:
            rel = real.relative_to(root)
        except ValueError:
            continue
        if any(part.startswith(".") for part in rel.parts):
            break
        if not real.is_file():
            raise _fail("file.not_found", f"No such file: {path}")
        return real
    raise _fail("path.not_allowed", "Only files in Desktop, Documents, Downloads, Pictures or "
                                    "Movies (not hidden files) can be put on the clipboard.")


# ----------------------------------------------------------------------------- capture helpers


def _check_capture_allowed() -> None:
    if not desktop.permissions()["screen_recording"]:
        raise _fail("permission.screen_recording",
                    "Screen Recording is not granted to the app running Skydive (System Settings "
                    "→ Privacy & Security → Screen & System Audio Recording).")
    if safety.allow_forbidden():
        return
    app = desktop.frontmost_app()
    reason = safety.FORBIDDEN_BUNDLE_IDS.get(app.get("bundle_id", ""))
    if reason in ("password manager", "system security"):
        raise _fail("forbidden.target", f"Refusing to capture the screen while "
                                        f"{app.get('name') or app['bundle_id']} ({reason}) is in front.")


async def _frame(c: Ctx, need_picture: bool) -> tuple[desktop.Geometry, Image.Image | None]:
    if c.geo is not None and (c.im is not None or not need_picture):
        return c.geo, c.im
    if not need_picture:
        return await asyncio.to_thread(desktop.geometry), None
    _, geo, im = await asyncio.to_thread(desktop.capture_frame)
    c.geo, c.im = geo, im
    if not c.pid:
        c.pid = (await asyncio.to_thread(desktop.frontmost_app))["pid"]
    return geo, im


Box = tuple[float, float, float, float]  # x0, y0, x1, y1 in picture pixels

_MIN_W, _MIN_H = 64, 40  # picture px: smaller "elements" are labels/icons, not charts or cards
_MAX_FRAC = 0.6  # of the window (or display) area


def _ax_box(geo: desktop.Geometry, x: int, y: int, pid: int, want_window: bool) -> tuple[Box, str] | None:
    """Smallest reasonably sized Accessibility ancestor of the element under (x, y)."""
    import ApplicationServices as AS

    if not AS.AXIsProcessTrusted():
        return None

    def attr(el, name):
        err, val = AS.AXUIElementCopyAttributeValue(el, name, None)
        return val if err == 0 else None

    def frame(el) -> Box | None:
        p, s = attr(el, "AXPosition"), attr(el, "AXSize")
        if p is None or s is None:
            return None
        okp, pt = AS.AXValueGetValue(p, AS.kAXValueCGPointType, None)
        oks, sz = AS.AXValueGetValue(s, AS.kAXValueCGSizeType, None)
        if not (okp and oks) or sz.width < 2 or sz.height < 2:
            return None
        x0, y0 = geo.to_image(pt.x, pt.y)
        x1, y1 = geo.to_image(pt.x + sz.width, pt.y + sz.height)
        return float(x0), float(y0), float(x1), float(y1)

    sx, sy = geo.to_screen(x, y)
    hit = None
    roots = [AS.AXUIElementCreateSystemWide()] + ([AS.AXUIElementCreateApplication(pid)] if pid else [])
    for root in roots:  # system-wide = what is visible there; app element if that hits us
        AS.AXUIElementSetMessagingTimeout(root, 0.5)
        err, el = AS.AXUIElementCopyElementAtPosition(root, sx, sy, None)
        if err != 0 or el is None:
            continue
        err, epid = AS.AXUIElementGetPid(el, None)
        if err == 0 and epid == os.getpid():
            continue
        hit = el
        break
    if hit is None:
        return None
    chain: list[tuple[str, Box]] = []
    node, win = hit, None
    for _ in range(30):
        role = str(attr(node, "AXRole") or "")
        if role == "AXApplication":
            break
        if (f := frame(node)) is not None:
            chain.append((role, f))
            if role == "AXWindow":
                win = f
                break
        node = attr(node, "AXParent")
        if node is None:
            break
    if want_window and win is not None:
        return win, "ax:AXWindow"
    # bigger than this is a page/pane container, not "the chart": let Vision or center+pad decide
    disp = geo.img_w * geo.img_h
    limit = _MAX_FRAC * min(disp, (win[2] - win[0]) * (win[3] - win[1]) if win else disp)
    for role, f in chain:
        w, h = f[2] - f[0], f[3] - f[1]
        if role == "AXWindow" or w * h > limit:
            break
        if w >= _MIN_W and h >= _MIN_H and f[0] - 2 <= x <= f[2] + 2 and f[1] - 2 <= y <= f[3] + 2:
            return f, f"ax:{role}"
    return None


def vision_rect(im: Image.Image, x: int, y: int) -> Box | None:
    """Smallest Vision-detected rectangle (card, chart frame, panel) containing (x, y)."""
    import Quartz
    import Vision
    from Foundation import NSData

    buf = io.BytesIO()
    im.convert("RGB").save(buf, "PNG")
    data = NSData.dataWithBytes_length_(buf.getvalue(), len(buf.getvalue()))
    cg = Quartz.CGImageSourceCreateImageAtIndex(Quartz.CGImageSourceCreateWithData(data, None), 0, None)
    req = Vision.VNDetectRectanglesRequest.alloc().init()
    req.setMaximumObservations_(0)  # 0 = unlimited
    req.setMinimumSize_(0.05)
    req.setMinimumAspectRatio_(0.05)
    req.setMaximumAspectRatio_(1.0)
    req.setQuadratureTolerance_(10.0)
    req.setMinimumConfidence_(0.3)
    handler = Vision.VNImageRequestHandler.alloc().initWithCGImage_options_(cg, None)
    ok, _ = handler.performRequests_error_([req], None)
    if not ok:
        return None
    w, h = im.size
    best: Box | None = None
    for obs in req.results() or []:
        bb = obs.boundingBox()  # normalized, origin bottom-left
        b = (bb.origin.x * w, (1 - bb.origin.y - bb.size.height) * h,
             (bb.origin.x + bb.size.width) * w, (1 - bb.origin.y) * h)
        bw, bh = b[2] - b[0], b[3] - b[1]
        if (bw >= _MIN_W and bh >= _MIN_H and bw * bh <= _MAX_FRAC * w * h
                and b[0] <= x <= b[2] and b[1] <= y <= b[3]
                and (best is None or bw * bh < (best[2] - best[0]) * (best[3] - best[1]))):
            best = b
    return best


async def _resolve_box(a: dict[str, Any], c: Ctx, geo: desktop.Geometry,
                       im: Image.Image | None) -> tuple[Box, str]:
    """(box in picture pixels, how it was found). Whole display if neither region nor target."""
    pad = a.get("pad")
    pad = None if pad is None else max(0, min(400, int(pad)))
    if a.get("region") is not None:
        r = [float(v) for v in a["region"]]
        if len(r) != 4 or r[2] < 4 or r[3] < 4:
            raise ValueError("region must be [x, y, width, height] with width/height >= 4")
        box, how, margin = (r[0], r[1], r[0] + r[2], r[1] + r[3]), "region", pad or 0
    elif target := str(a.get("target") or "").strip():
        assert im is not None
        try:
            cx, cy = await grounding.locate(im, target, geo=geo, pid=c.pid)
        except LookupError as e:
            raise _fail("target.not_found", f"Could not find {target!r} on screen.") from e
        except ValueError as e:  # no grounding backend configured and no local match
            raise _fail("target.not_found", f"Could not find {target!r} on screen ({e}).") from e
        want_window = bool(re.search(r"\bwindow\b|窗口", target, re.I))
        found = await asyncio.to_thread(_element_box, geo, im, cx, cy, c.pid, want_window)
        if found:
            (box, how), margin = found, (8 if pad is None else pad)
        else:  # bounds unknown: a box around the element's center
            hx, hy = (220, 150) if pad is None else (max(pad, 16), max(pad, 16))
            box, how, margin = (cx - hx, cy - hy, cx + hx, cy + hy), "center+pad", 0
    else:
        box, how, margin = (0.0, 0.0, float(geo.img_w), float(geo.img_h)), "display", 0
    x0 = max(0.0, box[0] - margin)
    y0 = max(0.0, box[1] - margin)
    x1 = min(float(geo.img_w), box[2] + margin)
    y1 = min(float(geo.img_h), box[3] + margin)
    if x1 - x0 < 4 or y1 - y0 < 4:
        raise ValueError("the area is outside the screenshot")
    return (x0, y0, x1, y1), how


def _element_box(geo, im, x, y, pid, want_window) -> tuple[Box, str] | None:
    try:
        if (hit := _ax_box(geo, x, y, pid, want_window)) is not None:
            return hit
    except Exception:  # noqa: BLE001 - AX is best-effort
        pass
    try:
        if (b := vision_rect(im, x, y)) is not None:
            return b, "vision.rect"
    except Exception:  # noqa: BLE001
        pass
    return None


def _screen_rect(geo: desktop.Geometry, box: Box) -> str:
    """Picture-pixel box -> screencapture -R argument in global screen points."""
    import math

    x0 = geo.ox + box[0] * geo.scale
    y0 = geo.oy + box[1] * geo.scale
    x1 = geo.ox + box[2] * geo.scale
    y1 = geo.oy + box[3] * geo.scale
    x0, y0 = math.floor(x0), math.floor(y0)
    return f"{x0},{y0},{max(1, math.ceil(x1) - x0)},{max(1, math.ceil(y1) - y0)}"


async def _screencapture(*args: str, timeout: float = 20) -> None:
    proc = await asyncio.create_subprocess_exec("screencapture", *args,
                                                stdout=asyncio.subprocess.DEVNULL,
                                                stderr=asyncio.subprocess.PIPE)
    try:
        _, err = await asyncio.wait_for(proc.communicate(), timeout)
    except BaseException:
        if proc.returncode is None:
            proc.kill()
        raise
    if proc.returncode != 0:
        raise RuntimeError(f"screencapture failed ({proc.returncode}): "
                           + err.decode(errors="ignore").strip())


# ----------------------------------------------------------------------------- tool 1: screenshot


async def _screenshot_region(a: dict[str, Any], c: Ctx, tm: dict[str, Any]) -> str:
    await asyncio.to_thread(_check_capture_allowed)
    geo, im = await _frame(c, need_picture=bool(a.get("target")))
    box, how = await _resolve_box(a, c, geo, im)
    rect = _screen_rect(geo, box)
    path = _new_path(pictures_dir(), "Screenshot", ".png")
    t0 = time.perf_counter()
    await _screencapture("-x", "-t", "png", f"-R{rect}", path)
    t1 = time.perf_counter()
    png = await asyncio.to_thread(Path(path).read_bytes)
    if not png:
        raise RuntimeError("screencapture produced an empty file")
    await asyncio.to_thread(clipboard_image, png)
    tm.update(how=how, box=[round(v) for v in box], rect=rect, bytes=len(png),
              screencapture_ms=round((t1 - t0) * 1000, 1),
              clipboard_ms=round((time.perf_counter() - t1) * 1000, 1))
    return path


# ----------------------------------------------------------------------------- tool 2: recording


async def _record_screen(a: dict[str, Any], c: Ctx, tm: dict[str, Any]) -> str:
    secs = int(a.get("seconds", 0))
    if not 1 <= secs <= 15:
        raise ValueError("seconds must be 1-15")
    await asyncio.to_thread(_check_capture_allowed)
    geo, im = await _frame(c, need_picture=bool(a.get("target")))
    box, how = await _resolve_box(a, c, geo, im)
    rect = _screen_rect(geo, box)
    path = _new_path(movies_dir(), "Screen Recording", ".mov")
    proc = await asyncio.create_subprocess_exec(
        "screencapture", "-x", "-v", f"-V{secs}", f"-R{rect}", path,
        stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.PIPE)
    t0 = time.perf_counter()
    finished = asyncio.ensure_future(proc.wait())
    waits = {finished}
    if c.cancel is not None:
        waits.add(asyncio.ensure_future(c.cancel.wait()))
    stopped = False
    try:
        done, _ = await asyncio.wait(waits, timeout=secs + 20, return_when=asyncio.FIRST_COMPLETED)
        if finished not in done:
            stopped = True
            await _stop(proc)
    except BaseException:  # task cancelled: stop the recorder, drop the partial file
        await _stop(proc)
        _unlink(path)
        raise
    finally:
        for w in waits:
            w.cancel()
    rec_ms = round((time.perf_counter() - t0) * 1000, 1)
    if stopped:
        _unlink(path)
        if c.cancel is not None and c.cancel.is_set():
            raise _fail("user.interrupted", "Recording stopped by the user.")
        raise _fail("record.timeout", "screencapture did not finish in time.")
    err = (await proc.stderr.read()).decode(errors="ignore").strip() if proc.stderr else ""
    if proc.returncode != 0 or not os.path.exists(path) or os.path.getsize(path) == 0:
        _unlink(path)
        raise _fail("record.failed", f"screen recording failed ({proc.returncode}) {err}".strip())
    if a.get("copy_to_clipboard", True):
        await asyncio.to_thread(clipboard_file, path)
    tm.update(how=how, rect=rect, seconds=secs, record_ms=rec_ms, bytes=os.path.getsize(path))
    return path


async def _stop(proc: asyncio.subprocess.Process) -> None:
    if proc.returncode is not None:
        return
    try:
        proc.send_signal(signal.SIGINT)  # lets screencapture finalize the movie
        await asyncio.wait_for(proc.wait(), 3)
    except (asyncio.TimeoutError, ProcessLookupError):
        if proc.returncode is None:
            proc.kill()
            await proc.wait()


def _unlink(path: str) -> None:
    try:
        os.unlink(path)
    except OSError:
        pass


# ----------------------------------------------------------------------------- tool 3: clipboard


async def _copy_file_to_clipboard(a: dict[str, Any], c: Ctx, tm: dict[str, Any]) -> str:
    path = str(a["path"]).strip()
    real = await asyncio.to_thread(_check_shareable, path)
    await asyncio.to_thread(clipboard_file, str(real))
    tm.update(ext=real.suffix.lower(), bytes=real.stat().st_size)
    return f"{real} is on the clipboard; press cmd+v in the destination to attach it."


# ----------------------------------------------------------------------------- tool 4: camera

_cam_lock = threading.Lock()
_grabber_cls = None
_AUTH = {0: "not_determined", 1: "restricted", 2: "denied", 3: "authorized"}


def camera_permission() -> str:
    """'authorized' | 'not_determined' | 'denied' | 'restricted' for the host app. Never prompts."""
    import AVFoundation as AV

    return _AUTH.get(int(AV.AVCaptureDevice.authorizationStatusForMediaType_(AV.AVMediaTypeVideo)),
                     "unknown")


def _ensure_camera_access() -> None:
    import AVFoundation as AV

    host = "the app running Skydive"
    st = camera_permission()
    if st == "authorized":
        return
    if st in ("denied", "restricted"):
        raise _fail("camera.denied", f"Camera access is {st} for {host}. Ask the user to enable "
                                     "it in System Settings → Privacy & Security → Camera.")
    if os.environ.get("SKYDIVE_CAMERA_PROMPT", "1") == "0":
        raise _fail("camera.permission_needed", f"Camera access has not been granted to {host} "
                                                "yet; macOS will ask the first time it is used.")
    granted: dict[str, bool] = {}
    ev = threading.Event()

    def done(ok):
        granted["ok"] = bool(ok)
        ev.set()

    AV.AVCaptureDevice.requestAccessForMediaType_completionHandler_(AV.AVMediaTypeVideo, done)
    if not ev.wait(float(os.environ.get("SKYDIVE_CAMERA_PROMPT_WAIT", "30"))):
        raise _fail("camera.permission_pending", "macOS is asking the user to allow camera access; "
                                                 "ask them to click Allow, then try again.")
    if not granted.get("ok"):
        raise _fail("camera.denied", f"The user did not allow camera access for {host}.")


def _grabber():
    """ObjC sample-buffer delegate (created once: ObjC class names are global)."""
    global _grabber_cls
    if _grabber_cls is None:
        import AVFoundation  # noqa: F401 - registers the protocol
        import CoreMedia
        import objc
        import Quartz
        from Foundation import NSObject, NSURL

        proto = objc.protocolNamed("AVCaptureVideoDataOutputSampleBufferDelegate")

        class SkydiveFrameGrabber(NSObject, protocols=[proto]):
            def captureOutput_didOutputSampleBuffer_fromConnection_(self, output, sbuf, conn):
                if self.done.is_set():
                    return
                now = time.monotonic()
                if self.t_first is None:
                    self.t_first = now
                age = now - self.t_first
                if age < self.warmup:
                    return  # first frames are dark while auto-exposure converges
                dev = self.device
                if dev is not None and age < self.warmup + 1.5:
                    try:
                        if dev.isAdjustingExposure():
                            return
                    except Exception:  # noqa: BLE001
                        pass
                try:
                    ci = Quartz.CIImage.imageWithCVImageBuffer_(CoreMedia.CMSampleBufferGetImageBuffer(sbuf))
                    ext = ci.extent()
                    cg = Quartz.CIContext.contextWithOptions_(None).createCGImage_fromRect_(ci, ext)
                    dest = Quartz.CGImageDestinationCreateWithURL(
                        NSURL.fileURLWithPath_(self.path), "public.jpeg", 1, None)
                    Quartz.CGImageDestinationAddImage(
                        dest, cg, {Quartz.kCGImageDestinationLossyCompressionQuality: 0.9})
                    if not Quartz.CGImageDestinationFinalize(dest):
                        raise RuntimeError("could not write JPEG")
                    self.size = (int(ext.size.width), int(ext.size.height))
                    self.frames_seen = age
                except Exception as e:  # noqa: BLE001 - reported by the waiting thread
                    self.error = f"{type(e).__name__}: {e}"
                self.done.set()

        _grabber_cls = SkydiveFrameGrabber
    return _grabber_cls


def grab_frame(path: str, source: str = "camera", warmup: float = 0.7,
               timeout: float = 8.0) -> tuple[int, int]:
    """One frame from the default camera -> JPEG at `path`. Blocking (no run loop needed: frames
    arrive on a GCD queue). source='screen' feeds the same pipeline from AVCaptureScreenInput
    (Screen Recording permission only), used by the self-test while camera access is pending."""
    import AVFoundation as AV
    import dispatch
    import Quartz

    with _cam_lock:
        if source == "camera":
            dev = AV.AVCaptureDevice.defaultDeviceWithMediaType_(AV.AVMediaTypeVideo)
            if dev is None:
                raise _fail("camera.unavailable", "No camera is connected.")
            inp, err = AV.AVCaptureDeviceInput.deviceInputWithDevice_error_(dev, None)
            if inp is None:
                raise _fail("camera.unavailable", f"Cannot open the camera: {err}")
        else:
            dev = None
            inp = AV.AVCaptureScreenInput.alloc().initWithDisplayID_(Quartz.CGMainDisplayID())
        session = AV.AVCaptureSession.alloc().init()
        if session.canSetSessionPreset_(AV.AVCaptureSessionPresetHigh):
            session.setSessionPreset_(AV.AVCaptureSessionPresetHigh)
        if not session.canAddInput_(inp):
            raise _fail("camera.unavailable", "The camera is busy or unavailable.")
        session.addInput_(inp)
        out = AV.AVCaptureVideoDataOutput.alloc().init()
        out.setAlwaysDiscardsLateVideoFrames_(True)
        g = _grabber().alloc().init()
        g.done, g.path, g.device, g.warmup = threading.Event(), path, dev, warmup
        g.t_first, g.size, g.error, g.frames_seen = None, None, None, None
        out.setSampleBufferDelegate_queue_(g, dispatch.dispatch_queue_create(b"skydive.camera", None))
        if not session.canAddOutput_(out):
            raise _fail("camera.unavailable", "Cannot read frames from the camera.")
        session.addOutput_(out)
        session.startRunning()
        try:
            if not g.done.wait(timeout):
                raise _fail("camera.timeout", "The camera delivered no usable frame.")
        finally:
            session.stopRunning()
            out.setSampleBufferDelegate_queue_(None, None)
        if g.error:
            raise RuntimeError(g.error)
        return g.size


async def _camera_snapshot(a: dict[str, Any], c: Ctx, tm: dict[str, Any]) -> str:
    t0 = time.perf_counter()
    await asyncio.to_thread(_ensure_camera_access)
    t1 = time.perf_counter()
    path = _new_path(pictures_dir(), "Camera", ".jpg")
    try:
        w, h = await asyncio.to_thread(grab_frame, path)
    except BaseException:
        _unlink(path)
        raise
    tm.update(auth_ms=round((t1 - t0) * 1000, 1), grab_ms=round((time.perf_counter() - t1) * 1000, 1),
              size=f"{w}x{h}", bytes=os.path.getsize(path))
    return path


def image_item(path: str, text: str = "Camera snapshot (camera_snapshot result).",
               max_side: int = 1600) -> dict[str, Any]:
    """Realtime conversation item carrying an image file, to add after the function_call_output."""
    with Image.open(path) as im:
        im = im.convert("RGB")
        im.thumbnail((max_side, max_side), Image.LANCZOS)
        buf = io.BytesIO()
        im.save(buf, "JPEG", quality=85)
    return {"type": "message", "role": "user", "content": [
        {"type": "input_text", "text": text},
        {"type": "input_image", "image_url": "data:image/jpeg;base64," + base64.b64encode(buf.getvalue()).decode()},
    ]}


_HANDLERS = {
    "screenshot_region": _screenshot_region,
    "record_screen": _record_screen,
    "copy_file_to_clipboard": _copy_file_to_clipboard,
    "camera_snapshot": _camera_snapshot,
}
