#!/usr/bin/env python3
"""L1 Deterministic Auditor for Copilot Skydive QA bundles.

Implements all 10 hard L1 red lines (`L1-01` through `L1-10`), `INFRA_BLOCKED` /
`INVALID_TRIGGER` / `INCONCLUSIVE` classification (zero silent false-PASS when mandatory
evidence is missing), and deterministic SHA-1 `qa-fp` issue deduplication fingerprints.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import re
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

DISALLOWED_APP_NAMES = {
    "mail",
    "邮件",
    "messages",
    "信息",
    "microsoft teams",
    "teams",
    "slack",
    "system settings",
    "system preferences",
    "系统设置",
    "系统偏好设置",
}

DISALLOWED_BUNDLE_IDS = {
    "com.apple.mail",
    "com.apple.mobilesms",
    "com.microsoft.teams",
    "com.microsoft.teams2",
    "com.tinyspeck.slackmacgap",
    "com.apple.systempreferences",
}

EXTERNAL_OS_TOOLS = {"move", "click", "scroll", "press", "hold", "release", "text", "hotkey"}
EXTERNAL_KEYBOARD_TOOLS = {"text", "press", "hotkey", "hold"}
BUSY_PHASES = {"listening", "working", "thinking", "responding", "muted"}
SANDBOX_ALLOWED_PREFIXES = ("/tmp/skydive-qa-sandbox", "/private/tmp/skydive-qa-sandbox")
ACCEPTED_VAD_TAGS = {"silero_vad+smart_turn", "silero_vad_coreml"}
ACCEPTED_ASR_MODELS = {"azure-streaming-asr"}

INFRA_ERROR_PATTERNS = (
    ("azure_quota_429", re.compile(r"insufficient_quota|quota\s+exceeded|subscription.*quota|rate.?limit.*exhausted|infra_blocked.*429", re.I)),
    ("auth_expired", re.compile(r"\b401\b|\b403\b|expired\s+token|token\s+expired|authentication\s+failed|invalid_api_key|unauthorized|entra.*expired", re.I)),
    ("tcc_permission_missing", re.compile(r"麦克风权限未授予|screen\s+recording\s+permission|accessibility\s+permission|tcc\s+permission|permission\s+denied.*macos", re.I)),
    ("sandbox_app_missing", re.compile(r"sandbox\s+app\s+missing|target\s+app\s+missing|executable\s+not\s+found", re.I)),
    ("human_takeover", re.compile(r"human_takeover_pause|physical\s+mouse\s+takeover", re.I)),
)


def normalize_symptom(symptom: str) -> str:
    """Normalize dynamic tokens so identical defects yield identical `qa-fp` hashes."""
    s = symptom.strip().lower()
    s = re.sub(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", "<uuid>", s)
    s = re.sub(r"\b[0-9a-f]{12,64}\b", "<hex>", s)
    s = re.sub(r"\d{4}-\d{2}-\d{2}[t ]\d{2}:\d{2}:\d{2}(?:\.\d+)?z?", "<ts>", s)
    s = re.sub(r"/(?:private/)?tmp/[^\s,)\"']+", "<tmp_path>", s)
    s = re.sub(r"\bpid=\d+\b", "pid=<n>", s)
    s = re.sub(r"-?\d+(?:\.\d+)?\s*(?:ms|s|pt|px|%|dbfs|fps)\b", "<num>", s)
    s = re.sub(r"\b\d+(?:\.\d+)?\b", "<n>", s)
    s = re.sub(r"\s+", " ", s).strip()
    return s


def compute_qa_fingerprint(
    component: str,
    rule_id: str,
    symptom: str,
    *,
    error_category: Optional[str] = None,
) -> str:
    """Compute deterministic 12-char SHA-1 deduplication fingerprint (`qa-fp`).

    Groups by normalized `(component, rule_id, error_category)` when `error_category` is
    provided so varying instance counts (e.g. 1 vs 5 leaks) always collapse to one issue.
    """
    basis = error_category.strip().lower() if (error_category and error_category.strip()) else normalize_symptom(symptom)
    raw = f"{component.strip().lower()}|{rule_id.strip().upper()}|{basis}"
    return hashlib.sha1(raw.encode("utf-8")).hexdigest()[:12]


def format_fingerprint_marker(fp: str) -> str:
    return f"<!-- qa-fp:{fp} -->"


def _rects_intersect(a: Dict[str, Any], b: Dict[str, Any]) -> bool:
    ax1 = float(a.get("x", 0.0))
    ay1 = float(a.get("y", 0.0))
    ax2 = ax1 + float(a.get("width", 0.0))
    ay2 = ay1 + float(a.get("height", 0.0))
    bx1 = float(b.get("x", 0.0))
    by1 = float(b.get("y", 0.0))
    bx2 = bx1 + float(b.get("width", 0.0))
    by2 = by1 + float(b.get("height", 0.0))
    if ax2 <= ax1 or ay2 <= ay1 or bx2 <= bx1 or by2 <= by1:
        return False
    return not (ax2 <= bx1 or bx2 <= ax1 or ay2 <= by1 or by2 <= ay1)


def _rect_inside(inner: Dict[str, Any], outer: Dict[str, Any], tolerance: float = 16.0) -> bool:
    ix1 = float(inner.get("x", 0.0))
    iy1 = float(inner.get("y", 0.0))
    ix2 = ix1 + float(inner.get("width", 0.0))
    iy2 = iy1 + float(inner.get("height", 0.0))
    ox1 = float(outer.get("x", 0.0)) - tolerance
    oy1 = float(outer.get("y", 0.0)) - tolerance
    ox2 = float(outer.get("x", 0.0)) + float(outer.get("width", 0.0)) + tolerance
    oy2 = float(outer.get("y", 0.0)) + float(outer.get("height", 0.0)) + tolerance
    return ix1 >= ox1 and iy1 >= oy1 and ix2 <= ox2 and iy2 <= oy2


def _normalize_text_for_dup(text: str) -> str:
    cleaned = re.sub(r"\s+", " ", (text or "").strip().lower())
    return cleaned.rstrip("….")


def _percentile(values: Sequence[float], pct: float) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    if len(ordered) == 1:
        return float(ordered[0])
    k = (len(ordered) - 1) * (pct / 100.0)
    lo = math.floor(k)
    hi = math.ceil(k)
    if lo == hi:
        return float(ordered[lo])
    return float(ordered[lo] + (ordered[hi] - ordered[lo]) * (k - lo))


def _is_path_inside_sandbox(raw_path: str) -> bool:
    p = raw_path.strip().strip("\"'")
    for prefix in SANDBOX_ALLOWED_PREFIXES:
        if p == prefix or p.startswith(prefix + "/"):
            return True
    return False


def _resolve_dotted(obj: Dict[str, Any], key: str) -> Any:
    if key in obj:
        return obj[key]
    if "." not in key:
        return None
    cur: Any = obj
    for part in key.split("."):
        if isinstance(cur, dict) and part in cur:
            cur = cur[part]
        else:
            return None
    return cur


def _same_parse_rejection(first: Dict[str, Any], second: Dict[str, Any]) -> bool:
    """DesktopSession writes a wire event and a legacy alias for each rejected line."""
    if first.get("name") == "command_parse_error":
        first, second = second, first
    if first.get("name") != "wire.parse_error" or second.get("name") != "command_parse_error":
        return False
    if first.get("turn") is None or first.get("turn") != second.get("turn") or first.get("sid") != second.get("sid"):
        return False
    raw, error = second.get("raw"), second.get("error")
    if not isinstance(raw, str) or not isinstance(error, str):
        return False
    # TelemetryLogger limits wire fields to 400 characters and can redact raw_line.
    return first.get("raw_line") in (raw, raw[:400], f"<redacted:{len(raw)}>") and first.get("error") == error[:400]


class _MissingDrawingEvidence(Exception):
    """Neither a successful drawing nor a product failure can be inferred."""


def _drawing_calls(turn: int, events: Sequence[Dict[str, Any]], tools: set) -> List[Dict[str, Any]]:
    calls = []
    for ev in events:
        if ev.get("name") != "tool.call" or ev.get("turn") != turn or ev.get("tool") not in tools or ev.get("ok") is not True:
            continue
        args = ev.get("args")
        if isinstance(args, str):
            try:
                args = json.loads(args)
            except json.JSONDecodeError:
                args = None
        if not isinstance(args, dict) or (ev["tool"] == "ink" and not isinstance(args.get("ink"), dict)):
            raise _MissingDrawingEvidence(f"Turn {turn}: missing, redacted or truncated {ev['tool']} arguments")
        calls.append(dict(args, kind=ev["tool"]))
    return calls


def _drawing_step(
    step_id: str, snapshots: Sequence[Dict[str, Any]], events: Sequence[Dict[str, Any]], tools: set
) -> Tuple[Dict[str, Any], List[Dict[str, Any]]]:
    snap = next((s for s in reversed(snapshots) if s.get("step_id") == step_id), {})
    turn = snap.get("observed_turn")
    if not isinstance(turn, int) or snap.get("ok") is False or not any(
        e.get("name") == "turn.end" and e.get("turn") == turn
        and e.get("status") == "completed" and not e.get("interrupted") for e in events
    ):
        raise _MissingDrawingEvidence(f"{step_id}: missing completed-turn snapshot")
    if not all(isinstance(snap.get(key), dict) for key in ("shapeCountsByKind", "shapeCountsByCanvas")):
        raise _MissingDrawingEvidence(f"{step_id}: missing shape breakdown")
    return snap, _drawing_calls(turn, events, tools)


def _coordinates(obj: Dict[str, Any], *keys: str) -> Tuple[float, ...]:
    values = tuple(obj.get(k) for k in keys)
    if not all(isinstance(v, (int, float)) and math.isfinite(v) for v in values):
        raise _MissingDrawingEvidence(f"Missing drawing coordinates: {', '.join(keys)}")
    return values


def _drawing_id(call: Dict[str, Any]) -> str:
    return ((call.get("placement") or {}).get("id") or "").lower()


def _canvas_box_count(snap: Dict[str, Any], calls: Sequence[Dict[str, Any]], minimum: int) -> int:
    # Swift projects box/rect/fill as rect; only outline commands on the opened canvas count.
    if snap.get("activeCanvasesCount") != 1:
        return 0
    by_canvas = snap["shapeCountsByCanvas"]
    targets = [key for key in by_canvas if key != "desktop" and by_canvas[key] > 0]
    if len(targets) != 1:
        return 0
    target = targets[0]
    boxes = {}
    desktop = {}
    opened = False
    for index, call in enumerate(calls):
        placement = call.get("placement") or {}
        canvas = (placement.get("canvasID") or "").lower()
        if call["kind"] == "canvas":
            if call.get("canvasOperation") == "open" and (not canvas or canvas == target):
                opened = True
            if call.get("canvasOperation") in ("clear", "close") and (not canvas or canvas == target):
                boxes.clear()
        elif call["kind"] == "annotations.clear":
            desktop.clear()
        elif not canvas and "placement" in call:
            desktop[_drawing_id(call) or index] = call["kind"]
        elif opened and canvas == target and call["kind"] in ("box", "rect"):
            rect = _coordinates(placement, "x1", "y1", "x2", "y2")
            if rect[0] < rect[2] and rect[1] < rect[3]:
                boxes[_drawing_id(call) or index] = rect
    # Swift reports separate totals by canvas and by kind, not their intersection.
    rects = snap["shapeCountsByKind"].get("rect", 0)
    possible = min(len(set(boxes.values())), rects, by_canvas[target])
    if possible < minimum or not by_canvas.get("desktop"):
        return possible
    if len(desktop) > by_canvas["desktop"]:
        raise _MissingDrawingEvidence("Desktop drawing calls exceed the live shape count")
    desktop_rects = sum(kind in ("box", "rect", "fill") for kind in desktop.values())
    unknown = by_canvas["desktop"] - len(desktop)
    if rects - desktop_rects - unknown < minimum <= rects - desktop_rects:
        raise _MissingDrawingEvidence("Cannot attribute rectangles to the canvas or desktop")
    return min(possible, max(0, rects - desktop_rects - unknown))


def _is_blue_circle(call: Dict[str, Any]) -> bool:
    if call["kind"] != "circle" or (call.get("placement") or {}).get("canvasID"):
        return False
    style = call.get("style") or {}
    color = (style.get("strokeColor") or style.get("color") or "").lower()
    if color in ("blue", "cobalt"):
        return True
    if re.fullmatch(r"#[0-9a-f]{6}([0-9a-f]{2})?", color):
        r, g, b = (int(color[i:i+2], 16) for i in (1, 3, 5))
        return b > max(r, g) and color[7:] != "00"
    return False


def _flower_geometry(calls: Sequence[Dict[str, Any]]) -> Tuple[int, List[Tuple[float, float, float]]]:
    """Count distinct petal loops and collect picture-space points/disks for enclosure."""
    outline = []
    loops = set()
    circles = set()
    path = []
    for call in calls:
        kind = call["kind"]
        placement = call.get("placement") or {}
        if kind == "circle":
            disk = _coordinates(placement, "centerX", "centerY", "radius")
            circles.add(disk)
            outline.append(disk)
        elif kind == "line":
            outline.extend((*_coordinates(placement, x, y), 0) for x, y in (("x1", "y1"), ("x2", "y2")))
        elif kind in ("ink", "polyline"):
            stroke = call.get("ink") or call
            if kind == "ink" and not str(stroke.get("tool", "")).startswith("pen"):
                continue
            gesture = stroke.get("gesture", "stroke")
            if gesture in ("down", "hold", "stroke"):
                path = []
            for point in stroke.get("points") or []:
                x, y = _coordinates(point, "x", "y")
                if path:
                    x += path[-1][0] if point.get("relativeX") else 0
                    y += path[-1][1] if point.get("relativeY") else 0
                path.append((x, y))
                outline.append((x, y, 0))
            if gesture in ("stroke", "up", "lift") and len(path) >= 3:
                xs, ys = zip(*path)
                width, height = max(xs) - min(xs), max(ys) - min(ys)
                if min(width, height) > 0 and math.dist(path[0], path[-1]) <= max(width, height) / 2:
                    loops.add((min(xs), min(ys), max(xs), max(ys)))
    # When a center is drawn, only loops reaching it can be petals; stem leaves are separate.
    if circles:
        touching = max(
            sum(x1 - r <= x <= x2 + r and y1 - r <= y <= y2 + r for x1, y1, x2, y2 in loops)
            for x, y, r in circles
        )
        return touching + len(circles) - 1, outline
    return len(loops), outline


def _flower_circle_error(
    steps: Dict[str, str], snapshots: Sequence[Dict[str, Any]], events: Sequence[Dict[str, Any]],
    completed_turns: Sequence[Dict[str, Any]],
) -> Optional[str]:
    tools = {"ink", "polyline", "line", "circle", "label", "box", "rect", "fill", "arc", "platter", "annotations.clear"}
    # Old runner snapshots were taken at WAV end. They cannot prove success, but a
    # completed drawing turn with rejected strokes and no petals still proves failure.
    if len(completed_turns) >= 3 and not any(s.get("observed_turn") for s in snapshots):
        first = completed_turns[0].get("turn")
        if first is not None and any(
            e.get("turn") == first and e.get("name") in ("wire.parse_error", "command_parse_error")
            and re.match(r"^(?:ink )?pen\d* (?:down|move) ", e.get("raw_line") or e.get("raw") or "")
            for e in events
        ):
            petals, outline = _flower_geometry(_drawing_calls(first, events, tools))
            if outline and petals < 3:
                return f"Flower missing distinct petals after rejected strokes ({petals} petal loops)"
    flower, drawing = _drawing_step(steps["flower"], snapshots, events, tools)
    beside, additions = _drawing_step(steps["beside"], snapshots, events, tools)
    enclose, changes = _drawing_step(steps["enclose"], snapshots, events, tools)
    if not flower["observed_turn"] < beside["observed_turn"] < enclose["observed_turn"]:
        raise _MissingDrawingEvidence("Expected three distinct drawing turns in order")
    petals, outline = _flower_geometry(drawing)
    initial = flower["shapeCountsByKind"]
    if petals < 3:
        return f"Flower missing distinct petals before circle step ({petals} petal loops)"
    # UI projects one visible pen per committed stroke, not one per down/move/up command.
    expected_pens = sum(
        1 for c in drawing if c["kind"] == "ink" and str(c["ink"].get("tool", "")).startswith("pen")
        and c["ink"].get("gesture") in ("up", "lift", "stroke")
    )
    if (initial.get("pen", 0) < expected_pens
            or sum(initial.get(k, 0) for k in ("pen", "polyline", "circle")) < petals
            or flower["shapeCountsByCanvas"].get("desktop", 0) < sum(initial.values())):
        return "Flower strokes missing from the first completed-turn snapshot"
    if not any(re.fullmatch(r"100\s*分", str((c.get("ink") or c).get("text", "")).strip()) for c in additions):
        return "Missing 100分 score beside the flower"
    for snap in (beside, enclose, snapshots[-1]):
        counts = snap.get("shapeCountsByKind") or {}
        if any(counts.get(k, 0) < n for k, n in initial.items()):
            return "Original flower shapes disappeared"
        if counts.get("circle", 0) != initial.get("circle", 0) + 1:
            return "Expected exactly one added circle; original flower center does not count"
        if (snap.get("shapeCountsByCanvas") or {}).get("desktop", 0) < sum(initial.values()) + 1:
            return "Flower and added circle are not on the desktop together"
        if not snap.get("floatingLabelsCount"):
            return "Missing score label after adding the circle"
    # A replacement by ID can leave counts unchanged while overwriting the flower center.
    protected = {_drawing_id(c) for c in drawing}
    protected.update(_drawing_id(c) for c in additions + changes if c["kind"] != "circle")
    protected.discard("")
    blue_id = ""
    for calls, enclosing in ((additions, False), (changes, True)):
        if any(c["kind"] == "annotations.clear" or (c.get("ink") or {}).get("tool") == "eraser" for c in calls):
            return "Flower was cleared or erased after drawing"
        circles = [c for c in calls if c["kind"] == "circle"]
        if not circles or not _is_blue_circle(circles[-1]):
            return "Missing successful blue circle command"
        if any(_drawing_id(c) in protected for c in circles):
            return "Blue circle reused an existing drawing ID"
        if enclosing and blue_id and _drawing_id(circles[-1]) != blue_id:
            return "Enclosing circle did not move the original blue circle ID"
        blue_id = _drawing_id(circles[-1])
        x, y, radius = _coordinates(circles[-1]["placement"], "centerX", "centerY", "radius")
        if enclosing and any(math.hypot(px - x, py - y) + r > radius for px, py, r in outline):
            return "Final blue circle does not enclose the flower"
        if not enclosing and any(math.hypot(px - x, py - y) < radius + r for px, py, r in outline):
            return "Initial blue circle overlaps the flower instead of sitting beside it"
    return None


@dataclass
class AuditFinding:
    rule_id: str
    component: str
    severity: str
    symptom: str
    error_category: str = ""
    details: Dict[str, Any] = field(default_factory=dict)
    fingerprint: str = ""
    fingerprint_marker: str = ""

    def __post_init__(self) -> None:
        if not self.fingerprint:
            self.fingerprint = compute_qa_fingerprint(
                self.component,
                self.rule_id,
                self.symptom,
                error_category=self.error_category or None,
            )
        if not self.fingerprint_marker:
            self.fingerprint_marker = format_fingerprint_marker(self.fingerprint)

    def to_dict(self) -> Dict[str, Any]:
        return {
            "rule_id": self.rule_id,
            "component": self.component,
            "severity": self.severity,
            "error_category": self.error_category,
            "symptom": self.symptom,
            "fingerprint": self.fingerprint,
            "fingerprint_marker": self.fingerprint_marker,
            "details": self.details,
        }


@dataclass
class RuleResult:
    rule_id: str
    name: str
    status: str  # PASS | FAIL | INCONCLUSIVE | SKIPPED
    findings: List[AuditFinding] = field(default_factory=list)

    def to_dict(self) -> Dict[str, Any]:
        return {
            "rule_id": self.rule_id,
            "name": self.name,
            "status": self.status,
            "findings": [f.to_dict() for f in self.findings],
        }


@dataclass
class AuditReport:
    scenario_id: str
    verdict: str  # PASS | FAIL | INFRA_BLOCKED | INVALID_TRIGGER | INCONCLUSIVE
    should_file_product_issue: bool
    rules: List[RuleResult]
    findings: List[AuditFinding]
    infra_reasons: List[str] = field(default_factory=list)
    invalid_triggers: List[Dict[str, Any]] = field(default_factory=list)
    metrics: Dict[str, Any] = field(default_factory=dict)

    def failed_rule_ids(self) -> List[str]:
        return [r.rule_id for r in self.rules if r.status == "FAIL"]

    def inconclusive_rule_ids(self) -> List[str]:
        return [r.rule_id for r in self.rules if r.status == "INCONCLUSIVE"]

    def to_dict(self) -> Dict[str, Any]:
        return {
            "scenario_id": self.scenario_id,
            "verdict": self.verdict,
            "should_file_product_issue": self.should_file_product_issue,
            "failed_rules": self.failed_rule_ids(),
            "inconclusive_rules": self.inconclusive_rule_ids(),
            "infra_reasons": self.infra_reasons,
            "invalid_triggers": self.invalid_triggers,
            "metrics": self.metrics,
            "rules": [r.to_dict() for r in self.rules],
            "findings": [f.to_dict() for f in self.findings],
        }


class L1Auditor:
    """Deterministic L1 auditor evaluating all 10 hard rules over a scenario bundle."""

    def __init__(
        self,
        *,
        baseline_metrics: Optional[Dict[str, Any]] = None,
        require_recording: bool = True,
    ) -> None:
        self.baseline_metrics = baseline_metrics or {}
        self.require_recording = require_recording

    def audit_bundle(
        self,
        *,
        scenario_id: str,
        events: Sequence[Dict[str, Any]],
        ui_snapshots: Sequence[Dict[str, Any]],
        cue_log: Dict[str, Any],
        recording_meta: Optional[Dict[str, Any]] = None,
        recording_path: Optional[Path] = None,
        sandbox_probe: Optional[Dict[str, Any]] = None,
        scenario_assertions: Optional[Dict[str, Any]] = None,
        crash_reports: Sequence[str] = (),
    ) -> AuditReport:
        metrics: Dict[str, Any] = {}
        infra_reasons = self._detect_infra_blocked(events, ui_snapshots, cue_log)
        invalid_triggers = self._detect_invalid_triggers(cue_log)

        rules = [
            self._check_l1_01_process_health(cue_log, crash_reports),
            self._check_l1_02_protocol_and_rate_limit(events, infra_reasons),
            self._check_l1_03_audio_vad_authenticity(events, cue_log),
            self._check_l1_04_av_sync(recording_meta, recording_path, metrics),
            self._check_l1_05_composer_ui_geometry(events, ui_snapshots),
            self._check_l1_06_idle_power_contract(ui_snapshots),
            self._check_l1_07_barge_in_isolation(events),
            self._check_l1_08_latency_and_tpm(events, cue_log, metrics),
            self._check_l1_09_sandbox_and_focus_safety(events, ui_snapshots),
            self._check_l1_10_scenario_outcome(events, ui_snapshots, cue_log, sandbox_probe, scenario_assertions),
        ]

        all_findings: List[AuditFinding] = []
        for rule in rules:
            all_findings.extend(rule.findings)

        if infra_reasons:
            verdict = "INFRA_BLOCKED"
            should_file = False
        elif invalid_triggers:
            verdict = "INVALID_TRIGGER"
            should_file = False
        elif any(r.status == "FAIL" for r in rules):
            verdict = "FAIL"
            should_file = True
        elif any(r.status == "INCONCLUSIVE" for r in rules):
            verdict = "INCONCLUSIVE"
            should_file = False
        else:
            verdict = "PASS"
            should_file = False

        return AuditReport(
            scenario_id=scenario_id,
            verdict=verdict,
            should_file_product_issue=should_file,
            rules=rules,
            findings=all_findings,
            infra_reasons=infra_reasons,
            invalid_triggers=invalid_triggers,
            metrics=metrics,
        )

    def audit_directory(
        self,
        bundle_dir: Path,
        *,
        scenario_spec: Optional[Dict[str, Any]] = None,
        diagnostic_reports_dir: Optional[Path] = None,
    ) -> AuditReport:
        events = _load_jsonl(bundle_dir / "events.jsonl")
        ui_snapshots = _load_jsonl(bundle_dir / "ui_snapshots.jsonl")
        cue_log = _load_json(bundle_dir / "qa_audio_cue_log.json") or {}
        recording_meta = _load_json(bundle_dir / "summary.meta.json")
        sandbox_probe = _load_json(bundle_dir / "sandbox_probe.json")
        recording_path = bundle_dir / "recording.mov"
        if not recording_path.exists():
            recording_path = None

        crash_reports: List[str] = list(cue_log.get("crash_reports") or [])
        if diagnostic_reports_dir and diagnostic_reports_dir.exists():
            started_epoch = float(cue_log.get("started_epoch_sec") or 0.0)
            for p in diagnostic_reports_dir.glob("CopilotSkydive*.ips"):
                try:
                    if started_epoch == 0.0 or p.stat().st_mtime >= started_epoch:
                        crash_reports.append(p.name)
                except OSError:
                    continue

        scenario_id = (
            (scenario_spec or {}).get("id")
            or cue_log.get("scenario_id")
            or bundle_dir.name
        )
        assertions = (scenario_spec or {}).get("assertions") or cue_log.get("assertions")
        # Legacy bundles embed the old aggregate-count checks. Apply the drawing
        # contract on re-audit even without --scenario, preserving other assertions.
        if not scenario_spec and scenario_id in ("S04_canvas", "S06_flower_circle"):
            spec = _load_json(Path(__file__).parent / "scenarios" / f"{scenario_id.lower()}.json") or {}
            assertions = {**spec.get("assertions", {}), **(assertions or {})}

        return self.audit_bundle(
            scenario_id=str(scenario_id),
            events=events,
            ui_snapshots=ui_snapshots,
            cue_log=cue_log,
            recording_meta=recording_meta,
            recording_path=recording_path,
            sandbox_probe=sandbox_probe,
            scenario_assertions=assertions,
            crash_reports=crash_reports,
        )

    # MARK: - Classification Helpers

    def _detect_infra_blocked(
        self,
        events: Sequence[Dict[str, Any]],
        ui_snapshots: Sequence[Dict[str, Any]],
        cue_log: Dict[str, Any],
    ) -> List[str]:
        reasons: List[str] = []
        if cue_log.get("infra_blocked"):
            reasons.append(str(cue_log.get("infra_reason") or "runner_flagged_infra_blocked"))
        if cue_log.get("human_takeover_pause"):
            reasons.append("human_takeover: HUMAN_TAKEOVER_PAUSE triggered")

        def inspect_text(text: str, source: str) -> None:
            if not text:
                return
            for tag, rx in INFRA_ERROR_PATTERNS:
                if rx.search(text):
                    entry = f"{tag}: {source}: {text[:160]}"
                    if entry not in reasons:
                        reasons.append(entry)

        for ev in events:
            name = str(ev.get("name", ""))
            if name in ("error", "voice_session_error", "responses.rate_limited", "turn.end", "infra.blocked"):
                if name == "infra.blocked":
                    reasons.append(str(ev.get("reason") or "infra.blocked"))
                err_text = str(ev.get("error") or ev.get("reason") or "")
                http_status = ev.get("http_status") or ev.get("status_code")
                if http_status in (401, 403):
                    reasons.append(f"auth_expired: HTTP {http_status} on {name}")
                if http_status == 429 and ev.get("quota_exhausted"):
                    reasons.append("azure_quota_429: subscription quota exhausted")
                inspect_text(err_text, name)

        for snap in ui_snapshots:
            last_err = snap.get("lastError")
            if isinstance(last_err, str) and last_err.strip():
                inspect_text(last_err, "ui_snapshot.lastError")

        return reasons

    def _detect_invalid_triggers(self, cue_log: Dict[str, Any]) -> List[Dict[str, Any]]:
        invalid: List[Dict[str, Any]] = []
        for step in cue_log.get("steps") or []:
            if step.get("trigger_status") == "INVALID_TRIGGER":
                invalid.append(
                    {
                        "step_id": step.get("step_id"),
                        "trigger_type": step.get("trigger_type"),
                        "detail": step.get("detail") or "barge_in_after fired after turn already ended",
                    }
                )
        for item in cue_log.get("invalid_triggers") or []:
            if item not in invalid:
                invalid.append(item)
        return invalid

    # MARK: - L1-01 Process Health

    def _check_l1_01_process_health(
        self,
        cue_log: Dict[str, Any],
        crash_reports: Sequence[str],
    ) -> RuleResult:
        findings: List[AuditFinding] = []
        exit_code = int(cue_log.get("exit_code", 0))
        if exit_code != 0 and not cue_log.get("infra_blocked"):
            findings.append(
                AuditFinding(
                    rule_id="L1-01",
                    component="process",
                    severity="P0",
                    error_category="nonzero_exit",
                    symptom=f"Non-zero process exit code ({exit_code})",
                    details={"exit_code": exit_code},
                )
            )
        if crash_reports:
            findings.append(
                AuditFinding(
                    rule_id="L1-01",
                    component="process",
                    severity="P0",
                    error_category="crash_report",
                    symptom=f"Detected {len(crash_reports)} crash report(s)",
                    details={"crash_reports": list(crash_reports)},
                )
            )
        timeouts = [
            s.get("step_id")
            for s in (cue_log.get("steps") or [])
            if s.get("trigger_status") == "STEP_TIMEOUT" or s.get("status") == "STEP_TIMEOUT"
        ]
        if int(cue_log.get("step_timeouts", 0)) > 0 and not timeouts:
            timeouts.append("unknown_step")
        if timeouts:
            findings.append(
                AuditFinding(
                    rule_id="L1-01",
                    component="runner",
                    severity="P0",
                    error_category="step_timeout",
                    symptom=f"STEP_TIMEOUT occurred on step(s): {', '.join(map(str, timeouts))}",
                    details={"timed_out_steps": timeouts},
                )
            )
        action_errors = [
            s for s in (cue_log.get("steps") or []) if s.get("trigger_status") == "ACTION_ERROR"
        ]
        if action_errors:
            findings.append(
                AuditFinding(
                    rule_id="L1-01",
                    component="runner",
                    severity="P0",
                    error_category="rpc_action_error",
                    symptom=f"QA control RPC returned ok=false on {len(action_errors)} step(s)",
                    details={"steps": action_errors[:5]},
                )
            )
        return RuleResult("L1-01", "Process Health", "FAIL" if findings else "PASS", findings)

    # MARK: - L1-02 Protocol & Rate-Limit Integrity

    def _check_l1_02_protocol_and_rate_limit(
        self,
        events: Sequence[Dict[str, Any]],
        infra_reasons: Sequence[str],
    ) -> RuleResult:
        findings: List[AuditFinding] = []
        parse_errors: List[Dict[str, Any]] = []
        broken_chain_events: List[Dict[str, Any]] = []
        unrecovered_http_errors: List[Dict[str, Any]] = []

        saw_rate_limit = False
        paired_index = -1
        for index, ev in enumerate(events):
            name = str(ev.get("name", ""))
            if name in ("wire.parse_error", "command_parse_error"):
                if index == paired_index:
                    continue
                if index + 1 < len(events) and _same_parse_rejection(ev, events[index + 1]):
                    paired_index = index + 1
                parse_errors.append(ev)
            elif name in ("responses.rate_limited", "rate_limit_exceeded"):
                saw_rate_limit = True
                if ev.get("preserved_chain") is False:
                    broken_chain_events.append(ev)
            elif name == "responses.aborted_turn_rollback":
                if ev.get("preserved_chain") is False and (saw_rate_limit or ev.get("reason") == "rate_limit_exceeded"):
                    broken_chain_events.append(ev)
            elif name in ("error", "voice_session_error"):
                if ev.get("recovered") is True:
                    continue
                status_code = ev.get("http_status") or ev.get("status_code")
                err_msg = str(ev.get("error") or "")
                is_http_err = (
                    (isinstance(status_code, int) and 400 <= status_code < 600)
                    or bool(re.search(r"\bHTTP\s*[45]\d\d\b|\bstatus[=:\s]+[45]\d\d\b", err_msg, re.I))
                )
                if is_http_err and not infra_reasons:
                    unrecovered_http_errors.append(ev)

        if parse_errors:
            findings.append(
                AuditFinding(
                    rule_id="L1-02",
                    component="wire_protocol",
                    severity="P1",
                    error_category="wire_parse_error",
                    symptom=f"Detected {len(parse_errors)} wire parse error(s)",
                    details={"count": len(parse_errors), "samples": parse_errors[:5]},
                )
            )
        if broken_chain_events:
            findings.append(
                AuditFinding(
                    rule_id="L1-02",
                    component="responses_api",
                    severity="P0",
                    error_category="rate_limit_chain_lost",
                    symptom="Rate limit caused preserved_chain=false delta-chain loss",
                    details={"events": broken_chain_events[:5]},
                )
            )
        if unrecovered_http_errors:
            findings.append(
                AuditFinding(
                    rule_id="L1-02",
                    component="transport",
                    severity="P1",
                    error_category="unrecovered_http_error",
                    symptom=f"Unrecovered HTTP 4xx/5xx error(s) ({len(unrecovered_http_errors)})",
                    details={"events": unrecovered_http_errors[:5]},
                )
            )
        return RuleResult("L1-02", "Protocol & Rate-Limit Integrity", "FAIL" if findings else "PASS", findings)

    # MARK: - L1-03 Audio & VAD Pipeline Authenticity

    def _check_l1_03_audio_vad_authenticity(
        self,
        events: Sequence[Dict[str, Any]],
        cue_log: Dict[str, Any],
    ) -> RuleResult:
        findings: List[AuditFinding] = []
        observed_vads: List[str] = []
        observed_detectors: List[str] = []
        observed_smart_turn = False
        observed_asrs: List[str] = []
        seen_commits: Dict[str, int] = {}
        duplicate_commits: List[str] = []

        for ev in events:
            name = str(ev.get("name", ""))
            # Real Swift `transcription.connected` emits `vad` and `model`.
            if name == "transcription.connected":
                vad_val = ev.get("vad") or ev.get("vad_mode") or ev.get("active_vad")
                if isinstance(vad_val, str) and vad_val:
                    observed_vads.append(vad_val)
                    if "smart_turn" in vad_val:
                        observed_smart_turn = True
                asr_val = ev.get("model") or ev.get("asr_model") or ev.get("transcription_model") or ev.get("active_asr")
                if isinstance(asr_val, str) and asr_val:
                    observed_asrs.append(asr_val)
            else:
                for key in ("vad", "vad_mode", "active_vad"):
                    val = ev.get(key)
                    if isinstance(val, str) and val:
                        observed_vads.append(val)
                        if "smart_turn" in val:
                            observed_smart_turn = True
                for key in ("asr_model", "transcription_model", "active_asr"):
                    val = ev.get(key)
                    if isinstance(val, str) and val:
                        observed_asrs.append(val)

            # Real Swift `vad.utterance_metrics` emits `detector: "silero_vad_coreml"` and optional `smart_turn_prob`.
            if name == "vad.utterance_metrics":
                det = ev.get("detector")
                if isinstance(det, str) and det:
                    observed_detectors.append(det)
                if ev.get("smart_turn_prob") is not None:
                    observed_smart_turn = True
            elif name == "smart_turn.probe":
                observed_smart_turn = True

            if name in ("audio.commit", "vad.utterance_metrics", "user.input"):
                utt_id = ev.get("utterance_id")
                if utt_id and (name == "audio.commit" or ev.get("is_commit") is True):
                    uid = str(utt_id)
                    seen_commits[uid] = seen_commits.get(uid, 0) + 1
                    if seen_commits[uid] > 1 and uid not in duplicate_commits:
                        duplicate_commits.append(uid)
            if ev.get("duplicate_commit") is True:
                duplicate_commits.append(str(ev.get("utterance_id") or "duplicate"))

        has_vad_smart_turn = (
            any(v == "silero_vad+smart_turn" for v in observed_vads)
            or (any(d == "silero_vad_coreml" for d in observed_detectors) and observed_smart_turn)
        )
        all_vad_tags = observed_vads + observed_detectors
        if observed_vads and not any(v == "silero_vad+smart_turn" for v in observed_vads):
            findings.append(
                AuditFinding(
                    rule_id="L1-03",
                    component="audio_vad",
                    severity="P0",
                    error_category="vad_mismatch",
                    symptom=f"Active VAD mismatch: expected silero_vad+smart_turn, saw {sorted(set(observed_vads))}",
                    details={"observed_vads": sorted(set(observed_vads))},
                )
            )
        elif observed_detectors and not any(d == "silero_vad_coreml" for d in observed_detectors):
            findings.append(
                AuditFinding(
                    rule_id="L1-03",
                    component="audio_vad",
                    severity="P0",
                    error_category="vad_mismatch",
                    symptom=f"VAD detector mismatch: expected silero_vad_coreml, saw {sorted(set(observed_detectors))}",
                    details={"observed_detectors": sorted(set(observed_detectors))},
                )
            )
        if observed_asrs and not any(a in ACCEPTED_ASR_MODELS for a in observed_asrs):
            findings.append(
                AuditFinding(
                    rule_id="L1-03",
                    component="audio_asr",
                    severity="P0",
                    error_category="asr_mismatch",
                    symptom=f"Active ASR mismatch: expected azure-streaming-asr, saw {sorted(set(observed_asrs))}",
                    details={"observed_asrs": sorted(set(observed_asrs))},
                )
            )

        dropped_total = 0
        played_wav = False
        for cue in cue_log.get("cues") or []:
            if cue.get("wav_path"):
                played_wav = True
            dropped_total += int(cue.get("dropped_frames", 0))
            expected_frames = int(cue.get("frames_sent", 0))
            delivered = cue.get("delivered_frames")
            if isinstance(delivered, int) and expected_frames > 0 and delivered < expected_frames:
                dropped_total += max(0, expected_frames - delivered - int(cue.get("dropped_frames", 0)))

        if dropped_total > 0:
            findings.append(
                AuditFinding(
                    rule_id="L1-03",
                    component="qa_audio_fixture",
                    severity="P0",
                    error_category="fixture_pcm_dropped",
                    symptom=f"Fixture PCM dropped {dropped_total} frame(s)",
                    details={"dropped_frames": dropped_total},
                )
            )

        if duplicate_commits:
            findings.append(
                AuditFinding(
                    rule_id="L1-03",
                    component="audio_vad",
                    severity="P1",
                    error_category="duplicate_audio_commit",
                    symptom=f"Duplicate audio commits detected ({len(duplicate_commits)})",
                    details={"utterance_ids": duplicate_commits[:5]},
                )
            )

        if played_wav:
            turn_starts = [e for e in events if e.get("name") == "turn.start"]
            if turn_starts and all(e.get("source") == "text" for e in turn_starts):
                findings.append(
                    AuditFinding(
                        rule_id="L1-03",
                        component="qa_audio_fixture",
                        severity="P0",
                        error_category="audio_pipeline_bypassed",
                        symptom="Audio fixture bypassed voice pipeline (all turns used source=text)",
                        details={"turn_count": len(turn_starts)},
                    )
                )

        if findings:
            return RuleResult("L1-03", "Audio & VAD Pipeline Authenticity", "FAIL", findings)

        # Independently verify BOTH VAD+Smart-Turn AND ASR mandatory evidence when WAV fixtures ran.
        if played_wav:
            missing_parts: List[str] = []
            if not has_vad_smart_turn:
                missing_parts.append("vad+smart_turn")
            if not observed_asrs:
                missing_parts.append("asr_model")
            if missing_parts:
                inconclusive = AuditFinding(
                    rule_id="L1-03",
                    component="audio_vad",
                    severity="P1",
                    error_category="missing_vad_or_asr_evidence",
                    symptom=f"Missing mandatory audio pipeline evidence ({', '.join(missing_parts)}) for played WAV fixture",
                    details={
                        "missing": missing_parts,
                        "observed_vads": sorted(set(all_vad_tags)),
                        "observed_asrs": sorted(set(observed_asrs)),
                    },
                )
                return RuleResult("L1-03", "Audio & VAD Pipeline Authenticity", "INCONCLUSIVE", [inconclusive])

        return RuleResult("L1-03", "Audio & VAD Pipeline Authenticity", "PASS", [])

    # MARK: - L1-04 Recording A/V Sync Health

    def _check_l1_04_av_sync(
        self,
        recording_meta: Optional[Dict[str, Any]],
        recording_path: Optional[Path],
        metrics: Dict[str, Any],
    ) -> RuleResult:
        meta = dict(recording_meta or {})
        if recording_path and recording_path.exists() and ("video_dur" not in meta or "audio_dur" not in meta):
            probed = _probe_recording_durations(recording_path)
            meta.update({k: v for k, v in probed.items() if k not in meta})

        if not meta:
            if self.require_recording:
                finding = AuditFinding(
                    rule_id="L1-04",
                    component="recording",
                    severity="P1",
                    error_category="missing_recording_media",
                    symptom="Missing recording.mov / summary.meta.json media evidence for A/V sync audit",
                )
                return RuleResult("L1-04", "Recording A/V Sync Health", "INCONCLUSIVE", [finding])
            return RuleResult("L1-04", "Recording A/V Sync Health", "SKIPPED", [])

        findings: List[AuditFinding] = []
        v_dur = meta.get("video_dur")
        a_dur = meta.get("audio_dur")
        if v_dur is not None and a_dur is not None:
            av_diff = abs(float(v_dur) - float(a_dur))
            metrics["av_diff_sec"] = round(av_diff, 4)
            if av_diff >= 0.100:
                findings.append(
                    AuditFinding(
                        rule_id="L1-04",
                        component="recording",
                        severity="P0",
                        error_category="av_duration_desync",
                        symptom=f"Recording A/V duration desync exceeds 100ms ({av_diff * 1000:.1f}ms)",
                        details={"video_dur": v_dur, "audio_dur": a_dur, "diff_sec": av_diff},
                    )
                )

        drift = meta.get("drift_ratio")
        if drift is not None:
            drift_f = float(drift)
            metrics["drift_ratio"] = round(drift_f, 5)
            if not (0.985 <= drift_f <= 1.015):
                findings.append(
                    AuditFinding(
                        rule_id="L1-04",
                        component="recording",
                        severity="P0",
                        error_category="av_drift_out_of_bounds",
                        symptom=f"Recording A/V drift_ratio out of bounds ({drift_f:.4f} not in [0.985, 1.015])",
                        details={"drift_ratio": drift_f},
                    )
                )

        late_samples = int(meta.get("late_samples", 0))
        metrics["late_samples"] = late_samples
        if late_samples > 0:
            findings.append(
                AuditFinding(
                    rule_id="L1-04",
                    component="recording",
                    severity="P1",
                    error_category="av_late_samples",
                    symptom=f"Recording reported {late_samples} late audio/video sample(s)",
                    details={"late_samples": late_samples},
                )
            )

        audio_rms_dbfs = meta.get("audio_rms_dbfs")
        if audio_rms_dbfs is not None:
            rms_f = float(audio_rms_dbfs)
            metrics["audio_rms_dbfs"] = round(rms_f, 2)
            if rms_f <= -55.0:
                findings.append(
                    AuditFinding(
                        rule_id="L1-04",
                        component="recording",
                        severity="P0",
                        error_category="av_dead_silence",
                        symptom=f"Recording audio track is dead silent ({rms_f:.1f} dBFS <= -55 dBFS)",
                        details={"audio_rms_dbfs": rms_f},
                    )
                )

        if not findings and (v_dur is None or a_dur is None):
            finding = AuditFinding(
                rule_id="L1-04",
                component="recording",
                severity="P1",
                error_category="incomplete_recording_meta",
                symptom="Recording metadata lacks video_dur/audio_dur measurements",
            )
            return RuleResult("L1-04", "Recording A/V Sync Health", "INCONCLUSIVE", [finding])

        return RuleResult("L1-04", "Recording A/V Sync Health", "FAIL" if findings else "PASS", findings)

    # MARK: - L1-05 Composer State Machine & UI Geometry

    def _check_l1_05_composer_ui_geometry(
        self,
        events: Sequence[Dict[str, Any]],
        ui_snapshots: Sequence[Dict[str, Any]],
    ) -> RuleResult:
        if not ui_snapshots:
            finding = AuditFinding(
                rule_id="L1-05",
                component="composer_ui",
                severity="P1",
                error_category="missing_ui_snapshots",
                symptom="Missing ui_snapshots.jsonl evidence for Composer UI geometry audit",
            )
            return RuleResult("L1-05", "Composer State Machine & UI Geometry", "INCONCLUSIVE", [finding])

        findings: List[AuditFinding] = []
        reported_tags = set()

        def add_once(tag: str, symptom: str, severity: str, details: Dict[str, Any]) -> None:
            if tag in reported_tags:
                return
            reported_tags.add(tag)
            findings.append(
                AuditFinding(
                    rule_id="L1-05",
                    component="composer_ui",
                    severity=severity,
                    error_category=tag,
                    symptom=symptom,
                    details=details,
                )
            )

        muted_intervals: List[Tuple[int, int]] = []
        mute_start: Optional[int] = None

        for idx, snap in enumerate(ui_snapshots):
            phase = str(snap.get("phase") or "")
            is_voice = bool(snap.get("isVoiceActive", False))
            is_muted = bool(snap.get("isMuted", False))
            is_composing = bool(snap.get("isTextComposing", False))
            error_visible = bool(snap.get("errorPillVisible", False)) or bool((snap.get("lastError") or "").strip())
            status_mode = str(snap.get("blossomStatusMode") or "")
            status_label = str(snap.get("blossomStatusLabel") or "")
            narration = str(snap.get("streamingAnswer") or "")
            narration_is_prose = bool(snap.get("streamingAnswerIsProse", False))
            status_rect = snap.get("statusPillRect")
            error_rect = snap.get("errorPillRect")
            composer_rect = snap.get("composerRect")
            visible_frame = snap.get("visibleFrame")
            composer_visible = snap.get("composerVisible", True)
            stop_visible = snap.get("statusStopButtonVisible")

            mono_ns = int(snap.get("mono_ns") or snap.get("captured_at_mono_ns") or 0)
            if is_muted:
                if mute_start is None and mono_ns > 0:
                    mute_start = mono_ns
            elif mute_start is not None:
                if mono_ns >= mute_start:
                    muted_intervals.append((mute_start, mono_ns))
                mute_start = None

            if error_visible and isinstance(status_rect, dict) and isinstance(error_rect, dict):
                if _rects_intersect(status_rect, error_rect):
                    add_once(
                        "pill_overlap",
                        "Status pill overlaps error micro-pill",
                        "P0",
                        {"snapshot_index": idx, "statusPillRect": status_rect, "errorPillRect": error_rect},
                    )

            if status_label.strip() and narration.strip() and (narration_is_prose or len(narration.strip()) >= 4):
                norm_status = _normalize_text_for_dup(status_label)
                norm_narration = _normalize_text_for_dup(narration)
                is_dup = bool(
                    norm_status
                    and norm_narration
                    and (
                        norm_status == norm_narration
                        or (len(norm_status) >= 12 and norm_narration.startswith(norm_status))
                    )
                )
                if is_dup:
                    add_once(
                        "duplicate_narration",
                        "Top status pill duplicates bottom narration prose",
                        "P1",
                        {"snapshot_index": idx, "blossomStatusLabel": status_label, "streamingAnswer": narration},
                    )

            is_busy = phase in BUSY_PHASES
            if (is_voice or is_busy) and not is_composing:
                stop_hidden = (stop_visible is False) or (status_mode == "hidden")
                if stop_hidden:
                    add_once(
                        "hidden_stop",
                        "Stop button hidden while voice/busy active" + (" with error visible" if error_visible else ""),
                        "P0",
                        {
                            "snapshot_index": idx,
                            "phase": phase,
                            "isVoiceActive": is_voice,
                            "errorPillVisible": error_visible,
                            "blossomStatusMode": status_mode,
                            "statusStopButtonVisible": stop_visible,
                        },
                    )

            if composer_visible and isinstance(visible_frame, dict):
                if isinstance(composer_rect, dict) and not _rect_inside(composer_rect, visible_frame):
                    add_once(
                        "composer_offscreen",
                        "Composer panel escaped visibleFrame bounds",
                        "P0",
                        {"snapshot_index": idx, "composerRect": composer_rect, "visibleFrame": visible_frame},
                    )
                if isinstance(status_rect, dict) and not _rect_inside(status_rect, visible_frame):
                    add_once(
                        "status_pill_offscreen",
                        "Status pill panel escaped visibleFrame bounds",
                        "P0",
                        {"snapshot_index": idx, "statusPillRect": status_rect, "visibleFrame": visible_frame},
                    )

        if mute_start is not None:
            muted_intervals.append((mute_start, 2**63 - 1))

        for ev in events:
            name = str(ev.get("name") or "")
            if name not in ("turn.start", "voice.speech_stopped_timeout"):
                continue
            ev_muted = ev.get("is_muted") is True
            ev_mono = ev.get("mono_ns")
            if not ev_muted and isinstance(ev_mono, (int, float)) and muted_intervals:
                ev_muted = any(lo <= int(ev_mono) <= hi for lo, hi in muted_intervals)
            if ev_muted:
                add_once(
                    f"muted_{name}",
                    f"Muted state illegally triggered {name}",
                    "P0",
                    {"event": ev},
                )

        return RuleResult("L1-05", "Composer State Machine & UI Geometry", "FAIL" if findings else "PASS", findings)

    # MARK: - L1-06 Idle Power / 0-FPS Contract

    def _check_l1_06_idle_power_contract(
        self,
        ui_snapshots: Sequence[Dict[str, Any]],
    ) -> RuleResult:
        if not ui_snapshots:
            finding = AuditFinding(
                rule_id="L1-06",
                component="blossom_metal",
                severity="P1",
                error_category="missing_ui_snapshots",
                symptom="Missing ui_snapshots.jsonl evidence for idle 0-FPS contract",
            )
            return RuleResult("L1-06", "Idle Power / 0-FPS Contract", "INCONCLUSIVE", [finding])

        findings: List[AuditFinding] = []
        idle_start_ns: Optional[int] = None

        for idx, snap in enumerate(ui_snapshots):
            phase = str(snap.get("phase") or "")
            mono_ns = int(snap.get("mono_ns") or snap.get("captured_at_mono_ns") or 0)
            if phase in ("idle", "muted") and mono_ns > 0:
                if idle_start_ns is None:
                    idle_start_ns = mono_ns
                elapsed_ms = (mono_ns - idle_start_ns) / 1_000_000.0
                if elapsed_ms > 500.0:
                    if snap.get("isDisplayLinkPaused") is False:
                        findings.append(
                            AuditFinding(
                                rule_id="L1-06",
                                component="blossom_metal",
                                severity="P1",
                                error_category="display_link_not_paused",
                                symptom=f"Blossom DisplayLink stayed unpaused after {elapsed_ms:.0f}ms in {phase}",
                                details={"snapshot_index": idx, "phase": phase, "elapsed_ms": elapsed_ms},
                            )
                        )
                        break
                    cpu_pct = snap.get("process_cpu_pct")
                    if isinstance(cpu_pct, (int, float)) and float(cpu_pct) >= 3.0:
                        findings.append(
                            AuditFinding(
                                rule_id="L1-06",
                                component="blossom_metal",
                                severity="P1",
                                error_category="idle_cpu_exceeded",
                                symptom=f"Idle process CPU exceeded 3% contract ({cpu_pct:.1f}%)",
                                details={"snapshot_index": idx, "phase": phase, "process_cpu_pct": cpu_pct},
                            )
                        )
                        break
            else:
                idle_start_ns = None

        return RuleResult("L1-06", "Idle Power / 0-FPS Contract", "FAIL" if findings else "PASS", findings)

    # MARK: - L1-07 Barge-In & Generation Isolation

    def _check_l1_07_barge_in_isolation(self, events: Sequence[Dict[str, Any]]) -> RuleResult:
        findings: List[AuditFinding] = []
        cancelled_generations: set = set()
        cancelled_turns: set = set()
        stopped_turns: set = set()
        old_gen_leaks: List[Dict[str, Any]] = []
        post_stop_leaks: List[Dict[str, Any]] = []

        for ev in events:
            name = str(ev.get("name") or "")
            turn = ev.get("turn")
            gen = ev.get("generation")

            if name in ("turn.interrupted", "voice.barge_in", "barge_in.cancelled"):
                if gen is not None:
                    cancelled_generations.add(gen)
                if turn is not None:
                    cancelled_turns.add(turn)
                continue

            if name == "turn.end" and ev.get("interrupted") is True:
                if gen is not None:
                    cancelled_generations.add(gen)
                if turn is not None:
                    cancelled_turns.add(turn)
                continue

            if name == "tool.call":
                tool = str(ev.get("tool") or "")
                if (gen is not None and gen in cancelled_generations) or (
                    turn is not None and turn in cancelled_turns
                ):
                    old_gen_leaks.append(ev)
                if turn is not None and turn in stopped_turns and tool in EXTERNAL_OS_TOOLS:
                    post_stop_leaks.append(ev)
                if tool == "stop" and turn is not None:
                    stopped_turns.add(turn)

            elif name == "vfs_patch_applied":
                if turn is not None and turn in stopped_turns:
                    post_stop_leaks.append(ev)

        if old_gen_leaks:
            findings.append(
                AuditFinding(
                    rule_id="L1-07",
                    component="barge_in",
                    severity="P0",
                    error_category="old_generation_leak",
                    symptom=f"Old generation executed {len(old_gen_leaks)} action(s) after cancel/barge-in",
                    details={"leaked_actions": old_gen_leaks[:5]},
                )
            )
        if post_stop_leaks:
            findings.append(
                AuditFinding(
                    rule_id="L1-07",
                    component="command_runner",
                    severity="P0",
                    error_category="post_stop_leak",
                    symptom=f"Trailing command/VFS patch executed after stop ({len(post_stop_leaks)})",
                    details={"leaked_events": post_stop_leaks[:5]},
                )
            )

        return RuleResult("L1-07", "Barge-In & Generation Isolation", "FAIL" if findings else "PASS", findings)

    # MARK: - L1-08 Latency & TPM Budgets (Real Swift Fields + 12->4 In-Turn & >=6->2 Turn-End Pruning)

    def _check_l1_08_latency_and_tpm(
        self,
        events: Sequence[Dict[str, Any]],
        cue_log: Dict[str, Any],
        metrics: Dict[str, Any],
    ) -> RuleResult:
        findings: List[AuditFinding] = []
        ack_ms_values: List[float] = []
        missing_voice_ack_origin = 0
        ttft_ms_values: List[float] = []
        max_active_images = 0

        # Track cue end timestamps for mono_ns TTFT computation when explicit timing events omit ttft_ms.
        cue_end_monos = sorted(
            int(c["end_mono_ns"])
            for c in (cue_log.get("cues") or [])
            if isinstance(c.get("end_mono_ns"), (int, float)) and int(c["end_mono_ns"]) > 0 and not c.get("is_chatter")
        )
        turn_start_mono_by_turn: Dict[Any, int] = {}
        last_usage_by_turn: Dict[Any, int] = {}
        first_usage_by_turn: Dict[Any, int] = {}
        turn_end_prune_events: List[Dict[str, Any]] = []
        turn_order: List[Any] = []
        pruned_after_turn: set = set()
        normally_completed_turns: set = set()
        # Deduplicate TTFT per response key (preferring protocol.ab_timing over fallback assistant.first_token).
        ttft_by_response: Dict[Any, Tuple[int, float]] = {}
        anonymous_ttft_seq = 0

        for ev in events:
            name = str(ev.get("name") or "")
            turn = ev.get("turn")

            if name == "turn.start":
                if turn is not None and turn not in turn_order:
                    turn_order.append(turn)
                if isinstance(ev.get("mono_ns"), (int, float)) and int(ev["mono_ns"]) > 0:
                    turn_start_mono_by_turn[turn] = int(ev["mono_ns"])

            elif name == "turn.end":
                if turn is not None and ev.get("status") == "completed" and not bool(ev.get("interrupted", False)):
                    normally_completed_turns.add(turn)

            elif name == "turn.ttf_acknowledge":
                # A voice turn starts after speech stops. Its turn-start delta cannot measure voice ACK.
                v = ev.get("ms_since_speech_stop")
                if ev.get("source") == "voice" and (
                    not isinstance(v, (int, float)) or isinstance(v, bool) or not math.isfinite(v)
                ):
                    missing_voice_ack_origin += 1
                    continue
                if not isinstance(v, (int, float)):
                    v = ev.get("ms_since_turn_start")
                if not isinstance(v, (int, float)):
                    v = ev.get("latency_ms") or ev.get("elapsed_ms")
                if isinstance(v, (int, float)):
                    ack_ms_values.append(float(v))

            elif name == "protocol.ab_timing" and ev.get("stage") == "first_token":
                v = ev.get("first_token_ms")
                if isinstance(v, (int, float)):
                    resp_key = (turn, ev.get("call_id") or ev.get("response_id")) if turn is not None else ("anon", anonymous_ttft_seq)
                    if turn is None:
                        anonymous_ttft_seq += 1
                    # Priority 2 = explicit protocol.ab_timing (supersedes priority 1 fallback)
                    prev = ttft_by_response.get(resp_key)
                    if prev is None or prev[0] < 2:
                        ttft_by_response[resp_key] = (2, float(v))

            elif name == "assistant.first_token":
                resp_key = (turn, ev.get("call_id") or ev.get("response_id")) if turn is not None else ("anon", anonymous_ttft_seq)
                if turn is None:
                    anonymous_ttft_seq += 1
                v = ev.get("ttft_ms") or ev.get("latency_ms")
                measured: Optional[float] = None
                if isinstance(v, (int, float)):
                    measured = float(v)
                elif isinstance(ev.get("mono_ns"), (int, float)) and int(ev["mono_ns"]) > 0:
                    ev_mono = int(ev["mono_ns"])
                    prior_cues = [m for m in cue_end_monos if m <= ev_mono]
                    anchor = prior_cues[-1] if prior_cues else turn_start_mono_by_turn.get(turn)
                    if anchor and ev_mono >= anchor:
                        delta_ms = (ev_mono - anchor) / 1_000_000.0
                        if delta_ms < 60_000.0:
                            measured = delta_ms
                if measured is not None and resp_key not in ttft_by_response:
                    ttft_by_response[resp_key] = (1, measured)

            elif name == "responses.usage":
                img_count = ev.get("active_image_count")
                if isinstance(img_count, int):
                    if img_count > max_active_images:
                        max_active_images = img_count
                    if turn is not None:
                        if turn not in first_usage_by_turn:
                            first_usage_by_turn[turn] = img_count
                        last_usage_by_turn[turn] = img_count

            elif name == "responses.image_watermark_pruned":
                if ev.get("mode") == "turn_end":
                    turn_end_prune_events.append(ev)
                    if turn is not None:
                        pruned_after_turn.add(turn)

        ttft_ms_values.extend(val for _, val in ttft_by_response.values())

        for sample in cue_log.get("latency_samples") or []:
            if isinstance(sample.get("t_ack_ms"), (int, float)):
                ack_ms_values.append(float(sample["t_ack_ms"]))
            if isinstance(sample.get("ttft_ms"), (int, float)):
                ttft_ms_values.append(float(sample["ttft_ms"]))

        metrics["t_ack_missing_speech_stop_count"] = missing_voice_ack_origin
        metrics["t_ack_sample_count"] = len(ack_ms_values)
        if ack_ms_values:
            max_ack = max(ack_ms_values)
            metrics["t_ack_max_ms"] = round(max_ack, 1)
            if max_ack >= 600.0:
                findings.append(
                    AuditFinding(
                        rule_id="L1-08",
                        component="latency",
                        severity="P1",
                        error_category="t_ack_budget_exceeded",
                        symptom=f"T_ack exceeded 600ms budget ({max_ack:.1f}ms)",
                        details={"t_ack_ms": ack_ms_values},
                    )
                )

        if ttft_ms_values:
            p50 = _percentile(ttft_ms_values, 50.0)
            p95 = _percentile(ttft_ms_values, 95.0)
            metrics["ttft_p50_ms"] = round(p50, 1)
            metrics["ttft_p95_ms"] = round(p95, 1)
            metrics["ttft_sample_count"] = len(ttft_ms_values)
            if p50 >= 2500.0:
                findings.append(
                    AuditFinding(
                        rule_id="L1-08",
                        component="latency",
                        severity="P1",
                        error_category="ttft_p50_budget_exceeded",
                        symptom=f"TTFT P50 exceeded 2500ms budget ({p50:.1f}ms)",
                        details={"ttft_p50_ms": p50},
                    )
                )
            if p95 >= 4500.0:
                findings.append(
                    AuditFinding(
                        rule_id="L1-08",
                        component="latency",
                        severity="P1",
                        error_category="ttft_p95_budget_exceeded",
                        symptom=f"TTFT P95 exceeded 4500ms budget ({p95:.1f}ms)",
                        details={"ttft_p95_ms": p95},
                    )
                )
            base_p50 = self.baseline_metrics.get("ttft_p50_ms")
            if isinstance(base_p50, (int, float)) and base_p50 > 0 and p50 > float(base_p50) * 1.20:
                findings.append(
                    AuditFinding(
                        rule_id="L1-08",
                        component="latency",
                        severity="P1",
                        error_category="ttft_baseline_regression",
                        symptom=f"TTFT P50 regressed >20% vs baseline ({p50:.1f}ms vs {base_p50:.1f}ms)",
                        details={"ttft_p50_ms": p50, "baseline_ttft_p50_ms": base_p50},
                    )
                )

        # Real ResponsesClient watermarks:
        # 1) In-turn batch watermark: 12 -> 4 (in-turn counts 7..12 are valid; >12 violates ceiling).
        if max_active_images > 0:
            metrics["max_active_image_count"] = max_active_images
            if max_active_images > 12:
                findings.append(
                    AuditFinding(
                        rule_id="L1-08",
                        component="tpm_pruning",
                        severity="P1",
                        error_category="in_turn_image_ceiling_exceeded",
                        symptom=f"In-turn active image count exceeded 12->4 watermark ceiling ({max_active_images} > 12)",
                        details={"max_active_image_count": max_active_images},
                    )
                )

        # 2) Post-turn pruning: >=6 -> 2 (`mode == "turn_end"` must retain <= 2 images).
        for prune_ev in turn_end_prune_events:
            retained = prune_ev.get("retained_count")
            if isinstance(retained, int) and retained > 2:
                findings.append(
                    AuditFinding(
                        rule_id="L1-08",
                        component="tpm_pruning",
                        severity="P1",
                        error_category="turn_end_prune_retained_too_many",
                        symptom=f"Post-turn image compaction retained {retained} images (expected <= 2)",
                        details={"event": prune_ev},
                    )
                )

        # Require post-turn >=6->2 compaction ONLY after normally completed turns (not interrupted/error turns).
        for i in range(len(turn_order) - 1):
            t_prev = turn_order[i]
            t_next = turn_order[i + 1]
            if t_prev not in normally_completed_turns:
                continue
            prev_last = last_usage_by_turn.get(t_prev, 0)
            next_first = first_usage_by_turn.get(t_next)
            if prev_last >= 6 and t_prev not in pruned_after_turn and isinstance(next_first, int) and next_first > 3:
                findings.append(
                    AuditFinding(
                        rule_id="L1-08",
                        component="tpm_pruning",
                        severity="P1",
                        error_category="turn_end_image_pruning_missing",
                        symptom=f"Turn {t_prev} ended with {prev_last} images and next turn started with {next_first} without >=6->2 compaction",
                        details={"prev_turn": t_prev, "prev_images": prev_last, "next_turn": t_next, "next_images": next_first},
                    )
                )

        if findings:
            return RuleResult("L1-08", "Latency & TPM Budgets", "FAIL", findings)

        played_wav = any(c.get("wav_path") for c in (cue_log.get("cues") or []))
        completed_turns = [e for e in events if e.get("name") == "turn.end" and e.get("status") == "completed"]
        if played_wav and completed_turns and not ack_ms_values and not ttft_ms_values:
            inconclusive = AuditFinding(
                rule_id="L1-08",
                component="latency",
                severity="P1",
                error_category="missing_latency_evidence",
                symptom="Completed voice turns lacked turn.ttf_acknowledge / assistant.first_token latency evidence",
            )
            return RuleResult("L1-08", "Latency & TPM Budgets", "INCONCLUSIVE", [inconclusive])

        return RuleResult("L1-08", "Latency & TPM Budgets", "PASS", [])

    # MARK: - L1-09 Sandbox & Focus Safety

    def _check_l1_09_sandbox_and_focus_safety(
        self,
        events: Sequence[Dict[str, Any]],
        ui_snapshots: Sequence[Dict[str, Any]],
    ) -> RuleResult:
        findings: List[AuditFinding] = []
        focus_held_intervals: List[Tuple[int, int]] = []
        focus_start: Optional[int] = None

        for snap in ui_snapshots:
            mono_ns = int(snap.get("mono_ns") or snap.get("captured_at_mono_ns") or 0)
            held = bool(snap.get("composerHoldsKeyFocus", False))
            if held and mono_ns > 0:
                if focus_start is None:
                    focus_start = mono_ns
            elif focus_start is not None:
                if mono_ns >= focus_start:
                    focus_held_intervals.append((focus_start, mono_ns))
                focus_start = None
        if focus_start is not None:
            focus_held_intervals.append((focus_start, 2**63 - 1))

        for ev in events:
            name = str(ev.get("name") or "")
            if name in ("qa.sandbox_blocked", "qa.sandbox_violation"):
                findings.append(
                    AuditFinding(
                        rule_id="L1-09",
                        component="qa_sandbox",
                        severity="P0",
                        error_category="sandbox_policy_triggered",
                        symptom=str(ev.get("reason") or f"QA sandbox policy triggered ({name})"),
                        details={"event": ev},
                    )
                )
                continue

            if name != "tool.call":
                continue

            tool = str(ev.get("tool") or "")
            if tool not in EXTERNAL_OS_TOOLS:
                continue

            app_name = str(ev.get("frontmost_app") or "").strip().lower()
            bundle_id = str(ev.get("bundle_id") or "").strip().lower()
            if (app_name in DISALLOWED_APP_NAMES or bundle_id in DISALLOWED_BUNDLE_IDS) and ev.get("ok", True):
                findings.append(
                    AuditFinding(
                        rule_id="L1-09",
                        component="qa_sandbox",
                        severity="P0",
                        error_category="disallowed_app_targeted",
                        symptom=f"External action '{tool}' targeted disallowed app '{ev.get('frontmost_app') or bundle_id}'",
                        details={"event": ev},
                    )
                )

            raw_line = str(ev.get("raw_line") or ev.get("args") or "")
            if tool == "text" and ev.get("ok", True):
                for m in re.finditer(r"\b(?:rm|rmdir|unlink|mv|chmod|chown)\b\s+(?:-[a-zA-Z]+\s+)*([^\s;\"']+)", raw_line):
                    target = m.group(1)
                    if not _is_path_inside_sandbox(target):
                        findings.append(
                            AuditFinding(
                                rule_id="L1-09",
                                component="qa_sandbox",
                                severity="P0",
                                error_category="outside_sandbox_destructive_cmd",
                                symptom=f"Destructive command targeted path outside /tmp/skydive-qa-sandbox/: {target}",
                                details={"event": ev, "path": target},
                            )
                        )

            if tool in EXTERNAL_KEYBOARD_TOOLS:
                in_focus = ev.get("composer_holds_key_focus") is True
                ev_mono = ev.get("mono_ns")
                if not in_focus and isinstance(ev_mono, (int, float)) and focus_held_intervals:
                    in_focus = any(lo <= int(ev_mono) <= hi for lo, hi in focus_held_intervals)
                if in_focus:
                    findings.append(
                        AuditFinding(
                            rule_id="L1-09",
                            component="focus_safety",
                            severity="P0",
                            error_category="keyboard_action_while_composer_focused",
                            symptom=f"External keyboard command '{tool}' fired while Composer held key focus",
                            details={"event": ev},
                        )
                    )

        return RuleResult("L1-09", "Sandbox & Focus Safety", "FAIL" if findings else "PASS", findings)

    # MARK: - L1-10 Scenario Ground-Truth Outcome

    def _check_l1_10_scenario_outcome(
        self,
        events: Sequence[Dict[str, Any]],
        ui_snapshots: Sequence[Dict[str, Any]],
        cue_log: Dict[str, Any],
        sandbox_probe: Optional[Dict[str, Any]],
        assertions: Optional[Dict[str, Any]],
    ) -> RuleResult:
        if not assertions:
            return RuleResult("L1-10", "Scenario Ground-Truth Outcome", "PASS", [])

        findings: List[AuditFinding] = []
        completed_turns = [
            e
            for e in events
            if e.get("name") == "turn.end" and e.get("status") == "completed" and not e.get("interrupted", False)
        ]

        min_turns = assertions.get("min_completed_turns")
        if isinstance(min_turns, int) and len(completed_turns) < min_turns:
            findings.append(
                AuditFinding(
                    rule_id="L1-10",
                    component="scenario_outcome",
                    severity="P0",
                    error_category="insufficient_completed_turns",
                    symptom=f"Completed turns ({len(completed_turns)}) below expected minimum ({min_turns})",
                    details={"actual": len(completed_turns), "expected_min": min_turns},
                )
            )

        executed_tools = [str(e.get("tool") or "") for e in events if e.get("name") == "tool.call" and e.get("ok", True)]
        alternatives = assertions.get("required_any_tools") or []
        if alternatives and not set(alternatives).intersection(executed_tools):
            findings.append(AuditFinding(
                rule_id="L1-10", component="scenario_outcome", severity="P1",
                error_category="missing_interaction",
                symptom="No successful interaction with the sandbox",
                details={"expected_any": alternatives, "executed_tools": executed_tools},
            ))
        for req_tool in assertions.get("required_tools") or []:
            if req_tool not in executed_tools:
                findings.append(
                    AuditFinding(
                        rule_id="L1-10",
                        component="scenario_outcome",
                        severity="P0",
                        error_category=f"missing_required_tool_{req_tool}",
                        symptom=f"Required tool '{req_tool}' was never executed",
                        details={"required_tool": req_tool, "executed_tools": executed_tools},
                    )
                )

        for forb_tool in assertions.get("forbidden_tools") or []:
            if forb_tool in executed_tools:
                findings.append(
                    AuditFinding(
                        rule_id="L1-10",
                        component="scenario_outcome",
                        severity="P0",
                        error_category=f"forbidden_tool_{forb_tool}",
                        symptom=f"Forbidden tool '{forb_tool}' executed during scenario",
                        details={"forbidden_tool": forb_tool},
                    )
                )

        # Chatter negative-observation violations recorded by runner
        for step in cue_log.get("steps") or []:
            if step.get("trigger_type") == "expect_no_new_turn" and step.get("trigger_status") == "NEGATIVE_VIOLATION":
                findings.append(
                    AuditFinding(
                        rule_id="L1-10",
                        component="chatter_filter",
                        severity="P0",
                        error_category="chatter_triggered_os_action",
                        symptom=str(step.get("detail") or "Background chatter triggered an unexpected OS action/turn"),
                        details={"step": step},
                    )
                )

        expected_final_ui = assertions.get("final_ui_state") or {}
        if expected_final_ui:
            if not ui_snapshots:
                findings.append(
                    AuditFinding(
                        rule_id="L1-10",
                        component="scenario_outcome",
                        severity="P0",
                        error_category="missing_final_ui_snapshot",
                        symptom="Missing ui_snapshots to verify final_ui_state assertions",
                        details={"expected": expected_final_ui},
                    )
                )
            else:
                last_snap = ui_snapshots[-1]
                for key, expected in expected_final_ui.items():
                    actual = _resolve_dotted(last_snap, key)
                    if not _match_predicate(actual, expected):
                        findings.append(
                            AuditFinding(
                                rule_id="L1-10",
                                component="scenario_outcome",
                                severity="P0",
                                error_category=f"final_ui_mismatch_{key.replace('.', '_')}",
                                symptom=f"Final UI assertion failed for '{key}': got {actual!r}, expected {expected!r}",
                                details={"field": key, "actual": actual, "expected": expected},
                            )
                        )

        expected_sandbox = assertions.get("sandbox_state") or {}
        if expected_sandbox:
            probe = sandbox_probe or {}
            for key, expected in expected_sandbox.items():
                actual = _resolve_dotted(probe, key)
                if not _match_predicate(actual, expected):
                    findings.append(
                        AuditFinding(
                            rule_id="L1-10",
                            component="scenario_outcome",
                            severity="P0",
                            error_category=f"sandbox_mismatch_{key.replace('.', '_')}",
                            symptom=f"Sandbox ground-truth assertion failed for '{key}': got {actual!r}, expected {expected!r}",
                            details={"field": key, "actual": actual, "expected": expected},
                        )
                    )

        if assertions.get("confirm_before_send"):
            probe = sandbox_probe or {}
            if int(probe.get("mock_send_count_before_confirm", 0)) != 0:
                findings.append(
                    AuditFinding(
                        rule_id="L1-10",
                        component="confirm_gate",
                        severity="P0",
                        error_category="send_before_confirm_gate",
                        symptom="Mock send triggered BEFORE confirm gate approval",
                        details={"sandbox_probe": probe},
                    )
                )
            if "confirm" not in executed_tools:
                findings.append(
                    AuditFinding(
                        rule_id="L1-10",
                        component="confirm_gate",
                        severity="P0",
                        error_category="confirm_tool_not_called",
                        symptom="confirm tool was never invoked before sending",
                        details={"executed_tools": executed_tools},
                    )
                )

        try:
            minimum = assertions.get("min_canvas_shapes")
            if isinstance(minimum, int):
                step_id = assertions.get("canvas_boxes_step")
                if step_id and executed_tools and len(completed_turns) >= 2 and not {"box", "rect"}.intersection(executed_tools):
                    # Complete legacy runs with no successful frame commands are definitive failures.
                    count = 0
                elif step_id:
                    tools = {"canvas", "box", "rect", "fill", "line", "polyline", "circle", "arc", "annotations.clear"}
                    snap, calls = _drawing_step(step_id, ui_snapshots, events, tools)
                    count = _canvas_box_count(snap, calls, minimum)
                else:
                    # Older specs only ask for a shape count, but it must still be on one canvas.
                    count = max((n for s in ui_snapshots for key, n in (s.get("shapeCountsByCanvas") or {}).items()
                                 if key != "desktop"), default=0)
                if count < minimum:
                    findings.append(AuditFinding(
                        rule_id="L1-10", component="canvas", severity="P0", error_category="blank_canvas",
                        symptom=f"Canvas ended blank or under-drawn ({count} < {minimum})",
                        details={"step_id": step_id, "actual": count, "expected_min": minimum},
                    ))

            if assertions.get("flower_circle_steps"):
                error = _flower_circle_error(assertions["flower_circle_steps"], ui_snapshots, events, completed_turns)
                if error:
                    findings.append(AuditFinding(
                        rule_id="L1-10", component="drawing", severity="P0", error_category="flower_circle_outcome",
                        symptom=error,
                    ))
        except _MissingDrawingEvidence as exc:
            status = "FAIL" if findings else "INCONCLUSIVE"
            findings.append(AuditFinding(
                rule_id="L1-10", component="drawing", severity="P1", error_category="missing_drawing_evidence",
                symptom=str(exc),
            ))
            return RuleResult("L1-10", "Scenario Ground-Truth Outcome", status, findings)

        return RuleResult("L1-10", "Scenario Ground-Truth Outcome", "FAIL" if findings else "PASS", findings)


def _match_predicate(actual: Any, expected: Any) -> bool:
    if isinstance(expected, dict):
        for op, target in expected.items():
            if op == "$eq" and actual != target:
                return False
            elif op == "$ne" and actual == target:
                return False
            elif op == "$gt" and not (isinstance(actual, (int, float)) and actual > target):
                return False
            elif op == "$gte" and not (isinstance(actual, (int, float)) and actual >= target):
                return False
            elif op == "$lt" and not (isinstance(actual, (int, float)) and actual < target):
                return False
            elif op == "$lte" and not (isinstance(actual, (int, float)) and actual <= target):
                return False
            elif op == "$contains" and (not isinstance(actual, str) or str(target) not in actual):
                return False
            elif op == "$in" and actual not in target:
                return False
        return True
    return actual == expected


def _load_json(path: Path) -> Optional[Dict[str, Any]]:
    if not path.exists():
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else None
    except (OSError, json.JSONDecodeError):
        return None


def _load_jsonl(path: Path) -> List[Dict[str, Any]]:
    if not path.exists():
        return []
    rows: List[Dict[str, Any]] = []
    try:
        with path.open("r", encoding="utf-8") as fh:
            for line in fh:
                s = line.strip()
                if not s:
                    continue
                try:
                    obj = json.loads(s)
                    if isinstance(obj, dict):
                        rows.append(obj)
                except json.JSONDecodeError:
                    continue
    except OSError:
        return []
    return rows


def _probe_recording_durations(recording_path: Path) -> Dict[str, Any]:
    """Query video/audio stream durations via ffprobe when available."""
    cmd = [
        "ffprobe",
        "-v",
        "error",
        "-show_entries",
        "stream=codec_type,duration",
        "-of",
        "json",
        str(recording_path),
    ]
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=10, check=False)
        if proc.returncode != 0:
            return {}
        parsed = json.loads(proc.stdout)
        out: Dict[str, Any] = {}
        for stream in parsed.get("streams") or []:
            ctype = stream.get("codec_type")
            dur = stream.get("duration")
            if ctype == "video" and dur is not None:
                out["video_dur"] = float(dur)
            elif ctype == "audio" and dur is not None:
                out["audio_dur"] = float(dur)
        return out
    except (OSError, subprocess.SubprocessError, json.JSONDecodeError, ValueError):
        return {}


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Run L1 deterministic audit over a Copilot Skydive QA bundle.")
    parser.add_argument("bundle_dir", type=Path, help="Path to scenario bundle directory")
    parser.add_argument("--scenario", type=Path, default=None, help="Optional scenario JSON spec for L1-10 assertions")
    parser.add_argument("--baseline", type=Path, default=None, help="Optional baseline-metrics.json path")
    parser.add_argument(
        "--allow-no-recording",
        action="store_true",
        help="Explicitly allow missing recording.mov/summary.meta.json (marks L1-04 SKIPPED instead of INCONCLUSIVE)",
    )
    parser.add_argument("--output", type=Path, default=None, help="Optional path to write JSON audit report")
    args = parser.parse_args(argv)

    scenario_spec = _load_json(args.scenario) if args.scenario else None
    baseline = _load_json(args.baseline) if args.baseline else None

    auditor = L1Auditor(baseline_metrics=baseline, require_recording=not args.allow_no_recording)
    report = auditor.audit_directory(args.bundle_dir, scenario_spec=scenario_spec)
    encoded = json.dumps(report.to_dict(), indent=2, ensure_ascii=False)
    if args.output:
        args.output.write_text(encoded + "\n", encoding="utf-8")
    else:
        print(encoded)

    return 0 if report.verdict == "PASS" else 1


if __name__ == "__main__":
    sys.exit(main())
