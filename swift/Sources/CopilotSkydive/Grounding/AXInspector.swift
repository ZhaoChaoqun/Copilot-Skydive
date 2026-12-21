import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public struct UIElementInfo: Sendable {
    public let id: Int
    public let role: String
    public let subrole: String
    public let label: String
    public let value: String
    public let frame: CGRect // global top-left screen coordinates
    public let focused: Bool
    public let enabled: Bool
}

public struct WindowEntry: Sendable {
    public let appName: String
    public let pid: pid_t
    public let title: String
    public let frame: CGRect
    public let isFrontmost: Bool

    public init(
        appName: String,
        pid: pid_t,
        title: String,
        frame: CGRect,
        isFrontmost: Bool
    ) {
        self.appName = appName
        self.pid = pid
        self.title = title
        self.frame = frame
        self.isFrontmost = isFrontmost
    }
}

public struct AppIdentity: Equatable, Sendable {
    public let name: String
    public let bundleID: String
    public let pid: pid_t

    public init(name: String, bundleID: String, pid: pid_t) {
        self.name = name
        self.bundleID = bundleID
        self.pid = pid
    }
}

/// Continuously observes macOS application activations and tracks the most recent
/// external (non-CopilotSkydive) frontmost application so text submission or overlay focus
/// never causes `AXInspector` to target CopilotSkydive itself.
public final class ExternalAppTracker: @unchecked Sendable {
    public static let shared = ExternalAppTracker()

    public let ownPID: pid_t
    public let ownBundleID: String

    private let lock = NSLock()
    private var lastExternal: AppIdentity?
    private var observerToken: NSObjectProtocol?

    public init(ownPID: pid_t = getpid(), ownBundleID: String = Bundle.main.bundleIdentifier ?? "com.copilot.skydive") {
        self.ownPID = ownPID
        self.ownBundleID = ownBundleID
    }

    deinit {
        if let token = observerToken {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
    }

    public func isSelfApp(pid: pid_t, bundleID: String? = nil, name: String? = nil) -> Bool {
        if pid <= 0 { return true }
        if pid == ownPID { return true }
        if let bid = bundleID, !bid.isEmpty {
            if bid == ownBundleID || bid == "com.copilot.skydive" {
                return true
            }
        }
        if let n = name, (n == "Copilot Skydive" || n == "CopilotSkydive") {
            return true
        }
        return false
    }

    public func startObserving() {
        lock.lock()
        let already = (observerToken != nil)
        lock.unlock()
        if !already {
            captureFrontmostIfExternal()
            let token = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.recordIfExternal(app)
            }
            lock.lock()
            observerToken = token
            lock.unlock()
        }
    }

    public func captureFrontmostIfExternal() {
        recordIfExternal(NSWorkspace.shared.frontmostApplication)
    }

    public func recordIfExternal(_ app: NSRunningApplication?) {
        guard let app, !app.isTerminated else { return }
        recordCandidate(
            pid: app.processIdentifier,
            name: app.localizedName ?? "Unknown",
            bundleID: app.bundleIdentifier ?? ""
        )
    }

    @discardableResult
    public func recordCandidate(pid: pid_t, name: String, bundleID: String) -> Bool {
        guard !isSelfApp(pid: pid, bundleID: bundleID, name: name) else { return false }
        let identity = AppIdentity(name: name.isEmpty ? "Unknown" : name, bundleID: bundleID, pid: pid)
        lock.lock()
        lastExternal = identity
        lock.unlock()
        return true
    }

    public func lastExternalApp() -> AppIdentity? {
        lock.lock()
        let current = lastExternal
        lock.unlock()
        return current
    }

    public func clear() {
        lock.lock()
        lastExternal = nil
        lock.unlock()
    }

    /// Pure resolution helper for unit testing and runtime fallback:
    /// 1) current frontmost if external
    /// 2) last recorded external app if alive
    /// 3) topmost external layer-0 window from `CGWindowListCopyWindowInfo`
    public func resolveTargetApp(
        currentFrontmost: AppIdentity?,
        windowFallback: [AppIdentity],
        isProcessAlive: (pid_t) -> Bool = { pid in
            guard pid > 0 else { return false }
            if let running = NSRunningApplication(processIdentifier: pid) {
                return !running.isTerminated
            }
            return kill(pid, 0) == 0
        }
    ) -> AppIdentity {
        if let front = currentFrontmost, !isSelfApp(pid: front.pid, bundleID: front.bundleID, name: front.name) {
            recordCandidate(pid: front.pid, name: front.name, bundleID: front.bundleID)
            return front
        }
        if let saved = lastExternalApp(), isProcessAlive(saved.pid) {
            return saved
        }
        if let win = windowFallback.first(where: { !isSelfApp(pid: $0.pid, bundleID: $0.bundleID, name: $0.name) }) {
            recordCandidate(pid: win.pid, name: win.name, bundleID: win.bundleID)
            return win
        }
        return AppIdentity(name: "Unknown", bundleID: "", pid: 0)
    }

    public func resolveLiveTargetApp() -> AppIdentity {
        let front: AppIdentity? = NSWorkspace.shared.frontmostApplication.map {
            AppIdentity(
                name: $0.localizedName ?? "Unknown",
                bundleID: $0.bundleIdentifier ?? "",
                pid: $0.processIdentifier
            )
        }
        if let front, !isSelfApp(pid: front.pid, bundleID: front.bundleID, name: front.name) {
            recordCandidate(pid: front.pid, name: front.name, bundleID: front.bundleID)
            return front
        }
        if let saved = lastExternalApp(),
           let running = NSRunningApplication(processIdentifier: saved.pid),
           !running.isTerminated {
            return saved
        }
        return resolveTargetApp(currentFrontmost: front, windowFallback: Self.topExternalLayer0Windows(excluding: self))
    }

    @discardableResult
    public func reactivateLastExternalApp() -> Bool {
        let target: AppIdentity?
        if let saved = lastExternalApp(),
           let running = NSRunningApplication(processIdentifier: saved.pid),
           !running.isTerminated {
            target = saved
        } else {
            target = Self.topExternalLayer0Windows(excluding: self).first
        }
        guard let target, target.pid > 0,
              let running = NSRunningApplication(processIdentifier: target.pid),
              !running.isTerminated else { return false }
        return running.activate(options: [.activateAllWindows])
    }

    private static func topExternalLayer0Windows(excluding tracker: ExternalAppTracker) -> [AppIdentity] {
        guard let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var result: [AppIdentity] = []
        for info in infoList {
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            if layer != 0 { continue }
            let pid = pid_t(info[kCGWindowOwnerPID as String] as? Int ?? 0)
            let name = info[kCGWindowOwnerName as String] as? String ?? ""
            let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
            if tracker.isSelfApp(pid: pid, bundleID: bundleID, name: name) { continue }
            guard let b = info[kCGWindowBounds as String] as? [String: Any],
                  let w = b["Width"] as? Double, let h = b["Height"] as? Double,
                  w >= 60, h >= 40 else { continue }
            result.append(AppIdentity(name: name.isEmpty ? "Unknown" : name, bundleID: bundleID, pid: pid))
        }
        return result
    }
}

private struct AXElementBox: Hashable {
    let element: AXUIElement

    func hash(into hasher: inout Hasher) {
        hasher.combine(CFHash(element))
    }

    static func == (lhs: AXElementBox, rhs: AXElementBox) -> Bool {
        CFEqual(lhs.element, rhs.element)
    }
}

/// Native macOS Accessibility (`AXUIElement`) inspector for UI tree enumeration,
/// structured calendar/text reading, menu-bar actions, window management, and hit-testing.
public final class AXInspector: @unchecked Sendable {
    public static let shared = AXInspector()

    private let lock = NSLock()
    private var cachedElements: [UIElementInfo] = []
    private var cachedPID: pid_t = 0
    private var cachedAt: CFAbsoluteTime = 0
    private var enabledAccessibilityPIDs: Set<pid_t> = []
    private let cacheTTL: CFAbsoluteTime = 4.0
    private let sparseElementThreshold: Int = 6

    private static let interactiveRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox",
        "AXPopUpButton", "AXMenuButton", "AXCheckBox", "AXRadioButton", "AXLink",
        "AXTab", "AXTabGroup", "AXMenuItem", "AXToolbarButton", "AXDisclosureTriangle",
        "AXRow", "AXCell", "AXSlider", "AXSegmentedControl", "AXSwitch", "AXOutlineRow",
        "AXStaticText", "AXWebArea"
    ]

    private init() {}

    public func invalidateCache() {
        lock.lock()
        cachedElements = []
        cachedAt = 0
        lock.unlock()
    }

    public func cachedElement(byID id: Int) -> UIElementInfo? {
        lock.lock()
        defer { lock.unlock() }
        return cachedElements.first(where: { $0.id == id })
    }

    /// Returns the target external frontmost app, NEVER returning CopilotSkydive itself.
    public func frontmostApp() -> (name: String, bundleID: String, pid: pid_t) {
        let app = ExternalAppTracker.shared.resolveLiveTargetApp()
        return (app.name, app.bundleID, app.pid)
    }

    /// Returns the screen-coordinate bounding rectangle of the focused/main window
    /// for `pid` (defaulting to the active external frontmost app), falling back to
    /// the topmost layer-0 window for that PID from `listWindows()`.
    public func activeWindowFrame(pid: pid_t? = nil) -> CGRect? {
        let targetPID = pid ?? frontmostApp().pid
        guard targetPID > 0, !ExternalAppTracker.shared.isSelfApp(pid: targetPID) else { return nil }

        if AXIsProcessTrusted() {
            let appEl = AXUIElementCreateApplication(targetPID)
            if let win = copyElementAttr(appEl, kAXFocusedWindowAttribute)
                ?? copyElementAttr(appEl, kAXMainWindowAttribute) {
                let rect = copyFrame(win)
                if rect.width >= 60 && rect.height >= 40 {
                    return rect
                }
            }
        }

        if let fallback = listWindows().first(where: { $0.pid == targetPID }) {
            return fallback.frame
        }
        return nil
    }

    @discardableResult
    private func enableAppAccessibility(_ appEl: AXUIElement, pid: pid_t) -> Bool {
        // Enable WebKit/Chromium/Electron/Teams/Slack/VS Code accessibility trees
        AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        lock.lock()
        if enabledAccessibilityPIDs.count > 256 {
            enabledAccessibilityPIDs.removeAll(keepingCapacity: true)
        }
        let isFirstEnable = enabledAccessibilityPIDs.insert(pid).inserted
        lock.unlock()
        return isFirstEnable
    }

    /// Walks the frontmost (or given PID) window AX tree and returns indexed interactive elements.
    public func inspectUI(pid: pid_t? = nil, displayRect: CGRect? = nil, maxElements: Int = 180) -> [UIElementInfo] {
        guard AXIsProcessTrusted() else { return [] }
        let targetPID = pid ?? frontmostApp().pid
        guard targetPID > 0, !ExternalAppTracker.shared.isSelfApp(pid: targetPID) else { return [] }

        lock.lock()
        if cachedPID == targetPID, !cachedElements.isEmpty, (CFAbsoluteTimeGetCurrent() - cachedAt) < cacheTTL {
            let copy = cachedElements
            lock.unlock()
            return copy
        }
        lock.unlock()

        let appEl = AXUIElementCreateApplication(targetPID)
        let firstEnable = enableAppAccessibility(appEl, pid: targetPID)

        func collectElements() -> [UIElementInfo] {
            let root: AXUIElement = copyElementAttr(appEl, kAXFocusedWindowAttribute)
                ?? copyElementAttr(appEl, kAXMainWindowAttribute)
                ?? appEl

            let focusedEl = copyElementAttr(appEl, kAXFocusedUIElementAttribute)
            var results: [UIElementInfo] = []
            var visited = 0
            let maxVisit = 2500
            let deadline = CFAbsoluteTimeGetCurrent() + 0.80

            func walk(_ el: AXUIElement, depth: Int) {
                if results.count >= maxElements || visited >= maxVisit || depth > 22 || CFAbsoluteTimeGetCurrent() > deadline {
                    return
                }
                visited += 1

                let role = copyStringAttr(el, kAXRoleAttribute) ?? ""
                let subrole = copyStringAttr(el, kAXSubroleAttribute) ?? ""
                let title = copyStringAttr(el, kAXTitleAttribute) ?? ""
                let desc = copyStringAttr(el, kAXDescriptionAttribute) ?? ""
                let placeholder = copyStringAttr(el, kAXPlaceholderValueAttribute) ?? ""
                let val = copyStringAttr(el, kAXValueAttribute) ?? ""
                let frame = copyFrame(el)

                let combinedLabel = [title, desc, placeholder]
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first(where: { !$0.isEmpty }) ?? ""

                let isUsefulRole = Self.interactiveRoles.contains(role)
                let onScreen = frame.width >= 4 && frame.height >= 4 && (displayRect == nil || frame.intersects(displayRect!))

                if isUsefulRole && onScreen && (!combinedLabel.isEmpty || !val.isEmpty || role == "AXTextField" || role == "AXTextArea" || role == "AXSearchField") {
                    // Skip giant container static text unless actionable
                    let isEditable = (role == "AXTextField" || role == "AXTextArea" || role == "AXSearchField" || role == "AXComboBox")
                    if role != "AXStaticText" || (!combinedLabel.isEmpty || !val.isEmpty) {
                        if role != "AXWebArea" {
                            let isFocused = focusedEl != nil && CFEqual(el, focusedEl!)
                            let enabled = copyBoolAttr(el, kAXEnabledAttribute) ?? true
                            let displayLabel = combinedLabel.isEmpty ? String(val.prefix(80)) : String(combinedLabel.prefix(80))
                            let displayVal = isEditable ? String(val.prefix(60)) : ""
                            results.append(UIElementInfo(
                                id: results.count + 1,
                                role: role,
                                subrole: subrole,
                                label: displayLabel,
                                value: displayVal,
                                frame: frame,
                                focused: isFocused,
                                enabled: enabled
                            ))
                        }
                    }
                }

                for child in copyChildren(el) {
                    walk(child, depth: depth + 1)
                    if results.count >= maxElements || visited >= maxVisit || CFAbsoluteTimeGetCurrent() > deadline {
                        break
                    }
                }
            }

            walk(root, depth: 0)
            return results
        }

        var results = collectElements()

        // Electron / Chromium / WebView2 apps (Teams, VS Code, Slack) materialize their accessibility DOM
        // asynchronously after `AXManualAccessibility` is enabled for the first time. Give them ~90ms once.
        if firstEnable && results.count <= sparseElementThreshold && !Thread.isMainThread {
            usleep(90_000)
            let retried = collectElements()
            if retried.count > results.count {
                results = retried
            }
        }

        lock.lock()
        cachedElements = results
        cachedPID = targetPID
        // Avoid caching empty/sparse trees for the full 4s TTL so Electron apps get re-inspected fresh,
        // while keeping `cachedElements` available for immediate `cachedElement(byID:)` lookups.
        cachedAt = results.count > sparseElementThreshold ? CFAbsoluteTimeGetCurrent() : 0
        lock.unlock()

        return results
    }

    public func formatInspectUI(_ elements: [UIElementInfo], limit: Int = 80) -> String {
        if elements.isEmpty {
            return "(No AX interactive elements found; ensure Accessibility permission is enabled or use visual target/OCR.)"
        }
        return elements.prefix(limit).map { e in
            let roleShort = e.role.replacingOccurrences(of: "AX", with: "")
            let focusMark = e.focused ? " [FOCUSED]" : ""
            let valPart = e.value.isEmpty ? "" : " val=\"\(e.value)\""
            return "#\(e.id) \(roleShort) \"\(e.label)\"\(valPart)\(focusMark) @(\(Int(e.frame.midX)),\(Int(e.frame.midY)) \(Int(e.frame.width))x\(Int(e.frame.height)))"
        }.joined(separator: "\n")
    }

    /// Reads full structured AX text from the focused window (especially fast & thorough on Calendar / Teams / Mail).
    public func readFullAXText(pid: pid_t? = nil, maxNodes: Int = 2500) -> String {
        guard AXIsProcessTrusted() else { return "" }
        let targetPID = pid ?? frontmostApp().pid
        guard targetPID > 0, !ExternalAppTracker.shared.isSelfApp(pid: targetPID) else { return "" }

        let appEl = AXUIElementCreateApplication(targetPID)
        enableAppAccessibility(appEl, pid: targetPID)
        let root = copyElementAttr(appEl, kAXFocusedWindowAttribute)
            ?? copyElementAttr(appEl, kAXMainWindowAttribute)
            ?? appEl

        var lines: [String] = []
        var seen: Set<String> = []
        var visited = 0
        let deadline = CFAbsoluteTimeGetCurrent() + 0.80

        func walk(_ el: AXUIElement, depth: Int) {
            if visited >= maxNodes || depth > 24 || CFAbsoluteTimeGetCurrent() > deadline { return }
            visited += 1
            for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
                if let s = copyStringAttr(el, attr)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !s.isEmpty, s.count <= 400, !seen.contains(s) {
                    seen.insert(s)
                    lines.append(s)
                }
            }
            for child in copyChildren(el) {
                walk(child, depth: depth + 1)
                if visited >= maxNodes || CFAbsoluteTimeGetCurrent() > deadline { break }
            }
        }
        walk(root, depth: 0)
        return lines.prefix(260).joined(separator: "\n")
    }

    /// Probes which AX element exists at a global top-left screen coordinate (for closed-loop `hit_element` verification).
    public func elementAt(screenPoint: CGPoint) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let sysWide = AXUIElementCreateSystemWide()
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sysWide, Float(screenPoint.x), Float(screenPoint.y), &hit) == .success,
              let el = hit else { return nil }
        let role = (copyStringAttr(el, kAXRoleAttribute) ?? "").replacingOccurrences(of: "AX", with: "")
        let label = [
            copyStringAttr(el, kAXTitleAttribute),
            copyStringAttr(el, kAXDescriptionAttribute),
            copyStringAttr(el, kAXValueAttribute)
        ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first(where: { !$0.isEmpty }) ?? ""
        return label.isEmpty ? role : "\(role) \"\(label.prefix(60))\""
    }

    /// Clicks a menu bar item by path, e.g. `["File", "New Window"]` or `"File > New Window"`.
    public func triggerMenuAction(path: [String], pid: pid_t? = nil) -> Result<String, NSError> {
        guard AXIsProcessTrusted() else {
            return .failure(NSError(domain: "CopilotSkydive.AX", code: -1, userInfo: [NSLocalizedDescriptionKey: "未授权辅助功能"]))
        }
        let targetPID = pid ?? frontmostApp().pid
        let appEl = AXUIElementCreateApplication(targetPID)
        guard let menuBar = copyElementAttr(appEl, kAXMenuBarAttribute) else {
            return .failure(NSError(domain: "CopilotSkydive.AX", code: -2, userInfo: [NSLocalizedDescriptionKey: "无法读取应用菜单栏"]))
        }
        var current: AXUIElement = menuBar
        for (idx, step) in path.enumerated() {
            let needle = step.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            var candidates = copyChildren(current)
            // Menu bar items hold an AXMenu child containing the submenu's items
            if candidates.count == 1, copyStringAttr(candidates[0], kAXRoleAttribute) == "AXMenu" {
                candidates = copyChildren(candidates[0])
            }
            guard let matched = candidates.first(where: {
                let t = (copyStringAttr($0, kAXTitleAttribute) ?? "").lowercased()
                return t == needle || t.contains(needle)
            }) else {
                return .failure(NSError(domain: "CopilotSkydive.AX", code: -3, userInfo: [
                    NSLocalizedDescriptionKey: "未找到菜单项 \"\(step)\""
                ]))
            }
            if idx == path.count - 1 {
                AXUIElementPerformAction(matched, kAXPressAction as CFString)
                return .success("Pressed menu: \(path.joined(separator: " > "))")
            }
            current = matched
        }
        return .failure(NSError(domain: "CopilotSkydive.AX", code: -4, userInfo: [NSLocalizedDescriptionKey: "空菜单路径"]))
    }

    /// Lists visible on-screen windows or focuses a matching window.
    public func listWindows() -> [WindowEntry] {
        guard let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let frontPID = frontmostApp().pid
        var entries: [WindowEntry] = []
        for info in infoList {
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            if layer != 0 { continue }
            let appName = info[kCGWindowOwnerName as String] as? String ?? ""
            let pid = pid_t(info[kCGWindowOwnerPID as String] as? Int ?? 0)
            if ExternalAppTracker.shared.isSelfApp(pid: pid, name: appName) { continue }
            let title = info[kCGWindowName as String] as? String ?? ""
            guard let b = info[kCGWindowBounds as String] as? [String: Any],
                  let x = b["X"] as? Double, let y = b["Y"] as? Double,
                  let w = b["Width"] as? Double, let h = b["Height"] as? Double,
                  w >= 60, h >= 40 else { continue }
            entries.append(WindowEntry(
                appName: appName,
                pid: pid,
                title: title,
                frame: CGRect(x: x, y: y, width: w, height: h),
                isFrontmost: pid == frontPID
            ))
        }
        return entries
    }

    /// Unminimizes all minimized AX windows belonging to `pid` and raises them to the front.
    /// If none are minimized, raises the app's main or first window so it surfaces reliably.
    @discardableResult
    public func unminimizeWindows(pid: pid_t) -> Int {
        guard AXIsProcessTrusted(), pid > 0, !ExternalAppTracker.shared.isSelfApp(pid: pid) else {
            return 0
        }
        let appEl = AXUIElementCreateApplication(pid)
        let windows = copyElementArrayAttr(appEl, kAXWindowsAttribute)
        var unminimizedCount = 0
        for win in windows {
            if copyBoolAttr(win, kAXMinimizedAttribute) == true {
                AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                unminimizedCount += 1
            }
        }
        if unminimizedCount == 0,
           let primary = copyElementAttr(appEl, kAXMainWindowAttribute) ?? windows.first {
            AXUIElementPerformAction(primary, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(primary, kAXMainAttribute as CFString, kCFBooleanTrue)
        }
        return unminimizedCount
    }

    public func focusWindow(appName: String?, titleContains: String?) -> String {
        let trimmedApp = appName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedTitle = titleContains?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let needleApp = trimmedApp.lowercased()
        let needleTitle = trimmedTitle.lowercased()
        let wins = listWindows()
        let matched = wins.first { w in
            let appOK = needleApp.isEmpty || w.appName.lowercased().contains(needleApp)
            let titleOK = needleTitle.isEmpty || w.title.lowercased().contains(needleTitle)
            return appOK && titleOK
        }

        if let target = matched {
            _ = unminimizeWindows(pid: target.pid)
            if let running = NSRunningApplication(processIdentifier: target.pid) {
                running.unhide()
                DesktopActions.runOnMainSync { NSApp?.yieldActivation(to: running) }
                running.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
            }
            if AXIsProcessTrusted() {
                let appEl = AXUIElementCreateApplication(target.pid)
                for win in copyElementArrayAttr(appEl, kAXWindowsAttribute) {
                    let wt = (copyStringAttr(win, kAXTitleAttribute) ?? "").lowercased()
                    if needleTitle.isEmpty || wt.contains(needleTitle) {
                        if copyBoolAttr(win, kAXMinimizedAttribute) == true {
                            AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                        }
                        AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                        AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
                        break
                    }
                }
            }
            return "Focused \(target.appName) (\(target.title))"
        }

        // Zero matching on-screen windows: try unminimizing & reopening via DesktopActions.openApp when appName is given.
        if !trimmedApp.isEmpty {
            if let running = DesktopActions.findRunningRegularApp(named: trimmedApp) {
                running.unhide()
                _ = unminimizeWindows(pid: running.processIdentifier)
            }
            switch DesktopActions.openApp(named: trimmedApp) {
            case .success(let msg):
                if !needleTitle.isEmpty, AXIsProcessTrusted(),
                   let running = DesktopActions.findRunningRegularApp(named: trimmedApp) {
                    usleep(180_000)
                    let appEl = AXUIElementCreateApplication(running.processIdentifier)
                    for win in copyElementArrayAttr(appEl, kAXWindowsAttribute) {
                        let wt = (copyStringAttr(win, kAXTitleAttribute) ?? "").lowercased()
                        if wt.contains(needleTitle) {
                            AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                            AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                            AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
                            break
                        }
                    }
                }
                return "Reopened & focused \(trimmedApp) (\(msg))"
            case .failure(let err):
                return "未找到匹配窗口且唤起失败 (app=\(trimmedApp), title=\(titleContains ?? "*")): \(err.localizedDescription)"
            }
        }

        return "未找到匹配窗口 (app=\(appName ?? "*"), title=\(titleContains ?? "*"))"
    }

    // MARK: - Low-level AX attribute helpers

    private func copyStringAttr(_ el: AXUIElement, _ attr: String) -> String? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success, let v = val else { return nil }
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    private func copyBoolAttr(_ el: AXUIElement, _ attr: String) -> Bool? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success, let v = val else { return nil }
        return (v as? Bool) ?? (v as? NSNumber)?.boolValue
    }

    private func copyElementAttr(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success, let v = val else { return nil }
        guard CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    private func copyElementArrayAttr(_ el: AXUIElement, _ attr: String) -> [AXUIElement] {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success, let arr = val as? [AXUIElement] else {
            return []
        }
        return arr
    }

    private func copyChildren(_ el: AXUIElement) -> [AXUIElement] {
        let visible = copyElementArrayAttr(el, kAXVisibleChildrenAttribute)
        let all = copyElementArrayAttr(el, kAXChildrenAttribute)
        if visible.isEmpty { return all }
        if all.isEmpty { return visible }
        var seen = Set<AXElementBox>()
        seen.reserveCapacity(visible.count + all.count)
        var merged: [AXUIElement] = []
        merged.reserveCapacity(visible.count + all.count)
        for child in visible {
            if seen.insert(AXElementBox(element: child)).inserted {
                merged.append(child)
            }
        }
        for child in all {
            if seen.insert(AXElementBox(element: child)).inserted {
                merged.append(child)
            }
        }
        return merged
    }

    private func copyFrame(_ el: AXUIElement) -> CGRect {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let pVal = posRef, let sVal = sizeRef,
              CFGetTypeID(pVal) == AXValueGetTypeID(),
              CFGetTypeID(sVal) == AXValueGetTypeID() else {
            return .zero
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        AXValueGetValue(pVal as! AXValue, .cgPoint, &pt)
        AXValueGetValue(sVal as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }
}
