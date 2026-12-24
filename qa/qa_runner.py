#!/usr/bin/env python3
"""Event-driven QA Orchestrator for Copilot Skydive (`--qa-control-socket`).

Drives declarative YAML/JSON scenarios over the opt-in Unix Domain Socket bridge while
tailing `CopilotSkydive/telemetry/events-*.jsonl` (handling partial lines & `sid` filtering)
using the 6 canonical triggers:
  1. `on_event`
  2. `after_turn_end_quiet`
  3. `barge_in_after` (with strict `INVALID_TRIGGER` guard if target turn already ended)
  4. `on_ui_state`
  5. `inject_ui_action`
  6. `step_timeout_sec`
"""

from __future__ import annotations

import argparse
import datetime as _dt
import json
import os
import socket
import sys
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Sequence, Tuple

try:
    from qa.l1_auditor import L1Auditor, _match_predicate
except ImportError:
    from l1_auditor import L1Auditor, _match_predicate  # type: ignore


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

    def play_wav(
        self,
        path: str,
        *,
        gain: float = 1.0,
        mirror_audio: bool = False,
        timeout_sec: Optional[float] = None,
    ) -> Dict[str, Any]:
        return self.send(
            {
                "cmd": "play_wav",
                "path": path,
                "gain": gain,
                "mirror_audio": mirror_audio,
            },
            timeout_sec=timeout_sec,
        )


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
    """Incremental JSONL tailer handling partial line writes, log truncation, and `sid` filtering."""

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
        self._partial: str = ""
        self.events: List[Dict[str, Any]] = []
        if start_at_end and file_path.exists():
            try:
                self._offset = file_path.stat().st_size
            except OSError:
                self._offset = 0

    def poll(self) -> List[Dict[str, Any]]:
        """Read any newly appended complete JSONL lines without failing on partial writes."""
        if not self.file_path.exists():
            return []
        try:
            st_size = self.file_path.stat().st_size
        except OSError:
            return []

        if st_size < self._offset:
            self._offset = 0
            self._partial = ""
        if st_size == self._offset:
            return []

        try:
            with self.file_path.open("r", encoding="utf-8", errors="replace") as fh:
                fh.seek(self._offset)
                chunk = fh.read()
                self._offset = fh.tell()
        except OSError:
            return []

        if not chunk:
            return []

        combined = self._partial + chunk
        lines = combined.splitlines(keepends=True)
        self._partial = ""
        newly_parsed: List[Dict[str, Any]] = []

        for raw_line in lines:
            if not raw_line.endswith("\n"):
                self._partial = raw_line
                break
            stripped = raw_line.strip()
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
    steps = spec.get("steps")
    if not isinstance(steps, list) or not steps:
        raise ValueError(f"Scenario '{source}' must define a non-empty 'steps' list")

    for idx, step in enumerate(steps):
        if not isinstance(step, dict):
            raise ValueError(f"Scenario '{source}' step #{idx} must be an object")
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
    trigger_status: str  # TRIGGERED | INVALID_TRIGGER | STEP_TIMEOUT | ACTION_ERROR
    detail: str = ""
    action_result: Dict[str, Any] = field(default_factory=dict)
    matched_event: Optional[Dict[str, Any]] = None

    def to_dict(self) -> Dict[str, Any]:
        return {
            "step_id": self.step_id,
            "trigger_type": self.trigger_type,
            "trigger_status": self.trigger_status,
            "detail": self.detail,
            "action_result": self.action_result,
        }


class ScenarioOrchestrator:
    """Executes one declarative QA scenario against a control client + telemetry tailer."""

    def __init__(
        self,
        *,
        client: QAControlClient,
        tailer: TelemetryTailer,
        fixtures_dir: Path = DEFAULT_FIXTURES_DIR,
        output_dir: Optional[Path] = None,
        clock: Callable[[], float] = time.monotonic,
        sleep_fn: Callable[[float], None] = time.sleep,
        poll_interval_sec: float = 0.02,
    ) -> None:
        self.client = client
        self.tailer = tailer
        self.fixtures_dir = fixtures_dir
        self.output_dir = output_dir
        self.clock = clock
        self.sleep_fn = sleep_fn
        self.poll_interval_sec = poll_interval_sec
        self.cursor_idx: int = 0
        self.ui_snapshots: List[Dict[str, Any]] = []
        self.cues: List[Dict[str, Any]] = []
        self.step_outcomes: List[StepOutcome] = []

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
        """Wait for one of the 6 canonical trigger primitives.

        Returns `(status, detail, matched_event)` where `status` is one of:
        `TRIGGERED`, `INVALID_TRIGGER`, `STEP_TIMEOUT`.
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

        return ("STEP_TIMEOUT", f"Unsupported trigger type: {ttype}", None)

    def _sleep_bounded(self, seconds: float, deadline: float) -> bool:
        target = min(deadline, self.clock() + max(0.0, seconds))
        while self.clock() < target:
            self.tailer.poll()
            remaining = target - self.clock()
            if remaining <= 0:
                break
            self.sleep_fn(min(self.poll_interval_sec, remaining))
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

        while True:
            self.tailer.poll()
            while scan_idx < len(self.tailer.events):
                ev = self.tailer.events[scan_idx]
                scan_idx += 1
                if _event_matches(ev, event_name, match):
                    matched_count += 1
                    if matched_count >= occurrence:
                        self.cursor_idx = scan_idx
                        if delay_ms > 0:
                            self._sleep_bounded(delay_ms / 1000.0, deadline)
                        return ("TRIGGERED", f"matched {event_name} (#{occurrence})", ev)
            if self.clock() >= deadline:
                return ("STEP_TIMEOUT", f"Timed out waiting for event '{event_name}' (#{occurrence})", None)
            self.sleep_fn(min(self.poll_interval_sec, max(0.001, deadline - self.clock())))

    def _wait_after_turn_end_quiet(
        self,
        trigger: Dict[str, Any],
        deadline: float,
    ) -> Tuple[str, str, Optional[Dict[str, Any]]]:
        quiet_sec = float(trigger.get("quiet_ms", 700)) / 1000.0
        require_status = trigger.get("require_status", "completed")
        allow_interrupted = bool(trigger.get("allow_interrupted", False))

        scan_idx = self.cursor_idx
        last_turn_end_ev: Optional[Dict[str, Any]] = None
        quiet_started_at: Optional[float] = None

        while True:
            self.tailer.poll()
            while scan_idx < len(self.tailer.events):
                ev = self.tailer.events[scan_idx]
                scan_idx += 1
                name = ev.get("name")
                if name == "turn.end":
                    status_ok = (require_status is None) or (ev.get("status") == require_status)
                    intr_ok = allow_interrupted or (not bool(ev.get("interrupted", False)))
                    if status_ok and intr_ok:
                        last_turn_end_ev = ev
                        quiet_started_at = self.clock()
                elif quiet_started_at is not None and name in ("tool.call", "turn.start"):
                    # New activity broke the quiet window; wait for the next turn.end.
                    last_turn_end_ev = None
                    quiet_started_at = None

            if quiet_started_at is not None and (self.clock() - quiet_started_at) >= quiet_sec:
                self.cursor_idx = scan_idx
                return (
                    "TRIGGERED",
                    f"turn.end followed by {int(quiet_sec * 1000)}ms quiet window",
                    last_turn_end_ev,
                )

            if self.clock() >= deadline:
                return ("STEP_TIMEOUT", "Timed out waiting for after_turn_end_quiet", None)
            self.sleep_fn(min(self.poll_interval_sec, max(0.001, deadline - self.clock())))

    def _wait_barge_in_after(
        self,
        trigger: Dict[str, Any],
        deadline: float,
    ) -> Tuple[str, str, Optional[Dict[str, Any]]]:
        """Wait for target event + offset_ms while guarding against already-finished turns.

        If `turn.end` for the active turn arrives BEFORE injection, returns `INVALID_TRIGGER`
        so the step is NEVER counted as a false PASS or false product bug.
        """
        event_name = str(trigger["event"])
        match = trigger.get("match") or {}
        occurrence = max(1, int(trigger.get("occurrence", 1)))
        offset_sec = float(trigger.get("offset_ms", 0)) / 1000.0

        scan_idx = self.cursor_idx
        matched_count = 0
        target_ev: Optional[Dict[str, Any]] = None
        target_turn: Optional[Any] = None
        offset_end: Optional[float] = None
        active_turn: Optional[Any] = None

        # Seed active_turn from already-seen events before cursor if any turn is still open.
        for prev in self.tailer.events[: self.cursor_idx]:
            if prev.get("name") == "turn.start":
                active_turn = prev.get("turn")
            elif prev.get("name") == "turn.end" and prev.get("turn") == active_turn:
                active_turn = None

        while True:
            self.tailer.poll()
            while scan_idx < len(self.tailer.events):
                ev = self.tailer.events[scan_idx]
                scan_idx += 1
                name = ev.get("name")
                if name == "turn.start":
                    active_turn = ev.get("turn")

                if target_ev is None:
                    if _event_matches(ev, event_name, match):
                        matched_count += 1
                        if matched_count >= occurrence:
                            target_ev = ev
                            target_turn = ev.get("turn") if ev.get("turn") is not None else active_turn
                            offset_end = self.clock() + offset_sec
                    elif name == "turn.end":
                        # Target turn ended before we even reached the required occurrence.
                        if active_turn is not None and (ev.get("turn") is None or ev.get("turn") == active_turn):
                            self.cursor_idx = scan_idx
                            return (
                                "INVALID_TRIGGER",
                                f"Target turn ({active_turn}) ended before {event_name} (#{occurrence}) occurred",
                                ev,
                            )
                else:
                    # During offset_ms wait, if the target turn finishes naturally, trigger is invalid!
                    if name == "turn.end":
                        if target_turn is None or ev.get("turn") is None or ev.get("turn") == target_turn:
                            self.cursor_idx = scan_idx
                            return (
                                "INVALID_TRIGGER",
                                f"Target turn ({target_turn}) already ended before barge-in injection after {int(offset_sec * 1000)}ms",
                                ev,
                            )

            if target_ev is not None and offset_end is not None and self.clock() >= offset_end:
                # One final non-blocking poll right before firing injection.
                self.tailer.poll()
                while scan_idx < len(self.tailer.events):
                    ev = self.tailer.events[scan_idx]
                    scan_idx += 1
                    if ev.get("name") == "turn.end":
                        if target_turn is None or ev.get("turn") is None or ev.get("turn") == target_turn:
                            self.cursor_idx = scan_idx
                            return (
                                "INVALID_TRIGGER",
                                f"Target turn ({target_turn}) ended immediately before barge-in injection",
                                ev,
                            )
                self.cursor_idx = scan_idx
                return (
                    "TRIGGERED",
                    f"barge-in armed on active turn ({target_turn}) after {event_name} (#{occurrence}) +{int(offset_sec * 1000)}ms",
                    target_ev,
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
            snap = self._capture_snapshot(step_id)
            if _snapshot_matches(snap, match):
                return ("TRIGGERED", f"ui_snapshot matched {match}", snap)
            if self.clock() >= deadline:
                return ("STEP_TIMEOUT", f"Timed out waiting for ui_state {match}", snap)
            self.sleep_fn(min(poll_sec, max(0.001, deadline - self.clock())))

    def execute_action(self, step_id: str, action: Dict[str, Any], *, timeout_sec: float) -> Dict[str, Any]:
        atype = str(action.get("type", ""))
        if atype in ("play_wav", "background_chatter_overlay"):
            raw_wav = str(action.get("wav") or action.get("path") or "")
            wav_path = self._resolve_fixture_path(raw_wav)
            gain = float(action.get("gain", 0.2 if atype == "background_chatter_overlay" else 1.0))
            mirror = bool(action.get("mirror_audio", False))
            resp = self.client.play_wav(
                str(wav_path),
                gain=gain,
                mirror_audio=mirror,
                timeout_sec=max(10.0, timeout_sec),
            )
            self.cues.append(
                {
                    "step_id": step_id,
                    "wav_path": str(wav_path),
                    "gain": gain,
                    "mirror_audio": mirror,
                    "is_chatter": atype == "background_chatter_overlay",
                    "ok": bool(resp.get("ok", False)),
                    "start_mono_ns": resp.get("start_mono_ns", 0),
                    "end_mono_ns": resp.get("end_mono_ns", 0),
                    "duration_ms": resp.get("duration_ms", 0.0),
                    "frames_sent": resp.get("frames_sent", 0),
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
                self.sleep_fn(ms / 1000.0)
            return {"ok": True, "slept_ms": ms}

        raise ValueError(f"Unsupported action type: '{atype}'")

    def _resolve_fixture_path(self, raw: str) -> Path:
        p = Path(raw).expanduser()
        if p.is_absolute():
            return p
        return self.fixtures_dir / p

    def run_scenario(self, spec: Dict[str, Any]) -> Dict[str, Any]:
        """Execute a complete declarative scenario with hard watchdog & cleanup."""
        scenario_id = str(spec["id"])
        default_timeout = float(spec.get("step_timeout_sec", 25.0))
        started_epoch = time.time()
        exit_code = 0
        step_timeouts = 0
        invalid_triggers: List[Dict[str, Any]] = []

        try:
            ping = self.client.ping()
            sid = ping.get("sid")
            if sid and not self.tailer.sid:
                self.tailer.sid = str(sid)

            if spec.get("reset_before_run", True):
                self.client.reset_session()

            if spec.get("auto_start_voice", True):
                self.client.start_voice()

            for idx, step in enumerate(spec.get("steps") or []):
                step_id = str(step.get("id") or f"step_{idx + 1}")
                trigger = step.get("trigger") or {"type": "immediate"}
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
                    try:
                        self.client.stop_all()
                    except QASocketError:
                        pass
                    self.step_outcomes.append(
                        StepOutcome(
                            step_id=step_id,
                            trigger_type=str(trigger.get("type", "immediate")),
                            trigger_status="STEP_TIMEOUT",
                            detail=detail,
                        )
                    )
                    break

                if status == "INVALID_TRIGGER":
                    invalid_triggers.append(
                        {
                            "step_id": step_id,
                            "trigger_type": str(trigger.get("type", "")),
                            "detail": detail,
                        }
                    )
                    self.step_outcomes.append(
                        StepOutcome(
                            step_id=step_id,
                            trigger_type=str(trigger.get("type", "")),
                            trigger_status="INVALID_TRIGGER",
                            detail=detail,
                            matched_event=matched,
                        )
                    )
                    break

                action = step.get("action")
                action_result: Dict[str, Any] = {}
                if action is not None:
                    action_result = self.execute_action(step_id, action, timeout_sec=step_timeout)

                if step.get("capture_ui_snapshot"):
                    self._capture_snapshot(step_id)

                self.step_outcomes.append(
                    StepOutcome(
                        step_id=step_id,
                        trigger_type=str(trigger.get("type", "immediate")),
                        trigger_status="TRIGGERED",
                        detail=detail,
                        action_result=action_result,
                        matched_event=matched,
                    )
                )

            # Final post-scenario snapshot
            try:
                self._capture_snapshot("final")
            except QASocketError:
                pass
        finally:
            try:
                self.client.stop_all()
            except QASocketError:
                pass

        cue_log = {
            "scenario_id": scenario_id,
            "suite": spec.get("suite", "smoke"),
            "sid": self.tailer.sid,
            "started_epoch_sec": started_epoch,
            "finished_epoch_sec": time.time(),
            "exit_code": exit_code,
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


def discover_scenarios(
    scenarios_dir: Path,
    *,
    suite: str = "smoke",
    explicit: Optional[Sequence[str]] = None,
) -> List[Tuple[Path, Dict[str, Any]]]:
    """Load scenarios filtered by suite (`smoke` | `full`) or explicit paths/IDs."""
    found: List[Tuple[Path, Dict[str, Any]]] = []
    if explicit:
        for item in explicit:
            p = Path(item)
            if p.exists():
                found.append((p, load_scenario_file(p)))
            else:
                matches = sorted(scenarios_dir.glob(f"{item}*.json")) + sorted(scenarios_dir.glob(f"*{item}*.json"))
                if not matches:
                    raise FileNotFoundError(f"Scenario not found: {item}")
                found.append((matches[0], load_scenario_file(matches[0])))
        return found

    for path in sorted(scenarios_dir.glob("*.json")):
        spec = load_scenario_file(path)
        suites = spec.get("suites") or [spec.get("suite", "full")]
        if suite == "full" or suite in suites or spec.get("priority") == "P0":
            found.append((path, spec))
    return found


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Event-driven Audio-Fixture QA Orchestrator for Copilot Skydive.")
    parser.add_argument("--qa-control-socket", default=None, help="Path to Copilot Skydive QA Unix Domain Socket")
    parser.add_argument("--suite", choices=["smoke", "full"], default="smoke", help="Scenario suite to execute")
    parser.add_argument("--scenario", action="append", default=None, help="Run specific scenario file or ID prefix")
    parser.add_argument("--scenarios-dir", type=Path, default=DEFAULT_SCENARIOS_DIR, help="Directory of scenario JSON/YAML files")
    parser.add_argument("--fixtures-dir", type=Path, default=DEFAULT_FIXTURES_DIR, help="Directory containing frozen WAV fixtures")
    parser.add_argument("--telemetry-file", type=Path, default=None, help="Explicit telemetry JSONL file path")
    parser.add_argument("--output-dir", type=Path, default=None, help="Output directory for run bundles")
    parser.add_argument("--dry-run", action="store_true", help="Validate scenarios and print execution plan without live socket")
    parser.add_argument("--audit", action="store_true", help="Run L1 deterministic auditor after each scenario")
    args = parser.parse_args(argv)

    scenarios = discover_scenarios(args.scenarios_dir, suite=args.suite, explicit=args.scenario)
    if not scenarios:
        print(f"No scenarios matched suite='{args.suite}' in {args.scenarios_dir}", file=sys.stderr)
        return 2

    if args.dry_run:
        plan = {
            "mode": "dry_run",
            "suite": args.suite,
            "scenario_count": len(scenarios),
            "scenarios": [
                {
                    "id": spec["id"],
                    "file": str(path),
                    "priority": spec.get("priority", "P1"),
                    "steps": len(spec.get("steps") or []),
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
    auditor = L1Auditor()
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
        )
        cue_log = orchestrator.run_scenario(spec)
        if cue_log.get("exit_code", 0) != 0 or cue_log.get("invalid_triggers"):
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
