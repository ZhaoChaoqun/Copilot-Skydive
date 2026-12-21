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

/// Lightweight tree node model used for deterministic unit testing and pure selection logic
/// of `AXInspector.selectDeepestLeaf(root:at:maxNodes:)`.
public struct AXHitNode: Equatable, Sendable {
    public let id: String
    public let role: String
    public let label: String
    public let frame: CGRect
    public let children: [AXHitNode]

    public init(id: String, role: String, label: String = "", frame: CGRect, children: [AXHitNode] = []) {
        self.id = id
        self.role = role
        self.label = label
        self.frame = frame
        self.children = children
    }

    public var area: CGFloat {
        max(0, frame.width) * max(0, frame.height)
    }
}

/// Diagnostic result of Electron/Chromium accessibility activation & bounded materialization retry.
public struct ElectronActivationResult: Equatable, Sendable {
    public let wasCached: Bool
    public let setAttributeOrder: [String]
    public let retryDelaysMs: [Int]
    public let finalElementCount: Int

    public init(wasCached: Bool, setAttributeOrder: [String], retryDelaysMs: [Int], finalElementCount: Int) {
        self.wasCached = wasCached
        self.setAttributeOrder = setAttributeOrder
        self.retryDelaysMs = retryDelaysMs
        self.finalElementCount = finalElementCount
    }
}

/// Native macOS Accessibility (`AXUIElement`) inspector for UI tree enumeration,
/// structured calendar/text reading, menu-bar actions, window management, and hit-testing.
public final class AXInspector: @unchecked Sendable {
    public static let shared = AXInspector()

    /// Hard per-IPC AX messaging timeout (0.25s) to reduce Electron/Teams freeze hangs from macOS default 6.0s.
    public static let defaultMessagingTimeout: Float = 0.25

    /// Bounded Electron/Chromium AX DOM materialization retry schedule (first access only).
    public static let electronMaterializationRetryDelaysMs: [Int] = [60, 120]

    /// Maximum DFS nodes inspected during `elementOrDeepest(at:)` coarse-container refinement.
    public static let deepestHitMaxNodes: Int = 3000

    /// Coarse AX container roles that trigger `elementOrDeepest(at:)` leaf-node refinement.
    public static let coarseContainerRoles: Set<String> = [
        "AXWindow", "AXGroup", "AXScrollArea", "AXSplitGroup", "AXWebArea",
        "AXApplication", "AXSheet", "AXLayoutArea", "AXUnknown"
    ]

    private let lock = NSLock()
    private var cachedElements: [UIElementInfo] = []
    private var cachedPID: pid_t = 0
    private var cachedAt: CFAbsoluteTime = 0
    private var cachedFrameGeneration: UInt64 = 0
    private var enhancedPIDs: Set<pid_t> = []
    private let cacheTTL: CFAbsoluteTime = 4.0
    private let sparseElementThreshold: Int = 6

    private static let interactiveRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox",
        "AXPopUpButton", "AXMenuButton", "AXCheckBox", "AXRadioButton", "AXLink",
        "AXTab", "AXTabGroup", "AXMenuItem", "AXToolbarButton", "AXDisclosureTriangle",
        "AXRow", "AXCell", "AXSlider", "AXSegmentedControl", "AXSwitch", "AXOutlineRow",
        "AXStaticText", "AXWebArea"
    ]

    public init() {}

    /// Applies the 0.25s anti-hang messaging timeout to any `AXUIElement` (`systemWide`, `appElement`, `windowElement`).
    public static func applyMessagingTimeout(_ element: AXUIElement, timeout: Float = AXInspector.defaultMessagingTimeout) {
        AXUIElementSetMessagingTimeout(element, timeout)
    }

    /// Identifies Electron / Chromium / WebView2 apps that need `AXManualAccessibility` -> `AXEnhancedUserInterface`
    /// activation and bounded first-access materialization retries.
    public static func isElectronOrChromiumApp(bundleID: String?, appName: String? = nil) -> Bool {
        let bid = (bundleID ?? "").lowercased()
        let name = (appName ?? "").lowercased()
        let electronBundleMarkers = [
            "com.microsoft.teams", "com.microsoft.vscode", "com.tinyspeck.slackmacgap",
            "com.google.chrome", "com.microsoft.edgemac", "com.hnc.discord",
            "notion.id", "md.obsidian", "com.figma.desktop", "com.linear",
            "com.todesktop", "com.brave.browser", "company.thebrowser.browser",
            "com.spotify.client", "org.chromium", "com.github.electron"
        ]
        if electronBundleMarkers.contains(where: { bid.hasPrefix($0) || bid.contains($0) }) {
            return true
        }
        let nameMarkers = ["teams", "electron", "visual studio code", "vs code", "slack", "chrome", "edge", "discord", "cursor", "notion", "obsidian", "figma"]
        return nameMarkers.contains(where: { name.contains($0) })
    }

    public func isEnhancedPID(_ pid: pid_t) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return enhancedPIDs.contains(pid)
    }

    public func resetEnhancedPIDs() {
        lock.lock()
        enhancedPIDs.removeAll()
        lock.unlock()
    }

    public func invalidateCache() {
        lock.lock()
        cachedElements = []
        cachedAt = 0
        cachedFrameGeneration = 0
        lock.unlock()
    }

    public func cacheGeneration() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return cachedFrameGeneration
    }

    /// Stores elements with an explicit frame generation (useful for both runtime caching and deterministic tests).
    public func storeCachedElements(_ elements: [UIElementInfo], pid: pid_t, frameGeneration: UInt64) {
        lock.lock()
        cachedElements = elements
        cachedPID = pid
        cachedFrameGeneration = frameGeneration
        cachedAt = elements.count > sparseElementThreshold ? CFAbsoluteTimeGetCurrent() : 0
        lock.unlock()
    }

    /// Looks up a cached `#element_id`. When `expectedGeneration` is supplied, rejects stale caches whose
    /// generation does not match `expectedGeneration`.
    public func cachedElement(byID id: Int, expectedGeneration: UInt64? = nil) -> UIElementInfo? {
        lock.lock()
        defer { lock.unlock() }
        if let expected = expectedGeneration, cachedFrameGeneration != expected {
            return nil
        }
        return cachedElements.first(where: { $0.id == id })
    }

    /// Returns the target external frontmost app, NEVER returning CopilotSkydive itself.
    public func frontmostApp() -> (name: String, bundleID: String, pid: pid_t) {
        let app = ExternalAppTracker.shared.resolveLiveTargetApp()
        return (app.name, app.bundleID, app.pid)
    }

    /// Pure cross-Space window deduplication merger preserving discovery order:
    /// merges `kAXWindowsAttribute` + `kAXMainWindowAttribute` + `kAXFocusedWindowAttribute` +
    /// focused element's `kAXWindowAttribute`.
    public static func mergeCrossSpaceWindows<W>(
        axWindows: [W],
        mainWindow: W?,
        focusedWindow: W?,
        focusedElementWindow: W?,
        isEqual: (W, W) -> Bool
    ) -> [W] {
        var candidates: [W] = axWindows
        if let mainWindow { candidates.append(mainWindow) }
        if let focusedWindow { candidates.append(focusedWindow) }
        if let focusedElementWindow { candidates.append(focusedElementWindow) }

        var merged: [W] = []
        merged.reserveCapacity(candidates.count)
        for win in candidates {
            if !merged.contains(where: { isEqual($0, win) }) {
                merged.append(win)
            }
        }
        return merged
    }

    /// Returns all accessible windows for `appEl` across Spaces (merging `kAXWindowsAttribute`,
    /// `kAXMainWindowAttribute`, `kAXFocusedWindowAttribute`, and focused element's `kAXWindowAttribute`,
    /// deduplicated via `CFEqual`, with 0.25s timeout set on every returned window).
    public func allWindows(for appEl: AXUIElement) -> [AXUIElement] {
        Self.applyMessagingTimeout(appEl)
        let axWins = copyElementArrayAttr(appEl, kAXWindowsAttribute)
        let mainWin = copyElementAttr(appEl, kAXMainWindowAttribute)
        let focusedWin = copyElementAttr(appEl, kAXFocusedWindowAttribute)
        let focusedElWin: AXUIElement? = {
            guard let focusedEl = copyElementAttr(appEl, kAXFocusedUIElementAttribute) else { return nil }
            Self.applyMessagingTimeout(focusedEl)
            return copyElementAttr(focusedEl, kAXWindowAttribute)
        }()

        let merged = Self.mergeCrossSpaceWindows(
            axWindows: axWins,
            mainWindow: mainWin,
            focusedWindow: focusedWin,
            focusedElementWindow: focusedElWin,
            isEqual: { CFEqual($0, $1) }
        )
        for win in merged {
            Self.applyMessagingTimeout(win)
        }
        return merged
    }

    /// Returns the screen-coordinate bounding rectangle of the focused/main window
    /// for `pid` (defaulting to the active external frontmost app), falling back to
    /// cross-Space merged AX windows and then `listWindows()`.
    public func activeWindowFrame(pid: pid_t? = nil) -> CGRect? {
        let targetPID = pid ?? frontmostApp().pid
        guard targetPID > 0, !ExternalAppTracker.shared.isSelfApp(pid: targetPID) else { return nil }

        if AXIsProcessTrusted() {
            let appEl = AXUIElementCreateApplication(targetPID)
            Self.applyMessagingTimeout(appEl)
            for win in allWindows(for: appEl) {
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

    /// Core testable Electron/Chromium activation + bounded 60ms/120ms retry state machine:
    /// - First access: sets `AXManualAccessibility = true` BEFORE `AXEnhancedUserInterface = true`,
    ///   caches `pid` in `enhancedPIDs`, and performs bounded 60ms then 120ms retries if the tree is sparse.
    /// - Subsequent accesses (cache hit): zero attribute re-set and zero extra sleep wait.
    public func activateAndCollectWithRetry(
        pid: pid_t,
        sparseThreshold: Int = 6,
        allowRetrySleep: Bool = true,
        setAttribute: (String) -> Void,
        collectCount: () -> Int,
        sleepMs: (Int) -> Void = { ms in usleep(useconds_t(max(0, ms) * 1000)) }
    ) -> ElectronActivationResult {
        lock.lock()
        let alreadyEnhanced = enhancedPIDs.contains(pid)
        if !alreadyEnhanced {
            if enhancedPIDs.count > 256 {
                enhancedPIDs.removeAll(keepingCapacity: true)
            }
            enhancedPIDs.insert(pid)
        }
        lock.unlock()

        var setOrder: [String] = []
        if !alreadyEnhanced {
            // Order matters for Electron/Chromium: AXManualAccessibility first, then AXEnhancedUserInterface.
            setAttribute("AXManualAccessibility")
            setOrder.append("AXManualAccessibility")
            setAttribute("AXEnhancedUserInterface")
            setOrder.append("AXEnhancedUserInterface")
        }

        var count = collectCount()
        var sleptDelays: [Int] = []

        if !alreadyEnhanced && allowRetrySleep && count <= sparseThreshold {
            for delayMs in Self.electronMaterializationRetryDelaysMs {
                sleepMs(delayMs)
                sleptDelays.append(delayMs)
                let retried = collectCount()
                if retried > count {
                    count = retried
                }
                if count > sparseThreshold {
                    break
                }
            }
        }

        return ElectronActivationResult(
            wasCached: alreadyEnhanced,
            setAttributeOrder: setOrder,
            retryDelaysMs: sleptDelays,
            finalElementCount: count
        )
    }

    @discardableResult
    private func enableAppAccessibility(_ appEl: AXUIElement, pid: pid_t) -> Bool {
        Self.applyMessagingTimeout(appEl)
        lock.lock()
        let alreadyEnhanced = enhancedPIDs.contains(pid)
        if !alreadyEnhanced {
            if enhancedPIDs.count > 256 {
                enhancedPIDs.removeAll(keepingCapacity: true)
            }
            enhancedPIDs.insert(pid)
        }
        lock.unlock()

        if !alreadyEnhanced {
            // First set AXManualAccessibility = true, then AXEnhancedUserInterface = true
            AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            return true
        }
        return false
    }

    /// Walks the frontmost (or given PID) window AX tree and returns indexed interactive elements.
    public func inspectUI(
        pid: pid_t? = nil,
        displayRect: CGRect? = nil,
        maxElements: Int = 180,
        frameGeneration: UInt64? = nil
    ) -> [UIElementInfo] {
        guard AXIsProcessTrusted() else { return [] }
        let targetPID = pid ?? frontmostApp().pid
        guard targetPID > 0, !ExternalAppTracker.shared.isSelfApp(pid: targetPID) else { return [] }

        let activeGen = frameGeneration ?? ActionGate.shared.currentGeneration

        lock.lock()
        if cachedPID == targetPID,
           cachedFrameGeneration == activeGen,
           !cachedElements.isEmpty,
           (CFAbsoluteTimeGetCurrent() - cachedAt) < cacheTTL {
            let copy = cachedElements
            lock.unlock()
            return copy
        }
        lock.unlock()

        let appEl = AXUIElementCreateApplication(targetPID)
        Self.applyMessagingTimeout(appEl)

        func collectElements() -> [UIElementInfo] {
            let windows = allWindows(for: appEl)
            let roots: [AXUIElement] = windows.isEmpty ? [appEl] : [windows[0]]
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

            for root in roots {
                Self.applyMessagingTimeout(root)
                walk(root, depth: 0)
            }
            return results
        }

        var results: [UIElementInfo] = []
        _ = activateAndCollectWithRetry(
            pid: targetPID,
            sparseThreshold: sparseElementThreshold,
            allowRetrySleep: !Thread.isMainThread,
            setAttribute: { attr in
                AXUIElementSetAttributeValue(appEl, attr as CFString, kCFBooleanTrue)
            },
            collectCount: {
                let collected = collectElements()
                if collected.count >= results.count {
                    results = collected
                }
                return results.count
            }
        )

        storeCachedElements(results, pid: targetPID, frameGeneration: activeGen)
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

    /// Reads full structured AX text from the focused/cross-Space merged windows
    /// (especially fast & thorough on Calendar / Teams / Mail).
    public func readFullAXText(pid: pid_t? = nil, maxNodes: Int = 2500) -> String {
        guard AXIsProcessTrusted() else { return "" }
        let targetPID = pid ?? frontmostApp().pid
        guard targetPID > 0, !ExternalAppTracker.shared.isSelfApp(pid: targetPID) else { return "" }

        let appEl = AXUIElementCreateApplication(targetPID)
        enableAppAccessibility(appEl, pid: targetPID)
        let windows = allWindows(for: appEl)
        let root = windows.first ?? appEl
        Self.applyMessagingTimeout(root)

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

    /// Pure bounded-DFS deepest leaf selector used for testing and matching `elementOrDeepest(at:)`:
    /// traverses at most `maxNodes` (default 3000) nodes and selects the smallest-area leaf node containing `point`.
    public static func selectDeepestLeaf(
        root: AXHitNode,
        at point: CGPoint,
        maxNodes: Int = AXInspector.deepestHitMaxNodes
    ) -> (node: AXHitNode, visitedNodes: Int) {
        let cap = max(1, maxNodes)
        var visited = 0
        var bestLeaf: AXHitNode?
        var bestLeafArea: CGFloat = .greatestFiniteMagnitude
        var bestLeafDepth = -1
        var bestAny: AXHitNode = root
        var bestAnyArea: CGFloat = root.area > 0 ? root.area : .greatestFiniteMagnitude
        var bestAnyDepth = 0

        func dfs(_ node: AXHitNode, depth: Int) {
            if visited >= cap { return }
            visited += 1

            let hasValidFrame = node.frame.width > 0 && node.frame.height > 0
            let containsPt = hasValidFrame && node.frame.contains(point)

            // Prune non-empty bounding boxes that cannot contain the point (keep zero-size virtual wrappers)
            if hasValidFrame && !containsPt && depth > 0 {
                return
            }

            if containsPt {
                let area = node.area
                if area < bestAnyArea || (area == bestAnyArea && depth > bestAnyDepth) {
                    bestAny = node
                    bestAnyArea = area
                    bestAnyDepth = depth
                }
            }

            var childContained = false
            for child in node.children {
                if visited >= cap { break }
                let cf = child.frame
                let childValid = cf.width > 0 && cf.height > 0
                if !childValid || cf.contains(point) {
                    if childValid && cf.contains(point) {
                        childContained = true
                    }
                    dfs(child, depth: depth + 1)
                }
            }

            if containsPt && (node.children.isEmpty || !childContained) {
                let area = node.area
                let isBetter: Bool
                if bestLeaf == nil {
                    isBetter = true
                } else if area < bestLeafArea {
                    isBetter = true
                } else if area == bestLeafArea {
                    let currentCoarse = Self.coarseContainerRoles.contains(bestLeaf!.role)
                    let candCoarse = Self.coarseContainerRoles.contains(node.role)
                    if currentCoarse && !candCoarse {
                        isBetter = true
                    } else if currentCoarse == candCoarse && depth > bestLeafDepth {
                        isBetter = true
                    } else {
                        isBetter = false
                    }
                } else {
                    isBetter = false
                }
                if isBetter {
                    bestLeaf = node
                    bestLeafArea = area
                    bestLeafDepth = depth
                }
            }
        }

        dfs(root, depth: 0)
        return (bestLeaf ?? bestAny, visited)
    }

    /// Deepest AX hit-test at `screenPoint`:
    /// Calls `AXUIElementCopyElementAtPosition(systemWide, x, y)` (with 0.25s timeout); if the returned
    /// element is only a coarse container (`AXWindow`/`AXGroup`/`AXScrollArea`/etc.), executes a bounded
    /// 3000-node DFS to select the smallest-area leaf control containing `screenPoint`.
    public func elementOrDeepest(at screenPoint: CGPoint, maxNodes: Int = AXInspector.deepestHitMaxNodes) -> AXUIElement? {
        guard AXIsProcessTrusted() else { return nil }
        let sysWide = AXUIElementCreateSystemWide()
        Self.applyMessagingTimeout(sysWide)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sysWide, Float(screenPoint.x), Float(screenPoint.y), &hit) == .success,
              let initial = hit else { return nil }

        Self.applyMessagingTimeout(initial)
        let initialRole = copyStringAttr(initial, kAXRoleAttribute) ?? ""
        if !Self.coarseContainerRoles.contains(initialRole) {
            return initial
        }

        let cap = max(1, maxNodes)
        let deadline = CFAbsoluteTimeGetCurrent() + Double(Self.defaultMessagingTimeout)
        var visited = 0
        var bestLeaf: AXUIElement?
        var bestLeafArea: CGFloat = .greatestFiniteMagnitude
        var bestLeafDepth = -1
        var bestAny: AXUIElement = initial
        let initFrame = copyFrame(initial)
        var bestAnyArea: CGFloat = (initFrame.width > 0 && initFrame.height > 0)
            ? initFrame.width * initFrame.height
            : .greatestFiniteMagnitude
        var bestAnyDepth = 0

        func dfs(_ el: AXUIElement, depth: Int) {
            if visited >= cap || depth > 28 || CFAbsoluteTimeGetCurrent() > deadline { return }
            visited += 1

            let frame = copyFrame(el)
            let hasValidFrame = frame.width > 0 && frame.height > 0
            let containsPt = hasValidFrame && frame.contains(screenPoint)
            if hasValidFrame && !containsPt && depth > 0 {
                return
            }

            if containsPt {
                let area = frame.width * frame.height
                if area < bestAnyArea || (area == bestAnyArea && depth > bestAnyDepth) {
                    bestAny = el
                    bestAnyArea = area
                    bestAnyDepth = depth
                }
            }

            let children = copyChildren(el)
            var childContained = false
            for child in children {
                if visited >= cap || CFAbsoluteTimeGetCurrent() > deadline { break }
                let cf = copyFrame(child)
                let childValid = cf.width > 0 && cf.height > 0
                if !childValid || cf.contains(screenPoint) {
                    if childValid && cf.contains(screenPoint) {
                        childContained = true
                    }
                    dfs(child, depth: depth + 1)
                }
            }

            if containsPt && (children.isEmpty || !childContained) {
                let area = frame.width * frame.height
                if bestLeaf == nil || area < bestLeafArea || (area == bestLeafArea && depth > bestLeafDepth) {
                    bestLeaf = el
                    bestLeafArea = area
                    bestLeafDepth = depth
                }
            }
        }

        dfs(initial, depth: 0)
        return bestLeaf ?? bestAny
    }

    /// Probes which AX element exists at a global top-left screen coordinate (for closed-loop `hit_element` verification),
    /// using `elementOrDeepest(at:)` so coarse `AXWindow`/`AXGroup` containers resolve down to the true leaf control.
    public func elementAt(screenPoint: CGPoint) -> String? {
        guard let el = elementOrDeepest(at: screenPoint) else { return nil }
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
        Self.applyMessagingTimeout(appEl)
        guard let menuBar = copyElementAttr(appEl, kAXMenuBarAttribute) else {
            return .failure(NSError(domain: "CopilotSkydive.AX", code: -2, userInfo: [NSLocalizedDescriptionKey: "无法读取应用菜单栏"]))
        }
        Self.applyMessagingTimeout(menuBar)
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
        Self.applyMessagingTimeout(appEl)
        let windows = allWindows(for: appEl)
        var unminimizedCount = 0
        for win in windows {
            Self.applyMessagingTimeout(win)
            if copyBoolAttr(win, kAXMinimizedAttribute) == true {
                AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                unminimizedCount += 1
            }
        }
        if unminimizedCount == 0,
           let primary = copyElementAttr(appEl, kAXMainWindowAttribute) ?? windows.first {
            Self.applyMessagingTimeout(primary)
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
                Self.applyMessagingTimeout(appEl)
                for win in allWindows(for: appEl) {
                    Self.applyMessagingTimeout(win)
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
                    Self.applyMessagingTimeout(appEl)
                    for win in allWindows(for: appEl) {
                        Self.applyMessagingTimeout(win)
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
