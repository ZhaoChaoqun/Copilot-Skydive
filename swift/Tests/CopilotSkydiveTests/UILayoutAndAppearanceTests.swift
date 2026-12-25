import AppKit
import Carbon
import Combine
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
        XCTAssertEqual(permissionsWindow.level, xctestHiddenOverlayWindowLevel)
        XCTAssertTrue(permissionsWindow.isExcludedFromWindowsMenu)
        XCTAssertEqual(permissionsController.hostingViewSizingOptions, [])
        permissionsController.close()

        let notesController = NotesWindowController(state: state)
        let notesWindow = notesController.ensureWindow()
        XCTAssertNil(
            notesWindow.appearance?.name,
            "NotesWindow must follow adaptive system Light/Dark appearance over LiquidGlassBackground"
        )
        XCTAssertEqual(notesWindow.level, xctestHiddenOverlayWindowLevel)
        XCTAssertTrue(notesWindow.isExcludedFromWindowsMenu)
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

    func testSkydiveHUDModeBlossomResolutionZeroCrystalPNGsAndZeroFPSBuilder() throws {
        // State A: idleCapsule (voice off, not composing) — 0 FPS capsule (`blossomProgress == 0.0`)
        XCTAssertEqual(
            SkydiveHUDMode.resolve(phase: .idle, isVoiceActive: false, isTextComposing: false),
            .idleCapsule
        )
        XCTAssertEqual(
            SkydiveHUDMode.resolve(phase: .muted, isVoiceActive: false, isTextComposing: false),
            .idleCapsule
        )
        XCTAssertFalse(SkydiveHUDMode.idleCapsule.isBlossomMode)
        XCTAssertEqual(SkydiveHUDMode.idleCapsule.blossomProgress, 0.0, accuracy: 1e-6)

        // State B: composing (`isTextComposing` or `.composing` phase; preserved draft does NOT trap HUD in composing)
        XCTAssertEqual(
            SkydiveHUDMode.resolve(phase: .idle, isVoiceActive: false, isTextComposing: true),
            .composing
        )
        XCTAssertEqual(
            SkydiveHUDMode.resolve(phase: .listening, isVoiceActive: true, isTextComposing: true),
            .composing
        )
        XCTAssertEqual(
            SkydiveHUDMode.resolve(phase: .working, isVoiceActive: true, isTextComposing: false, hasDraft: true),
            .workingBlossom,
            "Preserved draft after Esc must NOT trap HUD in composing"
        )
        XCTAssertFalse(SkydiveHUDMode.composing.isBlossomMode)
        XCTAssertEqual(SkydiveHUDMode.composing.blossomProgress, 0.0, accuracy: 1e-6)

        // State C: listeningBlossom (voice active / listening / muted) -> 6-petal Blossom (`blossomProgress == 1.0`)
        XCTAssertEqual(
            SkydiveHUDMode.resolve(phase: .listening, isVoiceActive: true, isTextComposing: false),
            .listeningBlossom
        )
        XCTAssertEqual(
            SkydiveHUDMode.resolve(phase: .muted, isVoiceActive: true, isTextComposing: false),
            .listeningBlossom
        )
        XCTAssertEqual(
            SkydiveHUDMode.resolve(phase: .idle, isVoiceActive: true, isTextComposing: false),
            .listeningBlossom
        )
        XCTAssertTrue(SkydiveHUDMode.listeningBlossom.isBlossomMode)
        XCTAssertEqual(SkydiveHUDMode.listeningBlossom.blossomProgress, 1.0, accuracy: 1e-6)
        XCTAssertFalse(SkydiveHUDMode.isMutedBlossom(mode: .listeningBlossom, phase: .listening, isMuted: false))
        XCTAssertTrue(SkydiveHUDMode.isMutedBlossom(mode: .listeningBlossom, phase: .listening, isMuted: true))
        XCTAssertTrue(SkydiveHUDMode.isMutedBlossom(mode: .listeningBlossom, phase: .muted, isMuted: false))

        // State D: workingBlossom (thinking / working / responding) -> 6-petal Working Blossom (`blossomProgress == 1.0`)
        XCTAssertEqual(
            SkydiveHUDMode.resolve(phase: .thinking, isVoiceActive: false, isTextComposing: false),
            .workingBlossom
        )
        XCTAssertEqual(
            SkydiveHUDMode.resolve(phase: .working, isVoiceActive: true, isTextComposing: false),
            .workingBlossom
        )
        XCTAssertEqual(
            SkydiveHUDMode.resolve(phase: .responding, isVoiceActive: true, isTextComposing: false),
            .workingBlossom
        )
        XCTAssertTrue(SkydiveHUDMode.workingBlossom.isBlossomMode)
        XCTAssertEqual(SkydiveHUDMode.workingBlossom.blossomProgress, 1.0, accuracy: 1e-6)
        XCTAssertFalse(SkydiveHUDMode.isMutedBlossom(mode: .workingBlossom, phase: .working, isMuted: true))

        // ComposerBlossomStateBuilder guarantees TRUE 0 FPS in Idle, Composing, Muted, Silent/Noise-Floor, and ReduceMotion Working
        let capsuleSize = CGSize(width: 248, height: 44)
        let settledIdle = ComposerBlossomStateBuilder.resolve(
            mode: .idleCapsule, isMuted: false, isHovering: false, isPressed: false,
            isVoiceDormant: false, isCapsuleDormant: true, capsuleSize: capsuleSize,
            voiceLevel: 0.4, reduceMotion: false, isDarkAppearance: false
        )
        XCTAssertEqual(settledIdle.blossomProgress, 0.0)
        XCTAssertTrue(settledIdle.isDormant)
        XCTAssertEqual(BlossomFrameCadence.resolve(state: settledIdle), .paused)

        let settledComposing = ComposerBlossomStateBuilder.resolve(
            mode: .composing, isMuted: false, isHovering: false, isPressed: false,
            isVoiceDormant: false, isCapsuleDormant: true, capsuleSize: CGSize(width: 340, height: 62),
            voiceLevel: 0.5, reduceMotion: false, isDarkAppearance: true
        )
        XCTAssertEqual(settledComposing.blossomProgress, 0.0)
        XCTAssertTrue(settledComposing.isDormant)
        XCTAssertEqual(BlossomFrameCadence.resolve(state: settledComposing), .paused)

        // Reverse morph (Blossom -> Capsule) keeps isCapsuleDormant = false on frame 0 so 120fps morph plays cleanly
        let morphingBack = ComposerBlossomStateBuilder.resolve(
            mode: .idleCapsule, isMuted: false, isHovering: false, isPressed: false,
            isVoiceDormant: false, isCapsuleDormant: false, capsuleSize: capsuleSize,
            voiceLevel: 0.0, reduceMotion: false, isDarkAppearance: false
        )
        XCTAssertFalse(morphingBack.isDormant)
        XCTAssertEqual(BlossomFrameCadence.resolve(state: morphingBack, isMorphing: true), .interactive)

        // Under Reduce Motion, reverse morph snaps immediately to dormant 0 FPS
        let reducedMorphBack = ComposerBlossomStateBuilder.resolve(
            mode: .idleCapsule, isMuted: false, isHovering: false, isPressed: false,
            isVoiceDormant: false, isCapsuleDormant: false, capsuleSize: capsuleSize,
            voiceLevel: 0.0, reduceMotion: true, isDarkAppearance: false
        )
        XCTAssertTrue(reducedMorphBack.isDormant)
        XCTAssertEqual(BlossomFrameCadence.resolve(state: reducedMorphBack, isMorphing: true), .paused)

        // Silent listening at realistic hardware mic noise floor (0.002) and Muted listening both pause at 0 FPS
        let silentNoiseListening = ComposerBlossomStateBuilder.resolve(
            mode: .listeningBlossom, isMuted: false, isHovering: false, isPressed: false,
            isVoiceDormant: false, isCapsuleDormant: false, capsuleSize: capsuleSize,
            voiceLevel: 0.002, reduceMotion: false, isDarkAppearance: false
        )
        XCTAssertEqual(BlossomFrameCadence.resolve(state: silentNoiseListening), .paused)

        let mutedListening = ComposerBlossomStateBuilder.resolve(
            mode: .listeningBlossom, isMuted: true, isHovering: false, isPressed: false,
            isVoiceDormant: false, isCapsuleDormant: false, capsuleSize: capsuleSize,
            voiceLevel: 0.6, reduceMotion: false, isDarkAppearance: false
        )
        XCTAssertEqual(mutedListening.voiceLevel, 0.0)
        XCTAssertEqual(BlossomFrameCadence.resolve(state: mutedListening), .paused)

        // Far-field (0.012) & near-field (0.06) speech wake Listening cleanly
        for speechRMS: Float in [0.008, 0.012, 0.06] {
            let speaking = ComposerBlossomStateBuilder.resolve(
                mode: .listeningBlossom, isMuted: false, isHovering: false, isPressed: false,
                isVoiceDormant: false, isCapsuleDormant: false, capsuleSize: capsuleSize,
                voiceLevel: speechRMS, reduceMotion: false, isDarkAppearance: false
            )
            XCTAssertEqual(BlossomFrameCadence.resolve(state: speaking), .active)
        }

        // Retired crystal orb PNGs must no longer exist in the repository
        let swiftDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: swiftDir.appendingPathComponent("Sources/CopilotSkydive/Resources/skydive_listening.png").path)
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: swiftDir.appendingPathComponent("Sources/CopilotSkydive/Resources/skydive_responding.png").path)
        )
    }

    @MainActor
    func testSkydiveHUDHybridLayoutMetricsPadTopSkirtSafetyMultiLineGrowthAndErrorMicroPill() {
        let m = ComposerPanelController.Metrics.self

        // Capsule & 6-petal Blossom proportions
        XCTAssertEqual(m.idleCapsuleWidth, 248)
        XCTAssertEqual(m.capsuleHeight, 44)
        XCTAssertEqual(m.orbCoreDiameter, 68)
        XCTAssertEqual(m.orbCloseDiameter, 18)
        XCTAssertGreaterThanOrEqual(m.padTop, 24, "padTop must be >= 24pt so 68pt Blossom + 1.08 AA skirt + SubmittedInk drift never clip")
        XCTAssertEqual(m.padTop, m.padX)
        XCTAssertEqual(m.padTop, m.padBottom)

        // Mathematical AA skirt clearance check: padTop + diameter/2 > (diameter/2) * 1.08
        let topClearance = m.padTop + m.orbCoreDiameter * 0.5
        let skirtRadius = (m.orbCoreDiameter * 0.5) * 1.08
        XCTAssertGreaterThan(topClearance, skirtRadius)

        // Real glyph-measured GrowingComposerMetrics widths (308..384pt) and multi-line vertical growth (44pt -> 4 lines -> scroll)
        XCTAssertEqual(ComposerPanelController.composingWidth(for: ""), 308)
        XCTAssertEqual(ComposerPanelController.composingHeight(for: ""), 44)
        XCTAssertEqual(ComposerPanelController.composingWidth(for: "Open Calendar"), 308)
        let midLineWidth = ComposerPanelController.composingWidth(for: "Open System Settings and check display layout")
        XCTAssertGreaterThan(midLineWidth, 308)
        XCTAssertLessThan(midLineWidth, 384)
        let maxLine = "Open System Settings and check multi-display layout arrangement"
        XCTAssertEqual(ComposerPanelController.composingWidth(for: maxLine), 384)
        let twoLines = "第一行\n第二行"
        let fourLines = "Line 1\nLine 2\nLine 3\nLine 4"
        let sixLines = "Line 1\nLine 2\nLine 3\nLine 4\nLine 5\nLine 6"
        let layout2 = ComposerPanelController.composingLayout(for: twoLines)
        let layout4 = ComposerPanelController.composingLayout(for: fourLines)
        let layout6 = ComposerPanelController.composingLayout(for: sixLines)
        XCTAssertGreaterThan(layout2.height, 44)
        XCTAssertGreaterThan(layout4.height, layout2.height)
        XCTAssertEqual(layout6.height, layout4.height, "Height caps at 4 visible lines and switches to internal vertical scroll")
        XCTAssertTrue(layout6.isScrollable)

        let state = AppState()
        state.phase = .idle
        state.isVoiceActive = false
        state.isTextComposing = false
        state.lastError = nil

        // State A: idleCapsule = 248 x 44pt + padding
        let idleSize = ComposerPanelController.panelSize(for: state)
        XCTAssertEqual(idleSize.width, m.idleCapsuleWidth + m.padX * 2, accuracy: 0.5)
        XCTAssertEqual(idleSize.height, m.capsuleHeight + m.padTop + m.padBottom, accuracy: 0.5)

        // State B: composing expands both horizontally (308..384pt) and vertically (up to 4 lines) synchronously
        let controller = ComposerPanelController(state: state)
        defer { controller.hide() }
        state.isTextComposing = true
        state.phase = .composing
        let composingIdleSize = ComposerPanelController.panelSize(for: state)
        XCTAssertEqual(composingIdleSize.width, m.composingMinWidth + m.padX * 2, accuracy: 0.5)
        XCTAssertEqual(composingIdleSize.height, m.capsuleHeight + m.padTop + m.padBottom, accuracy: 0.5)

        state.isVoiceActive = true
        state.composerText = "请帮我检查今天下午的会议日程安排\n第二行补充说明\n第三行任务细节"
        let expectedMultiLine = ComposerPanelController.composingLayout(for: state.composerText)
        let composingMultiSize = ComposerPanelController.panelSize(for: state)
        XCTAssertEqual(composingMultiSize.width, expectedMultiLine.width + m.padX * 2, accuracy: 0.5)
        XCTAssertEqual(composingMultiSize.height, expectedMultiLine.height + m.padTop + m.padBottom, accuracy: 0.5)
        // Synchronous panel expansion prevents multi-line clipping
        XCTAssertEqual(controller.panelFrame.height, composingMultiSize.height, accuracy: 0.5)

        // State C & D: Listening, Muted, and Working all share the exact fixed 68pt Blossom geometry
        let expectedFixedBlossomSize = CGSize(
            width: m.orbCoreDiameter + m.padX * 2,
            height: m.orbCoreDiameter + m.padTop + m.padBottom
        )
        state.composerText = ""
        state.isTextComposing = false
        state.phase = .working
        XCTAssertEqual(ComposerPanelController.panelSize(for: state), expectedFixedBlossomSize)

        state.phase = .listening
        state.isMuted = false
        state.liveTranscript = "帮我整理当前网页的重点"
        XCTAssertEqual(ComposerPanelController.panelSize(for: state), expectedFixedBlossomSize)

        state.phase = .muted
        state.isMuted = true
        XCTAssertEqual(ComposerPanelController.panelSize(for: state), expectedFixedBlossomSize)

        // Temporary errorMicroPill is preserved when lastError is non-empty and snaps back cleanly when cleared
        state.lastError = "未获取到麦克风权限"
        let errorSize = ComposerPanelController.panelSize(for: state)
        XCTAssertEqual(errorSize.width, m.auxStripWidth + m.padX * 2, accuracy: 0.5)
        XCTAssertEqual(
            errorSize.height,
            m.orbCoreDiameter + m.auxStripSpacing + m.auxStripHeight + m.padTop + m.padBottom,
            accuracy: 0.5
        )
        state.lastError = nil
        XCTAssertEqual(ComposerPanelController.panelSize(for: state), expectedFixedBlossomSize)
    }

    @MainActor
    func testSkydiveHUDZeroHoverSizeDriftAcrossAllHybridStates() async {
        _ = NSApplication.shared
        let state = AppState()
        let controller = ComposerPanelController(state: state)

        let states: [(name: String, configure: () -> Void)] = [
            ("idleCapsule", {
                state.isVoiceActive = false
                state.isMuted = false
                state.isTextComposing = false
                state.composerText = ""
                state.phase = .idle
            }),
            ("listeningOrb", {
                state.isVoiceActive = true
                state.isMuted = false
                state.isTextComposing = false
                state.composerText = ""
                state.phase = .listening
            }),
            ("mutedOrb", {
                state.isVoiceActive = true
                state.isMuted = true
                state.isTextComposing = false
                state.composerText = ""
                state.phase = .muted
            }),
            ("workingOrb", {
                state.isVoiceActive = true
                state.isMuted = false
                state.isTextComposing = false
                state.composerText = ""
                state.phase = .working
            }),
            ("composing", {
                state.isVoiceActive = true
                state.isMuted = false
                state.isTextComposing = true
                state.composerText = ""
                state.phase = .listening
            })
        ]

        var listeningFrame: NSRect?
        for entry in states {
            entry.configure()
            await Task.yield()
            try? await Task.sleep(nanoseconds: 25_000_000)
            await Task.yield()

            let baselineFrame = controller.panelFrame
            if entry.name == "listeningOrb" {
                listeningFrame = baselineFrame
            } else if entry.name == "mutedOrb" || entry.name == "workingOrb", let lf = listeningFrame {
                XCTAssertEqual(baselineFrame, lf, "Listening / Muted / Working B1 orb panel frame must stay invariant")
            }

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
    func testSkydiveHUDHybridOrbTapComposingFocusAndEscapeLifecycle() async {
        _ = NSApplication.shared
        let state = AppState()
        let controller = ComposerPanelController(state: state)

        var voiceToggleCount = 0
        var interruptCount = 0
        var releaseFocusCount = 0
        var submittedPrompts: [String] = []

        state.onToggleVoice = {
            voiceToggleCount += 1
            if state.isVoiceActive {
                state.isVoiceActive = false
                state.isMuted = false
                state.phase = .idle
            } else {
                state.isVoiceActive = true
                state.phase = .listening
            }
        }
        state.onInterrupt = {
            interruptCount += 1
            state.phase = state.isVoiceActive ? (state.isMuted ? .muted : .listening) : .idle
        }
        state.onReleaseFocus = { [weak controller] in
            releaseFocusCount += 1
            controller?.releaseFocusAndRestoreExternalApp()
        }
        state.onSubmitText = { submittedPrompts.append($0) }
        state.onFocusText = { [weak controller] in
            controller?.focusTextInput()
        }

        // Initially non-key in Idle capsule
        XCTAssertEqual(SkydiveHUDMode.resolve(for: state), .idleCapsule)
        XCTAssertFalse(controller.panelCanBecomeKey, "FloatingKeyPanel must stay non-key in Idle capsule")

        // 1) Clicking B1 Listening orb stops voice and expands back to Idle capsule
        state.isVoiceActive = true
        state.isMuted = false
        state.phase = .listening
        XCTAssertEqual(SkydiveHUDMode.resolve(for: state), .listeningOrb)
        XCTAssertFalse(controller.panelCanBecomeKey, "FloatingKeyPanel must stay non-key in Listening orb")
        NativeHUDInteraction.handleOrbTap(state: state)
        XCTAssertEqual(voiceToggleCount, 1)
        XCTAssertEqual(interruptCount, 0)
        XCTAssertFalse(state.isVoiceActive)
        XCTAssertEqual(SkydiveHUDMode.resolve(for: state), .idleCapsule)

        // 2) Clicking Muted Blossom stops voice cleanly and reverses back to Idle capsule
        state.isVoiceActive = true
        state.isMuted = true
        state.phase = .muted
        XCTAssertTrue(SkydiveHUDMode.isMutedBlossom(for: state))
        NativeHUDInteraction.handleOrbTap(state: state)
        XCTAssertEqual(voiceToggleCount, 2)
        XCTAssertFalse(state.isVoiceActive)
        XCTAssertEqual(SkydiveHUDMode.resolve(for: state), .idleCapsule)

        // 3) Clicking Working Blossom interrupts immediately: returns to Listening if voice active, else Idle capsule
        state.isVoiceActive = true
        state.isMuted = false
        state.phase = .working
        XCTAssertEqual(SkydiveHUDMode.resolve(for: state), .workingBlossom)
        NativeHUDInteraction.handleOrbTap(state: state)
        XCTAssertEqual(interruptCount, 1)
        XCTAssertEqual(SkydiveHUDMode.resolve(for: state), .listeningBlossom)

        state.isVoiceActive = false
        state.phase = .thinking
        NativeHUDInteraction.handleOrbTap(state: state)
        XCTAssertEqual(interruptCount, 2)
        XCTAssertEqual(SkydiveHUDMode.resolve(for: state), .idleCapsule)

        // 4) ⌥K (focusTextInput) opens Composing capsule even while voice is active; Esc preserves draft!
        state.isVoiceActive = true
        state.phase = .listening
        controller.focusTextInput()
        await Task.yield()
        try? await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertTrue(state.isTextComposing)
        XCTAssertTrue(controller.panelCanBecomeKey, "FloatingKeyPanel must become key while Composing")
        XCTAssertEqual(SkydiveHUDMode.resolve(for: state), .composing)
        state.composerText = "未发送的草稿"
        controller.handleEscapeForTesting()
        XCTAssertFalse(state.isTextComposing)
        XCTAssertFalse(controller.panelCanBecomeKey, "Esc cancelling Composing must restore non-key state")
        XCTAssertEqual(state.composerText, "未发送的草稿", "Esc must dismiss composing while preserving unsent draft")
        XCTAssertEqual(SkydiveHUDMode.resolve(for: state), .listeningBlossom)
        state.composerText = ""

        // 5) ⌥K from Idle expands composing capsule (308pt), Enter triggers SubmittedInkSnapshot + releases focus by default
        state.isVoiceActive = false
        state.phase = .idle
        XCTAssertFalse(state.keepFocusAfterSubmit, "keepFocusAfterSubmit must default to false so external app focus restores cleanly")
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

        // Non-empty submit triggers SubmittedInkSnapshot with full sourceWidth, releases focus, and returns cleanly without anchor drift
        let preSubmitMidX = controller.panelFrame.midX
        let preSubmitMaxY = controller.panelFrame.maxY
        state.composerText = "总结当前屏幕重点"
        XCTAssertTrue(NativeHUDInteraction.submitComposerText(state: state))
        XCTAssertEqual(controller.latestSubmittedInkSnapshotForTesting?.text, "总结当前屏幕重点")
        XCTAssertEqual(controller.latestSubmittedInkSnapshotForTesting?.sourceWidth ?? 0, 308, accuracy: 0.5)
        let settledToIdle = await waitUntil(timeoutSeconds: 1.5) { @MainActor in
            controller.activeTransitionEnvelopeForTesting == nil
                && abs(controller.panelFrame.width - (ComposerPanelController.Metrics.idleCapsuleWidth + ComposerPanelController.Metrics.padX * 2)) < 0.5
        }
        XCTAssertTrue(settledToIdle)
        XCTAssertEqual(submittedPrompts, ["总结当前屏幕重点"])
        XCTAssertEqual(state.composerText, "")
        XCTAssertFalse(state.isTextComposing)
        XCTAssertFalse(controller.panelCanBecomeKey)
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

        // 5b) keepFocusAfterSubmit = true retains composing focus across submit while still triggering SubmittedInkSnapshot
        state.keepFocusAfterSubmit = true
        defer { state.keepFocusAfterSubmit = false }
        controller.focusTextInput()
        let releaseCountBeforeKeepFocus = releaseFocusCount
        state.composerText = "连续第二条指令"
        XCTAssertTrue(NativeHUDInteraction.submitComposerText(state: state))
        XCTAssertTrue(state.isTextComposing, "keepFocusAfterSubmit=true must keep composing open after submit")
        XCTAssertEqual(releaseFocusCount, releaseCountBeforeKeepFocus, "keepFocusAfterSubmit=true must not release focus")
        XCTAssertEqual(controller.latestSubmittedInkSnapshotForTesting?.text, "连续第二条指令")
        XCTAssertEqual(submittedPrompts, ["总结当前屏幕重点", "连续第二条指令"])
        controller.handleEscapeForTesting()

        // 6) Single Escape collapses text composing without interrupting active background work
        //    (background Working interrupt uses double-Esc via PhysicalInputMonitor, not panel cancelOperation)
        state.phase = .working
        controller.focusTextInput()
        XCTAssertTrue(state.isTextComposing)
        let interruptsBeforeEsc = interruptCount
        controller.handleEscapeForTesting()
        XCTAssertFalse(state.isTextComposing)
        XCTAssertFalse(controller.panelCanBecomeKey)
        XCTAssertEqual(state.phase, .working)
        XCTAssertEqual(interruptCount, interruptsBeforeEsc, "Single Escape dismisses text input without cancelling active work")

        // When not composing, single panel Escape does NOT interrupt background work (double-Esc handles it)
        controller.handleEscapeForTesting()
        XCTAssertEqual(interruptCount, interruptsBeforeEsc)

        controller.hide()
    }

    @MainActor
    func testAudioMeterModelIsolationSilenceDeadbandAndBackwardCompatibility() {
        let state = AppState()
        var appStateInvalidations = 0
        var meterInvalidations = 0
        var cancellables = Set<AnyCancellable>()

        state.objectWillChange
            .sink { appStateInvalidations += 1 }
            .store(in: &cancellables)
        state.audioMeter.objectWillChange
            .sink { meterInvalidations += 1 }
            .store(in: &cancellables)

        // 1) Near-zero room silence (< 0.005) clamps cleanly to 0.0 with ZERO invalidations
        for level: Float in [0.0, 0.0004, 0.002, 0.0049, -0.1, .nan] {
            XCTAssertFalse(state.audioMeter.update(rms: level, peak: level))
            XCTAssertEqual(state.audioRMS, 0.0, accuracy: 1e-6)
            XCTAssertEqual(state.audioPeak, 0.0, accuracy: 1e-6)
        }
        XCTAssertEqual(meterInvalidations, 0, "Repeated silent updates must emit 0 AudioMeterModel broadcasts")
        XCTAssertEqual(appStateInvalidations, 0, "Audio meter updates must NEVER invalidate top-level AppState")
        XCTAssertEqual(state.audioMeter.publishCount, 0)

        // 2) Live speech wakes audioMeter atomically (1 broadcast for both rms & peak), still 0 AppState broadcasts
        XCTAssertTrue(state.audioMeter.update(rms: 0.24, peak: 0.48))
        XCTAssertEqual(state.audioRMS, 0.24, accuracy: 1e-5)
        XCTAssertEqual(state.audioPeak, 0.48, accuracy: 1e-5)
        XCTAssertEqual(meterInvalidations, 1)
        XCTAssertEqual(appStateInvalidations, 0)

        // 3) Sub-epsilon jitter (< 0.002) is deduplicated cleanly
        XCTAssertFalse(state.audioMeter.update(rms: 0.241, peak: 0.481))
        XCTAssertEqual(meterInvalidations, 1)

        // 4) Backward-compatible `state.audioRMS` / `state.audioPeak` setters route through audioMeter without firing AppState;
        //    `audioPeak`-only updates never emit `objectWillChange` because no SwiftUI view reads `audioPeak`.
        state.audioRMS = 0.52
        XCTAssertEqual(state.audioMeter.audioRMS, 0.52, accuracy: 1e-5)
        XCTAssertEqual(meterInvalidations, 2)
        XCTAssertEqual(appStateInvalidations, 0, "Backward-compatible state.audioRMS writes must not fire AppState.objectWillChange")

        state.audioPeak = 0.78
        XCTAssertEqual(state.audioMeter.audioPeak, 0.78, accuracy: 1e-5)
        XCTAssertEqual(meterInvalidations, 2, "audioPeak-only updates must NOT fire AudioMeterModel.objectWillChange")
        XCTAssertFalse(state.audioMeter.update(rms: 0.52, peak: 0.96))
        XCTAssertEqual(state.audioPeak, 0.96, accuracy: 1e-5)
        XCTAssertEqual(meterInvalidations, 2, "Peak fluctuations with unchanged RMS must not invalidate SwiftUI views")
        XCTAssertFalse(
            AudioMeterModel.evaluateUpdate(previousRMS: 0.0, previousPeak: 0.0, rawRMS: 0.0, rawPeak: 0.42).shouldPublish,
            "Peak-only spike while RMS stays 0.0 must be suppressed by evaluateUpdate / AudioMeterDispatchGate"
        )

        // 5) Falling back into silence deadband publishes ONCE to settle to 0.0, then stays completely silent
        XCTAssertTrue(state.audioMeter.update(rms: 0.003, peak: 0.004))
        XCTAssertEqual(state.audioRMS, 0.0, accuracy: 1e-6)
        XCTAssertEqual(state.audioPeak, 0.0, accuracy: 1e-6)
        XCTAssertEqual(meterInvalidations, 3)

        XCTAssertFalse(state.audioMeter.update(rms: 0.002, peak: 0.35))
        XCTAssertEqual(meterInvalidations, 3)
        XCTAssertEqual(appStateInvalidations, 0)
    }

    @MainActor
    func testBlossomStatusPillPresentationControlsHitTestingAndUnmuteVsStop() async throws {
        _ = NSApplication.shared
        let suiteName = "skydive.statuspill.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let state = AppState(userDefaults: defaults)
        let controller = ComposerPanelController(state: state)
        defer { controller.hide() }

        var unmuteCalls = 0
        var stopVoiceCalls = 0
        var interruptCalls = 0
        state.onToggleMute = {
            unmuteCalls += 1
            state.isMuted.toggle()
            state.phase = state.isMuted ? .muted : .listening
        }
        state.onToggleVoice = {
            stopVoiceCalls += 1
            state.isVoiceActive = false
            state.isMuted = false
            state.phase = .idle
        }
        state.onInterrupt = {
            interruptCalls += 1
            state.phase = state.isVoiceActive ? (state.isMuted ? .muted : .listening) : .idle
        }

        // 1. Idle & Composing hide both status pill panels completely.
        controller.show()
        await Task.yield()
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.mode, .hidden)
        XCTAssertFalse(controller.isStatusPillVisibleForTesting)
        XCTAssertFalse(controller.isStatusControlsVisibleForTesting)

        // 2. Listening shows minimalist "Listening" + always-visible Stop circle (NEVER raw ASR text).
        state.isVoiceActive = true
        state.isMuted = false
        state.phase = .listening
        state.transcriptFeedback.showListeningPartial("不要把转写显示在花瓣下面")
        await Task.yield()
        let listeningPres = controller.currentStatusPillPresentationForTesting
        XCTAssertEqual(listeningPres.mode, .listening)
        XCTAssertEqual(listeningPres.label, "Listening")
        XCTAssertTrue(listeningPres.showsStopButton)
        XCTAssertFalse(listeningPres.showsUnmuteButton)
        XCTAssertTrue(controller.isStatusPillVisibleForTesting)
        XCTAssertTrue(controller.isStatusControlsVisibleForTesting)

        // Controls panel hit-testing: ONLY the circular Stop button hits; corners/outside return nil.
        let listeningMetrics = controller.currentStatusPillMetricsForTesting
        XCTAssertEqual(
            controller.statusControlsPanelForTesting.frame.size,
            CGSize(width: BlossomStatusPillLayout.controlDiameter, height: BlossomStatusPillLayout.controlDiameter)
        )
        let stopCenter = CGPoint(x: listeningMetrics.stopRectInControls.midX, y: listeningMetrics.stopRectInControls.midY)
        XCTAssertTrue(BlossomStatusPillLayout.isPointInInteractiveControl(stopCenter, metrics: listeningMetrics))
        XCTAssertNotNil(controller.hitTestStatusControlsForTesting(localPoint: stopCenter))
        XCTAssertFalse(BlossomStatusPillLayout.isPointInInteractiveControl(CGPoint(x: 0.5, y: 0.5), metrics: listeningMetrics))
        XCTAssertNil(controller.hitTestStatusControlsForTesting(localPoint: CGPoint(x: 0.5, y: 0.5)))
        XCTAssertNil(controller.hitTestStatusControlsForTesting(localPoint: CGPoint(x: -10, y: 10)))

        // 3. Muted shows "Muted" + distinct Unmute AND Stop controls (inter-button gap passes through).
        state.isMuted = true
        state.phase = .muted
        await Task.yield()
        let mutedPres = controller.currentStatusPillPresentationForTesting
        XCTAssertEqual(mutedPres.mode, .muted)
        XCTAssertEqual(mutedPres.label, "Muted")
        XCTAssertTrue(mutedPres.showsUnmuteButton)
        XCTAssertTrue(mutedPres.showsStopButton)

        let mutedMetrics = controller.currentStatusPillMetricsForTesting
        let unmuteRect = try XCTUnwrap(mutedMetrics.unmuteRectInControls)
        let unmuteCenter = CGPoint(x: unmuteRect.midX, y: unmuteRect.midY)
        let mutedStopCenter = CGPoint(x: mutedMetrics.stopRectInControls.midX, y: mutedMetrics.stopRectInControls.midY)
        let interButtonGap = CGPoint(x: unmuteRect.maxX + BlossomStatusPillLayout.controlsSpacing * 0.5, y: unmuteRect.midY)
        XCTAssertTrue(BlossomStatusPillLayout.isPointInInteractiveControl(unmuteCenter, metrics: mutedMetrics))
        XCTAssertTrue(BlossomStatusPillLayout.isPointInInteractiveControl(mutedStopCenter, metrics: mutedMetrics))
        XCTAssertFalse(BlossomStatusPillLayout.isPointInInteractiveControl(interButtonGap, metrics: mutedMetrics))
        XCTAssertNil(controller.hitTestStatusControlsForTesting(localPoint: interButtonGap))

        // Unmute unmutes cleanly without ending voice; Stop ends voice and reverses back to Idle capsule.
        NativeHUDInteraction.handleUnmuteButtonTap(state: state)
        XCTAssertEqual(unmuteCalls, 1)
        XCTAssertEqual(stopVoiceCalls, 0)
        XCTAssertTrue(state.isVoiceActive)
        XCTAssertFalse(state.isMuted)

        // 4. Working shows "Working" fallback when empty, or real concise task phrase from blossomStatus.
        state.phase = .working
        state.blossomStatus.clearTaskTitle()
        await Task.yield()
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.mode, .working)
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.label, "Working")

        state.blossomStatus.setProseTaskTitle("正在整理今天的待办事项\n第二行不显示")
        await Task.yield()
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.label, "正在整理今天的待办事项")

        // Clicking Stop during Working (even with voice active) stops all via unified stopAll path and returns to Idle capsule.
        state.isVoiceActive = true
        state.phase = .working
        NativeHUDInteraction.handleStopButtonTap(state: state)
        await Task.yield()
        XCTAssertEqual(interruptCalls, 1)
        XCTAssertEqual(stopVoiceCalls, 1)
        XCTAssertFalse(state.isVoiceActive)
        XCTAssertEqual(SkydiveHUDMode.resolve(for: state), .idleCapsule)
        XCTAssertEqual(SkydiveHUDMode.resolve(for: state).blossomProgress, 0.0)
        XCTAssertFalse(controller.isStatusPillVisibleForTesting)
        XCTAssertFalse(controller.isStatusControlsVisibleForTesting)
    }

    @MainActor
    func testForwardAndReverseMorphTransitionEnvelopeSubmittedInkWidthReduceMotionAndHidePause() async throws {
        _ = NSApplication.shared
        let suiteName = "skydive.envelope.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let state = AppState(userDefaults: defaults)
        let controller = ComposerPanelController(state: state)
        controller.reduceMotionProvider = { false }
        controller.show()
        defer { controller.hide() }

        let initialMidX = controller.panelFrame.midX
        let initialMaxY = controller.panelFrame.maxY

        // 1. Forward morph: Idle (248x44 -> 296x92) -> Listening Blossom (68x68 -> 116x116)
        //    MUST lock per-axis max envelope (296x116) & Blossom viewport (272x92) so fitScale stays 1.0 (no 116pt shrink!).
        state.isVoiceActive = true
        state.phase = .listening
        let forwardEnv = try XCTUnwrap(controller.activeTransitionEnvelopeForTesting)
        XCTAssertEqual(forwardEnv.contentSize, CGSize(width: 248, height: 68))
        XCTAssertEqual(forwardEnv.panelSize, CGSize(width: 296, height: 116))
        XCTAssertEqual(forwardEnv.blossomViewportSize, CGSize(width: 272, height: 92))
        XCTAssertEqual(controller.panelFrame.size, CGSize(width: 296, height: 116))
        XCTAssertEqual(controller.panelFrame.midX, initialMidX, accuracy: 0.5)
        XCTAssertEqual(controller.panelFrame.maxY, initialMaxY, accuracy: 0.5)

        // Verify BlossomContour.fitScale stays 1.0 at BOTH p=0.0 and p=1.0 inside envelope.blossomViewportSize!
        let p0Contour = BlossomContour(state: BlossomSurfaceState(blossomProgress: 0, capsuleSize: CGSize(width: 248, height: 44), blossomDiameter: 68))
        let p1Contour = BlossomContour(state: BlossomSurfaceState(blossomProgress: 1, capsuleSize: CGSize(width: 248, height: 44), blossomDiameter: 68))
        XCTAssertEqual(p0Contour.fitScale(in: forwardEnv.blossomViewportSize), 1.0, accuracy: 0.001)
        XCTAssertEqual(p1Contour.fitScale(in: forwardEnv.blossomViewportSize), 1.0, accuracy: 0.001)

        // After ~290ms morph window completes, panel settles cleanly to 116x116 with zero anchor drift.
        let settledToBlossom = await waitUntil(timeoutSeconds: 1.5) { @MainActor in
            controller.activeTransitionEnvelopeForTesting == nil
                && abs(controller.panelFrame.width - 116) < 0.5
                && abs(controller.panelFrame.height - 116) < 0.5
        }
        XCTAssertTrue(settledToBlossom)
        XCTAssertEqual(controller.panelFrame.midX, initialMidX, accuracy: 0.5)
        XCTAssertEqual(controller.panelFrame.maxY, initialMaxY, accuracy: 0.5)

        // 2. Composing (384pt wide) -> Submit -> Working Blossom: captures sourceWidth=384 and holds envelope (432x116)
        //    so SubmittedInkOverlay renders at full 384pt caption width instead of being crushed to 8pt!
        state.isVoiceActive = false
        state.phase = .idle
        controller.focusTextInput()
        let longPrompt = "Open System Settings and inspect display arrangement across monitors"
        state.composerText = longPrompt
        let expectedComposingWidth = ComposerPanelController.composingWidth(for: longPrompt)
        XCTAssertEqual(expectedComposingWidth, 384)

        state.onSubmitText = { _ in
            state.phase = .thinking
        }
        XCTAssertTrue(NativeHUDInteraction.submitComposerText(state: state))
        let snap = try XCTUnwrap(controller.latestSubmittedInkSnapshotForTesting)
        XCTAssertEqual(snap.text, longPrompt)
        XCTAssertEqual(snap.sourceWidth ?? 0, 384, accuracy: 0.5)
        let submitEnv = try XCTUnwrap(controller.activeTransitionEnvelopeForTesting)
        XCTAssertGreaterThanOrEqual(submitEnv.contentSize.width, 384)
        XCTAssertGreaterThanOrEqual(submitEnv.contentSize.height, 68)
        XCTAssertGreaterThanOrEqual(controller.panelFrame.width, 384 + ComposerPanelController.Metrics.padX * 2)

        // Settles cleanly to 116x116 once ink dissolve & morph finish.
        let settledAfterSubmit = await waitUntil(timeoutSeconds: 1.5) { @MainActor in
            controller.activeTransitionEnvelopeForTesting == nil
                && abs(controller.panelFrame.width - 116) < 0.5
                && abs(controller.panelFrame.height - 116) < 0.5
        }
        XCTAssertTrue(settledAfterSubmit)

        // 3. hide() explicitly pauses the Blossom CADisplayLink even while Working.
        controller.hide()
        XCTAssertTrue(controller.isBlossomDisplayLinkPausedForTesting, "hide() must pause Blossom DisplayLink immediately")

        // 4. Reduce Motion skips transition envelope and snaps immediately to target size.
        controller.reduceMotionProvider = { true }
        controller.show()
        state.phase = .idle
        XCTAssertNil(controller.activeTransitionEnvelopeForTesting, "Reduce Motion must skip transition envelope")
        XCTAssertEqual(controller.panelFrame.width, 296, accuracy: 0.5)
        XCTAssertEqual(controller.panelFrame.height, 92, accuracy: 0.5)
    }

    @MainActor
    func testDemotedNonUIPropertiesDoNotFireAppStateObjectWillChange() {
        let state = AppState()
        var invalidations = 0
        var cancellables = Set<AnyCancellable>()
        state.objectWillChange
            .sink { invalidations += 1 }
            .store(in: &cancellables)

        state.statusText = "转写中…"
        state.liveTranscript = "帮我点一下右上角按钮"
        state.backendLabel = "Terra Direct (gpt-6.1-terra)"
        state.inkBackgroundOn = true
        state.inkBackgroundColor = DrawnShapeColor.parse("white")
        state.inkBackgroundCanvasID = "sketch"

        XCTAssertEqual(
            invalidations,
            0,
            "Non-UI properties (statusText, liveTranscript, backendLabel, inkBackground*) must not trigger AppState.objectWillChange"
        )
    }

    @MainActor
    func testStatusPillSynchronizesFrameLockedWithoutAsyncLagAndRespectsXCTestNonFloatingContract() throws {
        _ = NSApplication.shared
        let suiteName = "skydive.framelocked.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = AppState(userDefaults: defaults)
        let controller = ComposerPanelController(state: state)
        defer { controller.hide() }

        // All 4 Composer panels carry `.stationary` and stay hidden below desktop wallpaper under XCTest.
        for panel in [
            controller.composerPanelForTesting,
            controller.statusPillPanelForTesting,
            controller.statusControlsPanelForTesting,
            controller.flightCarrierPanelForTesting,
        ] {
            XCTAssertTrue(panel.collectionBehavior.contains(.stationary))
            XCTAssertEqual(panel.level, xctestHiddenOverlayWindowLevel)
            XCTAssertTrue(panel.isExcludedFromWindowsMenu)
        }

        controller.show()

        // Synchronous (zero `Task.yield()`) frame-locked Status Pill transitions across every mode & taskTitle:
        state.isVoiceActive = true
        state.isMuted = false
        state.phase = .listening
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.mode, .listening)
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.label, "Listening")
        XCTAssertTrue(controller.isStatusPillVisibleForTesting)
        XCTAssertTrue(controller.isStatusControlsVisibleForTesting)

        state.isMuted = true
        state.phase = .muted
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.mode, .muted)
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.label, "Muted")
        XCTAssertTrue(controller.currentStatusPillPresentationForTesting.showsUnmuteButton)

        state.isMuted = false
        state.phase = .working
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.mode, .working)
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.label, "Working")

        let clickCmd = SkydiveAppEvent.Command(kind: .click, button: .left)
        state.blossomStatus.setCommandTaskTitle(for: clickCmd)
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.label, "Clicking")
        let pillFrameBeforeError = controller.statusPillPanelForTesting.frame

        // Even when `lastError` is non-empty, Status + Stop stays visible and shifts synchronously below
        // `errorMicroPill` (zero overlap); clearing `lastError` snaps it right back with zero 1-frame jump.
        state.lastError = "Network error"
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.mode, .working)
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.label, "Clicking")
        XCTAssertTrue(controller.currentStatusPillPresentationForTesting.showsStopButton)
        XCTAssertTrue(controller.isStatusPillVisibleForTesting)
        XCTAssertTrue(controller.isStatusControlsVisibleForTesting)
        let pillFrameDuringError = controller.statusPillPanelForTesting.frame
        let expectedErrorDrop = ComposerPanelController.Metrics.auxStripSpacing + ComposerPanelController.Metrics.auxStripHeight
        XCTAssertEqual(
            pillFrameBeforeError.minY - pillFrameDuringError.minY,
            expectedErrorDrop,
            accuracy: 1.0,
            "Status Pill must shift synchronously beneath errorMicroPill with zero overlap"
        )

        state.lastError = nil
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.mode, .working)
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.label, "Clicking")
        XCTAssertTrue(controller.isStatusPillVisibleForTesting)
        XCTAssertTrue(controller.isStatusControlsVisibleForTesting)
        XCTAssertEqual(
            controller.statusPillPanelForTesting.frame.minY,
            pillFrameBeforeError.minY,
            accuracy: 1.0,
            "Clearing lastError must snap Status Pill back synchronously with zero 34pt 1-frame lag"
        )

        state.blossomStatus.beginResponseTurn()
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.label, "Working")

        // Hide -> flyFromDock reveal while voice is active: Status Pill stays hidden in flight
        // and snaps immediately visible on landing with zero frame lag.
        controller.reduceMotionProvider = { false }
        state.phase = .listening
        controller.hide()
        XCTAssertFalse(controller.isStatusPillVisibleForTesting)
        controller.show()
        XCTAssertTrue(controller.isAwaitingRevealFlightForTesting)
        XCTAssertFalse(controller.isStatusPillVisibleForTesting)
        _ = controller.flightControllerForTesting.stepFlightForTesting(elapsed: 0.4)
        XCTAssertFalse(controller.isAwaitingRevealFlightForTesting)
        XCTAssertTrue(controller.isStatusPillVisibleForTesting)
        XCTAssertTrue(controller.isStatusControlsVisibleForTesting)
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.mode, .listening)

        state.isVoiceActive = false
        state.phase = .idle
        XCTAssertEqual(controller.currentStatusPillPresentationForTesting.mode, .hidden)
        XCTAssertFalse(controller.isStatusPillVisibleForTesting)
        XCTAssertFalse(controller.isStatusControlsVisibleForTesting)

        // Under XCTest, focusTextInput() must stay hidden below desktop wallpaper and never activate NSApp.
        controller.focusTextInput()
        XCTAssertTrue(state.isTextComposing)
        XCTAssertTrue(controller.panelCanBecomeKey)
        XCTAssertTrue(controller.isBackingPanelVisibleForTesting)
        XCTAssertEqual(controller.composerPanelForTesting.level, xctestHiddenOverlayWindowLevel)
        XCTAssertTrue(controller.composerPanelForTesting.isExcludedFromWindowsMenu)
    }

    @MainActor
    func testStatusPillShadowFitsInsidePanelPaddingAndNativeGlassVeilIsOptInLightweight() {
        // 1. Status pill shadow 2σ reach must sit strictly inside panelPadX / panelPadY (zero hard-clipped edges).
        XCTAssertLessThanOrEqual(
            BlossomStatusPillLayout.pillShadowHorizontalReach,
            BlossomStatusPillLayout.panelPadX,
            "Status pill horizontal shadow reach must fit inside panelPadX"
        )
        XCTAssertLessThanOrEqual(
            BlossomStatusPillLayout.pillShadowTopReach,
            BlossomStatusPillLayout.panelPadY,
            "Status pill upward shadow reach must fit inside panelPadY"
        )
        XCTAssertLessThanOrEqual(
            BlossomStatusPillLayout.pillShadowBottomReach,
            BlossomStatusPillLayout.panelPadY,
            "Status pill downward shadow reach must fit inside panelPadY without clipping"
        )

        // 2. Default SkydiveLiquidGlassModifier keeps `lightweightNativeVeil == false` so Canvas / Ink overlays
        //    retain their established veil contrast; only explicit opt-in lightens macOS 26+ native NSGlassEffectView.
        let defaultModifier = SkydiveLiquidGlassModifier()
        XCTAssertFalse(defaultModifier.lightweightNativeVeil)

        let defaultNativeLight = SkydiveLiquidGlassModifier.resolvedVeilOpacities(
            isDark: false,
            lightweightNativeVeil: false,
            usesNativeLiquidGlass: true
        )
        let optInNativeLight = SkydiveLiquidGlassModifier.resolvedVeilOpacities(
            isDark: false,
            lightweightNativeVeil: true,
            usesNativeLiquidGlass: true
        )
        let optInFallbackLight = SkydiveLiquidGlassModifier.resolvedVeilOpacities(
            isDark: false,
            lightweightNativeVeil: true,
            usesNativeLiquidGlass: false
        )
        XCTAssertEqual(defaultNativeLight.top, 0.58, accuracy: 0.001)
        XCTAssertEqual(defaultNativeLight.bottom, 0.46, accuracy: 0.001)
        XCTAssertLessThan(optInNativeLight.top, 0.30)
        XCTAssertLessThan(optInNativeLight.bottom, 0.20)
        XCTAssertEqual(optInFallbackLight.top, 0.58, accuracy: 0.001)
        XCTAssertEqual(optInFallbackLight.bottom, 0.46, accuracy: 0.001)

        let defaultNativeDark = SkydiveLiquidGlassModifier.resolvedVeilOpacities(
            isDark: true,
            lightweightNativeVeil: false,
            usesNativeLiquidGlass: true
        )
        let optInNativeDark = SkydiveLiquidGlassModifier.resolvedVeilOpacities(
            isDark: true,
            lightweightNativeVeil: true,
            usesNativeLiquidGlass: true
        )
        XCTAssertLessThan(optInNativeDark.top, defaultNativeDark.top)
        XCTAssertLessThan(optInNativeDark.bottom, defaultNativeDark.bottom)
    }

    @MainActor
    func testElasticCapsuleGlassBackdropKeepsExactCapsuleBoundsAndHidesNativeGlassInBlossomMode() async throws {
        _ = NSApplication.shared
        let idleSize = CGSize(
            width: ComposerPanelController.Metrics.idleCapsuleWidth,
            height: ComposerPanelController.Metrics.capsuleHeight
        )

        // 1. Backing NSGlassEffectView stays strictly at `capsuleSize` (zero +18pt bleed),
        //    while only the SwiftUI veil/rim overlay expands by `bleedPadding * 2`.
        XCTAssertEqual(ElasticCapsuleGlassLayout.glassBackingSize(capsuleSize: idleSize), idleSize)
        let overlaySize = ElasticCapsuleGlassLayout.flexOverlaySize(capsuleSize: idleSize)
        XCTAssertEqual(overlaySize.width, idleSize.width + ElasticCapsuleGlassLayout.bleedPadding * 2, accuracy: 0.01)
        XCTAssertEqual(overlaySize.height, idleSize.height + ElasticCapsuleGlassLayout.bleedPadding * 2, accuracy: 0.01)

        XCTAssertFalse(ElasticCapsuleGlassLayout.shouldHideNativeGlass(isBlossom: false, isMorphTransitionActive: false))
        XCTAssertFalse(ElasticCapsuleGlassLayout.shouldHideNativeGlass(isBlossom: true, isMorphTransitionActive: true))
        XCTAssertTrue(ElasticCapsuleGlassLayout.shouldHideNativeGlass(isBlossom: true, isMorphTransitionActive: false))

        // 2. LiquidGlassBackground visibility updates never mutate or wipe any existing `layer.mask`.
        let backingView = NSView(frame: CGRect(origin: .zero, size: idleSize))
        backingView.wantsLayer = true
        let sentinelMask = CALayer()
        backingView.layer?.mask = sentinelMask

        LiquidGlassBackground(
            cornerRadius: 22,
            isHidden: true,
            accessibilityIdentifier: ElasticCapsuleGlassLayout.capsuleGlassAccessibilityID
        ).applyVisibility(to: backingView)
        XCTAssertTrue(backingView.isHidden)
        XCTAssertEqual(backingView.accessibilityIdentifier(), ElasticCapsuleGlassLayout.capsuleGlassAccessibilityID)
        XCTAssertTrue(backingView.layer?.mask === sentinelMask, "LiquidGlassBackground must never clear or overwrite layer.mask")

        LiquidGlassBackground(
            cornerRadius: 22,
            isHidden: false,
            accessibilityIdentifier: ElasticCapsuleGlassLayout.capsuleGlassAccessibilityID
        ).applyVisibility(to: backingView)
        XCTAssertFalse(backingView.isHidden)
        XCTAssertTrue(backingView.layer?.mask === sentinelMask)

        // 3. End-to-end live ComposerPanelController verification (including active drag flex):
        //    Mounted glass view always stays at exact `idleSize`, carries no custom CAShapeLayer mask,
        //    hides in Blossom mode, and unhides on return to Idle.
        let suiteName = "skydive.issue77.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = AppState(userDefaults: defaults)
        let controller = ComposerPanelController(state: state)
        controller.reduceMotionProvider = { true }
        controller.show()
        defer { controller.hide() }

        let foundGlass = await waitUntil(timeoutSeconds: 1.5) { @MainActor in
            controller.composerPanelForTesting.contentView?.layoutSubtreeIfNeeded()
            return controller.capsuleGlassViewForTesting != nil
        }
        XCTAssertTrue(foundGlass, "Expected mounted capsule glass NSView inside ComposerPanel")
        let glassView = try XCTUnwrap(controller.capsuleGlassViewForTesting)
        XCTAssertFalse(glassView.isHidden, "Capsule glass must remain visible in Idle capsule mode")
        XCTAssertEqual(glassView.bounds.width, idleSize.width, accuracy: 1.0)
        XCTAssertEqual(glassView.bounds.height, idleSize.height, accuracy: 1.0)
        XCTAssertNil(glassView.layer?.mask, "Capsule glass must not mount a custom layer.mask")

        // Even while flexCoordinator has active displacement, NSGlassEffectView stays strictly at `idleSize`.
        controller.flexCoordinatorForTesting.updatePullOffset(
            CGVector(dx: 14, dy: -8),
            pullPoint: SIMD2(0.6, 0.2),
            reduceMotion: false
        )
        await Task.yield()
        controller.composerPanelForTesting.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(glassView.bounds.width, idleSize.width, accuracy: 1.0)
        XCTAssertEqual(glassView.bounds.height, idleSize.height, accuracy: 1.0)
        XCTAssertNil(glassView.layer?.mask)
        controller.flexCoordinatorForTesting.reset()

        state.isVoiceActive = true
        state.phase = .listening
        let hiddenInBlossom = await waitUntil(timeoutSeconds: 1.5) { @MainActor in
            controller.composerPanelForTesting.contentView?.layoutSubtreeIfNeeded()
            return controller.capsuleGlassViewForTesting?.isHidden == true
        }
        XCTAssertTrue(hiddenInBlossom, "Underlying NSGlassEffectView must be explicitly hidden in Blossom mode")

        state.isVoiceActive = false
        state.phase = .idle
        let restoredInIdle = await waitUntil(timeoutSeconds: 1.5) { @MainActor in
            controller.composerPanelForTesting.contentView?.layoutSubtreeIfNeeded()
            return controller.capsuleGlassViewForTesting?.isHidden == false
        }
        XCTAssertTrue(restoredInIdle, "Underlying NSGlassEffectView must unhide when returning to Idle capsule")
    }

    @MainActor
    func testRapidAnimatedModeTogglesLeaveNativeCapsuleGlassUnhiddenInIdle() async throws {
        _ = NSApplication.shared
        let suiteName = "skydive.issue77.rapid.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let idleSize = CGSize(
            width: ComposerPanelController.Metrics.idleCapsuleWidth,
            height: ComposerPanelController.Metrics.capsuleHeight
        )
        let state = AppState(userDefaults: defaults)
        let controller = ComposerPanelController(state: state)
        controller.reduceMotionProvider = { false }
        controller.show()
        defer { controller.hide() }

        let mounted = await waitUntil(timeoutSeconds: 1.5) { @MainActor in
            controller.composerPanelForTesting.contentView?.layoutSubtreeIfNeeded()
            return controller.capsuleGlassViewForTesting != nil
        }
        XCTAssertTrue(mounted)

        // Rapidly toggle Idle -> Blossom -> Idle -> Blossom -> Idle while animations / envelopes are live.
        state.isVoiceActive = true
        state.phase = .listening
        await Task.yield()

        state.isVoiceActive = false
        state.phase = .idle
        await Task.yield()

        state.isVoiceActive = true
        state.phase = .working
        await Task.yield()

        state.isVoiceActive = false
        state.phase = .idle

        let settledInIdle = await waitUntil(timeoutSeconds: 2.5) { @MainActor in
            controller.composerPanelForTesting.contentView?.layoutSubtreeIfNeeded()
            guard controller.activeTransitionEnvelopeForTesting == nil,
                  let view = controller.capsuleGlassViewForTesting else {
                return false
            }
            return !view.isHidden
                && abs(view.bounds.width - idleSize.width) <= 1.0
                && abs(view.bounds.height - idleSize.height) <= 1.0
        }
        XCTAssertTrue(settledInIdle, "Rapid animated toggles ending in Idle must settle with capsule glass visible at idleSize")
        let glassView = try XCTUnwrap(controller.capsuleGlassViewForTesting)
        XCTAssertFalse(glassView.isHidden)
        XCTAssertEqual(glassView.bounds.width, idleSize.width, accuracy: 1.0)
        XCTAssertEqual(glassView.bounds.height, idleSize.height, accuracy: 1.0)
    }

    func testElasticCapsuleAndErrorPillShadowsFitStrictlyInsideComposerPanelPadding() {
        // Issue #87: Every shadow cast inside `ComposerPanelController`'s bounded `FloatingKeyPanel`
        // must keep even its conservative 3σ Gaussian tail strictly inside `Metrics.padX / padTop / padBottom`
        // (24pt) so macOS WindowServer never knife-clips the shadow into a rectangular grey mask.
        XCTAssertLessThan(
            ElasticCapsuleGlassLayout.shadowHorizontalReach,
            ComposerPanelController.Metrics.padX,
            "Capsule 3σ horizontal shadow reach must fit strictly inside ComposerPanelController.Metrics.padX"
        )
        XCTAssertLessThan(
            ElasticCapsuleGlassLayout.shadowTopReach,
            ComposerPanelController.Metrics.padTop,
            "Capsule 3σ top shadow reach must fit strictly inside ComposerPanelController.Metrics.padTop"
        )
        XCTAssertLessThan(
            ElasticCapsuleGlassLayout.shadowBottomReach,
            ComposerPanelController.Metrics.padBottom,
            "Capsule 3σ bottom shadow reach must fit strictly inside ComposerPanelController.Metrics.padBottom"
        )

        XCTAssertLessThan(
            ElasticCapsuleGlassLayout.errorPillShadowHorizontalReach,
            ComposerPanelController.Metrics.padX,
            "Error micro-pill 3σ horizontal shadow reach must fit strictly inside Metrics.padX"
        )
        XCTAssertLessThan(
            ElasticCapsuleGlassLayout.errorPillShadowBottomReach,
            ComposerPanelController.Metrics.padBottom,
            "Error micro-pill 3σ bottom shadow reach must fit strictly inside Metrics.padBottom"
        )
    }
}
