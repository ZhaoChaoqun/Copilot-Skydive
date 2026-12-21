#!/usr/bin/env python3
"""Import a raster app icon image (e.g. from Google Stitch) into Copilot Skydive.

Automatically detects the outer squircle bounds, removes the studio background cleanly with
an anti-aliased continuous-curvature squircle alpha mask (zero gray halo), saves the master
transparent 1024x1024 PNG to `assets/brand_icon.png`, and optionally compiles both
`AppIcon.icns` and `Assets.car` (via `xcrun actool`) into a target resources directory.

Usage:
    python scripts/import_brand_icon.py <source_image> [--out-png assets/brand_icon.png] [--assets-dir <dir>] [--icns <out.icns>]
"""

from __future__ import annotations

import argparse
import json
import math
import shutil
import subprocess
import tempfile
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFilter

ICONSET_BASE_SIZES = (16, 32, 128, 256, 512)


def _squircle_polygon(
    cx: float,
    cy: float,
    rx: float,
    ry: float,
    exponent: float = 4.5,
    steps: int = 1024,
) -> list[tuple[float, float]]:
    power = 2.0 / exponent
    pts: list[tuple[float, float]] = []
    for i in range(steps):
        t = (2.0 * math.pi * i) / steps
        ct = math.cos(t)
        st = math.sin(t)
        x = cx + rx * math.copysign(abs(ct) ** power, ct)
        y = cy + ry * math.copysign(abs(st) ** power, st)
        pts.append((x, y))
    return pts


def _detect_squircle_bounds(im: Image.Image) -> tuple[int, int, int, int]:
    """Detect the tight bounding box of a centered squircle icon on a uniform studio backdrop."""
    rgba = im.convert("RGBA")
    arr = np.array(rgba, dtype=np.float32)
    h, w, _ = arr.shape

    # If the input already has meaningful transparency, use alpha bbox directly.
    alpha = arr[:, :, 3]
    if float(alpha.min()) < 240.0:
        ys, xs = np.where(alpha > 12.0)
        if len(xs) > 0 and len(ys) > 0:
            return int(xs.min()), int(ys.min()), int(xs.max()), int(ys.max())

    rgb = arr[:, :, :3]
    # Sample studio backdrop color from an inset border strip (avoids 1-2px JPEG edge artifacts)
    b0 = max(2, min(h, w) // 256)
    b1 = max(b0 + 6, min(h, w) // 64)
    border_samples = np.concatenate(
        [
            rgb[b0:b1, b0 : w - b0].reshape(-1, 3),
            rgb[h - b1 : h - b0, b0 : w - b0].reshape(-1, 3),
            rgb[b0 : h - b0, b0:b1].reshape(-1, 3),
            rgb[b0 : h - b0, w - b1 : w - b0].reshape(-1, 3),
        ],
        axis=0,
    )
    bg_rgb = np.median(border_samples, axis=0)

    # Take median across a narrow center band to suppress single-pixel JPEG noise
    band_y = max(3, h // 40)
    band_x = max(3, w // 40)
    cy = h // 2
    cx = w // 2
    mid_row = np.median(rgb[cy - band_y : cy + band_y + 1, :, :], axis=0)
    mid_col = np.median(rgb[:, cx - band_x : cx + band_x + 1, :], axis=1)

    row_bg_diff = np.linalg.norm(mid_row - bg_rgb, axis=1)
    col_bg_diff = np.linalg.norm(mid_col - bg_rgb, axis=1)
    row_grad = np.linalg.norm(np.diff(mid_row, axis=0), axis=1)
    col_grad = np.linalg.norm(np.diff(mid_col, axis=0), axis=1)

    margin = max(4, min(h, w) // 128)
    search_x = max(16, w // 3)
    search_y = max(16, h // 3)

    def _find_edge(bg_diff: np.ndarray, grad: np.ndarray, limit: int) -> int:
        # Require 2 consecutive pixels meaningfully distinct from studio backdrop
        for idx in range(margin, max(margin + 1, limit - 1)):
            if bg_diff[idx] > 12.0 and bg_diff[idx + 1] > 12.0:
                return idx
        # Fallback to strong gradient after outer margin
        for idx in range(margin, max(margin + 1, limit)):
            if grad[idx] > 6.0:
                return idx
        return 0

    left = _find_edge(row_bg_diff, row_grad, search_x)
    right = (w - 1) - _find_edge(row_bg_diff[::-1], row_grad[::-1], search_x)
    top = _find_edge(col_bg_diff, col_grad, search_y)
    bottom = (h - 1) - _find_edge(col_bg_diff[::-1], col_grad[::-1], search_y)

    # Sanity check: ensure detected box is reasonably large and centered
    if (right - left) < w * 0.45 or (bottom - top) < h * 0.45:
        return 0, 0, w - 1, h - 1
    return left, top, right, bottom


def extract_clean_squircle_icon(source_path: Path, canvas_size: int = 1024, icon_ratio: float = 0.824) -> Image.Image:
    """Extract the squircle icon cleanly onto a transparent 1024x1024 Apple HIG canvas."""
    raw = Image.open(source_path).convert("RGBA")
    left, top, right, bottom = _detect_squircle_bounds(raw)

    # Crop tightly around the detected squircle (inset 2px to eliminate outer JPEG studio fringe)
    bw = right - left + 1
    bh = bottom - top + 1
    inset = max(1, int(round(min(bw, bh) * 0.004)))
    crop_box = (
        max(0, left + inset),
        max(0, top + inset),
        min(raw.width, right + 1 - inset),
        min(raw.height, bottom + 1 - inset),
    )
    cropped = raw.crop(crop_box)

    # Resize to Apple HIG standard icon body ratio (82.4% of 1024 = ~844px) for balanced macOS Dock sizing
    target_body = int(round(canvas_size * icon_ratio))
    body = cropped.resize((target_body, target_body), Image.Resampling.LANCZOS)

    # Build a crisp 4x-supersampled continuous-curvature squircle mask matching the glass contour
    ss = 4
    mask_big = Image.new("L", (target_body * ss, target_body * ss), 0)
    draw = ImageDraw.Draw(mask_big)
    half = (target_body * ss) / 2.0 - 1.5
    poly = _squircle_polygon(half + 1.5, half + 1.5, half, half, exponent=4.65)
    draw.polygon(poly, fill=255)
    mask = mask_big.resize((target_body, target_body), Image.Resampling.LANCZOS)

    # Preserve any existing inner transparency if source was already PNG with alpha
    existing_alpha = body.getchannel("A")
    combined_alpha = Image.fromarray(
        np.minimum(np.array(existing_alpha), np.array(mask)),
        mode="L",
    )
    body.putalpha(combined_alpha)

    # Place centered on transparent 1024x1024 HIG canvas with subtle macOS contact drop shadow
    canvas = Image.new("RGBA", (canvas_size, canvas_size), (0, 0, 0, 0))
    offset = (canvas_size - target_body) // 2

    shadow_alpha = combined_alpha.filter(ImageFilter.GaussianBlur(radius=canvas_size * 0.016))
    shadow_layer = Image.new("RGBA", (target_body, target_body), (14, 28, 48, 0))
    shadow_scaled = Image.fromarray(
        (np.array(shadow_alpha, dtype=np.float32) * 0.24).clip(0, 255).astype(np.uint8),
        mode="L",
    )
    shadow_layer.putalpha(shadow_scaled)
    canvas.alpha_composite(shadow_layer, (offset, offset + int(round(canvas_size * 0.012))))
    canvas.alpha_composite(body, (offset, offset))
    return canvas


def extract_tight_ui_mark(source_path: Path, size: int = 512) -> Image.Image:
    """Extract a tight (edge-to-edge squircle, minimal outer padding) transparent PNG for in-app UI badges."""
    return extract_clean_squircle_icon(source_path, canvas_size=size, icon_ratio=0.95)


def compile_icns_and_assets(
    master_1024: Image.Image,
    out_icns: Path | None = None,
    assets_dir: Path | None = None,
) -> None:
    with tempfile.TemporaryDirectory(prefix="skydive-brand-icon-") as tmp:
        tmp_path = Path(tmp)

        if out_icns is not None:
            iconset = tmp_path / "AppIcon.iconset"
            iconset.mkdir(parents=True, exist_ok=True)
            for base in ICONSET_BASE_SIZES:
                for scale in (1, 2):
                    px = base * scale
                    suffix = "" if scale == 1 else "@2x"
                    resized = master_1024.resize((px, px), Image.Resampling.LANCZOS)
                    resized.save(iconset / f"icon_{base}x{base}{suffix}.png", format="PNG")
            out_icns.parent.mkdir(parents=True, exist_ok=True)
            subprocess.run(
                ["iconutil", "-c", "icns", str(iconset), "-o", str(out_icns)],
                check=True,
            )

        if assets_dir is not None:
            assets_dir.mkdir(parents=True, exist_ok=True)
            xcassets = tmp_path / "BrandAppIcon.xcassets"
            appiconset = xcassets / "AppIcon.appiconset"
            appiconset.mkdir(parents=True, exist_ok=True)

            images_entries = []
            for base in ICONSET_BASE_SIZES:
                for scale in (1, 2):
                    px = base * scale
                    fname = f"icon_{base}x{base}@{scale}x.png"
                    master_1024.resize((px, px), Image.Resampling.LANCZOS).save(
                        appiconset / fname, format="PNG"
                    )
                    images_entries.append(
                        {
                            "filename": fname,
                            "idiom": "mac",
                            "scale": f"{scale}x",
                            "size": f"{base}x{base}",
                        }
                    )

            (xcassets / "Contents.json").write_text(
                json.dumps({"info": {"author": "xcode", "version": 1}}, indent=2),
                encoding="utf-8",
            )
            (appiconset / "Contents.json").write_text(
                json.dumps(
                    {
                        "images": images_entries,
                        "info": {"author": "xcode", "version": 1},
                    },
                    indent=2,
                ),
                encoding="utf-8",
            )

            partial_plist = tmp_path / "partial.plist"
            actool = shutil.which("actool") or "/Applications/Xcode.app/Contents/Developer/usr/bin/actool"
            if Path(actool).exists():
                subprocess.run(
                    [
                        actool,
                        "--compile",
                        str(assets_dir),
                        "--platform",
                        "macosx",
                        "--minimum-deployment-target",
                        "15.0",
                        "--app-icon",
                        "AppIcon",
                        "--output-partial-info-plist",
                        str(partial_plist),
                        str(xcassets),
                    ],
                    check=True,
                    capture_output=True,
                    text=True,
                )


def main() -> int:
    parser = argparse.ArgumentParser(description="Import and compile Copilot Skydive brand icon assets.")
    parser.add_argument("source", type=Path, help="Source icon image path (PNG/JPEG)")
    parser.add_argument("--out-png", type=Path, default=None, help="Output 1024x1024 transparent HIG PNG")
    parser.add_argument("--out-mark-png", type=Path, default=None, help="Output 512x512 tight UI badge PNG")
    parser.add_argument("--icns", type=Path, default=None, help="Optional output AppIcon.icns path")
    parser.add_argument("--assets-dir", type=Path, default=None, help="Optional Resources dir to compile Assets.car")
    args = parser.parse_args()

    master = extract_clean_squircle_icon(args.source, canvas_size=1024)
    if args.out_png:
        args.out_png.parent.mkdir(parents=True, exist_ok=True)
        master.save(args.out_png, format="PNG")
        print(f"Saved clean HIG icon PNG: {args.out_png}")

    if args.out_mark_png:
        mark = extract_tight_ui_mark(args.source, size=512)
        args.out_mark_png.parent.mkdir(parents=True, exist_ok=True)
        mark.save(args.out_mark_png, format="PNG")
        print(f"Saved tight UI badge PNG: {args.out_mark_png}")

    if args.icns or args.assets_dir:
        compile_icns_and_assets(master, out_icns=args.icns, assets_dir=args.assets_dir)
        if args.icns:
            print(f"Compiled ICNS: {args.icns}")
        if args.assets_dir:
            print(f"Compiled Assets.car in: {args.assets_dir}")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
