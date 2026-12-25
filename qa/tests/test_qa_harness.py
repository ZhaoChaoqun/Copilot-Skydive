#!/usr/bin/env python3
"""Unit tests for `qa_runner.py` and `l1_auditor.py`."""

from __future__ import annotations

import io
import json
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from typing import Any, Dict, List, Optional
from unittest.mock import patch

from qa.l1_auditor import (
    L1Auditor,
    compute_qa_fingerprint,
    format_fingerprint_marker,
)
from qa.qa_runner import (
    QAControlClient,
    QASocketError,
    ScenarioOrchestrator,
    TelemetryTailer,
    discover_scenarios,
    main as runner_main,
)


class FakeControlClient(QAControlClient):
    """In-memory mock of `QAControlClient` for deterministic runner tests."""

    def __init__(
        self,
        *,
        snapshots: Optional[List[Dict[str, Any]]] = None,
        sid: str = "sid12345",
        sandbox_mode: bool = True,
        play_wav_responses: Optional[List[Any]] = None,
        cmd_overrides: Optional[Dict[str, Dict[str, Any]]] = None,
    ) -> None:
        super().__init__("/tmp/fake.sock")
        self.sid = sid
        self.sandbox_mode = sandbox_mode
        self.commands: List[Dict[str, Any]] = []
        self._play_wav_responses = list(play_wav_responses or [])
        self._cmd_overrides = dict(cmd_overrides or {})
        self._snapshots = list(
            snapshots
            or [
                {
                    "ok": True,
                    "phase": "listening",
                    "isVoiceActive": True,
                    "isMuted": False,
                    "isTextComposing": False,
                    "lastError": None,
                    "blossomStatusMode": "listening",
                    "blossomStatusLabel": "Listening",
                    "streamingAnswer": "",
                    "streamingAnswerIsProse": False,
                    "composerRect": {"x": 600, "y": 40, "width": 68, "height": 68},
                    "statusPillRect": {"x": 580, "y": 116, "width": 108, "height": 32},
                    "errorPillRect": None,
                    "errorPillVisible": False,
                    "statusPillVisible": True,
                    "statusStopButtonVisible": True,
                    "composerVisible": True,
                    "composerHoldsKeyFocus": False,
                    "visibleFrame": {"x": 0, "y": 25, "width": 1440, "height": 875},
                    "desktopDrawingsCount": 0,
                    "floatingLabelsCount": 0,
                    "activeCanvasesCount": 0,
                    "shapeCountsByKind": {},
                    "shapeCountsByCanvas": {},
                    "isDisplayLinkPaused": False,
                    "mono_ns": 1_000_000_000,
                }
            ]
        )
        self._snap_idx = 0

    def send(self, payload: Dict[str, Any], timeout_sec: Optional[float] = None) -> Dict[str, Any]:
        self.commands.append(dict(payload))
        cmd = str(payload.get("cmd") or "")
        if cmd in self._cmd_overrides:
            return dict(self._cmd_overrides[cmd])
        if cmd == "ping":
            return {"ok": True, "pid": 4242, "sandbox_mode": self.sandbox_mode, "vfs_isolated": True, "sid": self.sid}
        if cmd == "ui_snapshot":
            snap = self._snapshots[min(self._snap_idx, len(self._snapshots) - 1)]
            self._snap_idx += 1
            return dict(snap)
        if cmd == "play_wav":
            if self._play_wav_responses:
                nxt = self._play_wav_responses.pop(0)
                if isinstance(nxt, Exception):
                    raise nxt
                return dict(nxt)
            return {
                "ok": True,
                "playback_id": payload.get("playback_id", "pb1"),
                "start_mono_ns": 1_000_000_000,
                "end_mono_ns": 1_400_000_000,
                "duration_ms": 400.0,
                "frames_sent": 10,
                "delivered_frames": 10,
                "late_frames": 0,
                "dropped_frames": 0,
            }
        if cmd == "cancel_playback":
            return {"ok": True, "playback_id": payload.get("playback_id"), "cancelled": True}
        if cmd == "toggle_mute":
            return {"ok": True, "isMuted": bool(payload.get("muted", True))}
        return {"ok": True}


class FakeClock:
    """Deterministic virtual clock that executes scheduled telemetry appends on sleep."""

    def __init__(self, scheduled: Optional[List[tuple]] = None) -> None:
        self.now: float = 0.0
        self.scheduled = sorted(list(scheduled or []), key=lambda x: x[0])

    def __call__(self) -> float:
        return self.now

    def sleep(self, dt: float) -> None:
        self.now += max(0.001, dt)
        while self.scheduled and self.scheduled[0][0] <= self.now:
            _, callback = self.scheduled.pop(0)
            callback()


def _append_event(path: Path, event: Dict[str, Any]) -> None:
    with path.open("a", encoding="utf-8") as fh:
        fh.write(json.dumps(event) + "\n")


class TestQARunnerTriggers(unittest.TestCase):
    def test_telemetry_tailer_handles_partial_lines_and_sid_filtering(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            log_path = Path(tmp) / "events-20261224.jsonl"
            tailer = TelemetryTailer(log_path, sid="abc12345")

            # Partial line without trailing newline must be buffered without error
            with log_path.open("w", encoding="utf-8") as fh:
                fh.write('{"name":"voice_session_started","sid":"abc12345"')
            self.assertEqual(tailer.poll(), [])

            # Complete the line + append an event from another sid (must be ignored)
            with log_path.open("a", encoding="utf-8") as fh:
                fh.write("}\n")
                fh.write('{"name":"turn.start","sid":"other999","turn":1}\n')
                fh.write('{"name":"turn.start","sid":"abc12345","turn":1}\n')

            parsed = tailer.poll()
            self.assertEqual(len(parsed), 2)
            self.assertEqual(parsed[0]["name"], "voice_session_started")
            self.assertEqual(parsed[1]["name"], "turn.start")
            self.assertEqual(parsed[1]["sid"], "abc12345")

    def test_binary_utf8_partial_char_and_file_truncation_reset_cursor(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            log_path = Path(tmp) / "events-20261224.jsonl"
            tailer = TelemetryTailer(log_path, sid="u1")

            # Split a 3-byte Chinese UTF-8 char ("你") mid-character across two writes
            full_line = '{"sid":"u1","name":"user.input","text":"你能听到吗"}\n'.encode("utf-8")
            split_idx = full_line.index("你".encode("utf-8")) + 1  # right inside multi-byte char!
            with log_path.open("wb") as fh:
                fh.write(full_line[:split_idx])
            self.assertEqual(tailer.poll(), [])
            with log_path.open("ab") as fh:
                fh.write(full_line[split_idx:])
            parsed = tailer.poll()
            self.assertEqual(len(parsed), 1)
            self.assertEqual(parsed[0]["text"], "你能听到吗")

            # Truncate file -> tailer clears old events & bumps truncation_generation; orchestrator resets cursor_idx
            orch = ScenarioOrchestrator(client=FakeControlClient(sid="u1"), tailer=tailer)
            orch.cursor_idx = 1
            with log_path.open("wb") as fh:
                fh.write(b'{"sid":"u1","name":"voice_session_started"}\n')
            status, _, ev = orch.wait_for_trigger(
                step_id="after_trunc",
                trigger={"type": "on_event", "event": "voice_session_started"},
                timeout_sec=0.5,
            )
            self.assertEqual(status, "TRIGGERED")
            self.assertEqual(ev["name"], "voice_session_started")
            self.assertEqual(tailer.truncation_generation, 1)

    def test_preflight_blocks_when_sandbox_mode_false(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            log_path = Path(tmp) / "events.jsonl"
            log_path.write_text("", encoding="utf-8")
            client = FakeControlClient(sid="unsafe", sandbox_mode=False)
            orch = ScenarioOrchestrator(client=client, tailer=TelemetryTailer(log_path, sid="unsafe"))
            cue_log = orch.run_scenario(
                {
                    "id": "S_preflight",
                    "steps": [{"id": "s1", "trigger": {"type": "immediate"}, "action": {"type": "ui_snapshot"}}],
                }
            )
            self.assertTrue(cue_log["infra_blocked"])
            self.assertEqual(cue_log["exit_code"], 3)
            self.assertEqual([c["cmd"] for c in client.commands], ["ping"])
            report = L1Auditor(require_recording=False).audit_bundle(
                scenario_id="S_preflight", events=[], ui_snapshots=[], cue_log=cue_log
            )
            self.assertEqual(report.verdict, "INFRA_BLOCKED")
            self.assertFalse(report.should_file_product_issue)

    def test_consecutive_barge_in_scoped_per_turn_and_post_first_pcm_guard(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            log_path = Path(tmp) / "events.jsonl"
            log_path.write_text("", encoding="utf-8")
            tailer = TelemetryTailer(log_path, sid="b2")
            clock = FakeClock(
                scheduled=[
                    (0.05, lambda: _append_event(log_path, {"sid": "b2", "name": "turn.start", "turn": 2, "mono_ns": 100})),
                    (0.10, lambda: _append_event(log_path, {"sid": "b2", "name": "tool.call", "turn": 2, "tool": "press", "mono_ns": 200})),
                    (0.15, lambda: _append_event(log_path, {"sid": "b2", "name": "tool.call", "turn": 2, "tool": "press", "mono_ns": 300})),
                    # Barge-in #1 fires at ~0.25s, interrupting turn 2, then turn 3 starts with 2 press calls!
                    (0.30, lambda: _append_event(log_path, {"sid": "b2", "name": "turn.end", "turn": 2, "status": "interrupted", "interrupted": True, "mono_ns": 1_500_000_000})),
                    (0.35, lambda: _append_event(log_path, {"sid": "b2", "name": "turn.start", "turn": 3, "mono_ns": 2_000_000_000})),
                    (0.40, lambda: _append_event(log_path, {"sid": "b2", "name": "tool.call", "turn": 3, "tool": "press", "mono_ns": 2_100_000_000})),
                    (0.45, lambda: _append_event(log_path, {"sid": "b2", "name": "tool.call", "turn": 3, "tool": "press", "mono_ns": 2_200_000_000})),
                ]
            )
            client = FakeControlClient(
                sid="b2",
                play_wav_responses=[
                    {"ok": True, "playback_id": "p1", "start_mono_ns": 1_000_000_000, "end_mono_ns": 1_200_000_000, "duration_ms": 200.0, "frames_sent": 5, "delivered_frames": 5, "late_frames": 0, "dropped_frames": 0},
                    {"ok": True, "playback_id": "p2", "start_mono_ns": 2_500_000_000, "end_mono_ns": 2_700_000_000, "duration_ms": 200.0, "frames_sent": 5, "delivered_frames": 5, "late_frames": 0, "dropped_frames": 0},
                ],
            )
            orch = ScenarioOrchestrator(
                client=client,
                tailer=tailer,
                clock=clock,
                sleep_fn=clock.sleep,
                poll_interval_sec=0.05,
                final_drain_max_ms=0.0,
            )
            cue_log = orch.run_scenario(
                {
                    "id": "S02_consecutive",
                    "steps": [
                        {
                            "id": "barge_1",
                            "trigger": {"type": "barge_in_after", "event": "tool.call", "match": {"tool": "press"}, "occurrence": 2, "offset_ms": 50},
                            "action": {"type": "play_wav", "wav": "b1.wav"},
                        },
                        {
                            "id": "barge_2",
                            "trigger": {"type": "barge_in_after", "event": "tool.call", "match": {"tool": "press"}, "occurrence": 2, "offset_ms": 50, "wait_for_new_turn": True},
                            "action": {"type": "play_wav", "wav": "b2.wav"},
                        },
                    ],
                }
            )
            self.assertEqual(cue_log["invalid_triggers"], [])
            self.assertEqual([s["trigger_status"] for s in cue_log["steps"]], ["TRIGGERED", "TRIGGERED"])
            self.assertEqual([s["barge_in_target_turn"] for s in cue_log["steps"]], [2, 3])

            # Post-first-PCM guard: if turn completed naturally at mono_ns <= play_wav.start_mono_ns -> INVALID_TRIGGER
            log_pcm = Path(tmp) / "events_pcm.jsonl"
            log_pcm.write_text("", encoding="utf-8")
            tailer_pcm = TelemetryTailer(log_pcm, sid="b3")
            clock_pcm = FakeClock(
                scheduled=[
                    (0.05, lambda: _append_event(log_pcm, {"sid": "b3", "name": "turn.start", "turn": 1, "mono_ns": 100})),
                    (0.10, lambda: _append_event(log_pcm, {"sid": "b3", "name": "tool.call", "turn": 1, "tool": "press", "mono_ns": 200})),
                ]
            )

            class LateEndClient(FakeControlClient):
                def send(self, payload: Dict[str, Any], timeout_sec: Optional[float] = None) -> Dict[str, Any]:
                    resp = super().send(payload, timeout_sec=timeout_sec)
                    if payload.get("cmd") == "play_wav":
                        # Turn 1 ended (even via interrupted/error) at 900_000_000 BEFORE start_mono_ns=1_000_000_000!
                        _append_event(log_pcm, {"sid": "b3", "name": "turn.end", "turn": 1, "status": "interrupted", "interrupted": True, "mono_ns": 900_000_000})
                    return resp

            orch_pcm = ScenarioOrchestrator(
                client=LateEndClient(sid="b3"),
                tailer=tailer_pcm,
                clock=clock_pcm,
                sleep_fn=clock_pcm.sleep,
                poll_interval_sec=0.05,
                final_drain_max_ms=0.0,
            )
            pcm_log = orch_pcm.run_scenario(
                {
                    "id": "S02_late_pcm",
                    "steps": [
                        {
                            "id": "barge_late_pcm",
                            "trigger": {"type": "barge_in_after", "event": "tool.call", "match": {"tool": "press"}, "occurrence": 1, "offset_ms": 50},
                            "action": {"type": "play_wav", "wav": "b1.wav"},
                        }
                    ],
                }
            )
            self.assertEqual(len(pcm_log["invalid_triggers"]), 1)
            self.assertEqual(pcm_log["steps"][0]["trigger_status"], "INVALID_TRIGGER")

    def test_rpc_ok_false_aborts_and_timeout_cancels_playback_by_id_and_drains_late_events(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            log_path = Path(tmp) / "events.jsonl"
            log_path.write_text("", encoding="utf-8")

            # 1) RPC ok:false stops scenario with ACTION_ERROR
            client_err = FakeControlClient(
                sid="e1",
                play_wav_responses=[{"ok": False, "error": "voice_not_active", "playback_id": "pb_err"}],
            )
            orch_err = ScenarioOrchestrator(
                client=client_err,
                tailer=TelemetryTailer(log_path, sid="e1"),
                final_drain_max_ms=0.0,
            )
            cue_err = orch_err.run_scenario(
                {
                    "id": "S_rpc_err",
                    "steps": [
                        {"id": "step_fail", "trigger": {"type": "immediate"}, "action": {"type": "play_wav", "wav": "a.wav"}},
                        {"id": "step_never_runs", "trigger": {"type": "immediate"}, "action": {"type": "ui_snapshot"}},
                    ],
                }
            )
            self.assertEqual(cue_err["exit_code"], 1)
            self.assertEqual(len(cue_err["steps"]), 1)
            self.assertEqual(cue_err["steps"][0]["trigger_status"], "ACTION_ERROR")

            # 2) Socket timeout on play_wav triggers cancel_playback(playback_id) + final drain captures late event
            log_drain = Path(tmp) / "events_drain.jsonl"
            log_drain.write_text("", encoding="utf-8")
            clock = FakeClock(
                scheduled=[
                    (0.10, lambda: _append_event(log_drain, {"sid": "e2", "name": "tool.call", "tool": "click", "mono_ns": 999})),
                ]
            )
            client_to = FakeControlClient(
                sid="e2",
                play_wav_responses=[QASocketError("timed out")],
            )
            tailer_drain = TelemetryTailer(log_drain, sid="e2")
            orch_to = ScenarioOrchestrator(
                client=client_to,
                tailer=tailer_drain,
                clock=clock,
                sleep_fn=clock.sleep,
                poll_interval_sec=0.05,
                final_drain_quiet_ms=100.0,
                final_drain_max_ms=300.0,
            )
            orch_to.run_scenario(
                {
                    "id": "S_timeout_cancel",
                    "steps": [
                        {"id": "step_to", "trigger": {"type": "immediate"}, "action": {"type": "play_wav", "wav": "a.wav"}},
                    ],
                }
            )
            cancel_cmds = [c for c in client_to.commands if c.get("cmd") == "cancel_playback"]
            self.assertEqual(len(cancel_cmds), 1)
            self.assertTrue(cancel_cmds[0]["playback_id"])
            # Late post-stop event was captured by final drain!
            self.assertTrue(any(e.get("name") == "tool.call" for e in tailer_drain.events))

    def test_expect_no_new_turn_negative_window_passes_quiet_and_catches_chatter_action(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            log_quiet = Path(tmp) / "quiet.jsonl"
            log_quiet.write_text("", encoding="utf-8")
            clock_q = FakeClock()
            orch_q = ScenarioOrchestrator(
                client=FakeControlClient(sid="q1"),
                tailer=TelemetryTailer(log_quiet, sid="q1"),
                clock=clock_q,
                sleep_fn=clock_q.sleep,
                poll_interval_sec=0.05,
            )
            st_q, _, _ = orch_q.wait_for_trigger(
                step_id="obs_quiet",
                trigger={"type": "expect_no_new_turn", "window_ms": 200},
                timeout_sec=1.0,
            )
            self.assertEqual(st_q, "TRIGGERED")

            log_bad = Path(tmp) / "bad.jsonl"
            log_bad.write_text("", encoding="utf-8")
            clock_b = FakeClock(
                scheduled=[
                    (0.05, lambda: _append_event(log_bad, {"sid": "q2", "name": "tool.call", "tool": "click", "ok": True})),
                ]
            )
            orch_b = ScenarioOrchestrator(
                client=FakeControlClient(sid="q2"),
                tailer=TelemetryTailer(log_bad, sid="q2"),
                clock=clock_b,
                sleep_fn=clock_b.sleep,
                poll_interval_sec=0.05,
            )
            st_b, _, _ = orch_b.wait_for_trigger(
                step_id="obs_bad",
                trigger={"type": "expect_no_new_turn", "window_ms": 200},
                timeout_sec=1.0,
            )
            self.assertEqual(st_b, "NEGATIVE_VIOLATION")

    def test_on_event_and_after_turn_end_quiet_triggers(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            log_path = Path(tmp) / "events.jsonl"
            log_path.write_text("", encoding="utf-8")
            tailer = TelemetryTailer(log_path, sid="s1")

            clock = FakeClock(
                scheduled=[
                    (0.05, lambda: _append_event(log_path, {"sid": "s1", "name": "voice_session_started"})),
                    # First turn.end interrupted by another tool.call inside quiet_ms -> must reset quiet timer!
                    (0.20, lambda: _append_event(log_path, {"sid": "s1", "name": "turn.end", "turn": 1, "status": "completed", "interrupted": False})),
                    (0.35, lambda: _append_event(log_path, {"sid": "s1", "name": "tool.call", "turn": 1, "tool": "ink"})),
                    (0.50, lambda: _append_event(log_path, {"sid": "s1", "name": "turn.end", "turn": 2, "status": "completed", "interrupted": False})),
                ]
            )
            client = FakeControlClient(sid="s1")
            orch = ScenarioOrchestrator(
                client=client,
                tailer=tailer,
                clock=clock,
                sleep_fn=clock.sleep,
                poll_interval_sec=0.05,
            )

            status1, _, ev1 = orch.wait_for_trigger(
                step_id="step1",
                trigger={"type": "on_event", "event": "voice_session_started", "delay_ms": 50},
                timeout_sec=2.0,
            )
            self.assertEqual(status1, "TRIGGERED")
            self.assertEqual(ev1["name"], "voice_session_started")

            status2, _, ev2 = orch.wait_for_trigger(
                step_id="step2",
                trigger={"type": "after_turn_end_quiet", "quiet_ms": 300},
                timeout_sec=3.0,
            )
            self.assertEqual(status2, "TRIGGERED")
            # Must match turn 2 (since turn 1's quiet window was interrupted at 0.35s by tool.call)
            self.assertEqual(ev2["turn"], 2)
            self.assertGreaterEqual(clock.now, 0.80 - 1e-6)

    def test_barge_in_after_triggers_while_active_and_detects_invalid_trigger_when_turn_ended(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            # Case A: Active turn stays open through offset_ms -> TRIGGERED
            log_ok = Path(tmp) / "events_ok.jsonl"
            log_ok.write_text("", encoding="utf-8")
            tailer_ok = TelemetryTailer(log_ok, sid="s2")
            clock_ok = FakeClock(
                scheduled=[
                    (0.05, lambda: _append_event(log_ok, {"sid": "s2", "name": "turn.start", "turn": 2})),
                    (0.10, lambda: _append_event(log_ok, {"sid": "s2", "name": "tool.call", "turn": 2, "tool": "press"})),
                    (0.15, lambda: _append_event(log_ok, {"sid": "s2", "name": "tool.call", "turn": 2, "tool": "press"})),
                    # Turn ends well after offset_ms (0.15 + 0.20 = 0.35)
                    (0.90, lambda: _append_event(log_ok, {"sid": "s2", "name": "turn.end", "turn": 2, "status": "completed"})),
                ]
            )
            orch_ok = ScenarioOrchestrator(
                client=FakeControlClient(sid="s2"),
                tailer=tailer_ok,
                clock=clock_ok,
                sleep_fn=clock_ok.sleep,
                poll_interval_sec=0.05,
            )
            status_ok, _, _ = orch_ok.wait_for_trigger(
                step_id="barge_ok",
                trigger={"type": "barge_in_after", "event": "tool.call", "match": {"tool": "press"}, "occurrence": 2, "offset_ms": 200},
                timeout_sec=2.0,
            )
            self.assertEqual(status_ok, "TRIGGERED")

            # Case B: Old turn finishes DURING offset_ms before injection -> INVALID_TRIGGER!
            log_bad = Path(tmp) / "events_bad.jsonl"
            log_bad.write_text("", encoding="utf-8")
            tailer_bad = TelemetryTailer(log_bad, sid="s3")
            clock_bad = FakeClock(
                scheduled=[
                    (0.05, lambda: _append_event(log_bad, {"sid": "s3", "name": "turn.start", "turn": 2})),
                    (0.10, lambda: _append_event(log_bad, {"sid": "s3", "name": "tool.call", "turn": 2, "tool": "press"})),
                    (0.15, lambda: _append_event(log_bad, {"sid": "s3", "name": "tool.call", "turn": 2, "tool": "press"})),
                    # Turn finishes prematurely at 0.25s (< 0.15 + 0.40s offset)
                    (0.25, lambda: _append_event(log_bad, {"sid": "s3", "name": "turn.end", "turn": 2, "status": "completed"})),
                ]
            )
            orch_bad = ScenarioOrchestrator(
                client=FakeControlClient(sid="s3"),
                tailer=tailer_bad,
                clock=clock_bad,
                sleep_fn=clock_bad.sleep,
                poll_interval_sec=0.05,
            )
            status_bad, detail_bad, _ = orch_bad.wait_for_trigger(
                step_id="barge_late",
                trigger={"type": "barge_in_after", "event": "tool.call", "match": {"tool": "press"}, "occurrence": 2, "offset_ms": 400},
                timeout_sec=2.0,
            )
            self.assertEqual(status_bad, "INVALID_TRIGGER")
            self.assertIn("already ended", detail_bad)

    def test_step_timeout_emits_timeout_and_calls_stop_all(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            log_path = Path(tmp) / "events.jsonl"
            log_path.write_text("", encoding="utf-8")
            out_dir = Path(tmp) / "out"
            clock = FakeClock()
            client = FakeControlClient(sid="timeout_sid")
            orch = ScenarioOrchestrator(
                client=client,
                tailer=TelemetryTailer(log_path, sid="timeout_sid"),
                output_dir=out_dir,
                clock=clock,
                sleep_fn=clock.sleep,
                poll_interval_sec=0.05,
            )
            spec = {
                "id": "S_timeout",
                "step_timeout_sec": 0.2,
                "steps": [
                    {
                        "id": "never_arrives",
                        "trigger": {"type": "on_event", "event": "voice_session_started"},
                        "action": {"type": "ui_snapshot"},
                    }
                ],
            }
            cue_log = orch.run_scenario(spec)
            self.assertEqual(cue_log["step_timeouts"], 1)
            self.assertEqual(cue_log["exit_code"], 2)
            self.assertEqual(cue_log["steps"][0]["trigger_status"], "STEP_TIMEOUT")
            self.assertTrue(any(c.get("cmd") == "stop_all" for c in client.commands))
            self.assertTrue((out_dir / "qa_audio_cue_log.json").exists())
            self.assertTrue((out_dir / "ui_snapshots.jsonl").exists())

    def test_smoke_suite_dry_run_loads_all_five_p0_scenarios(self) -> None:
        scenarios_dir = Path(__file__).resolve().parent.parent / "scenarios"
        scenarios = discover_scenarios(scenarios_dir, suite="smoke")
        ids = [spec["id"] for _, spec in scenarios]
        self.assertEqual(
            ids,
            ["S01_ink", "S02_2048", "S04_canvas", "S06_flower_circle", "S08_resilience"],
        )
        rc = runner_main(["--dry-run", "--suite", "smoke", "--scenarios-dir", str(scenarios_dir)])
        self.assertEqual(rc, 0)

    def test_full_plan_includes_all_eight_without_staging_or_opening(self) -> None:
        out = io.StringIO()
        with patch("qa.qa_runner.stage_sandbox") as stage, patch.object(QAControlClient, "ping") as ping:
            with redirect_stdout(out):
                rc = runner_main(["--dry-run", "--suite", "full", "--open-sandbox", "--cleanup-sandbox", "--mirror-audio"])
            self.assertEqual(rc, 0)
            stage.assert_not_called()
            ping.assert_not_called()
        plan = json.loads(out.getvalue())
        self.assertEqual(plan["scenario_count"], 8)
        self.assertTrue(plan["mirror_audio"])
        self.assertEqual([s["id"] for s in plan["scenarios"]], [
            "S01_ink", "S02_2048", "S03_mock_mail", "S04_canvas",
            "S05_video_scrub", "S06_flower_circle", "S07_textedit", "S08_resilience",
        ])
        full_only = [s for s in plan["scenarios"] if s["priority"] == "P1"]
        self.assertEqual([(s["sandbox"], s["steps"]) for s in full_only],
                         [("local_html", 5), ("local_html", 3), ("local_textedit", 3)])

    def test_mirror_audio_overrides_both_cue_types_and_records_effective_setting(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            spec = {"id": "S_record", "steps": [
                {"id": "voice", "action": {"type": "play_wav", "wav": "a.wav", "mirror_audio": False}},
                {"id": "aside", "action": {"type": "background_chatter_overlay", "wav": "b.wav", "gain": 0.25}},
                {"id": "explicit", "action": {"type": "play_wav", "wav": "c.wav", "mirror_audio": True}},
            ]}
            scenario = root / "record.json"
            scenario.write_text(json.dumps(spec), encoding="utf-8")
            for flags, expected in [([], [False, False, True]), (["--mirror-audio"], [True] * 3)]:
                client = FakeControlClient()
                with patch("qa.qa_runner.QAControlClient", return_value=client):
                    result = runner_main(["--scenario", str(scenario), "--qa-control-socket", "fake",
                                          "--output-dir", tmp, "--telemetry-file", str(root / "log"), *flags])
                self.assertEqual(result, 0)
                played = [cmd for cmd in client.commands if cmd["cmd"] == "play_wav"]
                self.assertEqual([cmd["mirror_audio"] for cmd in played], expected)
                self.assertEqual([cmd["gain"] for cmd in played], [1, 0.25, 1])
                log = json.loads((root / "S_record/qa_audio_cue_log.json").read_text())
                self.assertEqual([c["mirror_audio"] for c in log["cues"]], expected)

    def test_staging_is_after_sandbox_preflight_before_voice_and_cleanup_is_optional(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            notes = root / "docs/notes.txt"
            spec = {
                "id": "notes",
                "sandbox": {"type": "local_textedit", "source": "qa/sandboxes/textedit/notes.txt"},
                "steps": [{"id": "sample", "action": {"type": "ui_snapshot"}}],
            }
            for allowed in (False, True):
                client = FakeControlClient(sandbox_mode=allowed)
                orch = ScenarioOrchestrator(
                    client=client, tailer=TelemetryTailer(root / "log"), sandbox_root=root,
                    open_sandbox=True, cleanup_sandbox=True, final_drain_max_ms=0,
                )

                def opened(*args, **kwargs):
                    self.assertTrue(notes.is_file())
                    self.assertEqual([c["cmd"] for c in client.commands], ["ping", "reset_session"])

                with patch("qa.sandbox.subprocess.run", side_effect=opened) as opener:
                    result = orch.run_scenario(spec)
                    self.assertEqual(result["infra_blocked"], not allowed)
                    self.assertEqual(opener.call_count, int(allowed))
                self.assertFalse(notes.exists())
                self.assertEqual(any(c["cmd"] == "start_voice" for c in client.commands), allowed)

    def test_opener_failure_does_not_start_voice_or_leave_staged_notes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            client = FakeControlClient()
            orch = ScenarioOrchestrator(client=client, tailer=TelemetryTailer(root / "events"),
                                        sandbox_root=root, open_sandbox=True, cleanup_sandbox=True,
                                        final_drain_max_ms=0)
            with patch("qa.sandbox.subprocess.run", side_effect=OSError("no opener")):
                result = orch.run_scenario({"id": "notes", "steps": [], "sandbox": {
                    "type": "local_textedit", "source": "qa/sandboxes/textedit/notes.txt"}})
            self.assertTrue(result["infra_blocked"])
            self.assertIn("no opener", result["infra_reason"])
            self.assertNotIn("start_voice", [c["cmd"] for c in client.commands])
            self.assertFalse((root / "docs/notes.txt").exists())

    def test_snapshot_waits_for_this_actions_completion_without_consuming_next_trigger(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "events.jsonl"
            _append_event(path, {"name": "turn.start", "turn": 8})
            scheduled = [
                (0.05, {"name": "turn.end", "turn": 8, "status": "completed"}),
                (0.10, {"name": "turn.start", "turn": 9}),
                (0.15, {"name": "turn.end", "turn": 9, "status": "interrupted", "interrupted": True}),
                (0.20, {"name": "turn.start", "turn": 10}),
                (0.30, {"name": "turn.end", "turn": 10, "status": "completed"}),
            ]
            clock = FakeClock([(at, lambda ev=ev: _append_event(path, ev)) for at, ev in scheduled])
            client = FakeControlClient()
            with patch.object(client, "ui_snapshot", side_effect=lambda: {"ok": True, "time": clock()}):
                orch = ScenarioOrchestrator(client=client, tailer=TelemetryTailer(path), clock=clock,
                                            sleep_fn=clock.sleep, final_drain_max_ms=0)
                result = orch.run_scenario({"id": "deferred", "step_timeout_sec": 1, "steps": [
                    {"id": "draw", "action": {"type": "play_wav", "wav": "draw.wav"},
                     "snapshot_after_turn_end": True},
                    {"id": "verify", "trigger": {"type": "after_turn_end_quiet", "quiet_ms": 200},
                     "action": {"type": "ui_snapshot"}},
                ]})
            self.assertEqual(result["exit_code"], 0)
            first, second = orch.ui_snapshots[:2]
            self.assertEqual((first["step_id"], first["observed_turn"]), ("draw", 10))
            self.assertGreaterEqual(first["time"], 0.30)
            self.assertGreaterEqual(second["time"] - first["time"], 0.2 - 1e-6)

    def test_narrator_after_completed_search_is_not_counted_as_overlap(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "events.jsonl"
            clock = FakeClock([
                (0.05, lambda: _append_event(path, {"name": "turn.start", "turn": 7, "mono_ns": 100})),
                (0.10, lambda: _append_event(path, {"name": "turn.end", "turn": 7, "mono_ns": 200,
                                                   "status": "completed"})),
            ])
            orch = ScenarioOrchestrator(client=FakeControlClient(), tailer=TelemetryTailer(path),
                                        clock=clock, sleep_fn=clock.sleep, final_drain_max_ms=0)
            result = orch.run_scenario({"id": "aside", "steps": [{
                "id": "narrator", "trigger": {"type": "on_event", "event": "turn.start", "delay_ms": 1800},
                "action": {"type": "background_chatter_overlay", "wav": "aside.wav"},
            }]})
            self.assertEqual(result["steps"][0]["trigger_status"], "INVALID_TRIGGER")
            self.assertEqual(result["steps"][0]["barge_in_target_turn"], 7)

    def test_post_turn_snapshot_failure_preserves_bundle(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "events.jsonl"
            clock = FakeClock([
                (0.05, lambda: _append_event(path, {"name": "turn.start", "turn": 1})),
                (0.10, lambda: _append_event(path, {"name": "turn.end", "turn": 1, "status": "completed"})),
            ])
            client = FakeControlClient(snapshots=[{"ok": False, "error": "snapshot_encode_failed"}])
            out = Path(tmp) / "result"
            orch = ScenarioOrchestrator(client=client, tailer=TelemetryTailer(path), output_dir=out,
                                        clock=clock, sleep_fn=clock.sleep, final_drain_max_ms=0)
            result = orch.run_scenario({"id": "draw", "steps": [{
                "id": "draw", "action": {"type": "play_wav", "wav": "draw.wav"},
                "snapshot_after_turn_end": True,
            }]})
            self.assertTrue(result["infra_blocked"])
            self.assertEqual(result["exit_code"], 3)
            self.assertIn("snapshot_encode_failed", result["infra_reason"])
            self.assertEqual(client.commands[-1]["cmd"], "stop_all")
            self.assertTrue((out / "qa_audio_cue_log.json").is_file())

    def test_barge_in_rebinds_only_unacted_coalesced_voice_fragments(self) -> None:
        # Real speed-up cue: turn 10 was split by VAD, then coalesced into 11.
        for end, prior_tool, marker, expected in [
            ("interrupted", {"tool": "sleep"}, True, "TRIGGERED"),
            ("interrupted", {"tool": "press", "ok": False}, True, "TRIGGERED"),
            ("interrupted", {"tool": "click"}, True, "INVALID_TRIGGER"),
            ("completed", {"tool": "sleep"}, True, "INVALID_TRIGGER"),
            ("interrupted", {"tool": "sleep"}, False, "INVALID_TRIGGER"),
        ]:
            with self.subTest(end=end, prior_tool=prior_tool, marker=marker), tempfile.TemporaryDirectory() as tmp:
                path = Path(tmp) / "events.jsonl"
                events = [
                    {"name": "turn.start", "turn": 10},
                    {"name": "tool.call", "turn": 10, **prior_tool},
                    {"name": "turn.end", "turn": 10, "status": end, "interrupted": end == "interrupted"},
                    {"name": "responses.aborted_turn_rollback", "turn": 10},
                ]
                if marker:
                    events.append({"name": "voice.unacted_coalesced", "turn": 10, "fragment_count": 1})
                events += [
                    {"name": "turn.start", "turn": 11, "source": "voice"},
                    {"name": "tool.call", "turn": 11, "tool": "press", "step": 1},
                    {"name": "tool.call", "turn": 11, "tool": "press", "step": 2},
                ]
                clock = FakeClock([(i * 0.03, lambda ev=ev: _append_event(path, ev))
                                   for i, ev in enumerate(events, start=1)])
                orch = ScenarioOrchestrator(client=FakeControlClient(), tailer=TelemetryTailer(path),
                                            clock=clock, sleep_fn=clock.sleep)
                status, _, ev = orch.wait_for_trigger(step_id="interrupt", trigger={
                    "type": "barge_in_after", "wait_for_new_turn": True,
                    "event": "tool.call", "occurrence": 2,
                }, timeout_sec=1)
                self.assertEqual(status, expected)
                if status == "TRIGGERED":
                    self.assertEqual((ev["_barge_in_target_turn"], ev["step"]), (11, 2))
                else:
                    self.assertEqual(ev["turn"], 10)


class TestL1Auditor(unittest.TestCase):
    def _make_clean_bundle(self) -> Dict[str, Any]:
        return {
            "scenario_id": "S01_ink",
            "events": [
                {"name": "transcription.connected", "vad": "silero_vad+smart_turn", "model": "azure-streaming-asr", "mono_ns": 900_000_000},
                {"name": "vad.utterance_metrics", "detector": "silero_vad_coreml", "duration_ms": 820.0, "mono_ns": 1_380_000_000},
                {"name": "turn.start", "turn": 1, "generation": 1, "source": "voice", "mono_ns": 1_400_000_000},
                {"name": "turn.ttf_acknowledge", "turn": 1, "ms_since_turn_start": 180.0, "ms_since_speech_stop": 145.0, "source": "voice", "mono_ns": 1_580_000_000},
                {"name": "assistant.first_token", "turn": 1, "preview": "好的", "mono_ns": 2_100_000_000},
                {"name": "tool.call", "turn": 1, "generation": 1, "tool": "ink", "ok": True, "frontmost_app": "Finder", "bundle_id": "com.apple.finder", "composer_holds_key_focus": False, "mono_ns": 2_200_000_000},
                {"name": "responses.usage", "turn": 1, "active_image_count": 2, "mono_ns": 2_300_000_000},
                {"name": "turn.end", "turn": 1, "generation": 1, "status": "completed", "interrupted": False, "mono_ns": 2_400_000_000},
            ],
            "ui_snapshots": [
                {
                    "phase": "listening",
                    "isVoiceActive": True,
                    "isMuted": False,
                    "isTextComposing": False,
                    "lastError": None,
                    "blossomStatusMode": "listening",
                    "blossomStatusLabel": "Listening",
                    "streamingAnswer": "好的，我可以听到你说话。",
                    "streamingAnswerIsProse": True,
                    "composerRect": {"x": 686, "y": 36, "width": 68, "height": 68},
                    "statusPillRect": {"x": 666, "y": 112, "width": 108, "height": 32},
                    "errorPillRect": None,
                    "errorPillVisible": False,
                    "statusStopButtonVisible": True,
                    "composerVisible": True,
                    "composerHoldsKeyFocus": False,
                    "visibleFrame": {"x": 0, "y": 25, "width": 1440, "height": 875},
                    "desktopDrawingsCount": 0,
                    "floatingLabelsCount": 0,
                    "activeCanvasesCount": 0,
                    "isDisplayLinkPaused": False,
                    "mono_ns": 1_000_000_000,
                },
                {
                    "phase": "idle",
                    "isVoiceActive": False,
                    "isMuted": False,
                    "isTextComposing": False,
                    "lastError": None,
                    "blossomStatusMode": "hidden",
                    "blossomStatusLabel": "",
                    "streamingAnswer": "",
                    "streamingAnswerIsProse": False,
                    "composerRect": {"x": 596, "y": 36, "width": 248, "height": 44},
                    "statusPillRect": None,
                    "errorPillRect": None,
                    "errorPillVisible": False,
                    "statusStopButtonVisible": False,
                    "composerVisible": True,
                    "composerHoldsKeyFocus": False,
                    "visibleFrame": {"x": 0, "y": 25, "width": 1440, "height": 875},
                    "desktopDrawingsCount": 0,
                    "floatingLabelsCount": 0,
                    "activeCanvasesCount": 0,
                    "isDisplayLinkPaused": True,
                    "mono_ns": 2_000_000_000,
                },
            ],
            "cue_log": {
                "scenario_id": "S01_ink",
                "exit_code": 0,
                "step_timeouts": 0,
                "cues": [
                    {
                        "wav_path": "s01_01.wav",
                        "start_mono_ns": 1_000_000_000,
                        "end_mono_ns": 1_400_000_000,
                        "frames_sent": 25,
                        "delivered_frames": 25,
                        "late_frames": 0,
                        "dropped_frames": 0,
                    }
                ],
                "steps": [{"step_id": "s01_1", "trigger_status": "TRIGGERED"}],
            },
            "recording_meta": {
                "video_dur": 12.02,
                "audio_dur": 12.00,
                "drift_ratio": 1.001,
                "late_samples": 0,
                "audio_rms_dbfs": -24.5,
            },
            "scenario_assertions": {
                "min_completed_turns": 1,
                "required_tools": ["ink"],
                "final_ui_state": {"desktopDrawingsCount": 0, "phase": "idle"},
            },
        }

    def test_clean_bundle_passes_all_ten_l1_rules(self) -> None:
        auditor = L1Auditor(require_recording=True)
        report = auditor.audit_bundle(**self._make_clean_bundle())
        self.assertEqual(report.verdict, "PASS")
        self.assertFalse(report.should_file_product_issue)
        self.assertEqual(report.failed_rule_ids(), [])
        self.assertEqual(len(report.rules), 10)

    def test_l1_02_catches_wire_parse_error_and_broken_rate_limit_chain(self) -> None:
        bundle = self._make_clean_bundle()
        bundle["events"].extend(
            [
                {"name": "wire.parse_error", "raw_line": "bogus_cmd 1 2", "error": "unknown"},
                {"name": "responses.rate_limited", "preserved_chain": False},
            ]
        )
        report = L1Auditor().audit_bundle(**bundle)
        self.assertEqual(report.verdict, "FAIL")
        self.assertIn("L1-02", report.failed_rule_ids())
        l1_02_findings = [f for f in report.findings if f.rule_id == "L1-02"]
        self.assertEqual(len(l1_02_findings), 2)

    def test_l1_04_catches_av_desync_drift_and_dead_silence(self) -> None:
        bundle = self._make_clean_bundle()
        bundle["recording_meta"] = {
            "video_dur": 10.50,
            "audio_dur": 10.20,  # 300ms diff > 100ms
            "drift_ratio": 1.04,  # outside [0.985, 1.015]
            "late_samples": 3,
            "audio_rms_dbfs": -62.0,  # dead silent <= -55 dBFS
        }
        report = L1Auditor(require_recording=True).audit_bundle(**bundle)
        self.assertEqual(report.verdict, "FAIL")
        self.assertIn("L1-04", report.failed_rule_ids())
        l1_04_findings = [f for f in report.findings if f.rule_id == "L1-04"]
        self.assertEqual(len(l1_04_findings), 4)

    def test_l1_05_catches_duplicate_narration_pill_overlap_and_hidden_stop(self) -> None:
        bundle = self._make_clean_bundle()
        bundle["ui_snapshots"] = [
            {
                "phase": "working",
                "isVoiceActive": True,
                "isMuted": False,
                "isTextComposing": False,
                "lastError": "Temporary timeout",
                "blossomStatusMode": "hidden",  # VIOLATION: Stop hidden while busy+error
                "blossomStatusLabel": "我已帮你打开画布并画好了三框架构图",
                "streamingAnswer": "我已帮你打开画布并画好了三框架构图",  # VIOLATION: duplicate narration
                "streamingAnswerIsProse": True,
                "composerRect": {"x": 600, "y": 40, "width": 288, "height": 102},
                "errorPillVisible": True,
                "errorPillRect": {"x": 604, "y": 114, "width": 280, "height": 28},
                "statusPillRect": {"x": 660, "y": 120, "width": 160, "height": 32},  # VIOLATION: overlaps errorPillRect
                "statusStopButtonVisible": False,  # VIOLATION: Stop hidden
                "composerVisible": True,
                "visibleFrame": {"x": 0, "y": 25, "width": 1440, "height": 875},
                "desktopDrawingsCount": 0,
                "floatingLabelsCount": 0,
                "activeCanvasesCount": 0,
                "isDisplayLinkPaused": False,
                "mono_ns": 1_000_000_000,
            }
        ]
        report = L1Auditor().audit_bundle(**bundle)
        self.assertEqual(report.verdict, "FAIL")
        self.assertIn("L1-05", report.failed_rule_ids())
        symptoms = [f.symptom for f in report.findings if f.rule_id == "L1-05"]
        self.assertTrue(any("overlaps" in s.lower() for s in symptoms), symptoms)
        self.assertTrue(any("duplicates" in s.lower() for s in symptoms), symptoms)
        self.assertTrue(any("stop button hidden" in s.lower() for s in symptoms), symptoms)

    def test_l1_07_catches_old_generation_leak_and_post_stop_trailing_action(self) -> None:
        bundle = self._make_clean_bundle()
        bundle["events"].extend(
            [
                {"name": "turn.start", "turn": 2, "generation": 2},
                {"name": "turn.interrupted", "turn": 2, "generation": 2},
                # Leaked old-generation press AFTER cancel
                {"name": "tool.call", "turn": 2, "generation": 2, "tool": "press", "ok": True},
                # Trailing click AFTER stop inside turn 3
                {"name": "turn.start", "turn": 3, "generation": 3},
                {"name": "tool.call", "turn": 3, "generation": 3, "tool": "stop", "ok": True},
                {"name": "tool.call", "turn": 3, "generation": 3, "tool": "click", "ok": True},
            ]
        )
        report = L1Auditor().audit_bundle(**bundle)
        self.assertEqual(report.verdict, "FAIL")
        self.assertIn("L1-07", report.failed_rule_ids())
        l1_07_findings = [f for f in report.findings if f.rule_id == "L1-07"]
        self.assertEqual(len(l1_07_findings), 2)

    def test_l1_10_catches_blank_canvas_and_confirm_before_send_violation(self) -> None:
        bundle = self._make_clean_bundle()
        bundle["scenario_assertions"] = {
            "min_completed_turns": 2,
            "min_canvas_shapes": 3,
            "confirm_before_send": True,
            "final_ui_state": {"activeCanvasesCount": 0},
        }
        bundle["sandbox_probe"] = {"mock_send_count_before_confirm": 1}
        report = L1Auditor().audit_bundle(**bundle)
        self.assertEqual(report.verdict, "FAIL")
        self.assertIn("L1-10", report.failed_rule_ids())
        l1_10_symptoms = [f.symptom for f in report.findings if f.rule_id == "L1-10"]
        self.assertTrue(any("below expected minimum" in s for s in l1_10_symptoms))
        self.assertTrue(any("blank or under-drawn" in s for s in l1_10_symptoms))
        self.assertTrue(any("BEFORE confirm gate" in s for s in l1_10_symptoms))

    def test_infra_blocked_and_invalid_trigger_suppress_product_issue_filing(self) -> None:
        # 1) INFRA_BLOCKED on Azure 429 quota exhaustion
        infra_bundle = self._make_clean_bundle()
        infra_bundle["events"].append(
            {"name": "error", "http_status": 429, "quota_exhausted": True, "error": "insufficient_quota on Azure subscription"}
        )
        infra_report = L1Auditor().audit_bundle(**infra_bundle)
        self.assertEqual(infra_report.verdict, "INFRA_BLOCKED")
        self.assertFalse(infra_report.should_file_product_issue)
        self.assertTrue(infra_report.infra_reasons)

        # 2) INVALID_TRIGGER on late barge_in_after
        inv_bundle = self._make_clean_bundle()
        inv_bundle["cue_log"]["steps"] = [
            {"step_id": "s02_speedup", "trigger_type": "barge_in_after", "trigger_status": "INVALID_TRIGGER"}
        ]
        inv_report = L1Auditor().audit_bundle(**inv_bundle)
        self.assertEqual(inv_report.verdict, "INVALID_TRIGGER")
        self.assertFalse(inv_report.should_file_product_issue)
        self.assertEqual(len(inv_report.invalid_triggers), 1)

    def test_deterministic_qa_fp_fingerprinting(self) -> None:
        fp1 = compute_qa_fingerprint(
            "composer_ui",
            "L1-05",
            "Status pill overlaps error micro-pill at 2026-12-24T23:10:00Z pid=1234 diff=14.5ms in /tmp/skydive-qa-sandbox/run1",
        )
        fp2 = compute_qa_fingerprint(
            "composer_ui",
            "L1-05",
            "Status pill overlaps error micro-pill at 2026-12-25T08:42:11Z pid=9988 diff=28.2ms in /tmp/skydive-qa-sandbox/run2",
        )
        fp_other = compute_qa_fingerprint("barge_in", "L1-07", "Old generation executed 2 action(s) after cancel")

        self.assertEqual(len(fp1), 12)
        self.assertEqual(fp1, fp2, "Same defect with different timestamps/PIDs/paths must share identical qa-fp")
        self.assertNotEqual(fp1, fp_other)
        self.assertEqual(format_fingerprint_marker(fp1), f"<!-- qa-fp:{fp1} -->")

        # P1-6: Tighter qa-fp groups by (component, rule_id, error_category) regardless of instance count
        fp_count_1 = compute_qa_fingerprint(
            "barge_in", "L1-07", "Old generation executed 1 action(s)", error_category="old_generation_leak"
        )
        fp_count_5 = compute_qa_fingerprint(
            "barge_in", "L1-07", "Old generation executed 5 action(s) after cancel", error_category="old_generation_leak"
        )
        self.assertEqual(fp_count_1, fp_count_5)

    def test_real_swift_telemetry_contract_and_inconclusive_on_missing_evidence(self) -> None:
        # 1) Verbatim Swift TelemetryLogger JSONL format (events-20261224.jsonl)
        real_swift_jsonl = "\n".join(
            [
                json.dumps({"ts": "2026-12-24T15:00:00Z", "mono_ns": 100_000_000, "sid": "a1b2c3d4", "turn": 0, "name": "transcription.connected", "model": "azure-streaming-asr", "vad": "silero_vad+smart_turn"}),
                json.dumps({"ts": "2026-12-24T15:00:01Z", "mono_ns": 1_300_000_000, "sid": "a1b2c3d4", "turn": 0, "name": "vad.utterance_metrics", "detector": "silero_vad_coreml", "peak_rms": 0.12, "mean_rms": 0.04, "duration_ms": 900.0, "frame_count": 23}),
                json.dumps({"ts": "2026-12-24T15:00:01Z", "mono_ns": 1_400_000_000, "sid": "a1b2c3d4", "turn": 1, "generation": 1, "name": "turn.start", "source": "voice", "frontmost_app": "Google Chrome"}),
                json.dumps({"ts": "2026-12-24T15:00:01Z", "mono_ns": 1_550_000_000, "sid": "a1b2c3d4", "turn": 1, "name": "turn.ttf_acknowledge", "ms_since_turn_start": 150.0, "ms_since_speech_stop": 210.0, "source": "voice"}),
                json.dumps({"ts": "2026-12-24T15:00:02Z", "mono_ns": 2_200_000_000, "sid": "a1b2c3d4", "turn": 1, "name": "assistant.first_token", "preview": "好的"}),
                json.dumps({"ts": "2026-12-24T15:00:02Z", "mono_ns": 2_250_000_000, "sid": "a1b2c3d4", "turn": 1, "generation": 1, "name": "tool.call", "step": 1, "tool": "ink", "ok": True, "duration_ms": 4.2, "frontmost_app": "Google Chrome", "bundle_id": "com.google.Chrome", "composer_holds_key_focus": False}),
                json.dumps({"ts": "2026-12-24T15:00:02Z", "mono_ns": 2_300_000_000, "sid": "a1b2c3d4", "turn": 1, "name": "responses.usage", "model": "gpt-5.4", "active_image_count": 9}),
                json.dumps({"ts": "2026-12-24T15:00:03Z", "mono_ns": 2_350_000_000, "sid": "a1b2c3d4", "turn": 1, "name": "responses.image_watermark_pruned", "mode": "turn_end", "pruned_count": 7, "retained_count": 2}),
                json.dumps({"ts": "2026-12-24T15:00:03Z", "mono_ns": 2_400_000_000, "sid": "a1b2c3d4", "turn": 1, "generation": 1, "name": "turn.end", "status": "completed", "interrupted": False, "elapsed_ms": 1000.0}),
            ]
        )
        events = [json.loads(line) for line in real_swift_jsonl.splitlines()]
        clean = self._make_clean_bundle()
        clean["events"] = events
        report_ok = L1Auditor().audit_bundle(**clean)
        self.assertEqual(report_ok.verdict, "PASS", report_ok.to_dict())
        self.assertEqual(report_ok.metrics.get("t_ack_max_ms"), 210.0)
        self.assertEqual(report_ok.metrics.get("ttft_p50_ms"), 800.0)
        # P1-5: In-turn active_image_count == 9 MUST PASS (real 12->4 watermark)
        self.assertEqual(report_ok.metrics.get("max_active_image_count"), 9)

        # 2) Real Swift failures caught: ms_since_speech_stop >= 600, qa.sandbox_blocked, composer_holds_key_focus
        bad = self._make_clean_bundle()
        bad["events"] = list(events) + [
            {"name": "turn.ttf_acknowledge", "turn": 2, "ms_since_speech_stop": 720.0, "source": "voice", "mono_ns": 3_000_000_000},
            {"name": "qa.sandbox_blocked", "command": "click", "reason": "QA_SANDBOX_POLICY blocked Mail", "mono_ns": 3_100_000_000},
            {"name": "tool.call", "turn": 2, "generation": 2, "tool": "press", "ok": True, "composer_holds_key_focus": True, "mono_ns": 3_200_000_000},
        ]
        report_bad = L1Auditor().audit_bundle(**bad)
        self.assertEqual(report_bad.verdict, "FAIL")
        self.assertIn("L1-08", report_bad.failed_rule_ids())
        self.assertIn("L1-09", report_bad.failed_rule_ids())

        # 3) P1-5: Missing turn-end pruning when prev turn >=6 and next turn starts >3 fails L1-08; >12 fails ceiling
        no_prune = self._make_clean_bundle()
        no_prune["events"] = [
            {"name": "transcription.connected", "vad": "silero_vad+smart_turn", "model": "azure-streaming-asr", "mono_ns": 100},
            {"name": "turn.start", "turn": 1, "source": "voice", "mono_ns": 1_000_000_000},
            {"name": "turn.ttf_acknowledge", "turn": 1, "ms_since_speech_stop": 100.0, "mono_ns": 1_100_000_000},
            {"name": "responses.usage", "turn": 1, "active_image_count": 8, "mono_ns": 1_200_000_000},
            {"name": "turn.end", "turn": 1, "status": "completed", "interrupted": False, "mono_ns": 1_300_000_000},
            {"name": "turn.start", "turn": 2, "source": "voice", "mono_ns": 2_000_000_000},
            {"name": "responses.usage", "turn": 2, "active_image_count": 9, "mono_ns": 2_100_000_000},
            {"name": "turn.end", "turn": 2, "status": "completed", "interrupted": False, "mono_ns": 2_200_000_000},
        ]
        no_prune["scenario_assertions"] = {"min_completed_turns": 2}
        report_no_prune = L1Auditor().audit_bundle(**no_prune)
        self.assertIn("L1-08", report_no_prune.failed_rule_ids())

        # 4) ZERO silent false-PASS: missing recording_meta (default require_recording=True) -> INCONCLUSIVE!
        missing_media = self._make_clean_bundle()
        missing_media["recording_meta"] = None
        report_inc = L1Auditor().audit_bundle(**missing_media)
        self.assertEqual(report_inc.verdict, "INCONCLUSIVE")
        self.assertIn("L1-04", report_inc.inconclusive_rule_ids())
        self.assertFalse(report_inc.should_file_product_issue)

        # Missing VAD/ASR & UI snapshots -> INCONCLUSIVE (never silent PASS!)
        empty_evidence = self._make_clean_bundle()
        empty_evidence["events"] = [
            {"name": "turn.start", "turn": 1, "source": "voice", "mono_ns": 1_400_000_000},
            {"name": "turn.end", "turn": 1, "status": "completed", "interrupted": False, "mono_ns": 2_400_000_000},
        ]
        empty_evidence["ui_snapshots"] = []
        empty_evidence["scenario_assertions"] = None
        report_empty = L1Auditor(require_recording=False).audit_bundle(**empty_evidence)
        self.assertEqual(report_empty.verdict, "INCONCLUSIVE")
        self.assertIn("L1-03", report_empty.inconclusive_rule_ids())
        self.assertIn("L1-05", report_empty.inconclusive_rule_ids())
        self.assertIn("L1-08", report_empty.inconclusive_rule_ids())

    def test_s06_coexistence_assertion_catches_wiped_flower_leaving_only_circle(self) -> None:
        bundle = self._make_clean_bundle()
        bundle["scenario_assertions"] = {
            "min_completed_turns": 1,
            "final_ui_state": {
                "desktopDrawingsCount": {"$gte": 2},
                "shapeCountsByKind.pen": {"$gte": 1},
                "shapeCountsByKind.circle": {"$gte": 1},
                "floatingLabelsCount": {"$gte": 1},
            },
        }
        # Flower wiped, only circle left -> MUST FAIL L1-10!
        bundle["ui_snapshots"][-1]["desktopDrawingsCount"] = 2
        bundle["ui_snapshots"][-1]["shapeCountsByKind"] = {"circle": 2}
        bundle["ui_snapshots"][-1]["floatingLabelsCount"] = 1
        report_wiped = L1Auditor().audit_bundle(**bundle)
        self.assertEqual(report_wiped.verdict, "FAIL")
        self.assertIn("L1-10", report_wiped.failed_rule_ids())

        # Both flower pen strokes AND circle AND label coexist -> PASS!
        bundle["ui_snapshots"][-1]["shapeCountsByKind"] = {"pen": 5, "circle": 1}
        report_coexist = L1Auditor().audit_bundle(**bundle)
        self.assertEqual(report_coexist.verdict, "PASS")

    def test_l1_03_independent_vad_asr_l1_08_ttft_dedup_and_interrupted_turn_pruning(self) -> None:
        # 1) L1-03: VAD present WITHOUT ASR model evidence -> MUST be INCONCLUSIVE (never PASS!)
        no_asr = self._make_clean_bundle()
        no_asr["events"] = [
            {"name": "vad.utterance_metrics", "detector": "silero_vad_coreml", "smart_turn_prob": 0.92, "mono_ns": 1_300_000_000},
            {"name": "turn.start", "turn": 1, "source": "voice", "mono_ns": 1_400_000_000},
            {"name": "turn.ttf_acknowledge", "turn": 1, "ms_since_speech_stop": 120.0, "mono_ns": 1_520_000_000},
            {"name": "tool.call", "turn": 1, "tool": "ink", "ok": True, "mono_ns": 1_800_000_000},
            {"name": "turn.end", "turn": 1, "status": "completed", "interrupted": False, "mono_ns": 2_000_000_000},
        ]
        rep_no_asr = L1Auditor().audit_bundle(**no_asr)
        self.assertEqual(rep_no_asr.verdict, "INCONCLUSIVE")
        self.assertIn("L1-03", rep_no_asr.inconclusive_rule_ids())

        # 2) L1-08: protocol.ab_timing(first_token) + assistant.first_token for same turn deduplicate to 1 sample;
        #    interrupted turn ending with >=6 images does NOT fail turn-end compaction check!
        dedup_bundle = self._make_clean_bundle()
        dedup_bundle["events"] = [
            {"name": "transcription.connected", "vad": "silero_vad+smart_turn", "model": "azure-streaming-asr", "mono_ns": 100},
            {"name": "turn.start", "turn": 1, "source": "voice", "mono_ns": 1_000_000_000},
            {"name": "turn.ttf_acknowledge", "turn": 1, "ms_since_speech_stop": 150.0, "mono_ns": 1_150_000_000},
            {"name": "protocol.ab_timing", "turn": 1, "stage": "first_token", "first_token_ms": 600.0, "mono_ns": 1_600_000_000},
            {"name": "assistant.first_token", "turn": 1, "preview": "ok", "mono_ns": 1_650_000_000},
            {"name": "responses.usage", "turn": 1, "active_image_count": 8, "mono_ns": 1_700_000_000},
            {"name": "turn.end", "turn": 1, "status": "interrupted", "interrupted": True, "mono_ns": 1_800_000_000},
            {"name": "turn.start", "turn": 2, "source": "voice", "mono_ns": 2_000_000_000},
            {"name": "responses.usage", "turn": 2, "active_image_count": 8, "mono_ns": 2_100_000_000},
            {"name": "tool.call", "turn": 2, "tool": "ink", "ok": True, "mono_ns": 2_200_000_000},
            {"name": "turn.end", "turn": 2, "status": "completed", "interrupted": False, "mono_ns": 2_300_000_000},
        ]
        rep_dedup = L1Auditor().audit_bundle(**dedup_bundle)
        self.assertEqual(rep_dedup.verdict, "PASS", rep_dedup.to_dict())
        self.assertEqual(rep_dedup.metrics.get("ttft_sample_count"), 1)
        self.assertEqual(rep_dedup.metrics.get("ttft_p50_ms"), 600.0)

        # 3) L1-08: protocol.ab_timing with distinct call_id distinguishes continuation rounds
        #    while still deduplicating protocol.ab_timing + assistant.first_token within the same call_id.
        multi_round = self._make_clean_bundle()
        multi_round["events"] = [
            {"name": "transcription.connected", "vad": "silero_vad+smart_turn", "model": "azure-streaming-asr", "mono_ns": 100},
            {"name": "turn.start", "turn": 1, "source": "voice", "mono_ns": 1_000_000_000},
            {"name": "turn.ttf_acknowledge", "turn": 1, "ms_since_speech_stop": 140.0, "mono_ns": 1_140_000_000},
            {"name": "protocol.ab_timing", "turn": 1, "round": 1, "call_id": "t001-r01", "stage": "first_token", "first_token_ms": 500.0, "mono_ns": 1_500_000_000},
            {"name": "assistant.first_token", "turn": 1, "round": 1, "call_id": "t001-r01", "preview": "ok", "mono_ns": 1_510_000_000},
            {"name": "protocol.ab_timing", "turn": 1, "round": 2, "call_id": "t001-r02", "stage": "first_token", "first_token_ms": 700.0, "mono_ns": 2_200_000_000},
            {"name": "assistant.first_token", "turn": 1, "round": 2, "call_id": "t001-r02", "preview": "done", "mono_ns": 2_210_000_000},
            {"name": "tool.call", "turn": 1, "round": 2, "call_id": "t001-r02", "tool": "ink", "ok": True, "mono_ns": 2_300_000_000},
            {"name": "turn.end", "turn": 1, "status": "completed", "interrupted": False, "mono_ns": 2_400_000_000},
        ]
        rep_multi = L1Auditor().audit_bundle(**multi_round)
        self.assertEqual(rep_multi.verdict, "PASS", rep_multi.to_dict())
        self.assertEqual(rep_multi.metrics.get("ttft_sample_count"), 2)
        self.assertEqual(rep_multi.metrics.get("ttft_p50_ms"), 600.0)


if __name__ == "__main__":
    unittest.main()
