import CoreGraphics
import Foundation

/// Deterministic state machine detecting two `Escape` (keyCode 53) presses within 400ms.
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
        lock.withLock { onTriggerCallback = callback }
    }

    public var isTriggered: Bool { lock.withLock { triggered } }

    public func reset() {
        lock.withLock {
            lastEscapeTimestamp = nil
            triggered = false
        }
    }

    @discardableResult
    public func recordKeyDown(keyCode: CGKeyCode, timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> Bool {
        var callback: (@Sendable () -> Void)?
        lock.lock()
        if keyCode != Self.escapeKeyCode {
            lastEscapeTimestamp = nil
            lock.unlock()
            return false
        }
        if let prev = lastEscapeTimestamp, timestamp >= prev, (timestamp - prev) <= windowSeconds {
            triggered = true
            lastEscapeTimestamp = nil
            callback = onTriggerCallback
            lock.unlock()
            callback?()
            return true
        }
        lastEscapeTimestamp = timestamp
        lock.unlock()
        return false
    }
}

/// Thread-safe registry of Copilot Skydive's own interactive auxiliary window numbers and visible
/// screen bounds (`ComposerPanel`, `InkCloseHoverController`, `NarrationCapsulePanel`, floating
/// canvases, glass platters, auxiliary windows, and future `ConfirmReviewHUD`).
///
/// Checked by `PhysicalInputMonitor` and `AgentCursorPanelController` so clicking or hovering
/// over our own auxiliary UI (including global `.mouseMoved` events delivered with `windowNumber == 0`
/// while another app is frontmost) never triggers a false physical takeover.
public final class SkydiveOwnWindowRegistry: @unchecked Sendable {
    public struct RegisteredWindowEntry: Equatable, Sendable {
        public let windowNumber: Int
        public let screenRectCG: CGRect?

        public init(windowNumber: Int, screenRectCG: CGRect? = nil) {
            self.windowNumber = windowNumber
            self.screenRectCG = screenRectCG
        }
    }

    public static let shared = SkydiveOwnWindowRegistry()

    private let lock = NSLock()
    private var standaloneEntries: [Int: CGRect?] = [:]
    private var entriesByOwner: [ObjectIdentifier: [Int: CGRect?]] = [:]
    private var cachedWindowNumbers: Set<Int> = []
    private var cachedVisibleRectsCG: [CGRect] = []

    public init() {}

    public func register(windowNumber: Int, screenRectCG: CGRect? = nil) {
        guard windowNumber > 0 else { return }
        let normalizedRect = Self.validRect(screenRectCG)
        lock.withLock {
            if let existing = standaloneEntries[windowNumber], existing == normalizedRect {
                return
            }
            standaloneEntries[windowNumber] = normalizedRect
            rebuildCacheLocked()
        }
    }

    public func unregister(windowNumber: Int) {
        guard windowNumber > 0 else { return }
        lock.withLock {
            var changed = standaloneEntries.removeValue(forKey: windowNumber) != nil
            for key in Array(entriesByOwner.keys) {
                if entriesByOwner[key]?.removeValue(forKey: windowNumber) != nil {
                    changed = true
                    if entriesByOwner[key]?.isEmpty == true {
                        entriesByOwner.removeValue(forKey: key)
                    }
                }
            }
            if changed {
                rebuildCacheLocked()
            }
        }
    }

    /// Atomically replaces the registered window entries (window numbers + optional visible CG rects)
    /// for `owner`. Passing an empty array unregisters all windows previously owned by `owner`.
    public func setWindows(_ entries: [RegisteredWindowEntry], for owner: ObjectIdentifier) {
        var map: [Int: CGRect?] = [:]
        for entry in entries where entry.windowNumber > 0 {
            map[entry.windowNumber] = Self.validRect(entry.screenRectCG)
        }
        lock.withLock {
            let previous = entriesByOwner[owner] ?? [:]
            guard previous != map else { return }
            if map.isEmpty {
                entriesByOwner.removeValue(forKey: owner)
            } else {
                entriesByOwner[owner] = map
            }
            rebuildCacheLocked()
        }
    }

    /// Atomically replaces the registered window numbers for `owner` without screen rects.
    /// Passing an empty set unregisters all window numbers previously owned by `owner`.
    public func setWindowNumbers(_ numbers: Set<Int>, for owner: ObjectIdentifier) {
        setWindows(numbers.map { RegisteredWindowEntry(windowNumber: $0) }, for: owner)
    }

    public func unregisterAll(for owner: ObjectIdentifier) {
        setWindows([], for: owner)
    }

    public func contains(windowNumber: Int) -> Bool {
        guard windowNumber > 0 else { return false }
        return lock.withLock { cachedWindowNumbers.contains(windowNumber) }
    }

    /// Returns `true` when `cgPoint` falls inside any registered visible own-app interactive panel rect.
    public func contains(cgPoint: CGPoint) -> Bool {
        lock.withLock {
            cachedVisibleRectsCG.contains { $0.contains(cgPoint) }
        }
    }

    /// Returns `true` when an event targets a registered own-app interactive window either by
    /// positive `windowNumber` match or (when `windowNumber` is `nil` or `<= 0`, as on macOS global
    /// mouse-moved monitors while another app is frontmost) by visible CG screen rect hit-test.
    public func isOwnWindowEvent(windowNumber: Int?, at cgPoint: CGPoint) -> Bool {
        lock.withLock {
            if let num = windowNumber, num > 0 {
                return cachedWindowNumbers.contains(num)
            }
            return cachedVisibleRectsCG.contains { $0.contains(cgPoint) }
        }
    }

    public var registeredWindowNumbers: Set<Int> {
        lock.withLock { cachedWindowNumbers }
    }

    public var visibleWindowRectsCG: [CGRect] {
        lock.withLock { cachedVisibleRectsCG }
    }

    public func reset() {
        lock.withLock {
            standaloneEntries.removeAll()
            entriesByOwner.removeAll()
            cachedWindowNumbers.removeAll()
            cachedVisibleRectsCG.removeAll()
        }
    }

    private static func validRect(_ rect: CGRect?) -> CGRect? {
        guard let rect, !rect.isNull, !rect.isEmpty,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite else {
            return nil
        }
        return rect
    }

    private func rebuildCacheLocked() {
        var numbers = Set<Int>()
        var rects: [CGRect] = []
        for (num, rect) in standaloneEntries {
            numbers.insert(num)
            if let rect { rects.append(rect) }
        }
        for map in entriesByOwner.values {
            for (num, rect) in map {
                numbers.insert(num)
                if let rect { rects.append(rect) }
            }
        }
        cachedWindowNumbers = numbers
        cachedVisibleRectsCG = rects
    }
}

/// Scoped physical user input yield severity aligned with Original ChatGPT Skydive's
/// `UserInputInterruption` 3-scope model:
/// - `pointer`: physical mouse movement (>= 16pt cumulative within 300ms sliding window) ->
///   blocks `click` and `drag start` (and active mouse drag) ONLY; never interrupts pure keyboard streams.
/// - `keyboard`: physical non-hotkey keyDown or held physical modifier flags ->
///   blocks keyboard commands (`press`, `hold <key>`, `text`, `hotkey`), `click`, and `drag start`.
/// - `click`: physical mouse button down, drag, or scroll wheel ->
///   blocks ALL external interactive desktop commands.
public enum PhysicalInputScope: String, Codable, Hashable, Sendable, CaseIterable {
    case pointer
    case keyboard
    case click

    /// Merges two overlapping physical input scopes monotonically toward the wider restriction.
    public func merged(with other: PhysicalInputScope) -> PhysicalInputScope {
        if self == .click || other == .click { return .click }
        if self == .keyboard || other == .keyboard { return .keyboard }
        return .pointer
    }

    /// Returns `true` when this physical yield scope conflicts with `commandScope`.
    public func conflicts(with commandScope: DesktopInput.CommandInputScope) -> Bool {
        switch self {
        case .pointer:
            return commandScope == .mouseButton
        case .keyboard:
            return commandScope == .keyboard || commandScope == .mouseButton
        case .click:
            switch commandScope {
            case .pointer, .mouseButton, .scroll, .keyboard:
                return true
            case .drawing, .passive:
                return false
            }
        }
    }

    /// Returns `true` when this physical yield scope conflicts with `command`.
    public func conflicts(
        with command: SkydiveAppEvent.Command,
        hasHeldMouseButton: Bool = false
    ) -> Bool {
        conflicts(with: DesktopInput.commandInputScope(for: command, hasHeldMouseButton: hasHeldMouseButton))
    }
}

/// Active physical input yield fence carrying monotonic timing and fresh-picture epoch requirements.
/// Commands planned from any screenshot with `pictureTime <= pictureRequiredAfter` are rejected
/// even when the configured extra quiet period is `0ms`.
public struct PhysicalYieldFence: Equatable, Sendable {
    public var revision: UInt64
    public var scope: PhysicalInputScope
    public var sinceMonotonic: CFAbsoluteTime
    public var latestMonotonic: CFAbsoluteTime
    public var resumeAfterMonotonic: CFAbsoluteTime
    public var pictureRequiredAfter: CFAbsoluteTime
    public var activePhysicalModifiers: CGEventFlags

    public init(
        revision: UInt64,
        scope: PhysicalInputScope,
        sinceMonotonic: CFAbsoluteTime,
        latestMonotonic: CFAbsoluteTime,
        resumeAfterMonotonic: CFAbsoluteTime,
        pictureRequiredAfter: CFAbsoluteTime,
        activePhysicalModifiers: CGEventFlags = []
    ) {
        self.revision = revision
        self.scope = scope
        self.sinceMonotonic = sinceMonotonic
        self.latestMonotonic = latestMonotonic
        self.resumeAfterMonotonic = resumeAfterMonotonic
        self.pictureRequiredAfter = pictureRequiredAfter
        self.activePhysicalModifiers = activePhysicalModifiers
    }
}

/// Lightweight, allocation-free snapshot of an observed physical input event delivered by
/// `GlobalHotKeyManager`'s `.cgSessionEventTap` (or test fixtures).
public struct ObservedPhysicalInputEvent: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case keyDown
        case keyUp
        case flagsChanged
        case mouseMoved
        case mouseDown
        case mouseUp
        case mouseDragged
        case scrollWheel
    }

    public let kind: Kind
    public let location: CGPoint
    public let deltaX: CGFloat
    public let deltaY: CGFloat
    public let scrollDeltaY: Double
    public let scrollDeltaX: Double
    public let keyCode: CGKeyCode
    public let mouseButtonNumber: Int
    public let flags: CGEventFlags
    public let isAutoRepeat: Bool
    public let isSynthetic: Bool
    public let targetWindowNumber: Int?
    public let timestampMonotonic: CFAbsoluteTime

    public init(
        kind: Kind,
        location: CGPoint = .zero,
        deltaX: CGFloat = 0.0,
        deltaY: CGFloat = 0.0,
        scrollDeltaY: Double = 0.0,
        scrollDeltaX: Double = 0.0,
        keyCode: CGKeyCode = 0,
        mouseButtonNumber: Int = 0,
        flags: CGEventFlags = [],
        isAutoRepeat: Bool = false,
        isSynthetic: Bool = false,
        targetWindowNumber: Int? = nil,
        timestampMonotonic: CFAbsoluteTime = PhysicalInputMonitor.currentMonotonicTime()
    ) {
        self.kind = kind
        self.location = location
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.scrollDeltaY = scrollDeltaY
        self.scrollDeltaX = scrollDeltaX
        self.keyCode = keyCode
        self.mouseButtonNumber = mouseButtonNumber
        self.flags = flags
        self.isAutoRepeat = isAutoRepeat
        self.isSynthetic = isSynthetic
        self.targetWindowNumber = targetWindowNumber
        self.timestampMonotonic = timestampMonotonic
    }
}

/// Monitors physical user input interrupts (double-Escape emergency brake, 3-scope physical yield
/// with 300ms/16pt sliding-window pointer debounce, fresh-picture epoch fence `pictureRequiredAfter`,
/// own-window/menu whitelist & drag tracking, and programmatic warp echo suppression).
public final class PhysicalInputMonitor: @unchecked Sendable {
    public static let shared = PhysicalInputMonitor()

    public static func currentMonotonicTime() -> CFAbsoluteTime {
        ProcessInfo.processInfo.systemUptime
    }

    /// Grace window (seconds) during which OS-coalesced mouse moves near a recent programmatic
    /// warp coordinate are treated as our own movement rather than user input.
    public static let defaultProgrammaticWarpWindowSeconds: CFAbsoluteTime = 0.25
    /// Spatial tolerance (desktop points) around a recorded programmatic warp coordinate.
    public static let defaultProgrammaticWarpTolerancePoints: CGFloat = 8.0
    /// Minimum cumulative physical pointer displacement (desktop points) within the 300ms sliding
    /// time window before triggering `.pointer` yield.
    public static let defaultPhysicalMoveDeadbandPoints: CGFloat = 16.0
    /// Sliding time window (seconds) over which physical pointer deltas accumulate so occasional
    /// desk vibrations over long tasks decay harmlessly and never accumulate to false-trigger.
    public static let defaultPointerMoveWindowSeconds: CFAbsoluteTime = 0.30

    /// Configurable extra quiet periods (in milliseconds) after physical user input before resuming.
    /// Defaults (`300ms` pointer / `500ms` keyboard / `600ms` click) keep brief human typing/clicking
    /// calm while still enforcing `pictureTime > pictureRequiredAfter` strictly even at `0ms`.
    public struct QuietPeriods: Equatable, Sendable {
        public static let defaultPointerMs: Int = 300
        public static let defaultKeyboardMs: Int = 500
        public static let defaultClickMs: Int = 600

        public static let `default` = QuietPeriods(
            pointerMs: defaultPointerMs,
            keyboardMs: defaultKeyboardMs,
            clickMs: defaultClickMs
        )

        public static let zero = QuietPeriods(pointerMs: 0, keyboardMs: 0, clickMs: 0)

        public let pointerMs: Int
        public let keyboardMs: Int
        public let clickMs: Int

        public init(
            pointerMs: Int = QuietPeriods.defaultPointerMs,
            keyboardMs: Int = QuietPeriods.defaultKeyboardMs,
            clickMs: Int = QuietPeriods.defaultClickMs
        ) {
            self.pointerMs = max(0, min(10_000, pointerMs))
            self.keyboardMs = max(0, min(10_000, keyboardMs))
            self.clickMs = max(0, min(10_000, clickMs))
        }

        public func seconds(for scope: PhysicalInputScope) -> CFAbsoluteTime {
            switch scope {
            case .pointer: return Double(pointerMs) / 1000.0
            case .keyboard: return Double(keyboardMs) / 1000.0
            case .click: return Double(clickMs) / 1000.0
            }
        }
    }

    public struct YieldConflict: Equatable, Sendable {
        public let fence: PhysicalYieldFence
        public let reason: String
        public let requiresFreshPicture: Bool

        public init(fence: PhysicalYieldFence, reason: String, requiresFreshPicture: Bool) {
            self.fence = fence
            self.reason = reason
            self.requiresFreshPicture = requiresFreshPicture
        }
    }

    public struct ProgrammaticWarpRecord: Equatable, Sendable {
        public let point: CGPoint
        public let timestamp: CFAbsoluteTime

        public init(point: CGPoint, timestamp: CFAbsoluteTime) {
            self.point = point
            self.timestamp = timestamp
        }
    }

    private struct PointerMoveSample {
        let timestamp: CFAbsoluteTime
        let distance: CGFloat
    }

    /// Injectable hardware hold probe used to seed pre-held mouse buttons / modifiers on observation
    /// start and reconcile dropped `mouseUp` / `keyUp` / `flagsChanged` events deterministically in tests.
    public struct HardwareHoldProbe: Sendable {
        public var isMouseButtonDown: @Sendable (Int) -> Bool
        public var isKeyDown: @Sendable (CGKeyCode) -> Bool
        public var modifierFlags: @Sendable () -> CGEventFlags
        public var initialModifierFlags: @Sendable () -> CGEventFlags

        public init(
            isMouseButtonDown: @escaping @Sendable (Int) -> Bool,
            isKeyDown: @escaping @Sendable (CGKeyCode) -> Bool,
            modifierFlags: @escaping @Sendable () -> CGEventFlags,
            initialModifierFlags: (@Sendable () -> CGEventFlags)? = nil
        ) {
            self.isMouseButtonDown = isMouseButtonDown
            self.isKeyDown = isKeyDown
            self.modifierFlags = modifierFlags
            self.initialModifierFlags = initialModifierFlags ?? modifierFlags
        }

        public static let live = HardwareHoldProbe(
            isMouseButtonDown: { btn in
                guard let cgButton = CGMouseButton(rawValue: UInt32(max(0, btn))) else { return false }
                return CGEventSource.buttonState(.hidSystemState, button: cgButton)
            },
            isKeyDown: { code in
                CGEventSource.keyState(.hidSystemState, key: code)
            },
            modifierFlags: {
                CGEventSource.flagsState(.hidSystemState)
            },
            initialModifierFlags: {
                CGEventSource.flagsState(.hidSystemState)
            }
        )
    }

    private static let relevantPhysicalModifiers: CGEventFlags = [
        .maskCommand, .maskAlternate, .maskShift, .maskControl
    ]
    private static let primaryMouseButtonsToSeed: [Int] = [0, 1, 2]

    public let escapeDetector: DoubleEscapeDetector
    public let ownWindowRegistry: SkydiveOwnWindowRegistry
    private let hardwareHoldProbe: HardwareHoldProbe?
    private let programmaticWarpWindowSeconds: CFAbsoluteTime
    private let programmaticWarpTolerancePoints: CGFloat
    private let physicalMoveDeadbandPoints: CGFloat
    private let pointerMoveWindowSeconds: CFAbsoluteTime
    private let lock = NSLock()
    private var quietPeriods: QuietPeriods
    private var _hasActiveTurnObservation: Bool = false
    private var _isAgentCursorVisibleObservation: Bool = false
    private var _isTextComposing: Bool = false
    private var _isOwnMenuActive: Bool = false
    private var conflictReason: String?
    private var physicalTakeover: Bool = false
    private var fenceRevision: UInt64 = 0
    private var _activeFence: PhysicalYieldFence?
    private var _activePhysicalModifiers: CGEventFlags = []
    private var lastModifierChangedAt: CFAbsoluteTime = 0
    private var activePhysicalMouseButtons: Set<Int> = []
    private var ownWindowDraggedMouseButtons: Set<Int> = []
    private var activePhysicalKeyCodes: Set<CGKeyCode> = []
    private var recentProgrammaticWarps: [ProgrammaticWarpRecord] = []
    private var lastProgrammaticWarp: ProgrammaticWarpRecord?
    private var baselineCursorPoint: CGPoint?
    private var recentMoveSamples: [PointerMoveSample] = []
    private var _accumulatedPhysicalMovePoints: CGFloat = 0.0
    private var _programmaticWarpCount: Int = 0
    private var onPhysicalTakeoverCallback: (@Sendable () -> Void)?
    private var onPhysicalYieldCallback: (@Sendable (PhysicalYieldFence) -> Void)?
    private var observationObservers: [UUID: @Sendable (Bool) -> Void] = [:]

    public init(
        escapeDetector: DoubleEscapeDetector = DoubleEscapeDetector(),
        ownWindowRegistry: SkydiveOwnWindowRegistry = .shared,
        quietPeriods: QuietPeriods = .default,
        hardwareHoldProbe: HardwareHoldProbe? = nil,
        programmaticWarpWindowSeconds: CFAbsoluteTime = PhysicalInputMonitor.defaultProgrammaticWarpWindowSeconds,
        programmaticWarpTolerancePoints: CGFloat = PhysicalInputMonitor.defaultProgrammaticWarpTolerancePoints,
        physicalMoveDeadbandPoints: CGFloat = PhysicalInputMonitor.defaultPhysicalMoveDeadbandPoints,
        pointerMoveWindowSeconds: CFAbsoluteTime = PhysicalInputMonitor.defaultPointerMoveWindowSeconds
    ) {
        self.escapeDetector = escapeDetector
        self.ownWindowRegistry = ownWindowRegistry
        self.quietPeriods = quietPeriods
        self.hardwareHoldProbe = hardwareHoldProbe
        self.programmaticWarpWindowSeconds = max(0.01, programmaticWarpWindowSeconds)
        self.programmaticWarpTolerancePoints = max(0.0, programmaticWarpTolerancePoints)
        self.physicalMoveDeadbandPoints = max(0.0, physicalMoveDeadbandPoints)
        self.pointerMoveWindowSeconds = max(0.05, pointerMoveWindowSeconds)
    }

    public var currentQuietPeriods: QuietPeriods {
        lock.withLock { quietPeriods }
    }

    public func updateQuietPeriods(_ periods: QuietPeriods) {
        lock.withLock { quietPeriods = periods }
    }

    public var isObservationActive: Bool {
        lock.withLock { _hasActiveTurnObservation || _isAgentCursorVisibleObservation }
    }

    public func setObservationActive(_ active: Bool) {
        updateObservationFlag(active, isCursorFlag: false)
    }

    public func setAgentCursorObservationActive(_ active: Bool) {
        updateObservationFlag(active, isCursorFlag: true)
    }

    @discardableResult
    public func addObservationStateObserver(_ observer: @escaping @Sendable (Bool) -> Void) -> UUID {
        let id = UUID()
        let current = lock.withLock { () -> Bool in
            observationObservers[id] = observer
            return _hasActiveTurnObservation || _isAgentCursorVisibleObservation
        }
        observer(current)
        return id
    }

    public func removeObservationStateObserver(_ id: UUID) {
        lock.withLock { _ = observationObservers.removeValue(forKey: id) }
    }

    private func updateObservationFlag(_ active: Bool, isCursorFlag: Bool) {
        let (changed, nextActive, observers): (Bool, Bool, [@Sendable (Bool) -> Void]) = lock.withLock {
            let prev = _hasActiveTurnObservation || _isAgentCursorVisibleObservation
            if isCursorFlag {
                _isAgentCursorVisibleObservation = active
            } else {
                _hasActiveTurnObservation = active
            }
            let next = _hasActiveTurnObservation || _isAgentCursorVisibleObservation
            if !next {
                recentMoveSamples.removeAll()
                _accumulatedPhysicalMovePoints = 0.0
                activePhysicalMouseButtons.removeAll()
                ownWindowDraggedMouseButtons.removeAll()
                activePhysicalKeyCodes.removeAll()
                _activePhysicalModifiers = []
                lastModifierChangedAt = 0
            } else if !prev {
                reconcileInitialHardwareModifiersLocked(at: Self.currentMonotonicTime())
            }
            return (prev != next, next, Array(observationObservers.values))
        }
        if changed {
            for observer in observers {
                observer(nextActive)
            }
        }
    }

    /// Reconciles live hardware modifier flags (`CGEventSource.flagsState(.hidSystemState)`) when
    /// starting a turn so modifiers already held before turn start are immediately visible.
    public func reconcileInitialHardwareModifiers(
        at timestamp: CFAbsoluteTime = PhysicalInputMonitor.currentMonotonicTime()
    ) {
        lock.withLock {
            reconcileInitialHardwareModifiersLocked(at: timestamp)
        }
    }

    public var isTextComposing: Bool {
        lock.withLock { _isTextComposing }
    }

    public func setTextComposing(_ composing: Bool) {
        lock.withLock { _isTextComposing = composing }
    }

    public var isOwnMenuActive: Bool {
        lock.withLock { _isOwnMenuActive }
    }

    public func setOwnMenuActive(_ active: Bool) {
        lock.withLock {
            _isOwnMenuActive = active
            if !active {
                ownWindowDraggedMouseButtons.removeAll()
            }
        }
    }

    public var activeYieldFence: PhysicalYieldFence? {
        lock.withLock { _activeFence }
    }

    public var activePhysicalModifiers: CGEventFlags {
        lock.withLock { _activePhysicalModifiers }
    }

    public var heldPhysicalMouseButtons: Set<Int> {
        lock.withLock { activePhysicalMouseButtons }
    }

    public var heldPhysicalKeyCodes: Set<CGKeyCode> {
        lock.withLock { activePhysicalKeyCodes }
    }

    public var currentConflictReason: String? {
        lock.withLock { conflictReason }
    }

    public var lastProgrammaticWarpPoint: CGPoint? {
        lock.withLock { lastProgrammaticWarp?.point }
    }

    public var programmaticWarpCount: Int {
        lock.withLock { _programmaticWarpCount }
    }

    /// Cumulative physical mouse movement distance (desktop points) accumulated within the active
    /// 300ms sliding window. Never cleared by `recordProgrammaticWarp(to:)`; old samples outside the
    /// window expire automatically.
    public var accumulatedPhysicalMovePoints: CGFloat {
        lock.withLock { _accumulatedPhysicalMovePoints }
    }

    /// True when the active session has an active physical yield fence, hard conflict, or
    /// double-Escape emergency stop.
    public var isPhysicalTakeover: Bool {
        if escapeDetector.isTriggered { return true }
        return lock.withLock { physicalTakeover || conflictReason != nil || _activeFence != nil }
    }

    public func setOnPhysicalTakeover(_ callback: (@Sendable () -> Void)?) {
        lock.withLock { onPhysicalTakeoverCallback = callback }
    }

    public func setOnPhysicalYield(_ callback: (@Sendable (PhysicalYieldFence) -> Void)?) {
        lock.withLock { onPhysicalYieldCallback = callback }
    }

    /// Records the user's pre-takeover cursor point as the initial movement deadband baseline
    /// without counting as a programmatic hardware warp.
    public func setBaselineCursorPoint(_ point: CGPoint?) {
        lock.withLock { baselineCursorPoint = point }
    }

    /// Records a programmatic hardware cursor warp (agent move/drag or turn-end restore warp)
    /// so any OS-coalesced mouse move echo matching `point` is ignored rather than triggering
    /// a false physical-takeover interrupt.
    public func recordProgrammaticWarp(
        to point: CGPoint,
        timestamp: CFAbsoluteTime = PhysicalInputMonitor.currentMonotonicTime()
    ) {
        lock.withLock {
            let record = ProgrammaticWarpRecord(point: point, timestamp: timestamp)
            lastProgrammaticWarp = record
            baselineCursorPoint = point
            _programmaticWarpCount += 1
            recentProgrammaticWarps.append(record)
            let cutoff = timestamp - max(programmaticWarpWindowSeconds * 4.0, 1.0)
            if recentProgrammaticWarps.count > 16 {
                recentProgrammaticWarps.removeAll { $0.timestamp < cutoff }
                if recentProgrammaticWarps.count > 16 {
                    recentProgrammaticWarps.removeFirst(recentProgrammaticWarps.count - 16)
                }
            }
        }
    }

    /// Returns `true` when an observed mouse event at `point` corresponds to a synthetic `VirtualInput`
    /// event or falls within the grace window & tolerance of a recent programmatic cursor warp.
    public func isProgrammaticWarp(
        at point: CGPoint,
        timestamp: CFAbsoluteTime = PhysicalInputMonitor.currentMonotonicTime(),
        isSyntheticEvent: Bool = false
    ) -> Bool {
        if isSyntheticEvent { return true }
        return lock.withLock {
            matchesRecentProgrammaticWarpLocked(at: point, timestamp: timestamp)
        }
    }

    /// Unified O(1) entry point invoked by `GlobalHotKeyManager`'s physical observation tap.
    @discardableResult
    public func handleObservedTapEvent(_ event: ObservedPhysicalInputEvent) -> Bool {
        if event.isSynthetic { return false }

        switch event.kind {
        case .keyDown:
            return recordObservedKeyDown(
                keyCode: event.keyCode,
                flags: event.flags,
                isAutoRepeat: event.isAutoRepeat,
                isSyntheticEvent: false,
                isGlobalHotKey: false,
                isComposing: false,
                timestamp: event.timestampMonotonic
            )
        case .keyUp:
            recordObservedKeyUp(
                keyCode: event.keyCode,
                flags: event.flags,
                isSyntheticEvent: false,
                timestamp: event.timestampMonotonic
            )
            return false
        case .flagsChanged:
            return recordObservedFlagsChanged(
                flags: event.flags,
                isSyntheticEvent: false,
                isComposing: false,
                timestamp: event.timestampMonotonic
            )
        case .mouseMoved:
            return recordObservedMouseEvent(
                at: event.location,
                isMouseButtonDown: false,
                isDrag: false,
                isScroll: false,
                buttonNumber: event.mouseButtonNumber,
                timestamp: event.timestampMonotonic,
                isSyntheticEvent: false,
                deltaX: event.deltaX,
                deltaY: event.deltaY,
                targetWindowNumber: event.targetWindowNumber
            )
        case .mouseDown:
            return recordObservedMouseEvent(
                at: event.location,
                isMouseButtonDown: true,
                isDrag: false,
                isScroll: false,
                buttonNumber: event.mouseButtonNumber,
                trackButtonHold: true,
                timestamp: event.timestampMonotonic,
                isSyntheticEvent: false,
                deltaX: event.deltaX,
                deltaY: event.deltaY,
                targetWindowNumber: event.targetWindowNumber
            )
        case .mouseUp:
            recordObservedMouseUp(
                buttonNumber: event.mouseButtonNumber,
                timestamp: event.timestampMonotonic
            )
            return false
        case .mouseDragged:
            return recordObservedMouseEvent(
                at: event.location,
                isMouseButtonDown: false,
                isDrag: true,
                isScroll: false,
                buttonNumber: event.mouseButtonNumber,
                trackButtonHold: true,
                timestamp: event.timestampMonotonic,
                isSyntheticEvent: false,
                deltaX: event.deltaX,
                deltaY: event.deltaY,
                targetWindowNumber: event.targetWindowNumber
            )
        case .scrollWheel:
            if abs(event.scrollDeltaY) < 0.001 && abs(event.scrollDeltaX) < 0.001 {
                return false
            }
            return recordObservedMouseEvent(
                at: event.location,
                isMouseButtonDown: false,
                isDrag: false,
                isScroll: true,
                buttonNumber: event.mouseButtonNumber,
                timestamp: event.timestampMonotonic,
                isSyntheticEvent: false,
                deltaX: CGFloat(event.scrollDeltaX),
                deltaY: CGFloat(event.scrollDeltaY),
                targetWindowNumber: event.targetWindowNumber
            )
        }
    }

    /// Records release of a physical mouse button by button number.
    /// - Releasing a button that started dragging an own window clears only that exempted button.
    /// - Releasing a tracked external button advances `latestMonotonic`, `pictureRequiredAfter`,
    ///   `resumeAfterMonotonic`, and `revision` so recovery always observes post-release UI state.
    public func recordObservedMouseUp(
        buttonNumber: Int = 0,
        timestamp: CFAbsoluteTime = PhysicalInputMonitor.currentMonotonicTime()
    ) {
        lock.withLock {
            if ownWindowDraggedMouseButtons.remove(buttonNumber) != nil {
                return
            }
            guard activePhysicalMouseButtons.remove(buttonNumber) != nil else { return }
            advanceActiveFenceEpochLocked(at: timestamp)
        }
    }

    /// Evaluates an observed OS mouse move, click, drag, or scroll wheel event.
    ///
    /// - Mouse button down, drag, or scroll wheel -> `.click` scope (blocks ALL external commands).
    /// - Pointer movement -> checks `CGWarpMouseCursorPosition` echo FIRST, then 300ms sliding window
    ///   accumulating displacement; triggers `.pointer` scope once window sum >= `physicalMoveDeadbandPoints` (16pt).
    /// - Synthetic `VirtualInput` events, active own `NSMenu`, own-app auxiliary windows (including
    ///   drags started inside an own window through `.mouseUp`) are ignored. Clicking/scrolling
    ///   OUTSIDE our own windows while `isTextComposing == true` still yields normally!
    @discardableResult
    public func recordObservedMouseEvent(
        at point: CGPoint,
        isMouseButtonDown: Bool = false,
        isDrag: Bool = false,
        isScroll: Bool = false,
        buttonNumber: Int = 0,
        trackButtonHold: Bool = false,
        timestamp: CFAbsoluteTime = PhysicalInputMonitor.currentMonotonicTime(),
        isSyntheticEvent: Bool = false,
        deltaX: CGFloat = 0.0,
        deltaY: CGFloat = 0.0,
        targetWindowNumber: Int? = nil
    ) -> Bool {
        if isSyntheticEvent { return false }

        let targetsOwnWindow = ownWindowRegistry.isOwnWindowEvent(windowNumber: targetWindowNumber, at: point)
        let isClickLevelEvent = isMouseButtonDown || isDrag || isScroll
        var takeoverCallback: (@Sendable () -> Void)?
        var yieldCallback: (@Sendable (PhysicalYieldFence) -> Void)?
        var emittedFence: PhysicalYieldFence?

        lock.lock()
        if _isOwnMenuActive {
            if isMouseButtonDown {
                ownWindowDraggedMouseButtons.insert(buttonNumber)
            }
            lock.unlock()
            return false
        }
        if isMouseButtonDown && targetsOwnWindow {
            ownWindowDraggedMouseButtons.insert(buttonNumber)
            lock.unlock()
            return false
        }
        if isDrag && ownWindowDraggedMouseButtons.contains(buttonNumber) {
            lock.unlock()
            return false
        }
        if targetsOwnWindow {
            lock.unlock()
            return false
        }

        if !isClickLevelEvent {
            pruneExpiredMoveSamplesLocked(at: timestamp)
            let stepDelta = hypot(deltaX, deltaY)
            // Always check programmatic `CGWarpMouseCursorPosition` echo BEFORE accumulating
            // pointer delta into the 16pt sliding window.
            if matchesProgrammaticWarpEchoLocked(at: point, stepDelta: stepDelta, timestamp: timestamp) {
                lock.unlock()
                return false
            }
            let sampleDistance: CGFloat
            if stepDelta.isFinite && stepDelta > 0.01 {
                sampleDistance = stepDelta
            } else if let baseline = baselineCursorPoint {
                let dist = hypot(point.x - baseline.x, point.y - baseline.y)
                if dist < physicalMoveDeadbandPoints {
                    lock.unlock()
                    return false
                }
                sampleDistance = dist
            } else {
                sampleDistance = physicalMoveDeadbandPoints
            }
            recentMoveSamples.append(PointerMoveSample(timestamp: timestamp, distance: sampleDistance))
            if recentMoveSamples.count > 128 {
                recentMoveSamples.removeFirst(recentMoveSamples.count - 128)
            }
            let windowTotal = recentMoveSamples.reduce(CGFloat(0.0)) { $0 + $1.distance }
            _accumulatedPhysicalMovePoints = windowTotal
            if windowTotal < physicalMoveDeadbandPoints {
                lock.unlock()
                return false
            }
        } else if (isMouseButtonDown || isDrag) && trackButtonHold {
            activePhysicalMouseButtons.insert(buttonNumber)
        }

        let scope: PhysicalInputScope = isClickLevelEvent ? .click : .pointer
        let reason: String = {
            if isScroll { return "用户滚动滚轮接管控制" }
            if isDrag { return "用户拖拽鼠标接管控制" }
            if isMouseButtonDown { return "用户点击鼠标接管控制" }
            return "用户移动鼠标接管控制"
        }()
        let fence = recordScopeYieldLocked(scope: scope, reason: reason, timestamp: timestamp)
        emittedFence = fence
        takeoverCallback = onPhysicalTakeoverCallback
        yieldCallback = onPhysicalYieldCallback
        lock.unlock()

        takeoverCallback?()
        if let emittedFence {
            yieldCallback?(emittedFence)
        }
        return true
    }

    /// Evaluates an observed physical non-hotkey keyDown event -> records `.keyboard` scope fence.
    /// - Bare `Escape` (`keyCode == 53`) is left strictly to `DoubleEscapeDetector` so a first tap
    ///   never starts a competing `.keyboard` NACK continuation.
    /// - `isAutoRepeat` on a physically held key extends keyboard activity (`latestMonotonic`,
    ///   `pictureRequiredAfter`, `resumeAfterMonotonic`) instead of silently dropping it.
    @discardableResult
    public func recordObservedKeyDown(
        keyCode: CGKeyCode,
        flags: CGEventFlags = [],
        isAutoRepeat: Bool = false,
        isSyntheticEvent: Bool = false,
        isGlobalHotKey: Bool = false,
        isComposing: Bool = false,
        timestamp: CFAbsoluteTime = PhysicalInputMonitor.currentMonotonicTime()
    ) -> Bool {
        if isSyntheticEvent || isGlobalHotKey || isComposing {
            return false
        }
        // Let DoubleEscapeDetector adjudicate Escape without spawning a competing NACK continuation.
        if keyCode == DoubleEscapeDetector.escapeKeyCode {
            return false
        }
        var yieldCallback: (@Sendable (PhysicalYieldFence) -> Void)?
        var emittedFence: PhysicalYieldFence?

        lock.lock()
        if _isTextComposing || _isOwnMenuActive {
            lock.unlock()
            return false
        }
        let mods = flags.intersection(Self.relevantPhysicalModifiers)
        if !mods.isEmpty {
            _activePhysicalModifiers = mods
            lastModifierChangedAt = timestamp
        }
        activePhysicalKeyCodes.insert(keyCode)
        let fence = recordScopeYieldLocked(
            scope: .keyboard,
            reason: "用户物理键盘输入接管控制",
            timestamp: timestamp
        )
        emittedFence = fence
        yieldCallback = onPhysicalYieldCallback
        lock.unlock()

        // Avoid spamming redundant yield notifications on auto-repeat while still extending the fence.
        if !isAutoRepeat, let emittedFence {
            yieldCallback?(emittedFence)
        }
        return true
    }

    public func recordObservedKeyUp(
        keyCode: CGKeyCode,
        flags: CGEventFlags = [],
        isSyntheticEvent: Bool = false,
        timestamp: CFAbsoluteTime = PhysicalInputMonitor.currentMonotonicTime()
    ) {
        if isSyntheticEvent { return }
        lock.withLock {
            let mods = flags.intersection(Self.relevantPhysicalModifiers)
            if mods != _activePhysicalModifiers && !mods.isEmpty {
                _activePhysicalModifiers = mods
                lastModifierChangedAt = timestamp
            }
            guard activePhysicalKeyCodes.remove(keyCode) != nil else { return }
            advanceActiveFenceEpochLocked(at: timestamp)
        }
    }

    /// Records physical modifier flags changes (`.flagsChanged`).
    /// Updates `activePhysicalModifiers` ONLY so bare modifier presses before global hotkeys
    /// (`⌃⌥Space`, `⌥K`) NEVER trigger a false yield or hard-kill the turn, while simultaneously
    /// letting command dispatch guard against injecting keys/clicks into physically held modifiers.
    @discardableResult
    public func recordObservedFlagsChanged(
        flags: CGEventFlags,
        isSyntheticEvent: Bool = false,
        isComposing: Bool = false,
        timestamp: CFAbsoluteTime = PhysicalInputMonitor.currentMonotonicTime()
    ) -> Bool {
        if isSyntheticEvent || isComposing { return false }
        lock.withLock {
            guard !_isTextComposing && !_isOwnMenuActive else { return }
            let previous = _activePhysicalModifiers
            let mods = flags.intersection(Self.relevantPhysicalModifiers)
            _activePhysicalModifiers = mods
            lastModifierChangedAt = timestamp
            if var fence = _activeFence {
                fence.activePhysicalModifiers = mods
                if !previous.isEmpty && mods.isEmpty {
                    fenceRevision &+= 1
                    fence.revision = fenceRevision
                    fence.latestMonotonic = max(fence.latestMonotonic, timestamp)
                    fence.pictureRequiredAfter = max(fence.pictureRequiredAfter, timestamp)
                    fence.resumeAfterMonotonic = max(
                        fence.resumeAfterMonotonic,
                        timestamp + quietPeriods.seconds(for: fence.scope)
                    )
                }
                _activeFence = fence
            }
        }
        return false
    }

    /// Called by `GlobalHotKeyManager` whenever a registered global hotkey (`⌃⌥Space`, `⌥K`) fires
    /// so its leading modifier flags are cleared and never misconstrued as a physical modifier hold.
    public func recordGlobalHotKeyTriggered() {
        lock.withLock {
            _activePhysicalModifiers = []
            if var fence = _activeFence {
                fence.activePhysicalModifiers = []
                _activeFence = fence
            }
        }
    }

    /// Ensures `fence` (e.g. a modifier-hold conflict fence) is registered as the canonical
    /// `_activeFence` so recovery loops and `satisfyFenceIfFresh` share a single authoritative fence.
    @discardableResult
    public func ensureActiveFence(from fence: PhysicalYieldFence, reason: String? = nil) -> PhysicalYieldFence {
        lock.withLock {
            if var existing = _activeFence {
                existing.scope = existing.scope.merged(with: fence.scope)
                existing.latestMonotonic = max(existing.latestMonotonic, fence.latestMonotonic)
                existing.pictureRequiredAfter = max(existing.pictureRequiredAfter, fence.pictureRequiredAfter)
                existing.resumeAfterMonotonic = max(existing.resumeAfterMonotonic, fence.resumeAfterMonotonic)
                existing.activePhysicalModifiers = _activePhysicalModifiers
                _activeFence = existing
                if conflictReason == nil, let reason, !reason.isEmpty {
                    conflictReason = reason
                }
                physicalTakeover = true
                return existing
            }
            fenceRevision &+= 1
            var adopted = fence
            adopted.revision = fenceRevision
            adopted.activePhysicalModifiers = _activePhysicalModifiers
            _activeFence = adopted
            if conflictReason == nil {
                if let reason, !reason.isEmpty {
                    conflictReason = reason
                } else if !adopted.activePhysicalModifiers.isEmpty {
                    conflictReason = "modifier_hold"
                } else {
                    conflictReason = "User input yield (scope=\(adopted.scope.rawValue))"
                }
            }
            physicalTakeover = true
            return adopted
        }
    }

    /// Records an explicit full-scope physical conflict (e.g. emergency interrupt or test conflict).
    public func recordPhysicalConflict(
        _ reason: String,
        scope: PhysicalInputScope = .click,
        timestamp: CFAbsoluteTime = PhysicalInputMonitor.currentMonotonicTime()
    ) {
        var yieldCallback: (@Sendable (PhysicalYieldFence) -> Void)?
        var emittedFence: PhysicalYieldFence?
        lock.lock()
        let fence = recordScopeYieldLocked(scope: scope, reason: reason, timestamp: timestamp)
        emittedFence = fence
        yieldCallback = onPhysicalYieldCallback
        lock.unlock()
        if let emittedFence {
            yieldCallback?(emittedFence)
        }
    }

    /// Evaluates whether executing `command` (planned from `pictureTime`) conflicts with any active
    /// physical yield fence, held physical modifier flags, or emergency Double-Escape stop.
    /// Strictly enforces `pictureTime > fence.pictureRequiredAfter` even when quiet period is `0ms`.
    public func activeConflict(
        for command: SkydiveAppEvent.Command,
        hasHeldMouseButton: Bool = false,
        pictureTime: CFAbsoluteTime? = nil,
        now: CFAbsoluteTime = PhysicalInputMonitor.currentMonotonicTime()
    ) -> YieldConflict? {
        let cmdScope = DesktopInput.commandInputScope(for: command, hasHeldMouseButton: hasHeldMouseButton)
        return activeConflict(forCommandScope: cmdScope, pictureTime: pictureTime, now: now)
    }

    /// Evaluates scoped conflict directly for a `DesktopInput.CommandInputScope`.
    public func activeConflict(
        forCommandScope cmdScope: DesktopInput.CommandInputScope,
        pictureTime: CFAbsoluteTime? = nil,
        now: CFAbsoluteTime = PhysicalInputMonitor.currentMonotonicTime()
    ) -> YieldConflict? {
        guard cmdScope != .passive && cmdScope != .drawing else { return nil }

        if escapeDetector.isTriggered {
            let t = now
            let emergencyFence = PhysicalYieldFence(
                revision: lock.withLock { fenceRevision },
                scope: .click,
                sinceMonotonic: t,
                latestMonotonic: t,
                resumeAfterMonotonic: t,
                pictureRequiredAfter: t,
                activePhysicalModifiers: []
            )
            return YieldConflict(
                fence: emergencyFence,
                reason: "用户双击 Esc 触发紧急中断",
                requiresFreshPicture: true
            )
        }

        return lock.withLock {
            reconcileLiveHardwareHoldsLocked(at: now)
            if let fence = _activeFence {
                if fence.scope.conflicts(with: cmdScope) {
                    let hasFreshPicture = pictureTime.map { $0 > fence.pictureRequiredAfter } ?? false
                    let quietElapsed = now >= fence.resumeAfterMonotonic
                    let blockedByPhysicalHold = !activePhysicalMouseButtons.isEmpty
                        || (fence.scope.conflicts(with: .keyboard) && (!_activePhysicalModifiers.isEmpty || !activePhysicalKeyCodes.isEmpty))
                    if !quietElapsed || !hasFreshPicture || blockedByPhysicalHold {
                        return YieldConflict(
                            fence: fence,
                            reason: conflictReason ?? "User input yield (scope=\(fence.scope.rawValue))",
                            requiresFreshPicture: !hasFreshPicture
                        )
                    }
                }
            }

            if !_activePhysicalModifiers.isEmpty && PhysicalInputScope.keyboard.conflicts(with: cmdScope) {
                let t = lastModifierChangedAt > 0 ? lastModifierChangedAt : now
                let modFence = PhysicalYieldFence(
                    revision: fenceRevision,
                    scope: .keyboard,
                    sinceMonotonic: t,
                    latestMonotonic: t,
                    resumeAfterMonotonic: t + quietPeriods.seconds(for: .keyboard),
                    pictureRequiredAfter: t,
                    activePhysicalModifiers: _activePhysicalModifiers
                )
                return YieldConflict(
                    fence: modFence,
                    reason: "Physical modifier key held by user",
                    requiresFreshPicture: pictureTime.map { $0 <= t } ?? true
                )
            }

            return nil
        }
    }

    /// Scoped helper for `VirtualInput.warpAndMoveCursor` (`isDragging == false`, `.pointer` command)
    /// and `VirtualInput.postMouseDrag` (`isDragging == true`, `.mouseButton` command).
    public func conflictsWithPointerMove(
        isDragging: Bool,
        pictureTime: CFAbsoluteTime? = nil,
        now: CFAbsoluteTime = PhysicalInputMonitor.currentMonotonicTime()
    ) -> Bool {
        let cmdScope: DesktopInput.CommandInputScope = isDragging ? .mouseButton : .pointer
        return activeConflict(forCommandScope: cmdScope, pictureTime: pictureTime, now: now) != nil
    }

    /// Returns `true` when the user is still physically holding a mouse button or (for keyboard/click
    /// scopes) a physical key or modifier key.
    public func hasActivePhysicalHolds(
        for scope: PhysicalInputScope,
        now: CFAbsoluteTime = PhysicalInputMonitor.currentMonotonicTime()
    ) -> Bool {
        lock.withLock {
            reconcileLiveHardwareHoldsLocked(at: now)
            if !activePhysicalMouseButtons.isEmpty { return true }
            if scope != .pointer && (!_activePhysicalModifiers.isEmpty || !activePhysicalKeyCodes.isEmpty) {
                return true
            }
            return false
        }
    }

    /// Attempts to clear the active `PhysicalYieldFence` (or an explicit `matching` fence when
    /// `_activeFence` was already cleared/synthesized) once quiet time has elapsed, no conflicting
    /// physical holds remain, AND a fresh screenshot has been captured with
    /// `pictureTime > fence.pictureRequiredAfter` (strict `>`).
    @discardableResult
    public func satisfyFenceIfFresh(
        pictureTime: CFAbsoluteTime,
        now: CFAbsoluteTime = PhysicalInputMonitor.currentMonotonicTime(),
        matching fallbackFence: PhysicalYieldFence? = nil
    ) -> PhysicalYieldFence? {
        lock.withLock {
            reconcileLiveHardwareHoldsLocked(at: now)
            guard let fence = _activeFence ?? fallbackFence else { return nil }
            guard now >= fence.resumeAfterMonotonic else { return nil }
            guard pictureTime > fence.pictureRequiredAfter else { return nil }
            if !activePhysicalMouseButtons.isEmpty { return nil }
            if fence.scope != .pointer && (!_activePhysicalModifiers.isEmpty || !activePhysicalKeyCodes.isEmpty) {
                return nil
            }

            if _activeFence != nil {
                _activeFence = nil
                conflictReason = nil
                physicalTakeover = false
                recentMoveSamples.removeAll()
                _accumulatedPhysicalMovePoints = 0.0
            }
            return fence
        }
    }

    public func clearProgrammaticWarps() {
        lock.withLock {
            recentProgrammaticWarps.removeAll()
            lastProgrammaticWarp = nil
            baselineCursorPoint = nil
            _programmaticWarpCount = 0
        }
    }

    public func reset(clearWarpHistory: Bool = false) {
        escapeDetector.reset()
        lock.withLock {
            conflictReason = nil
            physicalTakeover = false
            _activeFence = nil
            _activePhysicalModifiers = []
            lastModifierChangedAt = 0
            activePhysicalMouseButtons.removeAll()
            ownWindowDraggedMouseButtons.removeAll()
            activePhysicalKeyCodes.removeAll()
            recentMoveSamples.removeAll()
            _accumulatedPhysicalMovePoints = 0.0
            if clearWarpHistory {
                recentProgrammaticWarps.removeAll()
                lastProgrammaticWarp = nil
                baselineCursorPoint = nil
                _programmaticWarpCount = 0
            }
        }
    }

    public func isInterrupted() -> Bool {
        if escapeDetector.isTriggered { return true }
        return lock.withLock { conflictReason != nil || physicalTakeover || _activeFence != nil }
    }

    private func recordScopeYieldLocked(
        scope: PhysicalInputScope,
        reason: String,
        timestamp: CFAbsoluteTime
    ) -> PhysicalYieldFence {
        fenceRevision &+= 1
        let quietSeconds = quietPeriods.seconds(for: scope)
        let candidateResumeAfter = timestamp + quietSeconds
        let fence: PhysicalYieldFence
        if var existing = _activeFence {
            existing.revision = fenceRevision
            existing.scope = existing.scope.merged(with: scope)
            existing.latestMonotonic = max(existing.latestMonotonic, timestamp)
            existing.resumeAfterMonotonic = max(existing.resumeAfterMonotonic, candidateResumeAfter)
            existing.pictureRequiredAfter = max(existing.pictureRequiredAfter, timestamp)
            existing.activePhysicalModifiers = _activePhysicalModifiers
            fence = existing
        } else {
            fence = PhysicalYieldFence(
                revision: fenceRevision,
                scope: scope,
                sinceMonotonic: timestamp,
                latestMonotonic: timestamp,
                resumeAfterMonotonic: candidateResumeAfter,
                pictureRequiredAfter: timestamp,
                activePhysicalModifiers: _activePhysicalModifiers
            )
        }
        _activeFence = fence
        conflictReason = reason
        physicalTakeover = true
        return fence
    }

    private func advanceActiveFenceEpochLocked(at timestamp: CFAbsoluteTime) {
        guard var fence = _activeFence else { return }
        fenceRevision &+= 1
        fence.revision = fenceRevision
        fence.latestMonotonic = max(fence.latestMonotonic, timestamp)
        fence.pictureRequiredAfter = max(fence.pictureRequiredAfter, timestamp)
        fence.resumeAfterMonotonic = max(
            fence.resumeAfterMonotonic,
            timestamp + quietPeriods.seconds(for: fence.scope)
        )
        fence.activePhysicalModifiers = _activePhysicalModifiers
        _activeFence = fence
    }

    private func activeHardwareProbeLocked() -> HardwareHoldProbe? {
        if let hardwareHoldProbe { return hardwareHoldProbe }
        guard !SystemCursorVisibilityGuard.isXCTestEnvironment else { return nil }
        return .live
    }

    private func reconcileInitialHardwareModifiersLocked(at timestamp: CFAbsoluteTime) {
        guard let probe = activeHardwareProbeLocked() else { return }
        let liveMods = probe.initialModifierFlags().intersection(Self.relevantPhysicalModifiers)
        _activePhysicalModifiers = liveMods
        if !liveMods.isEmpty {
            lastModifierChangedAt = timestamp
        }
        for btn in Self.primaryMouseButtonsToSeed where probe.isMouseButtonDown(btn) {
            activePhysicalMouseButtons.insert(btn)
        }
    }

    private func reconcileLiveHardwareHoldsLocked(at timestamp: CFAbsoluteTime) {
        guard let probe = activeHardwareProbeLocked() else { return }
        var releasedAny = false
        if !activePhysicalMouseButtons.isEmpty {
            let beforeCount = activePhysicalMouseButtons.count
            activePhysicalMouseButtons = activePhysicalMouseButtons.filter { probe.isMouseButtonDown($0) }
            if activePhysicalMouseButtons.count != beforeCount {
                releasedAny = true
            }
        }
        if !activePhysicalKeyCodes.isEmpty {
            let beforeCount = activePhysicalKeyCodes.count
            activePhysicalKeyCodes = activePhysicalKeyCodes.filter { probe.isKeyDown($0) }
            if activePhysicalKeyCodes.count != beforeCount {
                releasedAny = true
            }
        }
        if !_activePhysicalModifiers.isEmpty {
            let liveMods = probe.modifierFlags().intersection(Self.relevantPhysicalModifiers)
            if liveMods.isEmpty {
                _activePhysicalModifiers = []
                releasedAny = true
            }
        }
        // When hardware reconciliation detects a held->released transition BEFORE the event tap
        // delivers mouseUp/keyUp/flagsChanged, advance the fence epoch right here so an early-
        // returning callback can never allow a pre-release screenshot to pass freshness.
        if releasedAny {
            advanceActiveFenceEpochLocked(at: timestamp)
        }
    }

    private func pruneExpiredMoveSamplesLocked(at timestamp: CFAbsoluteTime) {
        let cutoff = timestamp - pointerMoveWindowSeconds
        recentMoveSamples.removeAll { sample in
            sample.timestamp < cutoff || sample.timestamp > timestamp + 0.05
        }
    }

    private func matchesProgrammaticWarpEchoLocked(
        at point: CGPoint,
        stepDelta: CGFloat,
        timestamp: CFAbsoluteTime
    ) -> Bool {
        for record in recentProgrammaticWarps.reversed() {
            let age = timestamp - record.timestamp
            guard age >= -0.05 && age <= programmaticWarpWindowSeconds else { continue }
            let dist = hypot(point.x - record.point.x, point.y - record.point.y)
            // Exact landing on warp destination (with or without OS jump delta) is always a warp echo.
            if dist <= 1.0 {
                return true
            }
            // Zero-delta OS echo within tolerance of warp target.
            if !(stepDelta.isFinite && stepDelta > 0.01) && dist <= programmaticWarpTolerancePoints {
                return true
            }
            // Large synthetic jump delta landing near warp target (real physical travel from target
            // satisfies `dist ≈ stepDelta`, whereas a warp echo reports the full jump vector `stepDelta >> dist`).
            if stepDelta.isFinite && dist <= programmaticWarpTolerancePoints && (stepDelta - dist) > 2.0 {
                return true
            }
        }
        return false
    }

    private func matchesRecentProgrammaticWarpLocked(at point: CGPoint, timestamp: CFAbsoluteTime) -> Bool {
        for record in recentProgrammaticWarps.reversed() {
            let age = timestamp - record.timestamp
            guard age >= -0.05 && age <= programmaticWarpWindowSeconds else { continue }
            let dist = hypot(point.x - record.point.x, point.y - record.point.y)
            if dist <= programmaticWarpTolerancePoints {
                return true
            }
        }
        return false
    }
}
