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

    func testSpeculativeSemanticRescueEligibilityDictationSafetyAndNegativeControls() {
        // Benign leading/inline spoken fillers outside dictation payloads -> .equivalent
        XCTAssertEqual(
            DesktopSession.speculativeSemanticRescueEligibility(
                partial: "嗯，打开 teams",
                final: "打开 teams"
            ),
            .equivalent
        )
        XCTAssertEqual(
            DesktopSession.speculativeSemanticRescueEligibility(
                partial: "嗯，打开 teams",
                final: "打开 Teams"
            ),
            .equivalent
        )
        XCTAssertEqual(
            DesktopSession.speculativeSemanticRescueEligibility(
                partial: "打开 teams，呃，看下日历",
                final: "打开 teams 看下日历"
            ),
            .equivalent
        )
        XCTAssertEqual(
            DesktopSession.speculativeSemanticRescueEligibility(
                partial: "嗯，给我发一条消息说明天早点来吧",
                final: "给我发一条消息说明天早点来吧"
            ),
            .equivalent
        )
        XCTAssertEqual(
            DesktopSession.speculativeSemanticRescueEligibility(
                partial: "um, type Hello World",
                final: "type Hello World"
            ),
            .equivalent
        )
        // Phonetic homophone / cross-script ASR normalization stays eligible for Gemma verification
        XCTAssertEqual(
            DesktopSession.speculativeSemanticRescueEligibility(
                partial: "打开 Teams 给玉林发消息",
                final: "打开 Teams 给玉玲发消息"
            ),
            .equivalent
        )
        XCTAssertEqual(
            DesktopSession.speculativeSemanticRescueEligibility(
                partial: "打开提姆斯",
                final: "打开 Teams"
            ),
            .equivalent
        )

        // Leading filler + safe additive continuation (non-dictation partial) -> .additive
        XCTAssertEqual(
            DesktopSession.speculativeSemanticRescueEligibility(
                partial: "嗯，打开 teams",
                final: "打开 teams，然后给我发一条消息说明天早点来"
            ),
            .additive
        )

        // CRITICAL DICTATION & ENTITY-SWAP INVARIANT: Fail-closed whenever literal dictation payload,
        // quoted text, digits, casing, internal punctuation, entities/apps/contacts, or brake/override changed.
        let forbiddenPairs: [(String, String, String)] = [
            ("给我发一条消息说，呃，明天早点来吧", "给我发一条消息说明天早点来吧", "filler inside ZH dictation payload"),
            ("发消息给张三说，呃，明天早点来", "发消息给张三说明天早点来", "filler inside recipient-interleaved ZH dictation payload"),
            ("给我发一条消息说明天早点来", "给我发一条消息说明天晚点来", "altered ZH message payload"),
            ("send a message saying um see you tomorrow", "send a message saying see you tomorrow", "filler inside EN dictation payload"),
            ("输入 Hello World", "输入 Hello Word", "altered typed literal"),
            ("type Hello", "type hello", "case-only literal revision"),
            ("输入 1.5", "输入 1/5", "internal punctuation revision"),
            ("搜索 \"abc\"", "搜索 \"abd\"", "quoted literal alteration"),
            ("把音量调到 50", "把音量调到 80", "digit token change"),
            ("打开 Teams", "打开 Chrome", "ASCII target app swap"),
            ("send email to Alice", "send email to Bob", "ASCII recipient swap"),
            ("给张三发消息说明天见", "给李四发消息说明天见", "CJK recipient swap"),
            ("打开微信", "打开日历", "CJK app swap"),
            ("查一下明天日程", "查一下今天日程", "CJK date swap"),
            ("打开 Teams", "算了，别打开 Teams", "brake/negation intent"),
            ("打开 Teams", "不对，打开 Chrome", "self-correction override"),
            ("open Teams", "open Chrome instead", "English override"),
        ]
        for (partial, final, label) in forbiddenPairs {
            XCTAssertNil(
                DesktopSession.speculativeSemanticRescueEligibility(partial: partial, final: final),
                "Must fail-closed for \(label): '\(partial)' -> '\(final)'"
            )
        }
    }
}
