import AppKit
import Carbon
import CoreGraphics
import Foundation

/// Detects if the user physically moves their mouse while the agent is acting (user input always wins).
public final class InterruptGuard: @unchecked Sendable {
    private var expectedPoint: CGPoint
    private let threshold: CGFloat = 28.0

    public init() {
        self.expectedPoint = CGEvent(source: nil)?.location ?? .zero
    }

    public func settle(at point: CGPoint? = nil) {
        self.expectedPoint = point ?? (CGEvent(source: nil)?.location ?? .zero)
    }

    public func checkInterrupted() -> Bool {
        let cur = CGEvent(source: nil)?.location ?? expectedPoint
        let dx = cur.x - expectedPoint.x
        let dy = cur.y - expectedPoint.y
        return hypot(dx, dy) > threshold
    }
}

/// Tokenized segment for `DesktopActions.typeText`, supporting `\n` (Return) and `\t` (Tab).
public enum TypeTextToken: Equatable, Sendable {
    case text(String)
    case returnKey
    case tabKey
}

/// Snapshot of `NSPasteboard.general` items so clipboard paste never clobbers the user's prior copy buffer.
public struct PasteboardSnapshot: Sendable {
    fileprivate let items: [[(String, Data)]]
}

/// Pure value representation of a running macOS application used for deterministic candidate filtering and testing.
public struct RunningAppCandidate: Equatable, Sendable {
    public let pid: pid_t
    public let localizedName: String
    public let bundleIdentifier: String
    public let bundleURL: URL?
    public let activationPolicy: NSApplication.ActivationPolicy
    public let isTerminated: Bool

    public init(
        pid: pid_t,
        localizedName: String,
        bundleIdentifier: String,
        bundleURL: URL? = nil,
        activationPolicy: NSApplication.ActivationPolicy,
        isTerminated: Bool = false
    ) {
        self.pid = pid
        self.localizedName = localizedName
        self.bundleIdentifier = bundleIdentifier
        self.bundleURL = bundleURL
        self.activationPolicy = activationPolicy
        self.isTerminated = isTerminated
    }

    public var bundleDisplayName: String {
        bundleURL?.deletingPathExtension().lastPathComponent ?? ""
    }
}

/// Native macOS desktop input executor via `CGEvent`, `NSPasteboard`, and `NSWorkspace`.
/// All `CGEvent` / `usleep` / `Process` work executes off the main thread on a dedicated serial queue;
/// `NSPasteboard.general` access is always safely dispatched onto the main thread with a main-thread
/// re-entrancy guard (never self-deadlocking via `DispatchQueue.main.sync`).
public enum DesktopActions {
    private static let inputQueue = DispatchQueue(
        label: "com.copilot.skydive.desktop-input",
        qos: .userInteractive
    )

    /// Executes `work` synchronously on the main thread without deadlocking if already on the main thread.
    @discardableResult
    public static func runOnMainSync<T>(_ work: () -> T) -> T {
        if Thread.isMainThread {
            return work()
        }
        return DispatchQueue.main.sync(execute: work)
    }

    /// Runs a blocking desktop input closure on the dedicated serial background input queue.
    public static func performOffMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { cont in
            inputQueue.async {
                cont.resume(returning: work())
            }
        }
    }

    public static func currentCursor() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    public static func isSecureInputEnabled() -> Bool {
        IsSecureEventInputEnabled()
    }

    public static func restoreCursor(_ point: CGPoint) {
        CGWarpMouseCursorPosition(point)
        if let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            move.post(tap: .cghidEventTap)
        }
    }

    public static func restoreCursorAsync(_ point: CGPoint) async {
        await performOffMain {
            restoreCursor(point)
        }
    }

    public static func move(to point: CGPoint, guard: InterruptGuard? = nil) {
        CGWarpMouseCursorPosition(point)
        if let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            ev.post(tap: .cghidEventTap)
        }
        `guard`?.settle(at: point)
    }

    public static func click(
        at point: CGPoint,
        button: String = "left",
        count: Int = 1,
        modifiers: [String] = [],
        guard: InterruptGuard? = nil
    ) {
        let flags = modifierFlags(modifiers)
        let (downType, upType, cgBtn): (CGEventType, CGEventType, CGMouseButton) = {
            switch button.lowercased() {
            case "right":  return (.rightMouseDown, .rightMouseUp, .right)
            case "middle": return (.otherMouseDown, .otherMouseUp, .center)
            default:       return (.leftMouseDown, .leftMouseUp, .left)
            }
        }()

        move(to: point, guard: `guard`)
        usleep(22_000)

        for clickNum in 1...max(1, min(3, count)) {
            if let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: point, mouseButton: cgBtn),
               let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: point, mouseButton: cgBtn) {
                down.setIntegerValueField(.mouseEventClickState, value: Int64(clickNum))
                up.setIntegerValueField(.mouseEventClickState, value: Int64(clickNum))
                if !flags.isEmpty {
                    down.flags = flags
                    up.flags = flags
                }
                down.post(tap: .cghidEventTap)
                usleep(24_000)
                up.post(tap: .cghidEventTap)
                usleep(32_000)
            }
        }
        `guard`?.settle(at: point)
    }

    public static func clickAsync(
        at point: CGPoint,
        button: String = "left",
        count: Int = 1,
        modifiers: [String] = [],
        guard: InterruptGuard? = nil
    ) async {
        await performOffMain {
            click(at: point, button: button, count: count, modifiers: modifiers, guard: `guard`)
        }
    }

    public static func drag(from start: CGPoint, to end: CGPoint, guard: InterruptGuard? = nil) {
        move(to: start, guard: `guard`)
        usleep(25_000)
        if let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left) {
            down.post(tap: .cghidEventTap)
        }
        let steps = 16
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let p = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            if let drag = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left) {
                drag.post(tap: .cghidEventTap)
            }
            usleep(12_000)
        }
        if let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left) {
            up.post(tap: .cghidEventTap)
        }
        `guard`?.settle(at: end)
    }

    public static func dragAsync(from start: CGPoint, to end: CGPoint, guard: InterruptGuard? = nil) async {
        await performOffMain {
            drag(from: start, to: end, guard: `guard`)
        }
    }

    public static func scroll(at point: CGPoint?, dx: Int, dy: Int, guard: InterruptGuard? = nil) {
        if let point {
            move(to: point, guard: `guard`)
            usleep(20_000)
        }
        // Negative dy scrolls up (wheel delta positive); positive dy scrolls down (wheel delta negative)
        let wheelY = Int32(-dy)
        let wheelX = Int32(-dx)
        if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: wheelY, wheel2: wheelX, wheel3: 0) {
            ev.post(tap: .cghidEventTap)
        }
    }

    public static func scrollAsync(at point: CGPoint?, dx: Int, dy: Int, guard: InterruptGuard? = nil) async {
        await performOffMain {
            scroll(at: point, dx: dx, dy: dy, guard: `guard`)
        }
    }

    /// Splits arbitrary Unicode text into literal paste segments, `\n` Return keystrokes, and `\t` Tab keystrokes.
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

    /// Captures all current items/types from `NSPasteboard.general` safely on the main thread.
    public static func snapshotPasteboard() -> PasteboardSnapshot {
        runOnMainSync {
            let pb = NSPasteboard.general
            var allItems: [[(String, Data)]] = []
            for item in pb.pasteboardItems ?? [] {
                var pairs: [(String, Data)] = []
                for type in item.types {
                    if let data = item.data(forType: type) {
                        pairs.append((type.rawValue, data))
                    }
                }
                if !pairs.isEmpty {
                    allItems.append(pairs)
                }
            }
            return PasteboardSnapshot(items: allItems)
        }
    }

    /// Writes `str` to `NSPasteboard.general` safely on the main thread and returns the resulting `changeCount`.
    @discardableResult
    public static func setClipboardString(_ str: String) -> Int {
        runOnMainSync {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(str, forType: .string)
            return pb.changeCount
        }
    }

    /// Restores a previously captured `PasteboardSnapshot` if nobody else modified the clipboard since `expectedChangeCount`.
    public static func restorePasteboard(_ snapshot: PasteboardSnapshot, ifChangeCountEquals expectedChangeCount: Int) {
        runOnMainSync {
            let pb = NSPasteboard.general
            guard pb.changeCount == expectedChangeCount else { return }
            pb.clearContents()
            guard !snapshot.items.isEmpty else { return }
            var restored: [NSPasteboardItem] = []
            for pairs in snapshot.items {
                let item = NSPasteboardItem()
                for (rawType, data) in pairs {
                    item.setData(data, forType: NSPasteboard.PasteboardType(rawType))
                }
                restored.append(item)
            }
            pb.writeObjects(restored)
        }
    }

    /// Temporarily places `str` on `NSPasteboard.general`, invokes `operation()`, and restores the prior clipboard.
    /// Safe to invoke from BOTH main thread (`@MainActor`) and background threads without deadlocking.
    public static func withTemporaryClipboardString(_ str: String, operation: () -> Void) {
        let saved = snapshotPasteboard()
        let writtenChangeCount = setClipboardString(str)
        operation()
        restorePasteboard(saved, ifChangeCountEquals: writtenChangeCount)
    }

    /// Reliably enters arbitrary Unicode/CJK/emoji text via pasteboard + Cmd+V (preserving prior clipboard),
    /// handling embedded `\n` as Return and `\t` as Tab keystrokes.
    public static func typeText(_ text: String) {
        let tokens = tokenizeTypeText(text)
        guard !tokens.isEmpty else { return }

        let hasTextSegments = tokens.contains {
            if case .text = $0 { return true }
            return false
        }
        let saved = hasTextSegments ? snapshotPasteboard() : nil
        var lastWrittenChangeCount: Int?

        for token in tokens {
            switch token {
            case .text(let seg):
                lastWrittenChangeCount = setClipboardString(seg)
                pressKeys("cmd+v", repeatCount: 1)
                usleep(95_000)
            case .returnKey:
                pressKeys("return", repeatCount: 1)
                usleep(35_000)
            case .tabKey:
                pressKeys("tab", repeatCount: 1)
                usleep(35_000)
            }
        }

        if let saved, let expected = lastWrittenChangeCount {
            // Brief grace period so target apps finish reading pasteboard asynchronously before restoration.
            usleep(60_000)
            restorePasteboard(saved, ifChangeCountEquals: expected)
        }
    }

    /// Non-blocking async text entry: posts all `CGEvent`/`usleep` on `inputQueue`, keeping `@MainActor` free.
    public static func typeTextAsync(_ text: String, submit: Bool = false) async {
        await performOffMain {
            typeText(text)
            if submit {
                pressKeys("return", repeatCount: 1)
            }
        }
    }

    public static func pressKeys(_ chord: String, repeatCount: Int = 1) {
        let parsed = parseChord(chord)
        guard let keyCode = parsed.keyCode else { return }
        let reps = max(1, min(20, repeatCount))
        for _ in 0..<reps {
            if let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
               let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) {
                if !parsed.flags.isEmpty {
                    down.flags = parsed.flags
                    up.flags = parsed.flags
                }
                down.post(tap: .cghidEventTap)
                usleep(18_000)
                up.post(tap: .cghidEventTap)
                usleep(28_000)
            }
        }
    }

    public static func pressKeysAsync(_ chord: String, repeatCount: Int = 1) async {
        await performOffMain {
            pressKeys(chord, repeatCount: repeatCount)
        }
    }

    /// Pure candidate selection for `openApp`: strictly restricts matches to non-terminated
    /// `.regular` GUI applications (never `.accessory` / `.prohibited` WebView, Widget, or Helper processes),
    /// prioritizing exact `bundleIdentifier` / `localizedName` / bundle-name matches ahead of fuzzy matches.
    public static func selectRunningAppCandidate(
        named query: String,
        from candidates: [RunningAppCandidate]
    ) -> RunningAppCandidate? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }

        let regular = candidates.filter { !$0.isTerminated && $0.activationPolicy == .regular }
        guard !regular.isEmpty else { return nil }

        // 1. Exact bundleIdentifier match
        if let exactBundle = regular.first(where: {
            !$0.bundleIdentifier.isEmpty && $0.bundleIdentifier.caseInsensitiveCompare(needle) == .orderedSame
        }) {
            return exactBundle
        }
        // 2. Exact localizedName match
        if let exactName = regular.first(where: {
            !$0.localizedName.isEmpty && $0.localizedName.caseInsensitiveCompare(needle) == .orderedSame
        }) {
            return exactName
        }
        // 3. Exact bundle filename match (e.g. "Calendar" -> /System/Applications/Calendar.app even on Chinese locale)
        if let exactBundleName = regular.first(where: {
            let bn = $0.bundleDisplayName
            return !bn.isEmpty && bn.caseInsensitiveCompare(needle) == .orderedSame
        }) {
            return exactBundleName
        }
        // 4. LocalizedName prefix match (shortest name wins to prefer primary app over longer variants)
        let prefixMatches = regular.filter {
            !$0.localizedName.isEmpty && $0.localizedName.lowercased().hasPrefix(needle.lowercased())
        }
        if let bestPrefix = prefixMatches.min(by: { $0.localizedName.count < $1.localizedName.count }) {
            return bestPrefix
        }
        // 5. Fuzzy contains on localizedName -> bundleDisplayName -> bundleIdentifier
        let nameContains = regular.filter {
            $0.localizedName.localizedCaseInsensitiveContains(needle)
        }
        if let bestName = nameContains.min(by: { $0.localizedName.count < $1.localizedName.count }) {
            return bestName
        }
        let bundleNameContains = regular.filter {
            !$0.bundleDisplayName.isEmpty && $0.bundleDisplayName.localizedCaseInsensitiveContains(needle)
        }
        if let bestBundleName = bundleNameContains.min(by: { $0.bundleDisplayName.count < $1.bundleDisplayName.count }) {
            return bestBundleName
        }
        let bundleIDContains = regular.filter {
            !$0.bundleIdentifier.isEmpty && $0.bundleIdentifier.localizedCaseInsensitiveContains(needle)
        }
        if let bestBundleID = bundleIDContains.min(by: { $0.bundleIdentifier.count < $1.bundleIdentifier.count }) {
            return bestBundleID
        }
        return nil
    }

    /// Finds the best matching currently running `.regular` `NSRunningApplication` for `query`.
    public static func findRunningRegularApp(named query: String) -> NSRunningApplication? {
        let running = NSWorkspace.shared.runningApplications
        let candidates = running.map {
            RunningAppCandidate(
                pid: $0.processIdentifier,
                localizedName: $0.localizedName ?? "",
                bundleIdentifier: $0.bundleIdentifier ?? "",
                bundleURL: $0.bundleURL,
                activationPolicy: $0.activationPolicy,
                isTerminated: $0.isTerminated
            )
        }
        guard let selected = selectRunningAppCandidate(named: query, from: candidates) else {
            return nil
        }
        return running.first(where: { $0.processIdentifier == selected.pid && !$0.isTerminated })
    }

    @discardableResult
    private static func launchViaOpenCommand(target: String) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-a", target]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    public static func openApp(named name: String) -> Result<String, NSError> {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(NSError(domain: "CopilotSkydive.Actions", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "应用名称为空"
            ]))
        }

        let bundleURLFromID = NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed)

        // Match already-running `.regular` app only (never helper/WebView/Widget background processes).
        let running: NSRunningApplication? = findRunningRegularApp(named: trimmed) ?? {
            guard let url = bundleURLFromID else { return nil }
            return NSWorkspace.shared.runningApplications.first { app in
                !app.isTerminated
                    && app.activationPolicy == .regular
                    && (app.bundleURL?.standardizedFileURL == url.standardizedFileURL
                        || (app.bundleIdentifier?.caseInsensitiveCompare(trimmed) == .orderedSame))
            }
        }()

        if let running {
            let reopenTarget = running.bundleURL?.path ?? running.localizedName ?? trimmed
            // Trigger standard macOS reopen (`rapp`) event via `/usr/bin/open -a` so closed main windows resurface.
            let reopened = launchViaOpenCommand(target: reopenTarget)
            if !reopened, let url = running.bundleURL ?? bundleURLFromID {
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                NSWorkspace.shared.openApplication(at: url, configuration: cfg)
            }
            running.unhide()
            runOnMainSync { NSApp?.yieldActivation(to: running) }
            running.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
            _ = AXInspector.shared.unminimizeWindows(pid: running.processIdentifier)
            // Re-activate once after unminimizing so WindowServer transfers frontmost focus cleanly.
            runOnMainSync { NSApp?.yieldActivation(to: running) }
            running.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
            return .success("Activated \(running.localizedName ?? trimmed)")
        }

        // Not currently running as a regular app: launch by resolved bundle URL or app name.
        if let url = bundleURLFromID {
            if launchViaOpenCommand(target: url.path) {
                return .success("Opened \(trimmed)")
            }
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: cfg)
            return .success("Opened \(trimmed)")
        }

        if launchViaOpenCommand(target: trimmed) {
            return .success("Launched \(trimmed)")
        }
        return .failure(NSError(domain: "CopilotSkydive.Actions", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "无法打开应用：\(trimmed)"
        ]))
    }

    public static func openAppAsync(named name: String) async -> Result<String, NSError> {
        await performOffMain {
            openApp(named: name)
        }
    }

    public static func openURL(_ raw: String) -> Result<String, NSError> {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return .failure(NSError(domain: "CopilotSkydive.Actions", code: -2, userInfo: [
                NSLocalizedDescriptionKey: "仅允许打开 http/https URL"
            ]))
        }
        NSWorkspace.shared.open(url)
        return .success("Opened \(raw)")
    }

    // MARK: - Key chord parser

    public static func parseChord(_ chord: String) -> (keyCode: CGKeyCode?, flags: CGEventFlags) {
        let parts = chord
            .lowercased()
            .replacingOccurrences(of: " ", with: "")
            .split(separator: "+")
            .map(String.init)
        var flags: CGEventFlags = []
        var keyName = ""
        for p in parts {
            switch p {
            case "cmd", "command", "meta", "super": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt", "opt", "option": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default: keyName = p
            }
        }
        return (virtualKeyCode(for: keyName), flags)
    }

    private static func modifierFlags(_ mods: [String]) -> CGEventFlags {
        var f: CGEventFlags = []
        for m in mods {
            switch m.lowercased() {
            case "cmd", "command": f.insert(.maskCommand)
            case "shift": f.insert(.maskShift)
            case "alt", "opt", "option": f.insert(.maskAlternate)
            case "ctrl", "control": f.insert(.maskControl)
            default: break
            }
        }
        return f
    }

    public static func virtualKeyCode(for name: String) -> CGKeyCode? {
        let table: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
            "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
            "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36, "enter": 36,
            "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45,
            "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50, "backspace": 51, "delete": 51,
            "esc": 53, "escape": 53,
            "f5": 96, "f6": 97, "f7": 98, "f3": 99, "f8": 100, "f9": 101, "f11": 103, "f10": 109,
            "f12": 111, "home": 115, "pageup": 116, "forwarddelete": 117, "f4": 118, "end": 119,
            "f2": 120, "pagedown": 121, "f1": 122, "left": 123, "right": 124, "down": 125, "up": 126
        ]
        return table[name.lowercased()]
    }
}
