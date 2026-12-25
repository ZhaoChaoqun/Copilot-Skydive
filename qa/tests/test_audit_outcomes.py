"""Regression evidence for the live S04/S06 drawing and timing failures."""

import json
import unittest
from pathlib import Path

from qa.l1_auditor import L1Auditor


def _call(turn, kind, **args):
    return {"name": "tool.call", "turn": turn, "tool": kind, "ok": True, "args": json.dumps(args)}


def _end(turn):
    return {"name": "turn.end", "turn": turn, "status": "completed"}


def _scenario_result(scenario, events, snapshots):
    spec = json.loads((Path(__file__).parents[1] / "scenarios" / f"{scenario}.json").read_text())
    report = L1Auditor(require_recording=False).audit_bundle(
        scenario_id=spec["id"], events=events, ui_snapshots=snapshots, cue_log={},
        scenario_assertions=spec["assertions"],
    )
    return next(rule for rule in report.rules if rule.rule_id == "L1-10")


class AuditOutcomeTests(unittest.TestCase):
    def test_parse_errors_pair_only_adjacent_aliases_of_the_same_rejection(self):
        wire = {"name": "wire.parse_error", "turn": 15, "raw_line": "ink pen up deeppink", "error": "Use up."}
        old = {"name": "command_parse_error", "turn": 15, "raw": wire["raw_line"], "error": wire["error"]}
        for events, count in (
            ([wire, old] * 18, 18),
            ([old, wire, old], 2),
            ([old, old], 2),
            ([wire, wire], 2),
            ([old], 1),
            ([wire, _end(15), old], 2),
            ([wire, dict(old, turn=16)], 2),
            ([wire, dict(old, sid="other")], 2),
            ([wire, dict(old, error="different")], 2),
            ([wire, dict(old, raw="different")], 2),
            ([dict(wire, raw_line="a" * 400), dict(old, raw="a" * 500)], 1),
        ):
            with self.subTest(events=events):
                result = L1Auditor()._check_l1_02_protocol_and_rate_limit(events, [])
                self.assertEqual(result.status, "FAIL")
                self.assertEqual(result.findings[0].details["count"], count)

    def test_missing_voice_ack_origin_is_not_a_turn_start_measurement(self):
        ack = {"name": "turn.ttf_acknowledge", "source": "voice", "ms_since_turn_start": 880}
        metrics = {}
        events = [ack, dict(ack, ms_since_speech_stop=495.7),
                  dict(ack, source="text", ms_since_turn_start=40),
                  {"name": "turn.ttf_acknowledge", "latency_ms": 130}]
        result = L1Auditor()._check_l1_08_latency_and_tpm(events, {}, metrics)
        self.assertEqual(result.status, "PASS")
        self.assertEqual(metrics["t_ack_max_ms"], 495.7)
        self.assertEqual(metrics["t_ack_sample_count"], 3)
        self.assertEqual(metrics["t_ack_missing_speech_stop_count"], 1)
        metrics = {}
        result = L1Auditor()._check_l1_08_latency_and_tpm(
            [ack, _end(1)], {"cues": [{"wav_path": "draw.wav"}]}, metrics)
        self.assertEqual(result.status, "INCONCLUSIVE")
        self.assertNotIn("t_ack_max_ms", metrics)
        self.assertEqual(metrics["t_ack_missing_speech_stop_count"], 1)

    def test_video_scrub_does_not_pass_on_narration_alone(self):
        snapshots = [{"phase": "listening"}]
        for tool, expected in (("ink", "FAIL"), ("press", "PASS"), ("click", "PASS"), ("hold", "PASS")):
            with self.subTest(tool=tool):
                result = _scenario_result("s05_video_scrub", [_call(1, tool), _end(1)], snapshots)
                self.assertEqual(result.status, expected)

    def test_s04_requires_three_live_boxes_on_the_opened_canvas(self):
        opened = _call(12, "canvas", canvasOperation="open", placement={"canvasID": "canvas_1"})
        arrows = [_call(12, kind) for kind in ("line", "polyline", "line", "polyline", "label")]
        boxes = [_call(12, kind, placement={"canvasID": "canvas_1", "x1": x, "y1": 240,
                                            "x2": x + 160, "y2": 320})
                 for kind, x in zip(("box", "rect", "box"), (240, 450, 660))]
        snap = {"step_id": "s04_open_and_draw", "observed_turn": 12, "activeCanvasesCount": 1,
                "shapeCountsByCanvas": {"canvas_1": 4}, "shapeCountsByKind": {"line": 2, "polyline": 2}}

        def outcome(commands, snapshot=snap):
            return _scenario_result("s04_canvas", [opened, *arrows, *commands, _end(12), _end(14)],
                                    [snapshot, {"activeCanvasesCount": 0}]).status

        self.assertEqual(outcome([]), "FAIL")
        self.assertEqual(outcome([], dict(snap, observed_turn=None)), "FAIL")
        self.assertEqual(outcome(boxes), "FAIL")
        snap.update(shapeCountsByCanvas={"canvas_1": 7}, shapeCountsByKind={"line": 2, "polyline": 2, "rect": 3})
        self.assertEqual(outcome(boxes), "PASS")
        self.assertEqual(outcome([boxes[0]] * 3), "FAIL")
        self.assertEqual(outcome([*boxes[:2], dict(boxes[2], ok=False)]), "FAIL")
        self.assertEqual(outcome([*boxes[:2], dict(boxes[2], turn=14)]), "FAIL")
        self.assertEqual(outcome(boxes, dict(snap, shapeCountsByCanvas={"other": 7})), "FAIL")
        mixed = dict(snap, shapeCountsByCanvas={"canvas_1": 4, "desktop": 3})
        self.assertEqual(outcome(boxes, mixed), "INCONCLUSIVE")
        desktop_boxes = [_call(12, "rect", placement={"x1": x, "y1": 10, "x2": x+10, "y2": 20})
                         for x in (100, 200, 300)]
        self.assertEqual(outcome(boxes + desktop_boxes, mixed), "FAIL")
        desktop_line = _call(12, "line", placement={"x1": 5, "y1": 5, "x2": 15, "y2": 15})
        one_line = dict(snap, shapeCountsByCanvas={"canvas_1": 3, "desktop": 1},
                        shapeCountsByKind={"rect": 3, "line": 1})
        self.assertEqual(outcome([*boxes, desktop_line], one_line), "PASS")
        self.assertEqual(outcome(boxes, dict(snap, observed_turn=None)), "INCONCLUSIVE")
        self.assertEqual(outcome([dict(boxes[0], args="<redacted:150>")]), "INCONCLUSIVE")

    def test_s06_checks_petals_score_and_replacement_circle_geometry(self):
        def circle(turn, x, y, radius, color, **placement):
            return _call(turn, "circle", style={"color": color},
                         placement={"centerX": x, "centerY": y, "radius": radius, **placement})

        def pen(gesture, *points):
            return _call(15, "ink", ink={"tool": "pen", "gesture": gesture,
                                         "points": [{"x": x, "y": y} for x, y in points]})

        stem = [pen("stroke", (528, 319), (528, 410)),
                pen("stroke", (528, 373), (492, 352), (499, 367), (528, 378)),
                pen("stroke", (528, 390), (562, 367), (557, 382), (528, 393)),
                circle(15, 528, 285, 14, "yellow", id="flower_center")]
        old_snaps = [{"desktopDrawingsCount": 6, "shapeCountsByKind": {"pen": 3, "circle": 3},
                      "floatingLabelsCount": 1}]
        old_events = [*stem, _end(15), _end(16), _end(18)]
        self.assertEqual(_scenario_result("s06_flower_circle", old_events, old_snaps).status, "INCONCLUSIVE")
        old_events.insert(4, {"turn": 15, "name": "wire.parse_error", "raw_line": "ink pen move deeppink 5 528,285"})
        self.assertEqual(_scenario_result("s06_flower_circle", old_events, old_snaps).status, "FAIL")
        petals = []
        for x, y in [(528, 233), (481, 265), (575, 265), (504, 334), (552, 334)]:
            petals += [pen("down", (528, 285)), pen("move", (x, y), (x+8, y+3)), pen("up", (528, 285))]
        side = circle(16, 650, 285, 45, "blue")
        enclosing = circle(18, 528, 322, 103, "#0066FF")

        def outcome(petal_calls=petals, beside=side, last=enclosing, pens=8, final_circles=2, score="100 分",
                    final_pens=None):
            events = [*stem, *petal_calls, _end(15), beside, _call(16, "label", text=score),
                      _end(16), last, _end(18)]

            def snap(turn, step, strokes, circles):
                return {"step_id": step, "observed_turn": turn, "desktopDrawingsCount": strokes + circles,
                        "shapeCountsByKind": {"pen": strokes, "circle": circles},
                        "shapeCountsByCanvas": {"desktop": strokes + circles}, "floatingLabelsCount": int(turn > 15)}

            snaps = [snap(15, "s06_draw_flower", pens, 1),
                     snap(16, "s06_draw_blue_circle_and_score", pens, 2),
                     snap(18, "s06_enclose_without_clearing_flower", pens if final_pens is None else final_pens,
                          final_circles)]
            return _scenario_result("s06_flower_circle", events, snaps).status

        self.assertEqual(outcome(), "PASS")
        named = circle(16, 650, 285, 45, "blue", id="ring")
        self.assertEqual(outcome(beside=named, last=circle(18, 528, 322, 103, "blue", id="ring")), "PASS")
        self.assertEqual(outcome(last=circle(18, 528, 322, 103, "blue", id="FLOWER_CENTER")), "FAIL")
        self.assertEqual(outcome(beside=named, last=circle(18, 528, 322, 103, "blue", id="new")), "FAIL")
        self.assertEqual(outcome(beside=named), "FAIL")
        self.assertEqual(outcome(petal_calls=[], pens=3), "FAIL")
        self.assertEqual(outcome(pens=3), "FAIL")
        self.assertEqual(outcome(final_circles=3), "FAIL")
        self.assertEqual(outcome(final_circles=1), "FAIL")
        self.assertEqual(outcome(final_pens=3), "FAIL")
        self.assertEqual(outcome(score="10分"), "FAIL")
        self.assertEqual(outcome(beside=circle(16, 650, 285, 45, "yellow")), "FAIL")
        self.assertEqual(outcome(beside=circle(16, 528, 285, 45, "blue")), "FAIL")
        self.assertEqual(outcome(last=circle(18, 528, 285, 60, "blue")), "FAIL")
        self.assertEqual(outcome(last=dict(enclosing, ok=False)), "FAIL")
