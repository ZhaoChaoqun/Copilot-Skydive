"""Capture backend benchmark: `screencapture` subprocess (desktop.capture_frame) vs
ScreenCaptureKit stream (sck_capture.capture_frame).

    uv run python scripts/capture_bench.py [-n 20] [--fps 10]

Prints median/p90 latency per backend (SCK: cold start, warm "latest frame", and fresh mode
that waits for a frame composited after the call) with per-stage medians, then a pixel-diff
sanity check on a static screen. Nothing is written to disk and nothing leaves the machine;
telemetry events are collected in memory instead of the log folder.
"""

from __future__ import annotations

import argparse
import os
import statistics
import sys
import time

os.environ["SKYDIVE_CAPTURE"] = "screencapture"  # keep desktop.capture_frame = legacy backend
os.environ["SKYDIVE_TELEMETRY"] = "0"

ap = argparse.ArgumentParser()
ap.add_argument("-n", type=int, default=20, help="frames per backend")
ap.add_argument("--fps", type=float, default=None, help="SCK stream rate (SKYDIVE_SCK_FPS)")
args = ap.parse_args()
if args.fps:
    os.environ["SKYDIVE_SCK_FPS"] = str(args.fps)

from PIL import Image, ImageChops, ImageStat  # noqa: E402

from copilot_skydive import desktop, sck_capture, telemetry  # noqa: E402

events: list[dict] = []
telemetry.event = lambda name, **f: events.append({"name": name, **f}) if name == "capture" else None


def pct(xs: list[float], p: float) -> float:
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(round(p * (len(xs) - 1))))]


def run(label: str, fn, n: int) -> list[float]:
    events.clear()
    ms = []
    for _ in range(n):
        t = time.perf_counter()
        fn()
        ms.append((time.perf_counter() - t) * 1000)
    stages = {k: statistics.median(e[k] for e in events if k in e)
              for k in ("geometry_ms", "screencapture_ms", "decode_resize_ms", "jpeg_ms", "wait_ms",
                        "frame_age_ms") if any(k in e for e in events)}
    kb = statistics.median(e["jpeg_bytes"] for e in events) / 1024
    print(f"{label:28s} n={n:3d}  median={statistics.median(ms):7.1f} ms  p90={pct(ms, .9):7.1f} ms"
          f"  max={max(ms):7.1f}  jpeg~{kb:.0f} KB")
    print(" " * 30 + "  ".join(f"{k.removesuffix('_ms')}={v:.1f}" for k, v in stages.items()))
    return ms


def diff(a: Image.Image, b: Image.Image) -> tuple[float, float]:
    """(mean |a-b| per channel 0..255, % of pixels whose max channel diff > 32)."""
    d = ImageChops.difference(a.convert("RGB"), b.convert("RGB"))
    mean = sum(ImageStat.Stat(d).mean) / 3
    big = d.convert("L").point(lambda v: 255 if v > 32 else 0)  # L = luma of the diff, approx
    frac = ImageStat.Stat(big).mean[0] / 255 * 100
    return mean, frac


def main() -> int:
    perms = desktop.permissions()
    print(f"permissions: {perms}   sck fps={sck_capture.FPS:g} resolution={sck_capture.RESOLUTION}")
    if not perms["screen_recording"]:
        print("Screen Recording not granted to this host app; aborting.")
        return 1
    geo = desktop.geometry()
    print(f"display {geo.screen_w:.0f}x{geo.screen_h:.0f} pt @ ({geo.ox:.0f},{geo.oy:.0f}) -> picture "
          f"{geo.img_w}x{geo.img_h}\n")

    old = run("screencapture (old)", desktop.capture_frame, args.n)
    cold = run("sck cold start (1st call)", sck_capture.capture_frame, 1)
    new = run("sck warm (latest frame)", sck_capture.capture_frame, args.n)
    fresh = run("sck fresh (waits next frame)", lambda: sck_capture.capture_frame(fresh=True), args.n)

    print(f"\nspeed-up warm: median {statistics.median(old) / statistics.median(new):.1f}x, "
          f"p90 {pct(old, .9) / pct(new, .9):.1f}x;  fresh: median "
          f"{statistics.median(old) / statistics.median(fresh):.1f}x;  cold start {cold[0]:.0f} ms")

    # ------------------------------------------------------------------ pixel sanity (static screen)
    print("\npixel diff (hold still; cursor and screen should not change for ~1 s):")
    _, _, o1 = desktop.capture_frame()
    o1_full = desktop.last_ocr_image[0]
    _, _, s1 = sck_capture.capture_frame(fresh=True)
    s1_full = desktop.last_ocr_image[0]
    _, _, o2 = desktop.capture_frame()
    noise = diff(o1, o2)
    pic = diff(o1, s1)
    full = diff(o1_full, s1_full)
    print(f"  old vs old  (screen stability) picture: mean={noise[0]:.2f}  >32: {noise[1]:.2f}% px")
    print(f"  old vs sck                     picture: mean={pic[0]:.2f}  >32: {pic[1]:.2f}% px")
    print(f"  old vs sck        point-res OCR frame : mean={full[0]:.2f}  >32: {full[1]:.2f}% px")
    if o1.size != s1.size or o1_full.size != s1_full.size:
        print(f"  FAIL size mismatch {o1.size}/{s1.size} {o1_full.size}/{s1_full.size}")
        return 1
    ok = pic[0] < 3.0 and pic[1] < 1.0
    if not ok and noise[1] > 0.5:
        print("  WARN screen changed during the check; rerun on a static screen")
    else:
        print("  PASS same content" if ok else "  FAIL content differs")
    sck_capture.stop()
    return 0 if ok or noise[1] > 0.5 else 1


if __name__ == "__main__":
    sys.exit(main())
