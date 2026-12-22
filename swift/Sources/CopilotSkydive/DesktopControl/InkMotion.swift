import CoreGraphics
import Foundation

/// Ink tool & motion playback primitives aligned with original ChatGPT Skydive (`InkMotion`).
public typealias InkTool = SkydiveAppEvent.Ink.Tool
public typealias InkCommand = SkydiveAppEvent.Ink

public enum InkPlayback {
    public static let minSpeed: Double = 1.0
    public static let maxSpeed: Double = 10_000.0
    public static let defaultSpeed: Double = 800.0

    /// Validates an `@SPEED` suffix (`@1..@10000` pt/s).
    public static func validateSpeed(_ speed: Double?) throws -> Double {
        guard let speed else { return defaultSpeed }
        guard speed.isFinite, speed >= minSpeed, speed <= maxSpeed else {
            throw DesktopControlError.invalidInkSpeed
        }
        return speed
    }

    /// Interpolates waypoints along a stroke segment at `speed` (points per second).
    public static func interpolateSegment(
        from start: CGPoint,
        to end: CGPoint,
        speed: Double,
        frameRateHz: Double = 60.0
    ) -> (waypoints: [CGPoint], durationSeconds: Double) {
        let distance = hypot(Double(end.x - start.x), Double(end.y - start.y))
        if distance < 0.5 {
            return ([end], 0.0)
        }
        let clampedSpeed = min(max(speed, minSpeed), maxSpeed)
        let duration = min(3.0, distance / clampedSpeed)
        let steps = max(1, Int((duration * frameRateHz).rounded()))
        var pts: [CGPoint] = []
        pts.reserveCapacity(steps)
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            pts.append(CGPoint(
                x: start.x + (end.x - start.x) * t,
                y: start.y + (end.y - start.y) * t
            ))
        }
        return (pts, duration)
    }
}
