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

        let state = AppState()
        let initialTrigger = state.submitInkTrigger
        state.triggerSubmittedInk()
        XCTAssertEqual(state.submitInkTrigger, initialTrigger + 1)
        state.triggerSubmittedInk()
        XCTAssertEqual(state.submitInkTrigger, initialTrigger + 2)
    }

    func testVoiceHotkeyDefaultAndEnvConfigOverrides() {
        // Default: Option + Shift + Space (⌥⇧Space) — avoids native ChatGPT Skydive (⌥Space) & macOS input switch (⌃Space)
        let defaultConfig = EnvConfig(values: [:])
        XCTAssertEqual(defaultConfig.voiceHotkey.keyCode, UInt32(kVK_Space))
        XCTAssertEqual(defaultConfig.voiceHotkey.carbonModifiers, UInt32(optionKey | shiftKey))
        XCTAssertEqual(defaultConfig.voiceHotkeyDisplayLabel, "⌥⇧Space")
        XCTAssertEqual(defaultConfig.voiceHotkey.normalizedRaw, "opt+shift+space")

        // Flexible text & symbol inputs
        let humanReadable = EnvConfig(values: ["SKYDIVE_VOICE_HOTKEY": "Option + Shift + Space"])
        XCTAssertEqual(humanReadable.voiceHotkey, VoiceHotkeySpec.defaultSpec)

        let symbolInput = EnvConfig(values: ["SKYDIVE_VOICE_HOTKEY": "⌥⇧Space"])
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

        // Invalid or bare-key values fall back safely to default ⌥⇧Space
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
        XCTAssertTrue((defaultMenuBar.voiceMenuTitle ?? "").contains("⌥⇧Space"))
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
        XCTAssertTrue(defaultMic.helpText.contains("⌥⇧Space"))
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
}
