import Foundation

/// Typed errors and verbatim Tier 3 `"Use ..."` usage hints aligned 1:1 with original ChatGPT Skydive `DesktopControlError`.
public enum DesktopControlError: Error, Equatable, LocalizedError, Sendable {
    // MARK: - Pointer & Motion
    case useMoveSyntax
    case invalidMoveCoordinates
    case absoluteCoordinatesOutOfPicture
    case invalidMoveSpeed
    case invalidMouseButton
    case invalidScrollArguments
    case invalidMouseAngle
    case mouseAngleRequiresLocalCursor
    case mouseCoordinatesUnavailable
    case pointerOutsideActiveDisplay
    case pointerChangedDisplays
    case mouseMoveTooLarge
    case mouseMoveMustEndWithinDisplay

    // MARK: - Keyboard, Text & Hotkeys
    case keyAlreadyHeld(String)
    case mouseButtonAlreadyHeld
    case mouseButtonNotHeld
    case useReleaseBeforeText
    case useReleaseBeforeHotkey
    case useReleaseBeforeConfirm
    case oversizedTextCommand
    case unsupportedHotkey
    case symbolicHotkeysDisabled
    case keyUnavailableInLayout(String)
    case cannotCreateKeyboardEvent
    case cannotCreateMouseEvent
    case cannotClearModifierKey
    case cannotClearHeldInputs(String)

    // MARK: - Timing, Confirm, Inspect & Tasks
    case invalidSleepSyntax
    case invalidDuration
    case confirmRequiresPositiveDuration
    case confirmRequiresAbsoluteCoordinates
    case confirmRequiresLocalMac
    case reviewPending
    case reviewExpired
    case reviewInProgress
    case clearTakesNoArguments
    case inspectTakesNoArguments
    case invalidTaskID
    case noTaskSessionAvailable

    // MARK: - Drawings, Labels & Canvases
    case unknownDrawingCommand
    case drawingSyntax(kind: String)
    case invalidFontName
    case ambiguousDrawingIDAcrossCanvases(String)
    case ambiguousDrawingIDDesktopAndCanvas(String)
    case targetWindowNotVisible
    case selectedDisplayUnavailable
    case annotationChangedCheckFreshPicture

    // MARK: - Ink
    case startWithAbsolutePoint
    case unknownInkTool
    case unexpectedInkColor
    case supplyAtLeastOneDrawingPoint
    case oneStartingPointPerLabel
    case positionBgBeforeDown
    case invalidBgMove
    case invalidInkSpeed
    case invalidBgAction
    case bgUpTakesNoArguments
    case invalidUpSyntax
    case inactiveInkTool(requested: InkTool, active: InkTool?)
    case invalidSelectionClipboard
    case bgOffTakesNoArguments
    case invalidBgOn
    case invalidText1Syntax
    case liftSelectionFirst
    case selectionRejectsAttributes
    case noScreenAvailableForInk

    // MARK: - Generic Protocol, Permissions & Safety
    case unsupportedCommand(String)
    case invalidCommandArgument(String?)
    case invalidLineBreak
    case expectedSkydiveAppCommand
    case expectedOneDesktopAction
    case accessibilityBlocked
    case secureInputActive
    case safetyBlocked(String)
    case keyboardTargetBlocked(
        deliveryState: KeyboardDeliveryState,
        reason: KeyboardTargetBlockReason,
        detail: String
    )
    case userInputConflict(String)
    case withheldBeforeDispatch
    case partiallyDispatchedOutcomeUnknown(String)
    case executionFailed(String)

    public var errorDescription: String? {
        switch self {
        // Pointer & Motion
        case .useMoveSyntax:
            return "Use move X,Y [SPEED]."
        case .invalidMoveCoordinates:
            return "Use moveX,Y with two finite coordinates. Absolute coordinates must be within the picture."
        case .absoluteCoordinatesOutOfPicture:
            return "Absolute mouse coordinates must be within the picture. Use + or - in move for relative offsets."
        case .invalidMoveSpeed:
            return "Move speed must be finite and at least 1 desktop point per second."
        case .invalidMouseButton:
            return "Choose left, right, or middle for a mouse button."
        case .invalidScrollArguments:
            return "Use scrollDY or scrollDY,DX with integer pixels."
        case .invalidMouseAngle:
            return "Mouse angle must be between -360 and 360 degrees."
        case .mouseAngleRequiresLocalCursor:
            return "Mouse angle requires a local model cursor."
        case .mouseCoordinatesUnavailable:
            return "Mouse coordinates are unavailable."
        case .pointerOutsideActiveDisplay:
            return "The pointer is outside the active display. Use an absolute move on the main view first."
        case .pointerChangedDisplays:
            return "The pointer changed displays. Wait for a fresh picture."
        case .mouseMoveTooLarge:
            return "Mouse move is too large. Use smaller steps."
        case .mouseMoveMustEndWithinDisplay:
            return "Mouse move must end within a display."

        // Keyboard, Text & Hotkeys
        case .keyAlreadyHeld(let key):
            return "\(key) is already held. Use release before tapping it."
        case .mouseButtonAlreadyHeld:
            return "Mouse button is already held."
        case .mouseButtonNotHeld:
            return "Mouse button is not held."
        case .useReleaseBeforeText:
            return "Use release before text when any keys or modifiers are held."
        case .useReleaseBeforeHotkey:
            return "Use release before a symbolic hotkey when keys or mouse buttons are held."
        case .useReleaseBeforeConfirm:
            return "Use release before confirm."
        case .oversizedTextCommand:
            return "Oversized text command."
        case .unsupportedHotkey:
            return "Unsupported Skydive hotkey."
        case .symbolicHotkeysDisabled:
            return "Symbolic hotkeys are disabled. Enable them in Skydive Settings for the local Mac."
        case .keyUnavailableInLayout(let key):
            return "\(key) is unavailable in the current keyboard layout. Use text for literal text."
        case .cannotCreateKeyboardEvent:
            return "macOS could not create a keyboard event."
        case .cannotCreateMouseEvent:
            return "macOS could not create a mouse event."
        case .cannotClearModifierKey:
            return "macOS could not clear a modifier key."
        case .cannotClearHeldInputs(let detail):
            return "Could not clear held keys and mouse buttons: \(detail)"

        // Timing, Confirm, Inspect & Tasks
        case .invalidSleepSyntax:
            return "Use sleep or sleep MILLISECONDS [hard]."
        case .invalidDuration:
            return "Duration must be a finite, non-negative number of milliseconds."
        case .confirmRequiresPositiveDuration:
            return "Use confirm MILLISECONDS X,Y with a positive duration."
        case .confirmRequiresAbsoluteCoordinates:
            return "Use confirm MILLISECONDS X,Y with absolute picture coordinates."
        case .confirmRequiresLocalMac:
            return "The confirm command requires the local Mac."
        case .reviewPending:
            return "A review is pending. Click or press a key when ready, or use confirm cancel to dismiss it."
        case .reviewExpired:
            return "The pending confirmation review expired without explicit user approval (NOT executed; await fresh user instruction or confirm cancel)."
        case .reviewInProgress:
            return "The review is still in progress. Check the next picture."
        case .clearTakesNoArguments:
            return "Use clear or clear id NAME [canvas CID]."
        case .inspectTakesNoArguments:
            return "inspect takes no arguments."
        case .invalidTaskID:
            return "Invalid task ID."
        case .noTaskSessionAvailable:
            return "No task session is available."

        // Drawings, Labels & Canvases
        case .unknownDrawingCommand:
            return "Unknown drawing command."
        case .drawingSyntax(let kind):
            return Self.drawingUsageHint(for: kind)
        case .invalidFontName:
            return "Use an installed font family or PostScript name without quotes, colons, or control characters."
        case .ambiguousDrawingIDAcrossCanvases(let id):
            return "\(id) is ambiguous across canvases. Use unique drawing IDs."
        case .ambiguousDrawingIDDesktopAndCanvas(let id):
            return "\(id) exists on both the desktop and a canvas. Use unique drawing IDs."
        case .targetWindowNotVisible:
            return "The target window is no longer visible."
        case .selectedDisplayUnavailable:
            return "The selected display is no longer available."
        case .annotationChangedCheckFreshPicture:
            return "Annotation changed. Check a fresh picture before clicking."

        // Ink
        case .startWithAbsolutePoint:
            return "Start with an absolute point."
        case .unknownInkTool:
            return "Unknown ink tool."
        case .unexpectedInkColor:
            return "Unexpected ink color."
        case .supplyAtLeastOneDrawingPoint:
            return "Supply at least one drawing point."
        case .oneStartingPointPerLabel:
            return "Use one starting point per label."
        case .positionBgBeforeDown:
            return "Position bg with move before down."
        case .invalidBgMove:
            return "Use bg move [@SPEED] X,Y. Set color and width with bg down."
        case .invalidInkSpeed:
            return "Use @1 to @10000 on pens, bg or erase."
        case .invalidBgAction:
            return "Use bg on [COLOR] or bg off for text backgrounds. Marker actions are move, down and up."
        case .bgUpTakesNoArguments:
            return "Use bg up without arguments."
        case .invalidUpSyntax:
            return "Use up or up X,Y."
        case .inactiveInkTool(let requested, let active):
            if let active, active != requested {
                return "\(requested.rawValue) was not down; \(active.rawValue) was active when the command was rejected."
            }
            return "No active ink stroke to lift. Do not retry move or up. Start a new gesture with absolute coordinates."
        case .invalidSelectionClipboard:
            return "Use selection copy, selection cut or selection paste [X,Y]."
        case .bgOffTakesNoArguments:
            return "Use bg off without arguments."
        case .invalidBgOn:
            return "Use bg on [COLOR]."
        case .invalidText1Syntax:
            return "Use text1 [COLOR] [SIZE] X,Y:TEXT. Only text1 accepts text."
        case .liftSelectionFirst:
            return "Lift selection before cutting, copying or pasting."
        case .selectionRejectsAttributes:
            return "Selection does not accept color, size or speed."
        case .noScreenAvailableForInk:
            return "No screen is available for ink."

        // Generic Protocol, Permissions & Safety
        case .unsupportedCommand(let command):
            if command.lowercased() == "drag" {
                return "Unsupported Skydive command drag. Compose drags with move X1,Y1, hold left|right|middle, move X2,Y2 [SPEED], then release."
            }
            return "Unsupported Skydive command \(command)"
        case .invalidCommandArgument(let detail):
            return detail ?? "Invalid Skydive command argument."
        case .invalidLineBreak:
            return "Invalid line break in a Skydive command."
        case .expectedSkydiveAppCommand:
            return "Expected a Skydive app command."
        case .expectedOneDesktopAction:
            return "Expected one desktop action."
        case .accessibilityBlocked:
            return "macOS is blocking keyboard and mouse events. Allow Skydive in System Settings > Privacy & Security > Accessibility, then reconnect."
        case .secureInputActive:
            return "Secure input is active in macOS. Keyboard injection is blocked until the password field loses focus."
        case .safetyBlocked(let detail):
            return "Blocked by safety policy: \(detail)"
        case .keyboardTargetBlocked(let deliveryState, let reason, let detail):
            return "Keyboard target guard blocked (\(reason.rawValue), delivery_state=\(deliveryState.rawValue)): \(detail) Do not blindly replay; check a fresh screenshot."
        case .userInputConflict(let detail):
            return "User input conflict: \(detail)"
        case .withheldBeforeDispatch:
            return "Input withheld before dispatch while spoken correction is being resolved."
        case .partiallyDispatchedOutcomeUnknown(let detail):
            return "Input was interrupted mid-operation; partial outcome is unknown: \(detail)"
        case .executionFailed(let detail):
            return "Could not perform \(detail)"
        }
    }

    /// Returns the verbatim Tier 3 drawing usage hint for a drawing primitive.
    public static func drawingUsageHint(for kind: String) -> String {
        let commonSuffix = " Coordinates and circle radius must be inside the picture. Width and size must be positive finite numbers. COLOR is a color name, #RRGGBB, or #RRGGBBAA."
        switch kind.lowercased() {
        case "box", "rect", "fill":
            return "\(kind.lowercased()) X1,Y1,X2,Y2 [COLOR] [fill COLOR] [stroke COLOR] [width N] [id NAME]; nonempty top-left to bottom-right inside the picture." + commonSuffix
        case "line":
            return "line X1,Y1,X2,Y2 [COLOR] [stroke COLOR] [width N] [id NAME]; different endpoints inside the picture." + commonSuffix
        case "circle":
            return "circle CX,CY,R [COLOR] [fill COLOR] [stroke COLOR] [width N] [id NAME]." + commonSuffix
        case "arc":
            return "arc CX,CY,R,START,END [COLOR] [stroke COLOR] [width N] [id NAME]." + commonSuffix
        case "polyline":
            return "polyline X1,Y1 X2,Y2 ... [COLOR] [stroke COLOR] [width N] [id NAME]; at least two different points." + commonSuffix
        case "platter":
            return "platter X1,Y1,X2,Y2 [tint COLOR] [radius N] [id NAME]; nonempty corners, radius is nonnegative." + commonSuffix
        case "label":
            let styles = LabelFontStyle.allCases.map(\.rawValue).joined(separator: ", ")
            return "label X,Y [COLOR] [style STYLE | size N] [font \"NAME\"] [emphasized] [id NAME] : TEXT. STYLE is \(styles)." + commonSuffix
        default:
            return "Unknown drawing command."
        }
    }
}
