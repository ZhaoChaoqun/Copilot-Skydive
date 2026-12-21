"""ScreenCaptureKit capture backend: drop-in replacement for `desktop.capture_frame()`.

Why: `screencapture` costs ~250 ms per frame (process spawn, Retina PNG encode + decode, two
LANCZOS resizes). Here one long-lived SCStream per target display lets the GPU render frames
at display *point* resolution into IOSurface-backed CVPixelBuffers; `capture_frame()` only
takes the newest one, so a warm call is BGRA->PIL (~1 ms) + one resize + JPEG (~15-25 ms).

Threading: ScreenCaptureKit calls its completion handlers and delivers frames on its own
dispatch queues, never on the main run loop. So this works from a plain thread, from
`asyncio.to_thread` workers, and in a process whose main thread runs AppKit
(`overlay.run_app`), including when called *on* that main thread.

Freshness: SCK calls back every 1/SKYDIVE_SCK_FPS s, with a new image when the screen changed
and an "idle" status otherwise, so the newest frame shows the screen as of at most one frame
interval ago (33 ms at 30 fps). `capture_frame(fresh=True)` (or SKYDIVE_SCK_FRESH=1) instead
waits for the next callback (<= one interval) so the picture is from at-or-after the call,
like `screencapture`.

Windows with NSWindowSharingNone (our overlay) are left out by ScreenCaptureKit itself
(verified on macOS 27.3, same behaviour as `screencapture`).

Switch desktop.py over by appending (SKYDIVE_CAPTURE=screencapture restores the old path):
    if os.environ.get("SKYDIVE_CAPTURE", "sck") == "sck": from .sck_capture import capture_frame  # noqa: E402,F811
Call `warm()` at session start to hide the ~130-160 ms stream start from the first capture.

Env: SKYDIVE_SCK_FPS (default 30; process CPU ~0.8 %), SKYDIVE_SCK_FRESH (default 0),
SKYDIVE_SCK_RESOLUTION = auto | best | nominal (default best: render from native Retina pixels).
"""

from __future__ import annotations

import atexit
import io
import os
import threading
import time
from typing import TYPE_CHECKING

import CoreMedia as CM
import dispatch
import objc
import Quartz
import ScreenCaptureKit as SCK
from Foundation import NSObject
from PIL import Image

from . import telemetry

if TYPE_CHECKING:  # no runtime import: desktop.py may import this module (switch line above)
    from .desktop import Geometry

FPS = float(os.environ.get("SKYDIVE_SCK_FPS", "30"))
FRESH = os.environ.get("SKYDIVE_SCK_FRESH", "0") == "1"
RESOLUTION = os.environ.get("SKYDIVE_SCK_RESOLUTION", "best")
QUEUE_DEPTH = 3  # SCK minimum; we only ever hold the newest buffer
START_TIMEOUT = 5.0
FIRST_FRAME_TIMEOUT = 2.0
MAX_SILENCE_S = 30.0  # no callback at all for this long -> assume the stream stalled, restart

_BGRA = int.from_bytes(b"BGRA", "big")  # kCVPixelFormatType_32BGRA
_LOCK_READ_ONLY = 1  # kCVPixelBufferLock_ReadOnly
_PERMISSION_HINT = ("Grant Screen Recording to the app hosting this process in System Settings → "
                    "Privacy & Security. ")


def _host_now() -> float:
    t = CM.CMClockGetTime(CM.CMClockGetHostTimeClock())
    return t.value / t.timescale


def _wait(fn_with_handler, timeout: float, what: str):
    """Call an SCK async API and block until its completion handler fires. Handlers run on
    SCK's queues, so this never deadlocks even on the AppKit main thread. Handlers must
    return None (PyObjC aborts the process otherwise)."""
    ev = threading.Event()
    box: list = []

    def handler(*args):
        box.append(args)
        ev.set()

    fn_with_handler(handler)
    if not ev.wait(timeout):
        raise RuntimeError(f"ScreenCaptureKit: {what} timed out after {timeout:.0f}s")
    return box[0]


# --------------------------------------------------------------------------- ObjC glue


class SkydiveSCKOutput(NSObject, protocols=[objc.protocolNamed("SCStreamOutput")]):
    def stream_didOutputSampleBuffer_ofType_(self, stream, sample, kind):
        owner = getattr(self, "owner", None)
        if owner is not None and kind == SCK.SCStreamOutputTypeScreen:
            owner._on_sample(sample)


class SkydiveSCKDelegate(NSObject, protocols=[objc.protocolNamed("SCStreamDelegate")]):
    def stream_didStopWithError_(self, stream, error):
        owner = getattr(self, "owner", None)
        if owner is not None:
            owner._on_stop(error)


# --------------------------------------------------------------------------- stream


DEFAULT_EXCLUDED_APPS = {"com.anthropic.claudefordesktop"}


def excluded_bundle_ids() -> set[str]:
    """Apps hidden from every frame. SKYDIVE_EXCLUDE_APPS = comma-separated bundle ids to add;
    SKYDIVE_EXCLUDE_APPS=none disables the defaults (forbidden list stays unless
    SKYDIVE_ALLOW_FORBIDDEN=1)."""
    from . import safety

    env = os.environ.get("SKYDIVE_EXCLUDE_APPS", "")
    ids = set() if env.strip().lower() == "none" else set(DEFAULT_EXCLUDED_APPS)
    ids |= {x.strip() for x in env.split(",") if x.strip() and x.strip().lower() != "none"}
    if not safety.allow_forbidden():
        ids |= set(safety.FORBIDDEN_BUNDLE_IDS)
    return ids


def _running_excluded() -> frozenset[str]:
    from AppKit import NSWorkspace

    want = excluded_bundle_ids()
    return frozenset(str(a.bundleIdentifier()) for a in NSWorkspace.sharedWorkspace().runningApplications()
                     if a.bundleIdentifier() in want)


class _Stream:
    """One running SCStream for one display; keeps only the newest complete frame."""

    def __init__(self, display_id: int, width: int, height: int) -> None:
        self.key = (display_id, width, height, _running_excluded())
        self.excluded: list[str] = []
        self.display_id, self.width, self.height = display_id, width, height
        self._cv = threading.Condition()
        self.sample = None  # newest complete CMSampleBuffer (retained while referenced)
        self.sample_pts = 0.0  # host-clock seconds of `sample`
        self.seen_pts = 0.0  # host-clock seconds of the newest callback of any status
        self.seen_at = 0.0  # time.monotonic() of the newest callback
        self.frames = 0
        self.error: str | None = None
        self.stream = None
        self._out = SkydiveSCKOutput.alloc().init()
        self._out.owner = self
        self._delegate = SkydiveSCKDelegate.alloc().init()
        self._delegate.owner = self
        self._queue = dispatch.dispatch_queue_create(b"copilot_skydive.sck", None)

    # --- callbacks (SCK queue; must never raise)

    def _on_sample(self, sample) -> None:
        try:
            atts = CM.CMSampleBufferGetSampleAttachmentsArray(sample, False)
            status = atts[0].get(SCK.SCStreamFrameInfoStatus) if atts else None
            pts = CM.CMSampleBufferGetPresentationTimeStamp(sample)
            t = pts.value / pts.timescale if pts.timescale else _host_now()
            complete = (status == SCK.SCFrameStatusComplete
                        and CM.CMSampleBufferGetImageBuffer(sample) is not None)
            with self._cv:
                self.seen_pts = max(self.seen_pts, t)
                self.seen_at = time.monotonic()
                if complete:
                    self.sample, self.sample_pts = sample, t
                    self.frames += 1
                self._cv.notify_all()
        except Exception as e:  # noqa: BLE001 - an exception here would abort the process
            self.error = f"frame callback: {type(e).__name__}: {e}"

    def _on_stop(self, error) -> None:
        with self._cv:
            self.error = f"stream stopped: {error}"
            self._cv.notify_all()

    # --- lifecycle

    def start(self) -> None:
        content, err = _wait(
            lambda h: SCK.SCShareableContent
            .getShareableContentExcludingDesktopWindows_onScreenWindowsOnly_completionHandler_(
                False, True, h),
            START_TIMEOUT, "shareable content")
        if content is None:
            raise RuntimeError(f"ScreenCaptureKit: no shareable content ({err}). " + _PERMISSION_HINT)
        disp = next((d for d in content.displays() if d.displayID() == self.display_id), None)
        if disp is None:
            raise RuntimeError(f"ScreenCaptureKit: display {self.display_id} not shareable")
        # NSWindowSharingNone windows (our overlay) are excluded by SCK itself. Additionally hide
        # whole apps (Skydive hides its own windows the same way): the host app that shows this
        # agent's own conversation/logs (feedback loop + it tripped the service's prompt-injection
        # filter in testing), and the forbidden list (password managers, terminals, auth dialogs).
        excl = [a for a in content.applications() if a.bundleIdentifier() in excluded_bundle_ids()]
        self.excluded = sorted(str(a.applicationName()) for a in excl)
        flt = SCK.SCContentFilter.alloc().initWithDisplay_excludingApplications_exceptingWindows_(
            disp, excl, [])
        cfg = SCK.SCStreamConfiguration.alloc().init()
        cfg.setWidth_(self.width)
        cfg.setHeight_(self.height)
        cfg.setPixelFormat_(_BGRA)
        cfg.setShowsCursor_(True)
        cfg.setMinimumFrameInterval_(CM.CMTimeMake(1000, int(round(FPS * 1000))))
        cfg.setQueueDepth_(QUEUE_DEPTH)
        res = {"best": getattr(SCK, "SCCaptureResolutionBest", None),
               "nominal": getattr(SCK, "SCCaptureResolutionNominal", None)}.get(RESOLUTION)
        if res is not None and hasattr(cfg, "setCaptureResolution_"):
            cfg.setCaptureResolution_(res)
        self.stream = SCK.SCStream.alloc().initWithFilter_configuration_delegate_(
            flt, cfg, self._delegate)
        ok, err = self.stream.addStreamOutput_type_sampleHandlerQueue_error_(
            self._out, SCK.SCStreamOutputTypeScreen, self._queue, None)
        if not ok:
            raise RuntimeError(f"ScreenCaptureKit: addStreamOutput failed: {err}")
        (err,) = _wait(self.stream.startCaptureWithCompletionHandler_, START_TIMEOUT, "start")
        if err is not None:
            raise RuntimeError(f"ScreenCaptureKit: start failed: {err}. " + _PERMISSION_HINT)
        with self._cv:
            if not self._cv.wait_for(lambda: self.sample is not None or self.error,
                                     FIRST_FRAME_TIMEOUT):
                raise RuntimeError("ScreenCaptureKit: no first frame within "
                                   f"{FIRST_FRAME_TIMEOUT:.0f}s")
            if self.error:
                raise RuntimeError(f"ScreenCaptureKit: {self.error}")

    def stop(self) -> None:
        self._out.owner = None
        self._delegate.owner = None
        if self.stream is not None:
            try:
                self.stream.stopCaptureWithCompletionHandler_(None)
            except Exception:  # noqa: BLE001
                pass
            self.stream = None
        self.sample = None

    def healthy(self) -> bool:
        return (self.error is None and self.stream is not None
                and time.monotonic() - self.seen_at < MAX_SILENCE_S)

    def latest(self, fresh: bool):
        """(sample, frame_age_ms, waited_ms). fresh=True waits for a callback whose frame was
        composited at/after this call (any status: an idle frame proves nothing changed)."""
        t_call = _host_now()
        t0 = time.perf_counter()
        with self._cv:
            if fresh:
                self._cv.wait_for(lambda: self.seen_pts >= t_call or self.error,
                                  1.0 / FPS + 0.05)  # timeout: static screen -> newest is current
            if self.error:
                raise RuntimeError(f"ScreenCaptureKit: {self.error}")
            sample, pts = self.sample, self.sample_pts
        # PTS can lead the host clock by a few ms; clamp
        return sample, max(0.0, (_host_now() - pts) * 1000), (time.perf_counter() - t0) * 1000


_streams_lock = threading.Lock()
_stream: _Stream | None = None


def _display_id(geo: Geometry) -> int:
    err, ids, n = Quartz.CGGetActiveDisplayList(16, None, None)
    for d in ids[:n]:
        b = Quartz.CGDisplayBounds(d)
        if (abs(b.origin.x - geo.ox) < 1 and abs(b.origin.y - geo.oy) < 1
                and abs(b.size.width - geo.screen_w) < 1 and abs(b.size.height - geo.screen_h) < 1):
            return int(d)
    return int(Quartz.CGMainDisplayID())


def _ensure(geo: Geometry) -> tuple[_Stream, float | None]:
    """Running stream for `geo`'s display (restarted on display/size change or stall).
    Returns (stream, start_ms or None if it was already warm)."""
    global _stream
    key = (_display_id(geo), int(round(geo.screen_w)), int(round(geo.screen_h)), _running_excluded())
    with _streams_lock:
        if _stream is not None and _stream.key == key and _stream.healthy():
            return _stream, None
        t = time.perf_counter()
        if _stream is not None:
            _stream.stop()
            _stream = None
        s = _Stream(*key[:3])
        try:
            s.start()
        except Exception:
            s.stop()
            raise
        _stream = s
        return s, (time.perf_counter() - t) * 1000


def start(geo: Geometry | None = None) -> None:
    """Start (or keep) the stream for `geo` (default: desktop.geometry()). Blocking, ~100 ms."""
    from . import desktop

    _ensure(geo or desktop.geometry())


def warm() -> threading.Thread:
    """Start the stream in the background so the first capture_frame() is already warm."""
    def run():
        try:
            start()
        except Exception as e:  # noqa: BLE001
            telemetry.event("capture.warm", ok=False, backend="sck", error=str(e)[:300])

    t = threading.Thread(target=run, name="sck-warm", daemon=True)
    t.start()
    return t


def stop() -> None:
    global _stream
    with _streams_lock:
        if _stream is not None:
            _stream.stop()
            _stream = None


atexit.register(stop)


# --------------------------------------------------------------------------- frames


def _to_pil(sample) -> Image.Image:
    """CMSampleBuffer (BGRA) -> RGB PIL image (copied, so the buffer can be recycled)."""
    pb = CM.CMSampleBufferGetImageBuffer(sample)
    Quartz.CVPixelBufferLockBaseAddress(pb, _LOCK_READ_ONLY)
    try:
        w = Quartz.CVPixelBufferGetWidth(pb)
        h = Quartz.CVPixelBufferGetHeight(pb)
        bpr = Quartz.CVPixelBufferGetBytesPerRow(pb)
        raw = Quartz.CVPixelBufferGetBaseAddress(pb).as_buffer(bpr * h)
        return Image.frombytes("RGB", (w, h), raw, "raw", "BGRX", bpr, 1)
    finally:
        Quartz.CVPixelBufferUnlockBaseAddress(pb, _LOCK_READ_ONLY)


def _thumb(sample):
    """Tiny strided sample of a BGRA CVPixelBuffer (~7 KB, <0.2 ms) for motion detection."""
    if sample is None:
        return None
    try:
        import numpy as np
    except ImportError:
        return None
    pb = CM.CMSampleBufferGetImageBuffer(sample)
    if pb is None:
        return None
    Quartz.CVPixelBufferLockBaseAddress(pb, _LOCK_READ_ONLY)
    try:
        w = Quartz.CVPixelBufferGetWidth(pb)
        h = Quartz.CVPixelBufferGetHeight(pb)
        bpr = Quartz.CVPixelBufferGetBytesPerRow(pb)
        raw = Quartz.CVPixelBufferGetBaseAddress(pb).as_buffer(bpr * h)
        arr = np.frombuffer(raw, dtype=np.uint8).reshape(h, bpr)
        # Every 16th row and every 16th pixel (B, G, R bytes); copy out before unlocking
        return arr[::16, :w * 4:64].copy()
    finally:
        Quartz.CVPixelBufferUnlockBaseAddress(pb, _LOCK_READ_ONLY)


def _mad(a, b) -> float:
    """Mean absolute pixel delta between two thumbnails (0..255)."""
    if a is None or b is None or a.shape != b.shape:
        return 255.0
    import numpy as np

    return float(np.abs(a.astype(np.int16) - b.astype(np.int16)).mean())


def frame_stamp() -> tuple[int, object] | None:
    """Lightweight handle of the current SCK frame, taken before an action for wait_settled()."""
    s = _stream
    if s is None or not s.healthy():
        return None
    with s._cv:
        frames, sample = s.frames, s.sample
    return frames, _thumb(sample)


def wait_settled_info(
    before: tuple[int, object] | None = None,
    quiet_ms: float = 70.0,
    min_ms: float = 30.0,
    max_wait_first_ms: float = 130.0,
    max_ms: float = 550.0,
    diff_threshold: float = 0.35,
) -> tuple[float, bool]:
    """Wait until screen animations/repaints settle after an action, using SCK frame callbacks.
    - If pixels already changed during the action (vs `before`), return once quiet for `quiet_ms`.
    - If nothing changes within `max_wait_first_ms`, return early (no-op click / end of scroll).
    - Always bounded by `max_ms` (e.g. pages with looping videos/spinners).
    Returns (elapsed_ms, pixels_changed)."""
    s = _stream
    if s is None or not s.healthy():
        time.sleep(0.35)
        return 350.0, True

    t0 = time.monotonic()
    quiet_s = quiet_ms / 1000.0
    min_s = min_ms / 1000.0
    first_s = max_wait_first_ms / 1000.0
    max_s = max_ms / 1000.0

    with s._cv:
        cur_frames, cur_sample = s.frames, s.sample
    cur_thumb = _thumb(cur_sample)
    b_frames, b_thumb = before if before is not None else (cur_frames, cur_thumb)

    changed = (cur_frames != b_frames and _mad(b_thumb, cur_thumb) > diff_threshold)
    last_change = t0
    prev_thumb = cur_thumb
    last_seen = cur_frames
    seen_new = 0
    reason = "timeout"

    while True:
        now = time.monotonic()
        elapsed = now - t0
        if elapsed >= max_s:
            reason = "timeout"
            break
        if changed:
            rem_quiet = quiet_s - (now - last_change)
            rem_min = min_s - elapsed
            if rem_quiet <= 0 and rem_min <= 0:
                reason = "settled"
                break
            wait_s = min(0.03, max(0.005, max(rem_quiet, rem_min)), max_s - elapsed)
        else:
            if elapsed >= first_s:
                reason = "no_change"
                break
            wait_s = min(0.03, first_s - elapsed, max_s - elapsed)

        with s._cv:
            s._cv.wait_for(lambda: s.frames != last_seen or s.error, wait_s)
            if s.error:
                reason = "error"
                break
            nf, sample = s.frames, s.sample
        if nf != last_seen:
            last_seen = nf
            seen_new += 1
            nt = _thumb(sample)
            if _mad(prev_thumb, nt) > diff_threshold or (not changed and _mad(b_thumb, nt) > diff_threshold):
                changed = True
                last_change = time.monotonic()
                prev_thumb = nt

    ms = round((time.monotonic() - t0) * 1000, 1)
    telemetry.event("capture.settle", ms=ms, ok=reason != "error", changed=changed,
                    frames=seen_new, reason=reason)
    return ms, changed


def wait_settled(before: tuple[int, object] | None = None, **kwargs) -> float:
    """Backward-compatible wrapper returning elapsed milliseconds."""
    return wait_settled_info(before=before, **kwargs)[0]


def capture_pil(fresh: bool = False) -> tuple[Image.Image, Geometry]:
    """Fast point-resolution PIL grab (no downscale, no JPEG encode) for local OCR/scan_view."""
    from . import desktop

    geo = desktop.geometry()
    stream, _ = _ensure(geo)
    sample, _, _ = stream.latest(fresh)
    full = _to_pil(sample)
    pt = (int(round(geo.screen_w)), int(round(geo.screen_h)))
    if full.size != pt:
        full = full.resize(pt, Image.BILINEAR)
    desktop.last_ocr_image = (full, geo)
    return full, geo


def capture_frame(fresh: bool | None = None) -> tuple[bytes, Geometry, Image.Image]:
    """Same contract as desktop.capture_frame(): (JPEG bytes, Geometry, downscaled picture);
    also sets desktop.last_ocr_image to the point-resolution frame."""
    from . import desktop

    t0 = time.perf_counter()
    geo = desktop.geometry()
    t1 = time.perf_counter()
    try:
        stream, start_ms = _ensure(geo)
        sample, age_ms, waited_ms = stream.latest(FRESH if fresh is None else fresh)
        full = _to_pil(sample)
    except Exception as e:
        telemetry.event("capture", ms=round((time.perf_counter() - t0) * 1000, 1), ok=False,
                        backend="sck", error=f"{type(e).__name__}: {e}"[:300])
        stop()  # next call starts from scratch
        raise RuntimeError(f"ScreenCaptureKit capture failed: {e}") from e
    t2 = time.perf_counter()
    pt = (int(round(geo.screen_w)), int(round(geo.screen_h)))
    if full.size != pt:  # mid display-mode change; keep the point-resolution contract
        full = full.resize(pt, Image.BILINEAR)
    desktop.last_ocr_image = (full, geo)
    im = full.resize((geo.img_w, geo.img_h), Image.BILINEAR)
    t3 = time.perf_counter()
    buf = io.BytesIO()
    im.save(buf, "JPEG", quality=desktop.JPEG_QUALITY)
    t4 = time.perf_counter()
    telemetry.event("capture", ms=round((t4 - t0) * 1000, 1), ok=True,
                    geometry_ms=round((t1 - t0) * 1000, 1),
                    screencapture_ms=round((t2 - t1) * 1000, 1),
                    decode_resize_ms=round((t3 - t2) * 1000, 1),
                    jpeg_ms=round((t4 - t3) * 1000, 1),
                    jpeg_bytes=len(buf.getvalue()), img=f"{geo.img_w}x{geo.img_h}",
                    display=f"{geo.ox:.0f},{geo.oy:.0f},{geo.screen_w:.0f}x{geo.screen_h:.0f}",
                    backend="sck", frame_age_ms=round(age_ms, 1), wait_ms=round(waited_ms, 1),
                    stream_start_ms=None if start_ms is None else round(start_ms, 1))
    return buf.getvalue(), geo, im
