"""Offline tests for live-run fixture staging. Never launch the real desktop apps."""

import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from qa.sandbox import TEMPLATES, stage_sandbox


class SandboxTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name) / "sandbox with spaces"
        opener = patch("qa.sandbox.subprocess.run")
        self.run = opener.start()
        self.addCleanup(opener.stop)

    def test_stage_local_html_refreshes_sibling_assets_and_preserves_seed(self):
        sandbox = {
            "type": "local_html",
            "source": "qa/sandboxes/2048/index.html",
            "target_url": "file:///tmp/skydive-qa-sandbox/2048/index.html?seed=2048",
        }
        templates = self.root.parent / "templates"
        game = templates / "2048"
        (game / "assets").mkdir(parents=True)
        (game / "index.html").write_text("game", encoding="utf-8")
        (game / "assets" / "test.js").write_text("init()", encoding="utf-8")
        with patch("qa.sandbox.TEMPLATES", templates):
            staged = stage_sandbox(sandbox, self.root)
            self.run.assert_not_called()
            self.assertEqual(staged.path, self.root / "2048/index.html")
            script = self.root / "2048/assets/test.js"
            self.assertEqual(script.read_text(), "init()")
            script.write_text("edited", encoding="utf-8")
            staged = stage_sandbox(sandbox, self.root)
            self.assertEqual(script.read_text(), "init()")
            self.run.assert_not_called()
            staged.open()
            self.run.assert_called_once_with(["open", staged.path.as_uri() + "?seed=2048"], check=True)
            staged.cleanup()
            self.assertFalse(script.exists())
            self.assertFalse(staged.path.exists())

    def test_textedit_reset_and_cleanup_are_confined_to_notes(self):
        sandbox = {"type": "local_textedit", "source": "qa/sandboxes/textedit/notes.txt"}
        original = (TEMPLATES / "textedit/notes.txt").read_bytes()
        notes = self.root / "docs/notes.txt"
        staged = stage_sandbox(sandbox, self.root)
        self.run.assert_not_called()
        staged.open()
        self.run.assert_called_once_with(["open", "-a", "TextEdit", str(notes)], check=True)
        notes.write_text("edited", encoding="utf-8")
        keep = notes.with_name("keep.txt")
        keep.write_text("unrelated", encoding="utf-8")
        staged = stage_sandbox(sandbox, self.root)
        self.assertEqual(notes.read_bytes(), original)
        staged.cleanup()
        self.assertFalse(notes.exists())
        self.assertEqual(keep.read_text(), "unrelated")
        self.assertEqual((TEMPLATES / "textedit/notes.txt").read_bytes(), original)

    def test_non_file_scenarios_neither_create_paths_nor_open_apps(self):
        for config in ({}, {"type": "clean_desktop"}, {"type": "clean_desktop_with_canvases"}):
            self.assertIsNone(stage_sandbox(config, self.root))
        self.run.assert_not_called()
        self.assertFalse(self.root.exists())

    def test_failed_open_keeps_staged_copy_available_for_cleanup(self):
        config = {"type": "local_video", "source": "qa/sandboxes/video_scrub/index.html"}
        staged = stage_sandbox(config, self.root)
        self.run.side_effect = subprocess.CalledProcessError(1, ["open"])
        with self.assertRaises(subprocess.CalledProcessError):
            staged.open()
        self.assertTrue(staged.path.exists())
        staged.cleanup()
        self.assertFalse(staged.path.exists())

    def test_reject_traversal_remote_urls_and_staged_directory_symlinks(self):
        source = "qa/sandboxes/2048/index.html"
        for config in (
            {"source": "qa/sandboxes/../index.html"},
            {"source": source, "target_url": "https://example.invalid/index.html"},
            {"source": source, "target_url": "file:///tmp/%2e%2e/index.html"},
        ):
            with self.assertRaises(ValueError):
                stage_sandbox({"type": "local_html", **config}, self.root)
        self.root.mkdir()
        outside = self.root.parent / "outside"
        outside.mkdir()
        (self.root / "2048").symlink_to(outside, target_is_directory=True)
        with self.assertRaises(ValueError):
            stage_sandbox({"type": "local_html", "source": source}, self.root)
        self.assertFalse((outside / "index.html").exists())
        self.run.assert_not_called()
