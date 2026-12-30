import XCTest
@testable import CopilotSkydive

final class VoiceBrakeClassifierTests: XCTestCase {

    func testClassifyBrakeIntentStandaloneCompoundPoliteAndObjectNounNonFalsePositives() {
        // Pure standalone brakes -> .brakeOnly
        for phrase in ["停", "别发", "别点", "取消", "算了", "stop", "cancel", "never mind", "don't send"] {
            if case .brakeOnly = VoiceBrakeClassifier.classifyBrakeIntent(phrase) {
                XCTAssertTrue(VoiceBrakeClassifier.containsNegationOrCancel(phrase))
            } else {
                XCTFail("Expected .brakeOnly for '\(phrase)'")
            }
        }

        // Compound brake + replacement instruction (including polite lead-ins) -> .brakeAndSteer
        XCTAssertEqual(
            VoiceBrakeClassifier.classifyBrakeIntent("别发，改成明天下午再发"),
            .brakeAndSteer(reason: "compound_brake_and_steer", correctionText: "改成明天下午再发")
        )
        XCTAssertEqual(
            VoiceBrakeClassifier.classifyBrakeIntent("请别发，改成明天下午再发"),
            .brakeAndSteer(reason: "compound_brake_and_steer", correctionText: "改成明天下午再发")
        )
        XCTAssertEqual(
            VoiceBrakeClassifier.classifyBrakeIntent("麻烦别发，改给玉林"),
            .brakeAndSteer(reason: "compound_brake_and_steer", correctionText: "改给玉林")
        )
        XCTAssertEqual(
            VoiceBrakeClassifier.classifyBrakeIntent("先别发，改成明天下午再发"),
            .brakeAndSteer(reason: "compound_brake_and_steer", correctionText: "改成明天下午再发")
        )
        XCTAssertEqual(
            VoiceBrakeClassifier.classifyBrakeIntent("please don't send, change it to tomorrow"),
            .brakeAndSteer(reason: "compound_brake_and_steer", correctionText: "change it to tomorrow")
        )

        // Trailing / inline directive cancellation -> .brakeOnly
        if case .brakeOnly = VoiceBrakeClassifier.classifyBrakeIntent("打开 Teams 然后取消吧") {} else {
            XCTFail("Trailing directive cancel clause must classify as .brakeOnly")
        }
        if case .brakeOnly = VoiceBrakeClassifier.classifyBrakeIntent("打开 Teams，算了") {} else {
            XCTFail("Inline strong negation must classify as .brakeOnly")
        }

        // Object noun phrases & pacing requests -> .none (never false-positive)
        for safePhrase in [
            "打开 Teams 然后搜索取消订单流程",
            "取消订单流程",
            "cancel my meeting",
            "search how to cancel subscription",
            "先打开 Chrome 然后查天气",
            "不要太快",
            "不要太慢",
        ] {
            XCTAssertEqual(
                VoiceBrakeClassifier.classifyBrakeIntent(safePhrase),
                .none,
                "Expected .none for non-brake utterance '\(safePhrase)'"
            )
            XCTAssertFalse(VoiceBrakeClassifier.containsNegationOrCancel(safePhrase))
        }
    }

    func testSpeculativeMismatchKindAndClauseTimelineAcousticLead() {
        XCTAssertEqual(
            PartialASRShadowEvaluator.classifySpeculativeMismatchKind(
                partial: "打开 Teams",
                final: "打开 Teams 然后搜索取消订单流程"
            ),
            .tailAppend
        )
        XCTAssertEqual(
            PartialASRShadowEvaluator.classifySpeculativeMismatchKind(
                partial: "打开 Teams",
                final: "打开 Teams 然后取消吧"
            ),
            .lexicalRewrite
        )

        XCTAssertEqual(
            PartialASRShadowEvaluator.extractActionableClausePrefix(from: "打开 Teams 然后给张三发消息"),
            "打开 Teams"
        )
        XCTAssertNil(PartialASRShadowEvaluator.extractActionableClausePrefix(from: "打开 Teams 然后算了"))

        let snapshot = PartialASRShadowSnapshot(
            lastVoicedFrameAt: 101.0,
            smartTurnCommitAt: 101.8,
            firstStablePartialAt: nil,
            firstStablePartial: nil,
            stoppedLatestPartial: nil,
            stablePartialRevised: false,
            speechStartedAt: 100.0,
            firstPartialAt: 100.3,
            partialRevisionCount: 3,
            firstActionableClauseAt: 100.6,
            clausePrefixCandidate: "打开 Teams"
        )
        let eval = PartialASRShadowEvaluator.evaluateClauseTimeline(
            snapshot: snapshot,
            finalTranscript: "打开 Teams 然后搜索取消订单流程",
            finalReceivedAt: 102.0
        )
        XCTAssertEqual(eval.firstActionablePrefixBeforeAcousticEOSMs ?? -1, 400.0, accuracy: 0.1)
        XCTAssertEqual(eval.firstActionablePrefixBeforeCommitMs ?? -1, 1200.0, accuracy: 0.1)
        XCTAssertEqual(eval.firstActionablePrefixBeforeEOSMs ?? -1, 400.0, accuracy: 0.1)
        XCTAssertTrue(eval.clausePrefixMatchedFinal)
    }
}
