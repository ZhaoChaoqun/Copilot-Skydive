import CoreGraphics
import Foundation

/// Action categorization aligned with original ChatGPT Skydive (`DesktopActionKind` / `DesktopAction`).
public enum DesktopActionKind: String, CaseIterable, Codable, Hashable, Sendable {
    case pointerMove
    case pointerClick
    case pointerDrag
    case pointerScroll
    case pointerAngle
    case keyPress
    case inputHold
    case inputRelease
    case literalText
    case symbolicHotkey
    case timingSleep
    case timingWait
    case reviewConfirm
    case reviewConfirmCancel
    case accessibilityInspect
    case annotationDraw
    case annotationClear
    case canvasManage
    case inkGesture
    case taskManage
    case sessionControl
}

public struct DesktopAction: Equatable, Sendable {
    public let kind: DesktopActionKind
    public let command: SkydiveAppEvent.Command

    public init(kind: DesktopActionKind, command: SkydiveAppEvent.Command) {
        self.kind = kind
        self.command = command
    }
}

/// Pure timed interpolation plan computed for pointer moves (`CursorMovementPlan`).
public struct CursorMovementPlan: Equatable, Sendable {
    public let isImmediate: Bool
    public let durationSeconds: Double
    public let steps: Int
    public let stepDelayUs: UInt32

    public static let defaultDragStepCount: Int = 8
    public static let defaultDragStepDelayUs: UInt32 = 6_000

    public init(isImmediate: Bool, durationSeconds: Double, steps: Int, stepDelayUs: UInt32) {
        self.isImmediate = isImmediate
        self.durationSeconds = durationSeconds
        self.steps = steps
        self.stepDelayUs = stepDelayUs
    }

    /// Computes step count and timing cadence for a pointer move over `distance` desktop points.
    public static func plan(
        distance: Double,
        isDragging: Bool,
        explicitSpeedPtPerSec: Double?,
        preset: CursorSpeedPreset
    ) -> CursorMovementPlan {
        let safeDistance = max(0.0, distance.isFinite ? distance : 0.0)

        // 1. Explicit `SPEED` override (positive finite >= 1.0 pt/s)
        if let speed = explicitSpeedPtPerSec, speed.isFinite, speed >= 1.0 {
            if !isDragging && speed > CursorSpeedPreset.immediateSpeedThresholdPtPerSec {
                return CursorMovementPlan(isImmediate: true, durationSeconds: 0.0, steps: 1, stepDelayUs: 0)
            }
            if safeDistance < 0.5 {
                return CursorMovementPlan(isImmediate: true, durationSeconds: 0.0, steps: 1, stepDelayUs: 0)
            }
            let rawDuration = safeDistance / speed
            let duration = min(
                CursorSpeedPreset.maxExplicitDurationSeconds,
                max(CursorSpeedPreset.minExplicitDurationSeconds, rawDuration)
            )
            let steps = max(2, min(480, Int((duration * 60.0).rounded())))
            let stepDelayUs = UInt32(((duration / Double(steps)) * 1_000_000.0).rounded())
            return CursorMovementPlan(isImmediate: false, durationSeconds: duration, steps: steps, stepDelayUs: stepDelayUs)
        }

        // 2. Preset behavior when `SPEED` is omitted
        guard let rate = preset.calibratedRatePtPerSec else {
            // `.fast`: unheld moves snap in 0ms; held drags use crisp 8-step ~48ms interpolation for macOS reliability.
            if !isDragging {
                return CursorMovementPlan(isImmediate: true, durationSeconds: 0.0, steps: 1, stepDelayUs: 0)
            }
            let steps = defaultDragStepCount
            let delayUs = defaultDragStepDelayUs
            let duration = Double(steps) * Double(delayUs) / 1_000_000.0
            return CursorMovementPlan(isImmediate: false, durationSeconds: duration, steps: steps, stepDelayUs: delayUs)
        }

        if safeDistance < 0.5 {
            return CursorMovementPlan(isImmediate: true, durationSeconds: 0.0, steps: 1, stepDelayUs: 0)
        }

        let cal = CursorSpeedPreset.logCalibrationDistancePt
        let rawDuration = (cal / rate) * log2(1.0 + safeDistance / cal)
        let duration = min(
            CursorSpeedPreset.maxPresetDurationSeconds,
            max(CursorSpeedPreset.minPresetDurationSeconds, rawDuration)
        )
        let steps = max(2, min(480, Int((duration * 60.0).rounded())))
        let stepDelayUs = UInt32(((duration / Double(steps)) * 1_000_000.0).rounded())
        return CursorMovementPlan(isImmediate: false, durationSeconds: duration, steps: steps, stepDelayUs: stepDelayUs)
    }
}

/// Pointer motion timing & logarithmic calibration aligned with Skydive (`PointerAccelerationProfile`):
/// - `fast` (default): 0ms instant jump for unheld moves; crisp 8-step ~48ms interpolation when dragging.
/// - `balanced`: 1200 pt/s calibrated at 600 desktop points (`(600 / rate) * log2(1 + distance / 600)`).
/// - `deliberate`: 650 pt/s calibrated at 600 desktop points.
/// - Explicit `SPEED >= 1` pt/s: linear 60Hz interpolation (`distance / speed`), or instant snap if unheld & `> 6000 pt/s`.
public struct PointerAccelerationProfile: Equatable, Sendable {
    /// Reference distance (desktop points) at which presets match their nominal pt/s speed.
    public static let calibrationDistancePoints: Double = CursorSpeedPreset.logCalibrationDistancePt
    /// Minimum move distance (desktop points) below which interpolation collapses to instant snap.
    public static let instantSnapThresholdPoints: Double = 0.5
    /// Target pointer interpolation cadence (Hz).
    public static let interpolationHz: Double = 60.0
    /// Safety cap on single-move interpolation duration (seconds).
    public static let maxDurationSeconds: Double = CursorSpeedPreset.maxExplicitDurationSeconds
    /// Maximum single-step Euclidean distance allowed before rejecting as `.mouseMoveTooLarge`.
    public static let maxMoveDistancePoints: Double = 20_000.0

    public let defaultPreset: SkydiveAppEvent.CursorSpeedPreset

    public init(defaultPreset: SkydiveAppEvent.CursorSpeedPreset = .fast) {
        self.defaultPreset = defaultPreset
    }

    /// Computes total motion duration (seconds) for moving `distancePoints` with `requestedSpeed`.
    public func durationSeconds(
        distancePoints: Double,
        requestedSpeed: SkydiveAppEvent.MoveSpeed?,
        isDragging: Bool = false
    ) throws -> Double {
        guard distancePoints.isFinite, distancePoints >= 0.0 else {
            throw DesktopControlError.invalidMoveCoordinates
        }
        guard distancePoints <= Self.maxMoveDistancePoints else {
            throw DesktopControlError.mouseMoveTooLarge
        }

        let explicitSpeed: Double?
        let preset: CursorSpeedPreset
        switch requestedSpeed {
        case .pointsPerSecond(let speed):
            guard speed.isFinite, speed >= 1.0 else {
                throw DesktopControlError.invalidMoveSpeed
            }
            explicitSpeed = speed
            preset = defaultPreset
        case .preset(let p):
            explicitSpeed = nil
            preset = p
        case nil:
            explicitSpeed = nil
            preset = defaultPreset
        }

        let plan = CursorMovementPlan.plan(
            distance: distancePoints,
            isDragging: isDragging,
            explicitSpeedPtPerSec: explicitSpeed,
            preset: preset
        )
        return plan.durationSeconds
    }

    /// Generates smooth waypoints from `start` to `end` for the computed duration.
    /// Uses ease-in-out cubic for preset moves and constant-velocity linear interpolation for explicit `SPEED`.
    public func planWaypoints(
        from start: CGPoint,
        to end: CGPoint,
        requestedSpeed: SkydiveAppEvent.MoveSpeed?,
        isDragging: Bool = false
    ) throws -> (waypoints: [CGPoint], stepDelaySeconds: Double, durationSeconds: Double) {
        let dx = Double(end.x - start.x)
        let dy = Double(end.y - start.y)
        let dist = hypot(dx, dy)
        guard dist.isFinite, dist >= 0.0 else {
            throw DesktopControlError.invalidMoveCoordinates
        }
        guard dist <= Self.maxMoveDistancePoints else {
            throw DesktopControlError.mouseMoveTooLarge
        }

        let explicitSpeed: Double?
        let preset: CursorSpeedPreset
        let isLinear: Bool
        switch requestedSpeed {
        case .pointsPerSecond(let speed):
            guard speed.isFinite, speed >= 1.0 else {
                throw DesktopControlError.invalidMoveSpeed
            }
            explicitSpeed = speed
            preset = defaultPreset
            isLinear = true
        case .preset(let p):
            explicitSpeed = nil
            preset = p
            isLinear = isDragging && p == .fast
        case nil:
            explicitSpeed = nil
            preset = defaultPreset
            isLinear = isDragging && defaultPreset == .fast
        }

        let movePlan = CursorMovementPlan.plan(
            distance: dist,
            isDragging: isDragging,
            explicitSpeedPtPerSec: explicitSpeed,
            preset: preset
        )

        guard !movePlan.isImmediate && movePlan.steps > 1 else {
            return ([end], 0.0, 0.0)
        }

        let steps = movePlan.steps
        let stepDelay = Double(movePlan.stepDelayUs) / 1_000_000.0
        var points: [CGPoint] = []
        points.reserveCapacity(steps)

        for i in 1...steps {
            let u = Double(i) / Double(steps)
            let t: Double
            if isLinear {
                t = u
            } else {
                // Smooth cubic ease-in-out for natural preset pointer motion
                t = u < 0.5
                    ? 4.0 * u * u * u
                    : 1.0 - pow(-2.0 * u + 2.0, 3.0) / 2.0
            }
            points.append(CGPoint(
                x: start.x + CGFloat(dx * t),
                y: start.y + CGFloat(dy * t)
            ))
        }
        return (points, stepDelay, movePlan.durationSeconds)
    }
}

/// High-level pointer movement controller translating `PointerAccelerationProfile` plans into
/// `.mouseMoved` or `.leftMouseDragged`/`.rightMouseDragged`/`.otherMouseDragged` events.
public final class PointerController: @unchecked Sendable {
    public var profile: PointerAccelerationProfile

    public init(profile: PointerAccelerationProfile = PointerAccelerationProfile()) {
        self.profile = profile
    }

    public func computeDistance(from a: CGPoint, to b: CGPoint) -> Double {
        hypot(Double(b.x - a.x), Double(b.y - a.y))
    }

    /// Executes a planned pointer move from `start` to `end`, invoking `emitStep` for each waypoint
    /// and sleeping `stepDelaySeconds` between steps (aborts early if `shouldCancel()` returns true).
    @discardableResult
    public func executeMove(
        from start: CGPoint,
        to end: CGPoint,
        requestedSpeed: SkydiveAppEvent.MoveSpeed?,
        isDragging: Bool = false,
        sleepEnabled: Bool = true,
        shouldCancel: () -> Bool = { false },
        emitStep: (CGPoint) -> Void
    ) throws -> (waypointsCount: Int, durationSeconds: Double, cancelled: Bool) {
        let plan = try profile.planWaypoints(
            from: start,
            to: end,
            requestedSpeed: requestedSpeed,
            isDragging: isDragging
        )
        let delayUs = UInt32(max(0.0, plan.stepDelaySeconds * 1_000_000.0))

        for (idx, pt) in plan.waypoints.enumerated() {
            if shouldCancel() {
                return (idx, plan.durationSeconds, true)
            }
            emitStep(pt)
            if sleepEnabled && delayUs > 0 && idx < plan.waypoints.count - 1 {
                usleep(delayUs)
            }
        }
        return (plan.waypoints.count, plan.durationSeconds, false)
    }
}
