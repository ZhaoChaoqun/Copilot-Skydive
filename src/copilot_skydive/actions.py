"""Action schema + executor shared by the realtime agent (function calling) and the MCP tools.

Two-tier pointing: the realtime model names *what* to hit (`target`, a short visual
description); `grounding.locate` turns that into picture pixels with a vision model. Raw `x`/`y`
are still accepted (Copilot's own model may supply them), but measured realtime-2.1 accuracy on
raw coordinates is poor, so its prompt asks for `target`.

Results mirror Skydive's `computer.command.results`: {"status": "ok"|"error", "code"?, "output"?}
with `code` matching ^[a-z][a-z0-9._-]{0,31}$.
"""

from __future__ import annotations

import inspect
import json
import math
import re
import sys
import time
from typing import Any

from PIL import Image

from . import desktop, grounding, safety

_TARGET = {
    "target": {
        "type": "string",
        "description": "Visible label in quotes + position if ambiguous, e.g. '\"Send\" button', "
                       "'\"21\" in left mini calendar', or '#12' from inspect_ui.",
    },
    "x": {"type": "number"},
    "y": {"type": "number"},
}

# OpenAI Realtime function-tool definitions (GA shape: {"type":"function","name",...}).
TOOLS: list[dict[str, Any]] = [
    {
        "type": "function",
        "name": "click",
        "description": "Click an element by visual `target`, `element_id` from inspect_ui, or "
                       "`target: \"#12\"` (count=2 double-clicks).",
        "parameters": {
            "type": "object",
            "properties": {
                **_TARGET,
                "element_id": {
                    "type": "integer",
                    "description": "Numeric element ID returned by inspect_ui (preferred when available).",
                },
                "button": {"type": "string", "enum": ["left", "right", "middle"]},
                "count": {"type": "integer", "minimum": 1, "maximum": 3},
                "modifiers": {"type": "array", "items": {"type": "string",
                              "enum": ["cmd", "shift", "alt", "ctrl"]}},
            },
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

INSPECT_UI_TOOL: dict[str, Any] = {
    "type": "function",
    "name": "inspect_ui",
    "description": "Inspect interactive UI controls, focused element, labels, placeholders, and "
                   "keyboard shortcuts in the active app window. Returns compact #id entries usable "
                   "with click(element_id=...) or click(target='#id').",
    "parameters": {
        "type": "object",
        "properties": {
            "query": {
                "type": "string",
                "description": "Optional text filter to narrow returned UI controls.",
            },
            "region": {
                "type": "array",
                "items": {"type": "number"},
                "minItems": 4,
                "maxItems": 4,
                "description": "Optional [x0, y0, x1, y1] bounding box in picture pixels.",
            },
            "max_elements": {
                "type": "integer",
                "minimum": 1,
                "maximum": 200,
                "description": "Maximum number of interactive elements to return (default 80).",
            },
        },
    },
}

MENU_ACTION_TOOL: dict[str, Any] = {
    "type": "function",
    "name": "menu_action",
    "description": "List or click items in the active app's macOS menu bar (e.g. 'File > New Window').",
    "parameters": {
        "type": "object",
        "properties": {
            "action": {"type": "string", "enum": ["list", "click"]},
            "path": {
                "type": "string",
                "description": "Menu item path separated by ' > ', required when action='click'.",
            },
        },
        "required": ["action"],
    },
}

MANAGE_WINDOWS_TOOL: dict[str, Any] = {
    "type": "function",
    "name": "manage_windows",
    "description": "List visible windows across displays or focus a specific app/window.",
    "parameters": {
        "type": "object",
        "properties": {
            "action": {"type": "string", "enum": ["list", "focus"]},
            "app": {
                "type": "string",
                "description": "App name or bundle id to focus (required when action='focus').",
            },
            "title_contains": {
                "type": "string",
                "description": "Optional window title substring when focusing a specific window.",
            },
        },
        "required": ["action"],
    },
}

UI_TOOLS: list[dict[str, Any]] = [INSPECT_UI_TOOL, MENU_ACTION_TOOL, MANAGE_WINDOWS_TOOL]
UI_TOOL_NAMES = {"inspect_ui", "menu_action", "manage_windows"}

FINISH_TOOL: dict[str, Any] = {
    "type": "function",
    "name": "finish",
    "description": "End the task. Call exactly once when the goal is done, impossible, or blocked.",
    "parameters": {
        "type": "object",
        "properties": {
            "success": {"type": "boolean"},
            "summary": {"type": "string", "description": "What was done / outcome."},
        },
        "required": ["success", "summary"],
    },
}

_MOUSE = {"click", "move", "drag", "scroll"}
_TYPING = {"type_text", "press_keys"}
MUTATING_ACTIONS = {"click", "drag", "scroll", "type_text", "press_keys", "open_app", "open_url"}
NO_EFFECT_ACTIONS = {"click", "scroll", "press_keys", "type_text"}
NO_EFFECT_HINT = (
    "Screen did not change. Do NOT assume this succeeded — verify the new screenshot, "
    "inspect_ui, or try a keyboard shortcut / search bar / menu_action."
)
_ELEM_ID_RE = re.compile(r"^\s*#(\d+)\s*$")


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


def _import_ui_tree():
    if "copilot_skydive.ui_tree" in sys.modules:
        return sys.modules["copilot_skydive.ui_tree"]
    try:
        from . import ui_tree

        return ui_tree
    except ImportError:
        return None


def _element_xy(el: dict[str, Any]) -> tuple[int, int] | None:
    """Extract picture-space (x, y) center from a cached ui_tree element dict."""
    if (c := el.get("center")) is not None and len(c) == 2:
        return round(float(c[0])), round(float(c[1]))
    if el.get("cx") is not None and el.get("cy") is not None:
        return round(float(el["cx"])), round(float(el["cy"]))
    box = el.get("box") or el.get("bbox")
    if box is not None and len(box) == 4:
        return round((float(box[0]) + float(box[2])) / 2), round((float(box[1]) + float(box[3])) / 2)
    if el.get("x") is not None and el.get("y") is not None:
        return round(float(el["x"])), round(float(el["y"]))
    return None


def _locate_kwargs(
    geo: desktop.Geometry | None,
    pid: int,
    escalate: bool,
    exclude_coords: list[tuple[int, int]] | None,
) -> dict[str, Any]:
    kwargs: dict[str, Any] = {"geo": geo, "pid": pid}
    if not escalate and not exclude_coords:
        return kwargs
    try:
        params = inspect.signature(grounding.locate).parameters
        has_varkw = any(p.kind == inspect.Parameter.VAR_KEYWORD for p in params.values())
        if escalate and ("escalate" in params or has_varkw):
            kwargs["escalate"] = True
        if exclude_coords and ("exclude_coords" in params or has_varkw):
            kwargs["exclude_coords"] = list(exclude_coords)
    except (TypeError, ValueError):
        pass
    return kwargs


async def resolve(
    name: str,
    args: dict[str, Any],
    frame: Image.Image,
    geo: desktop.Geometry | None = None,
    pid: int = 0,
    escalate: bool = False,
    exclude_coords: list[tuple[int, int]] | None = None,
) -> dict[str, Any]:
    """Return a copy of `args` with `target`s / `element_id` replaced by picture coordinates.
    Raises safety.Blocked('target.not_found') if the element cannot be located."""
    a = dict(args)

    async def point(desc: str) -> tuple[int, int]:
        kwargs = _locate_kwargs(geo, pid, escalate, exclude_coords)
        try:
            return await grounding.locate(frame, desc, **kwargs)
        except LookupError as e:
            raise safety.Blocked("target.not_found", f"Could not find {desc!r} on screen.") from e

    if name in ("click", "move", "scroll"):
        has_xy = a.get("x") is not None and a.get("y") is not None
        elem_id: int | None = None
        target_is_ref = False
        if name == "click" and not has_xy:
            if a.get("element_id") is not None:
                elem_id = int(a["element_id"])
            elif isinstance(a.get("target"), str) and (m := _ELEM_ID_RE.match(a["target"])):
                elem_id = int(m.group(1))
                target_is_ref = True
        if elem_id is not None and not has_xy:
            ui_tree = _import_ui_tree()
            el = ui_tree.get_cached_element(pid, elem_id) if ui_tree is not None else None
            if el is not None:
                xy = _element_xy(el)
                if xy is not None:
                    a["x"], a["y"] = xy
                    grounding.last_source = f"ui_tree:#{elem_id}"
                    box = el.get("box") or el.get("bbox")
                    grounding.last_box = (
                        tuple(float(v) for v in box)
                        if box is not None and len(box) == 4
                        else None
                    )
                    return a
            if a.get("target") and not target_is_ref:
                a["x"], a["y"] = await point(str(a["target"]))
                return a
            if ui_tree is None:
                a["x"], a["y"] = await point(f"#{elem_id}")
                return a
            raise safety.Blocked(
                "target.not_found",
                f"Element #{elem_id} was not found in cached UI elements. Call inspect_ui again.",
            )
        if a.get("target") and not has_xy:
            a["x"], a["y"] = await point(str(a["target"]))
        elif not has_xy:
            if name != "scroll":
                raise ValueError(f"{name} needs `target`, `element_id`, or `x` and `y`")
            cx, cy = frame.width // 2, frame.height // 2
            if geo is not None and (b := desktop.frontmost_app().get("bounds")):
                wx, wy = geo.to_image(b[0] + b[2] / 2, b[1] + b[3] / 2)
                if 0 <= wx < frame.width and 0 <= wy < frame.height:
                    cx, cy = wx, wy
            a["x"], a["y"] = cx, cy
            grounding.last_box = None
        else:
            grounding.last_box = None
    elif name == "drag" and not a.get("path"):
        if not (a.get("from_target") and a.get("to_target")):
            raise ValueError("drag needs from_target and to_target (or path)")
        a["path"] = [list(await point(a["from_target"])), list(await point(a["to_target"]))]
    return a


# ----------------------------------------------------------------------------- UI / window / feedback helpers


def is_mutating(name: str, args: dict[str, Any]) -> bool:
    """True when an action mutates UI/window state and should trigger settle + feedback checks."""
    if name in MUTATING_ACTIONS:
        return True
    if name == "menu_action":
        return str(args.get("action") or "").strip().lower() == "click"
    if name == "manage_windows":
        return str(args.get("action") or "").strip().lower() == "focus"
    return False


def frontmost_summary(app: dict[str, Any] | None = None) -> str:
    info = app if app is not None else desktop.frontmost_app()
    name = str(info.get("name") or "")
    title = str(info.get("window_title") or "")
    return f'{name} — "{title}"' if title else name


def hit_element_at(pid: int, geo: desktop.Geometry, x: float, y: float) -> dict[str, Any] | None:
    """Return AX element info at picture pixels (x, y), or None if unavailable."""
    ui_tree = _import_ui_tree()
    if ui_tree is None:
        return None
    fn = getattr(ui_tree, "element_at", None)
    if fn is None:
        return None
    try:
        return fn(pid, geo, x, y)
    except Exception:  # noqa: BLE001 - diagnostic feedback should never crash execution
        return None


def enrich_feedback(
    name: str,
    result: dict[str, Any],
    *,
    changed: bool,
    hit: dict[str, Any] | None = None,
    frontmost_after: str | None = None,
) -> dict[str, Any]:
    """Attach closed-loop execution feedback to a completed action result."""
    result["ui_changed"] = bool(changed)
    if hit is not None:
        result["hit_element"] = hit
    if frontmost_after:
        result["frontmost_after"] = frontmost_after
    if not changed and name in NO_EFFECT_ACTIONS:
        result["status"] = "no_effect"
        result["warning"] = NO_EFFECT_HINT
    return result


def run_inspect_ui(args: dict[str, Any], geo: desktop.Geometry, pid: int) -> dict[str, Any]:
    """Shared handler for `inspect_ui` tool calls."""
    from . import telemetry

    t0 = time.perf_counter()
    try:
        ui_tree = _import_ui_tree()
        if ui_tree is None:
            return {
                "status": "error",
                "code": "ui_tree.unavailable",
                "output": "UI inspection module (ui_tree) is not available.",
            }
        max_elements = max(1, min(200, int(args.get("max_elements") or 80)))
        region = args.get("region")
        if region is not None:
            if not isinstance(region, (list, tuple)) or len(region) != 4:
                raise ValueError("region must be [x0, y0, x1, y1]")
            region = [float(v) for v in region]
        query = str(args["query"]) if args.get("query") is not None else None
        res = ui_tree.inspect_ui(pid, geo, max_elements=max_elements, region=region, query=query)
        ok = bool(res.get("ok", True)) if isinstance(res, dict) else False
        telemetry.event(
            "action.inspect_ui",
            ms=round((time.perf_counter() - t0) * 1000, 1),
            ok=ok,
            pid=pid,
            query=query,
            count=len(res.get("elements") or []) if isinstance(res, dict) else 0,
        )
        if not ok:
            return {
                "status": "error",
                "code": (res.get("code") if isinstance(res, dict) else None) or "inspect_ui.failed",
                "output": (res.get("error") or res.get("text") if isinstance(res, dict) else None)
                          or "Failed to inspect active window UI.",
            }
        text = res.get("text") or ""
        if not text and res.get("elements"):
            text = json.dumps(res["elements"], ensure_ascii=False)
        out: dict[str, Any] = {
            "status": "ok",
            "count": len(res.get("elements") or []),
            "output": text,
        }
        for k in ("app", "window_title", "focused"):
            if res.get(k) is not None:
                out[k] = res[k]
        return out
    except safety.Blocked as b:
        return error(b)
    except (ValueError, KeyError, TypeError) as e:
        return {"status": "error", "code": "invalid.args", "output": str(e)}
    except Exception as e:  # noqa: BLE001
        return {"status": "error", "code": "exec.failed", "output": str(e)}


def run_menu_action(args: dict[str, Any], pid: int) -> dict[str, Any]:
    """Shared handler for `menu_action` tool calls."""
    from . import telemetry

    t0 = time.perf_counter()
    action = str(args.get("action") or "").strip().lower()
    path = str(args.get("path") or "").strip()
    try:
        ui_tree = _import_ui_tree()
        if ui_tree is None:
            return {
                "status": "error",
                "code": "ui_tree.unavailable",
                "output": "Menu bar module (ui_tree) is not available.",
            }
        if action == "list":
            menus = ui_tree.list_menus(pid)
            telemetry.event(
                "action.menu",
                ms=round((time.perf_counter() - t0) * 1000, 1),
                ok=True,
                menu_action="list",
                count=len(menus),
            )
            return {"status": "ok", "menus": menus, "count": len(menus)}
        if action == "click":
            if not path:
                raise ValueError("menu_action(action='click') requires `path`, e.g. 'File > New Window'")
            res = ui_tree.click_menu(pid, path)
            ok = res.get("ok", True) if isinstance(res, dict) else bool(res)
            telemetry.event(
                "action.menu",
                ms=round((time.perf_counter() - t0) * 1000, 1),
                ok=bool(ok),
                menu_action="click",
                target=path,
            )
            if not ok:
                return {
                    "status": "error",
                    "code": (res.get("code") if isinstance(res, dict) else None) or "menu.not_found",
                    "output": (res.get("error") or res.get("output") if isinstance(res, dict) else None)
                              or f"Menu item not found: {path}",
                }
            out: dict[str, Any] = {
                "status": "ok",
                "output": (res.get("output") if isinstance(res, dict) else None)
                          or f"clicked menu {path}",
            }
            if isinstance(res, dict):
                for k, v in res.items():
                    if k not in ("ok", "output", "status"):
                        out[k] = v
            return out
        raise ValueError(f"menu_action `action` must be 'list' or 'click', got {action!r}")
    except safety.Blocked as b:
        return error(b)
    except (ValueError, KeyError, TypeError) as e:
        return {"status": "error", "code": "invalid.args", "output": str(e)}
    except Exception as e:  # noqa: BLE001
        return {"status": "error", "code": "exec.failed", "output": str(e)}


def run_manage_windows(args: dict[str, Any]) -> dict[str, Any]:
    """Shared handler for `manage_windows` tool calls."""
    from . import telemetry

    t0 = time.perf_counter()
    action = str(args.get("action") or "").strip().lower()
    try:
        if action == "list":
            list_fn = getattr(desktop, "list_windows", None)
            if list_fn is None:
                return {
                    "status": "error",
                    "code": "windows.unavailable",
                    "output": "desktop.list_windows is not available.",
                }
            wins = list_fn()
            telemetry.event(
                "action.windows",
                ms=round((time.perf_counter() - t0) * 1000, 1),
                ok=True,
                window_action="list",
                count=len(wins),
            )
            return {"status": "ok", "windows": wins, "count": len(wins)}
        if action == "focus":
            app = str(args.get("app") or "").strip()
            if not app:
                raise ValueError("manage_windows(action='focus') requires `app`")
            title_contains = args.get("title_contains")
            if title_contains is not None:
                title_contains = str(title_contains)
            focus_fn = getattr(desktop, "focus_window", None)
            if focus_fn is not None:
                res = focus_fn(app, title_contains=title_contains)
                ok = res.get("ok", True) if isinstance(res, dict) else bool(res)
                telemetry.event(
                    "action.windows",
                    ms=round((time.perf_counter() - t0) * 1000, 1),
                    ok=bool(ok),
                    window_action="focus",
                    app=app,
                )
                if not ok:
                    return {
                        "status": "error",
                        "code": (res.get("code") if isinstance(res, dict) else None) or "window.not_found",
                        "output": (res.get("error") or res.get("output") if isinstance(res, dict) else None)
                                  or f"Could not focus window for {app!r}.",
                    }
                out: dict[str, Any] = {
                    "status": "ok",
                    "output": (res.get("output") if isinstance(res, dict) else None)
                              or f"focused {app}",
                }
                if isinstance(res, dict):
                    for k, v in res.items():
                        if k not in ("ok", "output", "status"):
                            out[k] = v
                return out
            desktop.open_app(app)
            telemetry.event(
                "action.windows",
                ms=round((time.perf_counter() - t0) * 1000, 1),
                ok=True,
                window_action="focus",
                app=app,
            )
            return {"status": "ok", "output": f"activated {app}"}
        raise ValueError(f"manage_windows `action` must be 'list' or 'focus', got {action!r}")
    except safety.Blocked as b:
        return error(b)
    except (ValueError, KeyError, TypeError) as e:
        return {"status": "error", "code": "invalid.args", "output": str(e)}
    except Exception as e:  # noqa: BLE001
        return {"status": "error", "code": "exec.failed", "output": str(e)}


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
