"""Command-line entry: `copilot-skydive task "..."`, `status`, `screenshot`, `probe`."""

from __future__ import annotations

import argparse
import asyncio
import json
import sys

from dotenv import load_dotenv


def main() -> None:
    load_dotenv()
    p = argparse.ArgumentParser(prog="copilot-skydive")
    sub = p.add_subparsers(dest="cmd", required=True)
    t = sub.add_parser("task", help="run a computer-use task with gpt-realtime")
    t.add_argument("instruction")
    t.add_argument("--max-steps", type=int, default=40)
    sub.add_parser("status", help="permissions, display, frontmost app, config")
    s = sub.add_parser("screenshot", help="save the picture the model would see")
    s.add_argument("-o", "--out", default="skydive-screenshot.jpg")
    s.add_argument("--grid", action="store_true")
    sub.add_parser("probe", help="connect to the realtime model and ask about the screen")
    tl = sub.add_parser("telemetry", help="summarize telemetry logs (~/Library/Logs/copilot-skydive)")
    tl.add_argument("files", nargs="*")
    tl.add_argument("--last", type=int, default=1, help="use the N most recent sessions")
    v = sub.add_parser("voice", help="voice session with on-screen overlay (Skydive-style)")
    v.add_argument("--audio-file", help="PCM16 24kHz mono file instead of the microphone (testing)")
    v.add_argument("--once", action="store_true", help="exit after the first final reply")
    vg = v.add_mutually_exclusive_group()
    vg.add_argument(
        "--text-only",
        "--no-voice",
        dest="voice_enabled",
        action="store_false",
        default=None,
        help="start with voice/microphone disabled (text-only mode)",
    )
    vg.add_argument(
        "--voice",
        dest="voice_enabled",
        action="store_true",
        default=None,
        help="start with voice/microphone enabled (overrides saved preference)",
    )
    a = p.parse_args()

    from . import desktop

    if a.cmd == "telemetry":
        from pathlib import Path

        from . import telemetry

        files = [Path(f) for f in a.files] or telemetry.latest_files(a.last)
        print(telemetry.report(files))
        return
    if a.cmd == "voice":
        from . import voice

        voice.main(a.audio_file, a.once, voice_enabled=a.voice_enabled)
        return
    if a.cmd == "status":
        print(json.dumps(status(), indent=2, ensure_ascii=False))
    elif a.cmd == "screenshot":
        jpeg, geo, im = desktop.capture_frame()
        if a.grid:
            desktop.draw_grid(im).save(a.out, "JPEG", quality=80)
        else:
            open(a.out, "wb").write(jpeg)
        print(f"saved {a.out} ({geo.img_w}x{geo.img_h})")
    elif a.cmd == "probe":
        from . import realtime

        print(json.dumps(asyncio.run(realtime.probe()), indent=2, ensure_ascii=False)[:4000])
    elif a.cmd == "task":
        from . import local_ground, realtime, telemetry

        telemetry.start("task")
        desktop.warm_capture()
        local_ground.prewarm()
        from . import grounding

        grounding.warm_local_model()
        res = asyncio.run(realtime.run_task(a.instruction, a.max_steps, log=print))
        print(json.dumps(res.__dict__, indent=2, ensure_ascii=False))
        sys.exit(0 if res.success else 1)


def status() -> dict:
    import os

    from . import desktop, voice

    return {
        "permissions": desktop.permissions(),
        "geometry": desktop.geometry().__dict__,
        "frontmost": desktop.frontmost_app(),
        "realtime": os.environ.get("AZURE_OPENAI_REALTIME_DEPLOYMENT") or os.environ.get("SKYDIVE_MODEL"),
        "endpoint": os.environ.get("AZURE_OPENAI_ENDPOINT") or "api.openai.com",
        "grounder": os.environ.get("SKYDIVE_GROUNDER"),
        "local_grounding": os.environ.get("SKYDIVE_LOCAL_GROUNDING", "1") == "1",
        "voice_enabled": voice.resolve_voice_enabled(),
    }


if __name__ == "__main__":
    main()
