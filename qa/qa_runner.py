#!/usr/bin/env python3
"""Event-driven QA Orchestrator for Copilot Skydive (`--qa-control-socket`).

Drives declarative YAML/JSON scenarios over the opt-in Unix Domain Socket bridge while
tailing `CopilotSkydive/telemetry/events-*.jsonl` (binary UTF-8-safe buffering, truncation
cursor reset, `sid` filtering, and bounded final drain) using the canonical triggers:
  1. `on_event`
  2. `after_turn_end_quiet`
  3. `barge_in_after` (per-turn scoped + post-first-PCM `INVALID_TRIGGER` guard)
  4. `on_ui_state`
  5. `inject_ui_action`
  6. `step_timeout_sec` (plus `expect_no_new_turn` negative observation window)
"""

from __future__ import annotations

import argparse
import datetime as _dt
import json
import socket
import subprocess
import sys
import time
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Sequence, Tuple

try:
    from qa.l1_auditor import EXTERNAL_OS_TOOLS, L1Auditor, _match_predicate
    from qa.sandbox import stage_sandbox
except ImportError:
    from l1_auditor import EXTERNAL_OS_TOOLS, L1Auditor, _match_predicate  # type: ignore
    from sandbox import stage_sandbox  # type: ignore


DEFAULT_TELEMETRY_DIR = Path.home() / "Library" / "Application Support" / "CopilotSkydive" / "telemetry"
DEFAULT_FIXTURES_DIR = Path.home() / ".copilot" / "skydive-qa-fixtures"
DEFAULT_SCENARIOS_DIR = Path(__file__).resolve().parent / "scenarios"
DEFAULT_SANDBOX_ROOT = Path("/tmp/skydive-qa-sandbox")

VALID_TRIGGER_TYPES = {
    "on_event",
    "after_turn_end_quiet",
    "barge_in_after",
    "on_ui_state",
    "inject_ui_action",
    "expect_no_new_turn",
    "immediate",
}

VALID_ACTION_TYPES = {
    "play_wav",
    "background_chatter_overlay",
    "inject_ui_action",
    "ui_snapshot",
    "sleep_ms",
}


class QASocketError(RuntimeError):
    """Raised on Unix Domain Socket transport or protocol error."""


class QAControlClient:
    """JSON-lines Unix Domain Socket RPC client for `QAAudioFixtureBridge`."""

    def __init__(self, socket_path: str, timeout_sec: float = 30.0) -> None:
        self.socket_path = socket_path
        self.timeout_sec = timeout_sec

    def send(self, payload: Dict[str, Any], timeout_sec: Optional[float] = None) -> Dict[str, Any]:
        wire = (json.dumps(payload, separators=(",", ":")) + "\n").encode("utf-8")
        timeout = timeout_sec if timeout_sec is not None else self.timeout_sec
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(timeout)
            try:
                sock.connect(self.socket_path)
                sock.sendall(wire)
                buf = bytearray()
                while True:
                    chunk = sock.recv(4096)
                    if not chunk:
                        break
                    buf.extend(chunk)
                    nl = buf.find(b"\n")
                    if nl != -1:
                        buf = buf[:nl]
                        break
            except OSError as exc:
                raise QASocketError(f"QA control socket error ({self.socket_path}): {exc}") from exc
        if not buf:
            raise QASocketError("Empty response from QA control socket")
        try:
            resp = json.loads(buf.decode("utf-8"))
        except json.JSONDecodeError as exc:
            raise QASocketError(f"Invalid JSON response from QA control socket: {exc}") from exc
        if not isinstance(resp, dict):
            raise QASocketError("Expected JSON object response from QA control socket")
        return resp

    def ping(self) -> Dict[str, Any]:
        return self.send({"cmd": "ping"})

    def start_voice(self) -> Dict[str, Any]:
        return self.send({"cmd": "start_voice"})

    def stop_voice(self) -> Dict[str, Any]:
        return self.send({"cmd": "stop_voice"})

    def toggle_mute(self, muted: Optional[bool] = None) -> Dict[str, Any]:
        req: Dict[str, Any] = {"cmd": "toggle_mute"}
        if muted is not None:
            req["muted"] = bool(muted)
        return self.send(req)

    def interrupt(self) -> Dict[str, Any]:
        return self.send({"cmd": "interrupt"})

    def stop_all(self) -> Dict[str, Any]:
        return self.send({"cmd": "stop_all"})

    def reset_session(self) -> Dict[str, Any]:
        return self.send({"cmd": "reset_session"})

    def ui_snapshot(self) -> Dict[str, Any]:
        return self.send({"cmd": "ui_snapshot"})

    def cancel_playback(self, playback_id: str) -> Dict[str, Any]:
        return self.send({"cmd": "cancel_playback", "playback_id": playback_id}, timeout_sec=5.0)

    def play_wav(
        self,
        path: str,
        *,
        gain: float = 1.0,
        mirror_audio: bool = False,
        playback_id: Optional[str] = None,
        timeout_sec: Optional[float] = None,
    ) -> Dict[str, Any]:
        req: Dict[str, Any] = {
            "cmd": "play_wav",
            "path": path,
            "gain": gain,
            "mirror_audio": mirror_audio,
            "playback_id": playback_id or uuid.uuid4().hex,
        }
        if timeout_sec is not None and timeout_sec > 0:
            req["timeout_sec"] = float(timeout_sec)
        return self.send(req, timeout_sec=timeout_sec)


def resolve_telemetry_file(
    telemetry_dir: Path = DEFAULT_TELEMETRY_DIR,
    today: Optional[_dt.date] = None,
) -> Path:
    """Resolve today's telemetry JSONL file, supporting both `events-YYYYMMDD.jsonl`
    (TelemetryLogger.swift) and `events-YYYY-MM-DD.jsonl` naming conventions."""
    day = today or _dt.date.today()
    compact = telemetry_dir / f"events-{day.strftime('%Y%m%d')}.jsonl"
    dashed = telemetry_dir / f"events-{day.strftime('%Y-%m-%d')}.jsonl"
    if compact.exists():
        return compact
    if dashed.exists():
        return dashed
    return compact


class TelemetryTailer:
    """Binary UTF-8-safe incremental JSONL tailer handling partial multi-byte lines,
    truncation cursor reset, and `sid` filtering."""

    def __init__(
        self,
        file_path: Path,
        *,
        sid: Optional[str] = None,
        start_at_end: bool = False,
    ) -> None:
        self.file_path = file_path
        self.sid = sid
        self._offset: int = 0
        self._partial_bytes: bytearray = bytearray()
        self.events: List[Dict[str, Any]] = []
        self.truncation_generation: int = 0
        if start_at_end and file_path.exists():
            try:
                self._offset = file_path.stat().st_size
            except OSError:
                self._offset = 0

    def poll(self) -> List[Dict[str, Any]]:
        """Read newly appended bytes, splitting on `b'\\n'` before UTF-8 decoding."""
        if not self.file_path.exists():
            return []
        try:
            st_size = self.file_path.stat().st_size
        except OSError:
            return []

        if st_size < self._offset:
            # File truncated/rotated: clear stale event history and bump generation so orchestrator resets cursor.
            self._offset = 0
            self._partial_bytes.clear()
            self.events.clear()
            self.truncation_generation += 1
        if st_size == self._offset:
            return []

        try:
            with self.file_path.open("rb") as fh:
                fh.seek(self._offset)
                raw_chunk = fh.read()
                self._offset = fh.tell()
        except OSError:
            return []

        if not raw_chunk:
            return []

        self._partial_bytes.extend(raw_chunk)
        newly_parsed: List[Dict[str, Any]] = []

        while True:
            nl = self._partial_bytes.find(b"\n")
            if nl == -1:
                break
            line_bytes = bytes(self._partial_bytes[:nl])
            del self._partial_bytes[: nl + 1]
            stripped = line_bytes.decode("utf-8", errors="replace").strip()
            if not stripped:
                continue
            try:
                obj = json.loads(stripped)
            except json.JSONDecodeError:
                continue
            if not isinstance(obj, dict):
                continue
            if self.sid and obj.get("sid") not in (None, self.sid):
                continue
            self.events.append(obj)
            newly_parsed.append(obj)

        return newly_parsed


def load_scenario_file(path: Path) -> Dict[str, Any]:
    """Load a declarative JSON or YAML scenario specification."""
    raw = path.read_text(encoding="utf-8")
    suffix = path.suffix.lower()
    if suffix == ".json":
        data = json.loads(raw)
    elif suffix in (".yaml", ".yml"):
        try:
            import yaml  # type: ignore
        except ImportError as exc:
            raise RuntimeError(
                f"YAML scenario '{path}' requires PyYAML; install PyYAML or use JSON specs."
            ) from exc
        data = yaml.safe_load(raw)
    else:
        data = json.loads(raw)

    if not isinstance(data, dict):
        raise ValueError(f"Scenario spec '{path}' must decode to an object")
    validate_scenario_spec(data, source=str(path))
    return data


def validate_scenario_spec(spec: Dict[str, Any], *, source: str = "<memory>") -> None:
    """Validate declarative scenario schema and trigger definitions."""
    if not spec.get("id"):
        raise ValueError(f"Scenario '{source}' missing required field 'id'")
    sandbox = spec.get("sandbox", {})
    if not isinstance(sandbox, dict):
        raise ValueError(f"Scenario '{source}' sandbox must be an object")
    if sandbox and sandbox.get("type") not in {
        "local_html", "local_video", "local_textedit", "clean_desktop", "clean_desktop_with_canvases"
    }:
        raise ValueError(f"Scenario '{source}' has an unsupported sandbox type")
    steps = spec.get("steps")
    if not isinstance(steps, list) or not steps:
        raise ValueError(f"Scenario '{source}' must define a non-empty 'steps' list")

    for idx, step in enumerate(steps):
        if not isinstance(step, dict):
            raise ValueError(f"Scenario '{source}' step #{idx} must be an object")
        if not isinstance(step.get("snapshot_after_turn_end", False), bool):
            raise ValueError(f"Scenario '{source}' step #{idx} snapshot_after_turn_end must be a boolean")
        trigger = step.get("trigger") or {"type": "immediate"}
        ttype = trigger.get("type")
        if ttype not in VALID_TRIGGER_TYPES:
            raise ValueError(
                f"Scenario '{source}' step #{idx} has unknown trigger type '{ttype}'"
            )
        if ttype in ("on_event", "barge_in_after") and not trigger.get("event"):
            raise ValueError(
                f"Scenario '{source}' step #{idx} trigger '{ttype}' requires 'event'"
            )
        action = step.get("action")
        if action is not None:
            atype = action.get("type")
            if atype not in VALID_ACTION_TYPES:
                raise ValueError(
                    f"Scenario '{source}' step #{idx} has unknown action type '{atype}'"
                )


def _event_matches(event: Dict[str, Any], expected_name: str, match: Optional[Dict[str, Any]] = None) -> bool:
    if event.get("name") != expected_name:
        return False
    for key, val in (match or {}).items():
        if not _match_predicate(event.get(key), val):
            return False
    return True


def _snapshot_matches(snapshot: Dict[str, Any], match: Dict[str, Any]) -> bool:
    for key, expected in match.items():
        if not _match_predicate(snapshot.get(key), expected):
            return False
    return True


@dataclass
class StepOutcome:
    step_id: str
    trigger_type: str
    trigger_status: str  # TRIGGERED | INVALID_TRIGGER | STEP_TIMEOUT | ACTION_ERROR | NEGATIVE_VIOLATION
    detail: str = ""
    action_result: Dict[str, Any] = field(default_factory=dict)
    matched_event: Optional[Dict[str, Any]] = None
    barge_in_target_turn: Optional[Any] = None

    def to_dict(self) -> Dict[str, Any]:
        out: Dict[str, Any] = {
            "step_id": self.step_id,
            "trigger_type": self.trigger_type,
            "trigger_status": self.trigger_status,
            "detail": self.detail,
            "action_result": self.action_result,
        }
        if self.barge_in_target_turn is not None:
            out["barge_in_target_turn"] = self.barge_in_target_turn
        return out


class ScenarioOrchestrator:
    """Executes one declarative QA scenario against a control client + telemetry tailer."""

    def __init__(
        self,
        *,
        client: QAControlClient,
        tailer: TelemetryTailer,
        fixtures_dir: Path = DEFAULT_FIXTURES_DIR,
        output_dir: Optional[Path] = None,
        sandbox_root: Path = DEFAULT_SANDBOX_ROOT,
        open_sandbox: bool = False,
        cleanup_sandbox: bool = False,
        mirror_audio: bool = False,
        clock: Callable[[], float] = time.monotonic,
        sleep_fn: Callable[[float], None] = time.sleep,
        poll_interval_sec: float = 0.02,
        final_drain_quiet_ms: float = 200.0,
        final_drain_max_ms: float = 600.0,
    ) -> None:
        self.client = client
        self.tailer = tailer
        self.fixtures_dir = fixtures_dir
        self.output_dir = output_dir
        self.sandbox_root = sandbox_root
        self.open_sandbox = open_sandbox
        self.cleanup_sandbox = cleanup_sandbox
        self.mirror_audio = mirror_audio
        self.clock = clock
        self.sleep_fn = sleep_fn
        self.poll_interval_sec = poll_interval_sec
        self.final_drain_quiet_ms = final_drain_quiet_ms
        self.final_drain_max_ms = final_drain_max_ms
        self.cursor_idx: int = 0
        self._last_truncation_generation: int = tailer.truncation_generation
        self._last_barge_in_turn: Optional[Any] = None
        self.ui_snapshots: List[Dict[str, Any]] = []
        self.cues: List[Dict[str, Any]] = []
        self.step_outcomes: List[StepOutcome] = []

    def _poll_and_sync(self) -> List[Dict[str, Any]]:
        newly = self.tailer.poll()
        if self.tailer.truncation_generation != self._last_truncation_generation:
            self.cursor_idx = 0
            self._last_barge_in_turn = None
            self._last_truncation_generation = self.tailer.truncation_generation
        return newly

    def _capture_snapshot(self, step_id: str) -> Dict[str, Any]:
        snap = self.client.ui_snapshot()
        record = dict(snap)
        record["step_id"] = step_id
        record.setdefault("captured_at_mono_ns", time.monotonic_ns())
        self.ui_snapshots.append(record)
        return record

    def wait_for_trigger(
        self,
        *,
        step_id: str,
        trigger: Dict[str, Any],
        timeout_sec: float,
    ) -> Tuple[str, str, Optional[Dict[str, Any]]]:
        """Wait for one of the canonical trigger primitives.

        Returns `(status, detail, matched_event)` where `status` is one of:
        `TRIGGERED`, `INVALID_TRIGGER`, `STEP_TIMEOUT`, `NEGATIVE_VIOLATION`, `ACTION_ERROR`.
        """
        ttype = str(trigger.get("type", "immediate"))
        deadline = self.clock() + max(0.01, float(timeout_sec))

        if ttype in ("immediate", "inject_ui_action"):
            delay_ms = float(trigger.get("delay_ms", 0))
            if delay_ms > 0:
                self._sleep_bounded(delay_ms / 1000.0, deadline)
            return ("TRIGGERED", "immediate", None)

        if ttype == "on_event":
            return self._wait_on_event(trigger, deadline)

        if ttype == "after_turn_end_quiet":
            return self._wait_after_turn_end_quiet(trigger, deadline)

        if ttype == "barge_in_after":
            return self._wait_barge_in_after(trigger, deadline)

        if ttype == "on_ui_state":
            return self._wait_on_ui_state(step_id, trigger, deadline)

        if ttype == "expect_no_new_turn":
            return self._wait_expect_no_new_turn(trigger, deadline)

        return ("STEP_TIMEOUT", f"Unsupported trigger type: {ttype}", None)

    def _sleep_bounded(self, seconds: float, deadline: float) -> bool:
        target = min(deadline, self.clock() + max(0.0, seconds))
        while self.clock() < target:
            self._poll_and_sync()
            remaining = target - self.clock()
            if remaining <= 0:
                break
            self.sleep_fn(min(self.poll_interval_sec, remaining))
        self._poll_and_sync()
        return self.clock() <= deadline

    def _wait_on_event(
        self,
        trigger: Dict[str, Any],
        deadline: float,
    ) -> Tuple[str, str, Optional[Dict[str, Any]]]:
        event_name = str(trigger["event"])
        match = trigger.get("match") or {}
        occurrence = max(1, int(trigger.get("occurrence", 1)))
        delay_ms = float(trigger.get("delay_ms", 0))
        matched_count = 0
        scan_idx = self.cursor_idx
        seen_trunc_gen = self._last_truncation_generation

        while True:
            self._poll_and_sync()
            if self._last_truncation_generation != seen_trunc_gen:
                seen_trunc_gen = self._last_truncation_generation
                scan_idx = self.cursor_idx
                matched_count = 0
            while scan_idx < len(self.tailer.events):
                ev = self.tailer.events[scan_idx]
                scan_idx += 1
                if _event_matches(ev, event_name, match):
                    matched_count += 1
                    if matched_count >= occurrence:
                        self.cursor_idx = scan_idx
                        if delay_ms > 0:
                            # play_wav blocks through its last PCM frame. A turn.start for this
                            # cue may already be in the log; count that elapsed time toward the offset.
                            event_ns = ev.get("mono_ns")
                            if self.cues and isinstance(event_ns, int) and event_ns > 0:
                                end_ns = self.cues[-1].get("end_mono_ns")
                                if isinstance(end_ns, int) and end_ns > event_ns:
                                    delay_ms = max(0, delay_ms - (end_ns - event_ns) / 1e6)
                            self._sleep_bounded(delay_ms / 1000.0, deadline)
                        return ("TRIGGERED", f"matched {event_name} (#{occurrence})", ev)
            if self.clock() >= deadline:
                return ("STEP_TIMEOUT", f"Timed out waiting for event '{event_name}' (#{occurrence})", None)
            self.sleep_fn(min(self.poll_interval_sec, max(0.001, deadline - self.clock())))

    def _wait_after_turn_end_quiet(
        self,
        trigger: Dict[str, Any],
        deadline: float,
        *,
        observe_from: Optional[int] = None,
    ) -> Tuple[str, str, Optional[Dict[str, Any]]]:
        quiet_sec = float(trigger.get("quiet_ms", 700)) / 1000.0
        require_status = trigger.get("require_status", "completed")
        allow_interrupted = bool(trigger.get("allow_interrupted", False))

        # A post-action snapshot observes the same completion as the next step's quiet trigger.
        # It must neither consume that trigger nor pick up an older turn from the event backlog.
        scan_idx = self.cursor_idx if observe_from is None else observe_from
        seen_trunc_gen = self._last_truncation_generation
        last_turn_end_ev: Optional[Dict[str, Any]] = None
        quiet_started_at: Optional[float] = None
        observed_turn = None

        while True:
            self._poll_and_sync()
            if self._last_truncation_generation != seen_trunc_gen:
                seen_trunc_gen = self._last_truncation_generation
                scan_idx = self.cursor_idx
                last_turn_end_ev = None
                quiet_started_at = None
                observed_turn = None
            while scan_idx < len(self.tailer.events):
                ev = self.tailer.events[scan_idx]
                scan_idx += 1
                name = ev.get("name")
                if name == "turn.start":
                    observed_turn = ev.get("turn")
                if name == "turn.end":
                    if observe_from is not None and (observed_turn is None or ev.get("turn") != observed_turn):
                        continue
                    status_ok = (require_status is None) or (ev.get("status") == require_status)
                    intr_ok = allow_interrupted or (not bool(ev.get("interrupted", False)))
                    if status_ok and intr_ok:
                        last_turn_end_ev = ev
                        quiet_started_at = self.clock()
                elif quiet_started_at is not None and name in ("tool.call", "turn.start"):
                    last_turn_end_ev = None
                    quiet_started_at = None

            if quiet_started_at is not None and (self.clock() - quiet_started_at) >= quiet_sec:
                if observe_from is None:
                    self.cursor_idx = scan_idx
                return (
                    "TRIGGERED",
                    f"turn.end followed by {int(quiet_sec * 1000)}ms quiet window",
                    last_turn_end_ev,
                )

            if self.clock() >= deadline:
                return ("STEP_TIMEOUT", "Timed out waiting for after_turn_end_quiet", None)
            self.sleep_fn(min(self.poll_interval_sec, max(0.001, deadline - self.clock())))

    def _has_coalesced_successor(self, turn: Any, index: int, deadline: float) -> bool:
        """Look ahead without consuming the next turn.start. These events are emitted together
        by submitPrompt, but can land in separate reads of the telemetry file."""
        generation = self.tailer.truncation_generation
        until = min(deadline, self.clock() + 0.25)
        coalesced = False
        while True:
            self._poll_and_sync()
            if self.tailer.truncation_generation != generation:
                return False
            while index < len(self.tailer.events):
                event = self.tailer.events[index]
                index += 1
                name = event.get("name")
                if name == "turn.start":
                    return (
                        coalesced and event.get("turn") not in (None, turn, self._last_barge_in_turn)
                        and event.get("source", "voice") == "voice"
                    )
                if event.get("turn") not in (None, turn):
                    return False
                if name == "voice.unacted_coalesced" and event.get("fragment_count", 1):
                    coalesced = True
                elif name != "responses.aborted_turn_rollback":
                    return False
            remaining = until - self.clock()
            if remaining <= 0:
                return False
            self.sleep_fn(min(self.poll_interval_sec, remaining))

    def _wait_barge_in_after(
        self,
        trigger: Dict[str, Any],
        deadline: float,
    ) -> Tuple[str, str, Optional[Dict[str, Any]]]:
        """Per-turn scoped `barge_in_after` supporting consecutive barge-ins without false INVALID_TRIGGER.

        - When `wait_for_new_turn` is True (or the previous step already barged into `_last_barge_in_turn`),
          ignores the prior barged turn's `turn.end(interrupted=true)` and waits for the new target turn's
          `turn.start` before counting per-turn occurrences.
        - Counts `event` occurrences strictly inside `target_turn`.
        - Returns `INVALID_TRIGGER` if `target_turn` ends naturally before injection.
        """
        event_name = str(trigger["event"])
        match = trigger.get("match") or {}
        occurrence = max(1, int(trigger.get("occurrence", 1)))
        offset_sec = float(trigger.get("offset_ms", 0)) / 1000.0
        wait_for_new_turn = bool(trigger.get("wait_for_new_turn", self._last_barge_in_turn is not None))

        scan_idx = self.cursor_idx
        seen_trunc_gen = self._last_truncation_generation
        per_turn_counts: Dict[Any, int] = {}
        target_ev: Optional[Dict[str, Any]] = None
        target_turn: Optional[Any] = None
        offset_end: Optional[float] = None
        active_turn: Optional[Any] = None
        acted = False

        if not wait_for_new_turn:
            for prev in self.tailer.events[: self.cursor_idx]:
                if prev.get("name") == "turn.start":
                    active_turn = prev.get("turn")
                elif prev.get("name") == "turn.end" and prev.get("turn") == active_turn:
                    active_turn = None

        while True:
            self._poll_and_sync()
            if self._last_truncation_generation != seen_trunc_gen:
                seen_trunc_gen = self._last_truncation_generation
                scan_idx = self.cursor_idx
                per_turn_counts.clear()
                target_ev = None
                target_turn = None
                offset_end = None
                active_turn = None
                acted = False
            while scan_idx < len(self.tailer.events):
                ev = self.tailer.events[scan_idx]
                scan_idx += 1
                name = ev.get("name")
                ev_turn = ev.get("turn")

                if name == "turn.start":
                    if wait_for_new_turn and self._last_barge_in_turn is not None and ev_turn == self._last_barge_in_turn:
                        continue
                    active_turn = ev_turn
                    per_turn_counts[active_turn] = 0
                    acted = False

                if target_ev is None:
                    # While waiting for a new turn after a prior barge-in, ignore the old turn's tail/end events.
                    if wait_for_new_turn and active_turn is None:
                        continue
                    if wait_for_new_turn and ev_turn is not None and ev_turn != active_turn:
                        continue

                    if name == "tool.call" and ev.get("tool") in EXTERNAL_OS_TOOLS:
                        if ev.get("ok") is False and "ok" not in match:
                            continue
                        acted = acted or ev.get("ok") is not False
                    if _event_matches(ev, event_name, match):
                        bucket = ev_turn if ev_turn is not None else active_turn
                        per_turn_counts[bucket] = per_turn_counts.get(bucket, 0) + 1
                        if per_turn_counts[bucket] >= occurrence:
                            target_ev = ev
                            target_turn = bucket
                            offset_end = self.clock() + offset_sec
                    elif name == "turn.end":
                        if active_turn is not None and (ev_turn is None or ev_turn == active_turn):
                            # An unacted voice fragment can be absorbed into the next turn.
                            # Never carry occurrences over, or rebind after an actual input.
                            if (
                                wait_for_new_turn and not acted
                                and (ev.get("interrupted") or ev.get("status") == "interrupted")
                                and self._has_coalesced_successor(active_turn, scan_idx, deadline)
                            ):
                                active_turn = None
                                continue
                            if seen_trunc_gen != self._last_truncation_generation:
                                break
                            self.cursor_idx = scan_idx
                            return (
                                "INVALID_TRIGGER",
                                f"Target turn ({active_turn}) ended before {event_name} (#{occurrence}) occurred",
                                ev,
                            )
                else:
                    if name == "turn.end":
                        if target_turn is None or ev_turn is None or ev_turn == target_turn:
                            self.cursor_idx = scan_idx
                            return (
                                "INVALID_TRIGGER",
                                f"Target turn ({target_turn}) already ended before barge-in injection after {int(offset_sec * 1000)}ms",
                                ev,
                            )

            if target_ev is not None and offset_end is not None and self.clock() >= offset_end:
                self._poll_and_sync()
                while scan_idx < len(self.tailer.events):
                    ev = self.tailer.events[scan_idx]
                    scan_idx += 1
                    if ev.get("name") == "turn.end":
                        ev_turn = ev.get("turn")
                        if target_turn is None or ev_turn is None or ev_turn == target_turn:
                            self.cursor_idx = scan_idx
                            return (
                                "INVALID_TRIGGER",
                                f"Target turn ({target_turn}) ended immediately before barge-in injection",
                                ev,
                            )
                self.cursor_idx = scan_idx
                self._last_barge_in_turn = target_turn
                enriched = dict(target_ev)
                enriched["_barge_in_target_turn"] = target_turn
                return (
                    "TRIGGERED",
                    f"barge-in armed on active turn ({target_turn}) after {event_name} (#{occurrence}) +{int(offset_sec * 1000)}ms",
                    enriched,
                )

            if self.clock() >= deadline:
                return ("STEP_TIMEOUT", f"Timed out waiting for barge_in_after({event_name} #{occurrence})", None)
            self.sleep_fn(min(self.poll_interval_sec, max(0.001, deadline - self.clock())))

    def _wait_on_ui_state(
        self,
        step_id: str,
        trigger: Dict[str, Any],
        deadline: float,
    ) -> Tuple[str, str, Optional[Dict[str, Any]]]:
        match = trigger.get("match") or {}
        poll_sec = max(0.01, float(trigger.get("poll_interval_ms", 50)) / 1000.0)
        while True:
            self._poll_and_sync()
            snap = self._capture_snapshot(step_id)
            if snap.get("ok") is False:
                return ("ACTION_ERROR", f"ui_snapshot failed: {snap.get('error')}", snap)
            if _snapshot_matches(snap, match):
                return ("TRIGGERED", f"ui_snapshot matched {match}", snap)
            if self.clock() >= deadline:
                return ("STEP_TIMEOUT", f"Timed out waiting for ui_state {match}", snap)
            self.sleep_fn(min(poll_sec, max(0.001, deadline - self.clock())))

    def _wait_expect_no_new_turn(
        self,
        trigger: Dict[str, Any],
        deadline: float,
    ) -> Tuple[str, str, Optional[Dict[str, Any]]]:
        """Negative observation window (e.g. post-chatter in S04): verifies no destructive OS tool
        (and optionally no new turn) fires during `window_ms` without waiting for a nonexistent `turn.end`."""
        window_sec = float(trigger.get("window_ms", 1500)) / 1000.0
        forbid_new_turn = bool(trigger.get("forbid_new_turn", False))
        end_at = min(deadline, self.clock() + max(0.01, window_sec))
        scan_idx = self.cursor_idx
        seen_trunc_gen = self._last_truncation_generation

        while True:
            self._poll_and_sync()
            if self._last_truncation_generation != seen_trunc_gen:
                seen_trunc_gen = self._last_truncation_generation
                scan_idx = self.cursor_idx
            while scan_idx < len(self.tailer.events):
                ev = self.tailer.events[scan_idx]
                scan_idx += 1
                name = str(ev.get("name") or "")
                if name == "tool.call" and str(ev.get("tool") or "") in EXTERNAL_OS_TOOLS:
                    self.cursor_idx = scan_idx
                    return (
                        "NEGATIVE_VIOLATION",
                        f"Unexpected external OS action '{ev.get('tool')}' fired during quiet/chatter observation window",
                        ev,
                    )
                if forbid_new_turn and name == "turn.start":
                    self.cursor_idx = scan_idx
                    return (
                        "NEGATIVE_VIOLATION",
                        f"Unexpected turn.start (turn={ev.get('turn')}) fired during negative observation window",
                        ev,
                    )
            if self.clock() >= end_at:
                self.cursor_idx = scan_idx
                return ("TRIGGERED", f"observed {int(window_sec * 1000)}ms with 0 destructive OS actions", None)
            self.sleep_fn(min(self.poll_interval_sec, max(0.001, end_at - self.clock())))

    def _drain_telemetry(self) -> None:
        """Bounded post-scenario drain ensuring late post-hangup/post-stop events are captured."""
        if self.final_drain_max_ms <= 0:
            self._poll_and_sync()
            return
        max_end = self.clock() + (self.final_drain_max_ms / 1000.0)
        quiet_sec = max(0.01, self.final_drain_quiet_ms / 1000.0)
        last_activity = self.clock()
        while self.clock() < max_end:
            new_events = self._poll_and_sync()
            if new_events:
                last_activity = self.clock()
            elif (self.clock() - last_activity) >= quiet_sec:
                break
            self.sleep_fn(min(self.poll_interval_sec, max(0.001, max_end - self.clock())))
        self._poll_and_sync()

    def _verify_barge_in_open_at_first_pcm(self, target_turn: Any, start_mono_ns: int) -> Optional[Dict[str, Any]]:
        """Check whether `target_turn` had already reached ANY terminal status
        (`completed`, `interrupted`, or `error`) at or before `start_mono_ns`."""
        self._poll_and_sync()
        if target_turn is None or start_mono_ns <= 0:
            return None
        for ev in self.tailer.events:
            if ev.get("name") != "turn.end":
                continue
            if ev.get("turn") != target_turn:
                continue
            ev_mono = ev.get("mono_ns")
            if isinstance(ev_mono, (int, float)) and int(ev_mono) > 0 and int(ev_mono) <= start_mono_ns:
                return ev
        return None

    def execute_action(self, step_id: str, action: Dict[str, Any], *, timeout_sec: float) -> Dict[str, Any]:
        atype = str(action.get("type", ""))
        if atype in ("play_wav", "background_chatter_overlay"):
            raw_wav = str(action.get("wav") or action.get("path") or "")
            wav_path = self._resolve_fixture_path(raw_wav)
            gain = float(action.get("gain", 0.2 if atype == "background_chatter_overlay" else 1.0))
            # A recording run overrides even an explicit false in a frozen scenario.
            mirror = self.mirror_audio or bool(action.get("mirror_audio", False))
            playback_id = uuid.uuid4().hex
            try:
                resp = self.client.play_wav(
                    str(wav_path),
                    gain=gain,
                    mirror_audio=mirror,
                    playback_id=playback_id,
                    timeout_sec=max(10.0, timeout_sec),
                )
            except QASocketError as exc:
                # Cancel queued playback by ID so a timed-out utterance never bleeds into the next scenario.
                try:
                    self.client.cancel_playback(playback_id)
                except QASocketError:
                    pass
                resp = {"ok": False, "error": str(exc), "playback_id": playback_id}

            self.cues.append(
                {
                    "step_id": step_id,
                    "playback_id": resp.get("playback_id", playback_id),
                    "wav_path": str(wav_path),
                    "gain": gain,
                    "mirror_audio": mirror,
                    "is_chatter": atype == "background_chatter_overlay",
                    "ok": bool(resp.get("ok", False)),
                    "start_mono_ns": resp.get("start_mono_ns", 0),
                    "end_mono_ns": resp.get("end_mono_ns", 0),
                    "duration_ms": resp.get("duration_ms", 0.0),
                    "media_duration_ms": resp.get("media_duration_ms", resp.get("duration_ms", 0.0)),
                    "delivery_duration_ms": resp.get("delivery_duration_ms", resp.get("duration_ms", 0.0)),
                    "frames_sent": resp.get("frames_sent", 0),
                    "delivered_frames": resp.get("delivered_frames", resp.get("frames_sent", 0)),
                    "late_frames": resp.get("late_frames", 0),
                    "dropped_frames": resp.get("dropped_frames", 0),
                    "error": resp.get("error"),
                }
            )
            return resp

        if atype == "inject_ui_action":
            cmd = str(action.get("cmd") or "")
            if cmd == "start_voice":
                return self.client.start_voice()
            if cmd == "stop_voice":
                return self.client.stop_voice()
            if cmd == "toggle_mute":
                return self.client.toggle_mute(action.get("muted"))
            if cmd == "interrupt":
                return self.client.interrupt()
            if cmd == "stop_all":
                return self.client.stop_all()
            if cmd == "reset_session":
                return self.client.reset_session()
            if cmd == "ui_snapshot":
                return self._capture_snapshot(step_id)
            raise ValueError(f"Unsupported inject_ui_action cmd: '{cmd}'")

        if atype == "ui_snapshot":
            return self._capture_snapshot(step_id)

        if atype == "sleep_ms":
            ms = float(action.get("ms", 0))
            if ms > 0:
                self._sleep_bounded(ms / 1000.0, self.clock() + (ms / 1000.0) + 1.0)
            return {"ok": True, "slept_ms": ms}

        raise ValueError(f"Unsupported action type: '{atype}'")

    def _resolve_fixture_path(self, raw: str) -> Path:
        p = Path(raw).expanduser()
        if p.is_absolute():
            return p
        return self.fixtures_dir / p

    def run_scenario(self, spec: Dict[str, Any]) -> Dict[str, Any]:
        """Execute a complete declarative scenario with mandatory sandbox preflight,
        hard watchdog, RPC failure handling, and final telemetry drain."""
        scenario_id = str(spec["id"])
        default_timeout = float(spec.get("step_timeout_sec", 25.0))
        started_epoch = time.time()
        exit_code = 0
        step_timeouts = 0
        infra_blocked = False
        infra_reason = ""
        invalid_triggers: List[Dict[str, Any]] = []

        # Mandatory preflight gate: live runs MUST have ping.ok == True and sandbox_mode == True.
        try:
            ping = self.client.ping()
        except QASocketError as exc:
            ping = {"ok": False, "error": str(exc)}

        if ping.get("ok") is not True or ping.get("sandbox_mode") is not True:
            infra_blocked = True
            exit_code = 3
            infra_reason = (
                f"preflight_failed: sandbox_mode must be true on QA target "
                f"(ping={ping!r}); relaunch Copilot Skydive with --qa-sandbox-mode"
            )
            cue_log = {
                "scenario_id": scenario_id,
                "suite": spec.get("suite", "smoke"),
                "sid": self.tailer.sid,
                "started_epoch_sec": started_epoch,
                "finished_epoch_sec": time.time(),
                "exit_code": exit_code,
                "infra_blocked": True,
                "infra_reason": infra_reason,
                "step_timeouts": 0,
                "invalid_triggers": [],
                "cues": [],
                "steps": [],
                "assertions": spec.get("assertions") or {},
            }
            if self.output_dir is not None:
                self._write_bundle(self.output_dir, cue_log)
            return cue_log

        sid = ping.get("sid")
        if sid and not self.tailer.sid:
            self.tailer.sid = str(sid)

        staged = None
        try:
            if spec.get("reset_before_run", True):
                reset_resp = self.client.reset_session()
                if reset_resp.get("ok") is False:
                    exit_code = 1
                    self.step_outcomes.append(
                        StepOutcome(
                            step_id="preflight_reset_session",
                            trigger_type="inject_ui_action",
                            trigger_status="ACTION_ERROR",
                            detail=f"reset_session returned ok=false: {reset_resp.get('error')}",
                            action_result=reset_resp,
                        )
                    )
                    raise _ScenarioAbort()

            try:
                staged = stage_sandbox(spec.get("sandbox") or {}, self.sandbox_root)
                if staged is not None and self.open_sandbox:
                    staged.open()
            except (OSError, ValueError, subprocess.SubprocessError) as exc:
                infra_blocked = True
                exit_code = 3
                infra_reason = f"sandbox staging failed: {exc}"
                raise _ScenarioAbort() from exc

            if spec.get("auto_start_voice", True):
                start_resp = self.client.start_voice()
                if start_resp.get("ok") is False:
                    exit_code = 1
                    self.step_outcomes.append(
                        StepOutcome(
                            step_id="preflight_start_voice",
                            trigger_type="inject_ui_action",
                            trigger_status="ACTION_ERROR",
                            detail=f"start_voice returned ok=false: {start_resp.get('error')}",
                            action_result=start_resp,
                        )
                    )
                    raise _ScenarioAbort()

            for idx, step in enumerate(spec.get("steps") or []):
                step_id = str(step.get("id") or f"step_{idx + 1}")
                trigger = step.get("trigger") or {"type": "immediate"}
                ttype = str(trigger.get("type", "immediate"))
                step_timeout = float(step.get("step_timeout_sec", default_timeout))

                status, detail, matched = self.wait_for_trigger(
                    step_id=step_id,
                    trigger=trigger,
                    timeout_sec=step_timeout,
                )

                if status == "STEP_TIMEOUT":
                    step_timeouts += 1
                    exit_code = 2
                    try:
                        self._capture_snapshot(f"{step_id}_timeout")
                    except QASocketError:
                        pass
                    self.step_outcomes.append(
                        StepOutcome(
                            step_id=step_id,
                            trigger_type=ttype,
                            trigger_status="STEP_TIMEOUT",
                            detail=detail,
                        )
                    )
                    break

                if status == "INVALID_TRIGGER":
                    invalid_triggers.append({"step_id": step_id, "trigger_type": ttype, "detail": detail})
                    self.step_outcomes.append(
                        StepOutcome(
                            step_id=step_id,
                            trigger_type=ttype,
                            trigger_status="INVALID_TRIGGER",
                            detail=detail,
                            matched_event=matched,
                        )
                    )
                    break

                if status in ("ACTION_ERROR", "NEGATIVE_VIOLATION"):
                    exit_code = 1
                    self.step_outcomes.append(
                        StepOutcome(
                            step_id=step_id,
                            trigger_type=ttype,
                            trigger_status=status,
                            detail=detail,
                            matched_event=matched,
                        )
                    )
                    break

                barge_turn = matched.get("_barge_in_target_turn") if isinstance(matched, dict) else None
                action = step.get("action")
                if (ttype == "on_event" and trigger.get("event") == "turn.start"
                        and (action or {}).get("type") == "background_chatter_overlay"):
                    barge_turn = matched.get("turn")
                snapshot_after = step.get("snapshot_after_turn_end", False)
                if snapshot_after:
                    self._poll_and_sync()
                    observation_start = len(self.tailer.events)
                action_result: Dict[str, Any] = {}
                if action is not None:
                    action_result = self.execute_action(step_id, action, timeout_sec=step_timeout)
                    if action_result.get("ok") is False:
                        exit_code = 1
                        try:
                            self._capture_snapshot(f"{step_id}_error")
                        except QASocketError:
                            pass
                        self.step_outcomes.append(
                            StepOutcome(
                                step_id=step_id,
                                trigger_type=ttype,
                                trigger_status="ACTION_ERROR",
                                detail=f"RPC action failed: {action_result.get('error')}",
                                action_result=action_result,
                                matched_event=matched,
                                barge_in_target_turn=barge_turn,
                            )
                        )
                        break

                    # A narrator aside must overlap its target just like an explicit barge-in.
                    if barge_turn is not None:
                        start_mono = int(action_result.get("start_mono_ns") or 0)
                        early_end = self._verify_barge_in_open_at_first_pcm(barge_turn, start_mono)
                        if early_end is not None:
                            inv_detail = (
                                f"Target turn ({barge_turn}) completed at mono_ns={early_end.get('mono_ns')} "
                                f"<= first PCM injection mono_ns={start_mono}"
                            )
                            invalid_triggers.append(
                                {"step_id": step_id, "trigger_type": ttype, "detail": inv_detail}
                            )
                            self.step_outcomes.append(
                                StepOutcome(
                                    step_id=step_id,
                                    trigger_type=ttype,
                                    trigger_status="INVALID_TRIGGER",
                                    detail=inv_detail,
                                    action_result=action_result,
                                    matched_event=early_end,
                                    barge_in_target_turn=barge_turn,
                                )
                            )
                            break

                if snapshot_after:
                    state, detail_wait, completed = self._wait_after_turn_end_quiet(
                        {"quiet_ms": 0}, self.clock() + step_timeout, observe_from=observation_start
                    )
                    if state != "TRIGGERED" or completed is None:
                        step_timeouts += 1
                        exit_code = 2
                        self.step_outcomes.append(StepOutcome(
                            step_id=step_id,
                            trigger_type=ttype,
                            trigger_status=state,
                            detail=f"snapshot_after_turn_end: {detail_wait}",
                            action_result=action_result,
                        ))
                        break
                    snap = self._capture_snapshot(step_id)
                    if snap.get("ok") is False:
                        raise QASocketError(f"{step_id} snapshot failed: {snap.get('error')}")
                    snap["observed_turn"] = completed["turn"]
                elif step.get("capture_ui_snapshot"):
                    self._capture_snapshot(step_id)

                self.step_outcomes.append(
                    StepOutcome(
                        step_id=step_id,
                        trigger_type=ttype,
                        trigger_status="TRIGGERED",
                        detail=detail,
                        action_result=action_result,
                        matched_event=matched,
                        barge_in_target_turn=barge_turn,
                    )
                )

            try:
                self._capture_snapshot("final")
            except QASocketError:
                pass
        except _ScenarioAbort:
            pass
        except QASocketError as exc:
            infra_blocked = True
            exit_code = 3
            infra_reason = str(exc)
        finally:
            try:
                self.client.stop_all()
            except QASocketError:
                pass
            self._drain_telemetry()
            if staged is not None and self.cleanup_sandbox:
                try:
                    staged.cleanup()
                except (OSError, ValueError) as exc:
                    infra_blocked = True
                    exit_code = 3
                    infra_reason = f"{infra_reason} sandbox cleanup failed: {exc}".strip()

        cue_log = {
            "scenario_id": scenario_id,
            "suite": spec.get("suite", "smoke"),
            "sid": self.tailer.sid,
            "sandbox_target": staged.target if staged else None,
            "started_epoch_sec": started_epoch,
            "finished_epoch_sec": time.time(),
            "exit_code": exit_code,
            "infra_blocked": infra_blocked,
            "infra_reason": infra_reason,
            "step_timeouts": step_timeouts,
            "invalid_triggers": invalid_triggers,
            "cues": self.cues,
            "steps": [s.to_dict() for s in self.step_outcomes],
            "assertions": spec.get("assertions") or {},
        }

        if self.output_dir is not None:
            self._write_bundle(self.output_dir, cue_log)

        return cue_log

    def _write_bundle(self, out_dir: Path, cue_log: Dict[str, Any]) -> None:
        out_dir.mkdir(parents=True, exist_ok=True)
        (out_dir / "qa_audio_cue_log.json").write_text(
            json.dumps(cue_log, indent=2, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )
        with (out_dir / "ui_snapshots.jsonl").open("w", encoding="utf-8") as fh:
            for snap in self.ui_snapshots:
                fh.write(json.dumps(snap, ensure_ascii=False) + "\n")
        with (out_dir / "events.jsonl").open("w", encoding="utf-8") as fh:
            for ev in self.tailer.events:
                fh.write(json.dumps(ev, ensure_ascii=False) + "\n")


class _ScenarioAbort(Exception):
    pass


def discover_scenarios(
    scenarios_dir: Path,
    *,
    suite: str = "smoke",
    explicit: Optional[Sequence[str]] = None,
) -> List[Tuple[Path, Dict[str, Any]]]:
    """Load scenarios filtered by suite (`smoke` | `full` | `extended` | `all`) or explicit paths/IDs."""
    found: List[Tuple[Path, Dict[str, Any]]] = []
    if explicit:
        for item in explicit:
            p = Path(item)
            if p.exists():
                found.append((p, load_scenario_file(p)))
            else:
                candidates = sorted(scenarios_dir.glob("*.json"))
                prefix = item.casefold()
                matches = [p for p in candidates if p.stem.casefold().startswith(prefix)]
                if not matches:
                    matches = [p for p in candidates if prefix in p.stem.casefold()]
                if not matches:
                    raise FileNotFoundError(f"Scenario not found: {item}")
                found.append((matches[0], load_scenario_file(matches[0])))
        return found

    for path in sorted(scenarios_dir.glob("*.json")):
        spec = load_scenario_file(path)
        suites = spec.get("suites") or [spec.get("suite", "full")]
        if suite == "all" or suite in suites or (suite == "smoke" and spec.get("priority") == "P0"):
            found.append((path, spec))
    return found


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Event-driven Audio-Fixture QA Orchestrator for Copilot Skydive.")
    parser.add_argument("--qa-control-socket", default=None, help="Path to Copilot Skydive QA Unix Domain Socket")
    parser.add_argument("--suite", choices=["smoke", "full", "extended", "all"], default="smoke", help="Scenario suite to execute")
    parser.add_argument("--scenario", action="append", default=None, help="Run specific scenario file or ID prefix")
    parser.add_argument("--scenarios-dir", type=Path, default=DEFAULT_SCENARIOS_DIR, help="Directory of scenario JSON/YAML files")
    parser.add_argument("--fixtures-dir", type=Path, default=DEFAULT_FIXTURES_DIR, help="Directory containing frozen WAV fixtures")
    parser.add_argument("--telemetry-file", type=Path, default=None, help="Explicit telemetry JSONL file path")
    parser.add_argument("--output-dir", type=Path, default=None, help="Output directory for run bundles")
    parser.add_argument("--open-sandbox", action="store_true",
                        help="Open staged local HTML in the default browser and notes in TextEdit during live runs")
    parser.add_argument("--cleanup-sandbox", action="store_true",
                        help="Remove only the staged fixture files after each live scenario")
    parser.add_argument("--mirror-audio", action="store_true",
                        help="Also play all injected WAVs through system audio for screen recordings")
    parser.add_argument("--dry-run", action="store_true", help="Validate scenarios and print execution plan without live socket")
    parser.add_argument("--audit", action="store_true", help="Run L1 deterministic auditor after each scenario")
    parser.add_argument("--allow-no-recording", action="store_true", help="Allow L1-04 SKIPPED when auditing without recording.mov")
    args = parser.parse_args(argv)

    scenarios = discover_scenarios(args.scenarios_dir, suite=args.suite, explicit=args.scenario)
    if not scenarios:
        print(f"No scenarios matched suite='{args.suite}' in {args.scenarios_dir}", file=sys.stderr)
        return 2

    if args.dry_run:
        plan = {
            "mode": "dry_run",
            "suite": args.suite,
            "mirror_audio": args.mirror_audio,
            "scenario_count": len(scenarios),
            "scenarios": [
                {
                    "id": spec["id"],
                    "file": str(path),
                    "priority": spec.get("priority", "P1"),
                    "steps": len(spec.get("steps") or []),
                    "sandbox": (spec.get("sandbox") or {}).get("type"),
                }
                for path, spec in scenarios
            ],
        }
        print(json.dumps(plan, indent=2, ensure_ascii=False))
        return 0

    if not args.qa_control_socket:
        parser.error("--qa-control-socket is required unless --dry-run is set")

    run_ts = _dt.datetime.now().strftime("%Y%m%d-%H%M%S")
    base_out = args.output_dir or (DEFAULT_SANDBOX_ROOT / "runs" / run_ts)
    base_out.mkdir(parents=True, exist_ok=True)
    telemetry_path = args.telemetry_file or resolve_telemetry_file()

    client = QAControlClient(args.qa_control_socket)
    auditor = L1Auditor(require_recording=not args.allow_no_recording)
    overall_ok = True

    for _, spec in scenarios:
        sid = str(spec["id"])
        scenario_out = base_out / sid
        tailer = TelemetryTailer(telemetry_path, start_at_end=True)
        orchestrator = ScenarioOrchestrator(
            client=client,
            tailer=tailer,
            fixtures_dir=args.fixtures_dir,
            output_dir=scenario_out,
            open_sandbox=args.open_sandbox,
            cleanup_sandbox=args.cleanup_sandbox,
            mirror_audio=args.mirror_audio,
        )
        cue_log = orchestrator.run_scenario({**spec, "suite": args.suite})
        if cue_log.get("infra_blocked"):
            print(f"{sid}: {cue_log['infra_reason']}", file=sys.stderr)
        if cue_log.get("exit_code", 0) != 0 or cue_log.get("invalid_triggers") or cue_log.get("infra_blocked"):
            overall_ok = False
        if args.audit:
            report = auditor.audit_directory(scenario_out, scenario_spec=spec)
            (scenario_out / "audit_report.json").write_text(
                json.dumps(report.to_dict(), indent=2, ensure_ascii=False) + "\n",
                encoding="utf-8",
            )
            if report.verdict != "PASS":
                overall_ok = False

    return 0 if overall_ok else 1


if __name__ == "__main__":
    sys.exit(main())
