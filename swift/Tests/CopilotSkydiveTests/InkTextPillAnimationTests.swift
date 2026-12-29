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

    func testGeometryScalesProportionallyAcrossStandardAndLargePillHeights() throws {
        let timing = InkTextPillTiming.default
        let charCount = 16
        let ringHoldFrame = timing.evaluate(elapsed: timing.dotToRingDuration + 0.02, characterCount: charCount)
        let miniEndFrame = timing.evaluate(elapsed: timing.miniPillEnd - 0.0005, characterCount: charCount)
        let streamFrame = timing.evaluate(
            elapsed: timing.miniPillEnd + timing.streamDuration(characterCount: charCount) * 0.9,
            characterCount: charCount
        )
        let tStreamEnd = timing.streamEnd(characterCount: charCount)
        let detachStartFrame = timing.evaluate(elapsed: tStreamEnd + 0.001, characterCount: charCount)
        let detachMidFrame = timing.evaluate(elapsed: tStreamEnd + timing.metaballDetachDuration * 0.5, characterCount: charCount)
        let detachPeakSnapFrame = timing.evaluate(elapsed: tStreamEnd + timing.metaballDetachDuration * 0.89, characterCount: charCount)
        let holdFrame = timing.evaluate(elapsed: timing.detachEnd(characterCount: charCount) + 0.3, characterCount: charCount)

        XCTAssertEqual(ringHoldFrame.phase, .ringHold)
        XCTAssertEqual(miniEndFrame.phase, .ringToMiniPill)
        XCTAssertEqual(streamFrame.phase, .streaming)
        XCTAssertEqual(detachMidFrame.phase, .metaballDetach)
        XCTAssertEqual(holdFrame.phase, .detachedDotHold)

        func computeFor(baseH: CGFloat, finalW: CGFloat, finalH: CGFloat? = nil, frame: InkTextPillFrameState) -> InkTextPillGeometry {
            let h = finalH ?? baseH
            let padH = baseH * 0.4
            let padV = baseH * 0.175
            return InkTextPillGeometry.compute(
                frame: frame,
                settledPillSize: CGSize(width: finalW, height: h),
                singleLinePillHeight: baseH,
                interpolatedTextSize: CGSize(width: finalW - padH * 2.0, height: h - padV * 2.0),
                horizontalPadding: padH,
                verticalPadding: padV
            )
        }

        // 1. Standard 40pt pill preserves exact reference constants
        let refHold = computeFor(baseH: 40, finalW: 312, frame: holdFrame)
        let refRing = computeFor(baseH: 40, finalW: 312, frame: ringHoldFrame)
        let refStream = computeFor(baseH: 40, finalW: 312, frame: streamFrame)
        let refDetachMid = computeFor(baseH: 40, finalW: 312, frame: detachMidFrame)
        let refDetachPeakSnap = computeFor(baseH: 40, finalW: 312, frame: detachPeakSnapFrame)
        let refBridge = InkTextPillGeometry.metaballBridgePath(
            leftCenter: refDetachMid.rightCapCenter,
            leftRadius: refDetachMid.rightCapRadius,
            rightCenter: refDetachMid.dotCenter,
            rightRadius: refDetachMid.dotOuterRadius,
            progress: refDetachMid.metaballBridgeProgress
        )
        XCTAssertEqual(refHold.dotOuterRadius, 9.6, accuracy: 0.001)
        XCTAssertEqual(refHold.dotGap, 6.6, accuracy: 0.001)
        XCTAssertEqual(refRing.dotOuterRadius * 2.0, 27.2, accuracy: 0.001)
        XCTAssertEqual(refHold.extraRightOverhang, 31.8, accuracy: 0.001)
        XCTAssertEqual((refHold.dotCenter.x + refHold.dotOuterRadius) - 312.0, 25.8, accuracy: 0.001)
        let refSnapOvershootDelta = refDetachPeakSnap.dotCenter.x - refHold.dotCenter.x
        let refBridgeBounds = try XCTUnwrap(refBridge?.boundingBoxOfPath)

        // 2. Large 120pt (3x) and 160pt (4x) pills scale proportionally without hitting the old 14.5/9.5/46.0 caps
        for (baseH, finalW, scale) in [(CGFloat(120), CGFloat(936), CGFloat(3.0)), (CGFloat(160), CGFloat(1248), CGFloat(4.0))] {
            let hold = computeFor(baseH: baseH, finalW: finalW, frame: holdFrame)
            let ring = computeFor(baseH: baseH, finalW: finalW, frame: ringHoldFrame)
            let miniEnd = computeFor(baseH: baseH, finalW: finalW, frame: miniEndFrame)
            let stream = computeFor(baseH: baseH, finalW: finalW, frame: streamFrame)
            let detachStart = computeFor(baseH: baseH, finalW: finalW, frame: detachStartFrame)
            let detachMid = computeFor(baseH: baseH, finalW: finalW, frame: detachMidFrame)
            let detachPeakSnap = computeFor(baseH: baseH, finalW: finalW, frame: detachPeakSnapFrame)

            // No old upper ceiling clamp (14.5pt dot radius, 9.5pt gap, 46.0pt ring diameter)
            XCTAssertGreaterThan(hold.dotOuterRadius, 14.5)
            XCTAssertGreaterThan(hold.dotGap, 9.5)
            XCTAssertGreaterThan(ring.dotOuterRadius * 2.0, 46.0)

            // Exact proportional ratios vs baseH
            XCTAssertEqual(hold.dotOuterRadius / baseH, 0.24, accuracy: 0.001)
            XCTAssertEqual(hold.dotGap / baseH, 0.165, accuracy: 0.001)
            XCTAssertEqual((ring.dotOuterRadius * 2.0) / baseH, 0.68, accuracy: 0.001)
            XCTAssertEqual(hold.extraRightOverhang / baseH, 0.795, accuracy: 0.001)

            // Streaming reserve, internal dot offset, and snap overshoot scale proportionally with baseH
            XCTAssertEqual(stream.pillRect.width - finalW, (refStream.pillRect.width - 312.0) * scale, accuracy: 0.05)
            XCTAssertEqual(stream.pillRect.maxX - stream.dotCenter.x, (refStream.pillRect.maxX - refStream.dotCenter.x) * scale, accuracy: 0.05)
            XCTAssertEqual(detachStart.pillRect.maxX - detachStart.dotCenter.x, baseH * 0.40, accuracy: 0.5)
            XCTAssertEqual(detachPeakSnap.dotCenter.x - hold.dotCenter.x, refSnapOvershootDelta * scale, accuracy: 0.05)
            // Peak snap dot right edge stays strictly inside `finalW + extraRightOverhang` (never clipped by Canvas)
            XCTAssertLessThan(detachPeakSnap.dotCenter.x + detachPeakSnap.dotOuterRadius, finalW + detachPeakSnap.extraRightOverhang)

            // Corner radius stays smooth across ringToMiniPill -> streaming on large pills (no 24pt clamp snap)
            XCTAssertEqual(miniEnd.pillCornerRadius, baseH * 0.5, accuracy: 0.5)
            XCTAssertEqual(stream.pillCornerRadius, baseH * 0.5, accuracy: 0.001)

            // Analytic G1 liquid metaball bridge remains finite, symmetric, and scales proportionally at large radii
            XCTAssertTrue(detachMid.metaballBridgeActive)
            XCTAssertEqual(detachMid.rightCapRadius, baseH * 0.5, accuracy: 0.001)
            let bridge = InkTextPillGeometry.metaballBridgePath(
                leftCenter: detachMid.rightCapCenter,
                leftRadius: detachMid.rightCapRadius,
                rightCenter: detachMid.dotCenter,
                rightRadius: detachMid.dotOuterRadius,
                progress: detachMid.metaballBridgeProgress
            )
            let bounds = try XCTUnwrap(bridge?.boundingBoxOfPath, "Large \(baseH)pt pill must produce a valid metaball bridge")
            XCTAssertFalse(bounds.isNull)
            XCTAssertTrue(bounds.minX.isFinite && bounds.maxX.isFinite && bounds.minY.isFinite && bounds.maxY.isFinite)
            XCTAssertEqual(bounds.midY, detachMid.pillRect.midY, accuracy: 0.5)
            XCTAssertEqual(bounds.width, refBridgeBounds.width * scale, accuracy: 0.5)
            XCTAssertEqual(bounds.height, refBridgeBounds.height * scale, accuracy: 0.5)

            // Multi-line large pill keeps rightCapRadius > dotOuterRadius and proportional corner radius
            let multiLineHold = computeFor(baseH: baseH, finalW: finalW, finalH: baseH * 1.85, frame: holdFrame)
            XCTAssertGreaterThan(multiLineHold.rightCapRadius, multiLineHold.dotOuterRadius)
            XCTAssertEqual(multiLineHold.pillCornerRadius, baseH * 0.50, accuracy: 0.05)
        }
    }

    func testMultilineInkText1UsesSymmetricPaddingAndTwentyPointCornerRadius() {
        // 1. Single-line 20pt sleek pill padding stays (16, 7); multiline switches to symmetric (16, 11).
        let singlePad = FloatingLabelBadgeView.pillPadding(backing: .dark, fontSize: 20, isMultiline: false)
        let multiPad = FloatingLabelBadgeView.pillPadding(backing: .dark, fontSize: 20, isMultiline: true)
        XCTAssertEqual(singlePad.horizontal, 16, accuracy: 0.001)
        XCTAssertEqual(singlePad.vertical, 7, accuracy: 0.001)
        XCTAssertEqual(multiPad.horizontal, 16, accuracy: 0.001)
        XCTAssertEqual(multiPad.vertical, 11, accuracy: 0.001)

        // Explicit `\n` and wrapped long single-paragraph text both classify as multiline; short 1-line does not.
        XCTAssertFalse(
            FloatingLabelBadgeView.isMultilineRenderedText(
                "Done.",
                fontSize: 20,
                fontName: nil,
                weight: .regular,
                maxTextWidth: 500
            )
        )
        XCTAssertTrue(
            FloatingLabelBadgeView.isMultilineRenderedText(
                "Tomorrow's schedule:\n10:00 Design sync\n14:30 Project review",
                fontSize: 20,
                fontName: nil,
                weight: .regular,
                maxTextWidth: 500
            )
        )
        XCTAssertTrue(
            FloatingLabelBadgeView.isMultilineRenderedText(
                "A long visual summary sentence that wraps cleanly onto at least two lines within a bounded card width.",
                fontSize: 20,
                fontName: nil,
                weight: .regular,
                maxTextWidth: 260
            )
        )

        // 2. Original Skydive `auto-s79` 5-line card geometry (566x190, 40pt single-line baseline) locks to 20pt corner radius.
        let timing = InkTextPillTiming.default
        let charCount = 85
        let settledFrame = InkTextPillFrameState.settled(characterCount: charCount)
        let streamMidFrame = timing.evaluate(
            elapsed: timing.miniPillEnd + timing.streamDuration(characterCount: charCount) * 0.65,
            characterCount: charCount
        )
        let singleLineGeom = InkTextPillGeometry.compute(
            frame: settledFrame,
            settledPillSize: CGSize(width: 312, height: 40),
            singleLinePillHeight: 40,
            interpolatedTextSize: CGSize(width: 280, height: 26),
            horizontalPadding: 16,
            verticalPadding: 7,
            singleLineTextHeight: 26
        )
        let fiveLineSettledGeom = InkTextPillGeometry.compute(
            frame: settledFrame,
            settledPillSize: CGSize(width: 566, height: 190),
            singleLinePillHeight: 40,
            interpolatedTextSize: CGSize(width: 534, height: 168),
            horizontalPadding: 16,
            verticalPadding: 11,
            singleLineTextHeight: 26
        )
        let fiveLineStreamingGeom = InkTextPillGeometry.compute(
            frame: streamMidFrame,
            settledPillSize: CGSize(width: 566, height: 190),
            singleLinePillHeight: 40,
            interpolatedTextSize: CGSize(width: 534, height: 120),
            horizontalPadding: 16,
            verticalPadding: 11,
            singleLineTextHeight: 26
        )

        XCTAssertEqual(singleLineGeom.pillCornerRadius, 20.0, accuracy: 0.001, "Single-line 40pt capsule stays r=20pt")
        XCTAssertEqual(fiveLineSettledGeom.pillCornerRadius, 20.0, accuracy: 0.001, "5-line card must converge to 20pt corner radius")
        XCTAssertEqual(fiveLineStreamingGeom.pillCornerRadius, 20.0, accuracy: 0.001, "Streaming multiline morph must stay smooth at 20pt")
    }

    func testMultilineInkText1TrailingDotAndMetaballBridgeAlignToLastLine() throws {
        let timing = InkTextPillTiming.default
        let charCount = 85
        let cardSize = CGSize(width: 566, height: 190)
        let lineHeight: CGFloat = 26
        let padV: CGFloat = 11
        let expectedLastLineY = cardSize.height - padV - lineHeight * 0.5 // 166.0 pt (vs midY = 95.0 pt)

        // 1. Streaming phase on 5-line card: trailing white dot sits on the last line, NOT vertically centered at midY.
        let streamLateFrame = timing.evaluate(
            elapsed: timing.miniPillEnd + timing.streamDuration(characterCount: charCount) * 0.95,
            characterCount: charCount
        )
        let streamGeom = InkTextPillGeometry.compute(
            frame: streamLateFrame,
            settledPillSize: cardSize,
            singleLinePillHeight: 40,
            interpolatedTextSize: CGSize(width: 534, height: cardSize.height - padV * 2.0),
            horizontalPadding: 16,
            verticalPadding: padV,
            singleLineTextHeight: lineHeight
        )
        XCTAssertEqual(streamGeom.dotCenter.y, expectedLastLineY, accuracy: 0.5)
        XCTAssertGreaterThan(streamGeom.dotCenter.y, streamGeom.pillRect.midY + 40.0, "Multiline dot must sit on last line, not pillRect.midY")

        // 2. Metaball detach on 5-line card: bridge pulls horizontally out of right edge aligned to the last line.
        let detachMidFrame = timing.evaluate(
            elapsed: timing.streamEnd(characterCount: charCount) + timing.metaballDetachDuration * 0.5,
            characterCount: charCount
        )
        let detachGeom = InkTextPillGeometry.compute(
            frame: detachMidFrame,
            settledPillSize: cardSize,
            singleLinePillHeight: 40,
            interpolatedTextSize: CGSize(width: 534, height: cardSize.height - padV * 2.0),
            horizontalPadding: 16,
            verticalPadding: padV,
            singleLineTextHeight: lineHeight
        )
        XCTAssertTrue(detachGeom.metaballBridgeActive)
        XCTAssertEqual(detachGeom.dotCenter.y, expectedLastLineY, accuracy: 0.5)
        XCTAssertEqual(detachGeom.rightCapCenter.y, detachGeom.dotCenter.y, accuracy: 0.001)

        let bridge = try XCTUnwrap(
            InkTextPillGeometry.metaballBridgePath(
                leftCenter: detachGeom.rightCapCenter,
                leftRadius: detachGeom.rightCapRadius,
                rightCenter: detachGeom.dotCenter,
                rightRadius: detachGeom.dotOuterRadius,
                progress: detachGeom.metaballBridgeProgress
            )
        )
        let bridgeBounds = bridge.boundingBoxOfPath
        XCTAssertEqual(bridgeBounds.midY, expectedLastLineY, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(bridgeBounds.minY, detachGeom.pillRect.minY)
        XCTAssertLessThanOrEqual(bridgeBounds.maxY, detachGeom.pillRect.maxY)

        // 3. Detached dot hold on 5-line card also aligns to last line, while single-line stays at midY.
        let holdFrame = timing.evaluate(
            elapsed: timing.detachEnd(characterCount: charCount) + 0.3,
            characterCount: charCount
        )
        let holdGeom = InkTextPillGeometry.compute(
            frame: holdFrame,
            settledPillSize: cardSize,
            singleLinePillHeight: 40,
            interpolatedTextSize: CGSize(width: 534, height: cardSize.height - padV * 2.0),
            horizontalPadding: 16,
            verticalPadding: padV,
            singleLineTextHeight: lineHeight
        )
        XCTAssertEqual(holdGeom.dotCenter.y, expectedLastLineY, accuracy: 0.5)

        let singleLineHoldGeom = InkTextPillGeometry.compute(
            frame: holdFrame,
            settledPillSize: CGSize(width: 312, height: 40),
            singleLinePillHeight: 40,
            interpolatedTextSize: CGSize(width: 280, height: 26),
            horizontalPadding: 16,
            verticalPadding: 7,
            singleLineTextHeight: 26
        )
        XCTAssertEqual(singleLineHoldGeom.dotCenter.y, 20.0, accuracy: 0.001, "Single-line dot remains centered at pillRect.midY")
    }
}
