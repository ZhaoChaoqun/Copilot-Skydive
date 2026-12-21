import Carbon
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

final class GlobalHotKeyManagerTests: XCTestCase {

    // MARK: - VoiceHotkeySpec.cgEventModifierFlags

    func testVoiceHotkeySpecCGEventModifierFlagsConversion() {
        let optShiftSpace = VoiceHotkeySpec.parse("opt+shift+space")
        XCTAssertEqual(optShiftSpace.cgEventModifierFlags, [.maskAlternate, .maskShift])

        let cmdK = VoiceHotkeySpec.parse("cmd+k")
        XCTAssertEqual(cmdK.cgEventModifierFlags, [.maskCommand])

        let ctrlOptV = VoiceHotkeySpec.parse("ctrl+opt+v")
        XCTAssertEqual(ctrlOptV.cgEventModifierFlags, [.maskControl, .maskAlternate])

        let allFour = VoiceHotkeySpec.parse("ctrl+opt+shift+cmd+f5")
        XCTAssertEqual(
            allFour.cgEventModifierFlags,
            [.maskControl, .maskAlternate, .maskShift, .maskCommand]
        )

        let optSpace = VoiceHotkeySpec.parse("opt+space")
        XCTAssertEqual(optSpace.cgEventModifierFlags, [.maskAlternate])
    }

    func testBindingCarbonModifiersRoundTrip() {
        let specs = [
            VoiceHotkeySpec.parse("opt+shift+space"),
            VoiceHotkeySpec.parse("cmd+k"),
            VoiceHotkeySpec.parse("ctrl+opt+v"),
            VoiceHotkeySpec.parse("ctrl+opt+shift+cmd+space")
        ]
        for spec in specs {
            let binding = GlobalHotKeyMatcher.Binding(
                id: 1,
                keyCode: spec.keyCode,
                modifiers: spec.cgEventModifierFlags,
                label: spec.displayLabel
            )
            XCTAssertEqual(binding.carbonModifiers, spec.carbonModifiers)
        }
    }

    // MARK: - GlobalHotKeyMatcher

    func testMatcherMatchesExactModifiersAndIgnoresNoiseFlags() {
        let voiceBinding = GlobalHotKeyMatcher.Binding(
            id: 1,
            keyCode: UInt32(kVK_Space),
            modifiers: [.maskAlternate, .maskShift],
            label: "⌥⇧Space"
        )
        let textBinding = GlobalHotKeyMatcher.Binding(
            id: 2,
            keyCode: UInt32(kVK_ANSI_K),
            modifiers: [.maskAlternate],
            label: "⌥K"
        )
        let matcher = GlobalHotKeyMatcher(bindings: [voiceBinding, textBinding])

        // Exact match for voice hotkey
        XCTAssertEqual(
            matcher.match(
                keyCode: UInt32(kVK_Space),
                flags: [.maskAlternate, .maskShift],
                isAutoRepeat: false
            ),
            .triggerAndSwallow(voiceBinding)
        )

        // Exact match for text hotkey
        XCTAssertEqual(
            matcher.match(
                keyCode: UInt32(kVK_ANSI_K),
                flags: [.maskAlternate],
                isAutoRepeat: false
            ),
            .triggerAndSwallow(textBinding)
        )

        // Noise flags (CapsLock, Fn, NumericPad, NonCoalesced) must NOT break matching
        let noisyFlags: CGEventFlags = [
            .maskAlternate,
            .maskShift,
            .maskAlphaShift,
            .maskSecondaryFn,
            .maskNumericPad,
            .maskNonCoalesced
        ]
        XCTAssertEqual(
            matcher.match(
                keyCode: UInt32(kVK_Space),
                flags: noisyFlags,
                isAutoRepeat: false
            ),
            .triggerAndSwallow(voiceBinding)
        )
    }

    func testMatcherRejectsMissingOrExtraPrimaryModifiersAndUnrelatedKeys() {
        let voiceBinding = GlobalHotKeyMatcher.Binding(
            id: 1,
            keyCode: UInt32(kVK_Space),
            modifiers: [.maskAlternate, .maskShift],
            label: "⌥⇧Space"
        )
        let matcher = GlobalHotKeyMatcher(bindings: [voiceBinding])

        // Missing Shift
        XCTAssertEqual(
            matcher.match(keyCode: UInt32(kVK_Space), flags: [.maskAlternate], isAutoRepeat: false),
            .passThrough
        )

        // Missing Option
        XCTAssertEqual(
            matcher.match(keyCode: UInt32(kVK_Space), flags: [.maskShift], isAutoRepeat: false),
            .passThrough
        )

        // Bare Space
        XCTAssertEqual(
            matcher.match(keyCode: UInt32(kVK_Space), flags: [], isAutoRepeat: false),
            .passThrough
        )

        // Extra Command modifier
        XCTAssertEqual(
            matcher.match(
                keyCode: UInt32(kVK_Space),
                flags: [.maskAlternate, .maskShift, .maskCommand],
                isAutoRepeat: false
            ),
            .passThrough
        )

        // Extra Control modifier
        XCTAssertEqual(
            matcher.match(
                keyCode: UInt32(kVK_Space),
                flags: [.maskAlternate, .maskShift, .maskControl],
                isAutoRepeat: false
            ),
            .passThrough
        )

        // Unrelated key with same modifiers
        XCTAssertEqual(
            matcher.match(
                keyCode: UInt32(kVK_ANSI_A),
                flags: [.maskAlternate, .maskShift],
                isAutoRepeat: false
            ),
            .passThrough
        )
    }

    func testMatcherReturnsSwallowOnlyOnAutoRepeat() {
        let voiceBinding = GlobalHotKeyMatcher.Binding(
            id: 1,
            keyCode: UInt32(kVK_Space),
            modifiers: [.maskAlternate, .maskShift],
            label: "⌥⇧Space"
        )
        let matcher = GlobalHotKeyMatcher(bindings: [voiceBinding])

        // Matching auto-repeat must swallow without re-triggering
        XCTAssertEqual(
            matcher.match(
                keyCode: UInt32(kVK_Space),
                flags: [.maskAlternate, .maskShift, .maskAlphaShift],
                isAutoRepeat: true
            ),
            .swallowOnly
        )

        // Non-matching auto-repeat must pass through
        XCTAssertEqual(
            matcher.match(
                keyCode: UInt32(kVK_ANSI_A),
                flags: [],
                isAutoRepeat: true
            ),
            .passThrough
        )
    }

    // MARK: - GlobalHotKeyDeduplicator

    func testDeduplicatorSuppressesWithinWindowAndAllowsAfterOrDifferentID() {
        final class FakeClock: @unchecked Sendable {
            var now: TimeInterval = 100.0
        }
        let fakeClock = FakeClock()
        let dedup = GlobalHotKeyDeduplicator(window: 0.150, clock: { fakeClock.now })

        // First trigger for ID 1 fires
        XCTAssertTrue(dedup.shouldTrigger(id: 1))

        // Immediate duplicate (0 ms) and within 150 ms window are suppressed
        XCTAssertFalse(dedup.shouldTrigger(id: 1))
        fakeClock.now = 100.050
        XCTAssertFalse(dedup.shouldTrigger(id: 1))
        fakeClock.now = 100.149
        XCTAssertFalse(dedup.shouldTrigger(id: 1))

        // Different ID (ID 2) is NOT suppressed during ID 1's window
        XCTAssertTrue(dedup.shouldTrigger(id: 2))
        XCTAssertFalse(dedup.shouldTrigger(id: 2))

        // At and after 150 ms from ID 1's original trigger (not extended by suppressed attempts), ID 1 fires again
        fakeClock.now = 100.150
        XCTAssertTrue(dedup.shouldTrigger(id: 1))

        // Immediately suppressed again for the new window
        fakeClock.now = 100.250
        XCTAssertFalse(dedup.shouldTrigger(id: 1))

        // After 150 ms from the second trigger, ID 1 fires again
        fakeClock.now = 100.301
        XCTAssertTrue(dedup.shouldTrigger(id: 1))

        // Reset clears suppression state immediately
        dedup.reset()
        XCTAssertTrue(dedup.shouldTrigger(id: 1))
    }

    // MARK: - GlobalHotKeyManager End-to-End Deduplication & Lifecycle

    @MainActor
    func testManagerDeduplicatesCrossBackendTriggersAndRespectsStop() {
        final class FakeClock: @unchecked Sendable {
            var now: TimeInterval = 10.0
        }
        let fakeClock = FakeClock()
        var triggeredIDs: [UInt32] = []

        let manager = GlobalHotKeyManager(
            bindings: [
                GlobalHotKeyMatcher.Binding(
                    id: 1,
                    keyCode: UInt32(kVK_Space),
                    modifiers: [.maskAlternate, .maskShift],
                    label: "⌥⇧Space"
                ),
                GlobalHotKeyMatcher.Binding(
                    id: 2,
                    keyCode: UInt32(kVK_ANSI_K),
                    modifiers: [.maskAlternate],
                    label: "⌥K"
                )
            ],
            hotKeySignature: 0x54535431, // 'TST1'
            deduplicator: GlobalHotKeyDeduplicator(window: 0.150, clock: { fakeClock.now }),
            onTrigger: { id in
                triggeredIDs.append(id)
            }
        )

        manager.start()
        manager.refreshTapIfNeeded()

        // CGEventTap fires followed 5ms later by Carbon fallback -> must trigger only once
        manager.deliverTrigger(id: 1, source: .cgEventTap)
        fakeClock.now = 10.005
        manager.deliverTrigger(id: 1, source: .carbon)
        XCTAssertEqual(triggeredIDs, [1])

        // Different hotkey fires immediately
        manager.deliverTrigger(id: 2, source: .carbon)
        XCTAssertEqual(triggeredIDs, [1, 2])

        // Same hotkey fires again after 150ms window
        fakeClock.now = 10.200
        manager.deliverTrigger(id: 1, source: .cgEventTap)
        XCTAssertEqual(triggeredIDs, [1, 2, 1])

        // After stop(), triggers are ignored and repeated stop() is safe
        manager.stop()
        fakeClock.now = 11.000
        manager.deliverTrigger(id: 1, source: .cgEventTap)
        XCTAssertEqual(triggeredIDs, [1, 2, 1])
        manager.stop()
    }
}
