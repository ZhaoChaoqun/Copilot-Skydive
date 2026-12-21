import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

// MARK: - VoiceHotkeySpec CGEventFlags Conversion

public extension VoiceHotkeySpec {
    /// Converts Carbon modifier bitmask (`cmdKey`, `optionKey`, `shiftKey`, `controlKey`)
    /// into CoreGraphics `CGEventFlags` for `CGEventTap` matching.
    var cgEventModifierFlags: CGEventFlags {
        var flags: CGEventFlags = []
        if (carbonModifiers & UInt32(cmdKey)) != 0 {
            flags.insert(.maskCommand)
        }
        if (carbonModifiers & UInt32(optionKey)) != 0 {
            flags.insert(.maskAlternate)
        }
        if (carbonModifiers & UInt32(shiftKey)) != 0 {
            flags.insert(.maskShift)
        }
        if (carbonModifiers & UInt32(controlKey)) != 0 {
            flags.insert(.maskControl)
        }
        return flags
    }
}

// MARK: - Pure Hotkey Matcher

/// Pure, allocation-free matcher for `CGEvent` keyboard events against registered global hotkey bindings.
public struct GlobalHotKeyMatcher: Equatable, Sendable {
    public struct Binding: Equatable, Sendable {
        public let id: UInt32
        public let keyCode: UInt32
        public let modifiers: CGEventFlags
        public let label: String

        public init(
            id: UInt32,
            keyCode: UInt32,
            modifiers: CGEventFlags,
            label: String
        ) {
            self.id = id
            self.keyCode = keyCode
            self.modifiers = modifiers.intersection(GlobalHotKeyMatcher.relevantModifiers)
            self.label = label
        }

        /// Carbon modifier bitmask derived from `modifiers` for fallback `RegisterEventHotKey` registration.
        public var carbonModifiers: UInt32 {
            var carbon: UInt32 = 0
            if modifiers.contains(.maskCommand) {
                carbon |= UInt32(cmdKey)
            }
            if modifiers.contains(.maskAlternate) {
                carbon |= UInt32(optionKey)
            }
            if modifiers.contains(.maskShift) {
                carbon |= UInt32(shiftKey)
            }
            if modifiers.contains(.maskControl) {
                carbon |= UInt32(controlKey)
            }
            return carbon
        }
    }

    public enum MatchResult: Equatable, Sendable {
        case passThrough
        case triggerAndSwallow(Binding)
        case swallowOnly
    }

    /// Primary modifier mask; ignores noise flags like CapsLock (`.maskAlphaShift`),
    /// Fn (`.maskSecondaryFn`), and NumericPad (`.maskNumericPad`).
    public static let relevantModifiers: CGEventFlags = [
        .maskCommand,
        .maskAlternate,
        .maskShift,
        .maskControl
    ]

    public let bindings: [Binding]

    public init(bindings: [Binding]) {
        self.bindings = bindings
    }

    /// Evaluates a `keyDown` event in O(bindings.count) with zero heap allocations.
    public func match(
        keyCode: UInt32,
        flags: CGEventFlags,
        isAutoRepeat: Bool
    ) -> MatchResult {
        let normalizedFlags = flags.intersection(Self.relevantModifiers)
        for binding in bindings where binding.keyCode == keyCode && binding.modifiers == normalizedFlags {
            return isAutoRepeat ? .swallowOnly : .triggerAndSwallow(binding)
        }
        return .passThrough
    }
}

// MARK: - Cross-Backend Deduplicator

/// Suppresses duplicate hotkey triggers for the same binding ID within a short window
/// (default `150 ms`) so `CGEventTap` and the Carbon fallback never double-fire.
public final class GlobalHotKeyDeduplicator: @unchecked Sendable {
    public static let defaultWindow: TimeInterval = 0.150

    private let window: TimeInterval
    private let clock: @Sendable () -> TimeInterval
    private let lock = NSLock()
    private var lastTriggeredAt: [UInt32: TimeInterval] = [:]

    public init(
        window: TimeInterval = defaultWindow,
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.window = max(0.0, window)
        self.clock = clock
    }

    /// Returns `true` when `id` is allowed to trigger now (recording the timestamp),
    /// or `false` when it was already triggered within `window` seconds.
    public func shouldTrigger(id: UInt32) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let now = clock()
        if let previous = lastTriggeredAt[id] {
            let elapsed = now - previous
            // Small epsilon prevents IEEE-754 boundary rounding (e.g. 1.15 - 1.0 = 0.1499999999999999)
            // from suppressing a trigger at exact `window`.
            if elapsed >= 0.0 && (elapsed + 1e-9) < window {
                return false
            }
        }
        lastTriggeredAt[id] = now
        return true
    }

    public func reset() {
        lock.lock()
        lastTriggeredAt.removeAll()
        lock.unlock()
    }
}

// MARK: - Read-Only Hotkey Conflict Detector

/// Describes a detected conflict between a Copilot Skydive global hotkey and a macOS system
/// shortcut or popular third-party launcher. Strictly read-only (never mutates system plists).
public struct GlobalHotKeyConflict: Equatable, Sendable {
    public enum Source: String, Equatable, Sendable {
        case macOSSymbolicHotKey = "macos_symbolic_hotkey"
        case raycast = "raycast"
        case claudeDesktop = "claude_desktop"
    }

    public let bindingID: UInt32
    public let bindingLabel: String
    public let source: Source
    public let ownerDisplayName: String
    public let detail: String

    public init(
        bindingID: UInt32,
        bindingLabel: String,
        source: Source,
        ownerDisplayName: String,
        detail: String
    ) {
        self.bindingID = bindingID
        self.bindingLabel = bindingLabel
        self.source = source
        self.ownerDisplayName = ownerDisplayName
        self.detail = detail
    }
}

/// Inspects enabled macOS symbolic hotkeys (`CopySymbolicHotKeys`) and read-only preferences
/// for Raycast (`com.raycast.macos`) and Claude Desktop (`com.anthropic.claudefordesktop`).
public enum GlobalHotKeyConflictDetector {
    public struct SymbolicHotKeyEntry: Equatable, Sendable {
        public let keyCode: UInt32
        public let carbonModifiers: UInt32
        public let isEnabled: Bool

        public init(keyCode: UInt32, carbonModifiers: UInt32, isEnabled: Bool) {
            self.keyCode = keyCode
            self.carbonModifiers = carbonModifiers
            self.isEnabled = isEnabled
        }
    }

    public struct EnvironmentSnapshot: Equatable, Sendable {
        public let symbolicHotKeys: [SymbolicHotKeyEntry]
        public let raycastGlobalHotkey: String?
        public let claudeDesktopShortcut: String?

        public init(
            symbolicHotKeys: [SymbolicHotKeyEntry] = [],
            raycastGlobalHotkey: String? = nil,
            claudeDesktopShortcut: String? = nil
        ) {
            self.symbolicHotKeys = symbolicHotKeys
            self.raycastGlobalHotkey = raycastGlobalHotkey
            self.claudeDesktopShortcut = claudeDesktopShortcut
        }
    }

    private static let primaryCarbonModifierMask = UInt32(cmdKey | optionKey | shiftKey | controlKey)
    private static let claudeShortcutKeys = [
        "quickEntryShortcut",
        "claude_desktop_shortcut",
        "claude_desktop_crtcut"
    ]

    /// Captures a live, read-only snapshot of macOS symbolic hotkeys and launcher shortcuts.
    /// Note: `CopySymbolicHotKeys` is documented as not thread-safe; call from the main thread.
    public static func captureLiveSnapshot() -> EnvironmentSnapshot {
        var symbolicEntries: [SymbolicHotKeyEntry] = []
        var hotKeysRef: Unmanaged<CFArray>?
        if CopySymbolicHotKeys(&hotKeysRef) == noErr,
           let rawEntries = hotKeysRef?.takeRetainedValue() as? [[String: Any]] {
            symbolicEntries.reserveCapacity(rawEntries.count)
            for dict in rawEntries {
                let isEnabled = (dict[kHISymbolicHotKeyEnabled] as? Bool) ?? false
                guard let codeNum = dict[kHISymbolicHotKeyCode] as? NSNumber,
                      let modsNum = dict[kHISymbolicHotKeyModifiers] as? NSNumber,
                      codeNum.int64Value >= 0,
                      modsNum.int64Value >= 0 else {
                    continue
                }
                let keyCode = UInt32(truncatingIfNeeded: codeNum.uint64Value)
                let mods = UInt32(truncatingIfNeeded: modsNum.uint64Value) & primaryCarbonModifierMask
                symbolicEntries.append(
                    SymbolicHotKeyEntry(
                        keyCode: keyCode,
                        carbonModifiers: mods,
                        isEnabled: isEnabled
                    )
                )
            }
        }

        let raycastRaw = UserDefaults(suiteName: "com.raycast.macos")?
            .string(forKey: "raycastGlobalHotkey")

        var claudeRaw: String? = nil
        if let claudeDefaults = UserDefaults(suiteName: "com.anthropic.claudefordesktop") {
            for key in claudeShortcutKeys {
                if let value = claudeDefaults.string(forKey: key),
                   !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    claudeRaw = value
                    break
                }
            }
        }

        return EnvironmentSnapshot(
            symbolicHotKeys: symbolicEntries,
            raycastGlobalHotkey: raycastRaw,
            claudeDesktopShortcut: claudeRaw
        )
    }

    /// Detects conflicts between `bindings` and the provided (or live) environment snapshot.
    public static func detectConflicts(
        for bindings: [GlobalHotKeyMatcher.Binding],
        in snapshot: EnvironmentSnapshot = captureLiveSnapshot()
    ) -> [GlobalHotKeyConflict] {
        var conflicts: [GlobalHotKeyConflict] = []

        let raycastParsed = parseLauncherShortcut(snapshot.raycastGlobalHotkey)
        let claudeParsed = parseLauncherShortcut(snapshot.claudeDesktopShortcut)

        for binding in bindings {
            let expectedCarbonMods = binding.carbonModifiers & primaryCarbonModifierMask
            if snapshot.symbolicHotKeys.contains(where: { entry in
                entry.isEnabled
                    && entry.keyCode == binding.keyCode
                    && (entry.carbonModifiers & primaryCarbonModifierMask) == expectedCarbonMods
            }) {
                conflicts.append(
                    GlobalHotKeyConflict(
                        bindingID: binding.id,
                        bindingLabel: binding.label,
                        source: .macOSSymbolicHotKey,
                        ownerDisplayName: "macOS 系统快捷键",
                        detail: describeSymbolicShortcut(keyCode: binding.keyCode, modifiers: binding.modifiers)
                    )
                )
            }

            if let raycast = raycastParsed,
               raycast.keyCode == binding.keyCode,
               raycast.modifiers == binding.modifiers {
                conflicts.append(
                    GlobalHotKeyConflict(
                        bindingID: binding.id,
                        bindingLabel: binding.label,
                        source: .raycast,
                        ownerDisplayName: "Raycast",
                        detail: "com.raycast.macos raycastGlobalHotkey (\(snapshot.raycastGlobalHotkey ?? ""))"
                    )
                )
            }

            if let claude = claudeParsed,
               claude.keyCode == binding.keyCode,
               claude.modifiers == binding.modifiers {
                conflicts.append(
                    GlobalHotKeyConflict(
                        bindingID: binding.id,
                        bindingLabel: binding.label,
                        source: .claudeDesktop,
                        ownerDisplayName: "Claude Desktop",
                        detail: "Claude Desktop shortcut (\(snapshot.claudeDesktopShortcut ?? ""))"
                    )
                )
            }
        }

        return conflicts
    }

    /// Parses Raycast's `raycastGlobalHotkey` preference format, e.g. `"Option-49"`, `"Command-Shift-49"`.
    public static func parseRaycastHotKey(_ raw: String?) -> (keyCode: UInt32, modifiers: CGEventFlags)? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let parts = trimmed.split(separator: "-").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count >= 2,
              let keyToken = parts.last,
              let keyCode = UInt32(keyToken) else {
            return nil
        }

        var flags: CGEventFlags = []
        for modToken in parts.dropLast() {
            guard let flag = parseModifierToken(modToken) else {
                return nil
            }
            flags.insert(flag)
        }
        guard !flags.isEmpty else { return nil }
        return (keyCode: keyCode, modifiers: flags)
    }

    /// Strictly parses launcher shortcut strings (Raycast `"Option-49"` or Electron/human accelerators
    /// such as `"Option+Space"`, `"Alt+Space"`, `"CommandOrControl+Shift+Space"`, `"⌥Space"`).
    /// Returns `nil` on unknown/bare-modifier values (never falls back to a default hotkey).
    public static func parseLauncherShortcut(_ raw: String?) -> (keyCode: UInt32, modifiers: CGEventFlags)? {
        if let raycast = parseRaycastHotKey(raw) {
            return raycast
        }
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let expanded = trimmed
            .replacingOccurrences(of: "⌃", with: " ctrl ")
            .replacingOccurrences(of: "⌥", with: " opt ")
            .replacingOccurrences(of: "⇧", with: " shift ")
            .replacingOccurrences(of: "⌘", with: " cmd ")

        let tokens = expanded
            .lowercased()
            .components(separatedBy: CharacterSet(charactersIn: "+- \t"))
            .filter { !$0.isEmpty }
        guard tokens.count >= 2 else { return nil }

        var flags: CGEventFlags = []
        var keyCode: UInt32? = nil

        for token in tokens {
            if let flag = parseModifierToken(token) {
                flags.insert(flag)
            } else if keyCode == nil, let mapped = mapStrictKeyToken(token) {
                keyCode = mapped
            } else {
                return nil
            }
        }

        guard !flags.isEmpty, let resolvedKeyCode = keyCode else { return nil }
        return (keyCode: resolvedKeyCode, modifiers: flags)
    }

    private static func parseModifierToken(_ token: String) -> CGEventFlags? {
        switch token.lowercased() {
        case "cmd", "command", "meta", "super", "commandorcontrol", "cmdorctrl", "⌘":
            return .maskCommand
        case "opt", "option", "alt", "⌥":
            return .maskAlternate
        case "shift", "⇧":
            return .maskShift
        case "ctrl", "control", "⌃":
            return .maskControl
        default:
            return nil
        }
    }

    private static func mapStrictKeyToken(_ token: String) -> UInt32? {
        switch token {
        case "space", "spacebar": return UInt32(kVK_Space)
        case "return", "enter": return UInt32(kVK_Return)
        case "tab": return UInt32(kVK_Tab)
        case "f1": return UInt32(kVK_F1)
        case "f2": return UInt32(kVK_F2)
        case "f3": return UInt32(kVK_F3)
        case "f4": return UInt32(kVK_F4)
        case "f5": return UInt32(kVK_F5)
        case "f6": return UInt32(kVK_F6)
        case "f7": return UInt32(kVK_F7)
        case "f8": return UInt32(kVK_F8)
        case "f9": return UInt32(kVK_F9)
        case "f10": return UInt32(kVK_F10)
        case "f11": return UInt32(kVK_F11)
        case "f12": return UInt32(kVK_F12)
        case "a": return UInt32(kVK_ANSI_A)
        case "b": return UInt32(kVK_ANSI_B)
        case "c": return UInt32(kVK_ANSI_C)
        case "d": return UInt32(kVK_ANSI_D)
        case "e": return UInt32(kVK_ANSI_E)
        case "f": return UInt32(kVK_ANSI_F)
        case "g": return UInt32(kVK_ANSI_G)
        case "h": return UInt32(kVK_ANSI_H)
        case "i": return UInt32(kVK_ANSI_I)
        case "j": return UInt32(kVK_ANSI_J)
        case "k": return UInt32(kVK_ANSI_K)
        case "l": return UInt32(kVK_ANSI_L)
        case "m": return UInt32(kVK_ANSI_M)
        case "n": return UInt32(kVK_ANSI_N)
        case "o": return UInt32(kVK_ANSI_O)
        case "p": return UInt32(kVK_ANSI_P)
        case "q": return UInt32(kVK_ANSI_Q)
        case "r": return UInt32(kVK_ANSI_R)
        case "s": return UInt32(kVK_ANSI_S)
        case "t": return UInt32(kVK_ANSI_T)
        case "u": return UInt32(kVK_ANSI_U)
        case "v": return UInt32(kVK_ANSI_V)
        case "w": return UInt32(kVK_ANSI_W)
        case "x": return UInt32(kVK_ANSI_X)
        case "y": return UInt32(kVK_ANSI_Y)
        case "z": return UInt32(kVK_ANSI_Z)
        case "0": return UInt32(kVK_ANSI_0)
        case "1": return UInt32(kVK_ANSI_1)
        case "2": return UInt32(kVK_ANSI_2)
        case "3": return UInt32(kVK_ANSI_3)
        case "4": return UInt32(kVK_ANSI_4)
        case "5": return UInt32(kVK_ANSI_5)
        case "6": return UInt32(kVK_ANSI_6)
        case "7": return UInt32(kVK_ANSI_7)
        case "8": return UInt32(kVK_ANSI_8)
        case "9": return UInt32(kVK_ANSI_9)
        default:
            return nil
        }
    }

    private static func describeSymbolicShortcut(keyCode: UInt32, modifiers: CGEventFlags) -> String {
        if keyCode == UInt32(kVK_Space) {
            if modifiers == [.maskCommand] {
                return "Spotlight Search (⌘Space)"
            }
            if modifiers == [.maskControl] || modifiers == [.maskControl, .maskAlternate] {
                return "Input Source Switch"
            }
            if modifiers == [.maskCommand, .maskAlternate] {
                return "Finder Search Window (⌥⌘Space)"
            }
        }
        return "Enabled macOS symbolic hotkey"
    }
}

// MARK: - Cancellable Bare-Modifier State Machine

/// Pure, deterministic state machine for bare-modifier hotkeys (e.g. Option / Command / Fn
/// single-press, trigger-on-release, or double-tap) adopting ChatGPT `bare-modifier-monitor`'s
/// `cancellable` anti-accidental-trigger semantics: pressing any non-modifier key or unrelated
/// modifier while held cancels the gesture until the target modifier is released.
public struct BareModifierHotKeyStateMachine: Equatable, Sendable {
    public enum ModifierTarget: String, Equatable, Sendable {
        case option
        case command
        case control
        case shift
        case fn

        public var cgEventFlag: CGEventFlags {
            switch self {
            case .option: return .maskAlternate
            case .command: return .maskCommand
            case .control: return .maskControl
            case .shift: return .maskShift
            case .fn: return .maskSecondaryFn
            }
        }
    }

    public enum TriggerMode: Equatable, Sendable {
        /// Emits `.down` immediately on modifier press and `.up(holdDuration:)` on clean release.
        /// If `cancellable == true` and another key/modifier is pressed while held, emits `.cancel`.
        case singleImmediate
        /// Emits `.triggered(holdDuration:)` on clean release when no other key/modifier intervened.
        case singleOnRelease
        /// Emits `.triggered(holdDuration:)` on two clean taps within `maxInterval` seconds.
        case doubleTap(maxInterval: TimeInterval = 0.35, maxTapDuration: TimeInterval = 0.35)
    }

    public enum InputEvent: Equatable, Sendable {
        case flagsChanged(CGEventFlags, timestamp: TimeInterval)
        case nonModifierKeyDown(keyCode: UInt32, timestamp: TimeInterval)
        case reset
    }

    public enum OutputAction: Equatable, Sendable {
        case none
        case down
        case up(holdDuration: TimeInterval)
        case triggered(holdDuration: TimeInterval)
        case cancel
    }

    public enum Phase: Equatable, Sendable {
        case idle
        case active(downAt: TimeInterval)
        case holdingPending(downAt: TimeInterval)
        case firstTapHolding(downAt: TimeInterval)
        case awaitingSecondTap(firstReleaseAt: TimeInterval)
        case secondTapHolding(downAt: TimeInterval)
        case canceledUntilRelease
    }

    public static let trackedModifiers: CGEventFlags = [
        .maskCommand,
        .maskAlternate,
        .maskShift,
        .maskControl,
        .maskSecondaryFn
    ]

    public let target: ModifierTarget
    public let mode: TriggerMode
    public let cancellable: Bool
    public private(set) var phase: Phase = .idle

    public init(
        target: ModifierTarget,
        mode: TriggerMode,
        cancellable: Bool = true
    ) {
        self.target = target
        self.mode = mode
        self.cancellable = cancellable
    }

    /// Processes a single event and returns the resulting action.
    @discardableResult
    public mutating func handle(_ event: InputEvent) -> OutputAction {
        switch event {
        case .reset:
            phase = .idle
            return .none

        case .nonModifierKeyDown:
            return handleNonModifierKeyDown()

        case .flagsChanged(let rawFlags, let timestamp):
            let activeMods = rawFlags.intersection(Self.trackedModifiers)
            let targetPressed = activeMods.contains(target.cgEventFlag)
            let otherModifierPressed = !activeMods.subtracting(target.cgEventFlag).isEmpty
            return handleFlagsChanged(
                targetPressed: targetPressed,
                otherModifierPressed: otherModifierPressed,
                timestamp: timestamp
            )
        }
    }

    private mutating func handleNonModifierKeyDown() -> OutputAction {
        switch phase {
        case .idle, .canceledUntilRelease:
            return .none
        case .awaitingSecondTap:
            phase = .idle
            return .none
        case .active, .holdingPending, .firstTapHolding, .secondTapHolding:
            guard cancellable else { return .none }
            phase = .canceledUntilRelease
            return .cancel
        }
    }

    private mutating func handleFlagsChanged(
        targetPressed: Bool,
        otherModifierPressed: Bool,
        timestamp: TimeInterval
    ) -> OutputAction {
        switch mode {
        case .singleImmediate:
            switch phase {
            case .idle:
                if targetPressed {
                    if otherModifierPressed {
                        phase = .canceledUntilRelease
                        return .none
                    }
                    phase = .active(downAt: timestamp)
                    return .down
                }
                return .none

            case .active(let downAt):
                if !targetPressed {
                    phase = .idle
                    return .up(holdDuration: max(0.0, timestamp - downAt))
                }
                if otherModifierPressed && cancellable {
                    phase = .canceledUntilRelease
                    return .cancel
                }
                return .none

            case .canceledUntilRelease:
                if !targetPressed {
                    phase = .idle
                }
                return .none

            default:
                phase = .idle
                return .none
            }

        case .singleOnRelease:
            switch phase {
            case .idle:
                if targetPressed {
                    if otherModifierPressed {
                        phase = .canceledUntilRelease
                    } else {
                        phase = .holdingPending(downAt: timestamp)
                    }
                }
                return .none

            case .holdingPending(let downAt):
                if !targetPressed {
                    phase = .idle
                    return .triggered(holdDuration: max(0.0, timestamp - downAt))
                }
                if otherModifierPressed && cancellable {
                    phase = .canceledUntilRelease
                    return .cancel
                }
                return .none

            case .canceledUntilRelease:
                if !targetPressed {
                    phase = .idle
                }
                return .none

            default:
                phase = .idle
                return .none
            }

        case .doubleTap(let maxInterval, let maxTapDuration):
            switch phase {
            case .idle:
                if targetPressed {
                    if otherModifierPressed {
                        phase = .canceledUntilRelease
                    } else {
                        phase = .firstTapHolding(downAt: timestamp)
                    }
                }
                return .none

            case .firstTapHolding(let downAt):
                if !targetPressed {
                    let duration = max(0.0, timestamp - downAt)
                    if duration <= maxTapDuration + 1e-9 {
                        phase = .awaitingSecondTap(firstReleaseAt: timestamp)
                    } else {
                        phase = .idle
                    }
                    return .none
                }
                if otherModifierPressed && cancellable {
                    phase = .canceledUntilRelease
                    return .cancel
                }
                return .none

            case .awaitingSecondTap(let firstReleaseAt):
                if targetPressed {
                    if otherModifierPressed {
                        phase = .canceledUntilRelease
                        return .none
                    }
                    if (timestamp - firstReleaseAt) <= maxInterval + 1e-9 {
                        phase = .secondTapHolding(downAt: timestamp)
                    } else {
                        phase = .firstTapHolding(downAt: timestamp)
                    }
                    return .none
                }
                if otherModifierPressed {
                    phase = .idle
                }
                return .none

            case .secondTapHolding(let downAt):
                if !targetPressed {
                    let duration = max(0.0, timestamp - downAt)
                    phase = .idle
                    if duration <= maxTapDuration + 1e-9 {
                        return .triggered(holdDuration: duration)
                    }
                    return .none
                }
                if otherModifierPressed && cancellable {
                    phase = .canceledUntilRelease
                    return .cancel
                }
                return .none

            case .canceledUntilRelease:
                if !targetPressed {
                    phase = .idle
                }
                return .none

            default:
                phase = .idle
                return .none
            }
        }
    }
}

// MARK: - Dual-Layer Global Hotkey Manager

/// Global hotkey manager backed by an active `CGEvent.tapCreate` (swallowing matching keystrokes
/// before third-party IMEs or foreground apps see them) with a hardened Carbon
/// `RegisterEventHotKey` fallback on `GetEventDispatcherTarget()` for pre-Accessibility startup
/// and macOS Secure Event Input fields.
public final class GlobalHotKeyManager: @unchecked Sendable {
    public enum TriggerSource: String, Equatable, Sendable {
        case cgEventTap = "cg_event_tap"
        case carbon = "carbon"
    }

    private struct ActivePress {
        let binding: GlobalHotKeyMatcher.Binding
        let pressedAt: TimeInterval
    }

    public let matcher: GlobalHotKeyMatcher
    public let hotKeySignature: OSType

    private let deduplicator: GlobalHotKeyDeduplicator
    private let telemetry: TelemetryLogger
    private let clock: @Sendable () -> TimeInterval
    private let secureInputCheck: @Sendable () -> Bool
    private let conflictSnapshotProvider: @Sendable () -> GlobalHotKeyConflictDetector.EnvironmentSnapshot
    private let onTrigger: @MainActor (UInt32) -> Void
    private let onRelease: (@MainActor (UInt32, TimeInterval) -> Void)?

    private let stateLock = NSLock()
    private var isActive: Bool = false
    private var suspendCount: Int = 0
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var eventHandlerRef: EventHandlerRef?
    private var carbonHotKeyRefs: [EventHotKeyRef] = []
    private var wakeObserver: NSObjectProtocol?
    private var inputSourceObserver: NSObjectProtocol?
    private var activePress: ActivePress?
    private var _detectedConflicts: [GlobalHotKeyConflict] = []
    private var _lastKnownInputSourceID: String?

    public var bindings: [GlobalHotKeyMatcher.Binding] {
        matcher.bindings
    }

    public var isCGEventTapActive: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let tap = eventTap else { return false }
        return CFMachPortIsValid(tap) && CGEvent.tapIsEnabled(tap: tap)
    }

    public var carbonRegisteredCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return carbonHotKeyRefs.count
    }

    public var isSuspended: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return suspendCount > 0
    }

    public var suspensionDepth: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return suspendCount
    }

    public var isSecureEventInputEnabled: Bool {
        secureInputCheck()
    }

    public var detectedConflicts: [GlobalHotKeyConflict] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _detectedConflicts
    }

    public var lastKnownInputSourceID: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _lastKnownInputSourceID
    }

    /// Reads the current macOS keyboard input source identifier via TIS (e.g. `com.apple.keylayout.ABC`
    /// or `com.sogou.inputmethod.sogou.pinyin`).
    public static func currentKeyboardInputSourceID() -> String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let rawPtr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else {
            return nil
        }
        return Unmanaged<CFString>.fromOpaque(rawPtr).takeUnretainedValue() as String
    }

    public init(
        bindings: [GlobalHotKeyMatcher.Binding],
        hotKeySignature: OSType = 0x534B5944, // 'SKYD'
        deduplicator: GlobalHotKeyDeduplicator = GlobalHotKeyDeduplicator(),
        telemetry: TelemetryLogger = .shared,
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        secureInputCheck: @escaping @Sendable () -> Bool = { IsSecureEventInputEnabled() },
        conflictSnapshotProvider: @escaping @Sendable () -> GlobalHotKeyConflictDetector.EnvironmentSnapshot = {
            GlobalHotKeyConflictDetector.captureLiveSnapshot()
        },
        onRelease: (@MainActor (UInt32, TimeInterval) -> Void)? = nil,
        onTrigger: @escaping @MainActor (UInt32) -> Void
    ) {
        self.matcher = GlobalHotKeyMatcher(bindings: bindings)
        self.hotKeySignature = hotKeySignature
        self.deduplicator = deduplicator
        self.telemetry = telemetry
        self.clock = clock
        self.secureInputCheck = secureInputCheck
        self.conflictSnapshotProvider = conflictSnapshotProvider
        self.onRelease = onRelease
        self.onTrigger = onTrigger
    }

    deinit {
        stop()
    }

    /// Starts both the primary `CGEventTap` (when Accessibility is available) and the Carbon fallback,
    /// runs read-only conflict detection, and subscribes to wake and input-source notifications.
    public func start() {
        stateLock.lock()
        if isActive {
            stateLock.unlock()
            refreshTapIfNeeded()
            return
        }
        isActive = true
        let currentlySuspended = suspendCount > 0
        stateLock.unlock()

        _ = refreshConflicts()
        installWakeObserver()
        installInputSourceObserver()

        if currentlySuspended {
            logRegistrationTelemetry(cgEventTapActive: false, carbonRegisteredCount: 0)
            return
        }

        let tapActive = installCGEventTap()
        let carbonCount = installCarbonFallback()

        if secureInputCheck() {
            logSecureInputTelemetry(context: "start")
        }

        logRegistrationTelemetry(
            cgEventTapActive: tapActive,
            carbonRegisteredCount: carbonCount
        )
    }

    /// Runs read-only conflict detection against macOS symbolic hotkeys and common launchers,
    /// updating `detectedConflicts` and logging `hotkey.conflict_detected` telemetry.
    @discardableResult
    public func refreshConflicts() -> [GlobalHotKeyConflict] {
        let snapshot = conflictSnapshotProvider()
        let conflicts = GlobalHotKeyConflictDetector.detectConflicts(for: matcher.bindings, in: snapshot)

        stateLock.lock()
        _detectedConflicts = conflicts
        stateLock.unlock()

        for conflict in conflicts {
            telemetry.logEvent("hotkey.conflict_detected", fields: [
                "id": Int(conflict.bindingID),
                "label": conflict.bindingLabel,
                "source": conflict.source.rawValue,
                "owner": conflict.ownerDisplayName,
                "detail": conflict.detail
            ])
        }
        return conflicts
    }

    /// Reference-counted suspension for hotkey-recorder or modal flows so pressing a bound shortcut
    /// passes straight through to the foreground UI without self-triggering.
    public func suspend() {
        stateLock.lock()
        suspendCount += 1
        let newDepth = suspendCount
        let shouldPauseNow = (newDepth == 1 && isActive)
        let tap = shouldPauseNow ? eventTap : nil
        let refs = shouldPauseNow ? carbonHotKeyRefs : []
        if shouldPauseNow {
            carbonHotKeyRefs.removeAll()
            activePress = nil
        }
        stateLock.unlock()

        guard shouldPauseNow else { return }

        if let tap, CFMachPortIsValid(tap) {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        for ref in refs {
            UnregisterEventHotKey(ref)
        }

        telemetry.logEvent("hotkey.suspended", fields: [
            "depth": newDepth
        ])
    }

    /// Balances a prior `suspend()` call. Restores `CGEventTap` and Carbon registrations once the
    /// suspension depth returns to `0`. Safe to call even if not currently suspended.
    public func resume() {
        stateLock.lock()
        guard suspendCount > 0 else {
            stateLock.unlock()
            return
        }
        suspendCount -= 1
        let shouldResumeNow = (suspendCount == 0 && isActive)
        let existingTap = shouldResumeNow ? eventTap : nil
        stateLock.unlock()

        guard shouldResumeNow else { return }

        var tapActive = false
        if let existingTap, CFMachPortIsValid(existingTap) {
            CGEvent.tapEnable(tap: existingTap, enable: true)
            tapActive = CGEvent.tapIsEnabled(tap: existingTap)
        } else if !secureInputCheck() {
            if existingTap != nil {
                tearDownCGEventTap()
            }
            tapActive = installCGEventTap()
        } else {
            logSecureInputTelemetry(context: "resume_deferred")
        }

        let carbonCount = registerCarbonHotKeyBindings()
        telemetry.logEvent("hotkey.resumed", fields: [
            "cg_event_tap_active": tapActive,
            "carbon_registered_count": carbonCount
        ])
    }

    /// Re-verifies the `CGEventTap` and upgrades seamlessly if Accessibility was granted after startup.
    /// Avoids thrashing tap creation while macOS Secure Event Input (e.g. password field) is active.
    public func refreshTapIfNeeded() {
        stateLock.lock()
        guard isActive, suspendCount == 0 else {
            stateLock.unlock()
            return
        }
        let existingTap = eventTap
        stateLock.unlock()

        let secureInputActive = secureInputCheck()

        if let existingTap {
            if CFMachPortIsValid(existingTap) {
                if !CGEvent.tapIsEnabled(tap: existingTap) {
                    CGEvent.tapEnable(tap: existingTap, enable: true)
                    logTapReenabledTelemetry(reason: "refresh", active: true, secureEventInput: secureInputActive)
                }
                return
            }
            if secureInputActive {
                logSecureInputTelemetry(context: "refresh_deferred")
                return
            }
            // Existing port became invalid; tear it down before re-creating.
            tearDownCGEventTap()
        } else if secureInputActive {
            logSecureInputTelemetry(context: "refresh_deferred")
            return
        }

        let upgraded = installCGEventTap()
        if upgraded {
            logRegistrationTelemetry(
                cgEventTapActive: true,
                carbonRegisteredCount: carbonRegisteredCount
            )
        }
    }

    /// Cleanly tears down the `CGEventTap`, Carbon hotkeys, event handler, and workspace/TIS observers.
    public func stop() {
        stateLock.lock()
        let wasActive = isActive
        isActive = false
        suspendCount = 0
        activePress = nil
        let tap = eventTap
        let source = runLoopSource
        let handler = eventHandlerRef
        let refs = carbonHotKeyRefs
        let wakeObs = wakeObserver
        let inputObs = inputSourceObserver

        eventTap = nil
        runLoopSource = nil
        eventHandlerRef = nil
        carbonHotKeyRefs.removeAll()
        wakeObserver = nil
        inputSourceObserver = nil
        stateLock.unlock()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let tap {
            CFMachPortInvalidate(tap)
        }
        for ref in refs {
            UnregisterEventHotKey(ref)
        }
        if let handler {
            RemoveEventHandler(handler)
        }
        if let wakeObs {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObs)
        }
        if let inputObs {
            DistributedNotificationCenter.default().removeObserver(inputObs)
        }
        if wasActive {
            deduplicator.reset()
        }
    }

    // MARK: - Primary Layer: Active CGEventTap

    @discardableResult
    private func installCGEventTap() -> Bool {
        stateLock.lock()
        guard isActive, suspendCount == 0, eventTap == nil else {
            let active = eventTap.map { CFMachPortIsValid($0) && CGEvent.tapIsEnabled(tap: $0) } ?? false
            stateLock.unlock()
            return active
        }
        stateLock.unlock()

        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }
            let manager = Unmanaged<GlobalHotKeyManager>.fromOpaque(userInfo).takeUnretainedValue()
            return manager.handleCGEvent(type: type, event: event)
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let eventMask: CGEventMask =
            (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.keyUp.rawValue)
            | (CGEventMask(1) << CGEventType.flagsChanged.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: callback,
            userInfo: selfPtr
        ) else {
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return false
        }

        stateLock.lock()
        guard isActive, suspendCount == 0, eventTap == nil else {
            stateLock.unlock()
            CFMachPortInvalidate(tap)
            return false
        }
        eventTap = tap
        runLoopSource = source
        stateLock.unlock()

        let mainRunLoop = CFRunLoopGetMain()
        CFRunLoopAddSource(mainRunLoop, source, .commonModes)
        CFRunLoopWakeUp(mainRunLoop)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    private func tearDownCGEventTap() {
        stateLock.lock()
        let tap = eventTap
        let source = runLoopSource
        eventTap = nil
        runLoopSource = nil
        activePress = nil
        stateLock.unlock()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let tap {
            CFMachPortInvalidate(tap)
        }
    }

    /// Hot-path `CGEventTap` handler: strictly O(1) and non-blocking on normal keystrokes.
    private func handleCGEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let reason = (type == .tapDisabledByTimeout) ? "timeout" : "user_input"
            reenableTapAfterSystemDisable(reason: reason)
            return Unmanaged.passUnretained(event)
        }

        switch type {
        case .keyDown:
            guard let keyCode = UInt32(exactly: event.getIntegerValueField(.keyboardEventKeycode)) else {
                return Unmanaged.passUnretained(event)
            }
            let isAutoRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            let shouldSwallow = processKeyDown(
                keyCode: keyCode,
                flags: event.flags,
                isAutoRepeat: isAutoRepeat
            )
            return shouldSwallow ? nil : Unmanaged.passUnretained(event)

        case .keyUp:
            guard let keyCode = UInt32(exactly: event.getIntegerValueField(.keyboardEventKeycode)) else {
                return Unmanaged.passUnretained(event)
            }
            let shouldSwallow = processKeyUp(keyCode: keyCode)
            return shouldSwallow ? nil : Unmanaged.passUnretained(event)

        case .flagsChanged:
            processFlagsChanged(flags: event.flags)
            // Never swallow flagsChanged so system/app modifier state stays consistent.
            return Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    /// Evaluates a `keyDown` event; returns `true` when the event should be swallowed.
    internal func processKeyDown(
        keyCode: UInt32,
        flags: CGEventFlags,
        isAutoRepeat: Bool
    ) -> Bool {
        switch matcher.match(
            keyCode: keyCode,
            flags: flags,
            isAutoRepeat: isAutoRepeat
        ) {
        case .passThrough:
            return false
        case .swallowOnly:
            stateLock.lock()
            let canSwallow = isActive && suspendCount == 0
            stateLock.unlock()
            return canSwallow
        case .triggerAndSwallow(let binding):
            stateLock.lock()
            let canDeliver = isActive && suspendCount == 0
            if canDeliver {
                activePress = ActivePress(binding: binding, pressedAt: clock())
            }
            stateLock.unlock()

            guard canDeliver else { return false }

            DispatchQueue.main.async { [weak self] in
                self?.deliverTrigger(id: binding.id, label: binding.label, source: .cgEventTap)
            }
            return true
        }
    }

    /// Evaluates a `keyUp` event; returns `true` only when releasing the currently active hotkey's key.
    internal func processKeyUp(keyCode: UInt32) -> Bool {
        stateLock.lock()
        guard let press = activePress, press.binding.keyCode == keyCode else {
            stateLock.unlock()
            return false
        }
        activePress = nil
        let canDeliver = isActive && suspendCount == 0
        stateLock.unlock()

        guard canDeliver else { return false }

        let holdDuration = max(0.0, clock() - press.pressedAt)
        DispatchQueue.main.async { [weak self] in
            self?.deliverRelease(id: press.binding.id, label: press.binding.label, holdDuration: holdDuration)
        }
        return true
    }

    /// Evaluates a `flagsChanged` event to detect when a required modifier of an active hotkey is lifted.
    internal func processFlagsChanged(flags: CGEventFlags) {
        stateLock.lock()
        guard let press = activePress else {
            stateLock.unlock()
            return
        }
        let normalized = flags.intersection(GlobalHotKeyMatcher.relevantModifiers)
        guard !normalized.isSuperset(of: press.binding.modifiers) else {
            stateLock.unlock()
            return
        }
        activePress = nil
        let canDeliver = isActive && suspendCount == 0
        stateLock.unlock()

        guard canDeliver else { return }

        let holdDuration = max(0.0, clock() - press.pressedAt)
        DispatchQueue.main.async { [weak self] in
            self?.deliverRelease(id: press.binding.id, label: press.binding.label, holdDuration: holdDuration)
        }
    }

    private func reenableTapAfterSystemDisable(reason: String) {
        stateLock.lock()
        let active = isActive && suspendCount == 0
        let tap = eventTap
        stateLock.unlock()

        guard active, let tap else { return }
        let secureInputActive = secureInputCheck()

        if CFMachPortIsValid(tap) {
            CGEvent.tapEnable(tap: tap, enable: true)
            DispatchQueue.main.async { [weak self] in
                self?.logTapReenabledTelemetry(
                    reason: reason,
                    active: true,
                    secureEventInput: secureInputActive
                )
            }
        } else if secureInputActive {
            // Password field / secure input is active; avoid thrashing tap re-creation.
            DispatchQueue.main.async { [weak self] in
                self?.logSecureInputTelemetry(context: "tap_disabled_\(reason)")
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.refreshTapIfNeeded()
                self?.logTapReenabledTelemetry(
                    reason: reason,
                    active: self?.isCGEventTapActive ?? false,
                    secureEventInput: false
                )
            }
        }
    }

    // MARK: - Secondary Fallback Layer: Hardened Carbon Hotkeys

    private func installCarbonFallback() -> Int {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let callback: EventHandlerUPP = { _, eventRef, userData -> OSStatus in
            guard let eventRef, let userData else {
                return OSStatus(eventNotHandledErr)
            }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr else { return status }

            let manager = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
            guard hotKeyID.signature == manager.hotKeySignature else {
                return OSStatus(eventNotHandledErr)
            }

            let firedID = hotKeyID.id
            let label = manager.matcher.bindings.first(where: { $0.id == firedID })?.label ?? "id:\(firedID)"
            DispatchQueue.main.async { [weak manager] in
                manager?.deliverTrigger(id: firedID, label: label, source: .carbon)
            }
            return noErr
        }

        let target = GetEventDispatcherTarget()
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        var installedHandler: EventHandlerRef?
        let installStatus = InstallEventHandler(
            target,
            callback,
            1,
            &eventType,
            selfPtr,
            &installedHandler
        )
        guard installStatus == noErr, let installedHandler else {
            NSLog(
                "[CopilotSkydive] Warning: InstallEventHandler(GetEventDispatcherTarget) failed (OSStatus=%d)",
                Int(installStatus)
            )
            return 0
        }

        stateLock.lock()
        guard isActive else {
            stateLock.unlock()
            RemoveEventHandler(installedHandler)
            return 0
        }
        eventHandlerRef = installedHandler
        stateLock.unlock()

        return registerCarbonHotKeyBindings()
    }

    private func registerCarbonHotKeyBindings() -> Int {
        stateLock.lock()
        guard isActive, suspendCount == 0 else {
            stateLock.unlock()
            return 0
        }
        let hasHandler = (eventHandlerRef != nil)
        let alreadyRegistered = carbonHotKeyRefs.count
        stateLock.unlock()

        if !hasHandler {
            return installCarbonFallback()
        }
        if alreadyRegistered > 0 {
            return alreadyRegistered
        }

        let target = GetEventDispatcherTarget()
        var registeredRefs: [EventHotKeyRef] = []
        for binding in matcher.bindings {
            let hotKeyID = EventHotKeyID(signature: hotKeySignature, id: binding.id)
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                binding.keyCode,
                binding.carbonModifiers,
                hotKeyID,
                target,
                0,
                &ref
            )
            if status == noErr, let ref {
                registeredRefs.append(ref)
            } else {
                NSLog(
                    "[CopilotSkydive] Warning: RegisterEventHotKey failed for %@ (keyCode=%u, mods=0x%X, OSStatus=%d)",
                    binding.label,
                    binding.keyCode,
                    binding.carbonModifiers,
                    Int(status)
                )
            }
        }

        stateLock.lock()
        guard isActive, suspendCount == 0, carbonHotKeyRefs.isEmpty else {
            let existingCount = carbonHotKeyRefs.count
            stateLock.unlock()
            for ref in registeredRefs {
                UnregisterEventHotKey(ref)
            }
            return existingCount
        }
        carbonHotKeyRefs = registeredRefs
        stateLock.unlock()

        return registeredRefs.count
    }

    // MARK: - Sleep / Wake & Input Source Resilience

    private func installWakeObserver() {
        let observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleSystemWake()
        }

        stateLock.lock()
        guard isActive else {
            stateLock.unlock()
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            return
        }
        wakeObserver = observer
        stateLock.unlock()
    }

    private func installInputSourceObserver() {
        let initialSourceID = Self.currentKeyboardInputSourceID()
        let notificationName = Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)
        let observer = DistributedNotificationCenter.default().addObserver(
            forName: notificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleInputSourceChanged()
        }

        stateLock.lock()
        guard isActive else {
            stateLock.unlock()
            DistributedNotificationCenter.default().removeObserver(observer)
            return
        }
        _lastKnownInputSourceID = initialSourceID
        inputSourceObserver = observer
        stateLock.unlock()
    }

    internal func handleSystemWake() {
        stateLock.lock()
        let active = isActive && suspendCount == 0
        stateLock.unlock()
        guard active else { return }

        if secureInputCheck() {
            // Lock-screen password entry right after wake enables Secure Event Input; avoid thrashing.
            logSecureInputTelemetry(context: "wake_deferred")
            return
        }

        // Always recreate the CGEventTap on wake so stale WindowServer Mach ports are never kept.
        tearDownCGEventTap()
        let tapActive = installCGEventTap()
        logTapReenabledTelemetry(reason: "wake", active: tapActive, secureEventInput: false)
    }

    internal func handleInputSourceChanged(overrideInputSourceID: String? = nil) {
        stateLock.lock()
        let active = isActive
        let suspended = suspendCount > 0
        stateLock.unlock()
        guard active else { return }

        let inputSourceID = overrideInputSourceID ?? Self.currentKeyboardInputSourceID() ?? "unknown"
        let secureInputActive = secureInputCheck()

        stateLock.lock()
        _lastKnownInputSourceID = inputSourceID
        stateLock.unlock()

        if !suspended && !secureInputActive {
            refreshTapIfNeeded()
        }

        telemetry.logEvent("hotkey.input_source_changed", fields: [
            "input_source_id": inputSourceID,
            "cg_event_tap_active": isCGEventTapActive,
            "secure_event_input": secureInputActive
        ])
    }

    // MARK: - Trigger / Release Dispatch & Telemetry

    internal func deliverTrigger(id: UInt32, label: String, source: TriggerSource) {
        stateLock.lock()
        let canDeliver = isActive && suspendCount == 0
        stateLock.unlock()
        guard canDeliver else { return }

        guard deduplicator.shouldTrigger(id: id) else { return }

        telemetry.logEvent("hotkey.triggered", fields: [
            "source": source.rawValue,
            "id": Int(id),
            "label": label
        ])
        if !telemetry.enabled && !TelemetryLogger.isRunningUnderXCTest {
            NSLog(
                "[CopilotSkydive] Hotkey triggered (source=%@, id=%u, label=%@)",
                source.rawValue,
                id,
                label
            )
        }

        MainActor.assumeIsolated {
            onTrigger(id)
        }
    }

    internal func deliverRelease(id: UInt32, label: String, holdDuration: TimeInterval) {
        stateLock.lock()
        let canDeliver = isActive && suspendCount == 0
        stateLock.unlock()
        guard canDeliver else { return }

        telemetry.logEvent("hotkey.released", fields: [
            "id": Int(id),
            "label": label,
            "hold_ms": Int((holdDuration * 1000.0).rounded())
        ])

        guard let onRelease else { return }
        MainActor.assumeIsolated {
            onRelease(id, holdDuration)
        }
    }

    private func logRegistrationTelemetry(
        cgEventTapActive: Bool,
        carbonRegisteredCount: Int
    ) {
        let axTrusted = AXIsProcessTrusted()
        let secureInputActive = secureInputCheck()
        let bindingDescriptors: [[String: Any]] = matcher.bindings.map { binding in
            [
                "id": Int(binding.id),
                "key_code": Int(binding.keyCode),
                "modifiers": Int(binding.modifiers.rawValue),
                "label": binding.label
            ]
        }

        telemetry.logEvent("hotkey.registered", fields: [
            "cg_event_tap_active": cgEventTapActive,
            "ax_trusted": axTrusted,
            "secure_event_input": secureInputActive,
            "carbon_registered_count": carbonRegisteredCount,
            "bindings": bindingDescriptors
        ])

        if (!cgEventTapActive && !secureInputActive)
            || (!telemetry.enabled && !TelemetryLogger.isRunningUnderXCTest) {
            NSLog(
                "[CopilotSkydive] Hotkeys registered (cg_event_tap_active=%@, ax_trusted=%@, secure_event_input=%@, carbon_registered_count=%d)",
                cgEventTapActive ? "true" : "false",
                axTrusted ? "true" : "false",
                secureInputActive ? "true" : "false",
                carbonRegisteredCount
            )
        }
    }

    private func logTapReenabledTelemetry(
        reason: String,
        active: Bool,
        secureEventInput: Bool
    ) {
        telemetry.logEvent("hotkey.tap_reenabled", fields: [
            "reason": reason,
            "cg_event_tap_active": active,
            "secure_event_input": secureEventInput
        ])
        if !telemetry.enabled && !TelemetryLogger.isRunningUnderXCTest {
            NSLog(
                "[CopilotSkydive] CGEventTap re-enabled (reason=%@, active=%@, secure_event_input=%@)",
                reason,
                active ? "true" : "false",
                secureEventInput ? "true" : "false"
            )
        }
    }

    private func logSecureInputTelemetry(context: String) {
        telemetry.logEvent("hotkey.secure_input_active", fields: [
            "context": context,
            "secure_event_input": true,
            "cg_event_tap_active": isCGEventTapActive
        ])
    }
}
