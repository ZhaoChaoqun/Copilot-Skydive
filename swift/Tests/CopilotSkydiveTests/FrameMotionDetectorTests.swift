import Foundation
import XCTest
@testable import CopilotSkydive

private final class SettleClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval

    init(_ start: TimeInterval = 1_000.0) {
        self.current = start
    }

    var now: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by delta: TimeInterval) {
        lock.lock()
        current += delta
        lock.unlock()
    }
}

private actor SettleSampleIndex {
    private var value: Int = 0
    func next() -> Int {
        let cur = value
        value += 1
        return cur
    }
}

final class FrameMotionDetectorTests: XCTestCase {

    private static func makePatternThumbnail(
        base: UInt8 = 100,
        mutatedBlocks16x16: Set<Int> = [],
        mutationDelta: Int = 90
    ) -> [UInt8] {
        var bytes = [UInt8](repeating: base, count: 32 * 32)
        for y in 0..<32 {
            let gy = (y * 16) / 32
            for x in 0..<32 {
                let gx = (x * 16) / 32
                let blockIdx = gy * 16 + gx
                if mutatedBlocks16x16.contains(blockIdx) {
                    let v = max(0, min(255, Int(base) + mutationDelta))
                    bytes[y * 32 + x] = UInt8(v)
                }
            }
        }
        return bytes
    }

    func testL0FrameMotionDetectorFiltersCursorBlinkAndDetectsRealUIChange() {
        let detector = FrameMotionDetector(
            config: MotionDetectorConfig(
                lumaDeltaThreshold: 12,
                minChangedBlocks: 3
            )
        )
        let baseThumb = Self.makePatternThumbnail(base: 80)
        let baseFP = detector.fingerprint(fromLuma: baseThumb, width: 32, height: 32)

        // 1. Static screen -> changedRatio = 0.0
        let staticDiff = detector.compare(baseFP, baseFP)
        XCTAssertEqual(staticDiff.changedBlocks, 0)
        XCTAssertEqual(staticDiff.changedRatio, 0.0, accuracy: 0.0001)

        // 2. Single blinking cursor block (1 block changed < minChangedBlocks=3) -> filtered to 0.0
        let blinkThumb = Self.makePatternThumbnail(base: 80, mutatedBlocks16x16: [42], mutationDelta: 140)
        let blinkFP = detector.fingerprint(fromLuma: blinkThumb, width: 32, height: 32)
        let blinkDiff = detector.compare(baseFP, blinkFP)
        XCTAssertEqual(blinkDiff.changedBlocks, 1)
        XCTAssertTrue(blinkDiff.isNoiseFiltered)
        XCTAssertEqual(blinkDiff.changedRatio, 0.0, accuracy: 0.0001)

        // 3. Real UI update (40 blocks changed = 40/256 = 15.625%) -> detected cleanly
        let uiThumb = Self.makePatternThumbnail(base: 80, mutatedBlocks16x16: Set(0..<40), mutationDelta: 100)
        let uiFP = detector.fingerprint(fromLuma: uiThumb, width: 32, height: 32)
        let uiDiff = detector.compare(baseFP, uiFP)
        XCTAssertEqual(uiDiff.changedBlocks, 40)
        XCTAssertEqual(uiDiff.changedRatio, 40.0 / 256.0, accuracy: 0.001)
    }

    func testL0AdaptiveSettleTrackerExitsImmediatelyAfterStabilizationAndCapsAtTimeout() async {
        let detector = FrameMotionDetector()
        let tracker = AdaptiveSettleTracker(
            detector: detector,
            pollIntervalMs: 85,
            motionThreshold: 0.03,
            settleThreshold: 0.015,
            requiredStableTicks: 2,
            defaultTimeoutMs: 900
        )

        let beforeFP = detector.fingerprint(fromLuma: Self.makePatternThumbnail(base: 50), width: 32, height: 32)
        let anim1FP = detector.fingerprint(
            fromLuma: Self.makePatternThumbnail(base: 50, mutatedBlocks16x16: Set(0..<30), mutationDelta: 100),
            width: 32,
            height: 32
        )
        let settledFP = detector.fingerprint(
            fromLuma: Self.makePatternThumbnail(base: 50, mutatedBlocks16x16: Set(0..<80), mutationDelta: 120),
            width: 32,
            height: 32
        )

        let clock = SettleClock(100.0)
        let sequence = [anim1FP, settledFP, settledFP, settledFP, settledFP]
        let idxActor = SettleSampleIndex()

        let result = await tracker.waitUntilSettled(
            before: beforeFP,
            timeoutMs: 900,
            sleep: { ns in
                clock.advance(by: Double(ns) / 1_000_000_000.0)
            },
            now: { clock.now },
            sampleProvider: {
                let idx = await idxActor.next()
                return sequence[min(idx, sequence.count - 1)]
            }
        )

        XCTAssertTrue(result.screenChanged)
        XCTAssertTrue(result.settled, "Tracker must resolve as soon as 2 consecutive ticks stabilize")
        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(result.pollCount, 4)
        XCTAssertLessThan(result.elapsedMs, 450.0, "Must exit early instead of burning full 900ms cap")
        XCTAssertEqual(result.finalFingerprint, settledFP)

        // Hard timeout cap when UI keeps changing continuously
        let clock2 = SettleClock(200.0)
        let idxActor2 = SettleSampleIndex()
        let timeoutRes = await tracker.waitUntilSettled(
            before: beforeFP,
            timeoutMs: 900,
            sleep: { ns in
                clock2.advance(by: Double(ns) / 1_000_000_000.0)
            },
            now: { clock2.now },
            sampleProvider: {
                let idx = await idxActor2.next()
                let blocks = Set((idx * 12)..<min(256, (idx * 12) + 40))
                return detector.fingerprint(
                    fromLuma: Self.makePatternThumbnail(base: 50, mutatedBlocks16x16: blocks, mutationDelta: 110),
                    width: 32,
                    height: 32
                )
            }
        )
        XCTAssertTrue(timeoutRes.screenChanged)
        XCTAssertFalse(timeoutRes.settled)
        XCTAssertTrue(timeoutRes.timedOut)
        XCTAssertGreaterThanOrEqual(timeoutRes.elapsedMs, 890.0)
    }
}
