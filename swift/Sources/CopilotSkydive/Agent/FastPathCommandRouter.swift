import Foundation

/// Deterministic local action executed with zero LLM round-trip by `FastPathCommandRouter`.
public enum FastPathAction: Equatable, Sendable {
    case pressKeys(String)
    case scroll(dx: Int, dy: Int)
}

/// A matched zero-model local command with HUD status metadata.
public struct FastPathCommand: Equatable, Sendable {
    public let id: String
    public let action: FastPathAction
    public let statusLabel: String
    public let requiresBrowser: Bool

    public init(id: String, action: FastPathAction, statusLabel: String, requiresBrowser: Bool) {
        self.id = id
        self.action = action
        self.statusLabel = statusLabel
        self.requiresBrowser = requiresBrowser
    }
}

/// Pure, deterministic zero-model local command router (inspired by StarDive's fast-path).
///
/// Matches ONLY a tiny, strictly unambiguous allowlist of explicit single-intent local commands
/// gated by the current frontmost application bundle ID / category, and strictly rejects any
/// compound sentence, extra argument, negation, question, or ambiguous phrasing so those always
/// fall through to the normal Realtime LLM.
public enum FastPathCommandRouter {
    private static let browserBundleIDs: Set<String> = [
        "com.apple.safari",
        "com.apple.safaritechnologypreview",
        "com.google.chrome",
        "com.google.chrome.beta",
        "com.google.chrome.dev",
        "com.google.chrome.canary",
        "com.microsoft.edgemac",
        "com.microsoft.edgemac.beta",
        "com.microsoft.edgemac.dev",
        "com.microsoft.edgemac.canary",
        "company.thebrowser.browser",
        "org.mozilla.firefox",
        "org.mozilla.firefoxdeveloperedition",
        "org.mozilla.nightly"
    ]

    private static let browserAppNames: Set<String> = [
        "safari",
        "safari technology preview",
        "google chrome",
        "microsoft edge",
        "arc",
        "firefox"
    ]

    private static let negationPatterns: [String] = [
        "不要", "别", "不用", "不能", "勿", "取消", "不是", "先不", "暂不",
        "don't", "dont", "do not", "never", "cancel", "stop"
    ]

    private static let compoundPatterns: [String] = [
        "然后", "之后", "并且", "而且", "顺便", "同时", "接着", "完后", "后把", "再去", "再帮", "再发",
        ",", "，", ";", "；", "、", "\n", "\r"
    ]

    private static let politePrefixes: [String] = [
        "请帮我", "帮我", "请", "please "
    ]

    private static let browserCommands: [String: FastPathCommand] = {
        let refresh = FastPathCommand(
            id: "browser.refresh",
            action: .pressKeys("cmd+r"),
            statusLabel: "⚡ 刷新页面 (⌘R)",
            requiresBrowser: true
        )
        let back = FastPathCommand(
            id: "browser.back",
            action: .pressKeys("cmd+["),
            statusLabel: "⚡ 后退 (⌘[)",
            requiresBrowser: true
        )
        let forward = FastPathCommand(
            id: "browser.forward",
            action: .pressKeys("cmd+]"),
            statusLabel: "⚡ 前进 (⌘])",
            requiresBrowser: true
        )
        let newTab = FastPathCommand(
            id: "browser.new_tab",
            action: .pressKeys("cmd+t"),
            statusLabel: "⚡ 新建标签页 (⌘T)",
            requiresBrowser: true
        )
        let closeTab = FastPathCommand(
            id: "browser.close_tab",
            action: .pressKeys("cmd+w"),
            statusLabel: "⚡ 关闭标签页 (⌘W)",
            requiresBrowser: true
        )

        return [
            "刷新": refresh,
            "刷新一下": refresh,
            "刷新页面": refresh,
            "refresh": refresh,
            "reload": refresh,
            "后退": back,
            "go back": back,
            "前进": forward,
            "go forward": forward,
            "新建标签页": newTab,
            "new tab": newTab,
            "关闭标签页": closeTab,
            "close tab": closeTab
        ]
    }()

    private static let universalCommands: [String: FastPathCommand] = {
        let scrollDown = FastPathCommand(
            id: "universal.scroll_down",
            action: .scroll(dx: 0, dy: 420),
            statusLabel: "⚡ 向下滚动",
            requiresBrowser: false
        )
        let scrollUp = FastPathCommand(
            id: "universal.scroll_up",
            action: .scroll(dx: 0, dy: -420),
            statusLabel: "⚡ 向上滚动",
            requiresBrowser: false
        )
        let undo = FastPathCommand(
            id: "universal.undo",
            action: .pressKeys("cmd+z"),
            statusLabel: "⚡ 撤销 (⌘Z)",
            requiresBrowser: false
        )

        return [
            "往下滚": scrollDown,
            "往下滚一下": scrollDown,
            "向下滚动": scrollDown,
            "scroll down": scrollDown,
            "往上滚": scrollUp,
            "往上滚一下": scrollUp,
            "向上滚动": scrollUp,
            "scroll up": scrollUp,
            "撤销": undo,
            "撤销一下": undo,
            "undo": undo
        ]
    }()

    /// Returns `true` iff the given bundle ID (or fallback app name when bundle ID is empty)
    /// belongs to one of the supported desktop browsers (Safari, Chrome, Edge, Arc, Firefox).
    public static func isBrowserApp(bundleID: String, appName: String = "") -> Bool {
        let bid = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !bid.isEmpty {
            return browserBundleIDs.contains(bid)
        }
        let name = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !name.isEmpty && browserAppNames.contains(name)
    }

    /// Attempts to match `input` to a strictly unambiguous single-intent local command.
    /// Returns `nil` for any compound request, extra argument, negation, question, active waiting-input task,
    /// or browser-only command invoked outside a browser.
    public static func match(
        _ input: String,
        frontmostBundleID: String,
        frontmostAppName: String = "",
        hasWaitingInputTask: Bool = false
    ) -> FastPathCommand? {
        guard !hasWaitingInputTask else { return nil }

        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 32 else { return nil }

        if trimmed.contains("?") || trimmed.contains("？") {
            return nil
        }

        let lowered = trimmed.lowercased()
        let collapsed = lowered
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .joined(separator: " ")

        let strippedPunct = collapsed.trimmingCharacters(in: CharacterSet(charactersIn: ".!。！~"))
        guard !strippedPunct.isEmpty else { return nil }

        for neg in negationPatterns {
            if strippedPunct.contains(neg) {
                return nil
            }
        }
        let tokens = strippedPunct.split(separator: " ").map(String.init)
        let forbiddenWords: Set<String> = ["no", "not", "and", "then", "after", "before", "but", "or"]
        if tokens.contains(where: { forbiddenWords.contains($0) }) {
            return nil
        }
        for comp in compoundPatterns {
            if strippedPunct.contains(comp) {
                return nil
            }
        }

        var candidate = strippedPunct
        for prefix in politePrefixes {
            if candidate.hasPrefix(prefix) {
                let remainder = String(candidate.dropFirst(prefix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !remainder.isEmpty {
                    candidate = remainder
                }
                break
            }
        }

        if let universal = universalCommands[candidate] {
            return universal
        }

        if let browserCmd = browserCommands[candidate] {
            guard isBrowserApp(bundleID: frontmostBundleID, appName: frontmostAppName) else {
                return nil
            }
            return browserCmd
        }

        return nil
    }
}
