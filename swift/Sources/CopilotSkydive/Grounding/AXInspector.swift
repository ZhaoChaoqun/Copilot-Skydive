import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public struct UIElementInfo: Equatable, Sendable {
    public let id: Int
    public let role: String
    public let subrole: String
    public let label: String
    public let value: String
    public let frame: CGRect // global top-left screen coordinates
    public let focused: Bool
    public let enabled: Bool

    public init(
        id: Int,
        role: String,
        subrole: String = "",
        label: String,
        value: String = "",
        frame: CGRect,
        focused: Bool = false,
        enabled: Bool = true
    ) {
        self.id = id
        self.role = role
        self.subrole = subrole
        self.label = label
        self.value = value
        self.frame = frame
        self.focused = focused
        self.enabled = enabled
    }
}

/// Output mode for `inspect_ui`, allowing automatic compact diffs for consecutive inspections of the same app.
public enum InspectUIMode: String, Equatable, Sendable {
    case auto
    case full
    case diff
}

public struct AXElementChange: Equatable, Sendable {
    public let previous: UIElementInfo
    public let current: UIElementInfo

    public init(previous: UIElementInfo, current: UIElementInfo) {
        self.previous = previous
        self.current = current
    }
}

public struct AXTreeDiff: Equatable, Sendable {
    public let added: [UIElementInfo]
    public let changed: [AXElementChange]
    public let removed: [UIElementInfo]
    public let unchangedCount: Int

    public init(
        added: [UIElementInfo],
        changed: [AXElementChange],
        removed: [UIElementInfo],
        unchangedCount: Int
    ) {
        self.added = added
        self.changed = changed
        self.removed = removed
        self.unchangedCount = unchangedCount
    }

    public var totalChangeCount: Int {
        added.count + changed.count + removed.count
    }

    public var isEmpty: Bool {
        totalChangeCount == 0
    }
}

public struct AXTreeRenderResult: Equatable, Sendable {
    public let format: String // "full" or "diff"
    public let text: String
    public let elementCount: Int
    public let addedCount: Int
    public let changedCount: Int
    public let removedCount: Int
    public let diff: AXTreeDiff?
}

/// Pure, thread-safe incremental AX tree diff engine inspired by native Skydive's `UIElementRenderDifference`.
/// Computes added (`+`), changed (`~`), and removed (`-`) UI elements across consecutive inspections of the same PID
/// while resetting cleanly whenever the active PID changes.
public final class AXTreeDiffEngine: @unchecked Sendable {
    /// Under `.auto` mode, emit an incremental diff when `totalChangeCount < fullCount * autoDiffMaxRatio`.
    public static let autoDiffMaxRatio: Double = 0.60

    private let lock = NSLock()
    private var lastPID: pid_t = 0
    private var lastSnapshot: [UIElementInfo] = []

    public init() {}

    public func reset() {
        lock.lock()
        lastPID = 0
        lastSnapshot = []
        lock.unlock()
    }

    /// Computes added, changed, and removed elements between two snapshots of the same application.
    public static func computeDiff(previous: [UIElementInfo], current: [UIElementInfo]) -> AXTreeDiff {
        var matchedPrev = Set<Int>()
        var matchedCurr = Set<Int>()
        var changed: [AXElementChange] = []
        var unchangedCount = 0

        func frameDistance(_ a: CGRect, _ b: CGRect) -> CGFloat {
            hypot(a.midX - b.midX, a.midY - b.midY) + 0.5 * (abs(a.width - b.width) + abs(a.height - b.height))
        }

        func hasSemanticChange(prev: UIElementInfo, curr: UIElementInfo) -> Bool {
            prev.label != curr.label ||
            prev.value != curr.value ||
            prev.focused != curr.focused ||
            prev.enabled != curr.enabled ||
            hypot(prev.frame.midX - curr.frame.midX, prev.frame.midY - curr.frame.midY) > 8.0 ||
            abs(prev.frame.width - curr.frame.width) > 8.0 ||
            abs(prev.frame.height - curr.frame.height) > 8.0
        }

        // Pass 1: Match by (role, subrole, label) within 36pt frame distance
        for ci in current.indices {
            let curr = current[ci]
            var bestPI: Int? = nil
            var bestDist: CGFloat = 36.001
            for pi in previous.indices where !matchedPrev.contains(pi) {
                let prev = previous[pi]
                guard prev.role == curr.role, prev.subrole == curr.subrole, prev.label == curr.label else {
                    continue
                }
                let d = frameDistance(prev.frame, curr.frame)
                if d < bestDist {
                    bestDist = d
                    bestPI = pi
                }
            }
            if let pi = bestPI {
                matchedPrev.insert(pi)
                matchedCurr.insert(ci)
                if hasSemanticChange(prev: previous[pi], curr: curr) {
                    changed.append(AXElementChange(previous: previous[pi], current: curr))
                } else {
                    unchangedCount += 1
                }
            }
        }

        // Pass 2: Match remaining elements at the exact same slot (<= 12pt) whose label changed in place
        for ci in current.indices where !matchedCurr.contains(ci) {
            let curr = current[ci]
            var bestPI: Int? = nil
            var bestDist: CGFloat = 12.001
            for pi in previous.indices where !matchedPrev.contains(pi) {
                let prev = previous[pi]
                guard prev.role == curr.role, prev.subrole == curr.subrole else {
                    continue
                }
                let d = frameDistance(prev.frame, curr.frame)
                if d < bestDist {
                    bestDist = d
                    bestPI = pi
                }
            }
            if let pi = bestPI {
                matchedPrev.insert(pi)
                matchedCurr.insert(ci)
                changed.append(AXElementChange(previous: previous[pi], current: curr))
            }
        }

        let added = current.indices.compactMap { matchedCurr.contains($0) ? nil : current[$0] }
        let removed = previous.indices.compactMap { matchedPrev.contains($0) ? nil : previous[$0] }

        return AXTreeDiff(
            added: added,
            changed: changed,
            removed: removed,
            unchangedCount: unchangedCount
        )
    }

    /// Formats an `AXTreeDiff` into compact `+`, `~`, `-` incremental lines using shortened URLs.
    public static func formatDiff(_ diff: AXTreeDiff) -> String {
        if diff.isEmpty {
            return "(No UI changes since last inspect_ui for this app; all prior #id references remain valid.)"
        }
        var lines: [String] = []
        lines.reserveCapacity(diff.totalChangeCount + 1)
        lines.append("[AX diff: +\(diff.added.count) ~\(diff.changed.count) -\(diff.removed.count), unchanged=\(diff.unchangedCount)]")

        for el in diff.added {
            lines.append("+ \(AXInspector.formatSingleElement(el))")
        }
        for ch in diff.changed {
            var details: [String] = []
            if ch.previous.label != ch.current.label {
                details.append("label changed")
            }
            if ch.previous.value != ch.current.value {
                let oldVal = AXInspector.shortenURL(ch.previous.value)
                let newVal = AXInspector.shortenURL(ch.current.value)
                details.append("val: \"\(oldVal)\"->\"\(newVal)\"")
            }
            if ch.previous.focused != ch.current.focused {
                details.append(ch.current.focused ? "gained focus" : "lost focus")
            }
            if ch.previous.enabled != ch.current.enabled {
                details.append(ch.current.enabled ? "enabled" : "disabled")
            }
            let suffix = details.isEmpty ? "" : " (\(details.joined(separator: ", ")))"
            lines.append("~ \(AXInspector.formatSingleElement(ch.current))\(suffix)")
        }
        for el in diff.removed {
            let roleShort = el.role.replacingOccurrences(of: "AX", with: "")
            let shortLabel = AXInspector.shortenURL(el.label)
            lines.append("- #\(el.id) \(roleShort) \"\(shortLabel)\"")
        }
        return lines.joined(separator: "\n")
    }

    /// Records the latest snapshot for `pid` and returns either a full list or compact incremental diff
    /// according to `mode`. Switching to a new `pid` always resets baseline and returns `"full"`.
    public func recordAndRender(
        pid: pid_t,
        elements: [UIElementInfo],
        mode: InspectUIMode = .auto,
        limit: Int = 80
    ) -> AXTreeRenderResult {
        let visible = Array(elements.prefix(max(1, limit)))

        lock.lock()
        let prevPID = lastPID
        let prevElements = lastSnapshot
        lastPID = pid
        lastSnapshot = visible
        lock.unlock()

        let hasBaselineForSamePID = (pid > 0 && prevPID == pid && !prevElements.isEmpty)

        guard hasBaselineForSamePID else {
            return AXTreeRenderResult(
                format: "full",
                text: AXInspector.formatElements(visible),
                elementCount: visible.count,
                addedCount: visible.count,
                changedCount: 0,
                removedCount: 0,
                diff: nil
            )
        }

        let diff = Self.computeDiff(previous: prevElements, current: visible)

        let emitDiff: Bool = {
            switch mode {
            case .full:
                return false
            case .diff:
                return true
            case .auto:
                guard !diff.isEmpty else { return false }
                let threshold = Double(max(1, visible.count)) * Self.autoDiffMaxRatio
                return Double(diff.totalChangeCount) < threshold
            }
        }()

        if emitDiff {
            return AXTreeRenderResult(
                format: "diff",
                text: Self.formatDiff(diff),
                elementCount: visible.count,
                addedCount: diff.added.count,
                changedCount: diff.changed.count,
                removedCount: diff.removed.count,
                diff: diff
            )
        } else {
            return AXTreeRenderResult(
                format: "full",
                text: AXInspector.formatElements(visible),
                elementCount: visible.count,
                addedCount: diff.added.count,
                changedCount: diff.changed.count,
                removedCount: diff.removed.count,
                diff: diff
            )
        }
    }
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

    private let lock = NSLock()
    private var cachedElements: [UIElementInfo] = []
    private var cachedPID: pid_t = 0
    private var cachedAt: CFAbsoluteTime = 0
    private var cachedFrameGeneration: UInt64 = 0
    private var enhancedPIDs: Set<pid_t> = []
    private let cacheTTL: CFAbsoluteTime = 4.0
    private let sparseElementThreshold: Int = 6
    public let diffEngine = AXTreeDiffEngine()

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

    public func resetDiffHistory() {
        diffEngine.reset()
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
                            let displayLabel = combinedLabel.isEmpty
                                ? String(Self.shortenURL(val).prefix(80))
                                : String(Self.shortenURL(combinedLabel).prefix(80))
                            let displayVal = isEditable ? String(Self.shortenURL(val).prefix(60)) : ""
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

    private static let urlRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "https?://[^\\s\"'<>\\)\\]]+",
        options: [.caseInsensitive]
    )

    /// Collapses verbose `http(s)://` URLs (especially those with long query parameters or fragments)
    /// into compact `host/path…` labels so browser/Electron AX trees don't waste hundreds of tokens
    /// (inspired by native Skydive's `UIElementURLShortener`).
    public static func shortenURL(_ raw: String, maxLength: Int = 52) -> String {
        guard raw.range(of: "http://", options: .caseInsensitive) != nil
                || raw.range(of: "https://", options: .caseInsensitive) != nil,
              let regex = urlRegex else {
            return raw
        }

        let ns = raw as NSString
        let matches = regex.matches(in: raw, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return raw }

        let result = NSMutableString(string: raw)
        let trailingPunct = CharacterSet(charactersIn: ".,;:")

        for match in matches.reversed() {
            var token = ns.substring(with: match.range)
            var suffix = ""
            while let last = token.unicodeScalars.last, trailingPunct.contains(last) {
                suffix = String(last) + suffix
                token.removeLast()
            }
            let compact = compactSingleURL(token, maxLength: maxLength) + suffix
            result.replaceCharacters(in: match.range, with: compact)
        }
        return result as String
    }

    private static func compactSingleURL(_ rawURL: String, maxLength: Int) -> String {
        let limit = max(12, maxLength)
        let hasQueryOrFragment = rawURL.contains("?") || rawURL.contains("#")

        if let comps = URLComponents(string: rawURL), let host = comps.host, !host.isEmpty {
            let hostPart = comps.port.map { "\(host):\($0)" } ?? host
            let rawPath = comps.path
            var trimmedPath = rawPath
            while trimmedPath.count > 1 && trimmedPath.hasSuffix("/") {
                trimmedPath.removeLast()
            }
            if trimmedPath == "/" {
                trimmedPath = ""
            }

            if trimmedPath.isEmpty {
                return hasQueryOrFragment ? "\(hostPart)/…" : hostPart
            }

            let base = "\(hostPart)\(trimmedPath)"
            if base.count > limit {
                return String(base.prefix(limit - 1)) + "…"
            }
            return hasQueryOrFragment ? "\(base)…" : base
        }

        var stripped = rawURL
        if let schemeRange = stripped.range(of: "://") {
            stripped = String(stripped[schemeRange.upperBound...])
        }
        if let qIdx = stripped.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            let prefix = String(stripped[..<qIdx]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if prefix.count >= limit {
                return String(prefix.prefix(limit - 1)) + "…"
            }
            return prefix + "…"
        }
        if stripped.count > limit {
            return String(stripped.prefix(limit - 1)) + "…"
        }
        return stripped
    }

    public static func formatSingleElement(_ e: UIElementInfo) -> String {
        let roleShort = e.role.replacingOccurrences(of: "AX", with: "")
        let focusMark = e.focused ? " [FOCUSED]" : ""
        let shortLabel = shortenURL(e.label)
        let shortVal = e.value.isEmpty ? "" : shortenURL(e.value)
        let valPart = shortVal.isEmpty ? "" : " val=\"\(shortVal)\""
        return "#\(e.id) \(roleShort) \"\(shortLabel)\"\(valPart)\(focusMark) @(\(Int(e.frame.midX)),\(Int(e.frame.midY)) \(Int(e.frame.width))x\(Int(e.frame.height)))"
    }

    public static func formatElements(_ elements: [UIElementInfo], limit: Int = 80) -> String {
        if elements.isEmpty {
            return "(No AX interactive elements found; ensure Accessibility permission is enabled or use pixel coordinates.)"
        }
        return elements.prefix(limit).map { formatSingleElement($0) }.joined(separator: "\n")
    }

    public func formatInspectUI(_ elements: [UIElementInfo], limit: Int = 80) -> String {
        Self.formatElements(elements, limit: limit)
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

    /// Lightweight structured snapshot of the single AX control returned by an O(1) point query.
    public struct PointElementInfo: Equatable, Sendable {
        public let role: String
        public let label: String
        public let appName: String
        public let pid: pid_t

        public init(role: String, label: String, appName: String, pid: pid_t) {
            self.role = role
            self.label = label
            self.appName = appName
            self.pid = pid
        }

        /// Concise single-line label suitable for returning in a click tool's `landed_on` field.
        public var formatted: String {
            let shortRole = role.replacingOccurrences(of: "AX", with: "")
            let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
            let base: String
            if trimmedLabel.isEmpty {
                base = shortRole.isEmpty ? "Unknown" : shortRole
            } else {
                base = "\(shortRole.isEmpty ? "Element" : shortRole) \"\(String(trimmedLabel.prefix(60)))\""
            }
            if !appName.isEmpty {
                return "\(base) (\(appName))"
            }
            return base
        }
    }

    /// Lightweight ~1ms O(1) single-point AX lookup using `AXUIElementCopyElementAtPosition`.
    /// Performs zero tree walk / DFS and zero OCR/cloud calls so pure pixel clicks can report
    /// what control they landed on (`landed_on`) with negligible overhead.
    public func elementAtScreenPoint(x: Double, y: Double) -> PointElementInfo? {
        guard AXIsProcessTrusted(), x.isFinite, y.isFinite else { return nil }
        let sysWide = AXUIElementCreateSystemWide()
        Self.applyMessagingTimeout(sysWide)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sysWide, Float(x), Float(y), &hit) == .success,
              let el = hit else {
            return nil
        }
        Self.applyMessagingTimeout(el)

        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        let role = copyStringAttr(el, kAXRoleAttribute) ?? ""
        let label = [
            copyStringAttr(el, kAXTitleAttribute),
            copyStringAttr(el, kAXDescriptionAttribute),
            copyStringAttr(el, kAXValueAttribute)
        ]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        let appName = pid > 0 ? (NSRunningApplication(processIdentifier: pid)?.localizedName ?? "") : ""
        guard !role.isEmpty || !label.isEmpty || !appName.isEmpty else { return nil }
        return PointElementInfo(role: role, label: label, appName: appName, pid: pid)
    }

    /// Convenience formatted `landed_on` string for O(1) single-point AX verification.
    public func landedElementSummary(at screenPoint: CGPoint) -> String? {
        elementAtScreenPoint(x: Double(screenPoint.x), y: Double(screenPoint.y))?.formatted
    }

    /// Generic bounded AX excerpt for a popover, sheet, or dialog opened/focused after a click.
    /// Uses only standard macOS AX roles (`AXPopover`, `AXSheet`, `AXDialog`, `AXFloatingWindow`, `AXGroup`)
    /// with strict node/character budgets and zero app-specific logic.
    public func popoverOrDialogTextExcerpt(
        near screenPoint: CGPoint,
        pid: pid_t,
        maxChars: Int = 400,
        maxNodes: Int = 30
    ) -> String? {
        guard AXIsProcessTrusted(), pid > 0, !ExternalAppTracker.shared.isSelfApp(pid: pid) else {
            return nil
        }

        let overlayRoles: Set<String> = ["AXPopover", "AXSheet", "AXDialog"]
        let overlaySubroles: Set<String> = ["AXDialog", "AXSystemDialog", "AXFloatingWindow", "AXPopover"]

        func isOverlayContainer(_ el: AXUIElement) -> Bool {
            Self.applyMessagingTimeout(el)
            let role = copyStringAttr(el, kAXRoleAttribute) ?? ""
            if overlayRoles.contains(role) { return true }
            let subrole = copyStringAttr(el, kAXSubroleAttribute) ?? ""
            return overlaySubroles.contains(subrole)
        }

        func findOverlayAncestor(startingAt el: AXUIElement) -> AXUIElement? {
            var current: AXUIElement? = el
            for _ in 0..<7 {
                guard let cur = current else { break }
                if isOverlayContainer(cur) { return cur }
                current = copyElementAttr(cur, kAXParentAttribute)
            }
            return nil
        }

        var container: AXUIElement? = nil
        let appEl = AXUIElementCreateApplication(pid)
        Self.applyMessagingTimeout(appEl)

        // 1. Check focused element's ancestor chain for a newly opened popover/sheet/dialog.
        if let focused = copyElementAttr(appEl, kAXFocusedUIElementAttribute) {
            container = findOverlayAncestor(startingAt: focused)
        }

        // 2. Check element near the click point.
        if container == nil, screenPoint.x.isFinite, screenPoint.y.isFinite {
            let sysWide = AXUIElementCreateSystemWide()
            Self.applyMessagingTimeout(sysWide)
            var hit: AXUIElement?
            if AXUIElementCopyElementAtPosition(sysWide, Float(screenPoint.x), Float(screenPoint.y), &hit) == .success,
               let hitEl = hit {
                container = findOverlayAncestor(startingAt: hitEl)
            }
        }

        // 3. Check app's active overlay windows (AXPopover / AXSheet / AXDialog / AXFloatingWindow).
        if container == nil {
            for win in allWindows(for: appEl) {
                if isOverlayContainer(win) {
                    container = win
                    break
                }
            }
        }

        guard let root = container else { return nil }

        // Shallow BFS bounded by maxNodes and maxChars.
        var queue: [(el: AXUIElement, depth: Int)] = [(root, 0)]
        var visited = 0
        var snippets: [String] = []
        var seen = Set<String>()
        var totalChars = 0

        while !queue.isEmpty && visited < maxNodes && totalChars < maxChars {
            let (node, depth) = queue.removeFirst()
            visited += 1
            Self.applyMessagingTimeout(node)

            let role = copyStringAttr(node, kAXRoleAttribute) ?? ""
            var candidates: [String?] = [
                copyStringAttr(node, kAXTitleAttribute),
                copyStringAttr(node, kAXDescriptionAttribute)
            ]
            if role == "AXStaticText" || role == "AXHeading" || role == "AXTextField" || role == "AXTextArea" || role == "AXGroup" {
                candidates.append(copyStringAttr(node, kAXValueAttribute))
            }

            for raw in candidates {
                let cleaned = (raw ?? "")
                    .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty, cleaned.count <= 180, !seen.contains(cleaned) else { continue }
                seen.insert(cleaned)
                let separatorCost = snippets.isEmpty ? 0 : 3
                if totalChars + separatorCost + cleaned.count > maxChars {
                    let remaining = max(0, maxChars - totalChars - separatorCost)
                    if remaining >= 12 {
                        snippets.append(String(cleaned.prefix(remaining)) + "…")
                        totalChars = maxChars
                    }
                    break
                }
                snippets.append(cleaned)
                totalChars += separatorCost + cleaned.count
            }

            if depth < 5 && visited < maxNodes {
                let children = copyElementArrayAttr(node, kAXChildrenAttribute)
                for child in children.prefix(12) {
                    queue.append((child, depth + 1))
                }
            }
        }

        return snippets.isEmpty ? nil : snippets.joined(separator: " | ")
    }

    /// Lists visible on-screen windows.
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

    /// Raises and focuses a specific AX window belonging to `pid` (matched by optional 0-based `windowIndex`
    /// or case-insensitive `titleContains` substring, falling back to the app's main or first window).
    public func raiseWindow(
        pid: pid_t,
        titleContains: String? = nil,
        windowIndex: Int? = nil
    ) -> (raised: Bool, title: String) {
        guard AXIsProcessTrusted(), pid > 0, !ExternalAppTracker.shared.isSelfApp(pid: pid) else {
            return (false, "")
        }
        let appEl = AXUIElementCreateApplication(pid)
        Self.applyMessagingTimeout(appEl)
        let windows = allWindows(for: appEl)
        guard !windows.isEmpty else { return (false, "") }

        let target: AXUIElement?
        if let idx = windowIndex, idx >= 0, idx < windows.count {
            target = windows[idx]
        } else if let query = titleContains?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty {
            target = windows.first { win in
                Self.applyMessagingTimeout(win)
                let title = copyStringAttr(win, kAXTitleAttribute) ?? ""
                return title.localizedCaseInsensitiveContains(query)
            } ?? windows.first
        } else {
            target = copyElementAttr(appEl, kAXMainWindowAttribute) ?? windows.first
        }

        guard let win = target else { return (false, "") }
        Self.applyMessagingTimeout(win)
        if copyBoolAttr(win, kAXMinimizedAttribute) == true {
            AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(win, kAXRaiseAction as CFString)
        let title = copyStringAttr(win, kAXTitleAttribute) ?? ""
        return (true, title)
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
