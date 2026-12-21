"""General macOS Accessibility (AX) UI introspection, menu-bar navigation, and hit testing.

Works across native AppKit/SwiftUI apps and Electron/Chromium apps (Teams, VS Code, Slack, Chrome)
by enabling `AXEnhancedUserInterface` / `AXManualAccessibility` on demand.
"""

from __future__ import annotations

import collections
import math
import re
import threading
import time
import unicodedata
from typing import Any

from . import safety

_ELECTRON_AX_TTL_S = 60.0
_electron_ax_lock = threading.Lock()
_electron_ax_ts: dict[int, float] = {}

_UI_CACHE_TTL_S = 60.0
_ui_cache_lock = threading.Lock()
# pid -> (monotonic_ts, {element_id: element_dict}, [element_dict, ...])
_ui_cache: dict[int, tuple[float, dict[int, dict[str, Any]], list[dict[str, Any]]]] = {}

_LABEL_ATTRS = ("AXTitle", "AXDescription", "AXPlaceholderValue", "AXValue", "AXHelp")

_PRIMARY_INTERACTIVE_ROLES = {
    "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXComboBox",
    "AXTextField", "AXTextArea", "AXSearchField", "AXLink", "AXMenuItem",
    "AXMenuButton", "AXTab", "AXSwitch", "AXSlider", "AXIncrementor",
    "AXDisclosureTriangle", "AXSegmentedControl",
}
_STRUCTURAL_INTERACTIVE_ROLES = {"AXTabGroup", "AXRow", "AXCell"}
_TEXT_ROLES = {"AXStaticText", "AXHeading"}
_INPUT_VALUE_ROLES = {
    "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXPopUpButton",
    "AXSlider", "AXIncrementor",
}
_TOGGLE_ROLES = {"AXCheckBox", "AXRadioButton", "AXSwitch", "AXTab"}

# macOS AXMenuItemCmdModifiers bitmask
_MOD_SHIFT = 1
_MOD_OPTION = 2
_MOD_CONTROL = 4
_MOD_NO_COMMAND = 8


def _clean_text(s: str, max_len: int = 120) -> str:
    s = re.sub(r"\s+", " ", s).strip()
    if len(s) > max_len:
        return s[: max_len - 1].rstrip() + "…"
    return s


def _norm(s: str) -> str:
    s = unicodedata.normalize("NFKC", s).casefold()
    return re.sub(r"\s+", " ", s).strip()


def _attr(as_mod, el, name: str) -> Any:
    try:
        err, val = as_mod.AXUIElementCopyAttributeValue(el, name, None)
        return val if err == 0 else None
    except Exception:  # noqa: BLE001 - AX nodes can disappear mid-walk
        return None


def _frame(as_mod, el, geo) -> tuple[int, int, int, int] | None:
    p = _attr(as_mod, el, "AXPosition")
    s = _attr(as_mod, el, "AXSize")
    if p is None or s is None:
        return None
    try:
        okp, pt = as_mod.AXValueGetValue(p, as_mod.kAXValueCGPointType, None)
        oks, sz = as_mod.AXValueGetValue(s, as_mod.kAXValueCGSizeType, None)
    except Exception:  # noqa: BLE001
        return None
    if not (okp and oks) or sz.width < 2 or sz.height < 2:
        return None
    if geo is not None:
        x0, y0 = geo.to_image(pt.x, pt.y)
        x1, y1 = geo.to_image(pt.x + sz.width, pt.y + sz.height)
    else:
        x0, y0 = round(pt.x), round(pt.y)
        x1, y1 = round(pt.x + sz.width), round(pt.y + sz.height)
    return int(x0), int(y0), int(x1), int(y1)


def _extract_label(as_mod, el, max_len: int = 120) -> str:
    for name in _LABEL_ATTRS:
        v = _attr(as_mod, el, name)
        if isinstance(v, str):
            cleaned = _clean_text(v, max_len=max_len)
            if cleaned:
                return cleaned
    return ""


def _extract_value(as_mod, el, role: str, label: str = "") -> str:
    if role not in _INPUT_VALUE_ROLES and role not in _TOGGLE_ROLES:
        return ""
    v = _attr(as_mod, el, "AXValue")
    if v is None:
        return ""
    if isinstance(v, bool):
        return "1" if v else "0"
    if isinstance(v, (int, float)):
        return str(int(v) if isinstance(v, float) and v.is_integer() else v)
    if isinstance(v, str):
        cleaned = _clean_text(v, max_len=60)
        return cleaned if cleaned != label else ""
    return ""


def _is_selected(as_mod, el, role: str) -> bool:
    sel = _attr(as_mod, el, "AXSelected")
    if isinstance(sel, bool) and sel:
        return True
    if role in _TOGGLE_ROLES:
        v = _attr(as_mod, el, "AXValue")
        if v is True or v == 1:
            return True
    return False


def _app_name(as_mod, app_el, pid: int) -> str:
    t = _attr(as_mod, app_el, "AXTitle")
    if isinstance(t, str) and t.strip():
        return t.strip()
    try:
        from AppKit import NSRunningApplication

        ra = NSRunningApplication.runningApplicationWithProcessIdentifier_(int(pid))
        if ra and ra.localizedName():
            return str(ra.localizedName())
    except Exception:  # noqa: BLE001
        pass
    return ""


# ----------------------------------------------------------------------------- Electron AX


def enable_electron_ax(pid: int) -> None:
    """Best-effort enable Electron/Chromium accessibility tree on `pid` (cached per PID)."""
    if not pid or pid <= 0:
        return
    import ApplicationServices as AS

    if not AS.AXIsProcessTrusted():
        return
    ipid = int(pid)
    now = time.monotonic()
    with _electron_ax_lock:
        ts = _electron_ax_ts.get(ipid)
        if ts is not None and (now - ts) < _ELECTRON_AX_TTL_S:
            return
    try:
        app = AS.AXUIElementCreateApplication(ipid)
        for attr_name in ("AXEnhancedUserInterface", "AXManualAccessibility"):
            try:
                AS.AXUIElementSetAttributeValue(app, attr_name, True)
            except Exception:  # noqa: BLE001 - native apps reject or ignore these attributes
                pass
    except Exception:  # noqa: BLE001
        return
    with _electron_ax_lock:
        _electron_ax_ts[ipid] = now


# ----------------------------------------------------------------------------- UI inspection


def _focused_info(as_mod, app_el, win_el, geo) -> dict[str, Any] | None:
    el = _attr(as_mod, app_el, "AXFocusedUIElement")
    if el is None and win_el is not None:
        el = _attr(as_mod, win_el, "AXFocusedUIElement")
    if el is None:
        return None
    role = str(_attr(as_mod, el, "AXRole") or "")
    label = _extract_label(as_mod, el)
    value = _extract_value(as_mod, el, role, label)
    box = _frame(as_mod, el, geo)
    if box is not None:
        fx = round((box[0] + box[2]) / 2)
        fy = round((box[1] + box[3]) / 2)
    else:
        fx, fy = None, None
    if not role and not label:
        return None
    return {"role": role, "label": label, "value": value, "x": fx, "y": fy}


def _matches_query(el: dict[str, Any], query: str) -> bool:
    q = _norm(query)
    if not q:
        return True
    hay = _norm(f"{el['role']} {el['label']} {el['value']}")
    if q in hay:
        return True
    tokens = q.split(" ")
    return len(tokens) > 1 and all(tok in hay for tok in tokens)


def _format_summary(app_name: str, win_title: str, focused: dict[str, Any] | None,
                    elements: list[dict[str, Any]]) -> str:
    win_part = win_title or app_name or "(untitled)"
    if app_name and win_title and app_name.casefold() not in win_title.casefold():
        win_part = f"{win_title} ({app_name})"
    if focused:
        flab = f' "{focused["label"]}"' if focused.get("label") else ""
        fpos = f' ({focused["x"]},{focused["y"]})' if focused.get("x") is not None else ""
        foc_part = f'{focused["role"]}{flab}{fpos}'
    else:
        foc_part = "none"
    lines = [f"Window: {win_part} | Focused: {foc_part}"]
    for el in elements:
        tags: list[str] = []
        if el.get("selected"):
            tags.append("selected")
        if el.get("focused"):
            tags.append("focused")
        if not el.get("enabled", True):
            tags.append("disabled")
        val = el.get("value", "")
        if val and el["role"] in _INPUT_VALUE_ROLES:
            tags.append(f'val="{val}"')
        tag_str = f" [{' '.join(tags)}]" if tags else ""
        lines.append(f'[#{el["id"]}] {el["role"]} "{el["label"]}" ({el["x"]},{el["y"]}){tag_str}')
    if not elements:
        lines.append("(no matching visible elements)")
    return "\n".join(lines)


def inspect_ui(pid: int, geo, *, max_elements: int = 80,
               region: list[float] | None = None,
               query: str | None = None) -> dict[str, Any]:
    """Walk the focused window's AX tree for `pid`, cache numbered elements, and return a compact summary."""
    import ApplicationServices as AS

    from . import telemetry

    if not AS.AXIsProcessTrusted():
        return {
            "ok": False,
            "code": "permission.accessibility",
            "error": "macOS Accessibility permission is not granted.",
            "app": "",
            "window_title": "",
            "focused": None,
            "elements": [],
            "text": "",
        }
    if not pid or pid <= 0:
        return {
            "ok": False,
            "code": "target.not_found",
            "error": "Invalid target application PID.",
            "app": "",
            "window_title": "",
            "focused": None,
            "elements": [],
            "text": "",
        }

    with telemetry.span("ui.inspect", pid=int(pid), query=query) as tm:
        enable_electron_ax(pid)
        app_el = AS.AXUIElementCreateApplication(int(pid))
        app_name = _app_name(AS, app_el, pid)

        win = _attr(AS, app_el, "AXFocusedWindow")
        if win is None:
            win = _attr(AS, app_el, "AXMainWindow")
        if win is None:
            wins = _attr(AS, app_el, "AXWindows") or []
            win = wins[0] if wins else None

        win_title = str(_attr(AS, win, "AXTitle") or "").strip() if win is not None else ""
        focused = _focused_info(AS, app_el, win, geo)

        if win is None:
            text = _format_summary(app_name, win_title, focused, [])
            with _ui_cache_lock:
                _ui_cache[int(pid)] = (time.monotonic(), {}, [])
            tm.update(nodes=0, elements=0)
            return {
                "ok": True,
                "app": app_name,
                "window_title": win_title,
                "focused": focused,
                "elements": [],
                "text": text,
            }

        reg_bounds: tuple[float, float, float, float] | None = None
        if region is not None and len(region) == 4:
            rx0, ry0, rx1, ry1 = (float(region[0]), float(region[1]),
                                  float(region[2]), float(region[3]))
            reg_bounds = (min(rx0, rx1), min(ry0, ry1), max(rx0, rx1), max(ry0, ry1))

        budget_s = 0.25
        max_nodes = 2000
        deadline = time.monotonic() + budget_s
        queue = collections.deque([win])
        seen = 0
        raw_items: list[tuple[int, int, dict[str, Any]]] = []  # (priority, area, item)

        while queue and seen < max_nodes and time.monotonic() < deadline:
            el = queue.popleft()
            seen += 1
            role = str(_attr(AS, el, "AXRole") or "")
            kids = _attr(AS, el, "AXChildren")
            if kids:
                queue.extend(kids)

            if role in _PRIMARY_INTERACTIVE_ROLES:
                prio = 0
            elif role in _STRUCTURAL_INTERACTIVE_ROLES:
                prio = 1
            elif role in _TEXT_ROLES:
                prio = 2
            else:
                continue

            box = _frame(AS, el, geo)
            if box is None:
                continue
            x0, y0, x1, y1 = box
            cx, cy = round((x0 + x1) / 2), round((y0 + y1) / 2)

            if geo is not None:
                if x1 <= 0 or y1 <= 0 or x0 >= geo.img_w or y0 >= geo.img_h:
                    continue
                if cx < 0 or cy < 0 or cx >= geo.img_w or cy >= geo.img_h:
                    continue
            if reg_bounds is not None:
                if not (reg_bounds[0] <= cx <= reg_bounds[2] and reg_bounds[1] <= cy <= reg_bounds[3]):
                    continue

            label = _extract_label(AS, el)
            value = _extract_value(AS, el, role, label)

            # Skip unlabeled non-input elements and overly verbose static text noise
            if not label:
                if role not in _INPUT_VALUE_ROLES:
                    continue
            elif role in _TEXT_ROLES and len(label) > 100:
                continue

            en_raw = _attr(AS, el, "AXEnabled")
            enabled = True if en_raw is None else bool(en_raw)
            selected = _is_selected(AS, el, role)
            is_foc = bool(_attr(AS, el, "AXFocused"))

            item: dict[str, Any] = {
                "id": 0,
                "role": role,
                "label": label,
                "value": value,
                "selected": selected,
                "focused": is_foc,
                "enabled": enabled,
                "x": cx,
                "y": cy,
                "bbox": [x0, y0, x1, y1],
            }
            if query and not _matches_query(item, query):
                continue

            area = max(1, (x1 - x0) * (y1 - y0))
            raw_items.append((prio, area, item))

        # Prioritize interactive controls over structural rows/static text, preferring smaller specific hits
        raw_items.sort(key=lambda t: (t[0], 0 if t[2]["label"] else 1, t[1]))

        deduped: list[dict[str, Any]] = []
        deduped_prios: list[int] = []
        for prio, _area, item in raw_items:
            ix, iy = item["x"], item["y"]
            ilab = _norm(item["label"])
            dup = False
            for k_prio, kept in zip(deduped_prios, deduped):
                if abs(ix - kept["x"]) <= 12 and abs(iy - kept["y"]) <= 12:
                    klab = _norm(kept["label"])
                    if ilab == klab or (prio == 2 and k_prio < 2 and (not ilab or ilab in klab)):
                        dup = True
                        break
            if not dup:
                deduped.append(item)
                deduped_prios.append(prio)

        selected_items = deduped[: max(0, int(max_elements))]
        selected_items.sort(key=lambda e: (round(e["y"] / 12), e["x"]))

        by_id: dict[int, dict[str, Any]] = {}
        for idx, item in enumerate(selected_items, start=1):
            item["id"] = idx
            by_id[idx] = item

        with _ui_cache_lock:
            _ui_cache[int(pid)] = (time.monotonic(), by_id, selected_items)

        text = _format_summary(app_name, win_title, focused, selected_items)
        tm.update(nodes=seen, elements=len(selected_items))
        return {
            "ok": True,
            "app": app_name,
            "window_title": win_title,
            "focused": focused,
            "elements": selected_items,
            "text": text,
        }


def get_cached_element(pid: int, element_id: int) -> dict[str, Any] | None:
    """Look up `element_id` from the most recent `inspect_ui` snapshot for `pid`."""
    if not pid or element_id <= 0:
        return None
    now = time.monotonic()
    with _ui_cache_lock:
        entry = _ui_cache.get(int(pid))
        if entry is None:
            return None
        ts, by_id, _ = entry
        if (now - ts) > _UI_CACHE_TTL_S:
            return None
        el = by_id.get(int(element_id))
        return dict(el) if el is not None else None


def _nearest_cached_element(pid: int, x: float, y: float, max_dist: float = 16.0) -> dict[str, Any] | None:
    now = time.monotonic()
    with _ui_cache_lock:
        entry = _ui_cache.get(int(pid))
        if entry is None:
            return None
        ts, _, items = entry
        if (now - ts) > _UI_CACHE_TTL_S or not items:
            return None
        best = None
        best_d = max_dist + 1e-6
        for el in items:
            d = math.hypot(el["x"] - x, el["y"] - y)
            if d <= best_d:
                best_d = d
                best = el
        if best is None:
            return None
        return {
            "role": best["role"],
            "label": best["label"],
            "value": best.get("value", ""),
            "x": int(best["x"]),
            "y": int(best["y"]),
        }


# ----------------------------------------------------------------------------- Hit testing


def element_at(pid: int, geo, x: float, y: float) -> dict[str, Any] | None:
    """Hit-test the AX element at picture coordinates `(x, y)` for `pid`."""
    import ApplicationServices as AS

    if not AS.AXIsProcessTrusted() or not pid or pid <= 0:
        return None

    enable_electron_ax(pid)
    sx, sy = geo.to_screen(x, y) if geo is not None else (float(x), float(y))
    app = AS.AXUIElementCreateApplication(int(pid))

    try:
        err, el = AS.AXUIElementCopyElementAtPosition(app, float(sx), float(sy), None)
    except Exception:  # noqa: BLE001
        err, el = -1, None

    if err == 0 and el is not None:
        cur = el
        leaf_info: dict[str, Any] | None = None
        for depth in range(4):  # leaf + up to 3 parent levels
            role = str(_attr(AS, cur, "AXRole") or "")
            label = _extract_label(AS, cur)
            value = _extract_value(AS, cur, role, label)
            box = _frame(AS, cur, geo)
            if box is not None:
                ex, ey = round((box[0] + box[2]) / 2), round((box[1] + box[3]) / 2)
            else:
                ex, ey = round(x), round(y)

            info = {"role": role, "label": label, "value": value, "x": int(ex), "y": int(ey)}
            if depth == 0:
                leaf_info = info
            if label:
                return info

            parent = _attr(AS, cur, "AXParent")
            if parent is None:
                break
            cur = parent

        cached = _nearest_cached_element(int(pid), x, y, max_dist=16.0)
        if cached is not None:
            return cached
        if leaf_info is not None and leaf_info["role"]:
            return leaf_info
        return None

    return _nearest_cached_element(int(pid), x, y, max_dist=16.0)


# ----------------------------------------------------------------------------- Menu bar


def _format_shortcut(cmd_char: Any, cmd_mods: Any) -> str:
    if not isinstance(cmd_char, str) or not cmd_char.strip():
        return ""
    ch = cmd_char.strip()
    if len(ch) == 1 and ch.isalpha():
        ch = ch.upper()
    try:
        mods = int(cmd_mods) if cmd_mods is not None else 0
    except (TypeError, ValueError):
        mods = 0
    parts: list[str] = []
    if mods & _MOD_CONTROL:
        parts.append("⌃")
    if mods & _MOD_OPTION:
        parts.append("⌥")
    if mods & _MOD_SHIFT:
        parts.append("⇧")
    if not (mods & _MOD_NO_COMMAND):
        parts.append("⌘")
    parts.append(ch)
    return "".join(parts)


def _menu_children(as_mod, container) -> list[Any]:
    """Return direct AXMenuItem children of a menu bar item or submenu item."""
    kids = _attr(as_mod, container, "AXChildren") or []
    for k in kids:
        if str(_attr(as_mod, k, "AXRole") or "") == "AXMenu":
            return list(_attr(as_mod, k, "AXChildren") or [])
    # Fallback for simplified trees whose children are menu items directly
    return [k for k in kids if str(_attr(as_mod, k, "AXRole") or "") == "AXMenuItem"]


def _is_apple_menu(title: str) -> bool:
    return title.strip() in ("", "Apple", "")


def list_menus(pid: int, *, max_items: int = 120) -> list[dict[str, Any]]:
    """List enabled menu-bar items (2 levels deep) for `pid` with formatted shortcuts."""
    import ApplicationServices as AS

    if not AS.AXIsProcessTrusted() or not pid or pid <= 0 or max_items <= 0:
        return []

    app = AS.AXUIElementCreateApplication(int(pid))
    menubar = _attr(AS, app, "AXMenuBar")
    if menubar is None:
        return []

    top_items = _attr(AS, menubar, "AXChildren") or []
    results: list[dict[str, Any]] = []

    for top in top_items:
        if len(results) >= max_items:
            break
        top_title = str(_attr(AS, top, "AXTitle") or "").strip()
        if _is_apple_menu(top_title):
            continue

        for l1 in _menu_children(AS, top):
            if len(results) >= max_items:
                break
            l1_title = str(_attr(AS, l1, "AXTitle") or "").strip()
            if not l1_title:
                continue
            l1_en = _attr(AS, l1, "AXEnabled")
            if l1_en is False:
                continue

            sub_items = _menu_children(AS, l1)
            if sub_items:
                for l2 in sub_items:
                    if len(results) >= max_items:
                        break
                    l2_title = str(_attr(AS, l2, "AXTitle") or "").strip()
                    if not l2_title:
                        continue
                    l2_en = _attr(AS, l2, "AXEnabled")
                    if l2_en is False:
                        continue
                    shortcut = _format_shortcut(
                        _attr(AS, l2, "AXMenuItemCmdChar"),
                        _attr(AS, l2, "AXMenuItemCmdModifiers"),
                    )
                    results.append({
                        "path": f"{top_title} > {l1_title} > {l2_title}",
                        "shortcut": shortcut,
                        "enabled": True,
                    })
            else:
                shortcut = _format_shortcut(
                    _attr(AS, l1, "AXMenuItemCmdChar"),
                    _attr(AS, l1, "AXMenuItemCmdModifiers"),
                )
                results.append({
                    "path": f"{top_title} > {l1_title}",
                    "shortcut": shortcut,
                    "enabled": True,
                })

    return results


def _clean_menu_seg(s: str) -> str:
    s = unicodedata.normalize("NFKC", s).strip()
    s = re.sub(r"(?:\.{3}|…)+$", "", s).strip()
    return s.casefold()


def _match_menu_segment(as_mod, items: list[Any], seg: str, *, skip_apple: bool = False) -> tuple[Any, str] | None:
    target = _clean_menu_seg(seg)
    if not target:
        return None
    titled: list[tuple[Any, str, str]] = []
    for it in items:
        raw_title = str(_attr(as_mod, it, "AXTitle") or "").strip()
        if not raw_title:
            continue
        if skip_apple and _is_apple_menu(raw_title) and target not in ("apple", ""):
            continue
        titled.append((it, raw_title, _clean_menu_seg(raw_title)))

    # 1. Exact segment match (case-insensitive, ignoring trailing ellipsis)
    for it, raw_title, norm_title in titled:
        if norm_title == target:
            return it, raw_title
    # 2. Substring fallback
    for it, raw_title, norm_title in titled:
        if target in norm_title:
            return it, raw_title
    return None


def click_menu(pid: int, path: str) -> dict[str, Any]:
    """Navigate `path` (e.g. 'File > New Window') in `pid`'s menu bar and invoke AXPress."""
    import ApplicationServices as AS

    if not AS.AXIsProcessTrusted():
        raise safety.Blocked(
            "permission.accessibility",
            "macOS Accessibility permission is not granted.",
        )
    if not pid or pid <= 0:
        raise safety.Blocked("target.not_found", f"Menu item {path!r} not found (invalid PID).")

    raw_path = (path or "").strip()
    sep = ">" if ">" in raw_path else "/"
    segments = [s.strip() for s in raw_path.split(sep) if s.strip()]
    if not segments:
        raise safety.Blocked("target.not_found", f"Invalid menu path {path!r}.")

    app = AS.AXUIElementCreateApplication(int(pid))
    menubar = _attr(AS, app, "AXMenuBar")
    if menubar is None:
        raise safety.Blocked("target.not_found", f"Menu bar not available for pid {pid}.")

    top_items = list(_attr(AS, menubar, "AXChildren") or [])
    hit = _match_menu_segment(AS, top_items, segments[0], skip_apple=True)
    if hit is None:
        raise safety.Blocked("target.not_found", f"Menu {segments[0]!r} not found in {path!r}.")

    cur, matched_title = hit
    matched_parts = [matched_title]

    for seg in segments[1:]:
        children = _menu_children(AS, cur)
        hit = _match_menu_segment(AS, children, seg)
        if hit is None:
            raise safety.Blocked("target.not_found", f"Menu item {path!r} not found (missing {seg!r}).")
        cur, matched_title = hit
        matched_parts.append(matched_title)

    matched_path = " > ".join(matched_parts)
    if _attr(AS, cur, "AXEnabled") is False:
        raise safety.Blocked("target.not_found", f"Menu item {matched_path!r} is disabled.")

    err = AS.AXUIElementPerformAction(cur, "AXPress")
    if err not in (0, None):
        raise safety.Blocked(
            "target.not_found",
            f"Failed to press menu item {matched_path!r} (AXError {err}).",
        )
    return {"ok": True, "path": matched_path}
