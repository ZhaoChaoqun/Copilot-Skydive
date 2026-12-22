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

/// Monitors physical user input interrupts (double-Escape emergency brake and user pointer/keyboard conflicts).
public final class PhysicalInputMonitor: @unchecked Sendable {
    public static let shared = PhysicalInputMonitor()

    public let escapeDetector: DoubleEscapeDetector
    private let lock = NSLock()
    private var conflictReason: String?

    public init(escapeDetector: DoubleEscapeDetector = DoubleEscapeDetector()) {
        self.escapeDetector = escapeDetector
    }

    public var currentConflictReason: String? {
        lock.withLock { conflictReason }
    }

    public func recordPhysicalConflict(_ reason: String) {
        lock.withLock { conflictReason = reason }
    }

    public func reset() {
        escapeDetector.reset()
        lock.withLock { conflictReason = nil }
    }

    public func isInterrupted() -> Bool {
        if escapeDetector.isTriggered { return true }
        return lock.withLock { conflictReason != nil }
    }
}

/// Compatibility guard checking global double-Escape emergency brake while the agent is acting.
public final class InterruptGuard: @unchecked Sendable {
    public static let defaultMovementThreshold: CGFloat = 28.0

    private let lock = NSLock()
    private let escapeDetector: DoubleEscapeDetector?
    private var _interruptReason: String?

    public init(
        threshold: CGFloat = InterruptGuard.defaultMovementThreshold,
        escapeDetector: DoubleEscapeDetector? = PhysicalInputMonitor.shared.escapeDetector,
        cursorProvider: (@Sendable () -> CGPoint)? = nil
    ) {
        _ = threshold
        _ = cursorProvider
        self.escapeDetector = escapeDetector
    }

    public var interruptReason: String? {
        lock.withLock { _interruptReason }
    }

    public func settle(at point: CGPoint? = nil) {
        _ = point
    }

    public func checkInterrupted() -> Bool {
        if let esc = escapeDetector, esc.isTriggered {
            lock.withLock {
                _interruptReason = "用户双击 Esc 触发紧急刹车"
            }
            return true
        }
        return false
    }
}
