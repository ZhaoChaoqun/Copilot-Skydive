import Carbon
import CoreGraphics
import XCTest
@testable import CopilotSkydive

final class VoiceCommitRiskTests: XCTestCase {
    func testSubmitSendAndDeleteKeysWaitForSpeechResolution() throws {
        for line in [
            "press enter", "press command + Return", "press CTRL+ENTER", "hold return",
            "press right_shift+rcmd+d", "press alt+s",
            "press delete", "press cmd+backspace", "press forward-delete", "hold del"
        ] {
            XCTAssertTrue(VoiceCommitRisk.requiresBarrier(try DesktopCommandSyntax.parseCommandLine(line)), line)
        }
    }

    func testSendShortcutIncludesModifiersAlreadyHeld() throws {
        let press = try DesktopCommandSyntax.parseCommandLine("press shift+d")
        XCTAssertFalse(VoiceCommitRisk.requiresBarrier(press))
        XCTAssertTrue(VoiceCommitRisk.requiresBarrier(press, activeModifierFlags: .maskCommand))
        let hold = try DesktopCommandSyntax.parseCommandLine("hold d")
        XCTAssertTrue(VoiceCommitRisk.requiresBarrier(hold, activeModifierFlags: [.maskCommand, .maskShift]))
    }

    func testUnlabeledPrimaryActionsAndConfirmWaitForSpeechResolution() throws {
        for line in ["click", "click left 2", "hold left", "confirm 500 100,200"] {
            XCTAssertTrue(VoiceCommitRisk.requiresBarrier(try DesktopCommandSyntax.parseCommandLine(line)), line)
        }
        XCTAssertTrue(VoiceCommitRisk.requiresBarrier(.init(kind: .click)))
    }

    func testStructuredTextWaitsOnlyWhenItPostsReturn() throws {
        for separator in ["\n", "\r", "\r\n"] {
            let command = try DesktopCommandSyntax.parseAppActionObject([
                "command": "text", "text": "draft" + separator + "more"
            ])
            XCTAssertTrue(VoiceCommitRisk.requiresBarrier(command))
        }
        XCTAssertFalse(VoiceCommitRisk.requiresBarrier(.init(kind: .text, text: "send\tconfirm\\n")))
    }

    func testNavigationFocusTypingAndCleanupStayResponsive() throws {
        for line in [
            "move 20,30", "scroll 10", "click right", "hold middle", "press left",
            "hotkey spotlight", "hotkey focus_next_window", "press cmd+tab", "press cmd+l",
            "hold cmd", "press cmd+d", "press cmd+s", "text press enter", "text 删除并发送",
            "release", "confirm.cancel", "stop"
        ] {
            XCTAssertFalse(VoiceCommitRisk.requiresBarrier(try DesktopCommandSyntax.parseCommandLine(line)), line)
        }
    }

    func testSpotlightLaunchEnterIsExemptWhileOtherTargetsAndDestructiveKeysRemainGuarded() throws {
        let agentSpotlight = ExpectedKeyboardTarget.spotlight(intent: .spotlightHotkey)
        let normalApp = ExpectedKeyboardTarget.app(
            process: KeyboardProcessIdentity(pid: 777, bundleID: "com.apple.mail", appName: "Mail"),
            windowID: 123,
            intent: .turnContext
        )

        // Reversible Spotlight launch Enter (`press enter` / `return` / KeypadEnter) is exempt.
        for line in ["press enter", "press return"] {
            let cmd = try DesktopCommandSyntax.parseCommandLine(line)
            XCTAssertFalse(
                VoiceCommitRisk.requiresBarrier(cmd, activeModifierFlags: [], expectedKeyboardTarget: agentSpotlight),
                "Agent-opened Spotlight \(line) must be exempt from VoiceCommitRisk"
            )
            XCTAssertTrue(
                VoiceCommitRisk.requiresBarrier(cmd, activeModifierFlags: [], expectedKeyboardTarget: normalApp),
                "Regular app \(line) must still require barrier under opt-in voiceHold"
            )
        }
        XCTAssertFalse(
            VoiceCommitRisk.requiresBarrier(
                keyCode: CGKeyCode(kVK_ANSI_KeypadEnter),
                flags: [],
                expectedKeyboardTarget: agentSpotlight
            )
        )
        XCTAssertTrue(
            VoiceCommitRisk.requiresBarrier(
                keyCode: CGKeyCode(kVK_ANSI_KeypadEnter),
                flags: [],
                expectedKeyboardTarget: normalApp
            )
        )

        // Modified Enter, Delete/Backspace, and `hold return` remain guarded even in Spotlight.
        for line in ["press cmd+enter", "press shift+enter", "hold return", "press delete", "press backspace"] {
            let cmd = try DesktopCommandSyntax.parseCommandLine(line)
            XCTAssertTrue(
                VoiceCommitRisk.requiresBarrier(cmd, activeModifierFlags: [], expectedKeyboardTarget: agentSpotlight),
                "\(line) must remain guarded"
            )
        }

        // Non-`.spotlightHotkey` spotlight intent is not exempt.
        let nonAgentSpotlight = ExpectedKeyboardTarget.spotlight(intent: .turnContext)
        XCTAssertTrue(
            VoiceCommitRisk.requiresBarrier(
                try DesktopCommandSyntax.parseCommandLine("press enter"),
                activeModifierFlags: [],
                expectedKeyboardTarget: nonAgentSpotlight
            )
        )
    }
}
