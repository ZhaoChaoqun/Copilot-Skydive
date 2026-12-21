#!/usr/bin/env python3
"""Procedural Apple-HIG-inspired macOS 26/27 Liquid Glass AppIcon generator for Copilot Skydive.

Generates a 100% original macOS Liquid Glass icon featuring:
  - Continuous-curvature squircle with a multi-stop glacial sky-blue / frosted silver-white
    ambient mesh gradient backdrop (airy top-left sky glow + soft bottom-right cyan/azure radiance).
  - Central translucent optical glass medallion / lens ring with a realistic top-left specular
    crescent rim and subtle refracted inner cyan-blue caustic halo.
  - Slightly-tilted 3D sculptural pure-white / pearl desktop pointer cursor centered over the
    glass lens with multi-pass drop shadow and crisp inner bevel highlight.

Outputs:
  - Full-resolution `.icns` bundle (16..512pt @1x/@2x) compiled via `iconutil`.
  - Optional 1024x1024 PNG preview via `--preview <png>`.
  - Optional macOS Asset Catalog (`Assets.car` + `AppIcon.icns`) via `--assets-dir <dir>`:
    compiles a native macOS 26/27 layered `.icon` bundle (IconImageStack / IconGroup with Light,
    Dark & Tinted Liquid Glass support) via `xcrun actool`, falling back seamlessly to an
    `AppIcon.xcassets` asset catalog if `.icon` compilation is unavailable.

CLI usage:
    python scripts/generate_icon.py <out.icns> [--preview <preview.png>] [--assets-dir <dir>]
"""

from __future__ import annotations

import argparse
import json
import math
import shutil
import subprocess
import tempfile
from pathlib import Path

from PIL import Image, ImageChops, ImageDraw, ImageFilter

MASTER_SIZE = 2048
ICON_SPACE = 1024.0
ICONSET_BASE_SIZES = (16, 32, 128, 256, 512)

# Sculptural desktop pointer cursor specification in local upright 1024-space (before rotation)
CURSOR_TILT_DEG = -22.5
CURSOR_OPTICAL_SHIFT = (-12.0, 8.0)  # Centers visual mass cleanly inside the circular lens
CURSOR_LOCAL_VERTICES: list[tuple[float, float]] = [
    (0.0, -248.0),    # P0: Tip
    (-166.0, 82.0),   # P1: Left outer wing
    (-52.0, 44.0),    # P2: Left inner shoulder
    (-40.0, 206.0),   # P3: Left stem base
    (40.0, 206.0),    # P4: Right stem base
    (52.0, 44.0),     # P5: Right inner shoulder
    (166.0, 82.0),    # P6: Right outer wing
]
CURSOR_CORNER_RADII: list[float] = [20.0, 22.0, 16.0, 19.0, 19.0, 16.0, 22.0]


# ---------------------------------------------------------------------------
# Shared geometry helpers (used by both 2048px PIL renderer & .icon SVG layers)
# ---------------------------------------------------------------------------


def _squircle_points(
    cx: float,
    cy: float,
    half_size: float,
    exponent: float = 5.2,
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


def _transform_point(
    x: float,
    y: float,
    angle_deg: float,
    cx: float,
    cy: float,
    scale: float = 1.0,
) -> tuple[float, float]:
    """Rotate `(x, y)` by `angle_deg` (screen coords, CCW negative), scale, and translate."""
    rad = math.radians(angle_deg)
    ca = math.cos(rad)
    sa = math.sin(rad)
    rx = (x * ca - y * sa) * scale + cx
    ry = (x * sa + y * ca) * scale + cy
    return (rx, ry)


def _compute_fillet_geometry(
    vertices: list[tuple[float, float]],
    radii: list[float],
) -> list[tuple[tuple[float, float], tuple[float, float], tuple[float, float], float, int]]:
    """Compute circular fillet tangent points, arc center, radius, and sweep for each vertex.

    Returns list of `(t_in, t_out, center, radius, sweep_flag)` where `sweep_flag` is 1 for
    clockwise in screen coordinates (+Y down) and 0 for counter-clockwise.
    """
    n = len(vertices)
    fillets = []
    for i in range(n):
        p_prev = vertices[(i - 1) % n]
        p_curr = vertices[i]
        p_next = vertices[(i + 1) % n]
        r = radii[i]

        v1x, v1y = p_prev[0] - p_curr[0], p_prev[1] - p_curr[1]
        v2x, v2y = p_next[0] - p_curr[0], p_next[1] - p_curr[1]
        len1 = math.hypot(v1x, v1y)
        len2 = math.hypot(v2x, v2y)
        if len1 < 1e-6 or len2 < 1e-6 or r <= 0.0:
            fillets.append((p_curr, p_curr, p_curr, 0.0, 1))
            continue

        u1x, u1y = v1x / len1, v1y / len1
        u2x, u2y = v2x / len2, v2y / len2
        dot = max(-1.0, min(1.0, u1x * u2x + u1y * u2y))
        angle = math.acos(dot)
        half_angle = angle * 0.5
        tan_half = math.tan(half_angle)
        if tan_half < 1e-6:
            fillets.append((p_curr, p_curr, p_curr, 0.0, 1))
            continue

        dist = r / tan_half
        max_dist = min(len1, len2) * 0.45
        if dist > max_dist:
            dist = max_dist
            r = dist * tan_half

        t_in = (p_curr[0] + u1x * dist, p_curr[1] + u1y * dist)
        t_out = (p_curr[0] + u2x * dist, p_curr[1] + u2y * dist)

        # Bisector points toward arc center
        bx, by = u1x + u2x, u1y + u2y
        b_len = math.hypot(bx, by)
        sin_half = math.sin(half_angle)
        c_dist = r / max(1e-6, sin_half)
        center = (p_curr[0] + (bx / b_len) * c_dist, p_curr[1] + (by / b_len) * c_dist)

        # Determine SVG sweep direction from cross product of incoming travel dir & outgoing dir
        # Incoming direction: p_prev -> p_curr = (-u1x, -u1y); outgoing: p_curr -> p_next = (u2x, u2y)
        cross = (-u1x) * u2y - (-u1y) * u2x
        sweep = 1 if cross > 0 else 0
        fillets.append((t_in, t_out, center, r, sweep))
    return fillets


def _filleted_polygon_points(
    vertices: list[tuple[float, float]],
    radii: list[float],
    arc_segments: int = 18,
) -> list[tuple[float, float]]:
    """Sample a smoothly filleted closed polygon into dense `(x, y)` points for PIL drawing."""
    fillets = _compute_fillet_geometry(vertices, radii)
    pts: list[tuple[float, float]] = []
    for t_in, t_out, center, r, sweep in fillets:
        if r <= 1e-4:
            pts.append(t_in)
            continue
        a0 = math.atan2(t_in[1] - center[1], t_in[0] - center[0])
        a1 = math.atan2(t_out[1] - center[1], t_out[0] - center[0])
        delta = a1 - a0
        if sweep == 1:
            while delta <= 0:
                delta += 2.0 * math.pi
        else:
            while delta >= 0:
                delta -= 2.0 * math.pi
        for s in range(arc_segments + 1):
            a = a0 + delta * (s / arc_segments)
            pts.append((center[0] + r * math.cos(a), center[1] + r * math.sin(a)))
    return pts


def _filleted_svg_path(
    vertices: list[tuple[float, float]],
    radii: list[float],
) -> str:
    """Build an exact SVG `<path d="...">` string with circular arc fillets."""
    fillets = _compute_fillet_geometry(vertices, radii)
    parts: list[str] = []
    for idx, (t_in, t_out, _center, r, sweep) in enumerate(fillets):
        cmd = "M" if idx == 0 else "L"
        parts.append(f"{cmd} {t_in[0]:.2f} {t_in[1]:.2f}")
        if r > 1e-4:
            parts.append(f"A {r:.2f} {r:.2f} 0 0 {sweep} {t_out[0]:.2f} {t_out[1]:.2f}")
    parts.append("Z")
    return " ".join(parts)


def _cursor_world_vertices(
    cx: float,
    cy: float,
    scale: float,
) -> tuple[list[tuple[float, float]], list[float]]:
    """Return rotated, scaled, and optically centered cursor polygon vertices & fillet radii."""
    ocx = cx + CURSOR_OPTICAL_SHIFT[0] * scale
    ocy = cy + CURSOR_OPTICAL_SHIFT[1] * scale
    verts = [
        _transform_point(vx, vy, CURSOR_TILT_DEG, ocx, ocy, scale=scale)
        for vx, vy in CURSOR_LOCAL_VERTICES
    ]
    radii = [r * scale for r in CURSOR_CORNER_RADII]
    return verts, radii


def _cursor_spine_endpoints(
    cx: float,
    cy: float,
    scale: float,
) -> tuple[tuple[float, float], tuple[float, float]]:
    """Return the top tip and stem-base midpoint along the cursor's central 3D ridge."""
    ocx = cx + CURSOR_OPTICAL_SHIFT[0] * scale
    ocy = cy + CURSOR_OPTICAL_SHIFT[1] * scale
    tip = _transform_point(0.0, -248.0, CURSOR_TILT_DEG, ocx, ocy, scale=scale)
    base = _transform_point(0.0, 206.0, CURSOR_TILT_DEG, ocx, ocy, scale=scale)
    return tip, base


# ---------------------------------------------------------------------------
# PIL 2048x2048 procedural Liquid Glass renderer
# ---------------------------------------------------------------------------


def _render_mesh_backdrop(size: int) -> Image.Image:
    """Render luminous multi-stop glacial sky-blue / frosted silver-white ambient mesh gradient."""
    grid = 256
    buf = bytearray(grid * grid * 4)
    idx = 0
    inv = 1.0 / (grid - 1)
    for gy in range(grid):
        ny = gy * inv
        for gx in range(grid):
            nx = gx * inv

            # Base diagonal glacial sweep: frosted pearl-sky -> icy sky-blue -> soft azure
            t = max(0.0, min(1.0, 0.46 * nx + 0.54 * ny))
            # Multi-stop curve (smoothstep blend for calm Apple-HIG luminosity)
            s = t * t * (3.0 - 2.0 * t)
            r = 243.0 + (186.0 - 243.0) * s
            g = 249.0 + (223.0 - 249.0) * s
            b = 255.0 + (254.0 - 255.0) * s

            # Airy frosted sky / pearl-white ambient glow from top-left
            dx_tl = (nx - 0.20) * 1.30
            dy_tl = (ny - 0.16) * 1.35
            tl_glow = math.exp(-(dx_tl * dx_tl + dy_tl * dy_tl) * 2.5)
            r += (255.0 - r) * (0.72 * tl_glow)
            g += (255.0 - g) * (0.68 * tl_glow)
            b += (255.0 - b) * (0.55 * tl_glow)

            # Subtle soft cyan/azure atmospheric radiance from bottom-right
            dx_br = (nx - 0.80) * 1.35
            dy_br = (ny - 0.82) * 1.35
            br_glow = math.exp(-(dx_br * dx_br + dy_br * dy_br) * 2.6)
            r += (88.0 - r) * (0.34 * br_glow)
            g += (196.0 - g) * (0.36 * br_glow)
            b += (255.0 - b) * (0.40 * br_glow)

            # Delicate cool ice-periwinkle depth at lower-left corner for subtle mesh balance
            dx_bl = (nx - 0.16) * 1.50
            dy_bl = (ny - 0.86) * 1.50
            bl_glow = math.exp(-(dx_bl * dx_bl + dy_bl * dy_bl) * 3.0)
            r += (168.0 - r) * (0.20 * bl_glow)
            g += (208.0 - g) * (0.18 * bl_glow)
            b += (252.0 - b) * (0.18 * bl_glow)

            buf[idx] = max(0, min(255, int(r + 0.5)))
            buf[idx + 1] = max(0, min(255, int(g + 0.5)))
            buf[idx + 2] = max(0, min(255, int(b + 0.5)))
            buf[idx + 3] = 255
            idx += 4

    small = Image.frombytes("RGBA", (grid, grid), bytes(buf))
    return small.resize((size, size), Image.Resampling.BICUBIC)


def _render_glass_lens_fill(size: int, cx_norm: float = 0.5, cy_norm: float = 0.5, r_norm: float = 0.258) -> Image.Image:
    """Render translucent optical glass medallion with refracted cyan-blue caustic halo."""
    grid = 256
    buf = bytearray(grid * grid * 4)
    idx = 0
    inv = 1.0 / (grid - 1)
    for gy in range(grid):
        ny = gy * inv
        for gx in range(grid):
            nx = gx * inv
            dx = (nx - cx_norm) / r_norm
            dy = (ny - cy_norm) / r_norm
            rad = math.hypot(dx, dy)

            # Diagonal translucent optical depth across the lens disc
            diag = max(0.0, min(1.0, 0.5 + 0.34 * dx + 0.36 * dy))
            # Frosted crystalline white-ice top-left -> luminous sky-cyan bottom-right
            r = 236.0 + (122.0 - 236.0) * diag
            g = 247.0 + (196.0 - 247.0) * diag
            b = 255.0 + (252.0 - 255.0) * diag

            # Refracted inner cyan-blue caustic crescent concentrated near lower-right interior
            caustic_ring = math.exp(-((rad - 0.78) / 0.22) ** 2)
            br_dir = max(0.0, (0.65 * dx + 0.76 * dy) / max(0.001, rad))
            caustic = caustic_ring * (0.28 + 0.72 * (br_dir ** 1.4))
            r += (42.0 - r) * (0.48 * caustic)
            g += (186.0 - g) * (0.44 * caustic)
            b += (252.0 - b) * (0.50 * caustic)

            # Subtle overhead frosted optical dome highlight near top-left interior
            hx = (dx + 0.34) * 1.35
            hy = (dy + 0.38) * 1.35
            dome_hl = math.exp(-(hx * hx + hy * hy) * 1.9)
            r += (255.0 - r) * (0.58 * dome_hl)
            g += (255.0 - g) * (0.55 * dome_hl)
            b += (255.0 - b) * (0.45 * dome_hl)

            # Glass opacity is slightly more translucent in center, denser near curved refractive edge
            alpha = 158.0 + 58.0 * min(1.0, rad ** 1.6) + 22.0 * caustic

            buf[idx] = max(0, min(255, int(r + 0.5)))
            buf[idx + 1] = max(0, min(255, int(g + 0.5)))
            buf[idx + 2] = max(0, min(255, int(b + 0.5)))
            buf[idx + 3] = max(0, min(255, int(alpha + 0.5)))
            idx += 4

    small = Image.frombytes("RGBA", (grid, grid), bytes(buf))
    return small.resize((size, size), Image.Resampling.BICUBIC)


def _render_directional_rim(
    size: int,
    rim_mask: Image.Image,
    cx: float,
    cy: float,
    light_angle_deg: float,
    rgb: tuple[int, int, int],
    max_alpha: int,
    min_alpha: int = 0,
    sharpness: float = 2.0,
) -> Image.Image:
    """Modulate a ring/rim mask by angular alignment to `light_angle_deg` for realistic speculars."""
    grid = 256
    buf = bytearray(grid * grid)
    lx = math.cos(math.radians(light_angle_deg))
    ly = math.sin(math.radians(light_angle_deg))
    cx_g = (cx / size) * (grid - 1)
    cy_g = (cy / size) * (grid - 1)
    idx = 0
    for gy in range(grid):
        dy = gy - cy_g
        for gx in range(grid):
            dx = gx - cx_g
            d = math.hypot(dx, dy)
            if d < 1e-4:
                val = min_alpha
            else:
                align = max(0.0, (dx / d) * lx + (dy / d) * ly)
                k = align ** sharpness
                val = int(min_alpha + (max_alpha - min_alpha) * k + 0.5)
            buf[idx] = max(0, min(255, val))
            idx += 1

    weight = Image.frombytes("L", (grid, grid), bytes(buf)).resize(
        (size, size), Image.Resampling.BICUBIC
    )
    layer = Image.new("RGBA", (size, size), (*rgb, 0))
    layer.putalpha(ImageChops.multiply(rim_mask, weight))
    return layer


def _apply_drop_shadow(
    canvas: Image.Image,
    mask: Image.Image,
    offset_x: int,
    offset_y: int,
    blur_radius: float,
    rgb: tuple[int, int, int],
    opacity: float,
) -> None:
    """Composite a soft tinted drop shadow from `mask` onto `canvas`."""
    size = canvas.width
    shifted = ImageChops.offset(mask, offset_x, offset_y)
    draw_s = ImageDraw.Draw(shifted)
    if offset_y > 0:
        draw_s.rectangle([0, 0, size, offset_y], fill=0)
    elif offset_y < 0:
        draw_s.rectangle([0, size + offset_y, size, size], fill=0)
    if offset_x > 0:
        draw_s.rectangle([0, 0, offset_x, size], fill=0)
    elif offset_x < 0:
        draw_s.rectangle([size + offset_x, 0, size, size], fill=0)
    blurred = shifted.filter(ImageFilter.GaussianBlur(radius=blur_radius))
    alpha = blurred.point(lambda p: int(p * opacity))
    shadow = Image.new("RGBA", (size, size), (*rgb, 0))
    shadow.putalpha(alpha)
    canvas.alpha_composite(shadow)


def _render_sculptural_cursor(size: int, cx: float, cy: float, scale: float) -> Image.Image:
    """Render the 3D sculptural pure-white/pearl pointer cursor with bevels & faceted shading."""
    verts, radii = _cursor_world_vertices(cx, cy, scale)
    outline_pts = _filleted_polygon_points(verts, radii, arc_segments=22)

    cursor_mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(cursor_mask).polygon(outline_pts, fill=255)

    # Render two-facet 3D pearl surface divided cleanly down the central sculptural ridge
    tip, base = _cursor_spine_endpoints(cx, cy, scale)
    sx = base[0] - tip[0]
    sy = base[1] - tip[1]
    s_len = max(1e-6, math.hypot(sx, sy))
    # Unit tangent along spine (tip -> base) and outward normal pointing toward right facet
    tx, ty = sx / s_len, sy / s_len
    nx_r, ny_r = ty, -tx  # In screen coords (+Y down), (ty, -tx) points toward right wing

    grid = 256
    buf = bytearray(grid * grid * 4)
    idx = 0
    inv = 1.0 / (grid - 1)
    tip_n = (tip[0] / size, tip[1] / size)
    span_n = s_len / size
    idx = 0
    for gy in range(grid):
        py = gy * inv
        for gx in range(grid):
            px = gx * inv
            dx = px - tip_n[0]
            dy = py - tip_n[1]
            # Signed distance across the sculptural center ridge (positive = right shaded facet)
            side = (dx * nx_r + dy * ny_r) / max(1e-5, span_n)
            along = max(0.0, min(1.0, (dx * tx + dy * ty) / max(1e-5, span_n)))

            # Smooth sub-pixel ridge transition (crisp yet silky machined pearl crest)
            facet_t = 1.0 / (1.0 + math.exp(-side * 42.0))

            # Lit left facet: pure radiant pearl-white (#FFFFFF -> #F4F8FF)
            lr = 255.0 - 9.0 * along
            lg = 255.0 - 5.0 * along
            lb = 255.0

            # Shaded right facet: sculptural cool pearl-silver (#E8F1FD -> #CFE0F7)
            rr = 236.0 - 24.0 * along + 10.0 * max(0.0, side)
            rg = 244.0 - 17.0 * along + 9.0 * max(0.0, side)
            rb = 254.0 - 5.0 * along

            r = lr + (rr - lr) * facet_t
            g = lg + (rg - lg) * facet_t
            b = lb + (rb - lb) * facet_t

            # Subtle specular crest sheen hugging the spine ridge itself
            ridge_glow = math.exp(-((side / 0.045) ** 2)) * (1.0 - 0.35 * along)
            r += (255.0 - r) * (0.45 * ridge_glow)
            g += (255.0 - g) * (0.45 * ridge_glow)
            b += (255.0 - b) * (0.35 * ridge_glow)

            buf[idx] = max(0, min(255, int(r + 0.5)))
            buf[idx + 1] = max(0, min(255, int(g + 0.5)))
            buf[idx + 2] = max(0, min(255, int(b + 0.5)))
            buf[idx + 3] = 255
            idx += 4

    surface = Image.frombytes("RGBA", (grid, grid), bytes(buf)).resize(
        (size, size), Image.Resampling.BICUBIC
    )
    cursor_layer = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    cursor_layer.paste(surface, (0, 0), cursor_mask)

    # Crisp metallic-white inner bevel highlight along top-left profile
    bevel_shift = max(2, int(round(size * 0.0042)))
    shifted_tl = ImageChops.offset(cursor_mask, bevel_shift, bevel_shift)
    ImageDraw.Draw(shifted_tl).rectangle([0, 0, size, bevel_shift], fill=0)
    ImageDraw.Draw(shifted_tl).rectangle([0, 0, bevel_shift, size], fill=0)
    top_bevel_mask = ImageChops.subtract(cursor_mask, shifted_tl).filter(
        ImageFilter.GaussianBlur(radius=size * 0.0014)
    )
    top_bevel_mask = ImageChops.multiply(top_bevel_mask, cursor_mask)
    top_bevel = Image.new("RGBA", (size, size), (255, 255, 255, 0))
    top_bevel.putalpha(top_bevel_mask.point(lambda p: int(p * 0.92)))
    cursor_layer.alpha_composite(top_bevel)

    # Delicate cool-azure bottom-right inner rim reflection (ambient glass bounce)
    shifted_br = ImageChops.offset(cursor_mask, -bevel_shift, -bevel_shift)
    ImageDraw.Draw(shifted_br).rectangle([0, size - bevel_shift, size, size], fill=0)
    ImageDraw.Draw(shifted_br).rectangle([size - bevel_shift, 0, size, size], fill=0)
    bot_bevel_mask = ImageChops.subtract(cursor_mask, shifted_br).filter(
        ImageFilter.GaussianBlur(radius=size * 0.0018)
    )
    bot_bevel_mask = ImageChops.multiply(bot_bevel_mask, cursor_mask)
    bot_bevel = Image.new("RGBA", (size, size), (140, 192, 245, 0))
    bot_bevel.putalpha(bot_bevel_mask.point(lambda p: int(p * 0.42)))
    cursor_layer.alpha_composite(bot_bevel)

    return cursor_layer


def _render_master_icon(size: int = MASTER_SIZE) -> Image.Image:
    """Render the full macOS 26/27 Liquid Glass Copilot Skydive icon at `size` x `size`."""
    canvas = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    cx = size * 0.5
    cy = size * 0.5

    # 1. macOS standard continuous-curvature squircle (~82% of canvas)
    half = size * 0.41
    squircle_pts = _squircle_points(cx, cy, half, exponent=5.2, steps=720)
    squircle_mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(squircle_mask).polygon(squircle_pts, fill=255)

    # Dual-layer soft ambient + key elevation shadow beneath the squircle tile
    _apply_drop_shadow(
        canvas,
        squircle_mask,
        offset_x=0,
        offset_y=int(round(size * 0.016)),
        blur_radius=size * 0.022,
        rgb=(16, 42, 82),
        opacity=0.25,
    )
    _apply_drop_shadow(
        canvas,
        squircle_mask,
        offset_x=0,
        offset_y=int(round(size * 0.005)),
        blur_radius=size * 0.008,
        rgb=(14, 38, 76),
        opacity=0.14,
    )

    # 2. Luminous glacial sky-blue / frosted silver-white ambient mesh gradient backdrop
    backdrop = _render_mesh_backdrop(size)
    tile = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    tile.paste(backdrop, (0, 0), squircle_mask)
    canvas.alpha_composite(tile)

    # Outer Liquid Glass squircle specular edge rim (bright top-left, subtle cyan bottom-right)
    inner_sq_pts = _squircle_points(cx, cy, half - size * 0.0062, exponent=5.2, steps=720)
    inner_sq_mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(inner_sq_mask).polygon(inner_sq_pts, fill=255)
    sq_rim_mask = ImageChops.subtract(squircle_mask, inner_sq_mask)

    canvas.alpha_composite(
        _render_directional_rim(
            size, sq_rim_mask, cx, cy, light_angle_deg=-135.0,
            rgb=(255, 255, 255), max_alpha=245, min_alpha=45, sharpness=1.6,
        )
    )
    canvas.alpha_composite(
        _render_directional_rim(
            size, sq_rim_mask, cx, cy, light_angle_deg=45.0,
            rgb=(110, 206, 255), max_alpha=115, min_alpha=0, sharpness=2.2,
        )
    )

    # Crisp outer hairline so the luminous tile holds definition on both Light and Dark Docks
    hair_pts = _squircle_points(cx, cy, half - size * 0.0018, exponent=5.2, steps=720)
    hair_inner = Image.new("L", (size, size), 0)
    ImageDraw.Draw(hair_inner).polygon(hair_pts, fill=255)
    hair_mask = ImageChops.subtract(squircle_mask, hair_inner)
    hair_layer = Image.new("RGBA", (size, size), (82, 134, 198, 0))
    hair_layer.putalpha(hair_mask.point(lambda p: int(p * 0.28)))
    canvas.alpha_composite(hair_layer)

    # 3. Central translucent optical glass medallion / lens ring
    lens_r = size * 0.258
    lens_bbox = [cx - lens_r, cy - lens_r, cx + lens_r, cy + lens_r]
    lens_mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(lens_mask).ellipse(lens_bbox, fill=255)

    # Subtle refracted cyan-blue outer caustic halo beneath the glass lens
    _apply_drop_shadow(
        canvas,
        lens_mask,
        offset_x=int(round(size * 0.009)),
        offset_y=int(round(size * 0.015)),
        blur_radius=size * 0.032,
        rgb=(24, 148, 232),
        opacity=0.28,
    )
    # Soft elevation shadow beneath lens disc
    _apply_drop_shadow(
        canvas,
        lens_mask,
        offset_x=0,
        offset_y=int(round(size * 0.010)),
        blur_radius=size * 0.016,
        rgb=(24, 68, 138),
        opacity=0.16,
    )

    # Translucent frosted optical glass disc body
    lens_fill = _render_glass_lens_fill(size, cx_norm=0.5, cy_norm=0.5, r_norm=0.258)
    lens_disc = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    lens_disc.paste(lens_fill, (0, 0), lens_mask)
    canvas.alpha_composite(lens_disc)

    # Outer optical lens rim: crisp top-left specular crescent + soft bottom-right cyan refraction
    lens_rim_w = size * 0.0085
    lens_inner_mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(lens_inner_mask).ellipse(
        [
            cx - (lens_r - lens_rim_w),
            cy - (lens_r - lens_rim_w),
            cx + (lens_r - lens_rim_w),
            cy + (lens_r - lens_rim_w),
        ],
        fill=255,
    )
    lens_rim_mask = ImageChops.subtract(lens_mask, lens_inner_mask)
    lens_rim_soft = lens_rim_mask.filter(ImageFilter.GaussianBlur(radius=size * 0.0014))

    # Primary top-left white specular crescent rim
    canvas.alpha_composite(
        _render_directional_rim(
            size, lens_rim_soft, cx, cy, light_angle_deg=-132.0,
            rgb=(255, 255, 255), max_alpha=245, min_alpha=18, sharpness=2.1,
        )
    )
    # Secondary bottom-right refracted cyan-white counter-crescent
    canvas.alpha_composite(
        _render_directional_rim(
            size, lens_rim_soft, cx, cy, light_angle_deg=48.0,
            rgb=(168, 232, 255), max_alpha=175, min_alpha=0, sharpness=2.6,
        )
    )

    # Delicate concentric inner optical lens ring for precision-glass depth
    ring_outer_r = lens_r * 0.895
    ring_inner_r = lens_r * 0.878
    ring_outer = Image.new("L", (size, size), 0)
    ring_inner = Image.new("L", (size, size), 0)
    ImageDraw.Draw(ring_outer).ellipse(
        [cx - ring_outer_r, cy - ring_outer_r, cx + ring_outer_r, cy + ring_outer_r], fill=255
    )
    ImageDraw.Draw(ring_inner).ellipse(
        [cx - ring_inner_r, cy - ring_inner_r, cx + ring_inner_r, cy + ring_inner_r], fill=255
    )
    inner_ring_mask = ImageChops.subtract(ring_outer, ring_inner).filter(
        ImageFilter.GaussianBlur(radius=size * 0.0012)
    )
    canvas.alpha_composite(
        _render_directional_rim(
            size, inner_ring_mask, cx, cy, light_angle_deg=-135.0,
            rgb=(255, 255, 255), max_alpha=115, min_alpha=24, sharpness=1.6,
        )
    )

    # 4. Crisp, refined, slightly-tilted 3D sculptural pure-white/pearl desktop pointer cursor
    # Scale cursor proportionally to the 82% squircle so it matches the full-bleed .icon proportions
    cursor_scale = (size * 0.82) / ICON_SPACE
    cursor_layer = _render_sculptural_cursor(size, cx, cy, scale=cursor_scale)
    cursor_alpha = cursor_layer.getchannel("A")

    # Realistic multi-pass drop shadow (wide cerulean ambient + medium depth + crisp contact)
    _apply_drop_shadow(
        canvas,
        cursor_alpha,
        offset_x=int(round(size * 0.011)),
        offset_y=int(round(size * 0.024)),
        blur_radius=size * 0.026,
        rgb=(14, 56, 128),
        opacity=0.28,
    )
    _apply_drop_shadow(
        canvas,
        cursor_alpha,
        offset_x=int(round(size * 0.005)),
        offset_y=int(round(size * 0.011)),
        blur_radius=size * 0.011,
        rgb=(12, 44, 102),
        opacity=0.24,
    )
    _apply_drop_shadow(
        canvas,
        cursor_alpha,
        offset_x=int(round(size * 0.002)),
        offset_y=int(round(size * 0.004)),
        blur_radius=size * 0.004,
        rgb=(16, 48, 96),
        opacity=0.18,
    )

    canvas.alpha_composite(cursor_layer)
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


# ---------------------------------------------------------------------------
# Native macOS 26/27 layered `.icon` bundle generator (Icon Composer format)
# ---------------------------------------------------------------------------


def _build_mesh_layer_svg() -> str:
    """Vector SVG atmospheric mesh overlay (top-left pearl glow + bottom-right cyan radiance)."""
    return """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="1024" height="1024">
  <defs>
    <radialGradient id="tlGlow" cx="20%" cy="16%" r="62%">
      <stop offset="0%" stop-color="#FFFFFF" stop-opacity="0.78"/>
      <stop offset="55%" stop-color="#F0F8FF" stop-opacity="0.28"/>
      <stop offset="100%" stop-color="#FFFFFF" stop-opacity="0.0"/>
    </radialGradient>
    <radialGradient id="brCyan" cx="82%" cy="84%" r="62%">
      <stop offset="0%" stop-color="#38BDF8" stop-opacity="0.44"/>
      <stop offset="50%" stop-color="#60A5FA" stop-opacity="0.18"/>
      <stop offset="100%" stop-color="#38BDF8" stop-opacity="0.0"/>
    </radialGradient>
    <radialGradient id="blIce" cx="14%" cy="88%" r="48%">
      <stop offset="0%" stop-color="#93C5FD" stop-opacity="0.22"/>
      <stop offset="100%" stop-color="#93C5FD" stop-opacity="0.0"/>
    </radialGradient>
  </defs>
  <rect x="0" y="0" width="1024" height="1024" fill="url(#tlGlow)"/>
  <rect x="0" y="0" width="1024" height="1024" fill="url(#brCyan)"/>
  <rect x="0" y="0" width="1024" height="1024" fill="url(#blIce)"/>
</svg>
"""


def _build_lens_caustic_svg() -> str:
    """Vector SVG refracted cyan-blue caustic halo behind & inside the optical glass lens."""
    return """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="1024" height="1024">
  <defs>
    <radialGradient id="causticHalo" cx="56%" cy="58%" r="44%">
      <stop offset="0%" stop-color="#38BDF8" stop-opacity="0.34"/>
      <stop offset="55%" stop-color="#0EA5E9" stop-opacity="0.26"/>
      <stop offset="82%" stop-color="#38BDF8" stop-opacity="0.12"/>
      <stop offset="100%" stop-color="#38BDF8" stop-opacity="0.0"/>
    </radialGradient>
  </defs>
  <circle cx="526" cy="534" r="395" fill="url(#causticHalo)"/>
</svg>
"""


def _build_lens_medallion_svg() -> str:
    """Vector SVG central optical glass medallion with inner caustic & specular crescent rims."""
    return """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="1024" height="1024">
  <defs>
    <linearGradient id="lensBody" x1="18%" y1="14%" x2="84%" y2="88%">
      <stop offset="0%" stop-color="#FFFFFF" stop-opacity="0.62"/>
      <stop offset="48%" stop-color="#DDF1FF" stop-opacity="0.46"/>
      <stop offset="100%" stop-color="#60B8FA" stop-opacity="0.54"/>
    </linearGradient>
    <radialGradient id="lensDome" cx="35%" cy="31%" r="58%">
      <stop offset="0%" stop-color="#FFFFFF" stop-opacity="0.62"/>
      <stop offset="55%" stop-color="#E8F6FF" stop-opacity="0.14"/>
      <stop offset="100%" stop-color="#38BDF8" stop-opacity="0.0"/>
    </radialGradient>
    <radialGradient id="innerCaustic" cx="68%" cy="70%" r="54%">
      <stop offset="48%" stop-color="#38BDF8" stop-opacity="0.0"/>
      <stop offset="84%" stop-color="#22D3EE" stop-opacity="0.34"/>
      <stop offset="100%" stop-color="#0284C7" stop-opacity="0.22"/>
    </radialGradient>
    <linearGradient id="specTopLeft" x1="12%" y1="12%" x2="82%" y2="82%">
      <stop offset="0%" stop-color="#FFFFFF" stop-opacity="0.96"/>
      <stop offset="38%" stop-color="#FFFFFF" stop-opacity="0.42"/>
      <stop offset="68%" stop-color="#93E2FF" stop-opacity="0.18"/>
      <stop offset="100%" stop-color="#BAE6FD" stop-opacity="0.68"/>
    </linearGradient>
    <linearGradient id="innerRing" x1="15%" y1="15%" x2="85%" y2="85%">
      <stop offset="0%" stop-color="#FFFFFF" stop-opacity="0.52"/>
      <stop offset="55%" stop-color="#FFFFFF" stop-opacity="0.14"/>
      <stop offset="100%" stop-color="#7DD3FC" stop-opacity="0.34"/>
    </linearGradient>
  </defs>
  <circle cx="512" cy="512" r="320" fill="url(#lensBody)"/>
  <circle cx="512" cy="512" r="320" fill="url(#lensDome)"/>
  <circle cx="512" cy="512" r="320" fill="url(#innerCaustic)"/>
  <circle cx="512" cy="512" r="284" fill="none" stroke="url(#innerRing)" stroke-width="5.5"/>
  <circle cx="512" cy="512" r="315" fill="none" stroke="url(#specTopLeft)" stroke-width="10"/>
</svg>
"""


def _build_cursor_layer_svg() -> str:
    """Vector SVG slightly-tilted 3D sculptural pure-white/pearl desktop pointer cursor."""
    cx, cy = 512.0, 512.0
    verts, radii = _cursor_world_vertices(cx, cy, scale=1.0)
    full_path = _filleted_svg_path(verts, radii)

    # Compute exact right-facet clipping half-plane along the sculptural center spine
    tip, base = _cursor_spine_endpoints(cx, cy, scale=1.0)
    sx, sy = base[0] - tip[0], base[1] - tip[1]
    s_len = max(1e-6, math.hypot(sx, sy))
    tx, ty = sx / s_len, sy / s_len
    nx_r, ny_r = ty, -tx

    # Large half-plane quad covering the right side of the spine
    ext = 600.0
    p_top = (tip[0] - tx * ext, tip[1] - ty * ext)
    p_bot = (base[0] + tx * ext, base[1] + ty * ext)
    p_bot_r = (p_bot[0] + nx_r * ext, p_bot[1] + ny_r * ext)
    p_top_r = (p_top[0] + nx_r * ext, p_top[1] + ny_r * ext)
    right_quad = (
        f"M {p_top[0]:.1f} {p_top[1]:.1f} "
        f"L {p_bot[0]:.1f} {p_bot[1]:.1f} "
        f"L {p_bot_r[0]:.1f} {p_bot_r[1]:.1f} "
        f"L {p_top_r[0]:.1f} {p_top_r[1]:.1f} Z"
    )

    return f"""<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="1024" height="1024">
  <defs>
    <clipPath id="cursorClip">
      <path d="{full_path}"/>
    </clipPath>
    <clipPath id="rightFacetClip">
      <path d="{right_quad}"/>
    </clipPath>
    <linearGradient id="pearlLit" x1="25%" y1="15%" x2="65%" y2="88%">
      <stop offset="0%" stop-color="#FFFFFF"/>
      <stop offset="65%" stop-color="#FAFDFE"/>
      <stop offset="100%" stop-color="#EEF5FF"/>
    </linearGradient>
    <linearGradient id="pearlShaded" x1="30%" y1="18%" x2="82%" y2="86%">
      <stop offset="0%" stop-color="#ECF4FF"/>
      <stop offset="55%" stop-color="#DCEAFD"/>
      <stop offset="100%" stop-color="#C8DDF8"/>
    </linearGradient>
    <linearGradient id="bevelStroke" x1="18%" y1="14%" x2="85%" y2="86%">
      <stop offset="0%" stop-color="#FFFFFF" stop-opacity="1.0"/>
      <stop offset="50%" stop-color="#F8FBFF" stop-opacity="0.85"/>
      <stop offset="100%" stop-color="#B8D6FA" stop-opacity="0.65"/>
    </linearGradient>
  </defs>
  <g clip-path="url(#cursorClip)">
    <path d="{full_path}" fill="url(#pearlLit)"/>
    <g clip-path="url(#rightFacetClip)">
      <path d="{full_path}" fill="url(#pearlShaded)"/>
    </g>
    <line x1="{tip[0]:.2f}" y1="{tip[1]:.2f}" x2="{base[0]:.2f}" y2="{base[1]:.2f}"
          stroke="#FFFFFF" stroke-opacity="0.55" stroke-width="4.5" stroke-linecap="round"/>
  </g>
  <path d="{full_path}" fill="none" stroke="url(#bevelStroke)" stroke-width="6.5" stroke-linejoin="round"/>
</svg>
"""


def write_icon_composer_bundle(bundle_dir: Path) -> Path:
    """Create a complete macOS 26/27 layered `.icon` bundle inside `bundle_dir`."""
    assets_dir = bundle_dir / "Assets"
    assets_dir.mkdir(parents=True, exist_ok=True)

    (assets_dir / "01_ambient_mesh.svg").write_text(_build_mesh_layer_svg(), encoding="utf-8")
    (assets_dir / "02_lens_caustic.svg").write_text(_build_lens_caustic_svg(), encoding="utf-8")
    (assets_dir / "03_lens_medallion.svg").write_text(_build_lens_medallion_svg(), encoding="utf-8")
    (assets_dir / "04_cursor_sculptural.svg").write_text(_build_cursor_layer_svg(), encoding="utf-8")

    icon_spec = {
        "fill-specializations": [
            {
                "value": {
                    "linear-gradient": [
                        "display-p3:0.95500,0.98000,1.00000,1.00000",
                        "display-p3:0.74500,0.88000,0.99500,1.00000",
                    ]
                }
            },
            {
                "appearance": "dark",
                "value": {
                    "linear-gradient": [
                        "display-p3:0.09500,0.18500,0.34000,1.00000",
                        "display-p3:0.03500,0.08500,0.19500,1.00000",
                    ]
                },
            },
        ],
        "groups": [
            {
                "layers": [
                    {
                        "image-name": "01_ambient_mesh.svg",
                        "name": "ambient-mesh",
                    },
                    {
                        "image-name": "02_lens_caustic.svg",
                        "name": "lens-caustic",
                    },
                ],
                "shadow": {
                    "kind": "none",
                    "opacity": 0.0,
                },
            },
            {
                "blur-material": 0.42,
                "layers": [
                    {
                        "glass": True,
                        "image-name": "03_lens_medallion.svg",
                        "name": "optical-glass-lens",
                    }
                ],
                "lighting": "individual",
                "shadow": {
                    "kind": "neutral",
                    "opacity": 0.28,
                },
                "specular": True,
                "translucency": {
                    "enabled": True,
                    "value": 0.48,
                },
            },
            {
                "layers": [
                    {
                        "glass": False,
                        "image-name": "04_cursor_sculptural.svg",
                        "name": "sculptural-pointer-cursor",
                    }
                ],
                "lighting": "individual",
                "shadow": {
                    "kind": "neutral",
                    "opacity": 0.46,
                },
                "specular": True,
            },
        ],
        "supported-platforms": {
            "squares": "shared",
        },
    }

    (bundle_dir / "icon.json").write_text(
        json.dumps(icon_spec, indent=2) + "\n",
        encoding="utf-8",
    )
    return bundle_dir


def _write_xcassets_appiconset(xcassets_dir: Path, master: Image.Image) -> Path:
    """Write a complete macOS `AppIcon.xcassets/AppIcon.appiconset` for `actool` fallback."""
    appiconset = xcassets_dir / "AppIcon.appiconset"
    appiconset.mkdir(parents=True, exist_ok=True)
    (xcassets_dir / "Contents.json").write_text(
        json.dumps({"info": {"author": "xcode", "version": 1}}, indent=2) + "\n",
        encoding="utf-8",
    )

    images_entries = []
    for base in ICONSET_BASE_SIZES:
        for scale_num in (1, 2):
            px = base * scale_num
            filename = f"icon_{base}x{base}@{scale_num}x.png" if scale_num == 2 else f"icon_{base}x{base}.png"
            master.resize((px, px), Image.Resampling.LANCZOS).save(
                appiconset / filename, format="PNG"
            )
            images_entries.append(
                {
                    "filename": filename,
                    "idiom": "mac",
                    "scale": f"{scale_num}x",
                    "size": f"{base}x{base}",
                }
            )

    contents = {
        "images": images_entries,
        "info": {"author": "xcode", "version": 1},
    }
    (appiconset / "Contents.json").write_text(
        json.dumps(contents, indent=2) + "\n",
        encoding="utf-8",
    )
    return xcassets_dir


def _run_actool(source_bundle: Path, out_dir: Path, partial_plist: Path) -> subprocess.CompletedProcess[str]:
    """Invoke Apple's `actool` via `xcrun` to compile `.icon` or `.xcassets` into `Assets.car`."""
    cmd = [
        "xcrun",
        "actool",
        str(source_bundle),
        "--compile",
        str(out_dir),
        "--output-format",
        "human-readable-text",
        "--notices",
        "--warnings",
        "--errors",
        "--output-partial-info-plist",
        str(partial_plist),
        "--app-icon",
        "AppIcon",
        "--include-all-app-icons",
        "--enable-on-demand-resources",
        "NO",
        "--development-region",
        "en",
        "--target-device",
        "mac",
        "--minimum-deployment-target",
        "15.0",
        "--platform",
        "macosx",
    ]
    return subprocess.run(cmd, capture_output=True, text=True, check=False)


def build_assets_catalog(
    assets_dir: str | Path,
    master: Image.Image | None = None,
) -> tuple[Path, str]:
    """Compile `Assets.car` (and `AppIcon.icns`) into `assets_dir` via `xcrun actool`.

    Tries native macOS 26/27 layered `.icon` compilation first; falls back seamlessly to
    `AppIcon.xcassets` compilation if `.icon` is unsupported on the host Xcode toolchain.
    Returns `(assets_car_path, mode)` where `mode` is `"icon"` or `"xcassets"`.
    """
    out_dir = Path(assets_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    assets_car = out_dir / "Assets.car"

    with tempfile.TemporaryDirectory(prefix="skydive_actool_") as tmp:
        tmp_path = Path(tmp)
        partial_plist = tmp_path / "partial-info.plist"

        # 1. Preferred: Native macOS 26/27 layered Liquid Glass `.icon` bundle
        icon_bundle = write_icon_composer_bundle(tmp_path / "AppIcon.icon")
        stage_icon = tmp_path / "stage_icon"
        stage_icon.mkdir(parents=True, exist_ok=True)
        res = _run_actool(icon_bundle, stage_icon, partial_plist)
        if res.returncode == 0 and (stage_icon / "Assets.car").is_file():
            shutil.copy2(stage_icon / "Assets.car", assets_car)
            if (stage_icon / "AppIcon.icns").is_file():
                shutil.copy2(stage_icon / "AppIcon.icns", out_dir / "AppIcon.icns")
            return assets_car, "icon"

        # 2. Fallback: Full macOS AppIcon.xcassets compilation
        if master is None:
            master = _render_master_icon(MASTER_SIZE)
        xcassets = _write_xcassets_appiconset(tmp_path / "AppIcon.xcassets", master)
        stage_xc = tmp_path / "stage_xcassets"
        stage_xc.mkdir(parents=True, exist_ok=True)
        res_xc = _run_actool(xcassets, stage_xc, partial_plist)
        if res_xc.returncode == 0 and (stage_xc / "Assets.car").is_file():
            shutil.copy2(stage_xc / "Assets.car", assets_car)
            if (stage_xc / "AppIcon.icns").is_file():
                shutil.copy2(stage_xc / "AppIcon.icns", out_dir / "AppIcon.icns")
            return assets_car, "xcassets"

        raise RuntimeError(
            "actool failed to compile Assets.car.\n"
            f"[.icon stderr]: {res.stderr.strip()}\n[.icon stdout]: {res.stdout.strip()}\n"
            f"[.xcassets stderr]: {res_xc.stderr.strip()}\n[.xcassets stdout]: {res_xc.stdout.strip()}"
        )


def build_icns(
    out_icns_path: str | Path,
    preview_png: str | Path | None = None,
    assets_dir: str | Path | None = None,
) -> Path:
    """Render all macOS .iconset sizes into `.icns` via `iconutil` and optionally build `Assets.car`."""
    out_path = Path(out_icns_path)
    out_path.parent.mkdir(parents=True, exist_ok=True)

    master = _render_master_icon(MASTER_SIZE)

    if assets_dir is not None:
        car_path, mode = build_assets_catalog(assets_dir, master=master)
        print(f"Compiled {car_path} via actool ({mode})")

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
        description="Generate original macOS 26/27 Liquid Glass AppIcon (.icns + Assets.car) for Copilot Skydive."
    )
    parser.add_argument("out_icns", type=Path, help="Output .icns file path")
    parser.add_argument(
        "--preview",
        type=Path,
        default=None,
        help="Optional path to save a 1024x1024 PNG preview",
    )
    parser.add_argument(
        "--assets-dir",
        type=Path,
        default=None,
        help="Optional output directory to compile Assets.car via xcrun actool",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = _parse_args(argv)
    out = build_icns(
        args.out_icns,
        preview_png=args.preview,
        assets_dir=args.assets_dir,
    )
    print(f"Generated {out}")
    if args.preview:
        print(f"Saved preview {args.preview}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
