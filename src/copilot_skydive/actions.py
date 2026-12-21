"""Action schema + executor shared by the realtime agent (function calling) and the MCP tools.

Two-tier pointing: the realtime model names *what* to hit (`target`, a short visual
description); `grounding.locate` turns that into picture pixels with a vision model. Raw `x`/`y`
are still accepted (Copilot's own model may supply them), but measured realtime-2.1 accuracy on
raw coordinates is poor, so its prompt asks for `target`.

Results mirror Skydive's `computer.command.results`: {"status": "ok"|"error", "code"?, "output"?}
with `code` matching ^[a-z][a-z0-9._-]{0,31}$.
"""

from __future__ import annotations

import math
import time
from typing import Any

from PIL import Image

from . import desktop, grounding, safety

_TARGET = {
    "target": {
        "type": "string",
        "description": "Visible label in quotes + position if ambiguous, e.g. '\"Send\" button', '\"21\" in left mini calendar'.",
    },
    "x": {"type": "number"},
    "y": {"type": "number"},
}

# OpenAI Realtime function-tool definitions (GA shape: {"type":"function","name",...}).
TOOLS: list[dict[str, Any]] = [
    {
        "type": "function",
        "name": "click",
        "description": "Click an element (count=2 double-clicks).",
        "parameters": {
            "type": "object",
            "properties": {
                **_TARGET,
                "button": {"type": "string", "enum": ["left", "right", "middle"]},
                "count": {"type": "integer", "minimum": 1, "maximum": 3},
                "modifiers": {"type": "array", "items": {"type": "string",
                              "enum": ["cmd", "shift", "alt", "ctrl"]}},
            },
            "required": ["target"],
        },
    },
    {
        "type": "function",
        "name": "move",
        "description": "Hover over an element without clicking.",
        "parameters": {"type": "object", "properties": _TARGET, "required": ["target"]},
    },
    {
        "type": "function",
        "name": "drag",
        "description": "Drag from one element to another.",
        "parameters": {
            "type": "object",
            "properties": {
                "from_target": {"type": "string"},
                "to_target": {"type": "string"},
                "path": {"type": "array", "items": {"type": "array", "items": {"type": "number"}}},
            },
        },
    },
    {
        "type": "function",
        "name": "scroll",
        "description": "Scroll active window (omit target for main pane; dy<0 up, dy>0 down, 260-350px/step).",
        "parameters": {
            "type": "object",
            "properties": {**_TARGET, "dx": {"type": "integer"}, "dy": {"type": "integer"}},
        },
    },
    {
        "type": "function",
        "name": "type_text",
        "description": "Type text into the focused field ('\\n' presses Return).",
        "parameters": {"type": "object", "properties": {"text": {"type": "string"}},
                       "required": ["text"]},
    },
    {
        "type": "function",
        "name": "press_keys",
        "description": "Press key/chord, e.g. 'return', 'esc', 'cmd+l', 'cmd+v'.",
        "parameters": {
            "type": "object",
            "properties": {"keys": {"type": "string"},
                           "repeat": {"type": "integer", "minimum": 1, "maximum": 20}},
            "required": ["keys"],
        },
    },
    {
        "type": "function",
        "name": "wait",
        "description": "Wait for UI to settle (ms).",
        "parameters": {"type": "object",
                       "properties": {"ms": {"type": "integer", "minimum": 50, "maximum": 10000}},
                       "required": ["ms"]},
    },
    {
        "type": "function",
        "name": "open_app",
        "description": "Launch/activate app by name or bundle id.",
        "parameters": {"type": "object", "properties": {"name": {"type": "string"}},
                       "required": ["name"]},
    },
    {
        "type": "function",
        "name": "open_url",
        "description": "Open http(s) URL in default browser.",
        "parameters": {"type": "object", "properties": {"url": {"type": "string"}},
                       "required": ["url"]},
    },
]

READ_TEXT_TOOL: dict[str, Any] = {
    "type": "function",
    "name": "read_text",
    "description": "Read active window text. On calendars, scan='full' reads complete structured AX data "
                   "in ~65ms (zero scrolling, exact times, canceled flags, all-day & off-screen events). "
                   "On other scrollable views, scan='full' scrolls & returns deduplicated OCR.",
    "parameters": {
        "type": "object",
        "properties": {
            "scan": {"type": "string", "enum": ["viewport", "full"]},
            "region": {"type": "array", "items": {"type": "number"}, "minItems": 4, "maxItems": 4},
        },
    },
}

FINISH_TOOL: dict[str, Any] = {
    "type": "function",
    "name": "finish",
    "description": "End the task. Call exactly once when the goal is done, impossible, or needs "
                   "the user's confirmation/credentials.",
    "parameters": {
        "type": "object",
        "properties": {
            "success": {"type": "boolean"},
            "summary": {"type": "string", "description": "What was done / what the user must do."},
        },
        "required": ["success", "summary"],
    },
}

_MOUSE = {"click", "move", "drag", "scroll"}
_TYPING = {"type_text", "press_keys"}


class InterruptGuard:
    """Skydive's `UserInputInterruption`, simplified: if the real pointer is no longer where we
    left it, the user grabbed the mouse -> stop the agent."""

    TOLERANCE_PT = 24.0

    def __init__(self) -> None:
        self.expected: tuple[float, float] | None = None

    def check(self) -> None:
        if self.expected is None:
            return
        cx, cy = desktop.cursor()
        if math.hypot(cx - self.expected[0], cy - self.expected[1]) > self.TOLERANCE_PT:
            raise safety.Blocked("user.interrupted", "The user moved the mouse; stopping.")

    def settle(self) -> None:
        self.expected = desktop.cursor()


# ----------------------------------------------------------------------------- grounding step


async def resolve(name: str, args: dict[str, Any], frame: Image.Image,
                  geo: desktop.Geometry | None = None, pid: int = 0) -> dict[str, Any]:
    """Return a copy of `args` with `target`s replaced by picture coordinates.
    Raises safety.Blocked('target.not_found') if the element cannot be located."""
    a = dict(args)

    async def point(desc: str) -> tuple[int, int]:
        try:
            return await grounding.locate(frame, desc, geo=geo, pid=pid)
        except LookupError as e:
            raise safety.Blocked("target.not_found", f"Could not find {desc!r} on screen.") from e

    if name in ("click", "move", "scroll"):
        has_xy = a.get("x") is not None and a.get("y") is not None
        if a.get("target") and not has_xy:
            a["x"], a["y"] = await point(a["target"])
        elif not has_xy:
            if name != "scroll":
                raise ValueError(f"{name} needs `target` (or x and y)")
            cx, cy = frame.width // 2, frame.height // 2
            if geo is not None and (b := desktop.frontmost_app().get("bounds")):
                wx, wy = geo.to_image(b[0] + b[2] / 2, b[1] + b[3] / 2)
                if 0 <= wx < frame.width and 0 <= wy < frame.height:
                    cx, cy = wx, wy
            a["x"], a["y"] = cx, cy
    elif name == "drag" and not a.get("path"):
        if not (a.get("from_target") and a.get("to_target")):
            raise ValueError("drag needs from_target and to_target (or path)")
        a["path"] = [list(await point(a["from_target"])), list(await point(a["to_target"]))]
    return a


# ----------------------------------------------------------------------------- execution


def execute(name: str, args: dict[str, Any], geo: desktop.Geometry,
            guard: InterruptGuard | None = None) -> dict[str, Any]:
    """Run one already-resolved action (coordinates in picture pixels). Blocking."""
    from . import telemetry

    t0 = time.perf_counter()
    result = _execute(name, args, geo, guard)
    telemetry.event("action.exec", ms=round((time.perf_counter() - t0) * 1000, 1),
                    ok=result["status"] == "ok", action=name, status=result["status"],
                    code=result.get("code"), x=args.get("x"), y=args.get("y"))
    return result


def _execute(name: str, args: dict[str, Any], geo: desktop.Geometry,
             guard: InterruptGuard | None = None) -> dict[str, Any]:
    try:
        if guard:
            guard.check()
        if name in _MOUSE or name in _TYPING:
            safety.check_target(desktop.frontmost_app(), typing=name in _TYPING,
                                secure_input=desktop.secure_input_enabled())
        out = _dispatch(name, args, geo)
        result: dict[str, Any] = {"status": "ok"}
        if out:
            result["output"] = out
        return result
    except safety.Blocked as b:
        return error(b)
    except (ValueError, KeyError, TypeError) as e:
        return {"status": "error", "code": "invalid.args", "output": str(e)}
    except Exception as e:  # noqa: BLE001 - surfaced to the model, not swallowed
        return {"status": "error", "code": "exec.failed", "output": str(e)}
    finally:
        if guard:
            guard.settle()


def error(b: safety.Blocked) -> dict[str, Any]:
    return {"status": "error", "code": b.code, "output": str(b)}


def _dispatch(name: str, a: dict[str, Any], geo: desktop.Geometry) -> str | None:
    if name == "click":
        x, y = geo.to_screen(a["x"], a["y"])
        desktop.click(x, y, a.get("button", "left"), int(a.get("count", 1)), a.get("modifiers"))
        return f"clicked at ({round(a['x'])},{round(a['y'])})"
    if name == "move":
        desktop.move(*geo.to_screen(a["x"], a["y"]))
        return f"pointer at ({round(a['x'])},{round(a['y'])})"
    if name == "drag":
        pts = [geo.to_screen(p[0], p[1]) for p in a["path"]]
        if len(pts) < 2:
            raise ValueError("drag needs at least 2 points")
        desktop.drag(pts)
        return f"dragged {a['path'][0]} -> {a['path'][-1]}"
    if name == "scroll":
        x, y = geo.to_screen(a["x"], a["y"])
        desktop.scroll(x, y, round(a.get("dx", 0) * geo.scale), round(a.get("dy", 0) * geo.scale))
    elif name == "type_text":
        desktop.type_text(str(a["text"]))
    elif name == "press_keys":
        for _ in range(int(a.get("repeat", 1))):
            desktop.press(str(a["keys"]))
    elif name == "wait":
        time.sleep(min(10000, max(50, int(a["ms"]))) / 1000)
    elif name == "open_app":
        stamp = desktop.frame_stamp()
        desktop.open_app(str(a["name"]))
        desktop.wait_settled(before=stamp, quiet_ms=100.0, min_ms=60.0,
                             max_wait_first_ms=350.0, max_ms=1200.0)
    elif name == "open_url":
        stamp = desktop.frame_stamp()
        desktop.open_url(str(a["url"]))
        desktop.wait_settled(before=stamp, quiet_ms=120.0, min_ms=80.0,
                             max_wait_first_ms=450.0, max_ms=1500.0)
    else:
        raise ValueError(f"unknown action {name!r}")
    return None


def observation_text(geo: desktop.Geometry) -> str:
    """Text that rides along with every screenshot (Skydive appends similar feedback per frame)."""
    app = desktop.frontmost_app()
    cx, cy = geo.to_image(*desktop.cursor())
    title = f' — "{app["window_title"]}"' if app["window_title"] else ""
    on = 0 <= cx < geo.img_w and 0 <= cy < geo.img_h
    ptr = f"Pointer at ({cx},{cy})." if on else "Pointer is on another display."
    hidden = ""
    try:
        from . import sck_capture

        if sck_capture._stream is not None and sck_capture._stream.excluded:
            hidden = (" Windows of these apps are hidden from screenshots (shown as wallpaper): "
                      + ", ".join(sck_capture._stream.excluded) + ".")
    except Exception:  # noqa: BLE001
        pass
    return (f"Screenshot {geo.img_w}x{geo.img_h}px. {ptr} "
            f"Frontmost app: {app['name']} [{app['bundle_id']}]{title}.{hidden}")
