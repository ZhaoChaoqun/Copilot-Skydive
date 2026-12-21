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

    public var isAllowed: Bool {
        if case .allowed = self { return true }
        return false
    }

    public var blockReason: BlockReason? {
        if case .blocked(let reason, _) = self { return reason }
        return nil
    }

    public var blockMessage: String? {
        if case .blocked(_, let message) = self { return message }
        return nil
    }
}

/// Result of probing the top-most AX element at a global screen point immediately prior to clicking.
public struct ClickHitProbe: Equatable, Sendable {
    public let pid: pid_t
    public let role: String
    public let subrole: String
    public let title: String
    public let bundleID: String
    public let appName: String

    public init(
        pid: pid_t,
        role: String = "",
        subrole: String = "",
        title: String = "",
        bundleID: String = "",
        appName: String = ""
    ) {
        self.pid = pid
        self.role = role
        self.subrole = subrole
        self.title = title
        self.bundleID = bundleID
        self.appName = appName
    }
}

/// Snapshot of the currently focused AX element inspected immediately prior to text input.
public struct FocusedControlInfo: Equatable, Sendable {
    public let pid: pid_t
    public let role: String
    public let subrole: String
    public let isValueSettable: Bool
    public let isEditable: Bool
    public let title: String

    public init(
        pid: pid_t,
        role: String,
        subrole: String = "",
        isValueSettable: Bool = false,
        isEditable: Bool = false,
        title: String = ""
    ) {
        self.pid = pid
        self.role = role
        self.subrole = subrole
        self.isValueSettable = isValueSettable
        self.isEditable = isEditable
        self.title = title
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

    public var eventFlag: CGEventFlags {
        switch self {
        case .command: return .maskCommand
        case .shift:   return .maskShift
        case .option:  return .maskAlternate
        case .control: return .maskControl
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

// MARK: - ActionGate: Generation Fence, Window Drift, 1ms Hit Verification & Text Input Safety

/// Production safety gate enforcing frame generation freshness, window drift checks,
/// final-1ms click target PID verification, text input focus/password-field blocking,
/// L2 input tracking, and double-Esc emergency stop.
public final class ActionGate: @unchecked Sendable {
    public static let shared = ActionGate(
        inputTracker: .shared,
        onInvalidateElementCache: {
            AXInspector.shared.invalidateCache()
        }
    )

    public static let messagingTimeout: Float = 0.25

    /// Editable AX roles permitted for `type_text` input when directly focused.
    public static let editableTextRoles: Set<String> = [
        "AXTextField",
        "AXTextArea",
        "AXComboBox",
        "AXSearchField",
        "AXWebArea",
        "AXDocument"
    ]

    /// Specific input-control AX roles that confer editability when discovered on a same-PID
    /// ancestor of a focused leaf node (e.g. `AXStaticText` / `AXGroup` inside an Electron/ARIA
    /// combobox or contenteditable field). Broad page containers (`AXWebArea`, `AXDocument`) are
    /// excluded unless they explicitly report `AXEditable == true`, keeping read-only text blocked.
    public static let editableAncestorRoles: Set<String> = [
        "AXTextField",
        "AXTextArea",
        "AXComboBox",
        "AXSearchField"
    ]

    /// Snapshot of one AX element in the leaf-to-ancestor chain inspected by `probeFocusedControl`.
    public struct FocusedAXChainNode: Equatable, Sendable {
        public let pid: pid_t
        public let role: String
        public let subrole: String
        public let isValueSettable: Bool
        public let isEditableAttr: Bool?
        public let title: String

        public init(
            pid: pid_t,
            role: String,
            subrole: String = "",
            isValueSettable: Bool = false,
            isEditableAttr: Bool? = nil,
            title: String = ""
        ) {
            self.pid = pid
            self.role = role
            self.subrole = subrole
            self.isValueSettable = isValueSettable
            self.isEditableAttr = isEditableAttr
            self.title = title
        }
    }

    /// System chrome bundle IDs allowed ONLY when the user/agent explicitly targets Dock / Menu bar / Finder.
    public static let allowedSystemChromeBundleIDs: Set<String> = [
        "com.apple.dock",
        "com.apple.finder",
        "com.apple.systemuiserver",
        "com.apple.controlcenter"
    ]

    public static let allowedSystemChromeNames: Set<String> = [
        "dock",
        "finder",
        "访达",
        "systemuiserver",
        "control center",
        "控制中心"
    ]

    private let lock = NSLock()
    private var _generation: UInt64 = 1
    private var _lastMutationReason: String = "init"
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

    public var lastMutationReason: String {
        lock.lock()
        defer { lock.unlock() }
        return _lastMutationReason
    }

    public var isEmergencyStopped: Bool {
        escapeDetector.isTriggered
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
    public func advanceGeneration(reason: String = "mutation") -> UInt64 {
        lock.lock()
        _generation &+= 1
        if _generation == 0 { _generation = 1 }
        _lastMutationReason = reason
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

    // MARK: - Final 1ms Click Target Verification

    public static func isAllowedSystemChrome(bundleID: String, appName: String) -> Bool {
        let bid = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let name = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !bid.isEmpty && allowedSystemChromeBundleIDs.contains(bid) {
            return true
        }
        if !name.isEmpty && allowedSystemChromeNames.contains(name) {
            return true
        }
        return false
    }

    /// Pure, deterministic final-1ms click target validator.
    /// Verifies that the element at `(x, y)` belongs to `expectedPID`, unless `allowSystemChrome`
    /// is explicitly enabled and the hit belongs to Dock / Menu Bar / Finder.
    public func verifyClickTarget(
        at point: CGPoint,
        expectedPID: pid_t,
        allowSystemChrome: Bool = false,
        probe: ClickHitProbe?
    ) -> ActionGateDecision {
        guard expectedPID > 0 else { return .allowed }
        guard let hit = probe, hit.pid > 0 else { return .allowed }

        if hit.pid == expectedPID {
            return .allowed
        }

        if allowSystemChrome && Self.isAllowedSystemChrome(bundleID: hit.bundleID, appName: hit.appName) {
            return .allowed
        }

        let ownerLabel = hit.appName.isEmpty ? (hit.bundleID.isEmpty ? "pid=\(hit.pid)" : hit.bundleID) : "\(hit.appName) (pid=\(hit.pid))"
        return .blocked(
            reason: .hitTargetMismatch,
            message: "点击前 1ms 命中校验拦截：(\(Int(point.x)),\(Int(point.y))) 命中 \(ownerLabel) 而非预期目标应用 (pid=\(expectedPID))，可能被通知横幅、弹窗、后台窗口或 Dock 遮挡。"
        )
    }

    /// Live final-1ms click verification querying `AXUIElementCopyElementAtPosition(systemWide, x, y)`
    /// with a 0.25s messaging timeout.
    public func verifyClickTarget(
        at point: CGPoint,
        expectedPID: pid_t,
        targetDescription: String? = nil,
        allowSystemChrome: Bool? = nil
    ) -> ActionGateDecision {
        guard AXIsProcessTrusted(), expectedPID > 0 else { return .allowed }
        let allowChrome = allowSystemChrome ?? Self.targetAllowsSystemChrome(targetDescription)
        let probe = Self.probeElementAt(screenPoint: point)
        return verifyClickTarget(
            at: point,
            expectedPID: expectedPID,
            allowSystemChrome: allowChrome,
            probe: probe
        )
    }

    // MARK: - Dock & System Chrome Geometry Guard (migrated from ElementGrounder)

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

    /// Probes the top-most AX element at global screen coordinate `screenPoint` using `systemWide` with a 0.25s timeout.
    public static func probeElementAt(screenPoint: CGPoint) -> ClickHitProbe? {
        guard AXIsProcessTrusted() else { return nil }
        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, messagingTimeout)

        var hitRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sysWide, Float(screenPoint.x), Float(screenPoint.y), &hitRef) == .success,
              let el = hitRef else {
            return nil
        }
        AXUIElementSetMessagingTimeout(el, messagingTimeout)

        var hitPID: pid_t = 0
        AXUIElementGetPid(el, &hitPID)
        let role = copyStringAttr(el, kAXRoleAttribute) ?? ""
        let subrole = copyStringAttr(el, kAXSubroleAttribute) ?? ""
        let title = copyStringAttr(el, kAXTitleAttribute) ?? copyStringAttr(el, kAXDescriptionAttribute) ?? ""
        let running = hitPID > 0 ? NSRunningApplication(processIdentifier: hitPID) : nil
        return ClickHitProbe(
            pid: hitPID,
            role: role,
            subrole: subrole,
            title: title,
            bundleID: running?.bundleIdentifier ?? "",
            appName: running?.localizedName ?? ""
        )
    }

    // MARK: - Pre-Typing Focused Control Verification & Password Field Blocking

    /// Pure, deterministic text input gate validating the focused control is an editable text input
    /// and unconditionally blocking secure password fields (`kAXSecureTextFieldSubrole`).
    public func verifyTextInputTarget(
        focusedControl: FocusedControlInfo?,
        expectedPID: pid_t? = nil,
        secureInputEnabled: Bool = false
    ) -> ActionGateDecision {
        // Hard block password fields unconditionally
        if let focused = focusedControl {
            if focused.subrole == (kAXSecureTextFieldSubrole as String)
                || focused.role == "AXSecureTextField" {
                return .blocked(
                    reason: .securePasswordField,
                    message: "硬拦截：当前聚焦控件为密码框 (AXSecureTextField)，禁止自动输入文本以防密码泄露或误写。"
                )
            }
        }
        if secureInputEnabled {
            return .blocked(
                reason: .securePasswordField,
                message: "硬拦截：macOS 安全输入模式（密码框）已激活，禁止自动输入文本。"
            )
        }

        guard let focused = focusedControl else {
            return .blocked(
                reason: .noFocusedEditableControl,
                message: "打字前校验失败：当前没有聚焦的可编辑输入控件，请先点击目标输入框。"
            )
        }

        if let expected = expectedPID, expected > 0, focused.pid > 0, focused.pid != expected {
            return .blocked(
                reason: .windowDrifted,
                message: "打字前校验失败：当前聚焦控件属于 pid=\(focused.pid)，与预期目标应用 pid=\(expected) 不符，拒绝盲打。"
            )
        }

        let roleAllowed = Self.editableTextRoles.contains(focused.role)
            || (focused.isEditable && focused.isValueSettable)
        if !roleAllowed {
            return .blocked(
                reason: .noFocusedEditableControl,
                message: "打字前校验失败：当前聚焦控件角色为 \(focused.role.isEmpty ? "Unknown" : focused.role)（非可编辑文本输入框），请先点击输入框。"
            )
        }

        return .allowed
    }

    /// Live pre-typing focused control check against macOS Accessibility (`kAXFocusedUIElementAttribute`).
    public func verifyTextInputTarget(expectedPID: pid_t? = nil) -> ActionGateDecision {
        let secureEnabled = DesktopActions.isSecureInputEnabled()
        if secureEnabled {
            return verifyTextInputTarget(focusedControl: nil, expectedPID: expectedPID, secureInputEnabled: true)
        }
        guard AXIsProcessTrusted() else {
            // Without AX permission we can only enforce OS secure input detection.
            return .allowed
        }
        let focused = Self.probeFocusedControl(appPID: expectedPID)
        return verifyTextInputTarget(
            focusedControl: focused,
            expectedPID: expectedPID,
            secureInputEnabled: false
        )
    }

    /// Pure resolver converting a leaf-to-ancestor AX chain (`[leaf, ancestor1, ...]`) into a
    /// `FocusedControlInfo`.
    ///
    /// Security invariant: if ANY node in the chain has `subrole == kAXSecureTextFieldSubrole` or
    /// `role == "AXSecureTextField"`, the result is immediately classified as a secure password field.
    /// Otherwise, if the leaf itself is non-editable (e.g. `AXStaticText` / `AXGroup` inside an
    /// Electron/Chromium/WebKit `contenteditable` or ARIA combobox) and a same-PID ancestor has an
    /// editable input role (`editableAncestorRoles`) or explicit `AXEditable == true`, editability is
    /// propagated so `verifyTextInputTarget` permits typing while keeping read-only text blocked.
    public static func resolveFocusedControlFromChain(_ chain: [FocusedAXChainNode]) -> FocusedControlInfo? {
        guard let leaf = chain.first else { return nil }

        // 1. Security invariant: scan the ENTIRE chain first so a password field anywhere along
        //    leaf -> ancestors is unconditionally hard-blocked.
        for node in chain {
            if node.subrole == (kAXSecureTextFieldSubrole as String) || node.role == "AXSecureTextField" {
                return FocusedControlInfo(
                    pid: leaf.pid,
                    role: node.role == "AXSecureTextField" ? "AXSecureTextField" : leaf.role,
                    subrole: kAXSecureTextFieldSubrole as String,
                    isValueSettable: false,
                    isEditable: false,
                    title: leaf.title.isEmpty ? node.title : leaf.title
                )
            }
        }

        // 2. Directly focused editable leaf control.
        let leafEditable = leaf.isEditableAttr ?? (leaf.isValueSettable && editableTextRoles.contains(leaf.role))
        if editableTextRoles.contains(leaf.role) || (leafEditable && leaf.isValueSettable) {
            return FocusedControlInfo(
                pid: leaf.pid,
                role: leaf.role,
                subrole: leaf.subrole,
                isValueSettable: leaf.isValueSettable,
                isEditable: leafEditable,
                title: leaf.title
            )
        }

        // 3. Same-PID ancestor fallback for Electron/Chromium/WebKit contenteditable & ARIA inputs.
        for ancestor in chain.dropFirst() {
            guard ancestor.pid == leaf.pid else { continue }
            let ancestorIsEditable = editableAncestorRoles.contains(ancestor.role)
                || ancestor.isEditableAttr == true
            if ancestorIsEditable {
                return FocusedControlInfo(
                    pid: leaf.pid,
                    role: leaf.role,
                    subrole: leaf.subrole,
                    isValueSettable: true,
                    isEditable: true,
                    title: leaf.title.isEmpty ? ancestor.title : leaf.title
                )
            }
        }

        return FocusedControlInfo(
            pid: leaf.pid,
            role: leaf.role,
            subrole: leaf.subrole,
            isValueSettable: leaf.isValueSettable,
            isEditable: leafEditable,
            title: leaf.title
        )
    }

    private static func snapshotAXChainNode(
        _ el: AXUIElement,
        fromEditableAncestorAttr: Bool = false
    ) -> FocusedAXChainNode {
        AXUIElementSetMessagingTimeout(el, messagingTimeout)
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        let role = copyStringAttr(el, kAXRoleAttribute) ?? ""
        let subrole = copyStringAttr(el, kAXSubroleAttribute) ?? ""
        let title = copyStringAttr(el, kAXTitleAttribute) ?? copyStringAttr(el, kAXDescriptionAttribute) ?? ""

        var settable: DarwinBoolean = false
        _ = AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable)

        var editableAttr = copyBoolAttr(el, "AXEditable")
        if fromEditableAncestorAttr && editableAttr == nil {
            let nonInputContainerRoles: Set<String> = ["AXWindow", "AXApplication", "AXWebArea", "AXDocument"]
            if !nonInputContainerRoles.contains(role) {
                editableAttr = true
            }
        }

        return FocusedAXChainNode(
            pid: pid,
            role: role,
            subrole: subrole,
            isValueSettable: settable.boolValue,
            isEditableAttr: editableAttr,
            title: title
        )
    }

    /// Reads `kAXFocusedUIElementAttribute` (from systemWide or the target app) using a 0.25s timeout,
    /// walking `AXEditableAncestor` and up to 6 `kAXParentAttribute` hops to support Electron/Chromium/WebKit
    /// inputs without weakening password-field hard-blocking.
    public static func probeFocusedControl(appPID: pid_t? = nil) -> FocusedControlInfo? {
        guard AXIsProcessTrusted() else { return nil }

        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, messagingTimeout)

        var focusedEl = copyElementAttr(sysWide, kAXFocusedUIElementAttribute)
        if focusedEl == nil, let pid = appPID, pid > 0 {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, messagingTimeout)
            focusedEl = copyElementAttr(appEl, kAXFocusedUIElementAttribute)
        }

        guard let el = focusedEl else { return nil }
        AXUIElementSetMessagingTimeout(el, messagingTimeout)

        var chain: [FocusedAXChainNode] = [snapshotAXChainNode(el)]
        var seenInChain: [AXUIElement] = [el]

        if let editableAncestor = copyElementAttr(el, "AXEditableAncestor"),
           !seenInChain.contains(where: { CFEqual($0, editableAncestor) }) {
            seenInChain.append(editableAncestor)
            chain.append(snapshotAXChainNode(editableAncestor, fromEditableAncestorAttr: true))
        }

        let maxParentHops = 6
        var visitedParents: [AXUIElement] = [el]
        var current = el
        for _ in 0..<maxParentHops {
            guard let parent = copyElementAttr(current, kAXParentAttribute) else { break }
            if visitedParents.contains(where: { CFEqual($0, parent) }) {
                break
            }
            visitedParents.append(parent)
            let node = snapshotAXChainNode(parent)
            if !seenInChain.contains(where: { CFEqual($0, parent) }) {
                seenInChain.append(parent)
                chain.append(node)
            }
            if node.role == "AXWindow" || node.role == "AXApplication" {
                break
            }
            current = parent
        }

        return resolveFocusedControlFromChain(chain)
    }

    /// Captures the topmost on-screen layer-0 window snapshot for `pid` (or the current frontmost external app).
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

        let axFrame = AXInspector.shared.activeWindowFrame(pid: targetPID)
        return WindowSnapshot(
            windowID: nil,
            pid: targetPID,
            frame: axFrame,
            appName: resolvedApp.name,
            bundleID: resolvedApp.bundleID
        )
    }

    // MARK: - Private AX helpers

    private static func copyStringAttr(_ el: AXUIElement, _ attr: String) -> String? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success, let v = val else { return nil }
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    private static func copyBoolAttr(_ el: AXUIElement, _ attr: String) -> Bool? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success, let v = val else { return nil }
        return (v as? Bool) ?? (v as? NSNumber)?.boolValue
    }

    private static func copyElementAttr(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success, let v = val else { return nil }
        guard CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }
}
