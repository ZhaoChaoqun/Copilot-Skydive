import AppKit
import CoreGraphics
import SwiftUI
import XCTest
@testable import CopilotSkydive

final class InkTextPillAnimationTests: XCTestCase {
    func testSixStageChoreographyPhasesAndTimingsMatchReferenceSpec() {
        let timing = InkTextPillTiming.default
        let charCount = 16 // e.g. "目前没收到声音，只看到你的文字"

        // Stage 1a: blurred dot -> hollow black ring (~133ms)
        let fDotStart = timing.evaluate(elapsed: 0.005, characterCount: charCount)
        XCTAssertEqual(fDotStart.phase, .dotToRing)
        XCTAssertTrue(fDotStart.isAnimating)
        XCTAssertGreaterThan(fDotStart.ringAppearBlur, 2.0, "Entrance dot should begin softly blurred")
        XCTAssertEqual(fDotStart.ringInnerWhiteRatio, 0, accuracy: 0.001)
        XCTAssertEqual(fDotStart.revealedCharCount, 0)

        let fDotLate = timing.evaluate(elapsed: 0.120, characterCount: charCount)
        XCTAssertEqual(fDotLate.phase, .dotToRing)
        XCTAssertEqual(fDotLate.ringAppearBlur, 0, accuracy: 0.01)
        XCTAssertGreaterThan(fDotLate.ringInnerWhiteRatio, 0.40, "White center must expand into hollow ring")

        // Stage 1b: hollow ring hold (~65ms)
        let fHold = timing.evaluate(elapsed: 0.165, characterCount: charCount)
        XCTAssertEqual(fHold.phase, .ringHold)
        XCTAssertEqual(fHold.ringInnerWhiteRatio, 0.50, accuracy: 0.001)
        XCTAssertEqual(fHold.textOpacity, 0, accuracy: 0.001)

        // Stage 2: ring stretches horizontally into compact mini pill (~67ms)
        let fMini = timing.evaluate(elapsed: 0.230, characterCount: charCount)
        XCTAssertEqual(fMini.phase, .ringToMiniPill)
        XCTAssertGreaterThan(fMini.pillMorphProgress, 0.1)
        XCTAssertLessThan(fMini.pillMorphProgress, 1.0)
        XCTAssertGreaterThan(fMini.trailingWhiteDotRatio, 0.1)

        // Stage 3: fast character-by-character streaming (~52 chars/sec -> ~0.31s for 16 chars)
        let streamDur = timing.streamDuration(characterCount: charCount)
        XCTAssertEqual(streamDur, Double(charCount) / 52.0, accuracy: 0.005)
        let fStreamMid = timing.evaluate(elapsed: timing.miniPillEnd + streamDur * 0.5, characterCount: charCount)
        XCTAssertEqual(fStreamMid.phase, .streaming)
        XCTAssertEqual(fStreamMid.revealedCharCount, 8)
        XCTAssertEqual(fStreamMid.trailingWhiteDotRatio, 1.0, accuracy: 0.001)
        XCTAssertGreaterThan(fStreamMid.textOpacity, 0.99)

        // Stage 4: liquid metaball detachment (~150ms) — white core shrinks to 0 by p=0.72 turning into solid black circle
        let tStreamEnd = timing.streamEnd(characterCount: charCount)
        let fDetachEarly = timing.evaluate(elapsed: tStreamEnd + 0.045, characterCount: charCount)
        XCTAssertEqual(fDetachEarly.phase, .metaballDetach)
        XCTAssertEqual(fDetachEarly.revealedCharCount, charCount)
        XCTAssertGreaterThan(fDetachEarly.trailingWhiteDotRatio, 0.5, "White inner dot is still visible early in detachment")

        let fDetachLate = timing.evaluate(elapsed: tStreamEnd + 0.120, characterCount: charCount)
        XCTAssertEqual(fDetachLate.phase, .metaballDetach)
        XCTAssertEqual(fDetachLate.trailingWhiteDotRatio, 0.0, accuracy: 0.001, "Departing dot must turn solid black before snap")

        // Stage 5: standalone solid black circle dwell (~1.10s)
        let tDetachEnd = timing.detachEnd(characterCount: charCount)
        let fDotHold = timing.evaluate(elapsed: tDetachEnd + 0.55, characterCount: charCount)
        XCTAssertEqual(fDotHold.phase, .detachedDotHold)
        XCTAssertTrue(fDotHold.detachedDotVisible)
        XCTAssertEqual(fDotHold.detachedDotOpacity, 1.0, accuracy: 0.001)
        XCTAssertEqual(fDotHold.detachedDotScale, 1.0, accuracy: 0.001)
        XCTAssertEqual(fDotHold.detachedDotBlur, 0.0, accuracy: 0.001)

        // Stage 6: detached black circle shrink + blur fade-out (~150ms)
        let tHoldEnd = timing.holdEnd(characterCount: charCount)
        let fDotFade = timing.evaluate(elapsed: tHoldEnd + 0.09, characterCount: charCount)
        XCTAssertEqual(fDotFade.phase, .detachedDotFadeOut)
        XCTAssertTrue(fDotFade.detachedDotVisible)
        XCTAssertLessThan(fDotFade.detachedDotOpacity, 0.9)
        XCTAssertLessThan(fDotFade.detachedDotScale, 0.9)
        XCTAssertGreaterThan(fDotFade.detachedDotBlur, 0.5)

        // Settled: timeline stops animating (0% idle CPU/GPU overhead)
        let fSettled = timing.evaluate(elapsed: timing.totalAnimationDuration(characterCount: charCount) + 0.05, characterCount: charCount)
        XCTAssertEqual(fSettled.phase, .settled)
        XCTAssertFalse(fSettled.isAnimating)
        XCTAssertFalse(fSettled.detachedDotVisible)
        XCTAssertEqual(fSettled.revealedCharCount, charCount)
    }

    func testDetachedBlackDotFootprintMatchesTwentySixPointReferenceOverhang() {
        let timing = InkTextPillTiming.default
        let settledPill = CGSize(width: 312, height: 40) // Exact dimensions from auto-s51 reference
        let holdFrame = timing.evaluate(elapsed: timing.detachEnd(characterCount: 16) + 0.3, characterCount: 16)
        XCTAssertEqual(holdFrame.phase, .detachedDotHold)

        let geom = InkTextPillGeometry.compute(
            frame: holdFrame,
            settledPillSize: settledPill,
            singleLinePillHeight: 40,
            interpolatedTextSize: CGSize(width: 280, height: 26),
            horizontalPadding: 16,
            verticalPadding: 7
        )

        XCTAssertEqual(geom.pillRect, CGRect(x: 0, y: 0, width: 312, height: 40))
        let totalSpanWithDetachedDot = geom.dotCenter.x + geom.dotOuterRadius
        let extraWidth = totalSpanWithDetachedDot - settledPill.width
        // Reference recordings: 338 - 312 = 26pt (auto-s51) and 252 - 226 = 26pt (auto-s48)
        XCTAssertEqual(extraWidth, 25.8, accuracy: 1.5, "Detached black circle should sit ~26pt past pill right edge")
        XCTAssertGreaterThan(geom.dotGap, 5.0)
        XCTAssertLessThan(geom.dotGap, 8.5)
        XCTAssertEqual(geom.dotInnerWhiteRadius, 0, accuracy: 0.001, "Detached dot must be solid black")
    }

    func testAnalyticMetaballBridgePathIsValidDuringPullAndSnapsCleanly() {
        let timing = InkTextPillTiming.default
        let settledPill = CGSize(width: 312, height: 40)
        let tStreamEnd = timing.streamEnd(characterCount: 16)

        // Mid-detachment: liquid metaball bridge must be active with finite symmetric bounding box
        let midFrame = timing.evaluate(elapsed: tStreamEnd + 0.075, characterCount: 16)
        let midGeom = InkTextPillGeometry.compute(
            frame: midFrame,
            settledPillSize: settledPill,
            singleLinePillHeight: 40,
            interpolatedTextSize: CGSize(width: 280, height: 26),
            horizontalPadding: 16,
            verticalPadding: 7
        )
        XCTAssertTrue(midGeom.metaballBridgeActive)
        let bridge = InkTextPillGeometry.metaballBridgePath(
            leftCenter: midGeom.rightCapCenter,
            leftRadius: midGeom.rightCapRadius,
            rightCenter: midGeom.dotCenter,
            rightRadius: midGeom.dotOuterRadius,
            progress: midGeom.metaballBridgeProgress
        )
        XCTAssertNotNil(bridge, "Metaball bridge must generate valid vector path while circle pulls out")
        if let bounds = bridge?.boundingBoxOfPath {
            XCTAssertFalse(bounds.isNull)
            XCTAssertTrue(bounds.minX.isFinite && bounds.maxX.isFinite && bounds.minY.isFinite && bounds.maxY.isFinite)
            XCTAssertGreaterThan(bounds.width, 1.0)
            XCTAssertGreaterThan(bounds.height, 2.0)
            XCTAssertEqual(bounds.midY, midGeom.pillRect.midY, accuracy: 0.5, "Bridge must be vertically symmetric about pill midline")
        }

        // Past snap threshold (p >= 0.80): bridge must snap cleanly to nil
        let postSnapFrame = timing.evaluate(elapsed: tStreamEnd + 0.135, characterCount: 16)
        let postSnapGeom = InkTextPillGeometry.compute(
            frame: postSnapFrame,
            settledPillSize: settledPill,
            singleLinePillHeight: 40,
            interpolatedTextSize: CGSize(width: 280, height: 26),
            horizontalPadding: 16,
            verticalPadding: 7
        )
        XCTAssertFalse(postSnapGeom.metaballBridgeActive, "Metaball bridge must snap cleanly once past separation threshold")

        // Giant 96pt pill still computes a clean finite metaball bridge without folding
        let hugeBridge = InkTextPillGeometry.metaballBridgePath(
            leftCenter: CGPoint(x: 400, y: 60),
            leftRadius: 56,
            rightCenter: CGPoint(x: 465, y: 60),
            rightRadius: 14,
            progress: 0.5
        )
        XCTAssertNotNil(hugeBridge)
    }

    func testFastLeftToRightWipeExitSweepsFromLeftToRightWithinSixtySevenMilliseconds() {
        let timing = InkTextPillTiming.default
        XCTAssertEqual(timing.wipeExitDuration, 0.067, accuracy: 0.002)

        let p0 = timing.evaluateWipeExit(elapsed: 0.0)
        let pMid = timing.evaluateWipeExit(elapsed: timing.wipeExitDuration * 0.5)
        let pEnd = timing.evaluateWipeExit(elapsed: timing.wipeExitDuration)
        XCTAssertEqual(p0, 0.0, accuracy: 0.001)
        XCTAssertEqual(pMid, 0.5, accuracy: 0.05)
        XCTAssertEqual(pEnd, 1.0, accuracy: 0.001)

        let rect = CGRect(x: 0, y: 0, width: 300, height: 40)
        let startMask = LeftToRightWipeMask(progress: 0.0).path(in: rect).boundingRect
        let halfMask = LeftToRightWipeMask(progress: 0.5).path(in: rect).boundingRect
        let endMask = LeftToRightWipeMask(progress: 1.0).path(in: rect).boundingRect

        XCTAssertEqual(startMask.minX, 0, accuracy: 0.5)
        XCTAssertEqual(startMask.width, 300, accuracy: 0.5)
        XCTAssertEqual(halfMask.minX, 150, accuracy: 0.5, "Wipe must erase from left edge rightward")
        XCTAssertEqual(halfMask.width, 150, accuracy: 0.5)
        XCTAssertEqual(endMask.width, 0, accuracy: 0.5)
    }

    @MainActor
    func testInkTextAnimatedBadgePreservesFitContentLayoutAndWrapsCleanly() {
        let canvasSize = CGSize(width: 1280, height: 800)
        let shortInk = FloatingLabel(
            id: "ink_text_aa112233",
            text: "已发送 下午好",
            x: 0.35,
            y: 0.25,
            color: "white",
            fontSize: 18,
            backing: .dark,
            backgroundColor: "black",
            anchorTopLeft: true,
            source: .ink
        )
        let longInk = FloatingLabel(
            id: "ink_text_bb445566",
            text: "目前没收到声音，只看到你的文字。这段较长的说明需要自动折行并且保持胶囊贴合内容，不能无故拉宽到屏幕最右边缘。",
            x: 0.35,
            y: 0.25,
            color: "white",
            fontSize: 18,
            backing: .dark,
            backgroundColor: "black",
            anchorTopLeft: true,
            source: .ink
        )

        let shortSize = NSHostingView(rootView: FloatingLabelBadgeView(label: shortInk, canvasSize: canvasSize)).fittingSize
        let longSize = NSHostingView(rootView: FloatingLabelBadgeView(label: longInk, canvasSize: canvasSize)).fittingSize

        XCTAssertGreaterThan(shortSize.width, 80)
        XCTAssertLessThan(shortSize.width, 220, "Short ink text1 pill must hug its text tightly")
        XCTAssertGreaterThan(shortSize.height, 28)
        XCTAssertLessThan(shortSize.height, 56)
        XCTAssertGreaterThan(longSize.height, shortSize.height * 1.4, "Long ink text1 pill must wrap onto multiple lines")
    }
}
