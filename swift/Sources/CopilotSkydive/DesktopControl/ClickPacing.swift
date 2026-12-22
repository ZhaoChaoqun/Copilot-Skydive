import AppKit
import CoreGraphics
import Foundation

/// Tunable click timing cadence aligned with original ChatGPT Skydive (`ClickPacing`).
/// Keeps single-click fixed sleep overhead snappy (~36ms) while preserving macOS/Electron double-click recognition.
public struct ClickPacing: Equatable, Sendable {
    public let preClickSettleUs: UInt32
    public let mouseDownHoldUs: UInt32
    public let interClickDelayUs: UInt32
    public let postClickSettleUs: UInt32

    public init(
        preClickSettleUs: UInt32,
        mouseDownHoldUs: UInt32,
        interClickDelayUs: UInt32,
        postClickSettleUs: UInt32
    ) {
        self.preClickSettleUs = preClickSettleUs
        self.mouseDownHoldUs = mouseDownHoldUs
        self.interClickDelayUs = interClickDelayUs
        self.postClickSettleUs = postClickSettleUs
    }

    /// Snappy default cadence tuned for macOS & Electron reliability (~36ms single click, ~68ms double click).
    public static let fast = ClickPacing(
        preClickSettleUs: 10_000,
        mouseDownHoldUs: 14_000,
        interClickDelayUs: 18_000,
        postClickSettleUs: 12_000
    )

    /// Fixed sleep overhead for a single click (`pre + downHold + post`) in microseconds.
    public var singleClickOverheadUs: UInt32 {
        preClickSettleUs + mouseDownHoldUs + postClickSettleUs
    }

    /// Fixed sleep overhead for a double click (`pre + downHold + inter + downHold + post`) in microseconds.
    public var doubleClickOverheadUs: UInt32 {
        preClickSettleUs + mouseDownHoldUs + interClickDelayUs + mouseDownHoldUs + postClickSettleUs
    }
}

/// Thread-safe native macOS multi-click sequence tracker so consecutive zero-coord `click` commands for the same
/// button within `NSEvent.doubleClickInterval` and 4pt naturally emit `mouseEventClickState` 1 -> 2 -> 3.
public final class ClickStateTracker: @unchecked Sendable {
    public static let shared = ClickStateTracker()
    public static let maxDistancePt: CGFloat = 4.0
    public static let fallbackDoubleClickInterval: TimeInterval = 0.5

    private let lock = NSLock()
    private var lastButton: SkydiveAppEvent.MouseButton?
    private var lastPoint: CGPoint?
    private var lastTime: CFAbsoluteTime?
    private var lastClickState: Int = 0

    public init() {}

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        lastButton = nil
        lastPoint = nil
        lastTime = nil
        lastClickState = 0
    }

    /// Resolves and records the next native `mouseEventClickState` (1, 2, or 3) for `button` at `point`.
    public func nextClickState(
        button: SkydiveAppEvent.MouseButton,
        at point: CGPoint,
        now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent(),
        doubleClickInterval: TimeInterval? = nil
    ) -> Int {
        let interval: TimeInterval = {
            if let explicit = doubleClickInterval, explicit > 0 { return explicit }
            let sys = NSEvent.doubleClickInterval
            return sys > 0.05 ? sys : Self.fallbackDoubleClickInterval
        }()

        lock.lock()
        defer { lock.unlock() }

        let nextState: Int
        if let prevBtn = lastButton,
           let prevPt = lastPoint,
           let prevTime = lastTime,
           prevBtn == button,
           (now - prevTime) >= 0,
           (now - prevTime) <= interval,
           hypot(point.x - prevPt.x, point.y - prevPt.y) <= Self.maxDistancePt {
            nextState = lastClickState < 3 ? (lastClickState + 1) : 1
        } else {
            nextState = 1
        }

        lastButton = button
        lastPoint = point
        lastTime = now
        lastClickState = nextState
        return nextState
    }
}
