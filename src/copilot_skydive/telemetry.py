"""Per-step telemetry (modelled on Skydive's `telemetry.report` / CommandTiming:
capture_to_ready_ms, ready_to_start_ms, execution_ms, TTFT ...).

Every session appends JSON lines to ~/Library/Logs/copilot-skydive/<start>-<kind>-<id>.jsonl:

    {"ts": 1797..., "t_ms": 1234.5, "sid": "...", "turn": 3, "name": "ground", "ms": 702.1,
     "ok": true, ...fields}

`name` is a dotted span/event name (see README "Telemetry"). Spans carry `ms`; point events
don't. Env: SKYDIVE_TELEMETRY=0 disables, SKYDIVE_TELEMETRY_DIR overrides the folder,
SKYDIVE_TELEMETRY_TEXT=0 drops free text (transcripts, replies, targets) from the log.
"""

from __future__ import annotations

import json
import os
import threading
import time
import uuid
from contextlib import contextmanager
from pathlib import Path
from typing import Any, Iterator

DEFAULT_DIR = Path.home() / "Library" / "Logs" / "copilot-skydive"
_TEXT_FIELDS = {"text", "transcript", "reply", "target", "instruction", "summary", "message"}


class Telemetry:
    def __init__(self, kind: str = "adhoc") -> None:
        self.enabled = os.environ.get("SKYDIVE_TELEMETRY", "1") != "0"
        self.keep_text = os.environ.get("SKYDIVE_TELEMETRY_TEXT", "1") != "0"
        self.sid = uuid.uuid4().hex[:10]
        self.kind = kind
        self.turn = 0
        self.t0 = time.monotonic()
        self._lock = threading.Lock()
        self.path: Path | None = None
        if self.enabled:
            d = Path(os.environ.get("SKYDIVE_TELEMETRY_DIR") or DEFAULT_DIR)
            d.mkdir(parents=True, exist_ok=True)
            self.path = d / f"{time.strftime('%Y%m%d-%H%M%S')}-{kind}-{self.sid}.jsonl"

    # ------------------------------------------------------------------ core

    def event(self, name: str, **fields: Any) -> None:
        if not self.enabled or self.path is None:
            return
        rec: dict[str, Any] = {
            "ts": round(time.time(), 3),
            "t_ms": round((time.monotonic() - self.t0) * 1000, 1),
            "sid": self.sid,
            "turn": self.turn,
            "name": name,
        }
        for k, v in fields.items():
            if v is None:
                continue
            if k in _TEXT_FIELDS:
                if not self.keep_text:
                    continue
                v = str(v)[:500]
            rec[k] = v
        line = json.dumps(rec, ensure_ascii=False, default=str)
        with self._lock, open(self.path, "a", encoding="utf-8") as f:
            f.write(line + "\n")

    @contextmanager
    def span(self, name: str, **fields: Any) -> Iterator[dict[str, Any]]:
        """Time a block. Mutate the yielded dict to add result fields."""
        extra: dict[str, Any] = {}
        t = time.perf_counter()
        ok = True
        try:
            yield extra
        except BaseException as e:
            ok = False
            extra.setdefault("error", f"{type(e).__name__}: {e}"[:300])
            raise
        finally:
            self.event(name, ms=round((time.perf_counter() - t) * 1000, 1), ok=ok, **fields, **extra)

    def new_turn(self, **fields: Any) -> int:
        self.turn += 1
        self.event("turn.start", **fields)
        return self.turn


_current = Telemetry.__new__(Telemetry)  # disabled placeholder until a session starts
_current.enabled = False
_current.path = None
_current.turn = 0
_current.t0 = time.monotonic()
_current.sid = "none"


def start(kind: str) -> Telemetry:
    """Begin a new telemetry session (one file) and make it current."""
    global _current
    _current = Telemetry(kind)
    _current.event("session.start", kind=kind, pid=os.getpid())
    return _current


def current() -> Telemetry:
    return _current


def event(name: str, **fields: Any) -> None:
    _current.event(name, **fields)


def span(name: str, **fields: Any):
    return _current.span(name, **fields)


# ---------------------------------------------------------------------- report


def _pct(xs: list[float], p: float) -> float:
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(round(p * (len(xs) - 1))))] if xs else float("nan")


def report(paths: list[Path]) -> str:
    recs: list[dict[str, Any]] = []
    for p in paths:
        with open(p, encoding="utf-8") as f:
            recs += [json.loads(line) for line in f if line.strip()]
    if not recs:
        return "no telemetry records"
    out: list[str] = [f"{len(paths)} file(s), {len(recs)} records\n", "== spans (ms)",
                      f"{'name':34s} {'n':>5s} {'p50':>8s} {'p90':>8s} {'max':>8s} {'err':>4s}"]
    by: dict[str, list[dict[str, Any]]] = {}
    for r in recs:
        if "ms" in r:
            by.setdefault(r["name"], []).append(r)
    for name in sorted(by):
        ms = [r["ms"] for r in by[name]]
        err = sum(1 for r in by[name] if not r.get("ok", True) or r.get("status") == "error")
        out.append(f"{name:34s} {len(ms):5d} {_pct(ms, .5):8.0f} {_pct(ms, .9):8.0f} {max(ms):8.0f} {err:4d}")

    # breakdowns
    src: dict[str, list[float]] = {}
    for r in by.get("ground", []):
        src.setdefault(str(r.get("source")), []).append(r["ms"])
    if src:
        out += ["", "== grounding by source", *[f"{k:40s} n={len(v):3d} p50={_pct(v, .5):6.0f} ms"
                                             for k, v in sorted(src.items())]]
    resp = by.get("model.response", [])
    if resp:
        tok_in = sum(r.get("input_tokens", 0) for r in resp)
        tok_out = sum(r.get("output_tokens", 0) for r in resp)
        img = sum(r.get("image_tokens", 0) for r in resp)
        aud = sum(r.get("audio_tokens", 0) for r in resp)
        cached = sum(r.get("cached_tokens", 0) for r in resp)
        ttft = [r["ttft_ms"] for r in resp if r.get("ttft_ms") is not None]
        out += ["", "== model", f"responses={len(resp)}  TTFT p50={_pct(ttft, .5):.0f} ms p90={_pct(ttft, .9):.0f} ms",
                f"tokens in={tok_in} (image={img}, audio={aud}, cached={cached}) out={tok_out}"]
    acts: dict[str, list[dict[str, Any]]] = {}
    for r in by.get("action.exec", []):
        acts.setdefault(r.get("action", "?"), []).append(r)
    if acts:
        out += ["", "== actions"]
        for k, v in sorted(acts.items()):
            bad = [r.get("code") for r in v if r.get("status") != "ok"]
            out.append(f"{k:14s} n={len(v):3d} p50={_pct([r['ms'] for r in v], .5):6.0f} ms  errors={bad or 0}")
    turns = [r for r in recs if r["name"] == "turn.end"]
    if turns:
        out += ["", "== turns (end-to-end, ms from end of speech / task start)",
                f"{'sid':10s} {'turn':>4s} {'first_action':>12s} {'final_reply':>11s} {'steps':>5s} {'grounds':>7s} {'model_ms':>8s} interrupted"]
        out[-1] = (f"{'sid':10s} {'turn':>4s} {'first_act':>9s} {'final':>7s} {'steps':>5s} "
                   f"{'model':>6s} {'capture':>7s} {'ground':>6s} {'exec':>6s} interrupted")
        agg: dict[tuple[str, int], dict[str, float]] = {}
        for r in recs:
            if "ms" in r and r["name"] in ("model.response", "capture", "ground", "action.exec"):
                a = agg.setdefault((r["sid"], r["turn"]), {})
                a[r["name"]] = a.get(r["name"], 0.0) + r["ms"]
        for r in turns:
            a = agg.get((r["sid"], r["turn"]), {})
            f = lambda k: f"{a[k]:.0f}" if k in a else "-"  # noqa: E731
            fa = r.get("first_action_ms")
            out.append(f"{r['sid']:10s} {r['turn']:4d} {('-' if fa is None else f'{fa:.0f}'):>9s} "
                       f"{r.get('final_ms', 0):7.0f} {r.get('steps', 0):5d} {f('model.response'):>6s} "
                       f"{f('capture'):>7s} {f('ground'):>6s} {f('action.exec'):>6s} {r.get('interrupted', False)}")
    errs = [r for r in recs if r["name"].endswith("error") or r.get("ok") is False]
    if errs:
        out += ["", f"== errors ({len(errs)})", *[f"{r['name']}: {r.get('error') or r.get('message')}"
                                                 for r in errs[:15]]]
    return "\n".join(out)


def latest_files(n: int = 1) -> list[Path]:
    d = Path(os.environ.get("SKYDIVE_TELEMETRY_DIR") or DEFAULT_DIR)
    files = sorted(d.glob("*.jsonl"), key=lambda p: p.stat().st_mtime)
    return files[-n:]
