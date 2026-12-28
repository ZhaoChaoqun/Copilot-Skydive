import Carbon
import CoreGraphics
import Foundation

/// Desktop actions that must wait while a spoken correction is being resolved.
enum VoiceCommitRisk {
    private static let spotlightExemptLock = NSLock()
    private static var spotlightExemptPermitCounts: [ObjectIdentifier: Int] = [:]

    /// Returns `true` when `target` is an agent-opened Spotlight window (`.spotlightHotkey`).
    static func isAgentOpenedSpotlightTarget(_ target: ExpectedKeyboardTarget?) -> Bool {
        if case .spotlight(intent: .spotlightHotkey) = target {
            return true
        }
        return false
    }

    /// Returns `true` for unmodified Return/Enter keys that launch/switch apps in Spotlight
    /// (reversible navigation rather than destructive message submission).
    static func isSpotlightLaunchEnter(keyCode: CGKeyCode, flags: CGEventFlags) -> Bool {
        guard Int(keyCode) == kVK_Return || Int(keyCode) == kVK_ANSI_KeypadEnter else {
            return false
        }
        return flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty
    }

    /// Scopes the agent-opened Spotlight Enter exemption to `permit` across off-main
    /// `VirtualInput.performOffMain` calls (`ExecutionPermit.current`).
    static func withSpotlightEnterExemption<T>(
        for permit: ExecutionPermit?,
        enabled: Bool,
        operation: () async throws -> T
    ) async rethrows -> T {
        guard enabled, let permit else {
            return try await operation()
        }
        let id = ObjectIdentifier(permit)
        spotlightExemptLock.withLock {
            spotlightExemptPermitCounts[id, default: 0] += 1
        }
        defer {
            spotlightExemptLock.withLock {
                if let count = spotlightExemptPermitCounts[id] {
                    if count <= 1 {
                        spotlightExemptPermitCounts.removeValue(forKey: id)
                    } else {
                        spotlightExemptPermitCounts[id] = count - 1
                    }
                }
            }
        }
        return try await operation()
    }

    private static var isCurrentPermitSpotlightEnterExempt: Bool {
        guard let permit = ExecutionPermit.current else { return false }
        let id = ObjectIdentifier(permit)
        return spotlightExemptLock.withLock {
            (spotlightExemptPermitCounts[id] ?? 0) > 0
        }
    }

    static func requiresBarrier(mouseButton: SkydiveAppEvent.MouseButton) -> Bool {
        // Clicks have no target label. A primary click could activate Send or Confirm.
        mouseButton == .left
    }

    static func requiresBarrier(
        keyCode: CGKeyCode,
        flags: CGEventFlags,
        expectedKeyboardTarget: ExpectedKeyboardTarget? = nil
    ) -> Bool {
        if (isAgentOpenedSpotlightTarget(expectedKeyboardTarget) || isCurrentPermitSpotlightEnterExempt),
           isSpotlightLaunchEnter(keyCode: keyCode, flags: flags) {
            return false
        }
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
        requiresBarrier(command, activeModifierFlags: [], expectedKeyboardTarget: nil)
    }

    static func requiresBarrier(
        _ command: SkydiveAppEvent.Command,
        activeModifierFlags: CGEventFlags,
        expectedKeyboardTarget: ExpectedKeyboardTarget? = nil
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
            let spotlightTarget = (command.kind == .press) ? expectedKeyboardTarget : nil
            return requiresBarrier(keyCode: key.keyCode, flags: flags, expectedKeyboardTarget: spotlightTarget)
        case .text:
            // Structured text can include CR/LF, which the executor posts as Return.
            return DesktopText.tokenizeTypeText(command.text ?? "").contains(.returnKey)
        default:
            return false
        }
    }
}
