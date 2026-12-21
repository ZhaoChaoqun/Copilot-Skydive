import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Immutable snapshot of the active window identity & bounds at observation or execution time.
public struct WindowSnapshot: Equatable, Sendable {
    public let windowID: CGWindowID?
    public let pid: pid_t?
    public let frame: CGRect?
    public let appName: String?
    public let bundleID: String?

    public init(
        windowID: CGWindowID? = nil,
        pid: pid_t? = nil,
        frame: CGRect? = nil,
        appName: String? = nil,
        bundleID: String? = nil
    ) {
        self.windowID = windowID
        self.pid = pid
        self.frame = frame
        self.appName = appName
        self.bundleID = bundleID
    }
}

/// Result of an `ActionGate` safety/freshness pre-check before dispatching a mutating OS event.
public enum ActionGateDecision: Equatable, Sendable {
    public enum BlockReason: String, Equatable, Sendable {
        case staleFrame = "stale_frame"
        case windowDrifted = "window_drifted"
        case hitTargetMismatch = "hit_target_mismatch"
        case noFocusedEditableControl = "no_focused_editable_control"
        case securePasswordField = "secure_password_field"
        case interruptedByUser = "interrupted_by_user"
    }

    case allowed
    case blocked(reason: BlockReason, message: String)

    public var blockReason: BlockReason? {
        if case .blocked(let reason, _) = self { return reason }
        return nil
    }
}

// MARK: - Global Double-Escape Emergency Brake

/// Deterministic state machine detecting two `Escape` (keyCode 53) keyDown presses within a 400ms window.
public final class DoubleEscapeDetector: @unchecked Sendable {
    public static let escapeKeyCode: CGKeyCode = 53
    public static let defaultWindowSeconds: CFAbsoluteTime = 0.40

    private let lock = NSLock()
    private let windowSeconds: CFAbsoluteTime
    private var lastEscapeTimestamp: CFAbsoluteTime?
    private var triggered: Bool = false
    private var onTriggerCallback: (@Sendable () -> Void)?

    public init(
        windowSeconds: CFAbsoluteTime = DoubleEscapeDetector.defaultWindowSeconds,
        onTrigger: (@Sendable () -> Void)? = nil
    ) {
        self.windowSeconds = max(0.05, windowSeconds)
        self.onTriggerCallback = onTrigger
    }

    public func setOnTrigger(_ callback: (@Sendable () -> Void)?) {
        lock.lock()
        onTriggerCallback = callback
        lock.unlock()
    }

    public var isTriggered: Bool {
        lock.lock()
        defer { lock.unlock() }
        return triggered
    }

    public func reset() {
        lock.lock()
        lastEscapeTimestamp = nil
        triggered = false
        lock.unlock()
    }

    /// Records a keyDown event. Returns `true` if this press completed a double-Esc emergency stop.
    @discardableResult
    public func recordKeyDown(
        keyCode: CGKeyCode,
        timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) -> Bool {
        var shouldFireCallback: (@Sendable () -> Void)?

        lock.lock()
        if keyCode != Self.escapeKeyCode {
            lastEscapeTimestamp = nil
            lock.unlock()
            return false
        }

        if let prev = lastEscapeTimestamp, timestamp >= prev, (timestamp - prev) <= windowSeconds {
            triggered = true
            lastEscapeTimestamp = nil
            shouldFireCallback = onTriggerCallback
            lock.unlock()
            shouldFireCallback?()
            return true
        }

        lastEscapeTimestamp = timestamp
        lock.unlock()
        return false
    }
}

/// Installs global + local macOS keyDown monitors feeding `DoubleEscapeDetector` for instant emergency stop.
public final class GlobalEscapeMonitor: @unchecked Sendable {
    public static let shared = GlobalEscapeMonitor(detector: ActionGate.shared.escapeDetector)

    private let detector: DoubleEscapeDetector
    private let lock = NSLock()
    private var globalMonitor: Any?
    private var localMonitor: Any?

    public init(detector: DoubleEscapeDetector) {
        self.detector = detector
    }

    public func start() {
        let install = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let alreadyStarted = (self.globalMonitor != nil || self.localMonitor != nil)
            self.lock.unlock()
            guard !alreadyStarted else { return }

            let g = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.detector.recordKeyDown(keyCode: CGKeyCode(event.keyCode))
            }
            let l = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.detector.recordKeyDown(keyCode: CGKeyCode(event.keyCode))
                return event
            }

            self.lock.lock()
            self.globalMonitor = g
            self.localMonitor = l
            self.lock.unlock()
        }

        if Thread.isMainThread {
            install()
        } else {
            DispatchQueue.main.async(execute: install)
        }
    }

    public func stop() {
        let remove = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let g = self.globalMonitor
            let l = self.localMonitor
            self.globalMonitor = nil
            self.localMonitor = nil
            self.lock.unlock()

            if let g { NSEvent.removeMonitor(g) }
            if let l { NSEvent.removeMonitor(l) }
        }

        if Thread.isMainThread {
            remove()
        } else {
            DispatchQueue.main.async(execute: remove)
        }
    }
}

// MARK: - L2 Irreversible Commit Point Input Tracker & Atomic Release

/// Modifier keys tracked across L2 commit points so interrupted actions never leave stuck modifiers.
public enum TrackedModifier: String, CaseIterable, Hashable, Sendable {
    case command
    case shift
    case option
    case control

    public var keyCode: CGKeyCode {
        switch self {
        case .command: return 55
        case .shift:   return 56
        case .option:  return 58
        case .control: return 59
        }
    }

    public static func from(flags: CGEventFlags) -> Set<TrackedModifier> {
        var result: Set<TrackedModifier> = []
        if flags.contains(.maskCommand) { result.insert(.command) }
        if flags.contains(.maskShift) { result.insert(.shift) }
        if flags.contains(.maskAlternate) { result.insert(.option) }
        if flags.contains(.maskControl) { result.insert(.control) }
        return result
    }
}

public enum TrackedMouseButton: String, CaseIterable, Hashable, Sendable {
    case left
    case right
    case middle

    public static func from(name: String) -> TrackedMouseButton {
        switch name.lowercased() {
        case "right":  return .right
        case "middle": return .middle
        default:       return .left
        }
    }

    public var upEventType: CGEventType {
        switch self {
        case .left:   return .leftMouseUp
        case .right:  return .rightMouseUp
        case .middle: return .otherMouseUp
        }
    }

    public var cgMouseButton: CGMouseButton {
        switch self {
        case .left:   return .left
        case .right:  return .right
        case .middle: return .center
        }
    }
}

public enum InputReleaseEvent: Equatable, Sendable {
    case keyUp(keyCode: CGKeyCode)
    case mouseUp(button: TrackedMouseButton, point: CGPoint)
    case modifierUp(TrackedModifier)
}

/// Tracks every key, modifier, and mouse button currently held past an L2 commit point.
/// On cancellation, interruption, or error, `releaseAllHeldInputsAtomically()` guarantees matching
/// `keyUp` / `mouseUp` / modifier release events are posted atomically so the user's input state never jams.
public final class L2InputTracker: @unchecked Sendable {
    public static let shared = L2InputTracker()

    private let lock = NSLock()
    private var _heldModifiers: Set<TrackedModifier> = []
    private var _heldKeys: Set<CGKeyCode> = []
    private var _heldMouseButtons: [TrackedMouseButton: CGPoint] = [:]
    private var _l2CommitDepth: Int = 0
    private let eventPoster: (@Sendable (InputReleaseEvent) -> Void)

    public init(eventPoster: (@Sendable (InputReleaseEvent) -> Void)? = nil) {
        self.eventPoster = eventPoster ?? { event in
            L2InputTracker.defaultPostReleaseEvent(event)
        }
    }

    public var isInL2Commit: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _l2CommitDepth > 0
    }

    public var heldModifiers: Set<TrackedModifier> {
        lock.lock()
        defer { lock.unlock() }
        return _heldModifiers
    }

    public var heldKeys: Set<CGKeyCode> {
        lock.lock()
        defer { lock.unlock() }
        return _heldKeys
    }

    public var heldMouseButtons: [TrackedMouseButton: CGPoint] {
        lock.lock()
        defer { lock.unlock() }
        return _heldMouseButtons
    }

    public var hasHeldInputs: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !_heldModifiers.isEmpty || !_heldKeys.isEmpty || !_heldMouseButtons.isEmpty
    }

    public func beginL2Commit() {
        lock.lock()
        _l2CommitDepth += 1
        lock.unlock()
    }

    public func endL2Commit() {
        lock.lock()
        if _l2CommitDepth > 0 { _l2CommitDepth -= 1 }
        lock.unlock()
    }

    public func recordModifiersDown(_ flags: CGEventFlags) {
        let mods = TrackedModifier.from(flags: flags)
        guard !mods.isEmpty else { return }
        lock.lock()
        _heldModifiers.formUnion(mods)
        lock.unlock()
    }

    public func recordModifiersDown(_ modifiers: Set<TrackedModifier>) {
        guard !modifiers.isEmpty else { return }
        lock.lock()
        _heldModifiers.formUnion(modifiers)
        lock.unlock()
    }

    public func recordModifiersUp(_ flags: CGEventFlags) {
        let mods = TrackedModifier.from(flags: flags)
        guard !mods.isEmpty else { return }
        lock.lock()
        _heldModifiers.subtract(mods)
        lock.unlock()
    }

    public func recordModifiersUp(_ modifiers: Set<TrackedModifier>) {
        guard !modifiers.isEmpty else { return }
        lock.lock()
        _heldModifiers.subtract(modifiers)
        lock.unlock()
    }

    public func recordKeyDown(_ keyCode: CGKeyCode) {
        lock.lock()
        _heldKeys.insert(keyCode)
        lock.unlock()
    }

    public func recordKeyUp(_ keyCode: CGKeyCode) {
        lock.lock()
        _heldKeys.remove(keyCode)
        lock.unlock()
    }

    public func recordMouseDown(_ button: TrackedMouseButton, at point: CGPoint) {
        lock.lock()
        _heldMouseButtons[button] = point
        lock.unlock()
    }

    public func updateMousePosition(_ point: CGPoint, for button: TrackedMouseButton) {
        lock.lock()
        if _heldMouseButtons[button] != nil {
            _heldMouseButtons[button] = point
        }
        lock.unlock()
    }

    public func recordMouseUp(_ button: TrackedMouseButton) {
        lock.lock()
        _heldMouseButtons.removeValue(forKey: button)
        lock.unlock()
    }

    /// Atomically snapshots and clears all held keys, mouse buttons, and modifiers,
    /// then posts corresponding release events (regular keys -> mouse buttons -> modifiers).
    @discardableResult
    public func releaseAllHeldInputsAtomically() -> [InputReleaseEvent] {
        let keysSnapshot: [CGKeyCode]
        let mouseSnapshot: [(TrackedMouseButton, CGPoint)]
        let modsSnapshot: [TrackedModifier]

        lock.lock()
        keysSnapshot = _heldKeys.sorted()
        mouseSnapshot = TrackedMouseButton.allCases.compactMap { btn in
            _heldMouseButtons[btn].map { (btn, $0) }
        }
        modsSnapshot = TrackedModifier.allCases.filter { _heldModifiers.contains($0) }
        _heldKeys.removeAll()
        _heldMouseButtons.removeAll()
        _heldModifiers.removeAll()
        _l2CommitDepth = 0
        lock.unlock()

        var released: [InputReleaseEvent] = []
        released.reserveCapacity(keysSnapshot.count + mouseSnapshot.count + modsSnapshot.count)

        for keyCode in keysSnapshot {
            let ev = InputReleaseEvent.keyUp(keyCode: keyCode)
            eventPoster(ev)
            released.append(ev)
        }
        for (button, point) in mouseSnapshot {
            let ev = InputReleaseEvent.mouseUp(button: button, point: point)
            eventPoster(ev)
            released.append(ev)
        }
        for mod in modsSnapshot {
            let ev = InputReleaseEvent.modifierUp(mod)
            eventPoster(ev)
            released.append(ev)
        }
        return released
    }

    private static func defaultPostReleaseEvent(_ event: InputReleaseEvent) {
        switch event {
        case .keyUp(let keyCode):
            if let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) {
                up.flags = []
                up.post(tap: .cghidEventTap)
            }
        case .mouseUp(let button, let point):
            if let up = CGEvent(
                mouseEventSource: nil,
                mouseType: button.upEventType,
                mouseCursorPosition: point,
                mouseButton: button.cgMouseButton
            ) {
                up.flags = []
                up.post(tap: .cghidEventTap)
            }
        case .modifierUp(let mod):
            if let up = CGEvent(keyboardEventSource: nil, virtualKey: mod.keyCode, keyDown: false) {
                up.flags = []
                up.post(tap: .cghidEventTap)
            }
            if let flagsClear = CGEvent(source: nil) {
                flagsClear.type = .flagsChanged
                flagsClear.flags = []
                flagsClear.post(tap: .cghidEventTap)
            }
        }
    }
}

// MARK: - ActionGate: Generation Fence, Window Drift, Pure-Geometry Dock Guard & SecureInput Safety

/// Production safety gate enforcing frame generation freshness, window drift checks,
/// 0.01ms pure-geometry Dock blocking, Carbon SecureInput hard-blocking,
/// L2 input tracking, and double-Esc emergency stop (zero cross-process AX IPC).
public final class ActionGate: @unchecked Sendable {
    public static let shared = ActionGate(inputTracker: .shared)

    private let lock = NSLock()
    private var _generation: UInt64 = 1
    private let onInvalidateElementCache: (@Sendable () -> Void)?

    public let inputTracker: L2InputTracker
    public let escapeDetector: DoubleEscapeDetector

    public init(
        initialGeneration: UInt64 = 1,
        inputTracker: L2InputTracker = L2InputTracker(),
        escapeDetector: DoubleEscapeDetector = DoubleEscapeDetector(),
        onInvalidateElementCache: (@Sendable () -> Void)? = nil
    ) {
        self._generation = max(1, initialGeneration)
        self.inputTracker = inputTracker
        self.escapeDetector = escapeDetector
        self.onInvalidateElementCache = onInvalidateElementCache
    }

    public var currentGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _generation
    }

    public func resetEmergencyStop() {
        escapeDetector.reset()
    }

    /// Triggers emergency stop immediately: marks brake engaged, atomically releases all L2 held inputs,
    /// and advances generation to invalidate any in-flight stale actions.
    @discardableResult
    public func triggerEmergencyStop(reason: String = "emergency_stop") -> [InputReleaseEvent] {
        let released = inputTracker.releaseAllHeldInputsAtomically()
        _ = advanceGeneration(reason: reason)
        return released
    }

    /// Monotonically increments the frame generation and invalidates cached `#element_id` references.
    @discardableResult
    public func advanceGeneration(reason _: String = "mutation") -> UInt64 {
        lock.lock()
        _generation &+= 1
        if _generation == 0 { _generation = 1 }
        let next = _generation
        lock.unlock()

        onInvalidateElementCache?()
        return next
    }

    public func isFrameStale(_ frame: CapturedFrame) -> Bool {
        frame.frameGeneration == 0 || frame.frameGeneration != currentGeneration
    }

    /// Validates that `frame` belongs to the current generation and that the active window
    /// has not switched or drifted beyond `frameTolerance` points since capture.
    public func validateFrame(
        _ frame: CapturedFrame,
        currentWindow: WindowSnapshot? = nil,
        allowWindowChange: Bool = false,
        frameTolerance: CGFloat = 6.0
    ) -> ActionGateDecision {
        let gen = currentGeneration
        if frame.frameGeneration == 0 || frame.frameGeneration != gen {
            return .blocked(
                reason: .staleFrame,
                message: "帧已过期 (frameGeneration=\(frame.frameGeneration), current=\(gen))，已拒绝基于旧帧的操作，请重新截屏后再执行。"
            )
        }

        if !allowWindowChange, let cur = currentWindow {
            if let expectedPID = frame.activeAppPID, expectedPID > 0,
               let curPID = cur.pid, curPID > 0,
               expectedPID != curPID {
                return .blocked(
                    reason: .windowDrifted,
                    message: "窗口进程已漂移 (expected pid=\(expectedPID), current pid=\(curPID) \(cur.appName ?? ""))，已拦截盲操作。"
                )
            }
            if let expectedWinID = frame.activeWindowID, expectedWinID != kCGNullWindowID,
               let curWinID = cur.windowID, curWinID != kCGNullWindowID,
               expectedWinID != curWinID {
                return .blocked(
                    reason: .windowDrifted,
                    message: "前台窗口 ID 已变更 (expected=\(expectedWinID), current=\(curWinID))，已拦截盲操作。"
                )
            }
            if let expectedRect = frame.windowFrame, !expectedRect.isEmpty,
               let curRect = cur.frame, !curRect.isEmpty {
                let drifted = abs(expectedRect.minX - curRect.minX) > frameTolerance
                    || abs(expectedRect.minY - curRect.minY) > frameTolerance
                    || abs(expectedRect.width - curRect.width) > frameTolerance
                    || abs(expectedRect.height - curRect.height) > frameTolerance
                if drifted {
                    return .blocked(
                        reason: .windowDrifted,
                        message: "目标窗口位置或尺寸发生漂移 (expected=\(Int(expectedRect.minX)),\(Int(expectedRect.minY)) \(Int(expectedRect.width))x\(Int(expectedRect.height)) vs current=\(Int(curRect.minX)),\(Int(curRect.minY)) \(Int(curRect.width))x\(Int(curRect.height)))，已拦截盲操作。"
                    )
                }
            }
        }

        return .allowed
    }

    // MARK: - Dock & System Chrome Geometry Guard

    /// Pure AppKit screen geometry snapshot (bottom-left global origin) for deterministic Dock & multi-display math.
    public struct ScreenMetrics: Equatable, Sendable {
        public let frame: CGRect
        public let visibleFrame: CGRect

        public init(frame: CGRect, visibleFrame: CGRect) {
            self.frame = frame
            self.visibleFrame = visibleFrame
        }
    }

    /// Returns `true` when `query` explicitly refers to macOS system chrome (Dock, Desktop, Menu bar, etc.)
    /// so anti-Dock guards stay out of the way when the user intentionally clicks system chrome.
    public static func targetsSystemChrome(_ query: String) -> Bool {
        let q = query.lowercased()
        let chromeKeywords = [
            "dock", "程序坞", "desktop", "桌面", "menu bar", "menubar", "菜单栏",
            "status bar", "状态栏", "control center", "控制中心", "spotlight",
            "apple menu", "notification center", "通知中心"
        ]
        return chromeKeywords.contains { q.contains($0) }
    }

    /// Converts an AppKit screen-space rectangle (bottom-left origin relative to the primary display)
    /// into CoreGraphics global screen coordinates (top-left origin of the primary display).
    public static func appKitRectToCG(_ rect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: rect.minX,
            y: primaryScreenHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// Pure geometry check determining whether `screenPoint` (CoreGraphics top-left global coordinates)
    /// falls inside the macOS Dock region of a display given AppKit `NSScreen.frame` and `NSScreen.visibleFrame`.
    /// Supports bottom, left, and right Dock placements while excluding the top menu bar and normal window area.
    public static func isPointInSystemDock(
        _ screenPoint: CGPoint,
        screenFrame: CGRect,
        visibleFrame: CGRect,
        primaryScreenHeight: CGFloat? = nil
    ) -> Bool {
        guard screenFrame.width > 0, screenFrame.height > 0 else { return false }
        let refHeight = primaryScreenHeight ?? screenFrame.maxY
        let screenCG = appKitRectToCG(screenFrame, primaryScreenHeight: refHeight)
        let visibleCG = appKitRectToCG(visibleFrame, primaryScreenHeight: refHeight)

        guard screenPoint.x >= screenCG.minX,
              screenPoint.x <= screenCG.maxX,
              screenPoint.y >= screenCG.minY,
              screenPoint.y <= screenCG.maxY else {
            return false
        }

        let insetThreshold: CGFloat = 2.0
        let topInset = visibleCG.minY - screenCG.minY
        let bottomInset = screenCG.maxY - visibleCG.maxY
        let leftInset = visibleCG.minX - screenCG.minX
        let rightInset = screenCG.maxX - visibleCG.maxX

        if topInset >= insetThreshold && screenPoint.y < visibleCG.minY {
            return false
        }
        if bottomInset >= insetThreshold && screenPoint.y >= visibleCG.maxY {
            return true
        }
        if leftInset >= insetThreshold && screenPoint.x < visibleCG.minX {
            return true
        }
        if rightInset >= insetThreshold && screenPoint.x >= visibleCG.maxX {
            return true
        }
        return false
    }

    /// Multi-display pure Dock check: selects the screen containing `screenPoint` (CG top-left coordinates)
    /// and checks whether the point lands inside that display's Dock strip.
    public static func isPointInSystemDock(
        _ screenPoint: CGPoint,
        screens: [ScreenMetrics]
    ) -> Bool {
        guard !screens.isEmpty else { return false }
        let primary = screens.first(where: { $0.frame.origin == .zero }) ?? screens[0]
        let primaryHeight = primary.frame.height
        for screen in screens {
            let screenCG = appKitRectToCG(screen.frame, primaryScreenHeight: primaryHeight)
            if screenPoint.x >= screenCG.minX,
               screenPoint.x <= screenCG.maxX,
               screenPoint.y >= screenCG.minY,
               screenPoint.y <= screenCG.maxY {
                return isPointInSystemDock(
                    screenPoint,
                    screenFrame: screen.frame,
                    visibleFrame: screen.visibleFrame,
                    primaryScreenHeight: primaryHeight
                )
            }
        }
        return false
    }

    /// Live Dock check against all connected `NSScreen` displays (main-thread safe).
    public static func isPointInLiveSystemDock(_ screenPoint: CGPoint) -> Bool {
        let metrics: [ScreenMetrics] = DesktopActions.runOnMainSync {
            NSScreen.screens.map { ScreenMetrics(frame: $0.frame, visibleFrame: $0.visibleFrame) }
        }
        return isPointInSystemDock(screenPoint, screens: metrics)
    }

    /// Resolves the live CG-coordinate full bounds and visible bounds for the screen matching `displayRect`.
    public static func liveScreenCGMetrics(for displayRect: CGRect) -> (screenCG: CGRect, visibleCG: CGRect)? {
        let metrics: [ScreenMetrics] = DesktopActions.runOnMainSync {
            NSScreen.screens.map { ScreenMetrics(frame: $0.frame, visibleFrame: $0.visibleFrame) }
        }
        guard !metrics.isEmpty else { return nil }
        let primary = metrics.first(where: { $0.frame.origin == .zero }) ?? metrics[0]
        let primaryHeight = primary.frame.height
        let center = CGPoint(x: displayRect.midX, y: displayRect.midY)
        for s in metrics {
            let screenCG = appKitRectToCG(s.frame, primaryScreenHeight: primaryHeight)
            if screenCG.contains(center) || screenCG.intersection(displayRect).width >= 100 {
                let visibleCG = appKitRectToCG(s.visibleFrame, primaryScreenHeight: primaryHeight)
                return (screenCG, visibleCG)
            }
        }
        return nil
    }

    public static func targetAllowsSystemChrome(_ targetDescription: String?) -> Bool {
        guard let raw = targetDescription?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return false
        }
        if Self.targetsSystemChrome(raw) {
            return true
        }
        let low = raw.lowercased()
        return low.contains("finder") || raw.contains("访达")
    }

    // MARK: - Fast Carbon SecureInput Hard-Blocking (<0.01ms, Zero AX IPC)

    /// Pure deterministic text input safety check: unconditionally blocks typing while macOS
    /// Secure Event Input (password fields, lock screen, Keychain prompts) is enabled.
    public func verifyTextInputTarget(secureInputEnabled: Bool) -> ActionGateDecision {
        if secureInputEnabled {
            return .blocked(
                reason: .securePasswordField,
                message: "硬拦截：macOS 安全输入模式（密码框）已激活，禁止自动输入文本。"
            )
        }
        return .allowed
    }

    /// Live pre-typing safety check using Carbon `IsSecureEventInputEnabled()` (~0.01ms, zero cross-process AX IPC).
    public func verifyTextInputTarget(expectedPID: pid_t? = nil) -> ActionGateDecision {
        _ = expectedPID
        return verifyTextInputTarget(secureInputEnabled: DesktopActions.isSecureInputEnabled())
    }

    /// Captures the topmost on-screen layer-0 window snapshot for `pid` (or the current frontmost external app)
    /// using pure `CGWindowListCopyWindowInfo` (zero cross-process AX IPC).
    public static func captureActiveWindowSnapshot(pid: pid_t? = nil) -> WindowSnapshot? {
        let resolvedApp = ExternalAppTracker.shared.resolveLiveTargetApp()
        let targetPID = (pid != nil && pid! > 0) ? pid! : resolvedApp.pid
        guard targetPID > 0, !ExternalAppTracker.shared.isSelfApp(pid: targetPID) else { return nil }

        if let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for info in infoList {
                let layer = info[kCGWindowLayer as String] as? Int ?? 0
                if layer != 0 { continue }
                let ownerPID = pid_t(info[kCGWindowOwnerPID as String] as? Int ?? 0)
                if ownerPID != targetPID { continue }
                guard let b = info[kCGWindowBounds as String] as? [String: Any],
                      let x = b["X"] as? Double, let y = b["Y"] as? Double,
                      let w = b["Width"] as? Double, let h = b["Height"] as? Double,
                      w >= 60, h >= 40 else { continue }
                let winID = CGWindowID(info[kCGWindowNumber as String] as? UInt32 ?? 0)
                let ownerName = info[kCGWindowOwnerName as String] as? String ?? resolvedApp.name
                let running = NSRunningApplication(processIdentifier: targetPID)
                return WindowSnapshot(
                    windowID: winID == 0 ? nil : winID,
                    pid: targetPID,
                    frame: CGRect(x: x, y: y, width: w, height: h),
                    appName: ownerName,
                    bundleID: running?.bundleIdentifier ?? resolvedApp.bundleID
                )
            }
        }

        return WindowSnapshot(
            windowID: nil,
            pid: targetPID,
            frame: nil,
            appName: resolvedApp.name,
            bundleID: resolvedApp.bundleID
        )
    }
}
