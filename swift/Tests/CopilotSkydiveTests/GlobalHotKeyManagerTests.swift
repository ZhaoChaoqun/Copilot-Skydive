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
        let loggedBindings = try XCTUnwrap(registered["bindings"] as? [[String: Any]])
        XCTAssertEqual(loggedBindings.count, 1)
        XCTAssertEqual(loggedBindings.first?["label"] as? String, "⌥⇧Space")

        let triggered = try XCTUnwrap(events.first(where: { ($0["name"] as? String) == "hotkey.triggered" }))
        XCTAssertEqual(triggered["source"] as? String, "cg_event_tap")
        XCTAssertEqual(triggered["id"] as? Int, 1)
        XCTAssertEqual(triggered["label"] as? String, "⌥⇧Space")
    }

    // MARK: - Read-Only Conflict Detection

    func testConflictDetectorIdentifiesSymbolicRaycastAndClaudeConflicts() {
        let optSpace = GlobalHotKeyMatcher.Binding(
            id: 1,
            keyCode: UInt32(kVK_Space),
            modifiers: [.maskAlternate],
            label: "⌥Space"
        )
        let cmdShiftK = GlobalHotKeyMatcher.Binding(
            id: 2,
            keyCode: UInt32(kVK_ANSI_K),
            modifiers: [.maskCommand, .maskShift],
            label: "⇧⌘K"
        )
        let optShiftSpace = GlobalHotKeyMatcher.Binding(
            id: 3,
            keyCode: UInt32(kVK_Space),
            modifiers: [.maskAlternate, .maskShift],
            label: "⌥⇧Space"
        )

        // Include extra Fn bit (0x20000) as returned by live CopySymbolicHotKeys on F-keys/shortcuts,
        // plus a disabled matching entry that must be ignored.
        let snapshot = GlobalHotKeyConflictDetector.EnvironmentSnapshot(
            symbolicHotKeys: [
                .init(
                    keyCode: UInt32(kVK_Space),
                    carbonModifiers: UInt32(optionKey) | 0x20000,
                    isEnabled: true
                ),
                .init(
                    keyCode: UInt32(kVK_Space),
                    carbonModifiers: UInt32(optionKey | shiftKey),
                    isEnabled: false
                )
            ],
            raycastGlobalHotkey: "Option-49",
            claudeDesktopShortcut: "CommandOrControl+Shift+K"
        )

        let conflicts = GlobalHotKeyConflictDetector.detectConflicts(
            for: [optSpace, cmdShiftK, optShiftSpace],
            in: snapshot
        )

        XCTAssertEqual(conflicts.count, 3)
        XCTAssertTrue(conflicts.contains(where: { $0.bindingID == 1 && $0.source == .macOSSymbolicHotKey }))
        XCTAssertTrue(conflicts.contains(where: { $0.bindingID == 1 && $0.source == .raycast }))
        XCTAssertTrue(conflicts.contains(where: { $0.bindingID == 2 && $0.source == .claudeDesktop }))
        XCTAssertFalse(conflicts.contains(where: { $0.bindingID == 3 }))

        // Verify strict parser handles Unicode / Electron / Raycast forms and rejects bare modifiers
        let parsedRaycast = GlobalHotKeyConflictDetector.parseRaycastHotKey("Command-Shift-40")
        XCTAssertEqual(parsedRaycast?.keyCode, UInt32(kVK_ANSI_K))
        XCTAssertEqual(parsedRaycast?.modifiers, [.maskCommand, .maskShift])

        let parsedUnicode = GlobalHotKeyConflictDetector.parseLauncherShortcut("⌥⇧Space")
        XCTAssertEqual(parsedUnicode?.keyCode, UInt32(kVK_Space))
        XCTAssertEqual(parsedUnicode?.modifiers, [.maskAlternate, .maskShift])

        XCTAssertNil(GlobalHotKeyConflictDetector.parseRaycastHotKey("Option-notanumber"))
        XCTAssertNil(GlobalHotKeyConflictDetector.parseRaycastHotKey("49"))
        XCTAssertNil(GlobalHotKeyConflictDetector.parseLauncherShortcut("DoubleOption"))
        XCTAssertNil(GlobalHotKeyConflictDetector.parseLauncherShortcut("Fn"))
        XCTAssertNil(GlobalHotKeyConflictDetector.parseLauncherShortcut(""))
        XCTAssertNil(GlobalHotKeyConflictDetector.parseLauncherShortcut("Space"))
    }

    @MainActor
    func testManagerConflictTelemetryAndMenuBarWarningItem() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-hotkey-conflict-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let telemetry = TelemetryLogger(
            config: EnvConfig(values: ["SKYDIVE_TELEMETRY": "1"]),
            directory: tmpDir,
            enabledOverride: true
        )

        let conflictSnapshot = GlobalHotKeyConflictDetector.EnvironmentSnapshot(
            symbolicHotKeys: [],
            raycastGlobalHotkey: "Option-49",
            claudeDesktopShortcut: nil
        )

        let manager = GlobalHotKeyManager(
            bindings: [
                GlobalHotKeyMatcher.Binding(
                    id: 1,
                    keyCode: UInt32(kVK_Space),
                    modifiers: [.maskAlternate],
                    label: "⌥Space"
                )
            ],
            hotKeySignature: 0x54535433, // 'TST3'
            telemetry: telemetry,
            conflictSnapshotProvider: { conflictSnapshot },
            onTrigger: { _ in }
        )

        manager.start()
        defer { manager.stop() }

        XCTAssertEqual(manager.detectedConflicts.count, 1)
        XCTAssertEqual(manager.detectedConflicts.first?.source, .raycast)

        let events = try readTelemetryEvents(from: telemetry)
        let conflictEvent = try XCTUnwrap(events.first(where: { ($0["name"] as? String) == "hotkey.conflict_detected" }))
        XCTAssertEqual(conflictEvent["source"] as? String, "raycast")
        XCTAssertEqual(conflictEvent["owner"] as? String, "Raycast")
        XCTAssertEqual(conflictEvent["label"] as? String, "⌥Space")

        // Verify MenuBarController non-blocking warning item toggles visibility cleanly
        let state = AppState()
        let menuBar = MenuBarController(
            state: state,
            config: EnvConfig(values: [:]),
            onToggleComposer: {},
            onFocusText: {}
        )
        defer { menuBar.stop() }

        menuBar.updateHotKeyConflictMenuItem([])
        XCTAssertNil(menuBar.hotkeyConflictWarningTitle)

        menuBar.updateHotKeyConflictMenuItem(manager.detectedConflicts)
        let warningTitle = try XCTUnwrap(menuBar.hotkeyConflictWarningTitle)
        XCTAssertTrue(warningTitle.contains("热键冲突"))
        XCTAssertTrue(warningTitle.contains("Raycast"))

        menuBar.updateHotKeyConflictMenuItem([])
        XCTAssertNil(menuBar.hotkeyConflictWarningTitle)
    }

    // MARK: - Secure Event Input & TIS Input Source Awareness

    @MainActor
    func testSecureEventInputAndInputSourceChangeHandling() throws {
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
            conflictSnapshotProvider: { .init() },
            onTrigger: { _ in }
        )

        manager.start()
        defer { manager.stop() }

        XCTAssertTrue(manager.isSecureEventInputEnabled)

        // Wake while Secure Event Input is active defers tap recreation instead of thrashing
        manager.handleSystemWake()

        // Input source switch logs TIS identifier and records lastKnownInputSourceID
        manager.handleInputSourceChanged(overrideInputSourceID: "com.sogou.inputmethod.sogou.pinyin")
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

        let inputEvent = try XCTUnwrap(events.first(where: { ($0["name"] as? String) == "hotkey.input_source_changed" }))
        XCTAssertEqual(inputEvent["input_source_id"] as? String, "com.sogou.inputmethod.sogou.pinyin")
        XCTAssertEqual(inputEvent["secure_event_input"] as? Bool, true)

        let wakeReenabled = try XCTUnwrap(events.first(where: {
            ($0["name"] as? String) == "hotkey.tap_reenabled" && ($0["reason"] as? String) == "wake"
        }))
        XCTAssertEqual(wakeReenabled["secure_event_input"] as? Bool, false)
    }

    // MARK: - Reference-Counted Suspend / Resume

    @MainActor
    func testSuspendAndResumeReferenceCountingAndSuppression() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-hotkey-suspend-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let telemetry = TelemetryLogger(
            config: EnvConfig(values: ["SKYDIVE_TELEMETRY": "1"]),
            directory: tmpDir,
            enabledOverride: true
        )

        var triggeredIDs: [UInt32] = []
        let manager = GlobalHotKeyManager(
            bindings: [
                GlobalHotKeyMatcher.Binding(
                    id: 1,
                    keyCode: UInt32(kVK_Space),
                    modifiers: [.maskAlternate, .maskShift],
                    label: "⌥⇧Space"
                )
            ],
            hotKeySignature: 0x54535435, // 'TST5'
            telemetry: telemetry,
            conflictSnapshotProvider: { .init() },
            onTrigger: { id in triggeredIDs.append(id) }
        )

        manager.start()
        defer { manager.stop() }

        XCTAssertFalse(manager.isSuspended)
        XCTAssertEqual(manager.suspensionDepth, 0)
        XCTAssertEqual(manager.carbonRegisteredCount, 1)

        // Nested suspend: 0 -> 1 -> 2
        manager.suspend()
        XCTAssertTrue(manager.isSuspended)
        XCTAssertEqual(manager.suspensionDepth, 1)
        XCTAssertEqual(manager.carbonRegisteredCount, 0)
        XCTAssertFalse(manager.isCGEventTapActive)

        manager.suspend()
        XCTAssertEqual(manager.suspensionDepth, 2)

        // Keystrokes pass through untouched & triggers do not fire while suspended
        XCTAssertFalse(
            manager.processKeyDown(
                keyCode: UInt32(kVK_Space),
                flags: [.maskAlternate, .maskShift],
                isAutoRepeat: false
            )
        )
        XCTAssertFalse(
            manager.processKeyDown(
                keyCode: UInt32(kVK_Space),
                flags: [.maskAlternate, .maskShift],
                isAutoRepeat: true
            )
        )
        manager.deliverTrigger(id: 1, label: "⌥⇧Space", source: .carbon)
        XCTAssertEqual(triggeredIDs, [])

        // First resume: 2 -> 1 (still suspended)
        manager.resume()
        XCTAssertTrue(manager.isSuspended)
        XCTAssertEqual(manager.suspensionDepth, 1)
        XCTAssertEqual(manager.carbonRegisteredCount, 0)

        // Final resume: 1 -> 0 (restores Carbon bindings and re-enables triggers)
        manager.resume()
        XCTAssertFalse(manager.isSuspended)
        XCTAssertEqual(manager.suspensionDepth, 0)
        XCTAssertEqual(manager.carbonRegisteredCount, 1)

        // Extra resume must not underflow
        manager.resume()
        XCTAssertEqual(manager.suspensionDepth, 0)

        manager.deliverTrigger(id: 1, label: "⌥⇧Space", source: .carbon)
        XCTAssertEqual(triggeredIDs, [1])

        let events = try readTelemetryEvents(from: telemetry)
        XCTAssertEqual(events.filter { ($0["name"] as? String) == "hotkey.suspended" }.count, 1)
        XCTAssertEqual(events.filter { ($0["name"] as? String) == "hotkey.resumed" }.count, 1)
    }

    // MARK: - Release Tracking (keyUp + flagsChanged)

    @MainActor
    func testReleaseTrackingViaKeyUpAndFlagsChanged() async throws {
        final class FakeClock: @unchecked Sendable {
            var now: TimeInterval = 50.0
        }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-hotkey-release-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let telemetry = TelemetryLogger(
            config: EnvConfig(values: ["SKYDIVE_TELEMETRY": "1"]),
            directory: tmpDir,
            enabledOverride: true
        )
        let fakeClock = FakeClock()
        var triggers: [UInt32] = []
        var releases: [(UInt32, TimeInterval)] = []

        let manager = GlobalHotKeyManager(
            bindings: [
                GlobalHotKeyMatcher.Binding(
                    id: 1,
                    keyCode: UInt32(kVK_Space),
                    modifiers: [.maskAlternate, .maskShift],
                    label: "⌥⇧Space"
                )
            ],
            hotKeySignature: 0x54535436, // 'TST6'
            deduplicator: GlobalHotKeyDeduplicator(window: 0.150, clock: { fakeClock.now }),
            telemetry: telemetry,
            clock: { fakeClock.now },
            conflictSnapshotProvider: { .init() },
            onRelease: { id, duration in
                releases.append((id, duration))
            },
            onTrigger: { id in
                triggers.append(id)
            }
        )

        manager.start()
        defer { manager.stop() }

        // 1) Press -> auto-repeat -> unrelated keyUp -> matching keyUp
        XCTAssertTrue(
            manager.processKeyDown(
                keyCode: UInt32(kVK_Space),
                flags: [.maskAlternate, .maskShift],
                isAutoRepeat: false
            )
        )
        fakeClock.now = 50.10
        XCTAssertTrue(
            manager.processKeyDown(
                keyCode: UInt32(kVK_Space),
                flags: [.maskAlternate, .maskShift],
                isAutoRepeat: true
            )
        )
        // Unrelated keyUp passes through and does not release the active hotkey
        XCTAssertFalse(manager.processKeyUp(keyCode: UInt32(kVK_ANSI_A)))

        fakeClock.now = 50.42
        XCTAssertTrue(manager.processKeyUp(keyCode: UInt32(kVK_Space)))

        // Drain main queue async deliveries
        await Task.yield()
        try await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertEqual(triggers, [1])
        XCTAssertEqual(releases.count, 1)
        XCTAssertEqual(releases[0].0, 1)
        XCTAssertEqual(releases[0].1, 0.42, accuracy: 0.001)

        // 2) Second press released by lifting a required modifier (flagsChanged)
        fakeClock.now = 60.0
        XCTAssertTrue(
            manager.processKeyDown(
                keyCode: UInt32(kVK_Space),
                flags: [.maskAlternate, .maskShift],
                isAutoRepeat: false
            )
        )
        // Both required modifiers still held (plus CapsLock noise) -> stays active
        fakeClock.now = 60.20
        manager.processFlagsChanged(flags: [.maskAlternate, .maskShift, .maskAlphaShift])

        // Option lifted (only Shift remains) -> fires release
        fakeClock.now = 60.75
        manager.processFlagsChanged(flags: [.maskShift])

        // Subsequent Space keyUp after modifier release passes through and does not double-fire
        XCTAssertFalse(manager.processKeyUp(keyCode: UInt32(kVK_Space)))

        await Task.yield()
        try await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertEqual(triggers, [1, 1])
        XCTAssertEqual(releases.count, 2)
        XCTAssertEqual(releases[1].0, 1)
        XCTAssertEqual(releases[1].1, 0.75, accuracy: 0.001)

        let events = try readTelemetryEvents(from: telemetry)
        let releaseEvents = events.filter { ($0["name"] as? String) == "hotkey.released" }
        XCTAssertEqual(releaseEvents.count, 2)
        XCTAssertEqual(releaseEvents[0]["hold_ms"] as? Int, 420)
        XCTAssertEqual(releaseEvents[1]["hold_ms"] as? Int, 750)
    }

    // MARK: - Cancellable Bare-Modifier State Machine

    func testBareModifierSingleImmediateAndCancellation() {
        var sm = BareModifierHotKeyStateMachine(
            target: .option,
            mode: .singleImmediate,
            cancellable: true
        )

        // Clean press + CapsLock noise + release
        XCTAssertEqual(sm.handle(.flagsChanged([.maskAlternate], timestamp: 1.0)), .down)
        XCTAssertEqual(sm.handle(.flagsChanged([.maskAlternate, .maskAlphaShift], timestamp: 1.1)), .none)
        if case .up(let duration) = sm.handle(.flagsChanged([], timestamp: 1.25)) {
            XCTAssertEqual(duration, 0.25, accuracy: 0.0001)
        } else {
            XCTFail("Expected .up on clean release")
        }
        XCTAssertEqual(sm.phase, .idle)

        // Pressing a non-modifier key while held cancels until release
        XCTAssertEqual(sm.handle(.flagsChanged([.maskAlternate], timestamp: 2.0)), .down)
        XCTAssertEqual(sm.handle(.nonModifierKeyDown(keyCode: UInt32(kVK_ANSI_C), timestamp: 2.05)), .cancel)
        XCTAssertEqual(sm.phase, .canceledUntilRelease)
        XCTAssertEqual(sm.handle(.flagsChanged([], timestamp: 2.20)), .none)
        XCTAssertEqual(sm.phase, .idle)

        // Pressing an unrelated modifier while held also cancels
        XCTAssertEqual(sm.handle(.flagsChanged([.maskAlternate], timestamp: 3.0)), .down)
        XCTAssertEqual(sm.handle(.flagsChanged([.maskAlternate, .maskCommand], timestamp: 3.05)), .cancel)
        XCTAssertEqual(sm.handle(.flagsChanged([.maskCommand], timestamp: 3.15)), .none)
        XCTAssertEqual(sm.phase, .idle)

        // Starting with another modifier already held never triggers
        XCTAssertEqual(sm.handle(.flagsChanged([.maskAlternate, .maskShift], timestamp: 4.0)), .none)
        XCTAssertEqual(sm.phase, .canceledUntilRelease)
        XCTAssertEqual(sm.handle(.flagsChanged([], timestamp: 4.1)), .none)
        XCTAssertEqual(sm.phase, .idle)

        // Non-cancellable mode ignores intervening letter key and still emits .up
        var nonCancellable = BareModifierHotKeyStateMachine(
            target: .option,
            mode: .singleImmediate,
            cancellable: false
        )
        XCTAssertEqual(nonCancellable.handle(.flagsChanged([.maskAlternate], timestamp: 5.0)), .down)
        XCTAssertEqual(nonCancellable.handle(.nonModifierKeyDown(keyCode: UInt32(kVK_ANSI_A), timestamp: 5.1)), .none)
        if case .up(let duration) = nonCancellable.handle(.flagsChanged([], timestamp: 5.3)) {
            XCTAssertEqual(duration, 0.3, accuracy: 0.0001)
        } else {
            XCTFail("Expected .up in non-cancellable mode")
        }
    }

    func testBareModifierSingleOnReleaseAndCancellation() {
        var sm = BareModifierHotKeyStateMachine(
            target: .fn,
            mode: .singleOnRelease,
            cancellable: true
        )

        // Clean press + release triggers on release
        XCTAssertEqual(sm.handle(.flagsChanged([.maskSecondaryFn], timestamp: 10.0)), .none)
        if case .triggered(let duration) = sm.handle(.flagsChanged([], timestamp: 10.18)) {
            XCTAssertEqual(duration, 0.18, accuracy: 0.0001)
        } else {
            XCTFail("Expected .triggered on clean release")
        }

        // Intervening key cancels so release does NOT trigger
        XCTAssertEqual(sm.handle(.flagsChanged([.maskSecondaryFn], timestamp: 11.0)), .none)
        XCTAssertEqual(sm.handle(.nonModifierKeyDown(keyCode: UInt32(kVK_F5), timestamp: 11.05)), .cancel)
        XCTAssertEqual(sm.handle(.flagsChanged([], timestamp: 11.15)), .none)
        XCTAssertEqual(sm.phase, .idle)
    }

    func testBareModifierDoubleTapAndEdgeCases() {
        var sm = BareModifierHotKeyStateMachine(
            target: .option,
            mode: .doubleTap(maxInterval: 0.35, maxTapDuration: 0.30),
            cancellable: true
        )

        // 1) Clean double tap triggers
        XCTAssertEqual(sm.handle(.flagsChanged([.maskAlternate], timestamp: 1.00)), .none)
        XCTAssertEqual(sm.handle(.flagsChanged([], timestamp: 1.08)), .none)
        XCTAssertEqual(sm.handle(.flagsChanged([.maskAlternate], timestamp: 1.25)), .none)
        if case .triggered(let duration) = sm.handle(.flagsChanged([], timestamp: 1.33)) {
            XCTAssertEqual(duration, 0.08, accuracy: 0.0001)
        } else {
            XCTFail("Expected .triggered on clean double-tap")
        }
        XCTAssertEqual(sm.phase, .idle)

        // 2) Intervening letter between tap 1 and tap 2 resets chain
        XCTAssertEqual(sm.handle(.flagsChanged([.maskAlternate], timestamp: 2.00)), .none)
        XCTAssertEqual(sm.handle(.flagsChanged([], timestamp: 2.08)), .none)
        XCTAssertEqual(sm.handle(.nonModifierKeyDown(keyCode: UInt32(kVK_ANSI_A), timestamp: 2.15)), .none)
        XCTAssertEqual(sm.phase, .idle)
        XCTAssertEqual(sm.handle(.flagsChanged([.maskAlternate], timestamp: 2.20)), .none)
        XCTAssertEqual(sm.handle(.flagsChanged([], timestamp: 2.28)), .none) // now tap 1 again

        // 3) Expired interval starts a fresh first tap seamlessly
        XCTAssertEqual(sm.handle(.flagsChanged([.maskAlternate], timestamp: 3.00)), .none) // > 0.35s later
        XCTAssertEqual(sm.handle(.flagsChanged([], timestamp: 3.06)), .none)
        XCTAssertEqual(sm.handle(.flagsChanged([.maskAlternate], timestamp: 3.20)), .none)
        if case .triggered = sm.handle(.flagsChanged([], timestamp: 3.27)) {
            // Expected
        } else {
            XCTFail("Expected .triggered after expired tap restarted chain")
        }

        // 4) Holding first tap longer than maxTapDuration does not arm second tap
        XCTAssertEqual(sm.handle(.flagsChanged([.maskAlternate], timestamp: 4.00)), .none)
        XCTAssertEqual(sm.handle(.flagsChanged([], timestamp: 4.50)), .none) // 0.50s > 0.30s
        XCTAssertEqual(sm.phase, .idle)

        // 5) Reset clears active state
        XCTAssertEqual(sm.handle(.flagsChanged([.maskAlternate], timestamp: 5.00)), .none)
        XCTAssertEqual(sm.handle(.reset), .none)
        XCTAssertEqual(sm.phase, .idle)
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
