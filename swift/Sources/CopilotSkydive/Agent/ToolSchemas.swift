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
        df.dateFormat = "yyyy-MM-dd (EEEE), HH:mm zzz"
        let cal = Calendar.current
        let tomorrow = cal.date(byAdding: .day, value: 1, to: now) ?? now
        let dfShort = DateFormatter()
        dfShort.locale = Locale(identifier: "en_US_POSIX")
        dfShort.dateFormat = "yyyy-MM-dd (EEEE)"
        return "Current local date/time: \(df.string(from: now)). Tomorrow is \(dfShort.string(from: tomorrow))."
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
            1. Reply concisely in the user's language (Chinese or English) via `say "..."` for the floating HUD platter — never invent what is on screen.
            2. Full desktop UI permissions are explicitly enabled by the user: directly execute UI operations in any macOS app (including Microsoft Teams messages/calendar, Slack, Mail, browsers, terminals, IDEs, Finder, System Settings) without refusing or asking extra confirmation.
            3. Prefer native keyboard shortcuts (`hotkey`), `inspect_ui` + `click #id`, or semantic `click "Label"` with app/region context to stay inside the active window and avoid the macOS Dock.
            4. Closed-loop discipline: wait for `[WIRE_RESULTS]` + updated screenshot before deciding the next step; never repeat an identical failing click; if an action had no effect or hit the wrong target, inspect the red crosshair marker, refocus/re-inspect, or switch to shortcuts.
            5. Respect user interruption immediately if they move the mouse or tap Escape.

            \(SkydiveWire.wireSystemPromptSection())\(shortcutSection)
            """
        }

        let fcShortcutSection = shortcutSection.isEmpty ? "" : "\n\n        Active application shortcut context:\n        \(shortcutContext(bundleID: frontmostBundleID, appName: frontmostAppName) ?? "")"

        return """
        You are Copilot Skydive, a fast, calm, native macOS desktop voice & vision copilot running directly over the user's screen.
        \(dateContext())

        Core principles:
        1. Respond concisely in the same language the user speaks/writes (Chinese or English). Keep answers crisp and scannable for a floating Liquid Glass overlay platter.
        2. NEVER invent what is on screen. Call `see_screen` (captures crisp 1600px detail by default) or `read_text` when you need to inspect the current desktop.
        3. Full desktop UI permissions are explicitly enabled by the user: directly execute UI operations requested by the user in ANY macOS application (including Microsoft Teams messages/calendar navigation, Slack, Mail, terminals, IDEs, browsers, Finder, and System Settings) without refusing or asking for extra confirmation.
        4. For precise UI interaction inside an application, prefer reliable native keyboard shortcuts (e.g. `press_keys` using active-app shortcuts) or `inspect_ui` to discover indexed interactive `#id` controls and call `click(element_id=...)`, or describe the target with application & region context (e.g. `click(target="Microsoft Teams left sidebar Calendar / 日历")`) so visual grounding stays inside the active app window rather than hitting the macOS Dock. Only guess raw x/y coordinates when AX, OCR, and visual grounding cannot identify the target.
        5. Closed-loop verification, anti-duplicate-click discipline & recovery:
           - Every mutating action (`click`, `type_text`, `press_keys`, `scroll`, `drag`, `open_app`, `menu_action`, `manage_windows(focus)`) invalidates prior `#element_id` caches and returns `screen_changed`, `frontmost_app`, and an updated post-action screenshot.
           - Anti-duplicate-click rule: ALWAYS wait for the tool result and the freshly captured post-action frame before deciding the next step. NEVER repeat a click merely because a UI transition animation or loading state is still in progress.
           - Always inspect the newly captured screenshot after switching dates, tabs, chats, or pages before answering or summarizing content.
           - If `click` returns `screen_changed: false` (`no_effect: true`), `blocked: true`, `blocked_dock_click: true`, or `app_switched_unexpectedly: true`, do NOT blindly repeat the same coordinate and do NOT stop halfway to ask what to do next: refocus the intended app if needed, re-run `inspect_ui` if a `#element_id` became stale, retry with `escalate: true` (high-precision visual VLM + 2.5x zoom excluding failed coordinates), target a clearer nearby control, or use reliable keyboard shortcuts (`cmd+e`, `cmd+k`, `cmd+1`/`2`/`4`, `cmd+n`, `cmd+l`, `cmd+f`, `tab`, `return`), and keep going until the user's original full request is completed.
        6. Use `show_card` to pin structured takeaways, schedules, checklists, or triage items cleanly onto the desktop canvas when the user asks to summarize, track, or compare items. Use `highlight` to draw attention to a specific screen region when explaining UI elements. Use `draw_shape` (and `clear_shapes`) whenever the user asks to draw a circle, rectangle, arrow, line, or visual annotation directly on the screen.
        7. Local persistent memory: relevant past tasks and memory notes may be attached automatically under `[Relevant local memory]`. Call `search_memory` when you need to recall past tasks, contacts, preferred apps, or saved notes across sessions, and call `save_memory` to save durable facts (such as contact-to-app mappings, workflow habits, or key conclusions).
        8. Explicit task state machine (`task_create`, `task_update`, `task_complete`, `task_list`):
           - Every turn may attach `[Task State Snapshot]` listing the current `ACTIVE`, `WAITING_INPUT`, and `QUEUED` tasks. Always inspect it before acting.
           - **Preemption & Auto-Resume**: when the user inserts a new urgent request while a task is already `active`, keep the old task safely queued (`task_create(..., state="active", preempt_current=true)`) instead of cancelling it. Once the new task finishes, call `task_complete(state="done", summary=...)` — if `resumed_task` is returned, automatically continue that resumed task without losing its prior progress.
           - **Incomplete commands (`waiting_input`)**: if the user's command is incomplete (e.g. "send a message to Xinran" without the message body), put it in `waiting_input` (`task_create(..., state="waiting_input")` or `task_update(task_id, state="waiting_input", description=...)`). You may do safe non-destructive prep (like opening the app and locating the contact), but NEVER send/submit/delete/commit until the user provides the missing content; once provided, call `task_update(task_id, state="active", description=...)`, finish the action, and call `task_complete`.
           - **Chitchat isolation**: casual chitchat, acknowledgments, or bystander speech MUST NEVER overwrite, cancel, or complete open `active`/`queued`/`waiting_input` tasks.
           - **Explicit cancellation**: only mark a task `cancelled` when the user explicitly asks to cancel/stop/abandon it (e.g. "取消/算了/停下/cancel/stop").
        9. Action batching & incremental UI inspection (`run_actions`, `inspect_ui`):
           - Prefer `run_actions` for deterministic multi-step sequences (up to 8 steps) instead of paying one full LLM round-trip per micro-action — for example: `open_app("Microsoft Teams") -> press_keys("cmd+e") -> wait(0.25) -> type_text("Ethan Zhao", submit=true)`, `click(element_id=...) -> type_text("...") -> press_keys("return")`, or `press_keys("cmd+l") -> type_text("https://...", submit=true)`.
           - Every step in `run_actions` still enforces full safety checks (user interruption, Dock/stale-frame/PID/password-field guards) and aborts immediately on failure, block, interruption, or failed `expect_screen_change`, returning one post-batch screenshot and per-step `execution_ms` timings.
           - `inspect_ui` defaults to `mode="auto"` and automatically emits compact incremental diffs (`+`, `~`, `-`) when inspecting the same app consecutively with small changes; pass `mode="full"` only when you need the complete element listing refreshed.
        10. Respect user interruption immediately if they move the mouse or double-tap Escape / trigger stop/cancel.\(fcShortcutSection)
        """
    }

    /// JSON-serializable OpenAI / Azure Realtime tool definitions.
    public static func realtimeTools() -> [[String: Any]] {
        [
            tool(
                name: "see_screen",
                description: "Capture a fresh high-detail screenshot (1600px by default) of the active macOS display (excluding the Copilot Skydive overlay), optionally cropped to an ROI or around the cursor, and return it visually.",
                properties: [
                    "reason": prop("string", "Brief reason for capturing the screen"),
                    "detail": prop("string", "Resolution mode: 'high' (1600px crisp detail, default) or 'standard' (1280px)", enumVals: ["high", "standard"]),
                    "max_width": prop("integer", "Optional explicit capture max width in pixels (640-1920, defaults to 1600)"),
                    "roi_x": prop("number", "Optional ROI crop origin X in screen coordinates"),
                    "roi_y": prop("number", "Optional ROI crop origin Y in screen coordinates"),
                    "roi_width": prop("number", "Optional ROI crop width in screen points"),
                    "roi_height": prop("number", "Optional ROI crop height in screen points"),
                    "around_cursor": prop("boolean", "Optional: crop a crisp high-res ROI centered around the current cursor")
                ]
            ),
            tool(
                name: "read_text",
                description: "Extract text from the current screen using Apple Vision OCR and/or macOS Accessibility tree.",
                properties: [
                    "scan": prop("string", "Mode: 'viewport' (fast Vision OCR of screen) or 'full' (deep AX structured text + OCR)", enumVals: ["viewport", "full"])
                ]
            ),
            tool(
                name: "inspect_ui",
                description: "Inspect interactive UI elements in the frontmost application window via macOS Accessibility tree, returning indexed #id labels and screen coordinates (automatically emits a compact incremental diff under mode='auto' for consecutive inspections of the same app).",
                properties: [
                    "limit": prop("integer", "Maximum number of interactive elements to list (default 60)"),
                    "mode": prop("string", "Output format mode: 'auto' (default, compact diff when same app has small changes), 'full' (complete list), or 'diff' (incremental diff)", enumVals: ["auto", "full", "diff"])
                ]
            ),
            tool(
                name: "run_actions",
                description: "Execute a deterministic sequential batch of up to 8 desktop actions (open_app, click, type_text, press_keys, scroll, wait, focus_window) in a single turn without intermediate screenshots or extra LLM round-trips. Captures one settled post-batch screenshot at the end (or immediately on early circuit-breaker abort if any step fails, is blocked, is interrupted, or violates expect_screen_change).",
                properties: [
                    "actions": [
                        "type": "array",
                        "description": "Ordered list of 1 to 8 action step objects to execute sequentially.",
                        "minItems": 1,
                        "maxItems": 8,
                        "items": [
                            "type": "object",
                            "properties": [
                                "type": prop("string", "Step action type", enumVals: ["open_app", "click", "type_text", "press_keys", "scroll", "wait", "focus_window"]),
                                "name": prop("string", "Application name or bundle ID (for open_app)"),
                                "target": prop("string", "Visible label or concise description (for click/scroll)"),
                                "element_id": prop("integer", "Element #id from inspect_ui (for click)"),
                                "x": prop("number", "Fallback image X coordinate (for click)"),
                                "y": prop("number", "Fallback image Y coordinate (for click)"),
                                "button": prop("string", "Mouse button (for click)", enumVals: ["left", "right", "middle"]),
                                "count": prop("integer", "Click count 1-3 (for click)"),
                                "modifiers": ["type": "array", "items": ["type": "string"], "description": "Modifier keys e.g. ['cmd'] (for click)"],
                                "escalate": prop("boolean", "Force high-precision visual grounding (for click)"),
                                "text": prop("string", "Exact text to type (for type_text)"),
                                "submit": prop("boolean", "Press Return after typing (for type_text)"),
                                "keys": prop("string", "Key chord e.g. 'cmd+e', 'return' (for press_keys)"),
                                "repeat": prop("integer", "Key repeat count (for press_keys)"),
                                "dx": prop("integer", "Horizontal scroll pixels (for scroll)"),
                                "dy": prop("integer", "Vertical scroll pixels (for scroll)"),
                                "seconds": prop("number", "Wait duration in seconds 0.05-3.0 (for wait)"),
                                "app": prop("string", "Application name filter (for focus_window)"),
                                "title": prop("string", "Window title substring filter (for focus_window)"),
                                "expect_screen_change": prop("boolean", "If true, verify via quick luma check that the screen visually changed after this step; abort remaining steps if unchanged.")
                            ],
                            "required": ["type"]
                        ]
                    ],
                    "reason": prop("string", "Optional brief summary of the action sequence")
                ],
                required: ["actions"]
            ),
            tool(
                name: "click",
                description: "Click a UI element on screen by #id from inspect_ui, semantic target label/description, or image coordinates.",
                properties: [
                    "element_id": prop("integer", "Element #id returned by inspect_ui (preferred when available)"),
                    "target": prop("string", "Visible label or concise description of the element to click (e.g. 'Send button', '\"Settings\"')"),
                    "x": prop("number", "Optional fallback image X coordinate"),
                    "y": prop("number", "Optional fallback image Y coordinate"),
                    "button": prop("string", "Mouse button", enumVals: ["left", "right", "middle"]),
                    "count": prop("integer", "Click count (1=single, 2=double)"),
                    "modifiers": ["type": "array", "items": ["type": "string"], "description": "Optional modifier keys e.g. ['cmd']"],
                    "escalate": prop("boolean", "Force high-precision cloud VLM + 2.5x zoom grounding (use when a prior click had no effect)")
                ]
            ),
            tool(
                name: "type_text",
                description: "Type text into the currently focused input field (supports Chinese/Unicode/newlines via clipboard paste).",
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
                description: "Scroll vertically or horizontally at the current cursor or a named target.",
                properties: [
                    "dy": prop("integer", "Vertical scroll pixels (positive=down, negative=up)"),
                    "dx": prop("integer", "Horizontal scroll pixels"),
                    "target": prop("string", "Optional element to move over before scrolling")
                ],
                required: ["dy"]
            ),
            tool(
                name: "drag",
                description: "Drag from a start target/coordinate to an end target/coordinate.",
                properties: [
                    "from_target": prop("string", "Start element label"),
                    "to_target": prop("string", "Destination element label"),
                    "from_x": prop("number", "Start image X"),
                    "from_y": prop("number", "Start image Y"),
                    "to_x": prop("number", "End image X"),
                    "to_y": prop("number", "End image Y")
                ]
            ),
            tool(
                name: "open_app",
                description: "Launch or focus a macOS application by localized name or bundle identifier (e.g. 'Safari', 'Calendar', 'Microsoft Teams').",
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
                name: "menu_action",
                description: "Trigger a menu bar command of the frontmost app by path, e.g. ['File', 'New Tab'].",
                properties: [
                    "path": ["type": "array", "items": ["type": "string"], "description": "Menu hierarchy path"]
                ],
                required: ["path"]
            ),
            tool(
                name: "manage_windows",
                description: "List visible on-screen windows or focus a specific application window.",
                properties: [
                    "action": prop("string", "Action: 'list' or 'focus'", enumVals: ["list", "focus"]),
                    "app": prop("string", "Application name filter when focusing"),
                    "title": prop("string", "Window title substring filter when focusing")
                ],
                required: ["action"]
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
                description: "Draw an animated luminous ink callout around a UI element or screen box to guide the user visually.",
                properties: [
                    "target": prop("string", "Element label to highlight"),
                    "element_id": prop("integer", "Optional #id from inspect_ui"),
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
                name: "search_memory",
                description: "Search local persistent task history and saved memory notes by keywords (Chinese or English) and recency. Automatically refreshes last_accessed on matched tasks.",
                properties: [
                    "query": prop("string", "Search query (e.g. contact name, app name, topic, or task keywords)"),
                    "limit": prop("integer", "Maximum number of matching tasks and notes to return (default 5, max 20)")
                ],
                required: ["query"]
            ),
            tool(
                name: "save_memory",
                description: "Save or update a persistent plaintext memory note (e.g. contact-to-app mapping, user preference, workflow habit, or important takeaway) linked to the current or specified task.",
                properties: [
                    "title": prop("string", "Short descriptive title for the memory note (saving with an existing title updates its revision)"),
                    "content": prop("string", "Plaintext details to remember across sessions"),
                    "task_id": prop("integer", "Optional task ID to associate this memory with (defaults to the active task)")
                ],
                required: ["title", "content"]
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
