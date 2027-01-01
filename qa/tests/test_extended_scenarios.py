"""Offline tests for extended QA scenarios (S09-S13), suite filtering, sandboxes, and CSP compliance."""

from __future__ import annotations

import io
import json
import re
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

from qa.qa_runner import QAControlClient, load_scenario_file, main as runner_main
from qa.sandbox import REGISTERED_SANDBOXES, TEMPLATES, stage_sandbox


EXTENDED_IDS = [
    "S09_multitask_2048_flower",
    "S10_web_piano_notes",
    "S11_expense_detective",
    "S12_calendar_tetris",
    "S13_procurement_confirm",
]

EXTENDED_SANDBOX_FILES = [
    "2048/index.html",
    "web_piano/index.html",
    "expense_detective/index.html",
    "calendar_tetris/index.html",
    "procurement_guard/index.html",
]

SCENARIOS_DIR = Path(__file__).resolve().parents[1] / "scenarios"


class ExtendedScenariosTests(unittest.TestCase):
    def test_suite_filtering_preserves_smoke_and_full_and_adds_extended_and_all(self) -> None:
        expected_counts = {
            "smoke": 5,
            "full": 8,
            "extended": 5,
            "all": 13,
        }
        for suite, count in expected_counts.items():
            out = io.StringIO()
            with patch("qa.qa_runner.stage_sandbox") as stage, patch.object(QAControlClient, "ping") as ping:
                with redirect_stdout(out):
                    rc = runner_main(["--dry-run", "--suite", suite, "--open-sandbox", "--cleanup-sandbox"])
                self.assertEqual(rc, 0, f"--suite {suite} dry-run failed")
                stage.assert_not_called()
                ping.assert_not_called()
            plan = json.loads(out.getvalue())
            self.assertEqual(plan["scenario_count"], count, f"Unexpected count for suite={suite}")
            ids = [s["id"] for s in plan["scenarios"]]
            if suite == "extended":
                self.assertEqual(ids, EXTENDED_IDS)
                self.assertTrue(all(s["sandbox"] == "local_html" for s in plan["scenarios"]))
            elif suite == "full":
                self.assertEqual(len(ids), 8)
                for ext_id in EXTENDED_IDS:
                    self.assertNotIn(ext_id, ids)
            elif suite == "all":
                self.assertEqual(ids[-5:], EXTENDED_IDS)

    def test_all_extended_sandboxes_registered_stage_open_and_cleanup_cleanly(self) -> None:
        for rel in EXTENDED_SANDBOX_FILES:
            key = rel.split("/", 1)[0]
            self.assertEqual(REGISTERED_SANDBOXES.get(key), rel)
            self.assertTrue((TEMPLATES / rel).is_file(), f"Missing sandbox template: {rel}")

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "qa-sandbox"
            keep = root / "keep_me.txt"
            root.mkdir(parents=True)
            keep.write_text("preserve", encoding="utf-8")

            with patch("qa.sandbox.subprocess.run") as opener:
                for path in sorted(SCENARIOS_DIR.glob("s09*.json")) + sorted(SCENARIOS_DIR.glob("s1[0-3]*.json")):
                    spec = load_scenario_file(path)
                    staged = stage_sandbox(spec["sandbox"], root)
                    self.assertIsNotNone(staged, f"Expected staged sandbox for {spec['id']}")
                    assert staged is not None
                    self.assertTrue(staged.path.is_file())
                    opener.reset_mock()
                    staged.open()
                    opener.assert_called_once_with(["open", staged.target], check=True)
                    if spec["id"] == "S09_multitask_2048_flower":
                        self.assertIn("?seed=2048&layout=split", staged.target)
                    staged.cleanup()
                    self.assertFalse(staged.path.exists(), f"Cleanup did not remove staged file for {spec['id']}")
            self.assertEqual(keep.read_text(encoding="utf-8"), "preserve")

    def test_extended_html_sandboxes_enforce_strict_offline_csp_and_expose_qa_state(self) -> None:
        external_url_re = re.compile(r"https?://", re.IGNORECASE)
        network_api_re = re.compile(r"\b(fetch\s*\(|XMLHttpRequest|WebSocket|sendBeacon)\b")

        for rel in EXTENDED_SANDBOX_FILES:
            html = (TEMPLATES / rel).read_text(encoding="utf-8")
            with self.subTest(sandbox=rel):
                self.assertIn('http-equiv="Content-Security-Policy"', html)
                self.assertIn("default-src 'none'", html)
                self.assertIsNone(external_url_re.search(html), f"External HTTP(S) URL found in {rel}")
                self.assertIsNone(network_api_re.search(html), f"Network API call found in {rel}")
                self.assertIn("window.getQAState", html)


if __name__ == "__main__":
    unittest.main()
