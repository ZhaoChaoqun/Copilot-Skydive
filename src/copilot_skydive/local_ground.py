"""Zero-model fast path for grounding: Accessibility tree + Apple Vision OCR.

Most targets the agent names are labelled ("Send button", "address bar", 'result "Weather"').
If a label matches exactly one on-screen element we can click it in tens of milliseconds
instead of a multi-second vision-model call. Matching is deliberately conservative: only an
exact (normalized) label match that is unique wins; anything ambiguous falls through to the
vision model.
"""

from __future__ import annotations

import collections
import concurrent.futures
import re
import threading
import time
import unicodedata
from dataclasses import dataclass

from PIL import Image

_ROLE_WORDS = {
    "button": "AXButton", "link": "AXLink", "tab": "AXRadioButton", "checkbox": "AXCheckBox",
    "field": "AXTextField", "textbox": "AXTextField", "input": "AXTextField",
    "searchbox": "AXSearchField", "combobox": "AXComboBox",
    "menu": "AXMenuItem", "item": "AXMenuItem",
    "dropdown": "AXPopUpButton", "switcher": "AXPopUpButton",
    "icon": None, "label": None, "text": None, "option": None, "entry": None, "result": None,
}
_ROLE_FAMILIES: dict[str, set[str]] = {
    "AXButton": {"AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXTab"},
    "AXRadioButton": {"AXRadioButton", "AXTab", "AXCheckBox", "AXButton"},
    "AXCheckBox": {"AXCheckBox", "AXSwitch", "AXButton"},
    "AXTextField": {"AXTextField", "AXSearchField", "AXComboBox", "AXTextArea"},
    "AXSearchField": {"AXSearchField", "AXComboBox", "AXTextField", "AXTextArea"},
    "AXComboBox": {"AXComboBox", "AXSearchField", "AXTextField", "AXPopUpButton"},
    "AXPopUpButton": {"AXPopUpButton", "AXComboBox", "AXMenuButton", "AXButton"},
    "AXMenuItem": {"AXMenuItem", "AXMenuButton", "AXButton"},
    "AXLink": {"AXLink", "AXButton"},
}
_AX_INTERACTIVE_ROLES = {
    "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXComboBox",
    "AXTextField", "AXTextArea", "AXSearchField", "AXLink", "AXMenuItem",
    "AXMenuButton", "AXTab", "AXTabGroup", "AXSwitch", "AXDisclosureTriangle", "AXCell",
}
_AX_INPUT_ROLES = {"AXSearchField", "AXComboBox", "AXTextField", "AXTextArea"}
_SEARCH_KEYWORDS = ("search", "搜索", "查找", "find", "filter")
_ID_TARGET_RE = re.compile(r"^\[?#(\d+)\]?(?:\s+.*)?$")
_ID_ONLY_RE = re.compile(r"^\[?#\d+\]?$")
_STOP = {"the", "a", "an", "on", "in", "of", "at", "to", "with", "labeled", "labelled", "named",
         "titled", "called", "that", "says", "blue", "red", "green", "gray", "grey", "white",
         "black", "top", "bottom", "left", "right", "first", "second", "window", "dialog",
         "screen", "page", "toolbar", "sidebar", "panel", "bar", "area"}


@dataclass
class Candidate:
    label: str
    box: tuple[float, float, float, float]  # x0, y0, x1, y1 in picture pixels
    role: str  # AX role or "ocr"

    @property
    def center(self) -> tuple[int, int]:
        return round((self.box[0] + self.box[2]) / 2), round((self.box[1] + self.box[3]) / 2)


def _norm(s: str) -> str:
    s = unicodedata.normalize("NFKC", s).casefold()
    return re.sub(r"[\s\u200b…\.:：,，'\"“”‘’()（）\[\]]+", " ", s).strip()


_MONTHS = (r"jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|"
           r"aug(?:ust)?|sep(?:tember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?")


def key_text(target: str) -> tuple[str | None, str | None]:
    """('Send', 'AXButton') from 'blue "Send" button in compose window'. None if no usable label."""
    role = None
    low = target.casefold()
    for w, r in _ROLE_WORDS.items():
        if re.search(rf"\b{w}s?\b", low) and r:
            role = r
            break
    quoted = re.findall(r"[\"'“‘«]([^\"'”’»]{1,80})[\"'”’»]", target)
    if quoted:
        return _norm(quoted[0]), role
    # Calendar date descriptions like 'the December 21 date in the mini calendar on the left'
    if any(k in low for k in ("calendar", "date", "day", "日历", "号", "日")):
        if m := re.search(rf"(?:{_MONTHS})\s+([1-9]|[12]\d|3[01])\b|\bdate\s+([1-9]|[12]\d|3[01])\b|([1-9]|[12]\d|3[01])\s*[号日]", low):
            day = next(g for g in m.groups() if g)
            return day, role
        nums = re.findall(r"(?<![:\d])([1-9]|[12]\d|3[01])(?![:\d])", low)
        if len(nums) == 1:
            return nums[0], role
    words = [w for w in re.findall(r"[\w\-+&]+", target, flags=re.UNICODE)
             if w.casefold() not in _STOP and w.casefold() not in _ROLE_WORDS]
    if not words or len(words) > 4:
        return None, role  # descriptive, not a label -> let the vision model handle it
    return _norm(" ".join(words)), role


# ----------------------------------------------------------------------------- OCR

_ocr_lock = threading.Lock()
_ocr_pool = concurrent.futures.ThreadPoolExecutor(max_workers=1, thread_name_prefix="ocr-pre")
_ocr_frame_id: int | None = None
_ocr_frame_ref: Image.Image | None = None  # keep ref so id() is never reused while cached
_ocr_results: dict[bool, list[Candidate]] = {}  # fast -> candidates
_ocr_inflight: dict[tuple[int, bool], concurrent.futures.Future] = {}

_ax_lock = threading.Lock()
_ax_pool = concurrent.futures.ThreadPoolExecutor(max_workers=2, thread_name_prefix="ax-pre")
_AX_CACHE_TTL_S = 5.0
_ax_el_cache: tuple[int, object, float, list[Candidate]] | None = None  # (pid, stamp, ts, cands)
_ax_el_inflight: dict[int, tuple[object, concurrent.futures.Future]] = {}
_ax_cal_cache: tuple[int, object, float, tuple[str, int] | None] | None = None  # (pid, stamp, ts, res)
_ax_cal_inflight: dict[int, tuple[object, concurrent.futures.Future]] = {}


def _stamp_key(stamp: object) -> object:
    """Normalize desktop.frame_stamp() — None, int, or (seq, thumb_ndarray) — for cache matching."""
    if stamp is None or isinstance(stamp, (int, str, bytes)):
        return stamp
    if isinstance(stamp, tuple) and len(stamp) == 2:
        seq, thumb = stamp
        if thumb is not None and hasattr(thumb, "shape"):
            return ("thumb", thumb)
        return ("seq", seq)
    return stamp


def _stamps_match(k1: object, k2: object) -> bool:
    """Return True if two normalized stamp keys represent the same UI frame.
    For SCK thumbnails, tolerates minor ambient flicker (cursor blink, clock ticks: MAD < 1.5)
    while immediately missing on any real navigation, scroll, or dialog change."""
    if isinstance(k1, tuple) and len(k1) == 2 and k1[0] == "thumb":
        if not (isinstance(k2, tuple) and len(k2) == 2 and k2[0] == "thumb"):
            return False
        a1, a2 = k1[1], k2[1]
        if getattr(a1, "shape", None) != getattr(a2, "shape", None):
            return False
        try:
            import numpy as np
            return float(np.abs(a1.astype(np.int16) - a2.astype(np.int16)).mean()) < 1.5
        except Exception:  # noqa: BLE001
            return False
    return k1 == k2


def invalidate_ax_cache() -> None:
    """Drop speculative AX caches (called after UI-mutating actions)."""
    global _ax_el_cache, _ax_cal_cache
    with _ax_lock:
        _ax_el_cache = None
        _ax_cal_cache = None


def pre_ax_async(pid: int, geo, stamp: object, *, include_elements: bool = True,
                 include_calendar: bool = True) -> None:
    """Speculatively pre-walk Accessibility elements & structured calendar data off the hot path.
    Cached strictly by (pid, visual_frame) with a short TTL so stale UI state is never served."""
    if not pid or geo is None:
        return
    ipid = int(pid)
    skey = _stamp_key(stamp)
    now = time.perf_counter()

    def _run_el() -> list[Candidate]:
        global _ax_el_cache
        try:
            cands = ax_elements(ipid, geo)
        except Exception:  # noqa: BLE001
            cands = []
        with _ax_lock:
            _ax_el_cache = (ipid, skey, time.perf_counter(), cands)
            cur = _ax_el_inflight.get(ipid)
            if cur is not None and cur[0] is skey:
                _ax_el_inflight.pop(ipid, None)
        return cands

    def _run_cal() -> tuple[str, int] | None:
        global _ax_cal_cache
        try:
            res = ax_structured_calendar(ipid, geo)
        except Exception:  # noqa: BLE001
            res = None
        with _ax_lock:
            _ax_cal_cache = (ipid, skey, time.perf_counter(), res)
            cur = _ax_cal_inflight.get(ipid)
            if cur is not None and cur[0] is skey:
                _ax_cal_inflight.pop(ipid, None)
        return res

    with _ax_lock:
        if include_elements:
            fresh_el = (_ax_el_cache is not None and _ax_el_cache[0] == ipid
                        and _stamps_match(_ax_el_cache[1], skey)
                        and (now - _ax_el_cache[2]) < _AX_CACHE_TTL_S)
            cur_in = _ax_el_inflight.get(ipid)
            in_same = cur_in is not None and _stamps_match(cur_in[0], skey)
            if not fresh_el and not in_same:
                _ax_el_inflight[ipid] = (skey, _ax_pool.submit(_run_el))
        if include_calendar:
            fresh_cal = (_ax_cal_cache is not None and _ax_cal_cache[0] == ipid
                         and _stamps_match(_ax_cal_cache[1], skey)
                         and (now - _ax_cal_cache[2]) < _AX_CACHE_TTL_S)
            cur_in = _ax_cal_inflight.get(ipid)
            in_same = cur_in is not None and _stamps_match(cur_in[0], skey)
            if not fresh_cal and not in_same:
                _ax_cal_inflight[ipid] = (skey, _ax_pool.submit(_run_cal))


def _get_ax_elements(pid: int, geo, stamp: object) -> tuple[list[Candidate], bool]:
    """Return (candidates, cache_hit) for (pid, stamp), joining an in-flight prewarm if active."""
    global _ax_el_cache
    ipid = int(pid)
    skey = _stamp_key(stamp)
    now = time.perf_counter()
    fut = None
    with _ax_lock:
        if (_ax_el_cache is not None and _ax_el_cache[0] == ipid
                and _stamps_match(_ax_el_cache[1], skey)
                and (now - _ax_el_cache[2]) < _AX_CACHE_TTL_S):
            return _ax_el_cache[3], True
        cur_in = _ax_el_inflight.get(ipid)
        if cur_in is not None and _stamps_match(cur_in[0], skey):
            fut = cur_in[1]
    if fut is not None:
        return fut.result(), True
    cands = ax_elements(ipid, geo)
    with _ax_lock:
        _ax_el_cache = (ipid, skey, time.perf_counter(), cands)
    return cands, False


def _get_ax_calendar(pid: int, geo, stamp: object) -> tuple[tuple[str, int] | None, bool]:
    """Return (calendar_result, cache_hit) for (pid, stamp), joining an in-flight prewarm if active."""
    global _ax_cal_cache
    ipid = int(pid)
    skey = _stamp_key(stamp)
    now = time.perf_counter()
    fut = None
    with _ax_lock:
        if (_ax_cal_cache is not None and _ax_cal_cache[0] == ipid
                and _stamps_match(_ax_cal_cache[1], skey)
                and (now - _ax_cal_cache[2]) < _AX_CACHE_TTL_S):
            return _ax_cal_cache[3], True
        cur_in = _ax_cal_inflight.get(ipid)
        if cur_in is not None and _stamps_match(cur_in[0], skey):
            fut = cur_in[1]
    if fut is not None:
        return fut.result(), True
    res = ax_structured_calendar(ipid, geo)
    with _ax_lock:
        _ax_cal_cache = (ipid, skey, time.perf_counter(), res)
    return res, False


def ocr(im: Image.Image, fast: bool = False) -> list[Candidate]:
    """Apple Vision OCR directly from RGBA pixel bytes (zero PNG encode/decode overhead)."""
    import Quartz
    import Vision
    from Foundation import NSData

    rgba = im if im.mode == "RGBA" else im.convert("RGBA")
    w, h = rgba.size
    raw = rgba.tobytes()
    ns = NSData.dataWithBytes_length_(raw, len(raw))
    provider = Quartz.CGDataProviderCreateWithCFData(ns)
    cs = Quartz.CGColorSpaceCreateDeviceRGB()
    cg = Quartz.CGImageCreate(
        w, h, 8, 32, w * 4, cs,
        Quartz.kCGImageAlphaPremultipliedLast | Quartz.kCGBitmapByteOrderDefault,
        provider, None, False, Quartz.kCGRenderingIntentDefault,
    )
    req = Vision.VNRecognizeTextRequest.alloc().init()
    req.setRecognitionLevel_(Vision.VNRequestTextRecognitionLevelFast if fast
                             else Vision.VNRequestTextRecognitionLevelAccurate)
    req.setRecognitionLanguages_(["zh-Hans", "en-US"])
    req.setUsesLanguageCorrection_(False)
    handler = Vision.VNImageRequestHandler.alloc().initWithCGImage_options_(cg, None)
    ok, _ = handler.performRequests_error_([req], None)
    if not ok:
        return []
    out: list[Candidate] = []
    for obs in req.results() or []:
        top = obs.topCandidates_(1)
        if not top:
            continue
        bb = obs.boundingBox()  # normalized, origin bottom-left
        x0, y0 = bb.origin.x * w, (1 - bb.origin.y - bb.size.height) * h
        out.append(Candidate(str(top[0].string()), (x0, y0, x0 + bb.size.width * w,
                                                     y0 + bb.size.height * h), "ocr"))
    return out


def _store_cache(im: Image.Image, fast: bool, cands: list[Candidate]) -> None:
    global _ocr_frame_id, _ocr_frame_ref
    fid = id(im)
    with _ocr_lock:
        if _ocr_frame_id != fid:
            _ocr_frame_id = fid
            _ocr_frame_ref = im
            _ocr_results.clear()
        _ocr_results[fast] = cands
        _ocr_inflight.pop((fid, fast), None)


def ocr_cached(im: Image.Image, fast: bool = False) -> list[Candidate]:
    """Return cached OCR for `im` (waiting on an in-flight speculative pre-OCR if running)."""
    fid = id(im)
    fut = None
    with _ocr_lock:
        if _ocr_frame_id == fid and fast in _ocr_results:
            return _ocr_results[fast]
        fut = _ocr_inflight.get((fid, fast))
    if fut is not None:
        try:
            return fut.result(timeout=5.0)
        except Exception:  # noqa: BLE001
            pass
    cands = ocr(im, fast=fast)
    _store_cache(im, fast, cands)
    return cands


def has_cached_ocr(im: Image.Image, fast: bool = False) -> bool:
    fid = id(im)
    with _ocr_lock:
        return (_ocr_frame_id == fid and fast in _ocr_results) or (fid, fast) in _ocr_inflight


def pre_ocr_async(im: Image.Image | None) -> None:
    """Speculatively run accurate OCR on `im` in a background worker while waiting for the LLM."""
    if im is None:
        return
    fid = id(im)
    with _ocr_lock:
        if (_ocr_frame_id == fid and False in _ocr_results) or (fid, False) in _ocr_inflight:
            return

        def _work() -> list[Candidate]:
            res = ocr(im, fast=False)
            _store_cache(im, False, res)
            return res

        _ocr_inflight[(fid, False)] = _ocr_pool.submit(_work)


# ----------------------------------------------------------------------------- AX tree

_AX_LABEL_ATTRS = ("AXTitle", "AXDescription", "AXPlaceholderValue", "AXValue", "AXHelp")
_AX_SKIP_ROLES = {"AXGroup", "AXScrollArea", "AXSplitGroup", "AXLayoutArea", "AXUnknown",
                  "AXTable", "AXRow", "AXColumn", "AXOutline"}


def ax_elements(pid: int, geo, budget_s: float = 0.09, max_nodes: int = 800) -> list[Candidate]:
    """Labelled elements of the app's focused window, in picture pixels. [] without permission."""
    import ApplicationServices as AS

    from . import ui_tree

    if not AS.AXIsProcessTrusted() or not pid:
        return []
    ui_tree.enable_electron_ax(pid)

    def attr(el, name):
        err, val = AS.AXUIElementCopyAttributeValue(el, name, None)
        return val if err == 0 else None

    def frame(el):
        p, s = attr(el, "AXPosition"), attr(el, "AXSize")
        if p is None or s is None:
            return None
        okp, pt = AS.AXValueGetValue(p, AS.kAXValueCGPointType, None)
        oks, sz = AS.AXValueGetValue(s, AS.kAXValueCGSizeType, None)
        if not (okp and oks) or sz.width < 2 or sz.height < 2:
            return None
        x0, y0 = geo.to_image(pt.x, pt.y)
        x1, y1 = geo.to_image(pt.x + sz.width, pt.y + sz.height)
        if x1 < 0 or y1 < 0 or x0 > geo.img_w or y0 > geo.img_h:
            return None
        return (x0, y0, x1, y1)

    app = AS.AXUIElementCreateApplication(pid)
    # Always BFS the focused window first; scanning AXMenuBar first (LIFO) burns the budget on
    # hidden menu subtrees before reaching any in-window controls in Electron/Chromium apps.
    win = attr(app, "AXFocusedWindow")
    if win is None:
        win = attr(app, "AXMainWindow")
    if win is None:
        wins = attr(app, "AXWindows") or []
        win = wins[0] if wins else None
    menu = attr(app, "AXMenuBar")
    roots = [r for r in (win, menu) if r is not None]
    out: list[Candidate] = []
    deadline = time.monotonic() + budget_s
    seen = 0
    for root in roots:
        queue = collections.deque([root])
        while queue and seen < max_nodes and time.monotonic() < deadline:
            el = queue.popleft()
            seen += 1
            role = str(attr(el, "AXRole") or "")
            if role not in _AX_SKIP_ROLES:
                for a in _AX_LABEL_ATTRS:
                    v = attr(el, a)
                    if isinstance(v, str) and v.strip() and len(v) <= 120:
                        if (box := frame(el)) is not None:
                            out.append(Candidate(v.strip(), box, role))
                        break
            kids = attr(el, "AXChildren")
            if kids:
                queue.extend(kids)
    return out


# ----------------------------------------------------------------------------- match

_DAY_NUM_RE = re.compile(r"^(?:[1-9]|[12]\d|3[01])$")
_AX_CAL_DAY_RE = re.compile(
    r"^(?P<d1>[1-9]|[12]\d|3[01])(?!\d)\s+(?:\d{1,2}\s*月|" + _MONTHS + r")(?:\s+\d{4})?(?:\s+.*)?$"
    r"|^(?:.*?\s)?(?:\d{4}\s*年\s*)?\d{1,2}\s*月\s*(?P<d2>[1-9]|[12]\d|3[01])(?!\d)(?:\s*日)?(?:\s+.*)?$"
    r"|^(?:.*?\s)?(?:" + _MONTHS + r")\s+(?P<d3>[1-9]|[12]\d|3[01])(?!\d)(?:\s+\d{4})?(?:\s+.*)?$",
    re.IGNORECASE,
)


def _is_calendar_day_label(lab: str, day: str) -> bool:
    """True when normalized AX label `lab` represents calendar date button for `day` (1..31)."""
    if len(lab) > 60 or re.search(r"\d{1,2}\s*:\s*\d{2}", lab):
        return False
    m = _AX_CAL_DAY_RE.match(lab)
    if not m:
        return False
    matched = next((g for g in m.groups() if g), None)
    return matched == day


def _label_matches(label: str, key: str) -> bool:
    """Exact normalized match, tolerating up to 2 short leading/trailing tokens that OCR reads
    from adjacent icons ('f3 Pull requests', '• Issues', 'Projects •>'), plus calendar date button
    AX labels like '21, 12 月, 2026' matching day key '21'."""
    lab = _norm(label)
    if lab == key:
        return True
    if _DAY_NUM_RE.match(key) and _is_calendar_day_label(lab, key):
        return True
    toks, ktoks = lab.split(" "), key.split(" ")
    n = len(ktoks)
    for i in range(0, min(3, len(toks) - n + 1)):
        rest = toks[:i] + toks[i + n:]
        if toks[i:i + n] == ktoks and len(rest) <= 2 and all(len(t) <= 2 for t in rest):
            return True
    return False


def _filter_role_pref(cands: list[Candidate], role: str | None) -> list[Candidate]:
    if not role or not cands:
        return cands
    exact = [c for c in cands if c.role == role]
    if exact:
        return exact
    fam = _ROLE_FAMILIES.get(role)
    if fam:
        compat = [c for c in cands if c.role in fam]
        if compat:
            return compat
    interactive = [c for c in cands if c.role in _AX_INTERACTIVE_ROLES]
    return interactive or cands


def _dedupe_candidates(cands: list[Candidate]) -> list[Candidate]:
    uniq: list[Candidate] = []
    for c in cands:
        cx, cy = c.center
        if not any(abs(cx - u.center[0]) < 12 and abs(cy - u.center[1]) < 12 for u in uniq):
            uniq.append(c)
    return uniq


def _disambiguate_spatial(target: str, uniq: list[Candidate],
                          img_size: tuple[int, int] | None) -> Candidate | None:
    if len(uniq) == 1:
        return uniq[0]
    if len(uniq) > 1 and img_size is not None:
        # Spatial disambiguation when target names a side/quadrant ('left', 'mini calendar', 'top', ...)
        w, h = img_size
        low = target.casefold()
        filt = list(uniq)
        if re.search(r"\b(left|sidebar|mini[- ]?calendar|rail)\b|左侧|左边|侧边栏", low):
            narrowed = [c for c in filt if c.center[0] < w * 0.40]
            if narrowed:
                filt = narrowed
        elif re.search(r"\bright\b|右侧|右边", low):
            narrowed = [c for c in filt if c.center[0] > w * 0.60]
            if narrowed:
                filt = narrowed
        if re.search(r"\b(top|header|toolbar)\b|顶部|上方|工具栏", low):
            narrowed = [c for c in filt if c.center[1] < h * 0.45]
            if narrowed:
                filt = narrowed
            if len(filt) > 1:
                tighter = [c for c in filt if c.center[1] < h * 0.20]
                if len(tighter) == 1:
                    return tighter[0]
        elif re.search(r"\b(bottom|footer)\b|底部|下方", low):
            narrowed = [c for c in filt if c.center[1] > h * 0.55]
            if narrowed:
                filt = narrowed
        if len(filt) == 1:
            return filt[0]
    return None


def _is_search_intent(target: str) -> bool:
    _, role = key_text(target)
    if role is not None and role not in _AX_INPUT_ROLES:
        return False
    quoted = re.findall(r"[\"'“‘«]([^\"'”’»]{1,80})[\"'”’»]", target)
    if quoted:
        qnorm = _norm(quoted[0])
        return qnorm in ("search", "search bar", "search box", "find", "搜索", "搜索框", "搜索栏", "查找")
    if re.search(r"\b(result|results|menu|link|tab)\b|结果|菜单", target, re.IGNORECASE):
        if not re.search(r"\b(bar|box|field|input)\b|框|栏", target, re.IGNORECASE):
            return False
    return bool(re.search(r"\bsearch\b|搜索|查找", target, re.IGNORECASE))


def _is_ascii_key(s: str) -> bool:
    return all(ord(ch) < 128 for ch in s)


def _token_prefix_match(lab: str, key: str) -> int:
    """Return 2 for clean prefix match, 1 for clean token/substring match, 0 for no match."""
    if not key or len(key) < 2:
        return 0
    if _is_ascii_key(key):
        if lab == key or re.match(rf"^{re.escape(key)}(?![a-z0-9])", lab):
            return 2
        if re.search(rf"(?<![a-z0-9]){re.escape(key)}(?![a-z0-9])", lab):
            return 1
        return 0
    if lab.startswith(key):
        return 2
    if key in lab:
        return 1
    return 0


def _ax_fuzzy_match(target: str, candidates: list[Candidate],
                    img_size: tuple[int, int] | None = None) -> Candidate | None:
    """Safe AX-only fuzzy/placeholder/token matching when exact label matching misses.
    Honors role hints and spatial hints, and returns None whenever matches remain ambiguous."""
    ax_cands = [c for c in candidates if c.role in _AX_INTERACTIVE_ROLES]
    if not ax_cands:
        return None
    key, role = key_text(target)

    # If exact label matching already found multiple ambiguous candidates, do not let
    # fuzzy matching arbitrarily cherry-pick one of them.
    if key:
        exact = _dedupe_candidates(_filter_role_pref(
            [c for c in candidates if _label_matches(c.label, key)], role
        ))
        if len(exact) > 1:
            return None

    # 1. Search / input intent (e.g. "搜索", "search bar", "搜索框") -> AXComboBox/AXTextField/AXSearchField
    if _is_search_intent(target):
        inputs = [c for c in ax_cands if c.role in _AX_INPUT_ROLES]
        if inputs:
            matched_inputs = [
                c for c in inputs
                if c.role == "AXSearchField"
                or any(kw in _norm(c.label) for kw in _SEARCH_KEYWORDS)
            ]
            if matched_inputs:
                hit = _disambiguate_spatial(target, _dedupe_candidates(matched_inputs), img_size)
                if hit is not None:
                    return hit

    if not key:
        return None

    # Strip trailing Chinese UI role nouns when unquoted (e.g. "搜索框" -> "搜索", "聊天按钮" -> "聊天")
    core_key = re.sub(r"(?:输入框|搜索框|搜索栏|文本框|按钮|图标|标签|菜单|栏|框)$", "", key).strip() or key

    # 2. Calendar date button matching (e.g. "23" -> "23, 12 月, 2026" on AXButton/AXCell)
    if _DAY_NUM_RE.match(core_key):
        cal_hits = [
            c for c in ax_cands
            if c.role in ("AXButton", "AXCell")
            and (_label_matches(c.label, core_key) or _is_calendar_day_label(_norm(c.label), core_key))
        ]
        if cal_hits:
            hit = _disambiguate_spatial(target, _dedupe_candidates(cal_hits), img_size)
            if hit is not None:
                return hit

    # 3. Clean prefix / token match on interactive AX labels (e.g. "搜索" -> "搜索或询问 Copilot (⌘ E)")
    prefix_hits: list[Candidate] = []
    token_hits: list[Candidate] = []
    for c in ax_cands:
        score = _token_prefix_match(_norm(c.label), core_key)
        if score == 2:
            prefix_hits.append(c)
        elif score == 1:
            token_hits.append(c)

    for bucket in (prefix_hits, token_hits):
        if not bucket:
            continue
        preferred = _filter_role_pref(bucket, role)
        hit = _disambiguate_spatial(target, _dedupe_candidates(preferred), img_size)
        if hit is not None:
            return hit
        # Prefix bucket had multiple ambiguous candidates -> do not guess from weaker token bucket
        return None

    return None


def match(target: str, candidates: list[Candidate],
          img_size: tuple[int, int] | None = None) -> Candidate | None:
    key, role = key_text(target)
    if not key:
        return None
    exact = [c for c in candidates if _label_matches(c.label, key)]
    exact = _filter_role_pref(exact, role)
    uniq = _dedupe_candidates(exact)
    return _disambiguate_spatial(target, uniq, img_size)


last_box: tuple[float, float, float, float] | None = None


def locate(im: Image.Image, target: str, geo=None, pid: int = 0) -> tuple[tuple[int, int], str] | None:
    """Fast path. Returns ((x, y), source) or None to fall back to a vision model."""
    global last_box
    import time as _t

    from . import desktop, telemetry, ui_tree

    last_box = None
    stripped = (target or "").strip()
    if m := _ID_TARGET_RE.match(stripped):
        el_id = int(m.group(1))
        el = ui_tree.get_cached_element(pid, el_id) if pid else None
        if el is not None:
            xy = (int(el["x"]), int(el["y"]))
            box = el.get("bbox") or el.get("box")
            if box is not None and len(box) == 4:
                last_box = tuple(float(v) for v in box)
            telemetry.event("ground.local", ms=0, ok=True, hit="ax:id", key=f"#{el_id}",
                            target=target)
            return xy, "ax:id"
        if _ID_ONLY_RE.match(stripped):
            telemetry.event("ground.local", ms=0, ok=True, hit=None, reason="id_miss",
                            key=f"#{el_id}", target=target)
            return None

    key = key_text(target)[0]
    search_intent = _is_search_intent(target)
    if key is None and not search_intent:
        telemetry.event("ground.local", ms=0, ok=True, hit=None, reason="descriptive", target=target)
        return None
    t0 = _t.perf_counter()
    ax_ms = ocr_ms = None
    n_ax = n_ocr = 0
    hit: tuple[tuple[int, int], str] | None = None

    hi = desktop.last_ocr_image
    use_hi = geo is not None and hi is not None and hi[1] == geo
    ocr_src = hi[0] if use_hi else im
    scale_k = (1 / geo.scale) if use_hi else 1.0

    def _map(cands: list[Candidate]) -> list[Candidate]:
        if scale_k == 1.0:
            return cands
        return [Candidate(c.label, tuple(v * scale_k for v in c.box), c.role) for c in cands]

    # 0. Zero-cost cache check: if speculative pre-OCR already finished for this frame, check it first!
    if key is not None:
        with _ocr_lock:
            cached_acc = _ocr_results.get(False) if _ocr_frame_id == id(ocr_src) else None
        if cached_acc is not None:
            cand = _map(cached_acc)
            n_ocr = len(cand)
            ocr_ms = 0.0
            if (c := match(target, cand, im.size)) is not None:
                hit = (c.center, "ocr:cached")
                last_box = tuple(float(v) for v in c.box)

    # 1. Accessibility tree (reuses speculative pre-walk cache if frame_stamp unchanged -> ~0 ms)
    if hit is None and geo is not None and pid:
        t_ax = _t.perf_counter()
        try:
            cands, ax_cached = _get_ax_elements(pid, geo, desktop.frame_stamp())
            n_ax = len(cands)
            if (c := match(target, cands, im.size)) is not None:
                hit = (c.center, f"ax:cached:{c.role}" if ax_cached else f"ax:{c.role}")
                last_box = tuple(float(v) for v in c.box)
            elif (c := _ax_fuzzy_match(target, cands, im.size)) is not None:
                hit = (c.center, f"ax:cached:fuzzy:{c.role}" if ax_cached else f"ax:fuzzy:{c.role}")
                last_box = tuple(float(v) for v in c.box)
        except Exception:  # noqa: BLE001 - AX is best-effort; never block the fallback
            pass
        ax_ms = round((_t.perf_counter() - t_ax) * 1000, 1)

    # 2. Vision OCR: always use Accurate (usually already warm via speculative pre_ocr_async -> 0 ms)
    #    so small duplicate labels (e.g. "18" in mini-calendar + "18" on timeline) are never missed.
    if hit is None and key is not None:
        t1 = _t.perf_counter()
        acc_cand = _map(ocr_cached(ocr_src, fast=False))
        n_ocr = len(acc_cand)
        if (c := match(target, acc_cand, im.size)) is not None:
            hit = (c.center, "ocr")
            last_box = tuple(float(v) for v in c.box)
        ocr_ms = round((_t.perf_counter() - t1) * 1000, 1)

    telemetry.event("ground.local", ms=round((_t.perf_counter() - t0) * 1000, 1), ok=True,
                    hit=hit[1] if hit else None, key=key, ax_ms=ax_ms, ax_nodes=n_ax,
                    ocr_ms=ocr_ms, ocr_boxes=n_ocr, target=target)
    return hit


def prewarm() -> None:
    """First Vision text request loads models (~10+ s). Call once at app start, off the hot path."""
    ocr(Image.new("RGB", (64, 32), "white"), fast=True)
    ocr(Image.new("RGB", (64, 32), "white"))


def _ocr_region_cands(im: Image.Image, geo=None, region: list[float] | None = None) -> list[Candidate]:
    """Return sorted OCR candidates in picture pixels for `region`, reusing cached full-frame OCR
    when available or cropping before Vision OCR otherwise."""
    from . import desktop

    hi = desktop.last_ocr_image
    use_hi = geo is not None and hi is not None and hi[1] == geo
    src = hi[0] if use_hi else im
    scale_k = (1 / geo.scale) if use_hi else 1.0

    # If full-frame accurate OCR is already cached or running in background, reuse it!
    if has_cached_ocr(src, fast=False):
        raw = ocr_cached(src, fast=False)
        cands = ([Candidate(c.label, tuple(v * scale_k for v in c.box), c.role) for c in raw]
                 if scale_k != 1.0 else list(raw))
        if region:
            x, y, w, h = region
            cands = [c for c in cands if x <= c.center[0] <= x + w and y <= c.center[1] <= y + h]
    elif region:
        x, y, w, h = region
        sx0 = max(0, int(round(x / scale_k)))
        sy0 = max(0, int(round(y / scale_k)))
        sx1 = min(src.width, int(round((x + w) / scale_k)))
        sy1 = min(src.height, int(round((y + h) / scale_k)))
        if sx1 - sx0 >= 16 and sy1 - sy0 >= 16 and (sx1 - sx0) * (sy1 - sy0) < 0.85 * src.width * src.height:
            cropped = src.crop((sx0, sy0, sx1, sy1))
            raw = ocr(cropped, fast=False)
            cands = [Candidate(c.label, ((c.box[0] + sx0) * scale_k, (c.box[1] + sy0) * scale_k,
                                         (c.box[2] + sx0) * scale_k, (c.box[3] + sy0) * scale_k), c.role)
                     for c in raw]
        else:
            raw = ocr_cached(src, fast=False)
            cands = ([Candidate(c.label, tuple(v * scale_k for v in c.box), c.role) for c in raw]
                     if scale_k != 1.0 else list(raw))
            cands = [c for c in cands if x <= c.center[0] <= x + w and y <= c.center[1] <= y + h]
    else:
        raw = ocr_cached(src, fast=False)
        cands = ([Candidate(c.label, tuple(v * scale_k for v in c.box), c.role) for c in raw]
                 if scale_k != 1.0 else list(raw))

    cands.sort(key=lambda c: (round(c.box[1] / 8), c.box[0]))
    return cands


def _default_region(geo) -> list[float] | None:
    from . import desktop

    if geo is None:
        return None
    b = desktop.frontmost_app().get("bounds")
    if not b:
        return None
    x0, y0 = geo.to_image(b[0], b[1])
    x1, y1 = geo.to_image(b[0] + b[2], b[1] + b[3])
    return [x0, y0, x1 - x0, y1 - y0]


_TIME_RANGE_RE = re.compile(
    r"(?<!\d)(?P<h1>\d{1,2}):(?P<m1>\d{2})\s*(?P<ap1>[AP]M)?\s*(?:到|至|-|–|—|to)\s*"
    r"(?P<h2>\d{1,2}):(?P<m2>\d{2})\s*(?P<ap2>[AP]M)?",
    re.IGNORECASE,
)
_ALL_DAY_RE = re.compile(r"全天事件|全天|all[- ]?day(?:\s+event)?", re.IGNORECASE)
_SLOT_NOISE_RE = re.compile(
    r"(?:\d+\s*个活动|\d+\s*个免费活动|\b\d+\s+(?:free\s+)?events?\b|time\s*slot|空闲时段)",
    re.IGNORECASE,
)
_CAL_VIEW_RE = re.compile(r"更改日历视图|日历视图|calendar\s+view", re.IGNORECASE)
_CAL_STATUS_RE = re.compile(
    r"(?:加载\s*\d+\s*个事件|loaded\s+\d+\s+events?|\d+\s+events?\s+loaded|no\s+events?\s+loaded)",
    re.IGNORECASE,
)
_CAL_DATE_RE = re.compile(
    r"(?:选定日期|跳转到特定日期|selected\s+date|jump\s+to\s+(?:a\s+)?specific\s+date)",
    re.IGNORECASE,
)


def _event_sort_key(text: str) -> tuple[int, int, int, str]:
    """Order all-day events first, then chronological by start time (24h)."""
    if _ALL_DAY_RE.search(text) and not _TIME_RANGE_RE.search(text):
        return (0, 0, 0, text)
    m = _TIME_RANGE_RE.search(text)
    if m:
        h = int(m.group("h1"))
        mi = int(m.group("m1"))
        ap = (m.group("ap1") or "").upper()
        if ap == "PM" and h < 12:
            h += 12
        elif ap == "AM" and h == 12:
            h = 0
        return (1, h, mi, text)
    return (2, 99, 99, text)


def ax_structured_calendar(pid: int, geo=None, budget_s: float = 0.28,
                           max_nodes: int = 1500) -> tuple[str, int] | None:
    """Fast BFS extraction of structured calendar metadata & events from macOS Accessibility tree.

    Works on Microsoft Teams, Outlook, Apple Calendar, and web calendars that expose rich ARIA
    event labels (including off-screen & all-day events with exact start-end times, organizers,
    and canceled flags). Returns (formatted_text, n_events) or None if not a calendar view.
    """
    import ApplicationServices as AS

    from . import ui_tree

    if not AS.AXIsProcessTrusted() or not pid:
        return None
    ui_tree.enable_electron_ax(pid)

    def attr(el, name):
        err, val = AS.AXUIElementCopyAttributeValue(el, name, None)
        return val if err == 0 else None

    def center_tag(el) -> str:
        if geo is None:
            return ""
        p, s = attr(el, "AXPosition"), attr(el, "AXSize")
        if p is None or s is None:
            return ""
        okp, pt = AS.AXValueGetValue(p, AS.kAXValueCGPointType, None)
        oks, sz = AS.AXValueGetValue(s, AS.kAXValueCGSizeType, None)
        if not (okp and oks) or sz.width < 2 or sz.height < 2:
            return ""
        x0, y0 = geo.to_image(pt.x, pt.y)
        x1, y1 = geo.to_image(pt.x + sz.width, pt.y + sz.height)
        if x1 < 0 or y1 < 0 or x0 > geo.img_w or y0 > geo.img_h:
            return "[offscreen] "
        return f"[{round((x0 + x1) / 2)},{round((y0 + y1) / 2)}] "

    app = AS.AXUIElementCreateApplication(pid)
    root = attr(app, "AXFocusedWindow")
    if root is None:
        wins = attr(app, "AXWindows") or []
        root = wins[0] if wins else None
    if root is None:
        return None

    t0 = time.perf_counter()
    deadline = t0 + budget_s
    q = collections.deque([root])
    seen = 0
    view_info: list[str] = []
    date_info: list[str] = []
    status_info: list[str] = []
    events: list[tuple[str, str]] = []  # (label, pos_tag)
    seen_labels: set[str] = set()

    while q and seen < max_nodes and time.perf_counter() < deadline:
        el = q.popleft()
        seen += 1
        role = str(attr(el, "AXRole") or "")
        if role in ("AXButton", "AXPopUpButton", "AXStaticText", "AXCell", "AXGroup"):
            label = None
            for a in ("AXTitle", "AXDescription", "AXValue"):
                v = attr(el, a)
                if isinstance(v, str) and v.strip():
                    label = v.strip()
                    break
            if label and label not in seen_labels:
                if role == "AXPopUpButton" and _CAL_VIEW_RE.search(label):
                    seen_labels.add(label)
                    view_info.append(f"{center_tag(el)}{label}")
                elif _CAL_STATUS_RE.search(label):
                    seen_labels.add(label)
                    status_info.append(label)
                elif role in ("AXButton", "AXStaticText") and _CAL_DATE_RE.search(label):
                    seen_labels.add(label)
                    date_info.append(label)
                elif role in ("AXButton", "AXCell") and 12 <= len(label) <= 600:
                    has_time = bool(_TIME_RANGE_RE.search(label))
                    has_allday = bool(_ALL_DAY_RE.search(label)) and len(label) >= 14
                    if (has_time or has_allday) and not _SLOT_NOISE_RE.search(label):
                        seen_labels.add(label)
                        events.append((label, center_tag(el)))
        kids = attr(el, "AXChildren")
        if kids:
            q.extend(kids)

    # Only take the fast structured path when this is clearly a calendar view with loaded metadata/events.
    if not events and not status_info and not (view_info and date_info):
        return None
    if not events and not status_info and view_info and date_info and budget_s > 0.2:
        # Calendar might still be hydrating right after clicking a date; brief single retry.
        time.sleep(0.15)
        return ax_structured_calendar(pid, geo, budget_s=0.18, max_nodes=max_nodes)

    events.sort(key=lambda pair: _event_sort_key(pair[0]))
    elapsed_ms = round((time.perf_counter() - t0) * 1000, 1)
    lines = ["=== Structured Accessibility Calendar Data (complete loaded view) ==="]
    for v in view_info[:2]:
        lines.append(f"[view] {v}")
    for d in date_info[:3]:
        lines.append(f"[date] {d}")
    for st in status_info[:2]:
        lines.append(f"[status] {st}")
    lines.append(f"[events] ({len(events)} items):")
    for label, pos in events:
        lines.append(f"- {pos}{label}")
    if not events:
        lines.append("- (no events loaded for this date/view)")
    lines.append(
        f"(complete structured data read directly from accessibility tree in {elapsed_ms}ms "
        f"[{seen} nodes]; all-day & off-screen events included — no scrolling needed)"
    )
    return "\n".join(lines), len(events)


def read_text(im: Image.Image, geo=None, region: list[float] | None = None, max_lines: int = 250,
              scan: str = "viewport", guard=None) -> str:
    """Read exact on-screen text. On calendar views (Teams/Outlook/Calendar) reads complete
    structured Accessibility data directly (~95 ms, zero scrolling, includes exact start-end
    times, canceled flags, all-day and off-screen events). Otherwise runs point-resolution Vision
    OCR (`scan="full"` scrolls up and down locally with 3-worker pipelined OCR)."""
    from . import desktop, telemetry

    if region is None:
        front = desktop.frontmost_app()
        pid = int(front.get("pid") or 0)
        if pid:
            with telemetry.span("tool.read_text", region=None, scan=scan, mode="ax_probe") as tm:
                ax_cached = False
                try:
                    cal, ax_cached = _get_ax_calendar(pid, geo, desktop.frame_stamp())
                except Exception:  # noqa: BLE001 - best-effort fast path
                    cal = None
                if cal is not None:
                    txt, n_ev = cal
                    tm.update(ax_structured=True, ax_cached=ax_cached, events=n_ev,
                              lines=txt.count("\n") + 1)
                    return txt
                tm.update(ax_structured=False, ax_cached=ax_cached)

    if scan == "full" and geo is not None:
        return scan_view(im, geo, region=region, max_lines=max_lines, guard=guard)

    if region is None:
        region = _default_region(geo)
    with telemetry.span("tool.read_text", region=region, scan="viewport") as tm:
        cands = _ocr_region_cands(im, geo, region)
        tm.update(lines=len(cands))
        lines = [f"[{c.center[0]},{c.center[1]}] {c.label}" for c in cands[:max_lines]]
        if not lines:
            return "(no text found)"
        return ("\n".join(lines)
                + "\n(visible viewport only — pass scan='full' or scroll up/down if more content lies off-screen)")


def _ocr_pil_region(full_im: Image.Image, geo, region: list[float] | None) -> list[Candidate]:
    """Direct point-resolution OCR on a captured PIL frame (used by pipelined scan_view)."""
    scale_k = 1 / geo.scale
    if region:
        x, y, w, h = region
        sx0 = max(0, int(round(x / scale_k)))
        sy0 = max(0, int(round(y / scale_k)))
        sx1 = min(full_im.width, int(round((x + w) / scale_k)))
        sy1 = min(full_im.height, int(round((y + h) / scale_k)))
        if sx1 - sx0 >= 16 and sy1 - sy0 >= 16 and (sx1 - sx0) * (sy1 - sy0) < 0.85 * full_im.width * full_im.height:
            raw = ocr(full_im.crop((sx0, sy0, sx1, sy1)), fast=False)
            cands = [Candidate(c.label, ((c.box[0] + sx0) * scale_k, (c.box[1] + sy0) * scale_k,
                                         (c.box[2] + sx0) * scale_k, (c.box[3] + sy0) * scale_k), c.role)
                     for c in raw]
        else:
            raw = ocr(full_im, fast=False)
            cands = [Candidate(c.label, tuple(v * scale_k for v in c.box), c.role) for c in raw]
            cands = [c for c in cands if x <= c.center[0] <= x + w and y <= c.center[1] <= y + h]
    else:
        raw = ocr(full_im, fast=False)
        cands = [Candidate(c.label, tuple(v * scale_k for v in c.box), c.role) for c in raw]
    cands.sort(key=lambda c: (round(c.box[1] / 8), c.box[0]))
    return cands


def scan_view(im: Image.Image, geo, region: list[float] | None = None, max_lines: int = 400,
              max_up: int = 4, max_down: int = 4, step_pt: int | None = None, guard=None) -> str:
    """Single-call pipelined full-view scanner: scrolls up to top and down to bottom using
    zero-JPEG SCK grabs + adaptive settle detection while OCRing each captured viewport in
    parallel background threads. Saves 4-5 LLM round-trips on calendars and scrollable lists."""
    from . import desktop, safety, telemetry

    if region is None:
        region = _default_region(geo)

    with telemetry.span("tool.read_text", region=region, scan="full") as tm:
        if guard:
            guard.check()
        safety.check_target(desktop.frontmost_app(), typing=False,
                            secure_input=desktop.secure_input_enabled())

        # Determine scroll point: center of region (active window), in screen points
        if region:
            sx, sy = geo.to_screen(region[0] + region[2] / 2, region[1] + region[3] / 2)
            win_h_pt = region[3] * geo.scale
        else:
            sx, sy = geo.to_screen(geo.img_w / 2, geo.img_h / 2)
            win_h_pt = geo.screen_h
        if step_pt is None:
            # ~55% of window height (capped to 360-540 pt) covers a full 24h calendar in 2-3 steps
            step_pt = max(360, min(540, round(win_h_pt * 0.55)))

        steps_up = 0
        steps_down = 0
        top_reached = False
        bottom_reached = False

        with concurrent.futures.ThreadPoolExecutor(max_workers=3, thread_name_prefix="scan-ocr") as pool:
            init_fut = pool.submit(_ocr_region_cands, im, geo, region)
            above_futs: list[concurrent.futures.Future] = []
            below_futs: list[concurrent.futures.Future] = []

            # 1. Scroll UP to capture earlier hours / top items
            for _ in range(max_up):
                if guard:
                    guard.check()
                stamp = desktop.frame_stamp()
                desktop.scroll(sx, sy, 0, -step_pt)
                if guard:
                    guard.settle()
                _, changed = desktop.wait_settled_info(before=stamp, quiet_ms=50.0, min_ms=20.0,
                                                       max_wait_first_ms=110.0, max_ms=300.0)
                if not changed:
                    top_reached = True
                    break
                steps_up += 1
                full_im, geo2 = desktop.capture_pil(fresh=False)
                above_futs.append(pool.submit(_ocr_pil_region, full_im, geo2, region))

            # 2. Return past initial viewport and scroll DOWN for later hours / lower items
            if steps_up > 0:
                if guard:
                    guard.check()
                stamp = desktop.frame_stamp()
                desktop.scroll(sx, sy, 0, steps_up * step_pt)
                if guard:
                    guard.settle()
                desktop.wait_settled_info(before=stamp, quiet_ms=45.0, min_ms=20.0,
                                          max_wait_first_ms=100.0, max_ms=260.0)

            for _ in range(max_down):
                if guard:
                    guard.check()
                stamp = desktop.frame_stamp()
                desktop.scroll(sx, sy, 0, step_pt)
                if guard:
                    guard.settle()
                _, changed = desktop.wait_settled_info(before=stamp, quiet_ms=50.0, min_ms=20.0,
                                                       max_wait_first_ms=110.0, max_ms=300.0)
                if not changed:
                    bottom_reached = True
                    break
                steps_down += 1
                full_im, geo2 = desktop.capture_pil(fresh=False)
                below_futs.append(pool.submit(_ocr_pil_region, full_im, geo2, region))

            initial_cands = init_fut.result()
            above_views = [f.result() for f in above_futs]
            below_views = [f.result() for f in below_futs]

        # Deduplicate across viewports (keep duplicates within the same viewport)
        seen_keys: set[tuple[str, int]] = set()
        out_lines: list[str] = []

        def _emit(tag: str, views: list[list[Candidate]]) -> None:
            added: list[str] = []
            for v in views:
                view_keys: set[tuple[str, int]] = set()
                for c in v:
                    k = (_norm(c.label), round(c.center[0] / 40))
                    if k in seen_keys:
                        continue
                    view_keys.add(k)
                    added.append(f"[{c.center[0]},{c.center[1]}] {c.label}")
                seen_keys.update(view_keys)
            if added:
                out_lines.append(f"--- {tag} ---")
                out_lines.extend(added)

        # Emit initial first so static headers/sidebar attach once, then top-to-bottom new items
        if above_views:
            _emit("top / scrolled up", list(reversed(above_views)))
        _emit("initial viewport", [initial_cands])
        if below_views:
            _emit("bottom / scrolled down", below_views)

        tm.update(lines=len(out_lines), steps_up=steps_up, steps_down=steps_down,
                  top_reached=top_reached, bottom_reached=bottom_reached)
        if not out_lines:
            return "(no text found)"
        bounds_note = (f"(full scroll scan complete: up={steps_up}"
                       f"{' [top]' if top_reached else ''}, down={steps_down}"
                       f"{' [bottom]' if bottom_reached else ''})")
        return "\n".join(out_lines[:max_lines]) + "\n" + bounds_note
