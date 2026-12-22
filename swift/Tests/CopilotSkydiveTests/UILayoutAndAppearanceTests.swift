import AppKit
import Carbon
import CoreGraphics
import Foundation
import SwiftUI
import XCTest
@testable import CopilotSkydive

final class UILayoutAndAppearanceTests: XCTestCase {
    func testComputeAnchoredFrameZeroDriftAcrossRepeatedCycles() {
        let visible = CGRect(x: 0, y: 0, width: 1512, height: 940)
        let anchor = CGPoint(
            x: visible.midX,
            y: visible.maxY - ComposerPanelController.Metrics.topMenuBarGap + ComposerPanelController.Metrics.padTop
        )

        let sizes: [CGSize] = [
            CGSize(width: 124, height: 116), // Orb
            CGSize(width: 460, height: 104), // Pill (listening)
            CGSize(width: 460, height: 146), // Pill + micro-bar
            CGSize(width: 524, height: 156), // Text composing
            CGSize(width: 524, height: 198), // Text composing + working micro-bar
            CGSize(width: 460, height: 146), // Pill + micro-bar
            CGSize(width: 124, height: 116), // Back to Orb
        ]

        for _ in 0..<20 {
            for size in sizes {
                let frame = ComposerPanelController.computeAnchoredFrame(
                    anchorTopCenter: anchor,
                    size: size,
                    visibleFrame: visible
                )
                XCTAssertEqual(frame.width, size.width, accuracy: 1e-6)
                XCTAssertEqual(frame.height, size.height, accuracy: 1e-6)
                XCTAssertEqual(frame.midX, anchor.x, accuracy: 1e-6, "Horizontal center must never drift for size \(size)")
                XCTAssertEqual(frame.maxY, anchor.y, accuracy: 1e-6, "Top edge must remain anchored for size \(size)")
            }
        }
    }

    func testComputeAnchoredFrameEdgeClampingDoesNotCumulativelyDrift() {
        let visible = CGRect(x: 0, y: 0, width: 1512, height: 940)
        let orbSize = CGSize(width: 124, height: 116)
        let composingSize = CGSize(width: 524, height: 156)

        // Near right edge: composing must clamp inside visible bounds, while returning to orb restores exact anchor.
        let rightAnchor = CGPoint(x: 1440, y: 900)
        let expectedRightOrb = ComposerPanelController.computeAnchoredFrame(
            anchorTopCenter: rightAnchor,
            size: orbSize,
            visibleFrame: visible
        )
        XCTAssertEqual(expectedRightOrb.midX, rightAnchor.x, accuracy: 1e-6)

        for _ in 0..<10 {
            let expanded = ComposerPanelController.computeAnchoredFrame(
                anchorTopCenter: rightAnchor,
                size: composingSize,
                visibleFrame: visible
            )
            let maxAllowedRight = visible.maxX + ComposerPanelController.Metrics.padX - 8
            XCTAssertLessThanOrEqual(expanded.maxX, maxAllowedRight + 1e-6)

            let collapsed = ComposerPanelController.computeAnchoredFrame(
                anchorTopCenter: rightAnchor,
                size: orbSize,
                visibleFrame: visible
            )
            XCTAssertEqual(collapsed.midX, expectedRightOrb.midX, accuracy: 1e-6)
            XCTAssertEqual(collapsed.maxY, expectedRightOrb.maxY, accuracy: 1e-6)
        }

        // Near left edge: same invariant holds symmetrically.
        let leftAnchor = CGPoint(x: 72, y: 900)
        let expectedLeftOrb = ComposerPanelController.computeAnchoredFrame(
            anchorTopCenter: leftAnchor,
            size: orbSize,
            visibleFrame: visible
        )
        XCTAssertEqual(expectedLeftOrb.midX, leftAnchor.x, accuracy: 1e-6)

        for _ in 0..<10 {
            let expanded = ComposerPanelController.computeAnchoredFrame(
                anchorTopCenter: leftAnchor,
                size: composingSize,
                visibleFrame: visible
            )
            let minAllowedLeft = visible.minX - ComposerPanelController.Metrics.padX + 8
            XCTAssertGreaterThanOrEqual(expanded.minX, minAllowedLeft - 1e-6)

            let collapsed = ComposerPanelController.computeAnchoredFrame(
                anchorTopCenter: leftAnchor,
                size: orbSize,
                visibleFrame: visible
            )
            XCTAssertEqual(collapsed.midX, expectedLeftOrb.midX, accuracy: 1e-6)
            XCTAssertEqual(collapsed.maxY, expectedLeftOrb.maxY, accuracy: 1e-6)
        }
    }

    @MainActor
    func testComposerPanelControllerZeroDriftAcrossStateTransitions() async {
        _ = NSApplication.shared
        let state = AppState()
        state.isExpanded = false
        state.isTextComposing = false
        state.phase = .idle

        let controller = ComposerPanelController(state: state)
        XCTAssertEqual(controller.hostingViewSizingOptions, [], "NSHostingView must disable automatic window resizing")
        XCTAssertNil(controller.panelAppearanceName, "Composer panel must follow adaptive system Light/Dark appearance")

        let initialMidX = controller.panelFrame.midX
        let initialMaxY = controller.panelFrame.maxY
        let initialAnchor = controller.currentAnchorTopCenter

        let transitions: [(expanded: Bool, composing: Bool, phase: AgentPhase)] = [
            (true, false, .idle),
            (true, true, .composing),
            (true, false, .thinking),
            (true, false, .working),
            (true, false, .listening),
            (true, false, .responding),
            (false, false, .idle),
        ]

        for cycle in 0..<5 {
            for step in transitions {
                state.isExpanded = step.expanded
                state.isTextComposing = step.composing
                state.phase = step.phase

                // Let Combine sink + @MainActor Task + AppKit layout pass settle completely.
                await Task.yield()
                try? await Task.sleep(nanoseconds: 25_000_000)
                await Task.yield()

                let expectedSize = ComposerPanelController.panelSize(for: state)
                let frame = controller.panelFrame
                XCTAssertEqual(
                    frame.width,
                    expectedSize.width,
                    accuracy: 0.5,
                    "Unexpected panel width at cycle \(cycle), step \(step)"
                )
                XCTAssertEqual(
                    frame.height,
                    expectedSize.height,
                    accuracy: 0.5,
                    "Unexpected panel height at cycle \(cycle), step \(step)"
                )
                XCTAssertEqual(
                    frame.midX,
                    initialMidX,
                    accuracy: 0.5,
                    "Panel midX drifted at cycle \(cycle), step \(step)"
                )
                XCTAssertEqual(
                    frame.maxY,
                    initialMaxY,
                    accuracy: 0.5,
                    "Panel maxY drifted at cycle \(cycle), step \(step)"
                )
                XCTAssertEqual(controller.currentAnchorTopCenter.x, initialAnchor.x, accuracy: 1e-6)
                XCTAssertEqual(controller.currentAnchorTopCenter.y, initialAnchor.y, accuracy: 1e-6)
            }
        }
    }

    @MainActor
    func testAuxiliaryWindowsUseAdaptiveAppearanceAndDisableHostingAutoSizing() {
        _ = NSApplication.shared
        let state = AppState()

        let permissionsController = PermissionsWindowController(state: state)
        let permissionsWindow = permissionsController.ensureWindow()
        XCTAssertNil(
            permissionsWindow.appearance?.name,
            "PermissionsWindow must follow adaptive system Light/Dark appearance over LiquidGlassBackground"
        )
        XCTAssertEqual(permissionsController.hostingViewSizingOptions, [])
        permissionsController.close()

        let notesController = NotesWindowController(state: state)
        let notesWindow = notesController.ensureWindow()
        XCTAssertNil(
            notesWindow.appearance?.name,
            "NotesWindow must follow adaptive system Light/Dark appearance over LiquidGlassBackground"
        )
        XCTAssertEqual(notesController.hostingViewSizingOptions, [])
        notesController.close()
    }

    @MainActor
    func testGlassPaletteContrastAndSubmittedInkTrigger() {
        let light = GlassPalette(.light)
        let dark = GlassPalette(.dark)

        XCTAssertFalse(light.isDark)
        XCTAssertTrue(dark.isDark)

        // Contrast-balanced semantic tokens must distinguish Light and Dark Liquid Glass surfaces.
        XCTAssertNotEqual(light.primaryText, dark.primaryText)
        XCTAssertNotEqual(light.secondaryText, dark.secondaryText)
        XCTAssertNotEqual(light.controlFill, dark.controlFill)
        XCTAssertNotEqual(light.accentBlue, dark.accentBlue)
        XCTAssertNotEqual(light.accentCyan, dark.accentCyan)
        XCTAssertNotEqual(light.subtleVeilColors, dark.subtleVeilColors)
        XCTAssertNotEqual(light.ambientShadowColor, dark.ambientShadowColor)
    }

    func testVoiceHotkeyDefaultAndEnvConfigOverrides() {
        // Default: Control + Option + Space (⌃⌥Space) — avoids Sogou Shift+Space, Copilot App ⌥Space & macOS ⌃Space
        let defaultConfig = EnvConfig(values: [:])
        XCTAssertEqual(defaultConfig.voiceHotkey.keyCode, UInt32(kVK_Space))
        XCTAssertEqual(defaultConfig.voiceHotkey.carbonModifiers, UInt32(controlKey | optionKey))
        XCTAssertEqual(defaultConfig.voiceHotkeyDisplayLabel, "⌃⌥Space")
        XCTAssertEqual(defaultConfig.voiceHotkey.normalizedRaw, "ctrl+opt+space")

        // Flexible text & symbol inputs
        let humanReadable = EnvConfig(values: ["SKYDIVE_VOICE_HOTKEY": "Control + Option + Space"])
        XCTAssertEqual(humanReadable.voiceHotkey, VoiceHotkeySpec.defaultSpec)

        let symbolInput = EnvConfig(values: ["SKYDIVE_VOICE_HOTKEY": "⌃⌥Space"])
        XCTAssertEqual(symbolInput.voiceHotkey, VoiceHotkeySpec.defaultSpec)

        let ctrlShiftSpace = EnvConfig(values: ["SKYDIVE_VOICE_HOTKEY": "ctrl+shift+space"])
        XCTAssertEqual(ctrlShiftSpace.voiceHotkey.keyCode, UInt32(kVK_Space))
        XCTAssertEqual(ctrlShiftSpace.voiceHotkey.carbonModifiers, UInt32(controlKey | shiftKey))
        XCTAssertEqual(ctrlShiftSpace.voiceHotkeyDisplayLabel, "⌃⇧Space")

        let ctrlSpace = EnvConfig(values: ["SKYDIVE_VOICE_HOTKEY": "ctrl+space"])
        XCTAssertEqual(ctrlSpace.voiceHotkey.keyCode, UInt32(kVK_Space))
        XCTAssertEqual(ctrlSpace.voiceHotkey.carbonModifiers, UInt32(controlKey))
        XCTAssertEqual(ctrlSpace.voiceHotkeyDisplayLabel, "⌃Space")

        let optSpace = EnvConfig(values: ["SKYDIVE_VOICE_HOTKEY": "opt+space"])
        XCTAssertEqual(optSpace.voiceHotkey.keyCode, UInt32(kVK_Space))
        XCTAssertEqual(optSpace.voiceHotkey.carbonModifiers, UInt32(optionKey))
        XCTAssertEqual(optSpace.voiceHotkeyDisplayLabel, "⌥Space")

        let cmdShiftV = EnvConfig(values: ["SKYDIVE_VOICE_HOTKEY": "cmd+shift+v"])
        XCTAssertEqual(cmdShiftV.voiceHotkey.keyCode, UInt32(kVK_ANSI_V))
        XCTAssertEqual(cmdShiftV.voiceHotkey.carbonModifiers, UInt32(cmdKey | shiftKey))
        XCTAssertEqual(cmdShiftV.voiceHotkeyDisplayLabel, "⇧⌘V")

        // Invalid or bare-key values fall back safely to default ⌃⌥Space
        XCTAssertEqual(VoiceHotkeySpec.parse(""), VoiceHotkeySpec.defaultSpec)
        XCTAssertEqual(VoiceHotkeySpec.parse("space"), VoiceHotkeySpec.defaultSpec)
        XCTAssertEqual(VoiceHotkeySpec.parse("opt+notakey"), VoiceHotkeySpec.defaultSpec)
    }

    @MainActor
    func testVoiceHotkeyMenuBarAndMicTooltipLabels() {
        _ = NSApplication.shared
        let defaultState = AppState()
        let defaultMenuBar = MenuBarController(
            state: defaultState,
            config: EnvConfig(values: [:]),
            onToggleComposer: {},
            onFocusText: {}
        )
        XCTAssertEqual(defaultMenuBar.voiceHotkey, VoiceHotkeySpec.defaultSpec)
        XCTAssertTrue((defaultMenuBar.voiceMenuTitle ?? "").contains("⌃⌥Space"))
        XCTAssertFalse((defaultMenuBar.voiceMenuTitle ?? "").contains("(⌥Space)"))

        let customConfig = EnvConfig(values: ["SKYDIVE_VOICE_HOTKEY": "ctrl+shift+space"])
        let customMenuBar = MenuBarController(
            state: AppState(),
            config: customConfig,
            onToggleComposer: {},
            onFocusText: {}
        )
        XCTAssertTrue((customMenuBar.voiceMenuTitle ?? "").contains("⌃⇧Space"))

        let defaultMic = VoiceMicButtonPresentation.resolve(isVoiceActive: false, isMuted: false)
        XCTAssertTrue(defaultMic.helpText.contains("⌃⌥Space"))
        let customMic = VoiceMicButtonPresentation.resolve(
            isVoiceActive: true,
            isMuted: false,
            hotkeyLabel: customConfig.voiceHotkeyDisplayLabel
        )
        XCTAssertTrue(customMic.helpText.contains("⌃⇧Space"))
    }

    func testMultiMonitorActiveDisplayResolutionAndRepositionPolicy() {
        let laptop = ActiveDisplayResolver.ScreenDescriptor(
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 40, width: 1512, height: 904)
        )
        let external = ActiveDisplayResolver.ScreenDescriptor(
            frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: 1512, y: 0, width: 2560, height: 1415)
        )
        let screens = [laptop, external]

        // Cursor on external monitor -> resolves index 1 and anchors at external top-center
        let extIndex = ActiveDisplayResolver.activeScreenIndex(
            mouseLocation: CGPoint(x: 2400, y: 720),
            screens: screens,
            mainScreenIndex: 0
        )
        XCTAssertEqual(extIndex, 1)
        let extAnchor = ActiveDisplayResolver.topCenterAnchor(for: external.visibleFrame)
        XCTAssertEqual(extAnchor.x, external.visibleFrame.midX, accuracy: 0.5)
        XCTAssertEqual(
            extAnchor.y,
            external.visibleFrame.maxY - ComposerPanelController.Metrics.topMenuBarGap + ComposerPanelController.Metrics.padTop,
            accuracy: 0.5
        )

        // Cursor on laptop display -> resolves index 0
        let laptopIndex = ActiveDisplayResolver.activeScreenIndex(
            mouseLocation: CGPoint(x: 600, y: 500),
            screens: screens,
            mainScreenIndex: 1
        )
        XCTAssertEqual(laptopIndex, 0)

        // Out-of-bounds cursor falls back to mainScreenIndex, then index 0
        XCTAssertEqual(
            ActiveDisplayResolver.activeScreenIndex(
                mouseLocation: CGPoint(x: -500, y: -500),
                screens: screens,
                mainScreenIndex: 1
            ),
            1
        )
        XCTAssertEqual(
            ActiveDisplayResolver.activeScreenIndex(
                mouseLocation: CGPoint(x: -500, y: -500),
                screens: screens,
                mainScreenIndex: nil
            ),
            0
        )

        // Reposition policy:
        // 1) Hidden panel always repositions to active screen under cursor
        XCTAssertTrue(
            ActiveDisplayResolver.shouldRepositionToActiveScreen(
                hasPositionedOnce: true,
                isPanelVisible: false,
                currentPanelCenter: CGPoint(x: 2000, y: 900),
                activeScreen: external
            )
        )
        // 2) Visible panel on laptop while active screen is external -> repositions to external
        XCTAssertTrue(
            ActiveDisplayResolver.shouldRepositionToActiveScreen(
                hasPositionedOnce: true,
                isPanelVisible: true,
                currentPanelCenter: CGPoint(x: 756, y: 800),
                activeScreen: external
            )
        )
        // 3) Visible panel already dragged on external screen while active screen is still external -> preserve manual drag
        XCTAssertFalse(
            ActiveDisplayResolver.shouldRepositionToActiveScreen(
                hasPositionedOnce: true,
                isPanelVisible: true,
                currentPanelCenter: CGPoint(x: 2900, y: 600),
                activeScreen: external
            )
        )
    }

    @MainActor
    func testAgentCursorPanelHiddenByDefaultUntilStateBecomesVisible() {
        _ = NSApplication.shared
        let state = AppState()
        XCTAssertFalse(state.agentCursorVisible)

        let controller = AgentCursorPanelController(state: state)
        XCTAssertFalse(controller.isPanelVisible, "Agent cursor must stay hidden at launch when agentCursorVisible is false")
        XCTAssertEqual(controller.panelAlphaValue, 0.0, accuracy: 0.001)
        XCTAssertEqual(
            controller.panelFrameSize,
            CGSize(width: 56, height: 64),
            "Arrow-only cursor panel must stay compact without a trailing white companion pill"
        )

        // Setting state.agentCursorVisible = true reveals the cursor reactively
        state.agentCursorVisible = true
        XCTAssertTrue(controller.isPanelVisible)

        // Clearing state.agentCursorVisible hides it again
        state.agentCursorVisible = false
        XCTAssertFalse(controller.isPanelVisible)
    }

    @MainActor
    func testAgentCursorInstantZeroLatencySnapAndClickPressScaleBounce() async throws {
        _ = NSApplication.shared
        let state = AppState()
        let controller = AgentCursorPanelController(state: state)

        // 1. Updating agentCursorTarget snaps panel origin synchronously (0ms) to exact hotspot alignment
        let p1 = CGPoint(x: 240, y: 180)
        state.agentCursorTarget = p1
        state.agentCursorVisible = true
        let expectedOrigin1 = AgentCursorPanelController.panelOrigin(forAppKitTip: cgPointToAppKit(p1))
        XCTAssertEqual(controller.panelFrameOrigin.x, expectedOrigin1.x, accuracy: 0.5)
        XCTAssertEqual(controller.panelFrameOrigin.y, expectedOrigin1.y, accuracy: 0.5)
        XCTAssertEqual(controller.panelAlphaValue, 1.0, accuracy: 0.001)

        // 2. Jumping to a distant coordinate while visible snaps immediately on the same frame (no spring lag)
        let p2 = CGPoint(x: 1180, y: 620)
        state.agentCursorTarget = p2
        let expectedOrigin2 = AgentCursorPanelController.panelOrigin(forAppKitTip: cgPointToAppKit(p2))
        XCTAssertEqual(controller.panelFrameOrigin.x, expectedOrigin2.x, accuracy: 0.5)
        XCTAssertEqual(controller.panelFrameOrigin.y, expectedOrigin2.y, accuracy: 0.5)

        // 3. triggerClickRipple(at:) pulses agentCursorClickPulse & compresses pressScale to 0.82 synchronously,
        // then rebounds cleanly back to 1.0
        let pulseBefore = state.agentCursorClickPulse
        XCTAssertEqual(controller.currentPressScale, 1.0, accuracy: 0.001)
        state.triggerClickRipple(at: p2)
        XCTAssertEqual(state.agentCursorClickPulse, pulseBefore + 1)
        XCTAssertEqual(controller.currentPressScale, 0.82, accuracy: 0.001)
        XCTAssertGreaterThan(controller.currentClickGlowOpacity, 0.5)

        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(controller.currentPressScale, 1.0, accuracy: 0.001)
        XCTAssertEqual(controller.currentClickGlowOpacity, 0.0, accuracy: 0.001)
    }

    func testSkydiveHUDMode4StateResolutionAndStatusPillLabels() {
        // State A: idleCapsule (voice off, not composing, no draft)
        XCTAssertEqual(
            SkydiveHUDMode.resolve(phase: .idle, isVoiceActive: false, isTextComposing: false, hasDraft: false),
            .idleCapsule
        )

        // State B: composing (isTextComposing OR non-empty draft takes precedence over any phase)
        XCTAssertEqual(
            SkydiveHUDMode.resolve(phase: .idle, isVoiceActive: false, isTextComposing: true, hasDraft: false),
            .composing
        )
        XCTAssertEqual(
            SkydiveHUDMode.resolve(phase: .listening, isVoiceActive: true, isTextComposing: true, hasDraft: false),
            .composing
        )
        XCTAssertEqual(
            SkydiveHUDMode.resolve(phase: .working, isVoiceActive: true, isTextComposing: false, hasDraft: true),
            .composing
        )

        // State C: listeningOrb (voice active / listening / muted)
        XCTAssertEqual(
            SkydiveHUDMode.resolve(phase: .listening, isVoiceActive: true, isTextComposing: false, hasDraft: false),
            .listeningOrb
        )
        XCTAssertEqual(
            SkydiveHUDMode.resolve(phase: .muted, isVoiceActive: true, isTextComposing: false, hasDraft: false),
            .listeningOrb
        )
        XCTAssertEqual(
            SkydiveHUDMode.resolve(phase: .idle, isVoiceActive: true, isTextComposing: false, hasDraft: false),
            .listeningOrb
        )

        // State D: workingOrb (thinking / working / responding)
        XCTAssertEqual(
            SkydiveHUDMode.resolve(phase: .thinking, isVoiceActive: false, isTextComposing: false, hasDraft: false),
            .workingOrb
        )
        XCTAssertEqual(
            SkydiveHUDMode.resolve(phase: .working, isVoiceActive: true, isTextComposing: false, hasDraft: false),
            .workingOrb
        )
        XCTAssertEqual(
            SkydiveHUDMode.resolve(phase: .responding, isVoiceActive: true, isTextComposing: false, hasDraft: false),
            .workingOrb
        )

        // Concise status pill labels inside the 29pt micro-pill below the 68pt cloud orb
        XCTAssertEqual(SkydiveHUDMode.statusPillText(phase: .listening, isMuted: false), "Listening")
        XCTAssertEqual(SkydiveHUDMode.statusPillText(phase: .listening, isMuted: true), "Muted")
        XCTAssertEqual(SkydiveHUDMode.statusPillText(phase: .muted, isMuted: true), "Muted")
        XCTAssertEqual(SkydiveHUDMode.statusPillText(phase: .thinking, isMuted: false), "Working")
        XCTAssertEqual(SkydiveHUDMode.statusPillText(phase: .responding, isMuted: false), "Working")
        XCTAssertEqual(SkydiveHUDMode.statusPillText(phase: .working, isMuted: false, statusText: "打开 Teams"), "打开 Teams")
        XCTAssertEqual(SkydiveHUDMode.statusPillText(phase: .working, isMuted: false, statusText: "执行点击…"), "执行点击")
        XCTAssertEqual(SkydiveHUDMode.statusPillText(phase: .working, isMuted: false, statusText: "这是一段超过十二个字符的长动作描述文案"), "Working")
    }

    @MainActor
    func testSkydiveHUD4StateLayoutMetricsAndDynamicComposingWidths() {
        let m = ComposerPanelController.Metrics.self

        // Faithful ChatGPT Skydive / MiniSkydive proportions
        XCTAssertEqual(m.idleCapsuleWidth, 248)
        XCTAssertEqual(m.capsuleHeight, 44)
        XCTAssertEqual(m.orbCoreDiameter, 68)
        XCTAssertEqual(m.statusPillHeight, 29)
        XCTAssertEqual(m.statusPillTopOverlap, 10)
        XCTAssertEqual(m.miniCloudDiameter, 30)
        XCTAssertEqual(m.miniCloudTopOverlap, 6)

        // Dynamic composing widths: 308 -> 346 (>14 chars) -> 384 (>26 chars)
        XCTAssertEqual(ComposerPanelController.composingWidth(for: ""), 308)
        XCTAssertEqual(ComposerPanelController.composingWidth(for: "Open Calendar"), 308)
        XCTAssertEqual(ComposerPanelController.composingWidth(for: "Open Calendar & check"), 346)
        XCTAssertEqual(ComposerPanelController.composingWidth(for: "Open Microsoft Teams and summarize Thursday schedule"), 384)

        let state = AppState()
        state.phase = .idle
        state.isVoiceActive = false
        state.isTextComposing = false
        state.lastError = nil

        // State A: idleCapsule = 248 x 44pt + padding
        let idleSize = ComposerPanelController.panelSize(for: state)
        XCTAssertEqual(idleSize.width, m.idleCapsuleWidth + m.padX * 2, accuracy: 0.5)
        XCTAssertEqual(idleSize.height, m.capsuleHeight + m.padTop + m.padBottom, accuracy: 0.5)

        // State B: composing (voice off) = 308 x 44pt + padding; (voice on) adds hanging 30pt mini cloud (-6pt overlap = +24pt)
        state.isTextComposing = true
        state.phase = .composing
        let composingIdleSize = ComposerPanelController.panelSize(for: state)
        XCTAssertEqual(composingIdleSize.width, m.composingMinWidth + m.padX * 2, accuracy: 0.5)
        XCTAssertEqual(composingIdleSize.height, m.capsuleHeight + m.padTop + m.padBottom, accuracy: 0.5)

        state.isVoiceActive = true
        state.composerText = "帮我打开 Teams 看一下今天下午的会议日程安排以及参会人"
        let composingVoiceLongSize = ComposerPanelController.panelSize(for: state)
        XCTAssertEqual(composingVoiceLongSize.width, m.composingMaxWidth + m.padX * 2, accuracy: 0.5)
        XCTAssertEqual(
            composingVoiceLongSize.height,
            m.capsuleHeight + (m.miniCloudDiameter - m.miniCloudTopOverlap) + m.padTop + m.padBottom,
            accuracy: 0.5
        )

        // State C & D: listeningOrb / workingOrb = 68pt cloud + 29pt micro-pill (-10pt overlap) = 87pt height
        state.composerText = ""
        state.isTextComposing = false
        state.phase = .working
        let workingOrbSize = ComposerPanelController.panelSize(for: state)
        XCTAssertEqual(workingOrbSize.width, m.orbMicroContentWidth + m.padX * 2, accuracy: 0.5)
        XCTAssertEqual(
            workingOrbSize.height,
            (m.orbCoreDiameter + m.statusPillHeight - m.statusPillTopOverlap) + m.padTop + m.padBottom,
            accuracy: 0.5
        )

        // State C with live transcript adds subtle transcript micro-pill underneath
        state.phase = .listening
        state.liveTranscript = "帮我整理当前网页的重点"
        let transcriptOrbSize = ComposerPanelController.panelSize(for: state)
        XCTAssertEqual(transcriptOrbSize.width, m.auxStripWidth + m.padX * 2, accuracy: 0.5)
        XCTAssertEqual(
            transcriptOrbSize.height,
            (m.orbCoreDiameter + m.statusPillHeight - m.statusPillTopOverlap) + m.auxStripSpacing + m.auxStripHeight + m.padTop + m.padBottom,
            accuracy: 0.5
        )
    }

    @MainActor
    func testSkydiveHUDZeroHoverSizeDriftAcrossAll4States() async {
        _ = NSApplication.shared
        let state = AppState()
        let controller = ComposerPanelController(state: state)

        let states: [(name: String, configure: () -> Void)] = [
            ("idleCapsule", {
                state.isVoiceActive = false
                state.isTextComposing = false
                state.composerText = ""
                state.phase = .idle
            }),
            ("listeningOrb", {
                state.isVoiceActive = true
                state.isTextComposing = false
                state.composerText = ""
                state.phase = .listening
            }),
            ("workingOrb", {
                state.isVoiceActive = true
                state.isTextComposing = false
                state.composerText = ""
                state.phase = .working
            }),
            ("composing", {
                state.isVoiceActive = true
                state.isTextComposing = true
                state.composerText = ""
                state.phase = .listening
            })
        ]

        for entry in states {
            entry.configure()
            await Task.yield()
            try? await Task.sleep(nanoseconds: 25_000_000)
            await Task.yield()

            let baselineFrame = controller.panelFrame
            controller.setHoveringForTesting(true)
            XCTAssertTrue(controller.isHoveringControls)
            XCTAssertEqual(controller.panelFrame, baselineFrame, "Hover enter must NEVER resize/move NSPanel in \(entry.name)")

            controller.setHoveringForTesting(false)
            XCTAssertFalse(controller.isHoveringControls)
            XCTAssertEqual(controller.panelFrame, baselineFrame, "Hover exit must NEVER resize/move NSPanel in \(entry.name)")
        }

        controller.hide()
    }

    @MainActor
    func testSkydiveHUDOrbTapStopButtonAndTextComposerLifecycle() async {
        _ = NSApplication.shared
        let state = AppState()
        let controller = ComposerPanelController(state: state)

        var voiceToggleCount = 0
        var interruptCount = 0
        var releaseFocusCount = 0
        var submittedPrompts: [String] = []

        state.onToggleVoice = { voiceToggleCount += 1 }
        state.onInterrupt = { interruptCount += 1 }
        state.onReleaseFocus = { releaseFocusCount += 1 }
        state.onSubmitText = { submittedPrompts.append($0) }
        state.onFocusText = { [weak controller] in
            controller?.focusTextInput()
        }

        // 1) Tapping the 68pt cloud orb enters focused composing mode (never cancels voice/work)
        state.isVoiceActive = true
        state.phase = .listening
        NativeHUDInteraction.handleOrbTap(state: state)
        XCTAssertTrue(state.isTextComposing)
        XCTAssertEqual(SkydiveHUDMode.resolve(for: state), .composing)
        XCTAssertEqual(voiceToggleCount, 0)
        XCTAssertEqual(interruptCount, 0)
        NativeHUDInteraction.dismissTextComposing(state: state, clearDraft: true)
        XCTAssertFalse(state.isTextComposing)
        XCTAssertEqual(SkydiveHUDMode.resolve(for: state), .listeningOrb)

        // 2) Tapping solid Stop button while listening/muted stops voice; while working/thinking interrupts task
        state.isVoiceActive = true
        state.phase = .listening
        NativeHUDInteraction.handleStopButtonTap(state: state)
        XCTAssertEqual(voiceToggleCount, 1)
        XCTAssertEqual(interruptCount, 0)

        state.phase = .working
        NativeHUDInteraction.handleStopButtonTap(state: state)
        XCTAssertEqual(interruptCount, 1)

        state.phase = .thinking
        NativeHUDInteraction.handleStopButtonTap(state: state)
        XCTAssertEqual(interruptCount, 2)

        // 3) ⌥K (focusTextInput) expands composing capsule (308pt) and dynamically grows with text while preserving midX/maxY
        state.isVoiceActive = false
        state.phase = .idle
        controller.setHoveringForTesting(true)
        controller.focusTextInput()
        await Task.yield()
        try? await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertTrue(state.isTextComposing)
        XCTAssertEqual(state.phase, .composing)
        XCTAssertFalse(controller.isHoveringControls)
        XCTAssertEqual(
            controller.panelFrame.width,
            ComposerPanelController.Metrics.composingMinWidth + ComposerPanelController.Metrics.padX * 2,
            accuracy: 0.5
        )

        // Empty/whitespace submit is ignored and keeps composer open
        state.composerText = "   \n  "
        XCTAssertFalse(NativeHUDInteraction.submitComposerText(state: state))
        XCTAssertTrue(state.isTextComposing)
        XCTAssertTrue(submittedPrompts.isEmpty)

        // Non-empty submit submits text, releases focus, and returns cleanly to idleCapsule (248pt) with zero drift
        let preSubmitMidX = controller.panelFrame.midX
        let preSubmitMaxY = controller.panelFrame.maxY
        state.composerText = "总结当前屏幕重点"
        XCTAssertTrue(NativeHUDInteraction.submitComposerText(state: state))
        await Task.yield()
        try? await Task.sleep(nanoseconds: 320_000_000)
        await Task.yield()
        XCTAssertEqual(submittedPrompts, ["总结当前屏幕重点"])
        XCTAssertEqual(state.composerText, "")
        XCTAssertFalse(state.isTextComposing)
        XCTAssertEqual(state.phase, .idle)
        XCTAssertEqual(SkydiveHUDMode.resolve(for: state), .idleCapsule)
        XCTAssertGreaterThanOrEqual(releaseFocusCount, 1)
        XCTAssertEqual(
            controller.panelFrame.width,
            ComposerPanelController.Metrics.idleCapsuleWidth + ComposerPanelController.Metrics.padX * 2,
            accuracy: 0.5
        )
        XCTAssertEqual(controller.panelFrame.midX, preSubmitMidX, accuracy: 0.5)
        XCTAssertEqual(controller.panelFrame.maxY, preSubmitMaxY, accuracy: 0.5)

        // 4) Escape collapses text composing without interrupting active background work
        state.phase = .working
        controller.focusTextInput()
        XCTAssertTrue(state.isTextComposing)
        let interruptsBeforeEsc = interruptCount
        controller.handleEscapeForTesting()
        XCTAssertFalse(state.isTextComposing)
        XCTAssertEqual(state.phase, .working)
        XCTAssertEqual(interruptCount, interruptsBeforeEsc, "First Escape should dismiss text input rather than cancel active work")

        // Second Escape while not composing interrupts active work
        controller.handleEscapeForTesting()
        XCTAssertEqual(interruptCount, interruptsBeforeEsc + 1)

        controller.hide()
    }
}
