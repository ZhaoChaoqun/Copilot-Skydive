"""Headless check of `copilot_skydive.demo_tools` (posts no mouse/keyboard events).

Creates files under ~/Pictures/Skydive and ~/Movies/Skydive and deletes them afterwards, saves and
restores the clipboard, and writes telemetry to a temp folder that is removed at the end. Screen
content never leaves the machine and label text read from the screen is not printed.

    uv run python scripts/demo_tools_test.py            # never triggers the macOS camera prompt
    uv run python scripts/demo_tools_test.py --camera   # also take a real webcam photo (may prompt)
"""

from __future__ import annotations

import argparse
import asyncio
import os
import shutil
import sys
import tempfile
import time
from pathlib import Path

_TEL_DIR = tempfile.mkdtemp(prefix="skydive-demo-tools-")
os.environ["SKYDIVE_TELEMETRY_DIR"] = _TEL_DIR

from PIL import Image, ImageDraw  # noqa: E402

from copilot_skydive import demo_tools, desktop, local_ground, telemetry  # noqa: E402

ROWS: list[tuple[str, str, float | None, str]] = []  # (case, PASS/FAIL/SKIP, ms, note)


def row(case: str, ok: bool | None, ms: float | None, note: str = "") -> None:
    status = "SKIP" if ok is None else ("PASS" if ok else "FAIL")
    ROWS.append((case, status, ms, note))
    print(f"[{status}] {case:44s} {'' if ms is None else f'{ms:8.0f} ms'}  {note}", flush=True)


# ----------------------------------------------------------------------------- clipboard


def clip_save() -> list[dict]:
    from AppKit import NSPasteboard

    saved = []
    for item in NSPasteboard.generalPasteboard().pasteboardItems() or []:
        d = {}
        for t in item.types() or []:
            data = item.dataForType_(t)
            if data is not None:
                d[str(t)] = data
        saved.append(d)
    return saved


def clip_restore(saved: list[dict]) -> None:
    from AppKit import NSPasteboard, NSPasteboardItem

    pb = NSPasteboard.generalPasteboard()
    pb.clearContents()
    items = []
    for d in saved:
        it = NSPasteboardItem.alloc().init()
        for t, data in d.items():
            it.setData_forType_(data, t)
        items.append(it)
    if items:
        pb.writeObjects_(items)


def clip_types() -> list[str]:
    from AppKit import NSPasteboard

    return [str(t) for t in (NSPasteboard.generalPasteboard().types() or [])]


def clip_file_path() -> str | None:
    from AppKit import NSPasteboard
    from Foundation import NSURL

    s = NSPasteboard.generalPasteboard().stringForType_("public.file-url")
    return str(NSURL.URLWithString_(s).path()) if s else None


def clip_png() -> bytes | None:
    from AppKit import NSPasteboard

    d = NSPasteboard.generalPasteboard().dataForType_("public.png")
    return bytes(d) if d is not None else None


def movie_seconds(path: str) -> float:
    import AVFoundation as AV
    import CoreMedia
    from Foundation import NSURL

    asset = AV.AVURLAsset.URLAssetWithURL_options_(NSURL.fileURLWithPath_(path), None)
    return float(CoreMedia.CMTimeGetSeconds(asset.duration()))


# ----------------------------------------------------------------------------- helpers


class Stall:
    """Measures the longest asyncio loop stall while a tool runs (non-blocking check)."""

    def __init__(self) -> None:
        self.max_gap = 0.0
        self._stop = asyncio.Event()

    async def _tick(self) -> None:
        last = time.perf_counter()
        while not self._stop.is_set():
            await asyncio.sleep(0.01)
            now = time.perf_counter()
            self.max_gap = max(self.max_gap, now - last - 0.01)
            last = now

    async def run(self, coro):
        t = asyncio.create_task(self._tick())
        try:
            return await coro
        finally:
            self._stop.set()
            await t


async def call(name: str, args: dict, ctx) -> tuple[dict, float, float]:
    st = Stall()
    t0 = time.perf_counter()
    r = await st.run(demo_tools.run(name, args, ctx))
    return r, (time.perf_counter() - t0) * 1000, st.max_gap * 1000


def png_size(path: str) -> tuple[int, int]:
    with Image.open(path) as im:
        return im.size


def pick_label(geo: desktop.Geometry, im: Image.Image) -> tuple[str, tuple[int, int]] | None:
    """A short OCR label that the local grounder resolves uniquely on the current screen."""
    hi = desktop.last_ocr_image
    if hi is None or hi[1] != geo:
        return None
    k = 1 / geo.scale
    cands = [local_ground.Candidate(c.label, tuple(v * k for v in c.box), c.role)
             for c in local_ground.ocr(hi[0])]
    for c in sorted(cands, key=lambda c: -len(c.label)):
        lab = c.label.strip()
        if not (4 <= len(lab) <= 24) or any(q in lab for q in "\"'“”‘’"):
            continue
        if not any(ch.isalpha() for ch in lab):
            continue
        target = f'"{lab}"'
        m = local_ground.match(target, cands)
        if m is not None:
            return target, m.center
    return None


# ----------------------------------------------------------------------------- cases


async def main(args: argparse.Namespace) -> int:
    telemetry.start("demo_tools_test")
    perms = desktop.permissions()
    print(f"permissions: {perms}  camera={demo_tools.camera_permission()}")
    if not perms["screen_recording"]:
        print("Screen Recording is not granted to the host app; nothing to test.")
        return 1

    jpeg, geo, im = await asyncio.to_thread(desktop.capture_frame)
    front = desktop.frontmost_app()
    ctx = demo_tools.Ctx(geo, im, front["pid"], cancel=asyncio.Event())
    print(f"display {geo.screen_w:.0f}x{geo.screen_h:.0f} pt, picture {geo.img_w}x{geo.img_h}, "
          f"scale {geo.scale:.3f}")

    # 1a. screenshot_region: explicit region
    r, ms, stall = await call("screenshot_region", {"region": [100, 80, 400, 250]}, ctx)
    ok = r["status"] == "ok" and os.path.isfile(r.get("output", ""))
    note = str(r) if not ok else ""
    shot = r.get("output", "")
    if ok:
        w, h = png_size(shot)
        bk = round(w / (400 * geo.scale))  # 1 or 2 (Retina backing scale)
        ok = (bk in (1, 2) and abs(w - 400 * geo.scale * bk) <= 3 * bk
              and abs(h - 250 * geo.scale * bk) <= 3 * bk)
        same = clip_png() == Path(shot).read_bytes()
        ok = ok and same and "public.tiff" in clip_types()
        note = f"{w}x{h}px backing={bk}x clipboard_png={'match' if same else 'MISMATCH'} stall={stall:.0f}ms"
    row("screenshot_region region", ok, ms, note)

    # 1b. whole display
    r, ms, stall = await call("screenshot_region", {}, ctx)
    ok = r["status"] == "ok" and os.path.isfile(r.get("output", ""))
    note = str(r)
    if ok:
        w, h = png_size(r["output"])
        ok = abs(w / h - geo.screen_w / geo.screen_h) < 0.01
        note = f"{w}x{h}px stall={stall:.0f}ms"
    row("screenshot_region whole display", ok, ms, note)

    # 1c. target -> grounding -> element bounds (AX / Vision / center+pad)
    picked = await asyncio.to_thread(pick_label, geo, im)
    if picked is None:
        row("screenshot_region target", None, None, "no unique OCR label on screen")
    else:
        target, (cx, cy) = picked
        t0 = time.perf_counter()
        r = await demo_tools.run("screenshot_region", {"target": target}, ctx)
        ms = (time.perf_counter() - t0) * 1000
        recs = [__import__("json").loads(x) for x in open(telemetry.current().path)]
        span = [x for x in recs if x["name"] == "tool.screenshot_region"][-1]
        ground = [x for x in recs if x["name"] == "ground"][-1]
        box = span.get("box") or [0, 0, 0, 0]
        ok = (r["status"] == "ok" and box[0] - 2 <= cx <= box[2] + 2 and box[1] - 2 <= cy <= box[3] + 2)
        row("screenshot_region target (local label)", ok, ms,
            f"label_len={len(target) - 2} ground={ground.get('source')} {ground['ms']:.0f}ms "
            f"bounds={span.get('how')} box={box[2] - box[0]}x{box[3] - box[1]} {'' if ok else r}")

    # 1d. Vision rectangle bounds on a synthetic chart card
    syn = Image.new("RGB", (1280, 720), (246, 247, 249))
    d = ImageDraw.Draw(syn)
    d.rectangle([300, 150, 900, 550], fill="white", outline=(200, 204, 210), width=2)
    for i, hgt in enumerate([120, 220, 180, 300, 260]):
        d.rectangle([360 + i * 100, 500 - hgt, 420 + i * 100, 500], fill=(66, 133, 244))
    t0 = time.perf_counter()
    b = await asyncio.to_thread(demo_tools.vision_rect, syn, 600, 350)
    ms = (time.perf_counter() - t0) * 1000
    ok = b is not None and all(abs(u - v) <= 12 for u, v in zip(b, (300, 150, 900, 550)))
    row("vision_rect synthetic chart card", ok if b is not None else None, ms,
        f"box={[round(v) for v in b] if b else None} (fallback: center±pad)")

    # 2a. record_screen: 2 s region, loop must stay responsive
    r, ms, stall = await call("record_screen", {"seconds": 2, "region": [0, 0, 640, 360]}, ctx)
    ok = r["status"] == "ok" and os.path.isfile(r.get("output", ""))
    note = str(r)
    if ok:
        dur = movie_seconds(r["output"])
        on_clip = clip_file_path() == r["output"]
        ok = abs(dur - 2) < 0.4 and stall < 100 and on_clip
        note = (f"duration={dur:.2f}s size={os.path.getsize(r['output']) / 1e3:.0f}kB "
                f"overhead={ms - 2000:.0f}ms stall={stall:.0f}ms clipboard_file={'ok' if on_clip else 'MISSING'}")
    row("record_screen 2s region", ok, ms, note)

    # 2b. record_screen: whole display, 3 s (the demo case)
    r, ms, stall = await call("record_screen", {"seconds": 3}, ctx)
    ok = r["status"] == "ok" and os.path.isfile(r.get("output", ""))
    note = str(r)
    if ok:
        dur = movie_seconds(r["output"])
        ok = abs(dur - 3) < 0.4
        note = f"duration={dur:.2f}s size={os.path.getsize(r['output']) / 1e6:.1f}MB overhead={ms - 3000:.0f}ms"
    row("record_screen 3s whole display", ok, ms, note)

    # 2c. record_screen: cancelled by the user after 1 s
    before = set(demo_tools.movies_dir().iterdir())
    cctx = demo_tools.Ctx(geo, im, front["pid"], cancel=asyncio.Event())
    asyncio.get_running_loop().call_later(1.0, cctx.cancel.set)
    t0 = time.perf_counter()
    r = await demo_tools.run("record_screen", {"seconds": 10}, cctx)
    ms = (time.perf_counter() - t0) * 1000
    leftover = set(demo_tools.movies_dir().iterdir()) - before
    ok = r.get("code") == "user.interrupted" and ms < 3000 and not leftover
    row("record_screen cancel after 1s", ok, ms, f"code={r.get('code')} leftover={len(leftover)}")

    # 3. copy_file_to_clipboard
    if shot:
        r, ms, _ = await call("copy_file_to_clipboard", {"path": shot}, ctx)
        ok = r["status"] == "ok" and clip_file_path() == shot
        row("copy_file_to_clipboard png", ok, ms, f"types={[t for t in clip_types() if 'url' in t]}")
    for case, path, code in [("/etc/hosts", "/etc/hosts", "path.not_allowed"),
                             ("hidden file", str(demo_tools.pictures_dir() / ".x" / "a.png"), "path.not_allowed"),
                             ("missing file", str(demo_tools.pictures_dir() / "nope.png"), "file.not_found"),
                             ("relative path", "nope.png", "invalid.args")]:
        r, ms, _ = await call("copy_file_to_clipboard", {"path": path}, ctx)
        row(f"copy_file_to_clipboard rejects {case}", r.get("code") == code, ms, f"code={r.get('code')}")

    # 4. camera_snapshot
    perm = demo_tools.camera_permission()
    if perm == "authorized" or args.camera:
        r, ms, stall = await call("camera_snapshot", {}, ctx)
        ok = r["status"] == "ok" and os.path.isfile(r.get("output", ""))
        note = str(r)
        if ok:
            w, h = png_size(r["output"])
            item = demo_tools.image_item(r["output"])
            ok = item["content"][1]["image_url"].startswith("data:image/jpeg;base64,")
            note = f"{w}x{h} stall={stall:.0f}ms item_b64={len(item['content'][1]['image_url']) / 1e3:.0f}kB"
        row("camera_snapshot (real camera)", ok, ms, note)
    else:
        os.environ["SKYDIVE_CAMERA_PROMPT"] = "0"
        r, ms, _ = await call("camera_snapshot", {}, ctx)
        os.environ.pop("SKYDIVE_CAMERA_PROMPT")
        row("camera_snapshot without permission", r.get("code") == "camera.permission_needed", ms,
            f"camera={perm} code={r.get('code')} (no prompt shown)")
        # same AVFoundation frame pipeline, fed by the screen instead of the camera
        p = str(demo_tools.pictures_dir() / "pipeline-selftest.jpg")
        demo_tools.pictures_dir().mkdir(parents=True, exist_ok=True)
        t0 = time.perf_counter()
        try:
            size = await asyncio.to_thread(demo_tools.grab_frame, p, "screen", 0.3)
            ok, note = os.path.isfile(p) and size[0] > 0, f"{size[0]}x{size[1]}"
            item = demo_tools.image_item(p)
            note += f" item_b64={len(item['content'][1]['image_url']) / 1e3:.0f}kB"
        except Exception as e:  # noqa: BLE001
            ok, note = False, f"{type(e).__name__}: {e}"
        row("camera frame pipeline (screen source)", ok, (time.perf_counter() - t0) * 1000, note)

    # telemetry spans
    names = {__import__("json").loads(x)["name"] for x in open(telemetry.current().path)}
    want = {"tool.screenshot_region", "tool.record_screen", "tool.copy_file_to_clipboard",
            "tool.camera_snapshot"}
    row("telemetry spans tool.*", want <= names, None, f"missing={sorted(want - names)}")
    print("\n" + "\n".join(line for line in telemetry.report([telemetry.current().path]).splitlines()
                           if line.startswith(("tool.", "name", "== spans"))))
    return 0 if all(s != "FAIL" for _, s, _, _ in ROWS) else 1


def run() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--camera", action="store_true",
                    help="take a real webcam photo (shows the macOS camera prompt if undecided)")
    ap.add_argument("--keep", action="store_true", help="keep the created files")
    args = ap.parse_args()

    dirs = [demo_tools.pictures_dir(), demo_tools.movies_dir()]
    existed = {d: d.exists() for d in dirs}
    before = {d: set(d.iterdir()) if d.exists() else set() for d in dirs}
    saved_clip = clip_save()
    try:
        return asyncio.run(main(args))
    finally:
        clip_restore(saved_clip)
        removed = 0
        if not args.keep:
            for d in dirs:
                if d.exists():
                    for p in set(d.iterdir()) - before[d]:
                        shutil.rmtree(p) if p.is_dir() else p.unlink()
                        removed += 1
                    if not existed[d] and not any(d.iterdir()):
                        d.rmdir()
        shutil.rmtree(_TEL_DIR, ignore_errors=True)
        print(f"\ncleanup: removed {removed} file(s), clipboard restored, telemetry dir deleted")


if __name__ == "__main__":
    sys.exit(run())
