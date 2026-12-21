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
        manager.deliverTrigger(id: 1, label: "⌥⇧Space", source: .cgEventTap)
        fakeClock.now = 10.005
        manager.deliverTrigger(id: 1, label: "⌥⇧Space", source: .carbon)
        XCTAssertEqual(triggeredIDs, [1])

        // Different hotkey fires immediately
        manager.deliverTrigger(id: 2, label: "⌥K", source: .carbon)
        XCTAssertEqual(triggeredIDs, [1, 2])

        // Same hotkey fires again after 150ms window
        fakeClock.now = 10.200
        manager.deliverTrigger(id: 1, label: "⌥⇧Space", source: .cgEventTap)
        XCTAssertEqual(triggeredIDs, [1, 2, 1])

        // After stop(), triggers are ignored and repeated stop() is safe
        manager.stop()
        fakeClock.now = 11.000
        manager.deliverTrigger(id: 1, label: "⌥⇧Space", source: .cgEventTap)
        XCTAssertEqual(triggeredIDs, [1, 2, 1])
        manager.stop()
    }

    @MainActor
    func testManagerLogsRegistrationAndTriggerTelemetry() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-hotkey-telemetry-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let telemetry = TelemetryLogger(
            config: EnvConfig(values: ["SKYDIVE_TELEMETRY": "1"]),
            directory: tmpDir,
            enabledOverride: true
        )

        let manager = GlobalHotKeyManager(
            bindings: [
                GlobalHotKeyMatcher.Binding(
                    id: 1,
                    keyCode: UInt32(kVK_Space),
                    modifiers: [.maskAlternate, .maskShift],
                    label: "⌥⇧Space"
                )
            ],
            hotKeySignature: 0x54535432, // 'TST2'
            telemetry: telemetry,
            onTrigger: { _ in }
        )

        manager.start()
        manager.deliverTrigger(id: 1, label: "⌥⇧Space", source: .cgEventTap)
        manager.stop()

        let fileURL = try XCTUnwrap(telemetry.fileURL)
        let text = try String(contentsOf: fileURL, encoding: .utf8)
        let events = text
            .split(separator: "\n")
            .compactMap { line -> [String: Any]? in
                guard let data = line.data(using: .utf8) else { return nil }
                return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            }

        let registered = try XCTUnwrap(events.first(where: { ($0["name"] as? String) == "hotkey.registered" }))
        XCTAssertNotNil(registered["cg_event_tap_active"] as? Bool)
        XCTAssertNotNil(registered["ax_trusted"] as? Bool)
        XCTAssertNotNil(registered["carbon_registered_count"] as? Int)

        let triggered = try XCTUnwrap(events.first(where: { ($0["name"] as? String) == "hotkey.triggered" }))
        XCTAssertEqual(triggered["source"] as? String, "cg_event_tap")
        XCTAssertEqual(triggered["id"] as? Int, 1)
        XCTAssertEqual(triggered["label"] as? String, "⌥⇧Space")
    }

    // MARK: - Secure Event Input & TIS Input Source Deduplication

    @MainActor
    func testSecureEventInputAndDeduplicatedInputSourceChangeHandling() throws {
        final class MutableBoolBox: @unchecked Sendable {
            var value: Bool
            init(_ value: Bool) { self.value = value }
        }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-hotkey-secure-tis-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let telemetry = TelemetryLogger(
            config: EnvConfig(values: ["SKYDIVE_TELEMETRY": "1"]),
            directory: tmpDir,
            enabledOverride: true
        )
        let secureBox = MutableBoolBox(true)

        let manager = GlobalHotKeyManager(
            bindings: [
                GlobalHotKeyMatcher.Binding(
                    id: 1,
                    keyCode: UInt32(kVK_Space),
                    modifiers: [.maskAlternate, .maskShift],
                    label: "⌥⇧Space"
                )
            ],
            hotKeySignature: 0x54535434, // 'TST4'
            telemetry: telemetry,
            secureInputCheck: { secureBox.value },
            onTrigger: { _ in }
        )

        manager.start()
        defer { manager.stop() }

        XCTAssertTrue(manager.isSecureEventInputEnabled)

        // Wake while Secure Event Input is active defers tap recreation instead of thrashing
        manager.handleSystemWake()

        // Repeated identical TIS notifications (e.g. Sogou Pinyin) update once and emit zero spam telemetry
        for _ in 0..<25 {
            manager.handleInputSourceChanged(overrideInputSourceID: "com.sogou.inputmethod.sogou.pinyin")
        }
        XCTAssertEqual(manager.lastKnownInputSourceID, "com.sogou.inputmethod.sogou.pinyin")

        // Leaving Secure Event Input allows normal wake recreation
        secureBox.value = false
        XCTAssertFalse(manager.isSecureEventInputEnabled)
        manager.handleSystemWake()

        let events = try readTelemetryEvents(from: telemetry)
        let registered = try XCTUnwrap(events.first(where: { ($0["name"] as? String) == "hotkey.registered" }))
        XCTAssertEqual(registered["secure_event_input"] as? Bool, true)

        let secureEvents = events.filter { ($0["name"] as? String) == "hotkey.secure_input_active" }
        let contexts = Set(secureEvents.compactMap { $0["context"] as? String })
        XCTAssertTrue(contexts.contains("start"))
        XCTAssertTrue(contexts.contains("wake_deferred"))

        let tisSpamEvents = events.filter { ($0["name"] as? String) == "hotkey.input_source_changed" }
        XCTAssertEqual(tisSpamEvents.count, 0, "Identical TIS notifications must never spam JSONL telemetry")

        let wakeReenabled = try XCTUnwrap(events.first(where: {
            ($0["name"] as? String) == "hotkey.tap_reenabled" && ($0["reason"] as? String) == "wake"
        }))
        XCTAssertEqual(wakeReenabled["secure_event_input"] as? Bool, false)
    }

    // MARK: - Helpers

    private func readTelemetryEvents(from telemetry: TelemetryLogger) throws -> [[String: Any]] {
        let fileURL = try XCTUnwrap(telemetry.fileURL)
        let text = try String(contentsOf: fileURL, encoding: .utf8)
        return text
            .split(separator: "\n")
            .compactMap { line -> [String: Any]? in
                guard let data = line.data(using: .utf8) else { return nil }
                return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            }
    }
}
