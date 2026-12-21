import AppKit
import CoreGraphics
import Foundation

/// Minimal window geometry snapshot retained for untouched capture boundary compatibility.
public struct WindowSnapshot: Equatable, Sendable {
    public let windowID: CGWindowID?
    public let pid: pid_t?
    public let frame: CGRect?

    public init(windowID: CGWindowID? = nil, pid: pid_t? = nil, frame: CGRect? = nil) {
        self.windowID = windowID
        self.pid = pid
        self.frame = frame
    }
}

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

/// Compatibility shim for untouched `DesktopActions` calls (zero overhead).
public enum TrackedMouseButton: String, Sendable {
    case left, right, middle
    public static func from(name: String) -> TrackedMouseButton {
        switch name.lowercased() {
        case "right": return .right
        case "middle": return .middle
        default: return .left
        }
    }
}

public final class L2InputTracker: @unchecked Sendable {
    public static let shared = L2InputTracker()
    public init() {}
    public func beginL2Commit() {}
    public func endL2Commit() {}
    public func recordModifiersDown(_ flags: CGEventFlags) {}
    public func recordModifiersUp(_ flags: CGEventFlags) {}
    public func recordMouseDown(_ button: TrackedMouseButton, at point: CGPoint) {}
    public func recordMouseUp(_ button: TrackedMouseButton) {}
    public func updateMousePosition(_ point: CGPoint, for button: TrackedMouseButton) {}
    public func recordKeyDown(_ keyCode: CGKeyCode) {}
    public func recordKeyUp(_ keyCode: CGKeyCode) {}
    @discardableResult public func releaseAllHeldInputsAtomically() -> Int { 0 }
}

/// Pure-geometry macOS Dock guard (~0.01ms, zero AX/CGWindowList ceremony) + double-Esc detector.
public final class ActionGate: @unchecked Sendable {
    public static let shared = ActionGate()

    public let escapeDetector = DoubleEscapeDetector()
    public let inputTracker = L2InputTracker.shared
    public var currentGeneration: UInt64 { 0 }

    public init() {}

    public func resetEmergencyStop() { escapeDetector.reset() }

    public static func captureActiveWindowSnapshot(pid: pid_t? = nil) -> WindowSnapshot? {
        _ = pid
        return nil
    }

    public struct ScreenMetrics: Equatable, Sendable {
        public let frame: CGRect
        public let visibleFrame: CGRect
        public init(frame: CGRect, visibleFrame: CGRect) {
            self.frame = frame
            self.visibleFrame = visibleFrame
        }
    }

    public static func targetsSystemChrome(_ query: String) -> Bool {
        let q = query.lowercased()
        let keywords = [
            "dock", "程序坞", "desktop", "桌面", "menu bar", "menubar", "菜单栏",
            "status bar", "状态栏", "control center", "控制中心", "spotlight",
            "apple menu", "notification center", "通知中心"
        ]
        return keywords.contains { q.contains($0) }
    }

    public static func appKitRectToCG(_ rect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryScreenHeight - rect.maxY, width: rect.width, height: rect.height)
    }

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

        guard screenPoint.x >= screenCG.minX, screenPoint.x <= screenCG.maxX,
              screenPoint.y >= screenCG.minY, screenPoint.y <= screenCG.maxY else {
            return false
        }
        let threshold: CGFloat = 2.0
        if (visibleCG.minY - screenCG.minY) >= threshold && screenPoint.y < visibleCG.minY { return false }
        if (screenCG.maxY - visibleCG.maxY) >= threshold && screenPoint.y >= visibleCG.maxY { return true }
        if (visibleCG.minX - screenCG.minX) >= threshold && screenPoint.x < visibleCG.minX { return true }
        if (screenCG.maxX - visibleCG.maxX) >= threshold && screenPoint.x >= visibleCG.maxX { return true }
        return false
    }

    public static func isPointInSystemDock(_ screenPoint: CGPoint, screens: [ScreenMetrics]) -> Bool {
        guard !screens.isEmpty else { return false }
        let primary = screens.first(where: { $0.frame.origin == .zero }) ?? screens[0]
        let primaryHeight = primary.frame.height
        for s in screens {
            let cg = appKitRectToCG(s.frame, primaryScreenHeight: primaryHeight)
            if screenPoint.x >= cg.minX, screenPoint.x <= cg.maxX,
               screenPoint.y >= cg.minY, screenPoint.y <= cg.maxY {
                return isPointInSystemDock(screenPoint, screenFrame: s.frame, visibleFrame: s.visibleFrame, primaryScreenHeight: primaryHeight)
            }
        }
        return false
    }

    public static func isPointInLiveSystemDock(_ screenPoint: CGPoint) -> Bool {
        let metrics: [ScreenMetrics] = DesktopActions.runOnMainSync {
            NSScreen.screens.map { ScreenMetrics(frame: $0.frame, visibleFrame: $0.visibleFrame) }
        }
        return isPointInSystemDock(screenPoint, screens: metrics)
    }
}
