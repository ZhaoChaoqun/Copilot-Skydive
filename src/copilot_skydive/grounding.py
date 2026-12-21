"""Second-stage grounding: turn "the Submit button" into precise picture coordinates.

Measured on synthetic 1280x720 UIs: gpt-realtime-2.1 estimating raw coordinates hits the target
only ~1/3 of the time; with a ruler grid ~5/8. A dedicated grounding pass fixes that. Backends:

- "zoom:<realtime-deployment>"  coarse point on a gridded full frame, then a 2.5x zoomed crop
                                 with a finer grid, same realtime model (no extra deployment)
- "chat:<deployment>"           one call to a vision chat model (e.g. gpt-5.4 / gpt-5.4-mini)
                                 with the gridded frame, coarse+zoom refine
"""

from __future__ import annotations

import asyncio
import base64
import io
import json
import os
import re
from typing import Any
from urllib.parse import urlparse

import httpx
from PIL import Image

from .desktop import draw_grid

_PROMPT = ("You locate UI elements in screenshots. The image has a red ruler grid labelled in "
           "pixels{extra}. Return ONLY JSON {{\"x\": <int>, \"y\": <int>}} for the visual center of: "
           "{target}. If it is not visible return {{\"x\": -1, \"y\": -1}}.")


def _jpeg_b64(im: Image.Image) -> str:
    buf = io.BytesIO()
    im.convert("RGB").save(buf, "JPEG", quality=80)
    return base64.b64encode(buf.getvalue()).decode()


def _parse_xy(text: str) -> tuple[int, int]:
    m = re.search(r"\{[^{}]*\}", text or "")
    if not m:
        raise ValueError(f"no JSON in grounding reply: {text!r}")
    d = json.loads(m.group(0))
    return int(round(float(d["x"]))), int(round(float(d["y"])))


# ----------------------------------------------------------------------------- auth / http


_token_cache: dict[str, Any] = {}
_token_lock = __import__("threading").Lock()


def _azure_headers() -> dict[str, str]:
    if key := os.environ.get("AZURE_OPENAI_API_KEY"):
        return {"api-key": key}
    import time
    from azure.identity import DefaultAzureCredential

    from . import telemetry

    with _token_lock:
        tok = _token_cache.get("tok")
        if not tok or tok.expires_on - time.time() < 300:
            with telemetry.span("auth.token", source="DefaultAzureCredential"):
                tok = DefaultAzureCredential(exclude_interactive_browser_credential=True).get_token(
                    "https://cognitiveservices.azure.com/.default")
            _token_cache["tok"] = tok
    return {"Authorization": f"Bearer {tok.token}"}


async def _chat(deployment: str, im: Image.Image, prompt: str) -> str:
    from . import telemetry

    with telemetry.span("ground.chat", deployment=deployment) as tm:
        out = await _chat_raw(deployment, im, prompt)
        tm.update(raw=out[:80])
        return out


async def _chat_raw(deployment: str, im: Image.Image, prompt: str) -> str:
    ep = os.environ["AZURE_OPENAI_ENDPOINT"]
    host = urlparse(ep).netloc or ep.strip("/")
    headers = await asyncio.to_thread(_azure_headers)
    body = {
        "model": deployment,
        "messages": [{"role": "user", "content": [
            {"type": "text", "text": prompt},
            {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64," + _jpeg_b64(im),
                                                "detail": "high"}}]}],
    }
    if os.environ.get("SKYDIVE_GROUNDER_EFFORT", "low") not in ("", "default"):
        body["reasoning_effort"] = os.environ.get("SKYDIVE_GROUNDER_EFFORT", "low")
    async with httpx.AsyncClient(timeout=60) as c:
        r = await c.post(f"https://{host}/openai/v1/chat/completions", headers=headers, json=body)
        if r.status_code == 400 and "reasoning_effort" in r.text:
            body.pop("reasoning_effort")
            r = await c.post(f"https://{host}/openai/v1/chat/completions", headers=headers, json=body)
        r.raise_for_status()
        return r.json()["choices"][0]["message"]["content"]


async def _realtime_once(deployment: str, im: Image.Image, prompt: str) -> str:
    from websockets.asyncio.client import connect

    from . import realtime

    os.environ.setdefault("AZURE_OPENAI_REALTIME_DEPLOYMENT", deployment)
    url, headers = await asyncio.to_thread(realtime._target)
    url = re.sub(r"model=[^&]+", f"model={deployment}", url)
    async with connect(url, additional_headers=headers, max_size=None, open_timeout=30) as ws:
        rt = realtime.Realtime(ws)
        await rt.expect("session.created")
        await rt.send({"type": "session.update", "session": {
            "type": "realtime", "output_modalities": ["text"], "instructions": "Reply with JSON only."}})
        await rt.expect("session.updated")
        await rt.add_item({"type": "message", "role": "user", "content": [
            {"type": "input_text", "text": prompt},
            {"type": "input_image", "image_url": "data:image/jpeg;base64," + _jpeg_b64(im)}]})
        resp = await rt.respond()
    return " ".join(c.get("text", "") for o in resp.get("output", []) if o.get("type") == "message"
                    for c in o.get("content", []))


# ----------------------------------------------------------------------------- local MLX (Holo)

# H Company's published element-localization recipe: one user turn (image, then text),
# thinking off, greedy, coordinates as integers in [0, 1000].
_HOLO_SCHEMA = json.dumps({
    "properties": {
        "x": {"description": "X coordinate as integer in [0, 1000]", "maximum": 1000, "minimum": 0,
              "title": "X", "type": "integer"},
        "y": {"description": "Y coordinate as integer in [0, 1000]", "maximum": 1000, "minimum": 0,
              "title": "Y", "type": "integer"},
    },
    "required": ["x", "y"], "title": "VisualLocalizerOutput", "type": "object",
})
_HOLO_PROMPT = ("Localize an element on the GUI image according to the provided target and output "
                "a click position.\n * You must output a valid JSON following the format: "
                + _HOLO_SCHEMA + "\n Your target is:\n")

_mlx_pool = None  # MLX is not thread-safe: one dedicated worker owns the model
_mlx_models: dict[str, Any] = {}


def _holo_sync(repo: str, im: Image.Image, target: str) -> tuple[int, int]:
    from . import telemetry

    with telemetry.span("ground.holo", repo=repo, img=f"{im.width}x{im.height}") as tm:
        xy, raw = _holo_raw(repo, im, target)
        tm.update(raw=raw[:80])
        return xy


def _holo_raw(repo: str, im: Image.Image, target: str):
    from mlx_vlm import generate, load
    from mlx_vlm.prompt_utils import apply_chat_template

    if repo not in _mlx_models:
        src = repo
        if not os.path.exists(repo):
            try:
                from huggingface_hub import snapshot_download

                src = snapshot_download(repo, local_files_only=True)
            except Exception:  # noqa: BLE001 - not cached yet; fall back to online load
                pass
        _mlx_models[repo] = load(src)
    model, processor = _mlx_models[repo]
    from . import desktop

    max_w = int(os.environ.get("SKYDIVE_HOLO_MAX_WIDTH", "1280"))
    hi = desktop.last_ocr_image
    src_im = hi[0] if (hi is not None and hi[0].width > im.width) else im
    rgb = src_im.convert("RGB")
    if rgb.width > max_w:
        rgb = rgb.resize((max_w, round(rgb.height * max_w / rgb.width)), Image.BILINEAR)
    prompt = apply_chat_template(processor, model.config, _HOLO_PROMPT + target,
                                 num_images=1, enable_thinking=False)
    out = generate(model, processor, prompt, image=[rgb], max_tokens=32,
                   temperature=0.0, verbose=False)
    text = getattr(out, "text", out)
    x, y = _parse_xy(text)
    w, h = im.size
    return (round(x / 1000 * w), round(y / 1000 * h)), str(text)


def _mlx_executor():
    global _mlx_pool
    if _mlx_pool is None:
        from concurrent.futures import ThreadPoolExecutor

        _mlx_pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix="mlx")
    return _mlx_pool


async def _holo(repo: str, im: Image.Image, target: str) -> tuple[int, int]:
    return await asyncio.get_running_loop().run_in_executor(_mlx_executor(), _holo_sync, repo, im,
                                                            target)


def warm_local_model(backend: str | None = None) -> None:
    """Load the local grounding model ahead of the first click (blocking)."""
    backend = backend or os.environ.get("SKYDIVE_GROUNDER", "")
    if "holo:" in backend:
        for b in backend.split(","):
            if b.strip().startswith("holo:"):
                repo = b.strip().partition(":")[2]
                from . import telemetry

                with telemetry.span("startup.holo_warm", repo=repo):
                    _mlx_executor().submit(_holo_raw, repo, Image.new("RGB", (960, 600), "white"),
                                           "button").result()


# ----------------------------------------------------------------------------- public


async def _ask(backend: str, im: Image.Image, prompt: str) -> tuple[int, int]:
    kind, _, dep = backend.partition(":")
    if kind == "chat":
        return _parse_xy(await _chat(dep, im, prompt))
    if kind == "zoom":
        return _parse_xy(await _realtime_once(dep, im, prompt))
    raise ValueError(f"unknown grounding backend {backend!r}")


last_source = ""  # where the most recent locate() answer came from (for logs/benchmarks)
last_box: tuple[float, float, float, float] | None = None  # picture-space bbox when available


async def locate(
    im: Image.Image, target: str, backend: str | None = None,
    hint: tuple[int, int] | None = None, refine: bool | None = None,
    geo=None, pid: int = 0, local: bool = True,
    escalate: bool = False,
    exclude_coords: list[tuple[int, int]] | None = None,
) -> tuple[int, int]:
    """Public entry: one `ground` telemetry span per target (covers fast path + fallbacks)."""
    global last_box
    from . import telemetry

    last_box = None
    with telemetry.span("ground", target=target) as tm:
        xy = await _locate(
            im, target, backend, hint, refine, geo, pid, local,
            escalate=escalate, exclude_coords=exclude_coords,
        )
        tm.update(source=last_source, x=xy[0], y=xy[1], escalate=escalate)
        return xy


async def _locate(
    im: Image.Image, target: str, backend: str | None = None,
    hint: tuple[int, int] | None = None, refine: bool | None = None,
    geo=None, pid: int = 0, local: bool = True,
    escalate: bool = False,
    exclude_coords: list[tuple[int, int]] | None = None,
) -> tuple[int, int]:
    """Return (x, y) in `im` pixel space for `target` (a short visual description).

    Order: AX tree / Vision OCR local match (fast path, ~50-300 ms) -> vision model.
    When `escalate=True`, bypasses local/Holo guesses when a stronger vision backend exists and
    forces 2.5x zoomed refinement."""
    global last_source, last_box
    if local and not escalate and hint is None and os.environ.get("SKYDIVE_LOCAL_GROUNDING", "1") == "1":
        from . import local_ground

        hit = await asyncio.to_thread(local_ground.locate, im, target, geo, pid)
        if hit:
            last_source = hit[1]
            last_box = getattr(local_ground, "last_box", None)
            return hit[0]
    if escalate:
        refine = True
    elif refine is None:
        refine = os.environ.get("SKYDIVE_GROUNDER_REFINE", "0") == "1"
    backend = backend or os.environ.get("SKYDIVE_GROUNDER", "")
    if not backend:
        raise ValueError("no grounding backend configured")
    chain = [b.strip() for b in backend.split(",") if b.strip()]
    if escalate:
        non_holo = [b for b in chain if not b.startswith("holo:")]
        if non_holo:
            chain = non_holo
    if len(chain) > 1:  # fallback chain, e.g. "holo:mlx-community/Holo-3.1-4B-4bit,chat:gpt-5.4"
        err: Exception | None = None
        for b in chain:
            try:
                return await _locate(
                    im, target, b, hint, refine, geo, pid, local=False,
                    escalate=escalate, exclude_coords=exclude_coords,
                )
            except Exception as e:  # noqa: BLE001 - try the next backend
                err = e
        raise err  # type: ignore[misc]
    backend = chain[0]
    last_source = backend
    if backend.startswith("holo:"):
        return await _holo(backend.partition(":")[2], im, target)
    w, h = im.size
    excl = [(int(round(cx)), int(round(cy))) for cx, cy in exclude_coords] if exclude_coords else []
    if hint is None:
        extra = f"; image is {w}x{h}"
        if excl:
            extra += f"; avoid these previously failed coordinates that had no effect: {excl}"
        hint = await _ask(backend, draw_grid(im, 100),
                          _PROMPT.format(extra=extra, target=target))
        if hint[0] < 0:
            raise LookupError(f"{target} not visible")
    if not refine:
        return hint
    # zoom: crop ~480x270 around the coarse point, upscale 2.5x, fine grid in crop pixels
    cw, ch = min(w, 480), min(h, 270)
    x0 = min(max(hint[0] - cw // 2, 0), w - cw)
    y0 = min(max(hint[1] - ch // 2, 0), h - ch)
    z = 2.5
    crop = im.crop((x0, y0, x0 + cw, y0 + ch)).resize((int(cw * z), int(ch * z)), Image.LANCZOS)
    zoom_extra = f"; this is a {z}x zoomed crop"
    if excl:
        crop_excl = [
            (round((cx - x0) * z), round((cy - y0) * z))
            for cx, cy in excl
            if x0 <= cx <= x0 + cw and y0 <= cy <= y0 + ch
        ]
        if crop_excl:
            zoom_extra += f"; avoid these previously failed coordinates that had no effect: {crop_excl}"
    try:
        fx, fy = await _ask(backend, draw_grid(crop, 100),
                            _PROMPT.format(extra=zoom_extra, target=target))
    except Exception:
        return hint
    if fx < 0:
        return hint
    return round(x0 + fx / z), round(y0 + fy / z)
