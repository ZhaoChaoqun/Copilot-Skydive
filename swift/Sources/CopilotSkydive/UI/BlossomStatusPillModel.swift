import AppKit
import Combine
import Foundation

/// Visual mode for the minimalist status + always-visible Stop pill anchored beneath the 6-petal Blossom.
/// Intentionally NEVER renders raw ASR partial/final transcripts — only clean status labels or real concise task phrases.
public enum BlossomStatusPillMode: String, Equatable, Sendable {
    case hidden
    case listening
    case muted
    case working
}

/// Pure, unit-testable presentation model for the minimalist status pill beneath the Blossom.
public struct BlossomStatusPillPresentation: Equatable, Sendable {
    public let mode: BlossomStatusPillMode
    public let label: String
    public let showsUnmuteButton: Bool
    public let showsStopButton: Bool
    public let unmuteHelpText: String?
    public let stopHelpText: String

    public var isVisible: Bool {
        mode != .hidden && showsStopButton
    }

    public init(
        mode: BlossomStatusPillMode,
        label: String,
        showsUnmuteButton: Bool,
        showsStopButton: Bool,
        unmuteHelpText: String?,
        stopHelpText: String
    ) {
        self.mode = mode
        self.label = label
        self.showsUnmuteButton = showsUnmuteButton
        self.showsStopButton = showsStopButton
        self.unmuteHelpText = unmuteHelpText
        self.stopHelpText = stopHelpText
    }

    public static func resolve(
        hudMode: SkydiveHUDMode,
        isMuted: Bool,
        taskTitle: String,
        hasError: Bool,
        hotkeyLabel: String = EnvConfig.shared.voiceHotkeyDisplayLabel
    ) -> BlossomStatusPillPresentation {
        // Keep Stop (and Unmute when Muted) accessible even when `hasError == true`:
        // ComposerPanel expands downward for `errorMicroPill`, so the Status Pill anchors cleanly 8pt below it.
        _ = hasError

        switch hudMode {
        case .idleCapsule, .composing:
            return BlossomStatusPillPresentation(
                mode: .hidden,
                label: "",
                showsUnmuteButton: false,
                showsStopButton: false,
                unmuteHelpText: nil,
                stopHelpText: ""
            )

        case .listeningBlossom:
            if isMuted {
                return BlossomStatusPillPresentation(
                    mode: .muted,
                    label: "Muted",
                    showsUnmuteButton: true,
                    showsStopButton: true,
                    unmuteHelpText: "取消静音",
                    stopHelpText: "停止语音 (\(hotkeyLabel))"
                )
            }
            return BlossomStatusPillPresentation(
                mode: .listening,
                label: "Listening",
                showsUnmuteButton: false,
                showsStopButton: true,
                unmuteHelpText: nil,
                stopHelpText: "停止语音 (\(hotkeyLabel))"
            )

        case .workingBlossom:
            let cleanTitle = BlossomStatusPillModel.formatTaskTitle(taskTitle)
            return BlossomStatusPillPresentation(
                mode: .working,
                label: cleanTitle.isEmpty ? "Working" : cleanTitle,
                showsUnmuteButton: false,
                showsStopButton: true,
                unmuteHelpText: nil,
                stopHelpText: "中断当前任务 (双击 Esc)"
            )
        }
    }
}

/// Dedicated lightweight leaf observable holding the real concise current task phrase for the
/// Working Blossom status pill. Isolated from top-level `AppState` so task-title updates never
/// fan out `AppState.objectWillChange` to unrelated overlays.
@MainActor
public final class BlossomStatusPillModel: ObservableObject {
    public nonisolated static let maxTaskTitleCharacters = 28

    public private(set) var taskTitle: String = ""
    public private(set) var hasProseTitleForCurrentResponse: Bool = false
    public private(set) var revision: UInt64 = 0
    internal let taskTitleDidChange = PassthroughSubject<String, Never>()

    public init() {}

    /// Collapses whitespace/newlines to a single concise first-line phrase capped at `maxCharacters`
    /// so the status pill stays calm and compact without multi-line jumping.
    public nonisolated static func formatTaskTitle(
        _ raw: String,
        maxCharacters: Int = maxTaskTitleCharacters
    ) -> String {
        let firstLine = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""

        var cleaned = firstLine
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        while cleaned.hasPrefix("- ") || cleaned.hasPrefix("• ") || cleaned.hasPrefix("* ") {
            cleaned = String(cleaned.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !cleaned.isEmpty else { return "" }

        let limit = max(6, maxCharacters)
        guard cleaned.count > limit else { return cleaned }
        return String(cleaned.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// Maps a real executed `SkydiveAppEvent.Command` into a concise, honest status phrase
    /// (never fabricating steps), returning `nil` for silent pacing/bookkeeping commands.
    public nonisolated static func commandActionLabel(for command: SkydiveAppEvent.Command) -> String? {
        switch command.kind {
        case .click:
            return "Clicking"
        case .move:
            return "Moving pointer"
        case .scroll:
            return "Scrolling"
        case .text:
            return "Typing"
        case .press:
            return "Pressing key"
        case .hotkey:
            if let name = command.hotkeyName, SymbolicHotKey.parse(name) == .spotlight {
                return "Opening Spotlight"
            }
            return "Pressing hotkey"
        case .hold:
            return "Holding input"
        case .release:
            return "Releasing input"
        case .inspect:
            return "Inspecting screen"
        case .confirm:
            return "Waiting to confirm"
        case .box, .rect, .fill, .line, .circle, .arc, .polyline, .platter, .label, .canvas, .ink:
            return "Annotating"
        case .annotationsClear:
            return "Clearing annotations"
        case .sleep, .angle, .confirmCancel, .stop, .hangup, .canvasList, .taskActivate, .taskDismiss, .taskFinish:
            return nil
        }
    }

    /// Marks the start of a new model response step and clears any prior step's title
    /// so stale prose or an earlier step's command label never carries over.
    public func beginResponseTurn() {
        _ = clearTaskTitle()
    }

    /// Sets the concise working phrase directly from real model prose narration.
    @discardableResult
    public func setProseTaskTitle(_ rawText: String) -> Bool {
        let formatted = Self.formatTaskTitle(rawText)
        guard !formatted.isEmpty else { return false }
        hasProseTitleForCurrentResponse = true
        guard taskTitle != formatted else { return false }
        objectWillChange.send()
        taskTitle = formatted
        revision &+= 1
        taskTitleDidChange.send(formatted)
        return true
    }

    /// Sets a concise fallback action phrase from a real executing command when no prose title
    /// has arrived for the current model response yet.
    @discardableResult
    public func setCommandTaskTitle(for command: SkydiveAppEvent.Command) -> Bool {
        guard !hasProseTitleForCurrentResponse else { return false }
        guard let label = Self.commandActionLabel(for: command) else { return false }
        guard taskTitle != label else { return false }
        objectWillChange.send()
        taskTitle = label
        revision &+= 1
        taskTitleDidChange.send(label)
        return true
    }

    /// Sets an explicit concise phrase (used for demo showcase or tests).
    @discardableResult
    public func setTaskTitle(_ rawText: String?) -> Bool {
        let formatted = rawText.map { Self.formatTaskTitle($0) } ?? ""
        if formatted.isEmpty {
            return clearTaskTitle()
        }
        hasProseTitleForCurrentResponse = true
        guard taskTitle != formatted else { return false }
        objectWillChange.send()
        taskTitle = formatted
        revision &+= 1
        taskTitleDidChange.send(formatted)
        return true
    }

    @discardableResult
    public func clearTaskTitle() -> Bool {
        hasProseTitleForCurrentResponse = false
        guard !taskTitle.isEmpty else { return false }
        objectWillChange.send()
        taskTitle = ""
        revision &+= 1
        taskTitleDidChange.send("")
        return true
    }
}

/// Pure, unit-testable layout & hit-testing geometry for the two-panel minimalist Status + Stop pill:
/// 1. `BlossomStatusPillFloatingPanel` (permanently click-through `ignoresMouseEvents == true`) renders
///    the Liquid Glass pill & label with lush unclipped ambient shadow.
/// 2. `BlossomStatusControlsFloatingPanel` (`ignoresMouseEvents == false`, exact tight button bounds,
///    zero transparent padding, circular `hitTest(_:)` filter) hosts ONLY the Stop (and Unmute) buttons
///    pixel-aligned inside the trailing slot of the pill so surrounding space NEVER blocks desktop clicks.
public enum BlossomStatusPillLayout {
    public static let pillHeight: CGFloat = 32
    public static let controlDiameter: CGFloat = 22
    public static let controlsSpacing: CGFloat = 5
    public static let leadingPadding: CGFloat = 13
    public static let textToControlsSpacing: CGFloat = 8
    public static let trailingPadding: CGFloat = 5
    public static let minPillWidth: CGFloat = 94
    public static let maxPillWidth: CGFloat = 268
    public static let panelPadX: CGFloat = 16
    public static let panelPadY: CGFloat = 12
    public static let gapBelowBlossom: CGFloat = 8
    public static let labelFontSize: CGFloat = 12.5

    /// Tight contact shadow applied to the status pill in place of `SkydiveLiquidGlassModifier`'s
    /// oversized `ambientShadow(radius: 16, y: 7)`. Its full 2σ blur tail (`offsetY + 2 * radius = 7.5pt`)
    /// sits strictly inside `panelPadY` (`12pt`) and `panelPadX` (`16pt`), preventing hard-clipped
    /// rectangular grey shadow edges beneath the pill.
    public static let pillShadowRadius: CGFloat = 3.0
    public static let pillShadowOffsetY: CGFloat = 1.5
    public static let pillShadowTailMultiplier: CGFloat = 2.0

    public static var pillShadowHorizontalReach: CGFloat {
        pillShadowRadius * pillShadowTailMultiplier
    }

    public static var pillShadowTopReach: CGFloat {
        max(0, pillShadowRadius * pillShadowTailMultiplier - pillShadowOffsetY)
    }

    public static var pillShadowBottomReach: CGFloat {
        pillShadowOffsetY + pillShadowRadius * pillShadowTailMultiplier
    }

    public struct Metrics: Equatable, Sendable {
        public let pillSize: CGSize
        public let labelWidth: CGFloat
        public let controlsSize: CGSize
        public let unmuteRectInControls: CGRect?
        public let stopRectInControls: CGRect

        public init(
            pillSize: CGSize,
            labelWidth: CGFloat,
            controlsSize: CGSize,
            unmuteRectInControls: CGRect?,
            stopRectInControls: CGRect
        ) {
            self.pillSize = pillSize
            self.labelWidth = labelWidth
            self.controlsSize = controlsSize
            self.unmuteRectInControls = unmuteRectInControls
            self.stopRectInControls = stopRectInControls
        }
    }

    public static func labelFont() -> NSFont {
        NSFont.systemFont(ofSize: labelFontSize, weight: .medium)
    }

    public static func measure(for presentation: BlossomStatusPillPresentation) -> Metrics {
        let d = controlDiameter
        let controlsWidth: CGFloat = presentation.showsUnmuteButton
            ? (d * 2 + controlsSpacing)
            : d
        let controlsSize = CGSize(width: controlsWidth, height: d)

        let unmuteRect: CGRect? = presentation.showsUnmuteButton
            ? CGRect(x: 0, y: 0, width: d, height: d)
            : nil
        let stopOriginX: CGFloat = presentation.showsUnmuteButton ? (d + controlsSpacing) : 0
        let stopRect = CGRect(x: stopOriginX, y: 0, width: d, height: d)

        let chromeWidth = leadingPadding + textToControlsSpacing + controlsWidth + trailingPadding
        let maxLabelWidth = max(24, maxPillWidth - chromeWidth)
        let measuredLabelWidth = ceil(
            NSAttributedString(
                string: presentation.label,
                attributes: [.font: labelFont()]
            ).size().width
        )
        let clampedLabelWidth = min(maxLabelWidth, max(24, measuredLabelWidth))
        let totalPillWidth = ceil(min(maxPillWidth, max(minPillWidth, chromeWidth + clampedLabelWidth)))

        return Metrics(
            pillSize: CGSize(width: totalPillWidth, height: pillHeight),
            labelWidth: clampedLabelWidth,
            controlsSize: controlsSize,
            unmuteRectInControls: unmuteRect,
            stopRectInControls: stopRect
        )
    }

    /// Fixed outer size of the permanently click-through glass pill panel (zero window-resize jitter).
    public static func pillPanelSize() -> CGSize {
        CGSize(
            width: maxPillWidth + panelPadX * 2,
            height: pillHeight + panelPadY * 2
        )
    }

    /// Computes the AppKit screen rect for the click-through status pill panel centered beneath `composerFrame`.
    public static func pillPanelFrame(
        forComposerPanelFrame composerFrame: CGRect,
        visibleFrame: CGRect?,
        composerPadBottom: CGFloat = ComposerPanelController.Metrics.padBottom
    ) -> CGRect {
        let size = pillPanelSize()
        var originX = round(composerFrame.midX - size.width * 0.5)
        let visibleBlossomBottomY = composerFrame.minY + composerPadBottom
        var originY = round(visibleBlossomBottomY - gapBelowBlossom - pillHeight - panelPadY)

        if let visible = visibleFrame {
            let minX = visible.minX - panelPadX + 8
            let maxX = visible.maxX - size.width + panelPadX - 8
            if minX <= maxX {
                originX = min(max(originX, minX), maxX)
            }
            let minY = visible.minY - panelPadY + 8
            if originY < minY {
                originY = minY
            }
        }
        return CGRect(origin: CGPoint(x: originX, y: originY), size: size)
    }

    /// Computes the exact AppKit screen rect of the visible pill inside `pillPanelFrame`.
    public static func visiblePillFrame(
        in pillPanelFrame: CGRect,
        metrics: Metrics
    ) -> CGRect {
        let originX = round(pillPanelFrame.midX - metrics.pillSize.width * 0.5)
        let originY = round(pillPanelFrame.minY + panelPadY)
        return CGRect(origin: CGPoint(x: originX, y: originY), size: metrics.pillSize)
    }

    /// Computes the exact tight AppKit screen rect for the interactive controls panel (`Stop` or `Unmute + Stop`)
    /// seated seamlessly inside the trailing edge of the visible status pill with zero surrounding padding.
    public static func controlsPanelFrame(
        forPillPanelFrame pillPanelFrame: CGRect,
        metrics: Metrics
    ) -> CGRect {
        let visiblePill = visiblePillFrame(in: pillPanelFrame, metrics: metrics)
        let originX = round(visiblePill.maxX - trailingPadding - metrics.controlsSize.width)
        let originY = round(visiblePill.minY + (visiblePill.height - metrics.controlsSize.height) * 0.5)
        return CGRect(origin: CGPoint(x: originX, y: originY), size: metrics.controlsSize)
    }

    /// Exact circular hit-test inside the controls panel's local coordinate space.
    /// Returns `true` ONLY when `point` hits the visible Stop circle or visible Unmute circle.
    public static func isPointInInteractiveControl(
        _ point: CGPoint,
        metrics: Metrics
    ) -> Bool {
        if containsCircle(rect: metrics.stopRectInControls, point: point) {
            return true
        }
        if let unmuteRect = metrics.unmuteRectInControls,
           containsCircle(rect: unmuteRect, point: point) {
            return true
        }
        return false
    }

    private static func containsCircle(rect: CGRect, point: CGPoint) -> Bool {
        let radius = min(rect.width, rect.height) * 0.5
        let dx = point.x - rect.midX
        let dy = point.y - rect.midY
        return (dx * dx + dy * dy) <= (radius * radius)
    }
}
