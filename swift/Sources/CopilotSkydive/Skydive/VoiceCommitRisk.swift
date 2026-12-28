import Carbon
import CoreGraphics

/// Desktop actions that must wait while a spoken correction is being resolved.
enum VoiceCommitRisk {
    static func requiresBarrier(mouseButton: SkydiveAppEvent.MouseButton) -> Bool {
        // Clicks have no target label. A primary click could activate Send or Confirm.
        mouseButton == .left
    }

    static func requiresBarrier(keyCode: CGKeyCode, flags: CGEventFlags) -> Bool {
        switch Int(keyCode) {
        case kVK_Return, kVK_ANSI_KeypadEnter, kVK_Delete, kVK_ForwardDelete:
            return true
        case kVK_ANSI_D:
            return flags.contains([.maskCommand, .maskShift]) // Mail: Send
        case kVK_ANSI_S:
            return flags == .maskAlternate // Alt+S: Send in Outlook
        default:
            return false
        }
    }

    static func requiresBarrier(_ command: SkydiveAppEvent.Command) -> Bool {
        requiresBarrier(command, activeModifierFlags: [])
    }

    static func requiresBarrier(
        _ command: SkydiveAppEvent.Command,
        activeModifierFlags: CGEventFlags
    ) -> Bool {
        switch command.kind {
        case .confirm:
            return true
        case .click:
            return requiresBarrier(mouseButton: command.button ?? .left)
        case .hold, .press:
            let token = command.keyToken ?? ""
            if command.kind == .hold,
               let button = command.button ?? SkydiveAppEvent.MouseButton.parse(token) {
                // Guard mouse-down; release must always be able to finish a gesture.
                return requiresBarrier(mouseButton: button)
            }
            guard let chord = try? DesktopText.Layout.parseChord(token), let key = chord.key else {
                return false
            }
            let flags = chord.modifierFlags.union(activeModifierFlags)
            return requiresBarrier(keyCode: key.keyCode, flags: flags)
        case .text:
            // Structured text can include CR/LF, which the executor posts as Return.
            return DesktopText.tokenizeTypeText(command.text ?? "").contains(.returnKey)
        default:
            return false
        }
    }
}
