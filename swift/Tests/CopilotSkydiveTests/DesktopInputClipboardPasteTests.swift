import AppKit
import Carbon
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

final class DesktopInputClipboardPasteTests: XCTestCase {

    // MARK: - Deterministic In-Memory Clipboard & Timeline Test Double

    private enum PasteTimelineEvent: Equatable, Sendable {
        case snapshot
        case writePlainText(String)
        case keyDown(CGKeyCode, UInt64)
        case keyUp(CGKeyCode, UInt64)
        case waitAfterPaste(UInt32)
        case restore(DesktopInput.ClipboardSnapshot)
    }

    private final class MockClipboardStore: @unchecked Sendable {
        private let lock = NSLock()
        private var _items: [DesktopInput.ClipboardSnapshot.Item]
        private var _changeCount: Int
        private var _events: [PasteTimelineEvent] = []
        private var _snapshotCount = 0
        private var _writeCount = 0
        private var _restoreCount = 0
        private var _onSnapshot: (@Sendable () -> Void)?
        private var _onWaitAfterPaste: (@Sendable (MockClipboardStore) -> Void)?

        init(
            initialItems: [DesktopInput.ClipboardSnapshot.Item] = [],
            initialChangeCount: Int = 10,
            onSnapshot: (@Sendable () -> Void)? = nil,
            onWaitAfterPaste: (@Sendable (MockClipboardStore) -> Void)? = nil
        ) {
            self._items = initialItems
            self._changeCount = initialChangeCount
            self._onSnapshot = onSnapshot
            self._onWaitAfterPaste = onWaitAfterPaste
        }

        var items: [DesktopInput.ClipboardSnapshot.Item] {
            lock.withLock { _items }
        }

        var changeCount: Int {
            lock.withLock { _changeCount }
        }

        var events: [PasteTimelineEvent] {
            lock.withLock { _events }
        }

        var snapshotCount: Int { lock.withLock { _snapshotCount } }
        var writeCount: Int { lock.withLock { _writeCount } }
        var restoreCount: Int { lock.withLock { _restoreCount } }

        func recordKey(keyCode: CGKeyCode, down: Bool, flags: CGEventFlags) {
            lock.withLock {
                _events.append(down ? .keyDown(keyCode, flags.rawValue) : .keyUp(keyCode, flags.rawValue))
            }
        }

        func simulateExternalCopy(text: String) {
            lock.withLock {
                _changeCount += 1
                _items = [
                    DesktopInput.ClipboardSnapshot.Item(entries: [
                        DesktopInput.ClipboardSnapshot.Entry(
                            typeRawValue: NSPasteboard.PasteboardType.string.rawValue,
                            data: Data(text.utf8)
                        ),
                    ]),
                ]
            }
        }

        func makeBackend() -> DesktopInput.ClipboardBackend {
            DesktopInput.ClipboardBackend(
                snapshot: { [self] in
                    let snap = lock.withLock { () -> DesktopInput.ClipboardSnapshot in
                        _snapshotCount += 1
                        _events.append(.snapshot)
                        return DesktopInput.ClipboardSnapshot(changeCount: _changeCount, items: _items)
                    }
                    let hook = lock.withLock { _onSnapshot }
                    hook?()
                    return snap
                },
                writePlainText: { [self] text in
                    lock.withLock {
                        _writeCount += 1
                        _changeCount += 1
                        _items = [
                            DesktopInput.ClipboardSnapshot.Item(entries: [
                                DesktopInput.ClipboardSnapshot.Entry(
                                    typeRawValue: NSPasteboard.PasteboardType.string.rawValue,
                                    data: Data(text.utf8)
                                ),
                            ]),
                        ]
                        _events.append(.writePlainText(text))
                        return _changeCount
                    }
                },
                changeCount: { [self] in
                    lock.withLock { _changeCount }
                },
                restore: { [self] snapshot in
                    lock.withLock {
                        _restoreCount += 1
                        _changeCount += 1
                        _items = snapshot.items
                        _events.append(.restore(snapshot))
                    }
                },
                waitAfterPaste: { [self] delayUs in
                    lock.withLock {
                        _events.append(.waitAfterPaste(delayUs))
                    }
                    let hook = lock.withLock { _onWaitAfterPaste }
                    hook?(self)
                }
            )
        }
    }

    private func makeRichClipboardItems() -> [DesktopInput.ClipboardSnapshot.Item] {
        [
            DesktopInput.ClipboardSnapshot.Item(entries: [
                DesktopInput.ClipboardSnapshot.Entry(
                    typeRawValue: NSPasteboard.PasteboardType.string.rawValue,
                    data: Data("Original clipboard text".utf8)
                ),
                DesktopInput.ClipboardSnapshot.Entry(
                    typeRawValue: NSPasteboard.PasteboardType.rtf.rawValue,
                    data: Data("{\\rtf1 Original RTF}".utf8)
                ),
            ]),
            DesktopInput.ClipboardSnapshot.Item(entries: [
                DesktopInput.ClipboardSnapshot.Entry(
                    typeRawValue: NSPasteboard.PasteboardType.png.rawValue,
                    data: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A])
                ),
            ]),
        ]
    }

    private func makePeriodGuardProbe(initiallyEnabled: Bool = true) -> (
        guardObj: PeriodSubstitutionGuard,
        writes: SharedLockedBox<[Bool]>
    ) {
        let state = SharedLockedBox(initiallyEnabled)
        let writes = SharedLockedBox<[Bool]>([])
        let guardObj = PeriodSubstitutionGuard(
            readEnabled: { state.value },
            writeEnabled: { newValue in
                state.value = newValue
                writes.mutate { $0.append(newValue) }
            }
        )
        return (guardObj, writes)
    }

    // MARK: - 1. iPhone Mirroring Positive Control ("圣" & "sheng")

    func testScreenContinuityRoutesCJKAndASCIITextThroughAtomicClipboardPasteWithZeroUnicodeChunks() async throws {
        XCTAssertTrue(DesktopInput.clipboardPasteBundleIDs.contains("com.apple.ScreenContinuity"))
        XCTAssertTrue(DesktopInput.requiresClipboardPaste(bundleID: "com.apple.ScreenContinuity"))
        XCTAssertTrue(DesktopInput.requiresClipboardPaste(bundleID: "  COM.APPLE.SCREENCONTINUITY  "))
        XCTAssertFalse(DesktopInput.requiresClipboardPaste(bundleID: "com.google.Chrome"))
        XCTAssertFalse(DesktopInput.requiresClipboardPaste(bundleID: nil))
        XCTAssertFalse(DesktopInput.requiresClipboardPaste(bundleID: ""))

        let originalItems = makeRichClipboardItems()
        let store = MockClipboardStore(initialItems: originalItems, initialChangeCount: 10)
        let unicodeChunks = SharedLockedBox<[[UInt16]]>([])
        let (periodGuard, periodWrites) = makePeriodGuardProbe(initiallyEnabled: true)

        var delegates = CommandExecutor.Delegates()
        delegates.frontmostBundleID = { "com.apple.ScreenContinuity" }
        delegates.clipboardBackend = store.makeBackend()
        delegates.onUnicodeChunkPosted = { chunk in
            unicodeChunks.mutate { $0.append(chunk) }
        }
        delegates.onTextKeyPosted = { code, down, flags in
            store.recordKey(keyCode: code, down: down, flags: flags)
        }

        let executor = CommandExecutor(
            settings: DesktopInput.Settings(postEvents: false),
            physicalMonitor: PhysicalInputMonitor(),
            periodGuard: periodGuard,
            delegates: delegates
        )

        let resCJK = try await executor.execute(SkydiveAppEvent.Command(kind: .text, text: "圣"))
        XCTAssertEqual(resCJK.summary, "Typed 1 character(s).")
        XCTAssertEqual(resCJK.telemetryNote, "clipboard_paste")
        XCTAssertEqual(unicodeChunks.value.count, 0, "postUnicodeChunk must never be called for com.apple.ScreenContinuity")
        XCTAssertEqual(store.items, originalItems, "Original multi-item/multi-type clipboard must be restored intact")

        let resASCII = try await executor.execute(SkydiveAppEvent.Command(kind: .text, text: "sheng"))
        XCTAssertEqual(resASCII.summary, "Typed 5 character(s).")
        XCTAssertEqual(resASCII.telemetryNote, "clipboard_paste")
        XCTAssertEqual(unicodeChunks.value.count, 0, "ASCII text in com.apple.ScreenContinuity must also bypass virtualKey: 0 Unicode chunks")
        XCTAssertEqual(store.items, originalItems)
        XCTAssertEqual(periodWrites.value, [false, true, false, true], "periodGuard.withDisabled must wrap clipboard paste execution")

        let cmdRaw = CGEventFlags.maskCommand.rawValue
        let expectedSnap1 = DesktopInput.ClipboardSnapshot(changeCount: 10, items: originalItems)
        let expectedSnap2 = DesktopInput.ClipboardSnapshot(changeCount: 12, items: originalItems)
        XCTAssertEqual(store.events, [
            .snapshot,
            .writePlainText("圣"),
            .keyDown(CGKeyCode(kVK_ANSI_V), cmdRaw),
            .keyUp(CGKeyCode(kVK_ANSI_V), cmdRaw),
            .waitAfterPaste(DesktopInput.clipboardPasteCommitDelayUs),
            .restore(expectedSnap1),
            .snapshot,
            .writePlainText("sheng"),
            .keyDown(CGKeyCode(kVK_ANSI_V), cmdRaw),
            .keyUp(CGKeyCode(kVK_ANSI_V), cmdRaw),
            .waitAfterPaste(DesktopInput.clipboardPasteCommitDelayUs),
            .restore(expectedSnap2),
        ])
    }

    // MARK: - 2. Concurrent User Copy Protection (changeCount Guard)

    func testClipboardRestoreSkippedWhenChangeCountMutatesDuringPasteWindow() async throws {
        let originalItems = makeRichClipboardItems()
        let store = MockClipboardStore(
            initialItems: originalItems,
            initialChangeCount: 20,
            onWaitAfterPaste: { mockStore in
                // Simulate the user copying fresh content while Continuity is committing Cmd+V.
                mockStore.simulateExternalCopy(text: "User fresh copy")
            }
        )
        let unicodeChunks = SharedLockedBox<[[UInt16]]>([])

        var delegates = CommandExecutor.Delegates()
        delegates.frontmostBundleID = { "com.apple.ScreenContinuity" }
        delegates.clipboardBackend = store.makeBackend()
        delegates.onUnicodeChunkPosted = { chunk in unicodeChunks.mutate { $0.append(chunk) } }
        delegates.onTextKeyPosted = { code, down, flags in
            store.recordKey(keyCode: code, down: down, flags: flags)
        }

        let executor = CommandExecutor(
            settings: DesktopInput.Settings(postEvents: false),
            physicalMonitor: PhysicalInputMonitor(),
            periodGuard: makePeriodGuardProbe(initiallyEnabled: false).guardObj,
            delegates: delegates
        )

        _ = try await executor.execute(SkydiveAppEvent.Command(kind: .text, text: "圣"))

        XCTAssertEqual(unicodeChunks.value.count, 0)
        XCTAssertEqual(store.restoreCount, 0, "Must NEVER overwrite user's concurrent copy when changeCount changed")
        XCTAssertEqual(store.changeCount, 22)
        let expectedUserItems = [
            DesktopInput.ClipboardSnapshot.Item(entries: [
                DesktopInput.ClipboardSnapshot.Entry(
                    typeRawValue: NSPasteboard.PasteboardType.string.rawValue,
                    data: Data("User fresh copy".utf8)
                ),
            ]),
        ]
        XCTAssertEqual(store.items, expectedUserItems)
    }

    // MARK: - 3. Gate-2 inFlightCheck Focus Drift Protection

    func testInFlightCheckBlocksBeforeClipboardWriteAndCmdVWithNotStarted() async throws {
        let originalItems = makeRichClipboardItems()
        let store = MockClipboardStore(initialItems: originalItems, initialChangeCount: 30)
        let unicodeChunks = SharedLockedBox<[[UInt16]]>([])

        var delegates = CommandExecutor.Delegates()
        delegates.frontmostBundleID = { "com.apple.ScreenContinuity" }
        delegates.clipboardBackend = store.makeBackend()
        delegates.checkKeyboardInFlight = { .crossAppFocusDrift }
        delegates.onUnicodeChunkPosted = { chunk in unicodeChunks.mutate { $0.append(chunk) } }
        delegates.onTextKeyPosted = { code, down, flags in
            store.recordKey(keyCode: code, down: down, flags: flags)
        }

        let executor = CommandExecutor(
            settings: DesktopInput.Settings(postEvents: false),
            physicalMonitor: PhysicalInputMonitor(),
            periodGuard: makePeriodGuardProbe(initiallyEnabled: false).guardObj,
            delegates: delegates
        )

        do {
            _ = try await executor.execute(SkydiveAppEvent.Command(kind: .text, text: "圣"))
            XCTFail("Expected inFlightCheck to block paste before touching clipboard")
        } catch let err as DesktopControlError {
            guard case .keyboardTargetBlocked(let deliveryState, let reason, _) = err else {
                return XCTFail("Expected keyboardTargetBlocked, got \(err)")
            }
            XCTAssertEqual(deliveryState, .notStarted)
            XCTAssertEqual(reason, .crossAppFocusDrift)
        }

        XCTAssertEqual(store.snapshotCount, 0, "Blocked pre-paste check must not touch clipboard snapshot")
        XCTAssertEqual(store.writeCount, 0, "Blocked pre-paste check must not write clipboard")
        XCTAssertEqual(store.restoreCount, 0)
        XCTAssertTrue(store.events.isEmpty, "No Cmd+V or clipboard operations may occur when blocked")
        XCTAssertEqual(unicodeChunks.value.count, 0)
        XCTAssertEqual(store.items, originalItems)
        XCTAssertEqual(store.changeCount, 30)
    }

    func testInFlightDriftDuringClipboardSnapshotRestoresImmediatelyWithoutPostingCmdV() async throws {
        let originalItems = makeRichClipboardItems()
        let drifted = SharedLockedBox(false)
        let store = MockClipboardStore(
            initialItems: originalItems,
            initialChangeCount: 40,
            onSnapshot: {
                drifted.value = true
            }
        )

        var delegates = CommandExecutor.Delegates()
        delegates.frontmostBundleID = { "com.apple.ScreenContinuity" }
        delegates.clipboardBackend = store.makeBackend()
        delegates.checkKeyboardInFlight = {
            drifted.value ? .focusGenerationDrifted : nil
        }
        delegates.onTextKeyPosted = { code, down, flags in
            store.recordKey(keyCode: code, down: down, flags: flags)
        }

        let executor = CommandExecutor(
            settings: DesktopInput.Settings(postEvents: false),
            physicalMonitor: PhysicalInputMonitor(),
            periodGuard: makePeriodGuardProbe(initiallyEnabled: false).guardObj,
            delegates: delegates
        )

        do {
            _ = try await executor.execute(SkydiveAppEvent.Command(kind: .text, text: "sheng"))
            XCTFail("Expected post-snapshot drift to abort before Cmd+V")
        } catch let err as DesktopControlError {
            guard case .keyboardTargetBlocked(let deliveryState, let reason, _) = err else {
                return XCTFail("Expected keyboardTargetBlocked, got \(err)")
            }
            XCTAssertEqual(deliveryState, .notStarted)
            XCTAssertEqual(reason, .focusGenerationDrifted)
        }

        XCTAssertEqual(store.items, originalItems, "Original clipboard must be restored immediately when aborting before Cmd+V")
        XCTAssertEqual(store.events, [
            .snapshot,
            .writePlainText("sheng"),
            .restore(DesktopInput.ClipboardSnapshot(changeCount: 40, items: originalItems)),
        ], "Must skip Cmd+V and post-paste commit wait when aborted before keyDown")
    }

    // MARK: - 4. Regular macOS Apps Negative Control (Zero Regression on postUnicodeChunk)

    func testRegularDesktopAppContinuesUsingPostUnicodeChunkWithoutTouchingClipboard() async throws {
        let originalItems = makeRichClipboardItems()
        let store = MockClipboardStore(initialItems: originalItems, initialChangeCount: 50)
        let unicodeChunks = SharedLockedBox<[[UInt16]]>([])

        var delegates = CommandExecutor.Delegates()
        delegates.frontmostBundleID = { "com.google.Chrome" }
        delegates.clipboardBackend = store.makeBackend()
        delegates.onUnicodeChunkPosted = { chunk in unicodeChunks.mutate { $0.append(chunk) } }
        delegates.onTextKeyPosted = { code, down, flags in
            store.recordKey(keyCode: code, down: down, flags: flags)
        }

        let executor = CommandExecutor(
            settings: DesktopInput.Settings(postEvents: false),
            physicalMonitor: PhysicalInputMonitor(),
            periodGuard: makePeriodGuardProbe(initiallyEnabled: false).guardObj,
            delegates: delegates
        )

        let resCJK = try await executor.execute(SkydiveAppEvent.Command(kind: .text, text: "圣"))
        let resASCII = try await executor.execute(SkydiveAppEvent.Command(kind: .text, text: "sheng"))

        XCTAssertEqual(resCJK.summary, "Typed 1 character(s).")
        XCTAssertNil(resCJK.telemetryNote)
        XCTAssertEqual(resASCII.summary, "Typed 5 character(s).")
        XCTAssertNil(resASCII.telemetryNote)

        let decodedChunks = unicodeChunks.value.map { String(utf16CodeUnits: $0, count: $0.count) }
        XCTAssertEqual(decodedChunks, ["圣", "sh", "en", "g"], "Native macOS apps must preserve exact short-text chunking")
        XCTAssertEqual(store.snapshotCount, 0)
        XCTAssertEqual(store.writeCount, 0)
        XCTAssertEqual(store.restoreCount, 0)
        XCTAssertTrue(store.events.isEmpty)
        XCTAssertEqual(store.changeCount, 50)
    }

    // MARK: - 5. Multiline + Tab Interleaving & Mid-Sequence Partial Abort

    func testMultilineAndTabTextInScreenContinuityInterleavesSegmentedPasteWithReturnAndTab() async throws {
        let originalItems = makeRichClipboardItems()
        let store = MockClipboardStore(initialItems: originalItems, initialChangeCount: 60)
        let unicodeChunks = SharedLockedBox<[[UInt16]]>([])

        var delegates = CommandExecutor.Delegates()
        delegates.frontmostBundleID = { "com.apple.ScreenContinuity" }
        delegates.clipboardBackend = store.makeBackend()
        delegates.onUnicodeChunkPosted = { chunk in unicodeChunks.mutate { $0.append(chunk) } }
        delegates.onTextKeyPosted = { code, down, flags in
            store.recordKey(keyCode: code, down: down, flags: flags)
        }

        let executor = CommandExecutor(
            settings: DesktopInput.Settings(postEvents: false),
            physicalMonitor: PhysicalInputMonitor(),
            periodGuard: makePeriodGuardProbe(initiallyEnabled: false).guardObj,
            delegates: delegates
        )

        let result = try await executor.execute(SkydiveAppEvent.Command(kind: .text, text: "圣\nsheng\t测试"))
        XCTAssertEqual(result.summary, "Typed 10 character(s).")
        XCTAssertEqual(result.telemetryNote, "clipboard_paste")
        XCTAssertEqual(unicodeChunks.value.count, 0)
        XCTAssertEqual(store.items, originalItems)

        let cmdRaw = CGEventFlags.maskCommand.rawValue
        let emptyFlags: UInt64 = 0
        XCTAssertEqual(store.events, [
            .snapshot,
            .writePlainText("圣"),
            .keyDown(CGKeyCode(kVK_ANSI_V), cmdRaw),
            .keyUp(CGKeyCode(kVK_ANSI_V), cmdRaw),
            .waitAfterPaste(DesktopInput.clipboardPasteCommitDelayUs),
            .restore(DesktopInput.ClipboardSnapshot(changeCount: 60, items: originalItems)),
            .keyDown(36, emptyFlags),
            .keyUp(36, emptyFlags),
            .snapshot,
            .writePlainText("sheng"),
            .keyDown(CGKeyCode(kVK_ANSI_V), cmdRaw),
            .keyUp(CGKeyCode(kVK_ANSI_V), cmdRaw),
            .waitAfterPaste(DesktopInput.clipboardPasteCommitDelayUs),
            .restore(DesktopInput.ClipboardSnapshot(changeCount: 62, items: originalItems)),
            .keyDown(48, emptyFlags),
            .keyUp(48, emptyFlags),
            .snapshot,
            .writePlainText("测试"),
            .keyDown(CGKeyCode(kVK_ANSI_V), cmdRaw),
            .keyUp(CGKeyCode(kVK_ANSI_V), cmdRaw),
            .waitAfterPaste(DesktopInput.clipboardPasteCommitDelayUs),
            .restore(DesktopInput.ClipboardSnapshot(changeCount: 64, items: originalItems)),
        ])
    }

    func testMultilineInFlightDriftAfterFirstSegmentReportsPartiallyDeliveredWithoutSecondClipboardWrite() async throws {
        let originalItems = makeRichClipboardItems()
        let store = MockClipboardStore(initialItems: originalItems, initialChangeCount: 70)
        let drifted = SharedLockedBox(false)

        var delegates = CommandExecutor.Delegates()
        delegates.frontmostBundleID = { "com.apple.ScreenContinuity" }
        delegates.clipboardBackend = store.makeBackend()
        delegates.checkKeyboardInFlight = {
            drifted.value ? .windowChanged : nil
        }
        delegates.onTextKeyPosted = { code, down, flags in
            store.recordKey(keyCode: code, down: down, flags: flags)
            // Drift right after Return keyUp, before segment 2 ("sheng").
            if code == 36 && !down {
                drifted.value = true
            }
        }

        let executor = CommandExecutor(
            settings: DesktopInput.Settings(postEvents: false),
            physicalMonitor: PhysicalInputMonitor(),
            periodGuard: makePeriodGuardProbe(initiallyEnabled: false).guardObj,
            delegates: delegates
        )

        do {
            _ = try await executor.execute(SkydiveAppEvent.Command(kind: .text, text: "圣\nsheng"))
            XCTFail("Expected segment 2 to abort after window drift")
        } catch let err as DesktopControlError {
            guard case .keyboardTargetBlocked(let deliveryState, let reason, _) = err else {
                return XCTFail("Expected keyboardTargetBlocked, got \(err)")
            }
            XCTAssertEqual(deliveryState, .partiallyDelivered)
            XCTAssertEqual(reason, .windowChanged)
        }

        XCTAssertEqual(store.writeCount, 1, "Segment 2 must never be written to clipboard after drift")
        XCTAssertEqual(store.restoreCount, 1, "Segment 1 must have restored the original clipboard")
        XCTAssertEqual(store.items, originalItems)
    }

    // MARK: - 6. Existing Safety Gates (Held Key, Policy, Secure Input, ExecutionPermit, Physical Conflict)

    func testSafetyGatesBlockBeforeTouchingClipboardInScreenContinuity() async throws {
        let originalItems = makeRichClipboardItems()

        // 6a. Held modifier -> useReleaseBeforeText
        do {
            let store = MockClipboardStore(initialItems: originalItems, initialChangeCount: 80)
            var delegates = CommandExecutor.Delegates()
            delegates.frontmostBundleID = { "com.apple.ScreenContinuity" }
            delegates.clipboardBackend = store.makeBackend()
            let executor = CommandExecutor(
                settings: DesktopInput.Settings(postEvents: false),
                physicalMonitor: PhysicalInputMonitor(),
                periodGuard: makePeriodGuardProbe(initiallyEnabled: false).guardObj,
                delegates: delegates
            )
            _ = try await executor.execute(SkydiveAppEvent.Command(kind: .hold, keyToken: "shift"))
            do {
                _ = try await executor.execute(SkydiveAppEvent.Command(kind: .text, text: "圣"))
                XCTFail("Expected useReleaseBeforeText")
            } catch let err as DesktopControlError {
                XCTAssertEqual(err, .useReleaseBeforeText)
            }
            XCTAssertEqual(store.writeCount, 0)
        }

        // 6b. Safety policy blocked
        do {
            let store = MockClipboardStore(initialItems: originalItems, initialChangeCount: 80)
            var delegates = CommandExecutor.Delegates()
            delegates.frontmostBundleID = { "com.apple.ScreenContinuity" }
            delegates.clipboardBackend = store.makeBackend()
            delegates.checkSafetyPolicy = { _, _ in "blocked by policy" }
            let executor = CommandExecutor(
                settings: DesktopInput.Settings(postEvents: false),
                physicalMonitor: PhysicalInputMonitor(),
                periodGuard: makePeriodGuardProbe(initiallyEnabled: false).guardObj,
                delegates: delegates
            )
            do {
                _ = try await executor.execute(SkydiveAppEvent.Command(kind: .text, text: "圣"))
                XCTFail("Expected safetyBlocked")
            } catch let err as DesktopControlError {
                XCTAssertEqual(err, .safetyBlocked("blocked by policy"))
            }
            XCTAssertEqual(store.writeCount, 0)
        }

        // 6c. Secure Input active
        do {
            let store = MockClipboardStore(initialItems: originalItems, initialChangeCount: 80)
            var delegates = CommandExecutor.Delegates()
            delegates.frontmostBundleID = { "com.apple.ScreenContinuity" }
            delegates.clipboardBackend = store.makeBackend()
            delegates.checkSecureInput = { true }
            let executor = CommandExecutor(
                settings: DesktopInput.Settings(postEvents: false),
                physicalMonitor: PhysicalInputMonitor(),
                periodGuard: makePeriodGuardProbe(initiallyEnabled: false).guardObj,
                delegates: delegates
            )
            do {
                _ = try await executor.execute(SkydiveAppEvent.Command(kind: .text, text: "圣"))
                XCTFail("Expected secureInputActive")
            } catch let err as DesktopControlError {
                XCTAssertEqual(err, .secureInputActive)
            }
            XCTAssertEqual(store.writeCount, 0)
        }

        // 6d. ExecutionPermit blocked by physicalYield
        do {
            let store = MockClipboardStore(initialItems: originalItems, initialChangeCount: 80)
            var delegates = CommandExecutor.Delegates()
            delegates.frontmostBundleID = { "com.apple.ScreenContinuity" }
            delegates.clipboardBackend = store.makeBackend()
            let executor = CommandExecutor(
                settings: DesktopInput.Settings(postEvents: false),
                physicalMonitor: PhysicalInputMonitor(),
                periodGuard: makePeriodGuardProbe(initiallyEnabled: false).guardObj,
                delegates: delegates
            )
            let permit = ExecutionPermit()
            permit.addBlocker(.physicalYield)
            do {
                _ = try await ExecutionPermit.$current.withValue(permit) {
                    try await executor.execute(SkydiveAppEvent.Command(kind: .text, text: "圣"))
                }
                XCTFail("Expected withheldBeforeDispatch")
            } catch let err as DesktopControlError {
                XCTAssertEqual(err, .withheldBeforeDispatch)
            }
            XCTAssertEqual(store.writeCount, 0)
        }

        // 6e. PhysicalInputMonitor active keyboard conflict
        do {
            let store = MockClipboardStore(initialItems: originalItems, initialChangeCount: 80)
            let monitor = PhysicalInputMonitor()
            monitor.recordObservedKeyDown(keyCode: 0)
            var delegates = CommandExecutor.Delegates()
            delegates.frontmostBundleID = { "com.apple.ScreenContinuity" }
            delegates.clipboardBackend = store.makeBackend()
            let executor = CommandExecutor(
                settings: DesktopInput.Settings(postEvents: false),
                physicalMonitor: monitor,
                periodGuard: makePeriodGuardProbe(initiallyEnabled: false).guardObj,
                delegates: delegates
            )
            do {
                _ = try await executor.execute(SkydiveAppEvent.Command(kind: .text, text: "圣"))
                XCTFail("Expected userInputConflict")
            } catch let err as DesktopControlError {
                guard case .userInputConflict = err else {
                    return XCTFail("Expected userInputConflict, got \(err)")
                }
            }
            XCTAssertEqual(store.writeCount, 0)
        }
    }

    // MARK: - 7. Real AppKit NSPasteboard Round-Trip (Isolated Unique Pasteboard, Never Touches .general)

    func testPasteboardBackendPreservesMultiItemMultiTypeAndEmptyPasteboardWithoutTouchingGeneral() throws {
        let uniquePB = NSPasteboard.withUniqueName()
        defer { uniquePB.releaseGlobally() }

        let backend = DesktopInput.ClipboardBackend.makePasteboardBackend(pasteboardName: uniquePB.name.rawValue)

        // 7a. Seed multi-item, multi-type data onto isolated pasteboard.
        let rtfData = Data("{\\rtf1\\ansi Hello \\b Bold\\b0}".utf8)
        let customType = NSPasteboard.PasteboardType("com.copilot.skydive.test.custom-uttype")
        let customData = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x42])

        let item1 = NSPasteboardItem()
        XCTAssertTrue(item1.setString("Prior text", forType: .string))
        XCTAssertTrue(item1.setData(rtfData, forType: .rtf))
        let item2 = NSPasteboardItem()
        XCTAssertTrue(item2.setData(customData, forType: customType))
        _ = uniquePB.clearContents()
        XCTAssertTrue(uniquePB.writeObjects([item1, item2]))

        let snap = backend.snapshot()
        XCTAssertEqual(snap.items.count, 2)

        let writtenCount = try XCTUnwrap(backend.writePlainText("圣"))
        XCTAssertEqual(backend.changeCount(), writtenCount)
        XCTAssertEqual(uniquePB.string(forType: .string), "圣")
        XCTAssertEqual(uniquePB.pasteboardItems?.count, 1)

        backend.restore(snap)
        let restoredItems = try XCTUnwrap(uniquePB.pasteboardItems)
        XCTAssertEqual(restoredItems.count, 2)
        XCTAssertEqual(restoredItems[0].string(forType: .string), "Prior text")
        XCTAssertEqual(restoredItems[0].data(forType: .rtf), rtfData)
        XCTAssertEqual(restoredItems[1].data(forType: customType), customData)

        // 7b. Empty pasteboard snapshot -> write -> restore returns to empty.
        _ = uniquePB.clearContents()
        let emptySnap = backend.snapshot()
        XCTAssertTrue(emptySnap.items.isEmpty)

        _ = try XCTUnwrap(backend.writePlainText("sheng"))
        XCTAssertEqual(uniquePB.string(forType: .string), "sheng")

        backend.restore(emptySnap)
        XCTAssertTrue((uniquePB.pasteboardItems ?? []).isEmpty)
    }

    // MARK: - 8. DesktopSession End-to-End Wiring (iPhone Mirroring vs Spotlight Overlay Over iPhone Mirroring)

    private actor ClipboardPasteSessionMockTransport: RealtimeTransport {
        private var handler: (@Sendable (RealtimeEvent) -> Void)?
        private(set) var sentTexts: [String] = []

        func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {
            self.handler = handler
        }

        func connect() async throws {}
        func disconnect() async {}
        func connected() async -> Bool { true }
        func appendAudioPCM16(_ pcmData: Data) async {}
        func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
            sentTexts.append(text)
        }
        func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
        func createResponse() async throws {}
        func cancelResponse() async {}
        func resetConversation(rotateCacheKey: Bool) async {}
    }

    private func makeTestFrame() throws -> CapturedFrame {
        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: 1280,
                height: 720,
                bitsPerComponent: 8,
                bytesPerRow: 1280 * 4,
                space: cs,
                bitmapInfo: bitmapInfo
            )
        )
        let img = try XCTUnwrap(ctx.makeImage())
        let geom = DisplayGeometry(
            displayID: 1,
            originX: 0,
            originY: 0,
            screenWidth: 2560,
            screenHeight: 1440,
            imageWidth: 1280,
            imageHeight: 720,
            backingScaleFactor: 2.0
        )
        return CapturedFrame(
            cgImage: img,
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            geometry: geom,
            thumbnail: [UInt8](repeating: 42, count: 640),
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
    }

    @MainActor
    func testDesktopSessionRoutesScreenContinuityViaClipboardPasteAndSpotlightOverlayViaUnicode() async throws {
        let frame = try makeTestFrame()
        let transport = ClipboardPasteSessionMockTransport()
        let mirroringApp = AppIdentity(name: "iPhone Mirroring", bundleID: "com.apple.ScreenContinuity", pid: 901)
        let spotlightOpen = SharedLockedBox(false)
        let originalItems = makeRichClipboardItems()
        let store = MockClipboardStore(initialItems: originalItems, initialChangeCount: 100)
        let unicodeChunks = SharedLockedBox<[[UInt16]]>([])

        let env = DesktopEnvironment(
            captureFrame: { _ in frame },
            frontmostAppProvider: { mirroringApp },
            clickAction: { _, _, _, _ in },
            postActionSleep: { _ in },
            symbolicShortcut: { _ in
                spotlightOpen.value = true
                return (true, "Opened Spotlight")
            },
            isSpotlightVisible: { spotlightOpen.value }
        )

        let suiteName = "skydive.clipboard-paste.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let session = DesktopSession(
            state: AppState(userDefaults: defaults),
            config: EnvConfig(values: ["SKYDIVE_POINTER_MARKER": "0"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: ActionGate(),
            environment: env
        )
        session.commandExecutor.delegates.clipboardBackend = store.makeBackend()
        session.commandExecutor.delegates.onUnicodeChunkPosted = { chunk in
            unicodeChunks.mutate { $0.append(chunk) }
        }
        session.commandExecutor.delegates.onTextKeyPosted = { code, down, flags in
            store.recordKey(keyCode: code, down: down, flags: flags)
        }
        session.keyboardTargetGuardProbes = KeyboardTargetGuard.Probes(
            observeTarget: {
                KeyboardTargetSnapshot(
                    process: KeyboardProcessIdentity(
                        pid: mirroringApp.pid,
                        bundleID: mirroringApp.bundleID,
                        appName: mirroringApp.name
                    ),
                    windowID: 9010,
                    spotlightState: spotlightOpen.value ? .queryReady : .closed,
                    spotlightFocus: spotlightOpen.value ? .injected : nil,
                    focusGeneration: 1
                )
            },
            focusGeneration: { 1 },
            isProcessAlive: { $0.pid == mirroringApp.pid },
            isSecureInputActive: { false },
            isComposerFocused: { false },
            spotlightState: { spotlightOpen.value ? .queryReady : .closed },
            spotlightFocus: { spotlightOpen.value ? .injected : nil }
        )

        // 8a. Direct text into iPhone Mirroring -> routes via atomic clipboard paste, 0 Unicode chunks.
        session.submitTextPrompt("Search in iPhone Mirroring")
        let sent1 = await waitUntil(timeoutSeconds: 2.0) { await transport.sentTexts.count == 1 }
        XCTAssertTrue(sent1)

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("click\ntext 圣\n"))
        session.dispatchEventForTesting(.responseDone)

        let sent2 = await waitUntil(timeoutSeconds: 2.0) { await transport.sentTexts.count == 2 }
        XCTAssertTrue(sent2)
        XCTAssertEqual(unicodeChunks.value.count, 0, "Direct iPhone Mirroring typing must use clipboard paste")
        XCTAssertEqual(store.writeCount, 1)
        XCTAssertEqual(store.restoreCount, 1)
        XCTAssertEqual(store.items, originalItems)

        // 8b. Spotlight opened over iPhone Mirroring -> keeps native Unicode chunk path, never touches clipboard again.
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("hotkey spotlight\ntext Safari\n"))
        session.dispatchEventForTesting(.responseDone)

        let sent3 = await waitUntil(timeoutSeconds: 2.0) { await transport.sentTexts.count == 3 }
        XCTAssertTrue(sent3)
        let spotlightDecoded = unicodeChunks.value.map { String(utf16CodeUnits: $0, count: $0.count) }
        XCTAssertEqual(spotlightDecoded, ["Sa", "fa", "ri"], "Spotlight over iPhone Mirroring must stay on native Unicode path")
        XCTAssertEqual(store.writeCount, 1, "Spotlight typing must not touch clipboard")
    }
}
