import Carbon
import CoreGraphics
import Foundation

/// Tokenized segment for literal Unicode text entry (`\n` -> Return, `\t` -> Tab).
public enum TypeTextToken: Equatable, Sendable {
    case text(String)
    case returnKey
    case tabKey
}

/// Temporarily disables macOS global `NSAutomaticPeriodSubstitutionEnabled` (double-space -> `. `)
/// while posting synthetic Unicode text, restoring the exact original preference in `defer`.
public struct PeriodSubstitutionGuard: Sendable {
    public static let preferenceKey = "NSAutomaticPeriodSubstitutionEnabled"

    public let readEnabled: @Sendable () -> Bool?
    public let writeEnabled: @Sendable (Bool) -> Void

    public init(
        readEnabled: @escaping @Sendable () -> Bool?,
        writeEnabled: @escaping @Sendable (Bool) -> Void
    ) {
        self.readEnabled = readEnabled
        self.writeEnabled = writeEnabled
    }

    public static let live = PeriodSubstitutionGuard(
        readEnabled: {
            guard let raw = CFPreferencesCopyValue(
                preferenceKey as CFString,
                kCFPreferencesAnyApplication,
                kCFPreferencesCurrentUser,
                kCFPreferencesAnyHost
            ) else {
                return nil
            }
            if let num = raw as? NSNumber { return num.boolValue }
            return raw as? Bool
        },
        writeEnabled: { newValue in
            CFPreferencesSetValue(
                preferenceKey as CFString,
                newValue as CFBoolean,
                kCFPreferencesAnyApplication,
                kCFPreferencesCurrentUser,
                kCFPreferencesAnyHost
            )
            CFPreferencesSynchronize(
                kCFPreferencesAnyApplication,
                kCFPreferencesCurrentUser,
                kCFPreferencesAnyHost
            )
        }
    )

    public func withDisabled<T>(_ body: () -> T) -> T {
        let wasEnabled = (readEnabled() == true)
        if wasEnabled { writeEnabled(false) }
        defer {
            if wasEnabled { writeEnabled(true) }
        }
        return body()
    }
}

/// Keyboard layout resolution, complete key & modifier token table (including all named punctuation
/// and standalone left/right modifiers), and 4096 UTF-16 Unicode text injection aligned 1:1 with
/// original ChatGPT Skydive (`DesktopText`).
public enum DesktopText {
    public static let maxLiteralTextUTF16Units: Int = 4096
    public static let shortTextNaturalTypingThreshold: Int = 40
    public static let unicodeChunkSize: Int = 20

    public struct Key: Equatable, Hashable, Sendable {
        public let canonicalName: String
        public let keyCode: CGKeyCode
        public let modifierFlag: CGEventFlags?
        public let isModifier: Bool

        public init(
            canonicalName: String,
            keyCode: CGKeyCode,
            modifierFlag: CGEventFlags? = nil,
            isModifier: Bool = false
        ) {
            self.canonicalName = canonicalName
            self.keyCode = keyCode
            self.modifierFlag = modifierFlag
            self.isModifier = isModifier
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(canonicalName)
            hasher.combine(keyCode)
            hasher.combine(modifierFlag?.rawValue)
            hasher.combine(isModifier)
        }
    }

    public struct ParsedChord: Equatable, Sendable {
        public let key: Key?
        public let modifierFlags: CGEventFlags
        public let standaloneModifier: Key?
        public let rawTokens: [String]
    }

    /// Resolves a single key or standalone modifier token (case-insensitive, supports all named punctuation
    /// tokens from original Skydive: `equal`, `minus`, `left_bracket`, `right_bracket`, `apostrophe`,
    /// `semicolon`, `backslash`, `comma`, `slash`, `period`, `grave`, standalone modifiers, function keys,
    /// arrows, and navigation keys).
    public enum Layout {
        public static func resolveKey(_ raw: String) -> Key? {
            let normalized = raw
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: "-", with: "_")
                .replacingOccurrences(of: " ", with: "_")
            guard !normalized.isEmpty else { return nil }

            // Standalone modifiers
            if let mod = resolveModifier(normalized) {
                return mod
            }

            if let code = virtualKeyCode(for: normalized) {
                return Key(canonicalName: normalized, keyCode: code, modifierFlag: nil, isModifier: false)
            }
            return nil
        }

        public static func resolveModifier(_ raw: String) -> Key? {
            let normalized = raw
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: "-", with: "_")
                .replacingOccurrences(of: " ", with: "_")
            switch normalized {
            case "cmd", "command", "meta", "super", "left_cmd", "left_command", "lcmd":
                return Key(canonicalName: "cmd", keyCode: 55, modifierFlag: .maskCommand, isModifier: true)
            case "right_cmd", "right_command", "rcmd":
                return Key(canonicalName: "right_cmd", keyCode: 54, modifierFlag: .maskCommand, isModifier: true)
            case "shift", "left_shift", "lshift":
                return Key(canonicalName: "shift", keyCode: 56, modifierFlag: .maskShift, isModifier: true)
            case "right_shift", "rshift":
                return Key(canonicalName: "right_shift", keyCode: 60, modifierFlag: .maskShift, isModifier: true)
            case "opt", "option", "alt", "left_opt", "left_option", "left_alt", "lopt":
                return Key(canonicalName: "option", keyCode: 58, modifierFlag: .maskAlternate, isModifier: true)
            case "right_opt", "right_option", "right_alt", "ropt":
                return Key(canonicalName: "right_option", keyCode: 61, modifierFlag: .maskAlternate, isModifier: true)
            case "ctrl", "control", "left_ctrl", "left_control", "lctrl":
                return Key(canonicalName: "ctrl", keyCode: 59, modifierFlag: .maskControl, isModifier: true)
            case "right_ctrl", "right_control", "rctrl":
                return Key(canonicalName: "right_ctrl", keyCode: 62, modifierFlag: .maskControl, isModifier: true)
            case "fn", "function", "globe":
                return Key(canonicalName: "fn", keyCode: 63, modifierFlag: .maskSecondaryFn, isModifier: true)
            default:
                return nil
            }
        }

        public static func virtualKeyCode(for rawName: String) -> CGKeyCode? {
            let name = rawName
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let table: [String: CGKeyCode] = [
                // Letters
                "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
                "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32,
                "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
                // Digits
                "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29,
                // Punctuation (both literal symbols and original Skydive named tokens)
                "=": 24, "equal": 24, "equals": 24, "plus": 24,
                "-": 27, "minus": 27, "hyphen": 27, "dash": 27,
                "[": 33, "left_bracket": 33, "leftbracket": 33, "lbracket": 33,
                "]": 30, "right_bracket": 30, "rightbracket": 30, "rbracket": 30,
                "'": 39, "apostrophe": 39, "quote": 39, "single_quote": 39,
                ";": 41, "semicolon": 41,
                "\\": 42, "backslash": 42,
                ",": 43, "comma": 43,
                "/": 44, "slash": 44, "forward_slash": 44,
                ".": 47, "period": 47, "dot": 47,
                "`": 50, "grave": 50, "backtick": 50, "tilde": 50,
                // Whitespace & Editing
                "return": 36, "enter": 36,
                "tab": 48,
                "space": 49, "spacebar": 49,
                "backspace": 51, "delete": 51,
                "forwarddelete": 117, "forward_delete": 117, "del": 117,
                "esc": 53, "escape": 53,
                "capslock": 57, "caps_lock": 57,
                // Function keys
                "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
                "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
                "f13": 105, "f14": 107, "f15": 113, "f16": 106, "f17": 64, "f18": 79,
                "f19": 80, "f20": 90,
                // Navigation & Arrows
                "home": 115, "end": 119,
                "pageup": 116, "page_up": 116, "pgup": 116,
                "pagedown": 121, "page_down": 121, "pgdn": 121,
                "left": 123, "left_arrow": 123, "arrow_left": 123,
                "right": 124, "right_arrow": 124, "arrow_right": 124,
                "down": 125, "down_arrow": 125, "arrow_down": 125,
                "up": 126, "up_arrow": 126, "arrow_up": 126
            ]
            return table[name]
        }

        /// Parses a key or modifier chord (e.g. `cmd+shift+left_bracket`, `enter`, `right_shift`, `equal`).
        public static func parseChord(_ raw: String) throws -> ParsedChord {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw DesktopControlError.invalidCommandArgument("Empty key chord.")
            }

            // Handle literal "+" key (e.g., `press +` or `press cmd++`)
            let tokens: [String]
            if trimmed == "+" {
                tokens = ["plus"]
            } else {
                tokens = trimmed
                    .replacingOccurrences(of: " ", with: "")
                    .split(separator: "+", omittingEmptySubsequences: false)
                    .map(String.init)
                    .filter { !$0.isEmpty }
            }

            guard !tokens.isEmpty else {
                throw DesktopControlError.invalidCommandArgument("Empty key chord.")
            }

            // Single standalone modifier (e.g. `press cmd` or `press right_shift` or `press fn`)
            if tokens.count == 1, let mod = resolveModifier(tokens[0]) {
                return ParsedChord(
                    key: nil,
                    modifierFlags: mod.modifierFlag ?? [],
                    standaloneModifier: mod,
                    rawTokens: tokens
                )
            }

            var flags: CGEventFlags = []
            var targetKey: Key? = nil

            for (index, token) in tokens.enumerated() {
                if let mod = resolveModifier(token), index < tokens.count - 1 {
                    if let f = mod.modifierFlag { flags.insert(f) }
                } else if let key = resolveKey(token) {
                    if key.isModifier {
                        if let f = key.modifierFlag { flags.insert(f) }
                        if index == tokens.count - 1 && targetKey == nil {
                            return ParsedChord(key: nil, modifierFlags: flags, standaloneModifier: key, rawTokens: tokens)
                        }
                    } else {
                        guard targetKey == nil else {
                            throw DesktopControlError.invalidCommandArgument("Multiple non-modifier keys in '\(raw)'.")
                        }
                        targetKey = key
                    }
                } else {
                    throw DesktopControlError.keyUnavailableInLayout(token)
                }
            }

            guard let finalKey = targetKey else {
                throw DesktopControlError.keyUnavailableInLayout(raw)
            }

            return ParsedChord(
                key: finalKey,
                modifierFlags: flags,
                standaloneModifier: nil,
                rawTokens: tokens
            )
        }
    }

    // MARK: - Unicode Chunking & Tokenization

    /// Splits a string into UTF-16 `UniChar` chunks without ever splitting a surrogate pair.
    public static func chunkUTF16(_ text: String, maxUnitsPerChunk: Int = unicodeChunkSize) -> [[UniChar]] {
        let units = Array(text.utf16)
        guard !units.isEmpty else { return [] }
        let limit = max(2, maxUnitsPerChunk)
        var chunks: [[UniChar]] = []
        var idx = 0
        while idx < units.count {
            var end = min(units.count, idx + limit)
            if end < units.count && (0xD800...0xDBFF).contains(units[end - 1]) {
                end -= 1
            }
            if end <= idx {
                end = min(units.count, idx + 1)
            }
            chunks.append(Array(units[idx..<end]))
            idx = end
        }
        return chunks
    }

    /// Splits arbitrary Unicode text into literal segments, `\n` Return keystrokes, and `\t` Tab keystrokes.
    public static func tokenizeTypeText(_ text: String) -> [TypeTextToken] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var tokens: [TypeTextToken] = []
        var buffer = ""

        func flushBuffer() {
            if !buffer.isEmpty {
                tokens.append(.text(buffer))
                buffer = ""
            }
        }

        for ch in normalized {
            switch ch {
            case "\n":
                flushBuffer()
                tokens.append(.returnKey)
            case "\t":
                flushBuffer()
                tokens.append(.tabKey)
            default:
                buffer.append(ch)
            }
        }
        flushBuffer()
        return tokens
    }
}
