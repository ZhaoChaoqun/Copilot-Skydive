import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

/// All 34 macOS Symbolic HotKeys aligned 1:1 with original ChatGPT Skydive (`hotkey <NAME>`).
/// Reads the user's live macOS shortcut bindings via `CopySymbolicHotKeys` (falling back to standard
/// Apple defaults / `CoreDockSendNotification` for `show_desktop`).
public enum SymbolicHotKey: String, CaseIterable, Codable, Hashable, Sendable {
    case focusMenuBar = "focus_menu_bar"
    case focusDock = "focus_dock"
    case focusNextWindow = "focus_next_window"
    case focusToolbar = "focus_toolbar"
    case focusFloatingWindow = "focus_floating_window"
    case toggleFullKeyboardAccess = "toggle_full_keyboard_access"
    case focusNextControl = "focus_next_control"
    case toggleZoom = "toggle_zoom"
    case zoomIn = "zoom_in"
    case zoomOut = "zoom_out"
    case invertScreen = "invert_screen"
    case toggleZoomSmoothing = "toggle_zoom_smoothing"
    case increaseContrast = "increase_contrast"
    case decreaseContrast = "decrease_contrast"
    case focusApplicationWindow = "focus_application_window"
    case screenshot = "screenshot"
    case screenshotToClipboard = "screenshot_to_clipboard"
    case screenshotRegion = "screenshot_region"
    case screenshotRegionToClipboard = "screenshot_region_to_clipboard"
    case missionControl = "mission_control"
    case applicationWindows = "application_windows"
    case showDesktop = "show_desktop"
    case toggleDockAutohide = "toggle_dock_autohide"
    case focusStatusItems = "focus_status_items"
    case toggleVoiceOver = "toggle_voice_over"
    case previousInputSource = "previous_input_source"
    case nextInputSource = "next_input_source"
    case spotlight = "spotlight"
    case spotlightWindow = "spotlight_window"
    case spaceLeft = "space_left"
    case spaceRight = "space_right"
    case help = "help"
    case lookUpWord = "look_up_word"
    case characterViewer = "character_viewer"

    /// Apple Symbolic HotKey ID in `com.apple.symbolichotkeys` / `CopySymbolicHotKeys`.
    public var appleSymbolicHotKeyID: Int {
        switch self {
        case .focusMenuBar: return 7
        case .focusDock: return 8
        case .focusNextWindow: return 9
        case .focusToolbar: return 10
        case .focusFloatingWindow: return 11
        case .toggleFullKeyboardAccess: return 12
        case .focusNextControl: return 13
        case .toggleZoom: return 15
        case .zoomIn: return 17
        case .zoomOut: return 19
        case .invertScreen: return 21
        case .toggleZoomSmoothing: return 23
        case .increaseContrast: return 25
        case .decreaseContrast: return 26
        case .focusApplicationWindow: return 27
        case .screenshot: return 28
        case .screenshotToClipboard: return 29
        case .screenshotRegion: return 30
        case .screenshotRegionToClipboard: return 31
        case .missionControl: return 32
        case .applicationWindows: return 33
        case .showDesktop: return 36
        case .toggleDockAutohide: return 52
        case .focusStatusItems: return 57
        case .toggleVoiceOver: return 59
        case .previousInputSource: return 60
        case .nextInputSource: return 61
        case .spotlight: return 64
        case .spotlightWindow: return 65
        case .spaceLeft: return 79
        case .spaceRight: return 81
        case .help: return 98
        case .lookUpWord: return 162
        case .characterViewer: return 164
        }
    }

    /// Standard macOS fallback `(keyCode, flags)` when `CopySymbolicHotKeys` omits an entry.
    public var fallbackKeystroke: (keyCode: CGKeyCode, flags: CGEventFlags) {
        switch self {
        case .focusMenuBar:
            return (120, .maskControl) // Ctrl+F2
        case .focusDock:
            return (99, .maskControl) // Ctrl+F3
        case .focusNextWindow:
            return (118, .maskControl) // Ctrl+F4
        case .focusToolbar:
            return (96, .maskControl) // Ctrl+F5
        case .focusFloatingWindow:
            return (97, .maskControl) // Ctrl+F6
        case .toggleFullKeyboardAccess:
            return (98, .maskControl) // Ctrl+F7
        case .focusNextControl:
            return (48, .maskControl) // Ctrl+Tab
        case .toggleZoom:
            return (28, [.maskAlternate, .maskCommand]) // Opt+Cmd+8
        case .zoomIn:
            return (24, [.maskAlternate, .maskCommand]) // Opt+Cmd+=
        case .zoomOut:
            return (27, [.maskAlternate, .maskCommand]) // Opt+Cmd+-
        case .invertScreen:
            return (28, [.maskControl, .maskAlternate, .maskCommand]) // Ctrl+Opt+Cmd+8
        case .toggleZoomSmoothing:
            return (42, [.maskAlternate, .maskCommand]) // Opt+Cmd+\
        case .increaseContrast:
            return (47, [.maskControl, .maskAlternate, .maskCommand]) // Ctrl+Opt+Cmd+.
        case .decreaseContrast:
            return (43, [.maskControl, .maskAlternate, .maskCommand]) // Ctrl+Opt+Cmd+,
        case .focusApplicationWindow:
            return (50, .maskCommand) // Cmd+`
        case .screenshot:
            return (20, [.maskCommand, .maskShift]) // Cmd+Shift+3
        case .screenshotToClipboard:
            return (20, [.maskControl, .maskCommand, .maskShift]) // Ctrl+Cmd+Shift+3
        case .screenshotRegion:
            return (21, [.maskCommand, .maskShift]) // Cmd+Shift+4
        case .screenshotRegionToClipboard:
            return (21, [.maskControl, .maskCommand, .maskShift]) // Ctrl+Cmd+Shift+4
        case .missionControl:
            return (126, .maskControl) // Ctrl+Up
        case .applicationWindows:
            return (125, .maskControl) // Ctrl+Down
        case .showDesktop:
            return (103, []) // F11 (also uses CoreDockSendNotification)
        case .toggleDockAutohide:
            return (2, [.maskAlternate, .maskCommand]) // Opt+Cmd+D
        case .focusStatusItems:
            return (100, .maskControl) // Ctrl+F8
        case .toggleVoiceOver:
            return (96, .maskCommand) // Cmd+F5
        case .previousInputSource:
            return (49, .maskControl) // Ctrl+Space
        case .nextInputSource:
            return (49, [.maskControl, .maskAlternate]) // Ctrl+Opt+Space
        case .spotlight:
            return (49, .maskCommand) // Cmd+Space
        case .spotlightWindow:
            return (49, [.maskAlternate, .maskCommand]) // Opt+Cmd+Space
        case .spaceLeft:
            return (123, .maskControl) // Ctrl+Left
        case .spaceRight:
            return (124, .maskControl) // Ctrl+Right
        case .help:
            return (44, [.maskCommand, .maskShift]) // Cmd+Shift+/
        case .lookUpWord:
            return (2, [.maskControl, .maskCommand]) // Ctrl+Cmd+D
        case .characterViewer:
            return (49, [.maskControl, .maskCommand]) // Ctrl+Cmd+Space
        }
    }

    public static func parse(_ raw: String) -> SymbolicHotKey? {
        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        return SymbolicHotKey(rawValue: normalized)
    }
}

/// Reads and executes macOS Symbolic HotKeys using `CopySymbolicHotKeys` with safe fallback.
public enum SymbolicHotKeyDispatcher {
    public struct ResolvedBinding: Equatable, Sendable {
        public let keyCode: CGKeyCode
        public let flags: CGEventFlags
        public let enabled: Bool
        public let fromSystemTable: Bool

        public init(keyCode: CGKeyCode, flags: CGEventFlags, enabled: Bool, fromSystemTable: Bool) {
            self.keyCode = keyCode
            self.flags = flags
            self.enabled = enabled
            self.fromSystemTable = fromSystemTable
        }
    }

    /// Reads the live macOS symbolic hotkey table via `CopySymbolicHotKeys`, returning the binding for `hotkey` if present.
    public static func resolveBinding(for hotkey: SymbolicHotKey) -> ResolvedBinding {
        var unmanagedArray: Unmanaged<CFArray>?
        let status = CopySymbolicHotKeys(&unmanagedArray)
        if status == noErr, let cfArray = unmanagedArray?.takeRetainedValue() as? [[String: Any]] {
            let targetID = hotkey.appleSymbolicHotKeyID
            let idKey = kHISymbolicHotKeyCode
            let modKey = kHISymbolicHotKeyModifiers
            let enabledKey = kHISymbolicHotKeyEnabled
            for entry in cfArray {
                // `CopySymbolicHotKeys` returns dictionaries keyed by `kHISymbolicHotKeyCode`, `kHISymbolicHotKeyModifiers`, `kHISymbolicHotKeyEnabled`, and `"SymbolicHotKeyID"` / `kHISymbolicHotKeyID` depending on macOS version.
                let entryID = (entry["SymbolicHotKeyID"] as? Int)
                    ?? (entry["id"] as? Int)
                    ?? (entry[kHISymbolicHotKeyID] as? Int)
                guard entryID == targetID else { continue }
                let enabled = (entry[enabledKey] as? Bool) ?? true
                if let keyCodeInt = entry[idKey] as? Int,
                   let modInt = entry[modKey] as? Int,
                   keyCodeInt >= 0, keyCodeInt <= Int(UInt16.max) {
                    let flags = cgEventFlags(fromCarbonModifiers: UInt32(bitPattern: Int32(truncatingIfNeeded: modInt)))
                    return ResolvedBinding(
                        keyCode: CGKeyCode(keyCodeInt),
                        flags: flags,
                        enabled: enabled,
                        fromSystemTable: true
                    )
                }
            }
        }

        // Secondary lookup from user defaults domain `com.apple.symbolichotkeys` (mirrors macOS System Settings storage).
        if let domain = UserDefaults.standard.persistentDomain(forName: "com.apple.symbolichotkeys"),
           let dict = domain["AppleSymbolicHotKeys"] as? [String: Any],
           let entry = dict[String(hotkey.appleSymbolicHotKeyID)] as? [String: Any] {
            let enabled = (entry["enabled"] as? Bool) ?? true
            if let value = entry["value"] as? [String: Any],
               let params = value["parameters"] as? [Int],
               params.count >= 3,
               params[1] >= 0, params[1] <= Int(UInt16.max) {
                let keyCode = CGKeyCode(params[1])
                let rawFlags = UInt64(bitPattern: Int64(params[2]))
                let cgFlags = CGEventFlags(rawValue: rawFlags).intersection([
                    .maskCommand, .maskShift, .maskAlternate, .maskControl, .maskSecondaryFn
                ])
                return ResolvedBinding(
                    keyCode: keyCode,
                    flags: cgFlags,
                    enabled: enabled,
                    fromSystemTable: true
                )
            }
        }

        let fb = hotkey.fallbackKeystroke
        return ResolvedBinding(keyCode: fb.keyCode, flags: fb.flags, enabled: true, fromSystemTable: false)
    }

    private static let kHISymbolicHotKeyID = "kHISymbolicHotKeyID"

    private static func cgEventFlags(fromCarbonModifiers modifiers: UInt32) -> CGEventFlags {
        var flags: CGEventFlags = []
        if (modifiers & UInt32(cmdKey)) != 0 || (modifiers & UInt32(CGEventFlags.maskCommand.rawValue)) != 0 {
            flags.insert(.maskCommand)
        }
        if (modifiers & UInt32(shiftKey)) != 0 || (modifiers & UInt32(CGEventFlags.maskShift.rawValue)) != 0 {
            flags.insert(.maskShift)
        }
        if (modifiers & UInt32(optionKey)) != 0 || (modifiers & UInt32(CGEventFlags.maskAlternate.rawValue)) != 0 {
            flags.insert(.maskAlternate)
        }
        if (modifiers & UInt32(controlKey)) != 0 || (modifiers & UInt32(CGEventFlags.maskControl.rawValue)) != 0 {
            flags.insert(.maskControl)
        }
        return flags
    }
}
