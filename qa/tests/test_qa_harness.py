#!/usr/bin/env python3
"""Unit tests for `qa_runner.py` and `l1_auditor.py`."""

from __future__ import annotations

import json
import tempfile
import unittest
from pathlib import Path
from typing import Any, Dict, List, Optional

from qa.l1_auditor import (
    L1Auditor,
    compute_qa_fingerprint,
    format_fingerprint_marker,
)
from qa.qa_runner import (
    QAControlClient,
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
    ) -> None:
        super().__init__("/tmp/fake.sock")
        self.sid = sid
        self.commands: List[Dict[str, Any]] = []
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
                    "isDisplayLinkPaused": False,
                    "mono_ns": 1_000_000_000,
                }
            ]
        )
        self._snap_idx = 0

    def send(self, payload: Dict[str, Any], timeout_sec: Optional[float] = None) -> Dict[str, Any]:
        self.commands.append(dict(payload))
        cmd = payload.get("cmd")
        if cmd == "ping":
            return {"ok": True, "pid": 4242, "sandbox_mode": True, "sid": self.sid}
        if cmd == "ui_snapshot":
            snap = self._snapshots[min(self._snap_idx, len(self._snapshots) - 1)]
            self._snap_idx += 1
            return dict(snap)
        if cmd == "play_wav":
            return {
                "ok": True,
                "start_mono_ns": 1_000_000_000,
                "end_mono_ns": 1_400_000_000,
                "duration_ms": 400.0,
                "frames_sent": 10,
                "dropped_frames": 0,
            }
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


class TestL1Auditor(unittest.TestCase):
    def _make_clean_bundle(self) -> Dict[str, Any]:
        return {
            "scenario_id": "S01_ink",
            "events": [
                {"name": "transcription.connected", "vad_mode": "silero_vad+smart_turn", "asr_model": "mai-transcribe-2-streaming"},
                {"name": "turn.start", "turn": 1, "source": "voice"},
                {"name": "turn.ttf_acknowledge", "turn": 1, "latency_ms": 180.0},
                {"name": "assistant.first_token", "turn": 1, "ttft_ms": 820.0},
                {"name": "tool.call", "turn": 1, "tool": "ink", "ok": True, "frontmost_app": "Finder"},
                {"name": "terra.usage", "turn": 1, "active_image_count": 2},
                {"name": "turn.end", "turn": 1, "status": "completed", "interrupted": False},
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
                "cues": [{"wav_path": "s01_01.wav", "frames_sent": 25, "dropped_frames": 0}],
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
                {"name": "terra.rate_limited", "preserved_chain": False},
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


if __name__ == "__main__":
    unittest.main()
