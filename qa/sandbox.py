"""Stage repository fixtures for a live, preflighted desktop QA session."""

from __future__ import annotations

import shutil
import subprocess
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Dict, Optional, Tuple
from urllib.parse import unquote, urlsplit, urlunsplit


TEMPLATES = Path(__file__).resolve().parent / "sandboxes"

REGISTERED_SANDBOXES: Dict[str, str] = {
    "2048": "2048/index.html",
    "mock_mail": "mock_mail/index.html",
    "video_scrub": "video_scrub/index.html",
    "textedit": "textedit/notes.txt",
    "web_piano": "web_piano/index.html",
    "expense_detective": "expense_detective/index.html",
    "calendar_tetris": "calendar_tetris/index.html",
    "procurement_guard": "procurement_guard/index.html",
}


def _child(root: Path, relative: Path) -> Path:
    """Refuse links even between scenarios. /tmp itself is a symlink on macOS."""
    if root.is_symlink() or relative.is_absolute() or ".." in relative.parts:
        raise ValueError(f"Unsafe sandbox path: {root / relative}")
    path = root
    for part in relative.parts:
        path = path / part
        if path.is_symlink():
            raise ValueError(f"Sandbox path contains a symlink: {path}")
    return path


@dataclass(frozen=True)
class StagedSandbox:
    path: Path
    target: str
    _root: Path
    _copies: Tuple[Path, ...]

    def open(self) -> None:
        """Open only after the caller owns the cleanup handle, even if LaunchServices fails."""
        # Keep the complete file URL (including any seed) as one argument for HTML.
        command = ["open", "-a", "TextEdit"] if self.path.suffix == ".txt" else ["open"]
        subprocess.run([*command, self.target], check=True)

    def cleanup(self) -> None:
        """Only remove staged files; never recursively delete a shared sandbox directory."""
        for relative in self._copies:
            _child(self._root, relative).unlink(missing_ok=True)


def stage_sandbox(sandbox: Dict[str, Any], sandbox_root: Path) -> Optional[StagedSandbox]:
    """Refresh local templates without starting a browser or editor."""
    kind = sandbox.get("type")
    if kind not in ("local_html", "local_video", "local_textedit"):
        return None

    text = kind == "local_textedit"
    source = Path(sandbox.get("source", "")).relative_to("qa/sandboxes")
    expected_entry = REGISTERED_SANDBOXES.get(source.parts[0]) if source.parts else None
    if len(source.parts) != 2 or source.name != ("notes.txt" if text else "index.html") or expected_entry != source.as_posix():
        raise ValueError(f"Expected a bundled sandbox entry point, got {source}")
    entry = _child(TEMPLATES, source)
    if not entry.is_file():
        raise FileNotFoundError(entry)

    root = sandbox_root.absolute()
    destination = Path("docs/notes.txt") if text else source
    path = _child(root, destination)
    target = str(path)
    if not text:
        # The CLI owns the destination. Only carry query/fragment (e.g. ?seed=2048) from the spec.
        url = urlsplit(sandbox.get("target_url", ""))
        if url.scheme not in ("", "file") or url.netloc or ".." in Path(unquote(url.path)).parts:
            raise ValueError("Sandbox target must be a local file URL without traversal")
        target = urlunsplit(urlsplit(path.as_uri())._replace(query=url.query, fragment=url.fragment))

    assets = [entry] if text else sorted(entry.parent.rglob("*"))
    copies = []
    for asset in assets:
        if asset.is_symlink():
            raise ValueError(f"Sandbox template contains a symlink: {asset}")
        relative = destination.parent / asset.relative_to(entry.parent)
        output = _child(root, relative)
        if asset.is_dir():
            output.mkdir(parents=True, exist_ok=True)
            continue
        if not asset.is_file():
            raise ValueError(f"Expected a regular sandbox file: {asset}")
        output.parent.mkdir(parents=True, exist_ok=True)
        # Replace the directory entry instead of truncating a potentially hard-linked file.
        with tempfile.TemporaryDirectory(dir=output.parent) as tmp:
            staged = Path(tmp) / asset.name
            shutil.copyfile(asset, staged)
            staged.replace(output)
        copies.append(relative)

    return StagedSandbox(path, target, root, tuple(copies))
