import Foundation
import XCTest
@testable import CopilotSkydive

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
}
