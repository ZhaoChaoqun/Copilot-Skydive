"""MCP adapter (GitHub Copilot agent mode / Copilot CLI / any MCP client).

- `skydive_task`: hand a whole goal to the gpt-realtime agent (Skydive-style).
- primitive tools (`screenshot`, `click`, ...): let the client's own model drive, with the same
  grounding (`target`) and guard rails.
"""

from __future__ import annotations

import asyncio
import json
from typing import Any

from dotenv import load_dotenv
from mcp.server.fastmcp import Context, FastMCP, Image

from . import actions, desktop, grounding, local_ground, realtime

load_dotenv()

mcp = FastMCP(
    "skydive",
    instructions=(
        "Operate the user's Mac. Prefer `skydive_task` for multi-step UI goals. For manual "
        "control call `screenshot` first; pointer tools take `target` (a visual description, "
        "quote visible labels) or x/y in the latest screenshot's pixels."
    ),
)

_last: dict[str, Any] = {}


def _frame() -> tuple[desktop.Geometry, Any, int]:
    jpeg, geo, im = desktop.capture_frame()
    _last.update(jpeg=jpeg, geo=geo, im=im)
    return geo, im, desktop.frontmost_app()["pid"]


async def _act(name: str, args: dict[str, Any], return_screenshot: bool) -> list:
    geo, im, pid = await asyncio.to_thread(_frame)
    try:
        resolved = await actions.resolve(name, args, im, geo, pid)
        result = await asyncio.to_thread(actions.execute, name, resolved, geo)
    except Exception as e:  # noqa: BLE001
        result = {"status": "error", "code": getattr(e, "code", "invalid.args"), "output": str(e)}
    out: list = [json.dumps(result, ensure_ascii=False)]
    if return_screenshot:
        await asyncio.sleep(0.4)
        geo, _, _ = await asyncio.to_thread(_frame)
        out += [actions.observation_text(geo), Image(data=_last["jpeg"], format="jpeg")]
    return out


@mcp.tool()
async def skydive_task(instruction: str, ctx: Context, max_steps: int = 40) -> str:
    """Run a multi-step Mac UI task with the Skydive agent (gpt-realtime + grounding). Blocks until
    done; the user can interrupt by moving the mouse. Returns a JSON summary."""
    await asyncio.to_thread(local_ground.prewarm)
    await asyncio.to_thread(grounding.warm_local_model)

    async def progress(step: int, total: int) -> None:
        await ctx.report_progress(step, total)

    res = await realtime.run_task(instruction, max_steps,
                                  log=lambda s: asyncio.get_running_loop().create_task(ctx.info(s)),
                                  progress=progress)
    return json.dumps(res.__dict__, ensure_ascii=False)


@mcp.tool()
async def screenshot() -> list:
    """Capture the main display as the model sees it (pixel space for x/y arguments)."""
    geo, _, _ = await asyncio.to_thread(_frame)
    return [actions.observation_text(geo), Image(data=_last["jpeg"], format="jpeg")]


@mcp.tool()
async def click(target: str = "", x: float | None = None, y: float | None = None,
                button: str = "left", count: int = 1, return_screenshot: bool = True) -> list:
    """Click an element described by `target` (e.g. 'the "Send" button') or at x/y pixels."""
    return await _act("click", {"target": target, "x": x, "y": y, "button": button,
                                "count": count}, return_screenshot)


@mcp.tool()
async def scroll(target: str = "", dy: int = 400, dx: int = 0,
                 return_screenshot: bool = True) -> list:
    """Scroll the area under `target` (screen center if empty). dy>0 scrolls down."""
    return await _act("scroll", {"target": target, "dx": dx, "dy": dy}, return_screenshot)


@mcp.tool()
async def type_text(text: str, return_screenshot: bool = False) -> list:
    """Type text into the focused field. '\\n' presses Return."""
    return await _act("type_text", {"text": text}, return_screenshot)


@mcp.tool()
async def press_keys(keys: str, repeat: int = 1, return_screenshot: bool = True) -> list:
    """Press a key or chord such as 'cmd+l', 'return', 'esc'."""
    return await _act("press_keys", {"keys": keys, "repeat": repeat}, return_screenshot)


@mcp.tool()
async def open_app(name: str, return_screenshot: bool = True) -> list:
    """Launch or activate an app by name or bundle id."""
    return await _act("open_app", {"name": name}, return_screenshot)


def main() -> None:
    from . import telemetry

    telemetry.start("mcp")
    mcp.run()


if __name__ == "__main__":
    main()
