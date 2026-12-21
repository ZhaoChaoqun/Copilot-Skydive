import Foundation

/// Pure-Swift generator for a zero-dependency, single-file offline dark-UI interactive
/// video-linked replay report (`report.html`).
public enum SessionReportBuilder {

    public enum EventCategory: String, CaseIterable, Sendable {
        case speech = "Speech"
        case tool = "Tool"
        case grounding = "Grounding"
        case screen = "Screen"
        case error = "Error"
        case ws = "WS"
    }

    /// Maps an `events.jsonl` event name to one of the 6 timeline filter categories.
    public static func category(for eventName: String, event: [String: Any] = [:]) -> EventCategory {
        if eventName == "error" || eventName == "record.error" || (event["ok"] as? Bool) == false && eventName != "action.exec" {
            return .error
        }
        switch eventName {
        case "user.input", "assistant.first_token", "assistant.reply", "turn.start", "turn.end", "turn.interrupt":
            return .speech
        case "action.exec":
            return .tool
        case "ground":
            return .grounding
        case "screen.changed", "ui.pointer", "guard.dock_intercept", "guard.focus_check",
             "record.start", "record.stop", "record.skipped":
            return .screen
        case "ws.send", "ws.recv", "ws.connect", "ws.disconnect", "session.start", "session.end":
            return .ws
        default:
            if eventName.hasPrefix("ws.") { return .ws }
            if eventName.hasPrefix("guard.") || eventName.hasPrefix("screen.") || eventName.hasPrefix("record.") { return .screen }
            if eventName.hasPrefix("action.") || eventName.hasPrefix("tool.") { return .tool }
            if eventName.hasPrefix("ground") { return .grounding }
            if eventName.contains("error") || eventName.contains("fail") { return .error }
            return .ws
        }
    }

    public static func renderHTML(summary: SessionSummary, events: [[String: Any]]) -> String {
        let enrichedEvents: [[String: Any]] = events.enumerated().map { idx, raw in
            var item = raw
            let name = (raw["name"] as? String) ?? "unknown"
            item["_index"] = idx
            item["_category"] = category(for: name, event: raw).rawValue
            if item["video_offset_sec"] == nil {
                item["video_offset_sec"] = 0.0
            }
            return item
        }

        let summaryDict: [String: Any] = {
            let encoder = JSONEncoder()
            guard let data = try? encoder.encode(summary),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return [:]
            }
            return obj
        }()

        let payloadObject: [String: Any] = [
            "summary": summaryDict,
            "events": enrichedEvents
        ]
        let payloadJSON = serializeSafeScriptJSON(payloadObject)

        let titleText = "Copilot Skydive Replay — \(summary.sessionId)"
        let recordingBadgeClass: String = {
            switch summary.recordingStatus {
            case .stopped, .recording: return "badge-ok"
            case .skipped, .idle: return "badge-warn"
            case .failed: return "badge-err"
            }
        }()
        let recordingStatusLabel: String = {
            switch summary.recordingStatus {
            case .stopped:
                return summary.recordingMoovValid ? "MOV Ready (moov OK)" : "MOV Stopped"
            case .recording: return "Recording Live"
            case .skipped:
                if let r = summary.recordingSkipReason, !r.isEmpty { return "Skipped (\(r))" }
                return "Skipped"
            case .failed:
                if let r = summary.recordingSkipReason, !r.isEmpty { return "Failed (\(r))" }
                return "Failed"
            case .idle: return "Idle"
            }
        }()

        let kpiCardsHTML = renderSixClockKPICards(summary.sixClocks)
        let frameStripHTML = renderInitialFramesHTML(summary.frames)
        let toolRowsHTML = renderToolSummaryRowsHTML(summary.toolSummary)

        return """
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>\(escapeHTML(titleText))</title>
<style>
:root {
  --bg: #0d1117;
  --surface: #161b22;
  --surface-2: #1c222b;
  --surface-hover: #222936;
  --border: #30363d;
  --border-bright: #484f58;
  --text: #e6edf3;
  --text-muted: #8b949e;
  --accent: #58a6ff;
  --accent-soft: rgba(88, 166, 255, 0.16);
  --green: #3fb950;
  --green-soft: rgba(63, 185, 80, 0.15);
  --yellow: #d29922;
  --yellow-soft: rgba(210, 153, 34, 0.15);
  --red: #f85149;
  --red-soft: rgba(248, 81, 73, 0.16);
  --purple: #bc8cff;
  --purple-soft: rgba(188, 140, 255, 0.16);
  --cyan: #39c5cf;
  --cyan-soft: rgba(57, 197, 207, 0.16);
  --orange: #f0883e;
  --orange-soft: rgba(240, 136, 62, 0.16);
  --radius: 10px;
  --mono: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
  --sans: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", Helvetica, Arial, sans-serif;
}
* { box-sizing: border-box; }
html, body { margin: 0; padding: 0; background: var(--bg); color: var(--text); font-family: var(--sans); font-size: 14px; line-height: 1.45; }
a { color: var(--accent); text-decoration: none; }
a:hover { text-decoration: underline; }

.topbar {
  position: sticky; top: 0; z-index: 30;
  background: rgba(13, 17, 23, 0.92); backdrop-filter: blur(10px);
  border-bottom: 1px solid var(--border);
  padding: 12px 20px; display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 12px;
}
.brand { display: flex; align-items: center; gap: 10px; }
.brand-dot { width: 10px; height: 10px; border-radius: 50%; background: var(--accent); box-shadow: 0 0 10px var(--accent); }
.brand h1 { margin: 0; font-size: 16px; font-weight: 600; letter-spacing: -0.01em; }
.meta-pills { display: flex; flex-wrap: wrap; gap: 8px; align-items: center; font-size: 12px; color: var(--text-muted); }
.pill { display: inline-flex; align-items: center; gap: 5px; padding: 3px 9px; border-radius: 999px; border: 1px solid var(--border); background: var(--surface); font-family: var(--mono); font-size: 11px; color: var(--text); }
.badge-ok { border-color: rgba(63,185,80,.45); background: var(--green-soft); color: var(--green); }
.badge-warn { border-color: rgba(210,153,34,.45); background: var(--yellow-soft); color: var(--yellow); }
.badge-err { border-color: rgba(248,81,73,.5); background: var(--red-soft); color: var(--red); }

.container { max-width: 1680px; margin: 0 auto; padding: 16px 20px 36px; }

/* 6-Clock KPI Grid */
.section-head { display: flex; align-items: center; justify-content: space-between; gap: 12px; margin: 0 0 10px; }
.section-title { font-size: 12px; font-weight: 600; text-transform: uppercase; letter-spacing: 0.06em; color: var(--text-muted); margin: 0; }
.kpi-grid { display: grid; grid-template-columns: repeat(6, minmax(0, 1fr)); gap: 10px; margin-bottom: 12px; }
@media (max-width: 1150px) { .kpi-grid { grid-template-columns: repeat(3, minmax(0, 1fr)); } }
@media (max-width: 640px) { .kpi-grid { grid-template-columns: repeat(2, minmax(0, 1fr)); } }
.kpi-card {
  background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius);
  padding: 11px 13px; transition: border-color .15s, transform .15s; cursor: pointer;
}
.kpi-card:hover { border-color: var(--accent); transform: translateY(-1px); }
.kpi-label { display: flex; justify-content: space-between; align-items: center; font-size: 11px; font-weight: 600; color: var(--text-muted); text-transform: uppercase; letter-spacing: 0.04em; }
.kpi-value { font-family: var(--mono); font-size: 21px; font-weight: 700; margin: 4px 0 2px; color: var(--text); }
.kpi-sub { font-family: var(--mono); font-size: 11px; color: var(--text-muted); display: flex; justify-content: space-between; gap: 6px; }

.sub-stats { display: flex; flex-wrap: wrap; gap: 8px; margin-bottom: 16px; }
.sub-stat { background: var(--surface); border: 1px solid var(--border); border-radius: 8px; padding: 6px 11px; font-size: 12px; color: var(--text-muted); }
.sub-stat strong { color: var(--text); font-family: var(--mono); margin-left: 4px; }

/* Main Split Workspace */
.workspace { display: grid; grid-template-columns: minmax(420px, 1.05fr) minmax(380px, 0.95fr); gap: 16px; align-items: start; }
@media (max-width: 1080px) { .workspace { grid-template-columns: 1fr; } }

.left-pane { position: sticky; top: 68px; display: flex; flex-direction: column; gap: 14px; }
@media (max-width: 1080px) { .left-pane { position: static; } }

.panel { background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius); overflow: hidden; }
.panel-header { padding: 10px 14px; border-bottom: 1px solid var(--border); display: flex; align-items: center; justify-content: space-between; gap: 8px; background: var(--surface-2); }
.panel-header h2 { margin: 0; font-size: 13px; font-weight: 600; }
.panel-body { padding: 12px 14px; }

.video-shell { position: relative; background: #010409; border-bottom: 1px solid var(--border); }
.video-shell video { width: 100%; max-height: 460px; display: block; background: #000; }
.video-fallback { padding: 20px 16px; text-align: center; color: var(--text-muted); font-size: 13px; border-top: 1px solid var(--border); display: none; }
.video-controls { display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 8px; padding: 10px 14px; background: var(--surface-2); }
.timecode { font-family: var(--mono); font-size: 13px; font-weight: 600; color: var(--accent); }
.btn-group { display: flex; align-items: center; gap: 5px; flex-wrap: wrap; }
button.btn {
  background: var(--surface); color: var(--text); border: 1px solid var(--border);
  border-radius: 6px; padding: 4px 9px; font-size: 12px; cursor: pointer; font-family: var(--sans);
}
button.btn:hover { background: var(--surface-hover); border-color: var(--border-bright); }
button.btn.active { background: var(--accent-soft); border-color: var(--accent); color: var(--accent); }

/* Visual Event Marker Track */
.marker-track-wrap { padding: 10px 14px 12px; border-top: 1px solid var(--border); }
.marker-track { position: relative; height: 22px; background: #0b0f14; border: 1px solid var(--border); border-radius: 6px; cursor: pointer; overflow: hidden; }
.marker-playhead { position: absolute; top: 0; bottom: 0; width: 2px; background: #fff; box-shadow: 0 0 6px #fff; pointer-events: none; left: 0%; z-index: 5; }
.marker-dot { position: absolute; top: 3px; bottom: 3px; width: 4px; border-radius: 2px; opacity: 0.85; transform: translateX(-2px); cursor: pointer; }
.marker-dot:hover { opacity: 1; transform: translateX(-2px) scaleX(1.6); z-index: 4; }

/* Step Frames Filmstrip */
.frames-grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(140px, 1fr)); gap: 10px; max-height: 260px; overflow-y: auto; }
.frame-card {
  background: var(--bg); border: 1px solid var(--border); border-radius: 8px; overflow: hidden;
  cursor: pointer; transition: border-color .15s, transform .15s;
}
.frame-card:hover { border-color: var(--accent); transform: translateY(-1px); }
.frame-thumb-wrap { position: relative; aspect-ratio: 16 / 10; background: #010409; overflow: hidden; }
.frame-thumb-wrap img { width: 100%; height: 100%; object-fit: cover; display: block; }
.frame-phase-tag { position: absolute; top: 5px; left: 5px; font-family: var(--mono); font-size: 10px; padding: 1px 6px; border-radius: 4px; background: rgba(13,17,23,0.85); border: 1px solid var(--border); color: var(--text); }
.frame-click-dot { position: absolute; width: 10px; height: 10px; border-radius: 50%; border: 2px solid #f85149; background: rgba(248, 81, 73, 0.35); transform: translate(-50%, -50%); pointer-events: none; box-shadow: 0 0 6px #f85149; }
.frame-meta { padding: 6px 8px; font-size: 11px; }
.frame-meta .f-action { font-family: var(--mono); color: var(--text); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.frame-meta .f-time { font-family: var(--mono); color: var(--text-muted); font-size: 10px; }

/* Tables */
table.compact { width: 100%; border-collapse: collapse; font-size: 12px; }
table.compact th, table.compact td { text-align: left; padding: 6px 8px; border-bottom: 1px solid var(--border); }
table.compact th { color: var(--text-muted); font-weight: 600; font-size: 11px; text-transform: uppercase; }
table.compact td.num, table.compact th.num { text-align: right; font-family: var(--mono); }

/* Right Pane Timeline */
.timeline-controls { padding: 10px 14px; border-bottom: 1px solid var(--border); display: flex; flex-direction: column; gap: 8px; background: var(--surface-2); }
.filter-bar { display: flex; flex-wrap: wrap; gap: 6px; }
.filter-pill {
  border: 1px solid var(--border); background: var(--surface); color: var(--text-muted);
  border-radius: 999px; padding: 4px 10px; font-size: 12px; cursor: pointer; display: inline-flex; align-items: center; gap: 5px;
}
.filter-pill:hover { color: var(--text); border-color: var(--border-bright); }
.filter-pill.active { background: var(--accent-soft); border-color: var(--accent); color: var(--text); font-weight: 600; }
.filter-count { font-family: var(--mono); font-size: 11px; opacity: 0.85; }
.search-row { display: flex; gap: 8px; align-items: center; }
.search-input {
  flex: 1; background: var(--bg); color: var(--text); border: 1px solid var(--border);
  border-radius: 6px; padding: 6px 10px; font-size: 12px; outline: none;
}
.search-input:focus { border-color: var(--accent); }
.follow-toggle { display: inline-flex; align-items: center; gap: 5px; font-size: 12px; color: var(--text-muted); white-space: nowrap; cursor: pointer; }

.timeline-list { padding: 10px; display: flex; flex-direction: column; gap: 8px; max-height: calc(100vh - 200px); overflow-y: auto; }
.event-card {
  background: var(--bg); border: 1px solid var(--border); border-left: 3px solid var(--border);
  border-radius: 8px; padding: 10px 12px; cursor: pointer; transition: border-color .15s, background .15s, box-shadow .15s;
}
.event-card:hover { background: var(--surface-hover); border-color: var(--border-bright); }
.event-card.active {
  background: rgba(88, 166, 255, 0.09); border-color: var(--accent);
  box-shadow: 0 0 0 1px rgba(88, 166, 255, 0.35), 0 4px 16px rgba(0, 0, 0, 0.35);
}
.event-card[data-category="Speech"] { border-left-color: var(--accent); }
.event-card[data-category="Tool"] { border-left-color: var(--green); }
.event-card[data-category="Grounding"] { border-left-color: var(--purple); }
.event-card[data-category="Screen"] { border-left-color: var(--cyan); }
.event-card[data-category="Error"] { border-left-color: var(--red); }
.event-card[data-category="WS"] { border-left-color: var(--orange); }

.ev-top { display: flex; align-items: center; justify-content: space-between; gap: 8px; margin-bottom: 4px; }
.ev-left { display: flex; align-items: center; gap: 6px; flex-wrap: wrap; }
.ev-time { font-family: var(--mono); font-size: 11px; padding: 1px 6px; border-radius: 4px; background: var(--surface-2); color: var(--accent); border: 1px solid var(--border); }
.ev-cat { font-size: 10px; font-weight: 600; text-transform: uppercase; letter-spacing: 0.04em; padding: 1px 6px; border-radius: 4px; }
.cat-Speech { background: var(--accent-soft); color: var(--accent); }
.cat-Tool { background: var(--green-soft); color: var(--green); }
.cat-Grounding { background: var(--purple-soft); color: var(--purple); }
.cat-Screen { background: var(--cyan-soft); color: var(--cyan); }
.cat-Error { background: var(--red-soft); color: var(--red); }
.cat-WS { background: var(--orange-soft); color: var(--orange); }

.ev-name { font-family: var(--mono); font-size: 12px; font-weight: 600; color: var(--text); }
.ev-ms { font-family: var(--mono); font-size: 11px; color: var(--text-muted); }
.ev-body { font-size: 12.5px; color: #c9d1d9; word-break: break-word; }
.ev-kv { display: flex; flex-wrap: wrap; gap: 6px; margin-top: 6px; }
.kv-chip { font-family: var(--mono); font-size: 11px; padding: 2px 7px; border-radius: 5px; background: var(--surface); border: 1px solid var(--border); color: var(--text-muted); }
.kv-chip strong { color: var(--text); font-weight: 600; }
.ev-thumbs { display: flex; gap: 8px; margin-top: 8px; flex-wrap: wrap; }
.ev-thumb {
  width: 116px; border: 1px solid var(--border); border-radius: 6px; overflow: hidden; background: #000;
  cursor: zoom-in; position: relative;
}
.ev-thumb img { width: 100%; height: 68px; object-fit: cover; display: block; }
.ev-thumb span { display: block; font-family: var(--mono); font-size: 10px; padding: 2px 5px; color: var(--text-muted); background: var(--surface-2); }
.ev-details { margin-top: 6px; }
.ev-details summary { font-size: 11px; color: var(--text-muted); cursor: pointer; user-select: none; }
.ev-details pre {
  margin: 6px 0 0; padding: 8px; background: #010409; border: 1px solid var(--border); border-radius: 6px;
  font-family: var(--mono); font-size: 11px; color: #c9d1d9; overflow-x: auto; max-height: 220px;
}

/* Lightbox Modal */
.lightbox {
  position: fixed; inset: 0; z-index: 100; background: rgba(1, 4, 9, 0.88); backdrop-filter: blur(4px);
  display: none; align-items: center; justify-content: center; padding: 24px;
}
.lightbox.open { display: flex; }
.lightbox-card {
  max-width: 92vw; max-height: 92vh; background: var(--surface); border: 1px solid var(--border-bright);
  border-radius: 12px; overflow: hidden; display: flex; flex-direction: column;
}
.lightbox-head { padding: 10px 14px; background: var(--surface-2); border-bottom: 1px solid var(--border); display: flex; align-items: center; justify-content: space-between; gap: 12px; }
.lightbox-head .lb-title { font-family: var(--mono); font-size: 12px; color: var(--text); }
.lightbox-stage { position: relative; background: #000; display: flex; align-items: center; justify-content: center; overflow: auto; }
.lightbox-img-box { position: relative; display: inline-block; line-height: 0; }
.lightbox-img-box img { max-width: 86vw; max-height: 76vh; display: block; }
.lightbox-crosshair {
  position: absolute; pointer-events: none; transform: translate(-50%, -50%);
  width: 34px; height: 34px; border: 2px solid #f85149; border-radius: 50%;
  box-shadow: 0 0 0 3px rgba(248, 81, 73, 0.25), 0 0 12px rgba(248, 81, 73, 0.9);
  display: none;
}
.lightbox-crosshair::before, .lightbox-crosshair::after {
  content: ""; position: absolute; background: #f85149;
}
.lightbox-crosshair::before { left: 50%; top: -8px; bottom: -8px; width: 2px; transform: translateX(-50%); }
.lightbox-crosshair::after { top: 50%; left: -8px; right: -8px; height: 2px; transform: translateY(-50%); }
.lightbox-foot { padding: 8px 14px; font-family: var(--mono); font-size: 11px; color: var(--text-muted); border-top: 1px solid var(--border); display: flex; justify-content: space-between; gap: 10px; }

.empty-state { padding: 24px 12px; text-align: center; color: var(--text-muted); font-size: 13px; }
</style>
</head>
<body>
<header class="topbar">
  <div class="brand">
    <span class="brand-dot"></span>
    <h1>Copilot Skydive — Video &amp; Blackbox Replay</h1>
  </div>
  <div class="meta-pills">
    <span class="pill">session:\(escapeHTML(summary.sessionId))</span>
    <span class="pill">backend:\(escapeHTML(summary.backend))</span>
    <span class="pill">duration:\(String(format: "%.1fs", summary.durationSec))</span>
    <span class="pill \(recordingBadgeClass)">\(escapeHTML(recordingStatusLabel))</span>
    <a class="pill" href="events.jsonl" target="_blank">events.jsonl</a>
    <a class="pill" href="summary.json" target="_blank">summary.json</a>
  </div>
</header>

<main class="container">
  <div class="section-head">
    <h2 class="section-title">StarDive 6-Clock Latency Baseline</h2>
    <span style="font-size:12px;color:var(--text-muted);">Click any KPI card to seek video to the latest turn's clock mark</span>
  </div>
  <section class="kpi-grid" id="kpi-grid">
    \(kpiCardsHTML)
  </section>
  <section class="sub-stats">
    <div class="sub-stat">Turns<strong>\(summary.sixClocks.totalTurns)</strong></div>
    <div class="sub-stat">frames_to_model<strong>\(summary.sixClocks.totalFramesToModel)</strong></div>
    <div class="sub-stat">tool_calls_count<strong>\(summary.sixClocks.totalToolCalls)</strong></div>
    <div class="sub-stat">Events<strong>\(summary.totalEvents)</strong></div>
    <div class="sub-stat">Frames Captured<strong>\(summary.frames.count)</strong></div>
    <div class="sub-stat">Errors<strong>\(summary.errorCount)</strong></div>
    <div class="sub-stat">Dock/Focus Guards<strong>\(summary.dockInterceptCount)</strong></div>
    <div class="sub-stat">Interrupts<strong>\(summary.interruptCount)</strong></div>
  </section>

  <section class="workspace">
    <div class="left-pane">
      <div class="panel">
        <div class="panel-header">
          <h2>Screen Recording (recording.mov)</h2>
          <span class="timecode" id="video-timecode">00:00.000 / 00:00.000</span>
        </div>
        <div class="video-shell">
          <video id="session-video" src="\(escapeHTML(summary.recordingFile))" controls playsinline preload="metadata"></video>
          <div class="video-fallback" id="video-fallback">
            Video unavailable or skipped (\(escapeHTML(recordingStatusLabel))). Timeline events and step frames below remain fully inspectable.
          </div>
        </div>
        <div class="video-controls">
          <div class="btn-group">
            <button class="btn" id="btn-prev-ev" type="button">&larr; Prev Event</button>
            <button class="btn" id="btn-next-ev" type="button">Next Event &rarr;</button>
          </div>
          <div class="btn-group" id="rate-buttons">
            <button class="btn" data-rate="0.5" type="button">0.5x</button>
            <button class="btn active" data-rate="1" type="button">1x</button>
            <button class="btn" data-rate="1.5" type="button">1.5x</button>
            <button class="btn" data-rate="2" type="button">2x</button>
          </div>
        </div>
        <div class="marker-track-wrap">
          <div class="marker-track" id="marker-track" title="Click anywhere on timeline to seek">
            <div class="marker-playhead" id="marker-playhead"></div>
          </div>
        </div>
      </div>

      <div class="panel">
        <div class="panel-header">
          <h2>Step Frames &amp; Click Targets (\(summary.frames.count))</h2>
          <span style="font-size:11px;color:var(--text-muted);">Click thumbnail to zoom &amp; inspect click coordinates</span>
        </div>
        <div class="panel-body">
          <div class="frames-grid" id="frames-grid">
            \(frameStripHTML)
          </div>
        </div>
      </div>

      <div class="panel">
        <div class="panel-header">
          <h2>Tool Call Breakdown</h2>
          <span style="font-size:11px;color:var(--text-muted);">\(summary.toolSummary.count) unique tools</span>
        </div>
        <div class="panel-body" style="padding:0;">
          <table class="compact">
            <thead>
              <tr><th>Tool</th><th class="num">Calls</th><th class="num">OK</th><th class="num">Err</th><th class="num">Avg ms</th><th class="num">Max ms</th></tr>
            </thead>
            <tbody>
              \(toolRowsHTML)
            </tbody>
          </table>
        </div>
      </div>

      <div class="panel" id="turns-panel">
        <div class="panel-header">
          <h2>Per-Turn 6-Clock Breakdown</h2>
          <span style="font-size:11px;color:var(--text-muted);">Click a turn row to seek</span>
        </div>
        <div class="panel-body" style="padding:0;overflow-x:auto;">
          <table class="compact" id="turns-table">
            <thead>
              <tr>
                <th>Turn</th><th>Src</th>
                <th class="num">endpoint</th><th class="num">feedback</th><th class="num">pointer</th>
                <th class="num">action</th><th class="num">answer</th><th class="num">done</th>
                <th class="num">frames</th><th class="num">tools</th>
              </tr>
            </thead>
            <tbody id="turns-tbody"></tbody>
          </table>
        </div>
      </div>
    </div>

    <div class="panel">
      <div class="panel-header">
        <h2>Blackbox Event Timeline</h2>
        <span style="font-size:11px;color:var(--text-muted);" id="timeline-showing-count">0 events</span>
      </div>
      <div class="timeline-controls">
        <div class="filter-bar" id="filter-bar"></div>
        <div class="search-row">
          <input class="search-input" id="search-input" type="search" placeholder="Filter by event, tool, transcript, coordinate, app..." autocomplete="off">
          <label class="follow-toggle"><input type="checkbox" id="auto-follow" checked> Sync video</label>
        </div>
      </div>
      <div class="timeline-list" id="timeline-list"></div>
    </div>
  </section>
</main>

<div class="lightbox" id="lightbox" role="dialog" aria-modal="true">
  <div class="lightbox-card">
    <div class="lightbox-head">
      <span class="lb-title" id="lb-title">Frame</span>
      <button class="btn" id="lb-close" type="button">Close (Esc)</button>
    </div>
    <div class="lightbox-stage">
      <div class="lightbox-img-box">
        <img id="lb-img" src="" alt="Step frame">
        <div class="lightbox-crosshair" id="lb-crosshair"></div>
      </div>
    </div>
    <div class="lightbox-foot">
      <span id="lb-meta"></span>
      <button class="btn" id="lb-seek-btn" type="button">Seek Video to Frame</button>
    </div>
  </div>
</div>

<script type="application/json" id="skydive-report-data">
\(payloadJSON)
</script>
<script>
(function() {
  const rawEl = document.getElementById('skydive-report-data');
  const DATA = JSON.parse(rawEl ? rawEl.textContent : '{"summary":{},"events":[]}');
  const SUMMARY = DATA.summary || {};
  const EVENTS = Array.isArray(DATA.events) ? DATA.events : [];
  const FRAMES = Array.isArray(SUMMARY.frames) ? SUMMARY.frames : [];
  const CATEGORIES = ['All', 'Speech', 'Tool', 'Grounding', 'Screen', 'Error', 'WS'];
  const CAT_COLORS = {
    Speech: '#58a6ff',
    Tool: '#3fb950',
    Grounding: '#bc8cff',
    Screen: '#39c5cf',
    Error: '#f85149',
    WS: '#f0883e'
  };

  let activeCategory = 'All';
  let searchQuery = '';
  let filteredEvents = EVENTS.slice();
  let activeEventIndex = -1;
  let lightboxOffset = 0;

  const video = document.getElementById('session-video');
  const videoFallback = document.getElementById('video-fallback');
  const timecodeEl = document.getElementById('video-timecode');
  const markerTrack = document.getElementById('marker-track');
  const playhead = document.getElementById('marker-playhead');
  const filterBar = document.getElementById('filter-bar');
  const searchInput = document.getElementById('search-input');
  const autoFollowInput = document.getElementById('auto-follow');
  const timelineList = document.getElementById('timeline-list');
  const showingCount = document.getElementById('timeline-showing-count');

  function esc(str) {
    return String(str == null ? '' : str)
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&#39;');
  }

  function fmtTime(sec) {
    const s = Math.max(0, Number(sec) || 0);
    const mins = Math.floor(s / 60);
    const rem = s - mins * 60;
    const whole = Math.floor(rem);
    const ms = Math.round((rem - whole) * 1000);
    return String(mins).padStart(2, '0') + ':' + String(whole).padStart(2, '0') + '.' + String(ms).padStart(3, '0');
  }

  function fmtMs(v) {
    if (v == null || Number.isNaN(Number(v))) return '—';
    const n = Number(v);
    return n >= 1000 ? (n / 1000).toFixed(2) + 's' : Math.round(n) + 'ms';
  }

  function maxTimelineDuration() {
    const vd = (video && Number.isFinite(video.duration) && video.duration > 0) ? video.duration : 0;
    const sd = Number(SUMMARY.duration_sec) || 0;
    let maxEv = 0;
    for (const ev of EVENTS) {
      const o = Number(ev.video_offset_sec) || 0;
      if (o > maxEv) maxEv = o;
    }
    return Math.max(vd, sd, maxEv, 1);
  }

  function seekTo(offsetSec, highlightIndex) {
    const target = Math.max(0, Number(offsetSec) || 0);
    if (video) {
      try {
        video.currentTime = target;
      } catch (_) {}
    }
    updatePlayhead(target);
    if (typeof highlightIndex === 'number' && highlightIndex >= 0) {
      setActiveCard(highlightIndex, false);
    } else {
      syncActiveCardToTime(target, false);
    }
  }

  function updatePlayhead(currentSec) {
    const total = maxTimelineDuration();
    const pct = Math.min(100, Math.max(0, (currentSec / total) * 100));
    if (playhead) playhead.style.left = pct.toFixed(2) + '%';
    if (timecodeEl) timecodeEl.textContent = fmtTime(currentSec) + ' / ' + fmtTime(total);
  }

  // Video error / skipped fallback
  if (SUMMARY.recording_status === 'skipped' || SUMMARY.recording_status === 'failed' || SUMMARY.recording_status === 'idle') {
    if (videoFallback) videoFallback.style.display = 'block';
  }
  if (video) {
    video.addEventListener('error', () => {
      if (videoFallback) videoFallback.style.display = 'block';
    });
    video.addEventListener('loadedmetadata', () => {
      if (videoFallback) videoFallback.style.display = 'none';
      renderMarkerTrack();
      updatePlayhead(video.currentTime || 0);
    });
    video.addEventListener('timeupdate', () => {
      const t = video.currentTime || 0;
      updatePlayhead(t);
      syncActiveCardToTime(t, autoFollowInput && autoFollowInput.checked);
    });
  }

  // Playback speed buttons
  document.querySelectorAll('#rate-buttons button[data-rate]').forEach(btn => {
    btn.addEventListener('click', () => {
      const rate = Number(btn.dataset.rate) || 1;
      if (video) video.playbackRate = rate;
      document.querySelectorAll('#rate-buttons button[data-rate]').forEach(b => b.classList.remove('active'));
      btn.classList.add('active');
    });
  });

  // Prev / Next event buttons
  document.getElementById('btn-prev-ev')?.addEventListener('click', () => {
    if (!filteredEvents.length) return;
    const pos = filteredEvents.findIndex(e => e._index === activeEventIndex);
    const nextPos = pos > 0 ? pos - 1 : 0;
    const ev = filteredEvents[nextPos];
    seekTo(ev.video_offset_sec, ev._index);
    scrollCardIntoView(ev._index);
  });
  document.getElementById('btn-next-ev')?.addEventListener('click', () => {
    if (!filteredEvents.length) return;
    const pos = filteredEvents.findIndex(e => e._index === activeEventIndex);
    const nextPos = pos >= 0 && pos + 1 < filteredEvents.length ? pos + 1 : 0;
    const ev = filteredEvents[nextPos];
    seekTo(ev.video_offset_sec, ev._index);
    scrollCardIntoView(ev._index);
  });

  // KPI cards click-to-seek
  document.querySelectorAll('.kpi-card[data-seek]').forEach(card => {
    card.addEventListener('click', () => {
      const offset = Number(card.dataset.seek);
      if (Number.isFinite(offset)) seekTo(offset);
    });
  });

  // Marker track click
  if (markerTrack) {
    markerTrack.addEventListener('click', e => {
      if (e.target && e.target.classList.contains('marker-dot')) return;
      const rect = markerTrack.getBoundingClientRect();
      const ratio = Math.min(1, Math.max(0, (e.clientX - rect.left) / Math.max(1, rect.width)));
      seekTo(ratio * maxTimelineDuration());
    });
  }

  function renderMarkerTrack() {
    if (!markerTrack) return;
    markerTrack.querySelectorAll('.marker-dot').forEach(n => n.remove());
    const total = maxTimelineDuration();
    for (const ev of EVENTS) {
      const offset = Number(ev.video_offset_sec) || 0;
      const pct = Math.min(99.5, Math.max(0.5, (offset / total) * 100));
      const dot = document.createElement('div');
      dot.className = 'marker-dot';
      dot.style.left = pct.toFixed(2) + '%';
      dot.style.background = CAT_COLORS[ev._category] || '#8b949e';
      dot.title = fmtTime(offset) + ' [' + ev._category + '] ' + (ev.name || '');
      dot.addEventListener('click', evt => {
        evt.stopPropagation();
        seekTo(offset, ev._index);
        scrollCardIntoView(ev._index);
      });
      markerTrack.appendChild(dot);
    }
  }

  // Per-turn 6-clock table
  function renderTurnsTable() {
    const tbody = document.getElementById('turns-tbody');
    if (!tbody) return;
    const turns = (SUMMARY.six_clocks && Array.isArray(SUMMARY.six_clocks.turns)) ? SUMMARY.six_clocks.turns : [];
    if (!turns.length) {
      tbody.innerHTML = '<tr><td colspan="10" style="text-align:center;color:var(--text-muted);padding:12px;">No completed turns recorded</td></tr>';
      return;
    }
    tbody.innerHTML = turns.map(t => {
      const off = Number(t.started_at_video_offset_sec) || 0;
      return '<tr style="cursor:pointer;" data-seek="' + off + '">'
        + '<td>#' + esc(t.turn) + '</td>'
        + '<td>' + esc(t.source || '') + '</td>'
        + '<td class="num">' + fmtMs(t.endpoint_ms) + '</td>'
        + '<td class="num">' + fmtMs(t.feedback_ms) + '</td>'
        + '<td class="num">' + fmtMs(t.pointer_ms) + '</td>'
        + '<td class="num">' + fmtMs(t.action_ms) + '</td>'
        + '<td class="num">' + fmtMs(t.answer_ms) + '</td>'
        + '<td class="num">' + fmtMs(t.done_ms) + '</td>'
        + '<td class="num">' + esc(t.frames_to_model ?? 0) + '</td>'
        + '<td class="num">' + esc(t.tool_calls_count ?? 0) + '</td>'
        + '</tr>';
    }).join('');
    tbody.querySelectorAll('tr[data-seek]').forEach(row => {
      row.addEventListener('click', () => seekTo(Number(row.dataset.seek) || 0));
    });
  }

  // Lightbox for step frames with click coordinate crosshair
  const lightbox = document.getElementById('lightbox');
  const lbImg = document.getElementById('lb-img');
  const lbTitle = document.getElementById('lb-title');
  const lbMeta = document.getElementById('lb-meta');
  const lbCrosshair = document.getElementById('lb-crosshair');

  function openLightbox(opts) {
    if (!lightbox || !lbImg) return;
    lbImg.src = opts.src;
    lbTitle.textContent = opts.title || opts.src;
    lightboxOffset = Number(opts.offset) || 0;
    const parts = ['offset ' + fmtTime(lightboxOffset)];
    if (opts.action) parts.push('action=' + opts.action);
    if (opts.clickX != null && opts.clickY != null) {
      parts.push('click=(' + opts.clickX + ', ' + opts.clickY + ')');
    }
    lbMeta.textContent = parts.join('  |  ');

    if (lbCrosshair) {
      if (opts.clickX != null && opts.clickY != null && opts.imgW > 0 && opts.imgH > 0) {
        lbCrosshair.style.left = ((opts.clickX / opts.imgW) * 100).toFixed(2) + '%';
        lbCrosshair.style.top = ((opts.clickY / opts.imgH) * 100).toFixed(2) + '%';
        lbCrosshair.style.display = 'block';
      } else {
        lbCrosshair.style.display = 'none';
      }
    }
    lightbox.classList.add('open');
  }

  function closeLightbox() {
    if (lightbox) lightbox.classList.remove('open');
  }

  document.getElementById('lb-close')?.addEventListener('click', closeLightbox);
  document.getElementById('lb-seek-btn')?.addEventListener('click', () => {
    closeLightbox();
    seekTo(lightboxOffset);
  });
  lightbox?.addEventListener('click', e => { if (e.target === lightbox) closeLightbox(); });
  document.addEventListener('keydown', e => { if (e.key === 'Escape') closeLightbox(); });

  // Bind frame cards in filmstrip
  document.querySelectorAll('.frame-card[data-src]').forEach(card => {
    card.addEventListener('click', () => {
      openLightbox({
        src: card.dataset.src,
        title: card.dataset.title,
        offset: Number(card.dataset.offset) || 0,
        action: card.dataset.action || '',
        clickX: card.dataset.cx !== '' ? Number(card.dataset.cx) : null,
        clickY: card.dataset.cy !== '' ? Number(card.dataset.cy) : null,
        imgW: card.dataset.iw !== '' ? Number(card.dataset.iw) : 0,
        imgH: card.dataset.ih !== '' ? Number(card.dataset.ih) : 0
      });
    });
  });

  // Category filter bar
  function renderFilters() {
    if (!filterBar) return;
    const counts = { All: EVENTS.length };
    for (const c of CATEGORIES.slice(1)) counts[c] = 0;
    for (const ev of EVENTS) counts[ev._category] = (counts[ev._category] || 0) + 1;

    filterBar.innerHTML = CATEGORIES.map(cat => {
      const cls = cat === activeCategory ? 'filter-pill active' : 'filter-pill';
      return '<button type="button" class="' + cls + '" data-cat="' + cat + '">'
        + esc(cat) + ' <span class="filter-count">' + (counts[cat] || 0) + '</span></button>';
    }).join('');
    filterBar.querySelectorAll('.filter-pill').forEach(btn => {
      btn.addEventListener('click', () => {
        activeCategory = btn.dataset.cat;
        renderFilters();
        renderTimeline();
      });
    });
  }

  function eventSummaryHTML(ev) {
    const name = ev.name || '';
    const chips = [];
    let body = '';

    if (name === 'user.input') {
      body = ev.transcript ? '“' + esc(ev.transcript) + '”' : '(redacted or empty user input)';
      if (ev.source) chips.push(['source', ev.source]);
      if (ev.speech_ms != null) chips.push(['speech_ms', Math.round(ev.speech_ms) + 'ms']);
    } else if (name === 'assistant.reply' || name === 'assistant.first_token') {
      body = ev.reply ? esc(ev.reply) : (ev.preview ? esc(ev.preview) : 'Assistant token');
    } else if (name === 'action.exec') {
      const okTag = ev.ok === false ? '<span style="color:var(--red);font-weight:700;">FAIL</span>' : '<span style="color:var(--green);font-weight:700;">OK</span>';
      body = okTag + ' <code>' + esc(ev.action || 'tool') + '</code>' + (ev.result ? ' &rarr; ' + esc(String(ev.result).slice(0, 180)) : '');
      if (ev.step != null) chips.push(['step', '#' + ev.step]);
      if (ev.before_app) chips.push(['app', ev.before_app]);
      if (ev.x != null && ev.y != null) chips.push(['pt', '(' + Math.round(ev.x) + ', ' + Math.round(ev.y) + ')']);
      if (ev.img_x != null && ev.img_y != null) chips.push(['img', '(' + ev.img_x + ', ' + ev.img_y + ')']);
      if (ev.tier) chips.push(['tier', ev.tier]);
    } else if (name === 'ground') {
      body = 'Target <strong>' + esc(ev.target || '?') + '</strong> via <code>' + esc(ev.tier || '?') + '</code>';
      if (ev.x != null && ev.y != null) chips.push(['pt', '(' + Math.round(ev.x) + ', ' + Math.round(ev.y) + ')']);
      if (ev.img_x != null && ev.img_y != null) chips.push(['img', '(' + ev.img_x + ', ' + ev.img_y + ')']);
      if (ev.confidence != null) chips.push(['conf', Number(ev.confidence).toFixed(2)]);
      if (ev.dock_blocked) chips.push(['dock', 'BLOCKED']);
      if (Array.isArray(ev.candidates)) chips.push(['candidates', ev.candidates.length]);
    } else if (name === 'turn.end') {
      body = 'Turn #' + esc(ev.turn) + ' completed (' + esc(ev.status || 'completed') + ')';
      ['endpoint_ms', 'feedback_ms', 'pointer_ms', 'action_ms', 'answer_ms', 'done_ms'].forEach(k => {
        if (ev[k] != null) chips.push([k.replace('_ms', ''), fmtMs(ev[k])]);
      });
      if (ev.frames_to_model != null) chips.push(['frames', ev.frames_to_model]);
      if (ev.tool_calls_count != null) chips.push(['tools', ev.tool_calls_count]);
    } else if (name === 'guard.dock_intercept') {
      body = 'Dock click blocked: ' + esc(ev.reason || '') + ' target=' + esc(ev.target || '');
      if (ev.x != null && ev.y != null) chips.push(['pt', '(' + Math.round(ev.x) + ', ' + Math.round(ev.y) + ')']);
    } else if (name === 'guard.focus_check') {
      body = 'Focus check: ' + esc(ev.before_app || '?') + ' &rarr; ' + esc(ev.after_app || '?') + (ev.unexpected_switch ? ' (UNEXPECTED)' : '');
    } else if (name === 'screen.changed') {
      body = (ev.changed ? 'Screen changed' : 'Screen unchanged') + (ev.action ? ' after ' + esc(ev.action) : '');
    } else if (name === 'ui.pointer') {
      body = 'Visual pointer (' + esc(ev.kind || 'cursor') + ')' + (ev.label ? ': ' + esc(ev.label) : '');
      if (ev.x != null && ev.y != null) chips.push(['pt', '(' + Math.round(ev.x) + ', ' + Math.round(ev.y) + ')']);
    } else if (name === 'ws.send' || name === 'ws.recv') {
      body = (name === 'ws.send' ? '&uarr; ' : '&darr; ') + '<code>' + esc(ev.ws_type || ev.event_type || '') + '</code>';
      if (ev.detail) body += ' ' + esc(String(ev.detail).slice(0, 140));
    } else if (name === 'error' || name === 'record.error') {
      body = '<span style="color:var(--red);">' + esc(ev.error || ev.where || 'Error') + '</span>';
      if (ev.where) chips.push(['where', ev.where]);
    } else {
      body = esc(ev.reason || ev.detail || ev.source || ev.backend || '');
    }

    let html = '<div class="ev-body">' + body + '</div>';
    if (chips.length) {
      html += '<div class="ev-kv">' + chips.map(c => '<span class="kv-chip">' + esc(c[0]) + ': <strong>' + esc(c[1]) + '</strong></span>').join('') + '</div>';
    }

    // Inline pre/post step frame thumbnails for action.exec events
    const thumbs = [];
    if (ev.pre_frame) thumbs.push({ label: 'pre', src: ev.pre_frame });
    if (ev.post_frame) thumbs.push({ label: 'post', src: ev.post_frame });
    if (thumbs.length) {
      html += '<div class="ev-thumbs">' + thumbs.map(t =>
        '<div class="ev-thumb" data-src="' + esc(t.src) + '" data-offset="' + (Number(ev.video_offset_sec) || 0) + '" data-action="' + esc(ev.action || '') + '"'
        + ' data-cx="' + (ev.img_x != null ? ev.img_x : '') + '" data-cy="' + (ev.img_y != null ? ev.img_y : '') + '"'
        + ' data-iw="' + (ev.image_width != null ? ev.image_width : '') + '" data-ih="' + (ev.image_height != null ? ev.image_height : '') + '">'
        + '<img src="' + esc(t.src) + '" loading="lazy" alt="' + esc(t.label) + '">'
        + '<span>' + esc(t.label) + '</span></div>'
      ).join('') + '</div>';
    }

    const rawCopy = Object.assign({}, ev);
    delete rawCopy._index;
    delete rawCopy._category;
    html += '<details class="ev-details"><summary>Raw payload</summary><pre>' + esc(JSON.stringify(rawCopy, null, 2)) + '</pre></details>';
    return html;
  }

  function renderTimeline() {
    if (!timelineList) return;
    const q = searchQuery.trim().toLowerCase();
    filteredEvents = EVENTS.filter(ev => {
      if (activeCategory !== 'All' && ev._category !== activeCategory) return false;
      if (!q) return true;
      return JSON.stringify(ev).toLowerCase().includes(q);
    });
    if (showingCount) showingCount.textContent = filteredEvents.length + ' / ' + EVENTS.length + ' events';

    if (!filteredEvents.length) {
      timelineList.innerHTML = '<div class="empty-state">No events match the current filter.</div>';
      return;
    }

    timelineList.innerHTML = filteredEvents.map(ev => {
      const offset = Number(ev.video_offset_sec) || 0;
      const msPart = ev.ms != null ? '<span class="ev-ms">' + fmtMs(ev.ms) + '</span>' : '';
      return '<article class="event-card' + (ev._index === activeEventIndex ? ' active' : '') + '"'
        + ' data-index="' + ev._index + '" data-offset="' + offset + '" data-category="' + esc(ev._category) + '">'
        + '<div class="ev-top">'
        + '<div class="ev-left">'
        + '<span class="ev-time">' + fmtTime(offset) + '</span>'
        + '<span class="ev-cat cat-' + esc(ev._category) + '">' + esc(ev._category) + '</span>'
        + '<span class="ev-name">' + esc(ev.name || 'event') + '</span>'
        + '</div>'
        + msPart
        + '</div>'
        + eventSummaryHTML(ev)
        + '</article>';
    }).join('');

    timelineList.querySelectorAll('.event-card').forEach(card => {
      card.addEventListener('click', e => {
        if (e.target.closest('summary') || e.target.closest('pre') || e.target.closest('.ev-thumb')) return;
        const off = Number(card.dataset.offset) || 0;
        const idx = Number(card.dataset.index);
        seekTo(off, idx);
      });
    });

    timelineList.querySelectorAll('.ev-thumb').forEach(thumb => {
      thumb.addEventListener('click', e => {
        e.stopPropagation();
        openLightbox({
          src: thumb.dataset.src,
          title: thumb.dataset.src,
          offset: Number(thumb.dataset.offset) || 0,
          action: thumb.dataset.action || '',
          clickX: thumb.dataset.cx !== '' ? Number(thumb.dataset.cx) : null,
          clickY: thumb.dataset.cy !== '' ? Number(thumb.dataset.cy) : null,
          imgW: thumb.dataset.iw !== '' ? Number(thumb.dataset.iw) : 0,
          imgH: thumb.dataset.ih !== '' ? Number(thumb.dataset.ih) : 0
        });
      });
    });
  }

  function setActiveCard(index, shouldScroll) {
    if (activeEventIndex === index) return;
    activeEventIndex = index;
    timelineList?.querySelectorAll('.event-card.active').forEach(el => el.classList.remove('active'));
    const target = timelineList?.querySelector('.event-card[data-index="' + index + '"]');
    if (target) {
      target.classList.add('active');
      if (shouldScroll) {
        target.scrollIntoView({ behavior: 'smooth', block: 'nearest' });
      }
    }
  }

  function scrollCardIntoView(index) {
    const target = timelineList?.querySelector('.event-card[data-index="' + index + '"]');
    if (target) target.scrollIntoView({ behavior: 'smooth', block: 'center' });
  }

  function syncActiveCardToTime(currentSec, shouldScroll) {
    if (!filteredEvents.length) return;
    let best = null;
    for (const ev of filteredEvents) {
      const off = Number(ev.video_offset_sec) || 0;
      if (off <= currentSec + 0.15) {
        best = ev;
      } else {
        break;
      }
    }
    if (!best) best = filteredEvents[0];
    if (best) setActiveCard(best._index, shouldScroll);
  }

  searchInput?.addEventListener('input', () => {
    searchQuery = searchInput.value || '';
    renderTimeline();
  });

  renderFilters();
  renderMarkerTrack();
  renderTurnsTable();
  renderTimeline();
  updatePlayhead(0);
})();
</script>
</body>
</html>
"""
    }

    // MARK: - Server-Side Initial HTML Render Helpers

    private static func renderSixClockKPICards(_ clocks: SixClockSummary) -> String {
        let items: [(key: String, title: String, stat: ClockStatSummary)] = [
            ("endpoint", "1. Endpoint", clocks.endpoint),
            ("feedback", "2. Feedback", clocks.feedback),
            ("pointer", "3. Pointer", clocks.pointer),
            ("action", "4. Action", clocks.action),
            ("answer", "5. Answer", clocks.answer),
            ("done", "6. Done", clocks.done)
        ]

        let latestOffsets = clocks.turns.last?.clockVideoOffsets ?? [:]

        return items.map { item in
            let mainVal: String = {
                guard let p50 = item.stat.p50Ms else { return "—" }
                return p50 >= 1000 ? String(format: "%.2fs", p50 / 1000.0) : String(format: "%.0fms", p50)
            }()
            let p95Text: String = {
                guard let p95 = item.stat.p95Ms else { return "p95 —" }
                return p95 >= 1000 ? String(format: "p95 %.2fs", p95 / 1000.0) : String(format: "p95 %.0fms", p95)
            }()
            let seekAttr: String = {
                if let off = latestOffsets[item.key] {
                    return " data-seek=\"\(String(format: "%.3f", off))\""
                }
                return ""
            }()
            return """
            <div class="kpi-card" data-clock="\(item.key)"\(seekAttr)>
              <div class="kpi-label"><span>\(item.title)</span><span>n=\(item.stat.count)</span></div>
              <div class="kpi-value">\(mainVal)</div>
              <div class="kpi-sub"><span>p50</span><span>\(p95Text)</span></div>
            </div>
            """
        }.joined(separator: "\n")
    }

    private static func renderInitialFramesHTML(_ frames: [RecordedFrame]) -> String {
        if frames.isEmpty {
            return "<div class=\"empty-state\" style=\"grid-column:1/-1;\">No step frames captured in this session.</div>"
        }
        return frames.map { f in
            let dotHTML: String = {
                guard let cx = f.clickX, let cy = f.clickY,
                      let iw = f.imageWidth, let ih = f.imageHeight,
                      iw > 0, ih > 0 else { return "" }
                let leftPct = String(format: "%.2f", (Double(cx) / Double(iw)) * 100.0)
                let topPct = String(format: "%.2f", (Double(cy) / Double(ih)) * 100.0)
                return "<span class=\"frame-click-dot\" style=\"left:\(leftPct)%;top:\(topPct)%;\"></span>"
            }()
            let title = "Step #\(f.step) (\(f.phase)) — \(f.action)"
            return """
            <div class="frame-card" data-src="\(escapeHTML(f.relativePath))" data-title="\(escapeHTML(title))" data-offset="\(String(format: "%.3f", f.videoOffsetSec))" data-action="\(escapeHTML(f.action))" data-cx="\(f.clickX.map(String.init) ?? "")" data-cy="\(f.clickY.map(String.init) ?? "")" data-iw="\(f.imageWidth.map(String.init) ?? "")" data-ih="\(f.imageHeight.map(String.init) ?? "")">
              <div class="frame-thumb-wrap">
                <img src="\(escapeHTML(f.relativePath))" loading="lazy" alt="\(escapeHTML(title))">
                <span class="frame-phase-tag">#\(f.step) \(escapeHTML(f.phase))</span>
                \(dotHTML)
              </div>
              <div class="frame-meta">
                <div class="f-action">\(escapeHTML(f.action))</div>
                <div class="f-time">+\(String(format: "%.2fs", f.videoOffsetSec))</div>
              </div>
            </div>
            """
        }.joined(separator: "\n")
    }

    private static func renderToolSummaryRowsHTML(_ tools: [ToolCallSummaryItem]) -> String {
        if tools.isEmpty {
            return "<tr><td colspan=\"6\" style=\"text-align:center;color:var(--text-muted);padding:12px;\">No tool calls recorded</td></tr>"
        }
        return tools.map { t in
            let errStyle = t.errorCount > 0 ? " style=\"color:var(--red);font-weight:600;\"" : ""
            return "<tr><td><code>\(escapeHTML(t.name))</code></td><td class=\"num\">\(t.count)</td><td class=\"num\">\(t.okCount)</td><td class=\"num\"\(errStyle)>\(t.errorCount)</td><td class=\"num\">\(String(format: "%.0f", t.avgMs))</td><td class=\"num\">\(String(format: "%.0f", t.maxMs))</td></tr>"
        }.joined(separator: "\n")
    }

    // MARK: - Escaping Helpers

    public static func escapeHTML(_ text: String) -> String {
        var out = text
        out = out.replacingOccurrences(of: "&", with: "&amp;")
        out = out.replacingOccurrences(of: "<", with: "&lt;")
        out = out.replacingOccurrences(of: ">", with: "&gt;")
        out = out.replacingOccurrences(of: "\"", with: "&quot;")
        out = out.replacingOccurrences(of: "'", with: "&#39;")
        return out
    }

    public static func serializeSafeScriptJSON(_ obj: Any) -> String {
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              var text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        // Prevent </script> or HTML comment breakout inside <script type="application/json">
        text = text.replacingOccurrences(of: "</", with: "<\\/")
        text = text.replacingOccurrences(of: "<!--", with: "<\\!--")
        text = text.replacingOccurrences(of: "\u{2028}", with: "\\u2028")
        text = text.replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        return text
    }
}
