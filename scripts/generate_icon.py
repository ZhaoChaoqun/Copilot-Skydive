#!/usr/bin/env python3
"""Procedural Apple-HIG-inspired macOS Liquid Glass AppIcon generator for Copilot Skydive.

Generates a 100% original procedural macOS squircle icon at 2048x2048 and LANCZOS-downsamples
to all standard .iconset resolutions before compiling an .icns bundle via `iconutil`.

CLI usage:
    python scripts/generate_icon.py <out.icns> [--preview <preview.png>]
"""

from __future__ import annotations

import argparse
import math
import subprocess
import tempfile
from pathlib import Path

from PIL import Image, ImageChops, ImageDraw, ImageFilter

MASTER_SIZE = 2048
ICONSET_BASE_SIZES = (16, 32, 128, 256, 512)


def _squircle_points(
    cx: float,
    cy: float,
    half_size: float,
    exponent: float = 5.4,
    steps: int = 720,
) -> list[tuple[float, float]]:
    """Return vertices of a smooth superellipse (macOS continuous-curvature squircle)."""
    power = 2.0 / exponent
    pts: list[tuple[float, float]] = []
    for i in range(steps):
        theta = (2.0 * math.pi * i) / steps
        ct = math.cos(theta)
        st = math.sin(theta)
        x = cx + half_size * math.copysign(abs(ct) ** power, ct)
        y = cy + half_size * math.copysign(abs(st) ** power, st)
        pts.append((x, y))
    return pts


def _scallop_points(
    cx: float,
    cy: float,
    base_radius: float,
    lobes: int = 8,
    amplitude: float = 0.056,
    steps: int = 720,
) -> list[tuple[float, float]]:
    """Return vertices of a smooth symmetric multi-lobe scalloped sky-bloom medallion."""
    pts: list[tuple[float, float]] = []
    for i in range(steps):
        theta = (2.0 * math.pi * i) / steps
        # Soft harmonic flattens peak curvature slightly for plush cloud-like petals
        wave = amplitude * math.cos(lobes * theta) - (amplitude * 0.14) * math.cos(2 * lobes * theta)
        r = base_radius * (1.0 + wave)
        pts.append((cx + r * math.cos(theta), cy + r * math.sin(theta)))
    return pts


def _render_background_gradient(size: int) -> Image.Image:
    """Render luminous frosted sky/silver-ice diagonal gradient with overhead glass sheen."""
    grid = 256
    buf = bytearray(grid * grid * 4)
    idx = 0
    inv = 1.0 / (grid - 1)
    for gy in range(grid):
        ny = gy * inv
        for gx in range(grid):
            nx = gx * inv
            t = max(0.0, min(1.0, 0.52 * nx + 0.48 * ny))
            # #EEF4FF (238, 244, 255) -> #D4E4FF (212, 228, 255)
            r = 238.0 + (212.0 - 238.0) * t
            g = 244.0 + (228.0 - 244.0) * t
            b = 255.0

            # Soft overhead frosted glass radial sheen
            dx = (nx - 0.48) * 1.15
            dy = (ny - 0.22) * 1.45
            d2 = dx * dx + dy * dy
            sheen = math.exp(-d2 * 3.2)
            r = min(255.0, r + 15.0 * sheen)
            g = min(255.0, g + 11.0 * sheen)
            b = min(255.0, b + 4.0 * sheen)

            buf[idx] = int(r + 0.5)
            buf[idx + 1] = int(g + 0.5)
            buf[idx + 2] = int(b + 0.5)
            buf[idx + 3] = 255
            idx += 4

    small = Image.frombytes("RGBA", (grid, grid), bytes(buf))
    return small.resize((size, size), Image.Resampling.BICUBIC)


def _render_medallion_gradient(size: int) -> Image.Image:
    """Render frosted periwinkle/sky-blue gradient with subtle inner radial glow."""
    grid = 256
    buf = bytearray(grid * grid * 4)
    idx = 0
    inv = 1.0 / (grid - 1)
    for gy in range(grid):
        ny = gy * inv
        for gx in range(grid):
            nx = gx * inv
            # Concentrate transition inside central medallion region [0.22..0.78]
            u = max(0.0, min(1.0, (nx - 0.22) / 0.56))
            v = max(0.0, min(1.0, (ny - 0.22) / 0.56))
            t = 0.45 * u + 0.55 * v

            # #B8D2FF (184, 210, 255) -> #89B0FA (137, 176, 250)
            r = 184.0 + (137.0 - 184.0) * t
            g = 210.0 + (176.0 - 210.0) * t
            b = 255.0 + (250.0 - 255.0) * t

            # Gentle inner radial glow centered slightly above center
            dx = (nx - 0.50) / 0.25
            dy = (ny - 0.43) / 0.25
            glow = math.exp(-(dx * dx + dy * dy) * 1.6)
            r = min(255.0, r + 24.0 * glow)
            g = min(255.0, g + 20.0 * glow)
            b = min(255.0, b + 10.0 * glow)

            buf[idx] = int(r + 0.5)
            buf[idx + 1] = int(g + 0.5)
            buf[idx + 2] = int(b + 0.5)
            buf[idx + 3] = 240
            idx += 4

    small = Image.frombytes("RGBA", (grid, grid), bytes(buf))
    return small.resize((size, size), Image.Resampling.BICUBIC)


def _make_vertical_alpha_ramp(
    size: int,
    y_top: float,
    y_bot: float,
    top_alpha: int,
    mid_alpha: int,
    bot_alpha: int,
) -> Image.Image:
    """Create a 1px-wide vertical alpha ramp stretched across `size`."""
    col = bytearray(size)
    span = max(1.0, y_bot - y_top)
    for y in range(size):
        t = max(0.0, min(1.0, (y - y_top) / span))
        if t < 0.45:
            k = t / 0.45
            val = top_alpha + (mid_alpha - top_alpha) * k
        else:
            k = (t - 0.45) / 0.55
            val = mid_alpha + (bot_alpha - mid_alpha) * k
        col[y] = max(0, min(255, int(val + 0.5)))
    strip = Image.frombytes("L", (1, size), bytes(col))
    return strip.resize((size, size), Image.Resampling.NEAREST)


def _apply_drop_shadow(
    canvas: Image.Image,
    mask: Image.Image,
    offset_y: int,
    blur_radius: float,
    rgb: tuple[int, int, int],
    opacity: float,
) -> None:
    """Composite a soft tinted drop shadow from `mask` onto `canvas`."""
    size = canvas.width
    shifted = ImageChops.offset(mask, 0, offset_y)
    # Clear wrapped top rows introduced by ImageChops.offset
    if offset_y > 0:
        ImageDraw.Draw(shifted).rectangle([0, 0, size, offset_y], fill=0)
    blurred = shifted.filter(ImageFilter.GaussianBlur(radius=blur_radius))
    alpha = blurred.point(lambda p: int(p * opacity))
    shadow = Image.new("RGBA", (size, size), (*rgb, 0))
    shadow.putalpha(alpha)
    canvas.alpha_composite(shadow)


def _draw_capsule_segment(
    draw: ImageDraw.ImageDraw,
    p0: tuple[float, float],
    p1: tuple[float, float],
    thickness: float,
    color: tuple[int, int, int, int],
) -> None:
    """Draw a smooth round-capped line segment using exact polygon + endcap circles."""
    x0, y0 = p0
    x1, y1 = p1
    dx = x1 - x0
    dy = y1 - y0
    length = math.hypot(dx, dy)
    r = thickness * 0.5
    if length < 1e-6:
        draw.ellipse([x0 - r, y0 - r, x0 + r, y0 + r], fill=color)
        return
    nx = -dy / length * r
    ny = dx / length * r
    poly = [
        (x0 + nx, y0 + ny),
        (x1 + nx, y1 + ny),
        (x1 - nx, y1 - ny),
        (x0 - nx, y0 - ny),
    ]
    draw.polygon(poly, fill=color)
    draw.ellipse([x0 - r, y0 - r, x0 + r, y0 + r], fill=color)
    draw.ellipse([x1 - r, y1 - r, x1 + r, y1 + r], fill=color)


def _draw_rounded_chevron(
    draw: ImageDraw.ImageDraw,
    cx: float,
    apex_y: float,
    span_x: float,
    rise_y: float,
    thickness: float,
    color: tuple[int, int, int, int],
) -> None:
    """Draw a symmetric downward sky-wing / dive-chevron with seamless rounded joints."""
    left = (cx - span_x, apex_y - rise_y)
    apex = (cx, apex_y)
    right = (cx + span_x, apex_y - rise_y)
    _draw_capsule_segment(draw, left, apex, thickness, color)
    _draw_capsule_segment(draw, apex, right, thickness, color)


def _render_master_icon(size: int = MASTER_SIZE) -> Image.Image:
    """Render the full Liquid Glass Copilot Skydive icon at `size` x `size`."""
    canvas = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    cx = size * 0.5
    cy = size * 0.5

    # 1. macOS standard squircle mask (~82% of canvas)
    half = size * 0.41
    squircle_pts = _squircle_points(cx, cy, half, exponent=5.4, steps=720)
    squircle_mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(squircle_mask).polygon(squircle_pts, fill=255)

    # Dual-layer soft outer shadow (ambient + key) beneath the squircle tile
    _apply_drop_shadow(
        canvas,
        squircle_mask,
        offset_y=int(round(size * 0.015)),
        blur_radius=size * 0.021,
        rgb=(18, 34, 68),
        opacity=0.26,
    )
    _apply_drop_shadow(
        canvas,
        squircle_mask,
        offset_y=int(round(size * 0.005)),
        blur_radius=size * 0.008,
        rgb=(18, 34, 68),
        opacity=0.14,
    )

    # 2. Luminous frosted sky/silver-ice gradient background
    bg_grad = _render_background_gradient(size)
    tile = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    tile.paste(bg_grad, (0, 0), squircle_mask)
    canvas.alpha_composite(tile)

    # Specular top-edge inner glass rim highlight + subtle outer definition hairline
    inner_pts = _squircle_points(cx, cy, half - size * 0.0055, exponent=5.4, steps=720)
    inner_mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(inner_mask).polygon(inner_pts, fill=255)
    rim_mask = ImageChops.subtract(squircle_mask, inner_mask)

    top_ramp = _make_vertical_alpha_ramp(
        size,
        y_top=cy - half,
        y_bot=cy + half,
        top_alpha=235,
        mid_alpha=95,
        bot_alpha=35,
    )
    top_rim = Image.new("RGBA", (size, size), (255, 255, 255, 0))
    top_rim.putalpha(ImageChops.multiply(rim_mask, top_ramp))
    canvas.alpha_composite(top_rim)

    # Subtle bottom-edge refraction rim + crisp hairline border so icon holds on light & dark Dock
    hair_pts = _squircle_points(cx, cy, half - size * 0.0018, exponent=5.4, steps=720)
    hair_inner = Image.new("L", (size, size), 0)
    ImageDraw.Draw(hair_inner).polygon(hair_pts, fill=255)
    hair_mask = ImageChops.subtract(squircle_mask, hair_inner)
    hair_layer = Image.new("RGBA", (size, size), (108, 142, 200, 0))
    hair_layer.putalpha(hair_mask.point(lambda p: int(p * 0.30)))
    canvas.alpha_composite(hair_layer)

    # 3. Centered soft translucent 8-lobe scalloped cloud / sky-bloom medallion
    bloom_r = size * 0.272
    bloom_pts = _scallop_points(cx, cy, bloom_r, lobes=8, amplitude=0.056, steps=720)
    bloom_mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(bloom_mask).polygon(bloom_pts, fill=255)

    # Gentle elevation shadow beneath medallion
    _apply_drop_shadow(
        canvas,
        bloom_mask,
        offset_y=int(round(size * 0.011)),
        blur_radius=size * 0.019,
        rgb=(48, 86, 165),
        opacity=0.25,
    )

    bloom_grad = _render_medallion_gradient(size)
    medallion = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    medallion.paste(bloom_grad, (0, 0), bloom_mask)
    canvas.alpha_composite(medallion)

    # Delicate glass specular highlight along the top scalloped rim
    bloom_inner_pts = _scallop_points(
        cx, cy, bloom_r - size * 0.0042, lobes=8, amplitude=0.056, steps=720
    )
    bloom_inner_mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(bloom_inner_mask).polygon(bloom_inner_pts, fill=255)
    bloom_rim_mask = ImageChops.subtract(bloom_mask, bloom_inner_mask)
    bloom_ramp = _make_vertical_alpha_ramp(
        size,
        y_top=cy - bloom_r * 1.08,
        y_bot=cy + bloom_r * 1.08,
        top_alpha=200,
        mid_alpha=75,
        bot_alpha=20,
    )
    bloom_rim = Image.new("RGBA", (size, size), (255, 255, 255, 0))
    bloom_rim.putalpha(ImageChops.multiply(bloom_rim_mask, bloom_ramp))
    canvas.alpha_composite(bloom_rim)

    # 4. Centered minimalist deep-midnight (#141D2E) downward sky-wing / dive-chevron mark
    mark_layer = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    mark_draw = ImageDraw.Draw(mark_layer)
    midnight = (20, 29, 46, 255)
    accent_midnight = (20, 29, 46, 212)

    # Slight upward visual centering adjustment (-0.008 * size)
    v_shift = -size * 0.008

    # Primary downward sky-wing chevron
    _draw_rounded_chevron(
        mark_draw,
        cx=cx,
        apex_y=cy + size * 0.104 + v_shift,
        span_x=size * 0.122,
        rise_y=size * 0.106,
        thickness=size * 0.055,
        color=midnight,
    )

    # Upper air-stream echo chevron (evokes aerodynamic skydive glide)
    _draw_rounded_chevron(
        mark_draw,
        cx=cx,
        apex_y=cy - size * 0.028 + v_shift,
        span_x=size * 0.068,
        rise_y=size * 0.059,
        thickness=size * 0.037,
        color=accent_midnight,
    )

    # Subtle engraved shadow behind the sky-wing mark for crisp tactile contrast
    mark_alpha = mark_layer.getchannel("A")
    _apply_drop_shadow(
        canvas,
        mark_alpha,
        offset_y=int(round(size * 0.005)),
        blur_radius=size * 0.007,
        rgb=(255, 255, 255),
        opacity=0.28,
    )
    canvas.alpha_composite(mark_layer)

    return canvas


def generate_app_icon_image(size: int = 1024) -> Image.Image:
    """Generate the Copilot Skydive app icon at `size` x `size` RGBA.

    Renders at 2048x2048 (or `size` if larger) and LANCZOS-downsamples for crisp anti-aliasing.
    """
    if size <= 0:
        raise ValueError(f"Icon size must be positive, got {size}")
    render_size = MASTER_SIZE if size <= MASTER_SIZE else size
    master = _render_master_icon(render_size)
    if render_size == size:
        return master
    return master.resize((size, size), Image.Resampling.LANCZOS)


def build_icns(
    out_icns_path: str | Path,
    preview_png: str | Path | None = None,
) -> Path:
    """Render all macOS .iconset sizes and compile them into an `.icns` file via `iconutil`."""
    out_path = Path(out_icns_path)
    out_path.parent.mkdir(parents=True, exist_ok=True)

    master = _render_master_icon(MASTER_SIZE)

    with tempfile.TemporaryDirectory(prefix="skydive_iconset_") as tmp:
        iconset_dir = Path(tmp) / "AppIcon.iconset"
        iconset_dir.mkdir(parents=True, exist_ok=True)

        for base in ICONSET_BASE_SIZES:
            master.resize((base, base), Image.Resampling.LANCZOS).save(
                iconset_dir / f"icon_{base}x{base}.png",
                format="PNG",
            )
            retina = base * 2
            master.resize((retina, retina), Image.Resampling.LANCZOS).save(
                iconset_dir / f"icon_{base}x{base}@2x.png",
                format="PNG",
            )

        subprocess.run(
            ["iconutil", "-c", "icns", str(iconset_dir), "-o", str(out_path)],
            check=True,
        )

    if preview_png is not None:
        preview_path = Path(preview_png)
        preview_path.parent.mkdir(parents=True, exist_ok=True)
        master.resize((1024, 1024), Image.Resampling.LANCZOS).save(
            preview_path,
            format="PNG",
        )

    return out_path


def _parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Generate original Liquid Glass macOS AppIcon.icns for Copilot Skydive."
    )
    parser.add_argument("out_icns", type=Path, help="Output .icns file path")
    parser.add_argument(
        "--preview",
        type=Path,
        default=None,
        help="Optional path to save a 1024x1024 PNG preview",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = _parse_args(argv)
    out = build_icns(args.out_icns, preview_png=args.preview)
    print(f"Generated {out}")
    if args.preview:
        print(f"Saved preview {args.preview}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
