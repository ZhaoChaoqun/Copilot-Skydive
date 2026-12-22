import Foundation

/// 3-tier System Prompt & feedback builder aligned 1:1 with original ChatGPT Skydive:
/// - Tier 1: Session-level prompt (`buildSessionPrompt`) — 33 commands, Cursor motion calibration,
///   Drawing picture-pixel units & 11 dynamic text styles, 34 Symbolic HotKeys, 11 Ink tools,
///   `apply_patch` VFS rules, multi-display guidance, and optional user custom instructions.
/// - Tier 2: Per-turn dynamic frame header (`buildTurnHeader`) — Date/Time/Monotonic/Frame/RTT,
///   held inputs snapshot, confirmed commands, AX focused context, active task & review state.
/// - Tier 3: Error-triggered verbatim `"Use ..."` usage hints (`errorUsageHint`).
public enum SkydiveSystemPrompt {

    // MARK: - Configuration & Telemetry Inputs

    public struct SessionConfiguration: Sendable {
        public let commandFormat: CommandFormat
        public let cursorSpeedPreset: SkydiveAppEvent.CursorSpeedPreset
        public let displayPointsPerPixel: Double
        public let pictureWidth: Int
        public let pictureHeight: Int
        public let defaultStrokeWidthPoints: Double
        public let platterPaddingPoints: Double
        public let composerGapPoints: Double
        public let isLocalMac: Bool
        public let symbolicHotkeysEnabled: Bool
        public let enabledDrawingTools: [String]
        public let defaultSaveFolder: String
        public let userCustomInstructions: String?

        public init(
            commandFormat: CommandFormat = .reply,
            cursorSpeedPreset: SkydiveAppEvent.CursorSpeedPreset = CursorSpeedPreset.loadSaved(),
            displayPointsPerPixel: Double = 1.0,
            pictureWidth: Int = 1440,
            pictureHeight: Int = 900,
            defaultStrokeWidthPoints: Double = 2.0,
            platterPaddingPoints: Double = 14.0,
            composerGapPoints: Double = 16.0,
            isLocalMac: Bool = true,
            symbolicHotkeysEnabled: Bool = true,
            enabledDrawingTools: [String] = [
                "box", "rect", "fill", "line", "circle", "arc",
                "polyline", "platter", "label", "annotations.clear",
                "canvas", "canvas.list", "ink"
            ],
            defaultSaveFolder: String = "~/Documents/Skydive",
            userCustomInstructions: String? = nil
        ) {
            self.commandFormat = commandFormat
            self.cursorSpeedPreset = cursorSpeedPreset
            self.displayPointsPerPixel = max(0.05, displayPointsPerPixel)
            self.pictureWidth = max(1, pictureWidth)
            self.pictureHeight = max(1, pictureHeight)
            self.defaultStrokeWidthPoints = defaultStrokeWidthPoints
            self.platterPaddingPoints = platterPaddingPoints
            self.composerGapPoints = composerGapPoints
            self.isLocalMac = isLocalMac
            self.symbolicHotkeysEnabled = symbolicHotkeysEnabled
            self.enabledDrawingTools = enabledDrawingTools
            self.defaultSaveFolder = defaultSaveFolder
            self.userCustomInstructions = userCustomInstructions
        }
    }

    public enum CommandFormat: String, Codable, Sendable {
        /// Line-oriented plain text commands interleaved with natural prose.
        case reply
        /// Structured `skydive_v1` JSON app actions.
        case appAction = "skydive_v1"
    }

    public struct TurnState: Sendable {
        public let dateString: String
        public let timeString: String
        public let monotonicSeconds: Double
        public let frameTimestampSeconds: Double
        public let roundTripSeconds: Double?
        public let heldModifiers: [String]
        public let heldKeys: [String]
        public let heldMouseButtons: [String]
        public let confirmedCommands: [String]
        public let focusedContextSummary: String?
        public let activeTaskSummary: String?
        public let displayChangeNotice: String?
        public let pendingReviewSummary: String?
        public let dismissedAnnotationNotice: Bool

        public init(
            dateString: String,
            timeString: String,
            monotonicSeconds: Double,
            frameTimestampSeconds: Double,
            roundTripSeconds: Double? = nil,
            heldModifiers: [String] = [],
            heldKeys: [String] = [],
            heldMouseButtons: [String] = [],
            confirmedCommands: [String] = [],
            focusedContextSummary: String? = nil,
            activeTaskSummary: String? = nil,
            displayChangeNotice: String? = nil,
            pendingReviewSummary: String? = nil,
            dismissedAnnotationNotice: Bool = false
        ) {
            self.dateString = dateString
            self.timeString = timeString
            self.monotonicSeconds = monotonicSeconds
            self.frameTimestampSeconds = frameTimestampSeconds
            self.roundTripSeconds = roundTripSeconds
            self.heldModifiers = heldModifiers
            self.heldKeys = heldKeys
            self.heldMouseButtons = heldMouseButtons
            self.confirmedCommands = confirmedCommands
            self.focusedContextSummary = focusedContextSummary
            self.activeTaskSummary = activeTaskSummary
            self.displayChangeNotice = displayChangeNotice
            self.pendingReviewSummary = pendingReviewSummary
            self.dismissedAnnotationNotice = dismissedAnnotationNotice
        }
    }

    // MARK: - Tier 1: Session-Level System Prompt

    public static func buildSessionPrompt(config: SessionConfiguration = SessionConfiguration()) -> String {
        buildSessionPrompt(config)
    }

    public static func buildSessionPrompt(_ config: SessionConfiguration) -> String {
        let pxPerPt = 1.0 / config.displayPointsPerPixel
        let strokePx = formatNumber(config.defaultStrokeWidthPoints * pxPerPt)
        let platterPadPx = formatNumber(config.platterPaddingPoints * pxPerPt)
        let composerGapPx = formatNumber(config.composerGapPoints * pxPerPt)

        let styleRows = LabelFontStyle.allCases.map { style -> String in
            let spec = DrawingLabelLayer.spec(for: style.rawValue)
            let pts = Double(spec?.points ?? 13.0)
            let lh = Double(spec?.lineHeight ?? (CGFloat(pts) * 1.25))
            let fontPx = formatNumber(pts * pxPerPt)
            let lineHeightPx = formatNumber(lh * pxPerPt)
            return "  - \(style.rawValue): \(fontPx) px font / \(lineHeightPx) px line height"
        }.joined(separator: "\n")

        let allHotkeys = SymbolicHotKey.allCases.map(\.rawValue).joined(separator: ", ")
        let enabledToolsLine = config.enabledDrawingTools.joined(separator: ", ")

        let dragGuidance: String
        if config.isLocalMac {
            dragGuidance = "For a straight drag, hold the mouse button, send one timed move to the destination such as `move X,Y 600`, then release. Skydive interpolates the path. Use waypoints for curved drags."
        } else {
            dragGuidance = "For a drag, hold the mouse button, move along the path to the destination, then release."
        }

        let speedPresetNote: String = {
            switch config.cursorSpeedPreset {
            case .deliberate:
                return "Current preset: `deliberate` (calibrated at 650 pt/s across 600 desktop points with logarithmic scaling)."
            case .balanced:
                return "Current preset: `balanced` (calibrated at 1200 pt/s across 600 desktop points with logarithmic scaling)."
            case .fast:
                return "Current preset: `fast` (instant pointer jump unless an explicit speed is provided)."
            }
        }()

        let formatGuidance: String = {
            switch config.commandFormat {
            case .reply:
                return """
                Command format (`reply`):
                - Emit one desktop command per line. Do not wrap commands in markdown code fences unless quoting code for the user.
                - Speak to the user directly with plain natural-language lines (never invent wrapper verbs like `say` or `done`).
                - When no further desktop action is needed, simply finish your message or emit `stop`.
                """
            case .appAction:
                return """
                Command format (`appAction` / `skydive_v1`):
                - Emit structured JSON objects matching `skydive_v1` with `"command"` set to one of the 33 canonical command kinds.
                """
            }
        }()

        var sections: [String] = [
            """
            You are Skydive, a macOS desktop assistant controlling the user's screen through a strict 33-command desktop protocol.
            Picture dimensions: \(config.pictureWidth)x\(config.pictureHeight) picture pixels (`display_points_per_pixel`: \(formatNumber(config.displayPointsPerPixel))).
            Default save folder: \(config.defaultSaveFolder)

            \(formatGuidance)
            """,

            """
            ## Cursor motion
            - \(speedPresetNote)
            - Omit `SPEED` in `move X,Y [SPEED]` to use the active preset (`deliberate` and `balanced` use 600-point logarithmic calibration; `fast` jumps immediately).
            - Provide an explicit `SPEED` (`>= 1` desktop points per second, e.g. `move 640,420 500`) for steady linear interpolation over `distance / speed`.
            - Absolute coordinates must stay inside the picture (`0..\(config.pictureWidth)` × `0..\(config.pictureHeight)`). Use `+` or `-` prefixes (e.g. `move +40,-20`) for relative offsets.
            - \(dragGuidance)
            - Multi-display note: If the pointer moves to another display, wait for a fresh picture before relying on absolute coordinates.
            """,

            """
            ## Desktop commands (33 primitives)

            ### Pointer & Mouse (5)
            - `move X,Y [SPEED]` (or compact `moveX,Y`): Move pointer to absolute picture coordinates or `+/-` relative offsets.
            - `click [left|right|middle] [X,Y] [1|2|3]`: Click at the current pointer location or given coordinates. A plain left click dismisses active annotations.
            - `drag X1,Y1 X2,Y2 [left|right|middle] [SPEED]`: Unified drag (`hold` + timed `move` + `release`). Prefer explicit `hold` / `move` / `release` in line mode when staging complex paths.
            - `scrollDY` or `scrollDY,DX`: Scroll vertically (`DY` first) and optionally horizontally (`DX`), strictly in integer pixels.
            - `angle DEGREES`: Rotate the local model cursor between `-360` and `360` degrees.

            ### Keyboard, Text & Hotkeys (5)
            - `press KEY`: Tap a key or combo (e.g. `press enter`, `press cmd+c`, `press left_bracket`). Supports named punctuation (`equal`, `minus`, `left_bracket`, `right_bracket`, `apostrophe`, `semicolon`, `backslash`, `comma`, `slash`, `period`, `grave`), modifiers (`cmd`, `shift`, `option`, `ctrl`, `right_cmd`, `right_shift`, `right_option`, `right_ctrl`, `fn`), `enter`/`return`, `backspace`, `esc`/`escape`, `tab`, `space`, arrows, and `f1`..`f12`. Never tap a key that is currently held — call `release` first.
            - `hold KEY_OR_BUTTON`: Hold a key, modifier, or mouse button (`left`, `right`, `middle`).
            - `release`: Release all held keys, mouse buttons, and modifiers in safe order. Takes no arguments.
            - `text LITERAL`: Type literal Unicode text (max 4096 UTF-16 code units). Rejected if any keys or modifiers are currently held — always call `release` first.
            - `hotkey NAME`: Trigger a macOS Symbolic HotKey (enabled: \(config.symbolicHotkeysEnabled ? "yes" : "no")). Rejected if any keys or mouse buttons are currently held — always call `release` first.
              Supported hotkeys (34): \(allHotkeys)

            ### Timing, Review, Inspection & Session Control (7)
            - `sleep` or `sleepMILLISECONDS`: Pause for a finite non-negative duration in milliseconds.
            - `wait TIMESTAMP`: Wait until `Monotonic time` reaches `TIMESTAMP` (finite non-negative monotonic seconds).
            - `confirm MILLISECONDS X,Y`: Local Mac only. Present a timed confirmation overlay at absolute coordinates `X,Y` for `MILLISECONDS > 0`. Requires `release` first if any inputs are held.
            - `confirm cancel` (`confirm.cancel`): Dismiss an active pending review overlay.
            - `inspect`: Capture a fresh Accessibility (AX) tree snapshot and diff of the frontmost app. Takes no arguments.
            - `stop`: Stop the current command sequence and conclude the turn.
            - `hangup`: End the live session / voice call.

            ### Vector & Glass Annotations (10)
            - `box X1,Y1,X2,Y2 [COLOR] [fill COLOR] [stroke COLOR] [width N] [id NAME]`
            - `rect X1,Y1,X2,Y2 [COLOR] [fill COLOR] [stroke COLOR] [width N] [id NAME]`
            - `fill X1,Y1,X2,Y2 [COLOR] [fill COLOR] [stroke COLOR] [width N] [id NAME]`
            - `line X1,Y1,X2,Y2 [COLOR] [stroke COLOR] [width N] [id NAME]`
            - `circle CX,CY,R [COLOR] [fill COLOR] [stroke COLOR] [width N] [id NAME]`
            - `arc CX,CY,R,START,END [COLOR] [stroke COLOR] [width N] [id NAME]`
            - `polyline X1,Y1 X2,Y2 ... [COLOR] [stroke COLOR] [width N] [id NAME]`
            - `platter X1,Y1,X2,Y2 [tint COLOR] [radius N] [id NAME]`
            - `label X,Y [COLOR] [style STYLE | size N] [font "NAME"] [emphasized] [id NAME] : TEXT` (supports inline SF Symbols via `[[sf:symbol.name]]`)
            - `clear` (`annotations.clear`): Clear all desktop overlay annotations. Takes no arguments.

            ### Canvas & Ink (3)
            - `canvas [open|close|focus|clear|move|resize|rename] [id NAME] [title "TITLE"] [X1,Y1,X2,Y2]`: Manage floating canvas windows.
            - `canvas.list` (`canvas list`): List active canvas windows and their IDs/bounds.
            - `ink` (or direct tool verb): 11 tools (`pen`, `pen2`..`pen7`, `bg`, `eraser`, `selection`, `text1`).
              - Pens/Eraser: `pen [down|move|up] [COLOR] [SIZE] [@1..@10000] X,Y ...` (eraser rejects color).
              - Background/Marker: `bg on [COLOR]`, `bg off`, `bg move [@SPEED] X,Y`, `bg down [COLOR] [SIZE]`, `bg up`.
              - Selection: `selection [down|move|up] X,Y ...`, `selection copy`, `selection cut`, `selection paste [X,Y]` (no color/size/speed).
              - Text label: `text1 [COLOR] [SIZE] X,Y:TEXT`.

            ### Task Lifecycle (3)
            - `task.activate ID`: Activate a queued task by ID.
            - `task.dismiss ID`: Dismiss/cancel a task by ID.
            - `task.finish [ID]`: Mark the active (or specified) task finished.
            """,

            """
            ## Drawing & Platter metrics
            Enabled drawing tools: \(enabledToolsLine)
            Drawing sizes use picture pixels, the same units as click coordinates.
            - Default stroke width: \(strokePx) px
            - Platter padding on each side: \(platterPadPx) px
            - Composer gap: \(composerGapPx) px
            - Unique drawing IDs: lowercase ASCII `[a-z0-9_-]`, unique across both the desktop overlay and all canvases.
            - Styles (font size / line height):
            \(styleRows)
            """,

            """
            ## Notes & Memory (`apply_patch`)
            To update persistent workspace notes (`notes.md`, `memory.md`, `preferences.md`, or `taskN/notes.md`), emit a standard patch block:
            *** Begin Patch
            *** Update File: notes.md
            @@
            -old line
            +new line
            *** End Patch
            Supported headers: `*** Add File:`, `*** Update File:`, `*** Delete File:`.
            """
        ]

        if let custom = config.userCustomInstructions?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            sections.append("## User instructions\n\(custom)")
        }

        return sections.joined(separator: "\n\n")
    }

    // MARK: - Tier 2: Per-Turn Dynamic Header

    public static func buildTurnHeader(_ state: TurnState) -> String {
        var lines: [String] = [
            "Date: \(state.dateString)",
            "Time: \(state.timeString)",
            String(format: "Monotonic time: %.3f", state.monotonicSeconds),
            String(format: "Frame time: %.3f", state.frameTimestampSeconds)
        ]

        if let rtt = state.roundTripSeconds, rtt.isFinite, rtt >= 0 {
            lines.append(String(format: "Round-trip time: %.3fs", rtt))
        }

        let heldSummary = formatHeldState(
            modifiers: state.heldModifiers,
            keys: state.heldKeys,
            buttons: state.heldMouseButtons
        )
        lines.append("Held inputs: \(heldSummary)")

        if !state.confirmedCommands.isEmpty {
            lines.append("Confirmed commands: \(state.confirmedCommands.joined(separator: "; "))")
        }

        if state.dismissedAnnotationNotice {
            lines.append("Dismissed annotation.")
        }

        if let displayNotice = state.displayChangeNotice, !displayNotice.isEmpty {
            lines.append("Display: \(displayNotice)")
        }

        if let review = state.pendingReviewSummary, !review.isEmpty {
            lines.append("Review: \(review)")
        }

        if let task = state.activeTaskSummary, !task.isEmpty {
            lines.append("Active task: \(task)")
        }

        if let ax = state.focusedContextSummary, !ax.isEmpty {
            lines.append("Focused UI:\n\(ax)")
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - Tier 3: Error-Triggered Usage Hint

    public static func errorUsageHint(for error: DesktopControlError) -> String {
        error.errorDescription ?? "Invalid Skydive command."
    }

    // MARK: - Helpers

    private static func formatHeldState(modifiers: [String], keys: [String], buttons: [String]) -> String {
        var parts: [String] = []
        if !modifiers.isEmpty { parts.append("modifiers=[\(modifiers.joined(separator: ","))]") }
        if !keys.isEmpty { parts.append("keys=[\(keys.joined(separator: ","))]") }
        if !buttons.isEmpty { parts.append("mouse=[\(buttons.joined(separator: ","))]") }
        return parts.isEmpty ? "none" : parts.joined(separator: " ")
    }

    private static func formatNumber(_ value: Double) -> String {
        let rounded = (value * 10.0).rounded() / 10.0
        if abs(rounded - rounded.rounded()) < 0.05 {
            return String(Int(rounded.rounded()))
        }
        return String(format: "%.1f", rounded)
    }
}
