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

/// Thread-safe registry of Copilot Skydive's own interactive auxiliary window numbers
/// (`ComposerPanel`, `InkCloseHoverController`, `NarrationCapsulePanel`, floating canvases,
/// glass platters, auxiliary windows, and future `ConfirmReviewHUD`).
///
/// Checked by `PhysicalInputMonitor` and `AgentCursorPanelController` so clicking or moving
/// over our own auxiliary UI never triggers a false physical takeover that kills an active turn.
public final class SkydiveOwnWindowRegistry: @unchecked Sendable {
    public static let shared = SkydiveOwnWindowRegistry()

    private let lock = NSLock()
    private var standaloneWindowNumbers: Set<Int> = []
    private var windowNumbersByOwner: [ObjectIdentifier: Set<Int>] = [:]
    private var cachedAllWindowNumbers: Set<Int> = []

    public init() {}

    public func register(windowNumber: Int) {
        guard windowNumber > 0 else { return }
        lock.withLock {
            if standaloneWindowNumbers.insert(windowNumber).inserted {
                cachedAllWindowNumbers.insert(windowNumber)
            }
        }
    }

    public func unregister(windowNumber: Int) {
        guard windowNumber > 0 else { return }
        lock.withLock {
            var changed = standaloneWindowNumbers.remove(windowNumber) != nil
            for key in Array(windowNumbersByOwner.keys) {
                if windowNumbersByOwner[key]?.remove(windowNumber) != nil {
                    changed = true
                    if windowNumbersByOwner[key]?.isEmpty == true {
                        windowNumbersByOwner.removeValue(forKey: key)
                    }
                }
            }
            if changed {
                rebuildCacheLocked()
            }
        }
    }

    /// Atomically replaces the registered window numbers for `owner`.
    /// Passing an empty set unregisters all window numbers previously owned by `owner`.
    public func setWindowNumbers(_ numbers: Set<Int>, for owner: ObjectIdentifier) {
        let valid = Set(numbers.filter { $0 > 0 })
        lock.withLock {
            let previous = windowNumbersByOwner[owner] ?? []
            guard previous != valid else { return }
            if valid.isEmpty {
                windowNumbersByOwner.removeValue(forKey: owner)
            } else {
                windowNumbersByOwner[owner] = valid
            }
            rebuildCacheLocked()
        }
    }

    public func unregisterAll(for owner: ObjectIdentifier) {
        setWindowNumbers([], for: owner)
    }

    public func contains(windowNumber: Int) -> Bool {
        guard windowNumber > 0 else { return false }
        return lock.withLock { cachedAllWindowNumbers.contains(windowNumber) }
    }

    public var registeredWindowNumbers: Set<Int> {
        lock.withLock { cachedAllWindowNumbers }
    }

    public func reset() {
        lock.withLock {
            standaloneWindowNumbers.removeAll()
            windowNumbersByOwner.removeAll()
            cachedAllWindowNumbers.removeAll()
        }
    }

    private func rebuildCacheLocked() {
        var merged = standaloneWindowNumbers
        for set in windowNumbersByOwner.values {
            merged.formUnion(set)
        }
        cachedAllWindowNumbers = merged
    }
}

/// Monitors physical user input interrupts (double-Escape emergency brake, physical mouse takeover,
/// and programmatic warp filtering so agent/restore warps are never mistaken for user input).
public final class PhysicalInputMonitor: @unchecked Sendable {
    public static let shared = PhysicalInputMonitor()

    /// Grace window (seconds) during which OS-coalesced mouse moves near a recent programmatic
    /// warp coordinate are treated as our own movement rather than physical user takeover.
    public static let defaultProgrammaticWarpWindowSeconds: CFAbsoluteTime = 0.25
    /// Spatial tolerance (desktop points) around a recorded programmatic warp coordinate.
    public static let defaultProgrammaticWarpTolerancePoints: CGFloat = 8.0
    /// Minimum displacement (desktop points) from the last programmatic/baseline point before
    /// a non-synthetic mouse move is treated as intentional physical user takeover.
    public static let defaultPhysicalMoveDeadbandPoints: CGFloat = 12.0

    public struct ProgrammaticWarpRecord: Equatable, Sendable {
        public let point: CGPoint
        public let timestamp: CFAbsoluteTime

        public init(point: CGPoint, timestamp: CFAbsoluteTime) {
            self.point = point
            self.timestamp = timestamp
        }
    }

    public let escapeDetector: DoubleEscapeDetector
    public let ownWindowRegistry: SkydiveOwnWindowRegistry
    private let programmaticWarpWindowSeconds: CFAbsoluteTime
    private let programmaticWarpTolerancePoints: CGFloat
    private let physicalMoveDeadbandPoints: CGFloat
    private let lock = NSLock()
    private var conflictReason: String?
    private var physicalTakeover: Bool = false
    private var recentProgrammaticWarps: [ProgrammaticWarpRecord] = []
    private var lastProgrammaticWarp: ProgrammaticWarpRecord?
    private var baselineCursorPoint: CGPoint?
    private var _accumulatedPhysicalMovePoints: CGFloat = 0.0
    private var _programmaticWarpCount: Int = 0
    private var onPhysicalTakeoverCallback: (@Sendable () -> Void)?

    public init(
        escapeDetector: DoubleEscapeDetector = DoubleEscapeDetector(),
        ownWindowRegistry: SkydiveOwnWindowRegistry = .shared,
        programmaticWarpWindowSeconds: CFAbsoluteTime = PhysicalInputMonitor.defaultProgrammaticWarpWindowSeconds,
        programmaticWarpTolerancePoints: CGFloat = PhysicalInputMonitor.defaultProgrammaticWarpTolerancePoints,
        physicalMoveDeadbandPoints: CGFloat = PhysicalInputMonitor.defaultPhysicalMoveDeadbandPoints
    ) {
        self.escapeDetector = escapeDetector
        self.ownWindowRegistry = ownWindowRegistry
        self.programmaticWarpWindowSeconds = max(0.01, programmaticWarpWindowSeconds)
        self.programmaticWarpTolerancePoints = max(0.0, programmaticWarpTolerancePoints)
        self.physicalMoveDeadbandPoints = max(0.0, physicalMoveDeadbandPoints)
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

    /// Cumulative physical mouse movement distance (desktop points) accumulated across non-synthetic
    /// relative-delta frames since the last `reset()`. Never cleared by `recordProgrammaticWarp(to:)`.
    public var accumulatedPhysicalMovePoints: CGFloat {
        lock.withLock { _accumulatedPhysicalMovePoints }
    }

    /// True when the active session was interrupted by physical user input (mouse takeover,
    /// keyboard conflict, or double-Escape emergency stop).
    public var isPhysicalTakeover: Bool {
        if escapeDetector.isTriggered { return true }
        return lock.withLock { physicalTakeover || conflictReason != nil }
    }

    public func setOnPhysicalTakeover(_ callback: (@Sendable () -> Void)?) {
        lock.withLock { onPhysicalTakeoverCallback = callback }
    }

    /// Records the user's pre-takeover cursor point as the initial movement deadband baseline
    /// without counting as a programmatic hardware warp.
    public func setBaselineCursorPoint(_ point: CGPoint?) {
        lock.withLock { baselineCursorPoint = point }
    }

    /// Records a programmatic hardware cursor warp (agent move/drag or turn-end restore warp)
    /// so any OS-coalesced mouse move notification matching `point` is ignored rather than
    /// triggering a false physical-takeover interrupt.
    public func recordProgrammaticWarp(
        to point: CGPoint,
        timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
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
        timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent(),
        isSyntheticEvent: Bool = false
    ) -> Bool {
        if isSyntheticEvent { return true }
        return lock.withLock {
            matchesRecentProgrammaticWarpLocked(at: point, timestamp: timestamp)
        }
    }

    /// Evaluates an observed OS mouse move or click event while the agent cursor is active.
    ///
    /// - Non-synthetic events with non-zero hardware movement deltas (`deltaX`, `deltaY`) accumulate
    ///   travel into `accumulatedPhysicalMovePoints` across frames (never reset by interleaved
    ///   `recordProgrammaticWarp` calls) and trigger takeover once cumulative travel reaches
    ///   `physicalMoveDeadbandPoints`.
    /// - Zero-delta coordinate events suppress OS warp echoes via `recentProgrammaticWarps` and
    ///   evaluate displacement against `baselineCursorPoint`.
    /// - Synthetic `VirtualInput` events (`isSyntheticEvent == true`) and events targeting a registered
    ///   own-app auxiliary window (`ownWindowRegistry.contains(windowNumber:)`) are always ignored.
    @discardableResult
    public func recordObservedMouseEvent(
        at point: CGPoint,
        isMouseButtonDown: Bool = false,
        timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent(),
        isSyntheticEvent: Bool = false,
        deltaX: CGFloat = 0.0,
        deltaY: CGFloat = 0.0,
        targetWindowNumber: Int? = nil
    ) -> Bool {
        if isSyntheticEvent { return false }
        if let windowNumber = targetWindowNumber, ownWindowRegistry.contains(windowNumber: windowNumber) {
            return false
        }
        var callback: (@Sendable () -> Void)?
        lock.lock()
        if !isMouseButtonDown {
            let stepDelta = hypot(deltaX, deltaY)
            if stepDelta.isFinite && stepDelta > 0.01 {
                _accumulatedPhysicalMovePoints += stepDelta
                if _accumulatedPhysicalMovePoints < physicalMoveDeadbandPoints {
                    lock.unlock()
                    return false
                }
            } else {
                if matchesRecentProgrammaticWarpLocked(at: point, timestamp: timestamp) {
                    lock.unlock()
                    return false
                }
                if let baseline = baselineCursorPoint {
                    let dist = hypot(point.x - baseline.x, point.y - baseline.y)
                    if dist < physicalMoveDeadbandPoints {
                        lock.unlock()
                        return false
                    }
                }
            }
        }
        conflictReason = isMouseButtonDown ? "用户点击鼠标接管控制" : "用户移动鼠标接管控制"
        physicalTakeover = true
        callback = onPhysicalTakeoverCallback
        lock.unlock()
        callback?()
        return true
    }

    public func recordPhysicalConflict(_ reason: String) {
        lock.withLock {
            conflictReason = reason
            physicalTakeover = true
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
        return lock.withLock { conflictReason != nil || physicalTakeover }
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
