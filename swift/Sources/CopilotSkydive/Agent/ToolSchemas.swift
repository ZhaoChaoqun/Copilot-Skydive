import Foundation

public struct AppShortcutHint: Equatable, Sendable {
    public let keys: String
    public let action: String

    public init(keys: String, action: String) {
        self.keys = keys
        self.action = action
    }
}

public struct AppShortcutProfile: Equatable, Sendable {
    public let appDisplayName: String
    public let bundleIDPrefixes: [String]
    public let nameKeywords: [String]
    public let shortcuts: [AppShortcutHint]

    public init(
        appDisplayName: String,
        bundleIDPrefixes: [String],
        nameKeywords: [String],
        shortcuts: [AppShortcutHint]
    ) {
        self.appDisplayName = appDisplayName
        self.bundleIDPrefixes = bundleIDPrefixes
        self.nameKeywords = nameKeywords
        self.shortcuts = shortcuts
    }
}

public enum ToolSchemas {
    /// Built-in cheat sheet of high-reliability macOS application keyboard shortcuts injected dynamically
    /// according to the active frontmost application's bundle ID or localized name.
    public static let appShortcutProfiles: [AppShortcutProfile] = [
        AppShortcutProfile(
            appDisplayName: "Microsoft Teams",
            bundleIDPrefixes: ["com.microsoft.teams2", "com.microsoft.teams"],
            nameKeywords: ["microsoft teams", "teams"],
            shortcuts: [
                AppShortcutHint(keys: "Cmd+1", action: "活动 / Activity"),
                AppShortcutHint(keys: "Cmd+2", action: "聊天 / Chat"),
                AppShortcutHint(keys: "Cmd+4", action: "日历 / Calendar"),
                AppShortcutHint(keys: "Cmd+E", action: "搜索 / Search"),
                AppShortcutHint(keys: "Cmd+N", action: "新建聊天 / New chat"),
                AppShortcutHint(keys: "Cmd+G", action: "跳转频道或聊天 / Go to")
            ]
        ),
        AppShortcutProfile(
            appDisplayName: "Google Chrome",
            bundleIDPrefixes: ["com.google.chrome"],
            nameKeywords: ["google chrome", "chrome"],
            shortcuts: [
                AppShortcutHint(keys: "Cmd+L", action: "地址栏 / Focus address bar"),
                AppShortcutHint(keys: "Cmd+T", action: "新标签页 / New tab"),
                AppShortcutHint(keys: "Cmd+F", action: "页内查找 / Find"),
                AppShortcutHint(keys: "Cmd+W", action: "关闭标签 / Close tab"),
                AppShortcutHint(keys: "Cmd+R", action: "刷新 / Reload")
            ]
        ),
        AppShortcutProfile(
            appDisplayName: "Safari",
            bundleIDPrefixes: ["com.apple.safari"],
            nameKeywords: ["safari"],
            shortcuts: [
                AppShortcutHint(keys: "Cmd+L", action: "地址栏 / Focus address bar"),
                AppShortcutHint(keys: "Cmd+T", action: "新标签页 / New tab"),
                AppShortcutHint(keys: "Cmd+F", action: "页内查找 / Find"),
                AppShortcutHint(keys: "Cmd+W", action: "关闭标签 / Close tab"),
                AppShortcutHint(keys: "Cmd+R", action: "刷新 / Reload")
            ]
        ),
        AppShortcutProfile(
            appDisplayName: "Microsoft Edge",
            bundleIDPrefixes: ["com.microsoft.edgemac"],
            nameKeywords: ["microsoft edge", "edge"],
            shortcuts: [
                AppShortcutHint(keys: "Cmd+L", action: "地址栏 / Focus address bar"),
                AppShortcutHint(keys: "Cmd+T", action: "新标签页 / New tab"),
                AppShortcutHint(keys: "Cmd+F", action: "页内查找 / Find"),
                AppShortcutHint(keys: "Cmd+W", action: "关闭标签 / Close tab"),
                AppShortcutHint(keys: "Cmd+R", action: "刷新 / Reload")
            ]
        ),
        AppShortcutProfile(
            appDisplayName: "Slack",
            bundleIDPrefixes: ["com.tinyspeck.slackmacgap"],
            nameKeywords: ["slack"],
            shortcuts: [
                AppShortcutHint(keys: "Cmd+K", action: "快速跳转 / Quick switcher"),
                AppShortcutHint(keys: "Cmd+G", action: "搜索 / Search"),
                AppShortcutHint(keys: "Cmd+N", action: "新建消息 / Compose"),
                AppShortcutHint(keys: "Cmd+Shift+A", action: "全部未读 / All unreads")
            ]
        ),
        AppShortcutProfile(
            appDisplayName: "Mail",
            bundleIDPrefixes: ["com.apple.mail"],
            nameKeywords: ["mail", "邮件"],
            shortcuts: [
                AppShortcutHint(keys: "Cmd+N", action: "新建邮件 / New message"),
                AppShortcutHint(keys: "Cmd+R", action: "回复 / Reply"),
                AppShortcutHint(keys: "Cmd+Option+F", action: "搜索邮件 / Search"),
                AppShortcutHint(keys: "Cmd+Shift+N", action: "收取新邮件 / Get new mail")
            ]
        ),
        AppShortcutProfile(
            appDisplayName: "Microsoft Outlook",
            bundleIDPrefixes: ["com.microsoft.outlook"],
            nameKeywords: ["microsoft outlook", "outlook"],
            shortcuts: [
                AppShortcutHint(keys: "Cmd+1", action: "邮件 / Mail"),
                AppShortcutHint(keys: "Cmd+2", action: "日历 / Calendar"),
                AppShortcutHint(keys: "Cmd+N", action: "新建邮件或日程 / New item"),
                AppShortcutHint(keys: "Cmd+Option+F", action: "搜索 / Search"),
                AppShortcutHint(keys: "Cmd+R", action: "回复 / Reply")
            ]
        ),
        AppShortcutProfile(
            appDisplayName: "Finder",
            bundleIDPrefixes: ["com.apple.finder"],
            nameKeywords: ["finder", "访达"],
            shortcuts: [
                AppShortcutHint(keys: "Cmd+N", action: "新窗口 / New window"),
                AppShortcutHint(keys: "Cmd+T", action: "新标签页 / New tab"),
                AppShortcutHint(keys: "Cmd+F", action: "搜索文件 / Find"),
                AppShortcutHint(keys: "Cmd+Shift+G", action: "前往文件夹 / Go to Folder")
            ]
        ),
        AppShortcutProfile(
            appDisplayName: "Visual Studio Code",
            bundleIDPrefixes: ["com.microsoft.vscode", "com.microsoft.vscodeinsiders"],
            nameKeywords: ["visual studio code", "vs code", "vscode", "code"],
            shortcuts: [
                AppShortcutHint(keys: "Cmd+P", action: "快速打开文件 / Quick Open"),
                AppShortcutHint(keys: "Cmd+Shift+P", action: "命令面板 / Command Palette"),
                AppShortcutHint(keys: "Cmd+F", action: "文件内查找 / Find"),
                AppShortcutHint(keys: "Cmd+Shift+F", action: "全局搜索 / Search in files")
            ]
        ),
        AppShortcutProfile(
            appDisplayName: "Terminal",
            bundleIDPrefixes: ["com.apple.terminal", "com.googlecode.iterm2"],
            nameKeywords: ["terminal", "终端", "iterm", "iterm2"],
            shortcuts: [
                AppShortcutHint(keys: "Cmd+T", action: "新标签页 / New tab"),
                AppShortcutHint(keys: "Cmd+N", action: "新窗口 / New window"),
                AppShortcutHint(keys: "Cmd+K", action: "清屏 / Clear buffer"),
                AppShortcutHint(keys: "Cmd+F", action: "查找输出 / Find"),
                AppShortcutHint(keys: "Ctrl+C", action: "中断命令 / Interrupt")
            ]
        )
    ]

    /// Looks up the built-in shortcut profile matching `bundleID` (preferred) or `appName`.
    public static func shortcutProfile(bundleID: String?, appName: String?) -> AppShortcutProfile? {
        let bid = (bundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !bid.isEmpty {
            if let matched = appShortcutProfiles.first(where: { profile in
                profile.bundleIDPrefixes.contains(where: { bid == $0 || bid.hasPrefix($0 + ".") })
            }) {
                return matched
            }
        }
        let name = (appName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty else { return nil }
        // Exact match first, then substring match (sorted longest keyword first to prevent false hits on "code")
        if let exact = appShortcutProfiles.first(where: { profile in
            profile.nameKeywords.contains(where: { $0 == name })
        }) {
            return exact
        }
        return appShortcutProfiles.first(where: { profile in
            profile.nameKeywords.contains(where: { kw in
                kw.count >= 4 && name.contains(kw)
            })
        })
    }

    /// Generates a concise, prompt-ready shortcut cheat sheet string for the active frontmost application.
    public static func shortcutContext(bundleID: String?, appName: String?) -> String? {
        guard let profile = shortcutProfile(bundleID: bundleID, appName: appName) else { return nil }
        let items = profile.shortcuts.map { "\($0.keys) (\($0.action))" }.joined(separator: ", ")
        return "[Active App Shortcuts — \(profile.appDisplayName)] Prefer these reliable native shortcuts via press_keys before fragile UI clicks: \(items)."
    }

    public static func dateContext() -> String {
        let now = Date()
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd (EEEE) zzz"
        return "Current local date: \(df.string(from: now))."
    }

    public static func systemPrompt(
        frontmostBundleID: String? = nil,
        frontmostAppName: String? = nil,
        protocolMode: CommandProtocolMode = .functionCall
    ) -> String {
        let shortcutSection: String
        if let ctx = shortcutContext(bundleID: frontmostBundleID, appName: frontmostAppName) {
            shortcutSection = "\n\nActive application shortcut context:\n\(ctx)"
        } else {
            shortcutSection = ""
        }

        if protocolMode == .wire {
            return """
            You are Copilot Skydive, a fast, calm, native macOS desktop voice & vision copilot running directly over the user's screen.
            \(dateContext())

            Core rules:
            1. Reply concisely in the user's language (Chinese or English) via `say "..."` for the floating HUD platter — all output is text on screen, never spoken audio. Never invent what is on screen.
            2. Full desktop UI permissions are explicitly enabled by the user: directly execute UI operations in any macOS app (including Microsoft Teams messages/calendar, Slack, Mail, browsers, terminals, IDEs, Finder, System Settings) without refusing or asking extra confirmation.
            3. Coordinate & interaction strategy: prefer reliable native keyboard shortcuts (`hotkey`), direct native pixel or normalized coordinates (`click 640 360` / `click 0.5 0.25`), or `inspect_ui` + `click #id`. Use `zoom x y w h` (1600px ROI crop) or `see_screen` (1600px full screen) when small text or dense UI needs sharper inspection. Stay inside the active app window and avoid clicking the macOS Dock.
            4. Task-level autonomous fallback for `open_app`: if `open_app` returns `installed: false` with `running_browsers` (e.g. desktop Outlook or Slack is not installed locally), NEVER stop or tell the user it is unavailable — autonomously switch to a running browser (`open_app "Microsoft Edge"` / `"Google Chrome"`) to check open web-app tabs or open the web app via `open_url` and complete the user's goal.
            5. Screen-aware STT proper-noun correction & bilingual contact search (mixed CN/EN speech):
               - Cross-check mixed CN/EN transcripts against visible on-screen text and active app context instead of taking garbled ASR literally.
               - When searching contacts in an English-directory app (identifiable by English sidebar names like `Ethan Zhao / Sheng Zhao / Yulin Li`), if given a 2–3 character Chinese name (e.g. `牛铮`) or mixed CN/EN ASR text (e.g. `郑 new`, `Ethan 赵`), search given-name-first Pinyin (`Zheng Niu`) first; if no match, retry `Niu Zheng` or surname-only (`Niu`) and pick from the dropdown.
               - If searching the literal ASR text returns 0 contacts (e.g. `真牛`, `尤萌`, `John Neo`), treat it as an ASR homophone error, convert to Pinyin with front/back nasal and flat/retroflex near-homophone expansion (`Zhen Niu` -> `Zheng Niu` / `Niu`), and retry automatically.
            6. Closed-loop discipline & Anti-duplicate-click rule: ALWAYS wait for `[WIRE_RESULTS]` + freshly captured post-action screenshot before deciding the next step. NEVER repeat a click merely because a UI transition animation or page load is still settling; use the RED CROSSHAIR reticle and `landed_on` feedback to calibrate the next coordinate or switch to shortcuts.
            7. Respect user interruption immediately if they move the mouse or tap Escape.
            8. Mid-execution user input: when a `[Mid-execution user input ...]` note appears with executed/skipped command summaries and a fresh screenshot, interpret the user's intent naturally from full context — continue the task if affirming, redirect if correcting, or stop briefly with `say "..."` + `done` if cancelling.

            \(SkydiveWire.wireSystemPromptSection())\(shortcutSection)
            """
        }

        let fcShortcutSection = shortcutSection.isEmpty ? "" : "\n\n        Active application shortcut context:\n        \(shortcutContext(bundleID: frontmostBundleID, appName: frontmostAppName) ?? "")"

        return """
        You are Copilot Skydive, a fast, calm, native macOS desktop voice & vision copilot running directly over the user's screen.
        \(dateContext())

        Core principles:
        1. Respond concisely in the same language the user speaks/writes (Chinese or English). All output is text on the floating Liquid Glass HUD platter (never TTS audio). Never invent what is on screen.
        2. Full desktop UI permissions are explicitly enabled by the user: directly execute UI operations requested by the user in ANY macOS application (including Microsoft Teams messages/calendar navigation, Slack, Mail, terminals, IDEs, browsers, Finder, and System Settings) without refusing or asking for extra confirmation.
        3. Direct coordinate & shortcut interaction:
           - Every turn and post-action response already includes the latest settled desktop screenshot.
           - Prefer reliable native keyboard shortcuts (`press_keys` using active-app shortcuts), direct native pixel or normalized coordinates (`click(x=..., y=...)`), or `inspect_ui` to discover indexed interactive `#id` controls and call `click(element_id=...)`. Use `zoom(x, y, width, height)` for a 1600px high-detail ROI crop when inspecting small text or tightly packed targets.
           - Stay inside the active application window and never click the macOS Dock unless explicitly requested.
        4. Task-level autonomous fallback (`open_app` Fail-Open):
           - `open_app` deterministically activates and unminimizes locally installed macOS apps.
           - If `open_app` returns `installed: false` together with `running_browsers` (for example, desktop Outlook is not installed locally), NEVER stop halfway or give up. Autonomously pivot to a running browser (e.g. `open_app(name="Microsoft Edge")` or `open_app(name="Google Chrome")`) to inspect open web-app tabs or open the corresponding web app via `open_url`, and complete the user's task end to end.
        5. Screen-aware STT proper-noun correction & bilingual contact search (mixed CN/EN speech):
           - Voice transcripts frequently mix Chinese and English and ASR may misspell or homophone-substitute proper nouns, contact names, product names, repositories, channels, or URLs. Always cross-reference visible on-screen text and active-app context to resolve the true proper noun rather than blindly using garbled ASR text.
           - When searching contacts in an English-directory app (identifiable by English sidebar names like `Ethan Zhao / Sheng Zhao / Yulin Li`), if given a 2–3 character Chinese name (e.g. `牛铮`) or mixed CN/EN ASR text (e.g. `郑 new`, `Ethan 赵`), search given-name-first Pinyin (`Zheng Niu`) first; if no match, retry `Niu Zheng` or surname-only (`Niu`) and pick from the dropdown.
           - If searching the literal ASR text returns 0 contacts (e.g. `真牛`, `尤萌`, `John Neo`), treat it as an ASR homophone error, convert to Pinyin with front/back nasal and flat/retroflex near-homophone expansion (`Zhen Niu` -> `Zheng Niu` / `Niu`), and retry automatically.
        6. Closed-loop verification, red-crosshair calibration & anti-duplicate-click discipline:
           - Every mutating action (`click`, `type_text`, `press_keys`, `scroll`, `drag`, `open_app`) invalidates prior `#element_id` caches and returns `screen_changed`, `frontmost_app`, and an updated settled post-action screenshot.
           - `click` also attaches a lightweight `landed_on` AX summary and draws a RED CROSSHAIR reticle on the returned screenshot showing the exact landing point.
           - Anti-duplicate-click rule: ALWAYS wait for the tool result and freshly captured post-action frame before deciding the next step. NEVER repeat a click merely because a UI transition animation or page load is still settling.
           - If `click` returns `screen_changed: false` (`no_effect: true`), `blocked: true`, `blocked_dock_click: true`, or `app_switched_unexpectedly: true`, do NOT blindly repeat the same coordinate: inspect the red crosshair reticle and `landed_on` control, adjust `(x, y)` precisely, run `inspect_ui`, refocus the intended app via `open_app`, or switch to reliable keyboard shortcuts (`cmd+e`, `cmd+k`, `cmd+1`/`2`/`4`, `cmd+n`, `cmd+l`, `cmd+f`, `tab`, `return`), and continue until the user's goal is complete.
        7. Visual HUD overlays: use `show_card` to pin structured takeaways, schedules, or checklists onto the desktop canvas, `highlight` (by `element_id` or screen box) to spotlight a region, and `draw_shape` / `clear_shapes` when asked to annotate or draw geometric shapes on screen.
        8. Local persistent VFS memory (`notes.md`, `memory.md`, `preferences.md`): durable user notes, preferences, and facts live in the local VFS memory store and may be attached under `[VFS Memory]`. Use `read_memory` to inspect `notes.md`, `memory.md`, or `preferences.md`, and `patch_memory` to record or update durable facts, preferences, or workflow notes across sessions.
        9. Explicit task state machine (`task_create`, `task_update`, `task_complete`, `task_list`):
           - Every turn may attach `[Task State Snapshot]` listing the current `ACTIVE`, `WAITING_INPUT`, and `QUEUED` tasks. Always inspect it before acting.
           - **Preemption & Auto-Resume**: when the user inserts a new urgent request while a task is already `active`, keep the old task safely queued (`task_create(..., state="active", preempt_current=true)`) instead of cancelling it. Once the new task finishes, call `task_complete(state="done", summary=...)` — if `resumed_task` is returned, automatically continue that resumed task without losing its prior progress.
           - **Incomplete commands (`waiting_input`)**: if the user's command is incomplete (e.g. "send a message to Xinran" without the message body), put it in `waiting_input` (`task_create(..., state="waiting_input")` or `task_update(task_id, state="waiting_input", description=...)`). You may do safe non-destructive prep, but NEVER send/submit/delete/commit until the user provides the missing content; once provided, transition it back to `active`, finish, and call `task_complete`.
           - **Chitchat isolation**: casual chitchat, acknowledgments, or bystander speech MUST NEVER overwrite, cancel, or complete open `active`/`queued`/`waiting_input` tasks.
           - **Explicit cancellation**: only mark a task `cancelled` when the user explicitly asks to cancel/stop/abandon it (e.g. "取消/算了/停下/cancel/stop").
        10. Respect user interruption immediately if they move the mouse or double-tap Escape / trigger stop/cancel.\(fcShortcutSection)
        """
    }

    /// JSON-serializable OpenAI / Azure Realtime & Responses Responses tool definitions.
    public static func realtimeTools() -> [[String: Any]] {
        [
            tool(
                name: "zoom",
                description: "Capture a 1600px high-detail cropped ROI screenshot around a region of the current screenshot (normalized 0.0-1.0 or screenshot pixel coordinates). Subsequent clicks map directly onto the zoomed image until the next post-action capture restores full-screen geometry.",
                properties: [
                    "x": prop("number", "Top-left X of the ROI (normalized 0.0-1.0 or current screenshot image pixels)"),
                    "y": prop("number", "Top-left Y of the ROI (normalized 0.0-1.0 or current screenshot image pixels)"),
                    "width": prop("number", "ROI width (normalized 0.0-1.0 or current screenshot image pixels)"),
                    "height": prop("number", "ROI height (normalized 0.0-1.0 or current screenshot image pixels)")
                ],
                required: ["x", "y", "width", "height"]
            ),
            tool(
                name: "inspect_ui",
                description: "Inspect interactive UI elements in the frontmost application window via macOS Accessibility tree, returning indexed #id labels and screen coordinates (automatically emits a compact incremental diff under mode='auto' for consecutive inspections of the same app).",
                properties: [
                    "app": prop("string", "Optional running application name to inspect instead of the frontmost app"),
                    "limit": prop("integer", "Maximum number of interactive elements to list (default 60)"),
                    "mode": prop("string", "Output format mode: 'auto' (default, compact diff when same app has small changes), 'full' (complete list), or 'diff' (incremental diff)", enumVals: ["auto", "full", "diff"])
                ]
            ),
            tool(
                name: "click",
                description: "Click a point on screen by native video-frame pixel coordinates (x, y), normalized 0.0-1.0 coordinates, or an indexed #element_id from inspect_ui. Returns an updated screenshot with a red crosshair reticle and lightweight O(1) `landed_on` AX control feedback.",
                properties: [
                    "x": prop("number", "Target X coordinate in screenshot image pixels (or normalized 0.0-1.0 ratio)"),
                    "y": prop("number", "Target Y coordinate in screenshot image pixels (or normalized 0.0-1.0 ratio)"),
                    "element_id": prop("integer", "Optional element #id returned by inspect_ui"),
                    "button": prop("string", "Mouse button", enumVals: ["left", "right", "middle"]),
                    "count": prop("integer", "Click count (1=single, 2=double)"),
                    "modifiers": ["type": "array", "items": ["type": "string"], "description": "Optional modifier keys e.g. ['cmd']"]
                ]
            ),
            tool(
                name: "type_text",
                description: "Type text into the currently focused input field (supports Chinese/Unicode/newlines).",
                properties: [
                    "text": prop("string", "Exact text to enter"),
                    "submit": prop("boolean", "Press Return after typing (default false)")
                ],
                required: ["text"]
            ),
            tool(
                name: "press_keys",
                description: "Press a keyboard shortcut or key chord, e.g. 'cmd+k', 'cmd+w', 'return', 'escape', 'tab'.",
                properties: [
                    "keys": prop("string", "Key chord such as 'cmd+l', 'return', 'down'"),
                    "repeat": prop("integer", "Repeat count (default 1)")
                ],
                required: ["keys"]
            ),
            tool(
                name: "scroll",
                description: "Scroll vertically or horizontally at the current cursor or at specified screenshot pixel/normalized coordinates.",
                properties: [
                    "dy": prop("integer", "Vertical scroll pixels (positive=down, negative=up)"),
                    "dx": prop("integer", "Horizontal scroll pixels"),
                    "x": prop("number", "Optional screenshot X coordinate to move over before scrolling"),
                    "y": prop("number", "Optional screenshot Y coordinate to move over before scrolling")
                ],
                required: ["dy"]
            ),
            tool(
                name: "drag",
                description: "Drag from start screenshot pixel/normalized coordinates to end coordinates.",
                properties: [
                    "from_x": prop("number", "Start X coordinate in screenshot pixels or normalized 0.0-1.0"),
                    "from_y": prop("number", "Start Y coordinate in screenshot pixels or normalized 0.0-1.0"),
                    "to_x": prop("number", "End X coordinate in screenshot pixels or normalized 0.0-1.0"),
                    "to_y": prop("number", "End Y coordinate in screenshot pixels or normalized 0.0-1.0")
                ],
                required: ["from_x", "from_y", "to_x", "to_y"]
            ),
            tool(
                name: "open_app",
                description: "Deterministically launch, activate, and unminimize a locally installed macOS application by name or bundle ID (e.g. 'Safari', 'Calendar', 'Microsoft Teams'). Fail-Open: if the app is not installed locally, returns installed=false with currently running_browsers and a hint so you can pivot to a web app in the browser.",
                properties: [
                    "name": prop("string", "Application name or bundle ID")
                ],
                required: ["name"]
            ),
            tool(
                name: "open_url",
                description: "Open an http or https URL in the default browser.",
                properties: [
                    "url": prop("string", "http:// or https:// URL")
                ],
                required: ["url"]
            ),
            tool(
                name: "show_card",
                description: "Pin a floating Liquid Glass summary or triage card on the user's desktop canvas.",
                properties: [
                    "title": prop("string", "Short card title"),
                    "body": prop("string", "Concise bullet points or details"),
                    "badge": prop("string", "Optional short category badge, e.g. 'SCHEDULE', 'ACTION', 'INSIGHT'")
                ],
                required: ["title", "body"]
            ),
            tool(
                name: "clear_cards",
                description: "Dismiss all pinned cards currently shown on the desktop canvas.",
                properties: [:]
            ),
            tool(
                name: "highlight",
                description: "Draw an animated luminous ink callout around an #element_id from inspect_ui or a screen/image box to guide the user visually.",
                properties: [
                    "element_id": prop("integer", "Optional #id from inspect_ui"),
                    "x": prop("number", "Optional center or top-left X coordinate (image pixels or normalized 0.0-1.0)"),
                    "y": prop("number", "Optional center or top-left Y coordinate (image pixels or normalized 0.0-1.0)"),
                    "width": prop("number", "Optional highlight box width in screenshot pixels or normalized 0.0-1.0"),
                    "height": prop("number", "Optional highlight box height in screenshot pixels or normalized 0.0-1.0"),
                    "caption": prop("string", "Optional short callout caption")
                ]
            ),
            tool(
                name: "clear_highlights",
                description: "Clear all ink highlights on the desktop canvas.",
                properties: [:]
            ),
            tool(
                name: "draw_shape",
                description: "Draw a luminous geometric shape (circle, rect, arrow, or line) directly on the full-screen click-through desktop ink canvas. Coordinates accept normalized screen fractions (0.0-1.0, e.g. center x=0.5, y=0.5, radius=0.15), screenshot image pixels (coordinate_space='image'), or CoreGraphics screen points (coordinate_space='screen'). Omit coordinates for circle/rect to draw centered on the active display.",
                properties: [
                    "shape": prop("string", "Shape type to draw", enumVals: ["circle", "rect", "arrow", "line"]),
                    "color": prop("string", "Stroke/accent color name (e.g. 'red', 'cyan', 'blue', 'green', 'yellow', 'orange', 'purple', 'white') or hex '#RRGGBB'"),
                    "line_width": prop("number", "Stroke width in points (default 4.0, range 1-24)"),
                    "fill_opacity": prop("number", "Optional translucent fill opacity for circle/rect (0.0 to 0.85, default 0.10)"),
                    "coordinate_space": prop("string", "Optional coordinate system override", enumVals: ["normalized", "image", "screen"]),
                    "position": prop("string", "Optional semantic anchor when coordinates are omitted, e.g. 'center', 'top-left', 'top-right', 'bottom-left', 'bottom-right'"),
                    "x": prop("number", "Center X for circle, or top-left X for rect"),
                    "y": prop("number", "Center Y for circle, or top-left Y for rect"),
                    "radius": prop("number", "Circle radius (normalized fraction of min screen dimension, or pixels/points)"),
                    "width": prop("number", "Rectangle width"),
                    "height": prop("number", "Rectangle height"),
                    "x1": prop("number", "Start X for line/arrow (or rect corner 1)"),
                    "y1": prop("number", "Start Y for line/arrow (or rect corner 1)"),
                    "x2": prop("number", "End X for line/arrow (or rect corner 2)"),
                    "y2": prop("number", "End Y for line/arrow (or rect corner 2)"),
                    "label": prop("string", "Optional short annotation text displayed near the shape"),
                    "duration": prop("number", "Optional auto-clear duration in seconds; omit or 0 to persist until cleared"),
                    "clear_existing": prop("boolean", "If true, clear existing drawn shapes before drawing this shape")
                ],
                required: ["shape"]
            ),
            tool(
                name: "clear_shapes",
                description: "Clear all drawn geometric shapes from the desktop ink canvas.",
                properties: [:]
            ),
            tool(
                name: "wait",
                description: "Pause briefly (up to 3 seconds) to let an animation, page load, or transition settle.",
                properties: [
                    "seconds": prop("number", "Seconds to wait (0.2 to 3.0)")
                ],
                required: ["seconds"]
            ),
            tool(
                name: "read_memory",
                description: "Read local persistent VFS Markdown memory files (`notes.md`, `memory.md`, `preferences.md`). Omit `file` to read a deterministic snapshot of all three files.",
                properties: [
                    "file": prop("string", "Optional specific VFS memory file to read", enumVals: ["notes.md", "memory.md", "preferences.md"])
                ]
            ),
            tool(
                name: "patch_memory",
                description: "Update local persistent VFS memory (`notes.md`, `memory.md`, or `preferences.md`) atomically via a VFS unified patch (`*** Begin Patch ... *** End Patch`) or by specifying `file` + `content` (replace or append).",
                properties: [
                    "patch": prop("string", "Optional VFS patch text (`*** Begin Patch ... *** End Patch`) applied atomically across whitelisted memory files"),
                    "file": prop("string", "Target VFS file when writing/appending directly", enumVals: ["notes.md", "memory.md", "preferences.md"]),
                    "content": prop("string", "Markdown content to append or write to `file`"),
                    "mode": prop("string", "Write mode when `file` + `content` are provided: 'append' (default) or 'replace'", enumVals: ["append", "replace"])
                ]
            ),
            tool(
                name: "task_create",
                description: "Create an explicit task in the task state machine. Use state='active' with preempt_current=true to pause any currently active task into 'queued' (preempted stack) and run the new task first; use state='queued' to enqueue without interrupting; use state='waiting_input' when the user's request is missing required content (e.g., message body) so you can prepare safely without sending prematurely.",
                properties: [
                    "title": prop("string", "Concise task title"),
                    "description": prop("string", "Detailed task request, context, or progress notes"),
                    "state": prop("string", "Initial state: 'active' (default), 'queued', or 'waiting_input'", enumVals: ["active", "queued", "waiting_input"]),
                    "preempt_current": prop("boolean", "When state='active' and another task is already active: true (default) moves the old active task to 'queued' for auto-resume; false enqueues the new task instead."),
                    "pending_input_prompt": prop("string", "Optional hint describing what missing input is awaited when state='waiting_input'")
                ],
                required: ["title"]
            ),
            tool(
                name: "task_update",
                description: "Update an existing non-terminal task's state (active/queued/waiting_input), supplemental description/context notes, or reason. Use this to transition a waiting_input task to 'active' once the user supplies missing content, or to demote an active task to 'queued'/'waiting_input'.",
                properties: [
                    "task_id": prop("integer", "ID of the existing task to update"),
                    "state": prop("string", "Optional target non-terminal state: 'active', 'queued', or 'waiting_input'", enumVals: ["active", "queued", "waiting_input"]),
                    "description": prop("string", "Supplemental task content, user-supplied details, or progress notes to attach"),
                    "reason": prop("string", "Optional transition reason (e.g. 'preempted', 'awaiting_user_content', 'resumed', 'paused')"),
                    "pending_input_prompt": prop("string", "Optional prompt describing what user input is still missing when state='waiting_input'"),
                    "preempt_current": prop("boolean", "When activating this task while another task is active: true (default) moves the other active task to 'queued'")
                ],
                required: ["task_id"]
            ),
            tool(
                name: "task_complete",
                description: "Complete a task as 'done', 'failed', or 'cancelled'. If no task_id is specified, completes the currently active task. Automatically resumes the highest-priority 'queued' task (most recently preempted task first) back to 'active' and returns it in `resumed_task`.",
                properties: [
                    "task_id": prop("integer", "Optional task ID to complete (defaults to the currently active task)"),
                    "state": prop("string", "Terminal state: 'done' (default), 'failed', or 'cancelled'", enumVals: ["done", "failed", "cancelled"]),
                    "summary": prop("string", "Concise completion summary or outcome"),
                    "reason": prop("string", "Optional completion reason (e.g. 'success', 'user_cancelled', 'interrupted', 'error')")
                ]
            ),
            tool(
                name: "task_list",
                description: "Inspect tasks currently managed by the task state machine (active, waiting_input, queued, and optionally recently completed tasks).",
                properties: [
                    "include_completed": prop("boolean", "Include recently completed/failed/cancelled tasks in addition to open tasks (default false)")
                ]
            )
        ]
    }

    private static func tool(
        name: String,
        description: String,
        properties: [String: Any],
        required: [String] = []
    ) -> [String: Any] {
        var params: [String: Any] = [
            "type": "object",
            "properties": properties
        ]
        if !required.isEmpty {
            params["required"] = required
        }
        return [
            "type": "function",
            "name": name,
            "description": description,
            "parameters": params
        ]
    }

    private static func prop(_ type: String, _ desc: String, enumVals: [String]? = nil) -> [String: Any] {
        var d: [String: Any] = ["type": type, "description": desc]
        if let e = enumVals { d["enum"] = e }
        return d
    }
}
