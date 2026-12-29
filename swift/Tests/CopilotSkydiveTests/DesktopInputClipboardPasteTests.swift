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
        private var _onSnapshot: (@Sendable (MockClipboardStore) -> Void)?
        private var _onAfterWrite: (@Sendable (MockClipboardStore) -> Void)?
        private var _onWaitAfterPaste: (@Sendable (MockClipboardStore) -> Void)?
        private var _restoreShouldSucceed: Bool

        init(
            initialItems: [DesktopInput.ClipboardSnapshot.Item] = [],
            initialChangeCount: Int = 10,
            restoreShouldSucceed: Bool = true,
            onSnapshot: (@Sendable (MockClipboardStore) -> Void)? = nil,
            onAfterWrite: (@Sendable (MockClipboardStore) -> Void)? = nil,
            onWaitAfterPaste: (@Sendable (MockClipboardStore) -> Void)? = nil
        ) {
            self._items = initialItems
            self._changeCount = initialChangeCount
            self._restoreShouldSucceed = restoreShouldSucceed
            self._onSnapshot = onSnapshot
            self._onAfterWrite = onAfterWrite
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
                    hook?(self)
                    return snap
                },
                writePlainText: { [self] text, fallbackSnapshot in
                    let result = lock.withLock { () -> DesktopInput.ClipboardWriteResult in
                        guard _changeCount == fallbackSnapshot.changeCount else {
                            return .concurrentChange
                        }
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
                        return .written(changeCount: _changeCount)
                    }
                    if case .written = result {
                        let hook = lock.withLock { _onAfterWrite }
                        hook?(self)
                    }
                    return result
                },
                changeCount: { [self] in
                    lock.withLock { _changeCount }
                },
                restoreIfUnchanged: { [self] snapshot, expectedChangeCount in
                    lock.withLock {
                        guard _changeCount == expectedChangeCount else { return true }
                        _restoreCount += 1
                        _events.append(.restore(snapshot))
                        guard _restoreShouldSucceed else { return false }
                        _changeCount += 1
                        _items = snapshot.items
                        return true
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

    func testInFlightDriftDuringClipboardSnapshotAbortsBeforeWritingClipboard() async throws {
        let originalItems = makeRichClipboardItems()
        let drifted = SharedLockedBox(false)
        let store = MockClipboardStore(
            initialItems: originalItems,
            initialChangeCount: 40,
            onSnapshot: { _ in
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
            XCTFail("Expected post-snapshot drift to abort before clipboard write")
        } catch let err as DesktopControlError {
            guard case .keyboardTargetBlocked(let deliveryState, let reason, _) = err else {
                return XCTFail("Expected keyboardTargetBlocked, got \(err)")
            }
            XCTAssertEqual(deliveryState, .notStarted)
            XCTAssertEqual(reason, .focusGenerationDrifted)
        }

        XCTAssertEqual(store.items, originalItems)
        XCTAssertEqual(store.writeCount, 0, "Post-snapshot drift must abort before mutating the clipboard")
        XCTAssertEqual(store.events, [.snapshot])
    }

    func testInFlightDriftAfterClipboardWriteRestoresImmediatelyWithoutPostingCmdV() async throws {
        let originalItems = makeRichClipboardItems()
        let drifted = SharedLockedBox(false)
        let store = MockClipboardStore(
            initialItems: originalItems,
            initialChangeCount: 44,
            onAfterWrite: { _ in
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
            XCTFail("Expected post-write drift to abort before Cmd+V")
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
            .restore(DesktopInput.ClipboardSnapshot(changeCount: 44, items: originalItems)),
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

    // MARK: - 7. Real AppKit NSPasteboard Round-Trip, Main-Thread Dispatch & Transient/AutoGenerated Markers

    func testPasteboardBackendPreservesMultiItemMultiTypeTransientMarkersAndMainThreadDispatch() async throws {
        let uniquePB = NSPasteboard.withUniqueName()
        defer { uniquePB.releaseGlobally() }

        let mainThreadAudit = SharedLockedBox<[(String, Bool)]>([])
        let sawTransientMarker = SharedLockedBox(false)
        let sawAutoGeneratedMarker = SharedLockedBox(false)
        let sawPastedText = SharedLockedBox<String?>(nil)
        let pbName = uniquePB.name.rawValue

        var backend = DesktopInput.ClipboardBackend.makePasteboardBackend(
            pasteboardName: pbName,
            onMainThreadOperation: { op, isMain in
                mainThreadAudit.mutate { $0.append((op, isMain)) }
            }
        )
        backend.waitAfterPaste = { _ in
            VirtualInput.runOnMainSync {
                let pb = NSPasteboard(name: NSPasteboard.Name(pbName))
                let item = pb.pasteboardItems?.first
                sawPastedText.value = item?.string(forType: .string)
                sawTransientMarker.value = (item?.data(forType: DesktopInput.transientPasteboardType) == Data())
                sawAutoGeneratedMarker.value = (item?.data(forType: DesktopInput.autoGeneratedPasteboardType) == Data())
            }
        }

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

        // Drive through real `CommandExecutor.executeText` (runs off-main on `VirtualInput.inputQueue`).
        var delegates = CommandExecutor.Delegates()
        delegates.frontmostBundleID = { "com.apple.ScreenContinuity" }
        delegates.clipboardBackend = backend
        let executor = CommandExecutor(
            settings: DesktopInput.Settings(postEvents: false),
            physicalMonitor: PhysicalInputMonitor(),
            periodGuard: makePeriodGuardProbe(initiallyEnabled: false).guardObj,
            delegates: delegates
        )

        let result = try await executor.execute(SkydiveAppEvent.Command(kind: .text, text: "圣"))
        XCTAssertEqual(result.telemetryNote, "clipboard_paste")
        XCTAssertEqual(sawPastedText.value, "圣")
        XCTAssertTrue(sawTransientMarker.value, "Temporary paste item must carry org.nspasteboard.TransientType empty Data")
        XCTAssertTrue(sawAutoGeneratedMarker.value, "Temporary paste item must carry org.nspasteboard.AutoGeneratedType empty Data")

        // Every single NSPasteboard operation called from off-main `inputQueue` MUST have executed on the main thread,
        // and final changeCount check + restore MUST be merged into a single atomic `restoreIfUnchanged` call.
        let audit = mainThreadAudit.value
        XCTAssertEqual(
            audit.map(\.0),
            ["snapshot", "changeCount", "writePlainText", "changeCount", "restoreIfUnchanged"],
            "Final changeCount validation and restore must execute in one atomic main-thread call"
        )
        for (op, isMain) in audit {
            XCTAssertTrue(isMain, "NSPasteboard operation '\(op)' must execute strictly on the main thread")
        }

        let restoredItems = try XCTUnwrap(uniquePB.pasteboardItems)
        XCTAssertEqual(restoredItems.count, 2)
        XCTAssertEqual(restoredItems[0].string(forType: .string), "Prior text")
        XCTAssertEqual(restoredItems[0].data(forType: .rtf), rtfData)
        XCTAssertEqual(restoredItems[1].data(forType: customType), customData)

        // 7b. Empty pasteboard snapshot -> write -> restore returns to empty.
        _ = uniquePB.clearContents()
        let emptySnap = backend.snapshot()
        XCTAssertTrue(emptySnap.items.isEmpty)

        guard case .written(let emptyWrittenCount) = backend.writePlainText("sheng", emptySnap) else {
            return XCTFail("Expected .written on empty pasteboard")
        }
        XCTAssertEqual(uniquePB.string(forType: .string), "sheng")

        XCTAssertTrue(backend.restoreIfUnchanged(emptySnap, emptyWrittenCount))
        XCTAssertTrue((uniquePB.pasteboardItems ?? []).isEmpty)
    }

    func testRestoreIfUnchangedChecksAndRestoresAtomicallyInSingleMainThreadCall() async throws {
        let uniquePB = NSPasteboard.withUniqueName()
        defer { uniquePB.releaseGlobally() }

        let audit = SharedLockedBox<[(String, Bool)]>([])
        let backend = DesktopInput.ClipboardBackend.makePasteboardBackend(
            pasteboardName: uniquePB.name.rawValue,
            onMainThreadOperation: { op, isMain in
                audit.mutate { $0.append((op, isMain)) }
            }
        )

        // Seed original item, snapshot, and write temporary text.
        _ = uniquePB.clearContents()
        XCTAssertTrue(uniquePB.setString("Original value", forType: .string))
        let snap = backend.snapshot()
        guard case .written(let writtenCount) = backend.writePlainText("Temp value", snap) else {
            return XCTFail("Expected .written")
        }
        audit.value = []

        // Case A: Matching changeCount invoked off-main -> single main-thread `restoreIfUnchanged` call restores content.
        let restoredMatched = await VirtualInput.performOffMain {
            backend.restoreIfUnchanged(snap, writtenCount)
        }
        XCTAssertTrue(restoredMatched)
        XCTAssertEqual(audit.value.map(\.0), ["restoreIfUnchanged"])
        XCTAssertEqual(audit.value.map(\.1), [true])
        XCTAssertEqual(uniquePB.string(forType: .string), "Original value")

        // Case B: Mismatched changeCount (concurrent user copy) invoked off-main -> single main-thread call skips restore cleanly.
        _ = uniquePB.clearContents()
        XCTAssertTrue(uniquePB.setString("User concurrent copy", forType: .string))
        audit.value = []

        let skippedOnDrift = await VirtualInput.performOffMain {
            backend.restoreIfUnchanged(snap, writtenCount)
        }
        XCTAssertTrue(skippedOnDrift, "Skipping restore on concurrent user copy is not a restore failure")
        XCTAssertEqual(audit.value.map(\.0), ["restoreIfUnchanged"])
        XCTAssertEqual(audit.value.map(\.1), [true])
        XCTAssertEqual(uniquePB.string(forType: .string), "User concurrent copy")
    }

    // MARK: - 9. Round-1 P1/P2 Negative Controls (Write Failure Restore, Pre-Cmd+V Ownership, Restore Failure, KeyUp Failure, Synthetic Tag)

    func testWritePlainTextFailureAfterClearImmediatelyRestoresOriginalPasteboard() async throws {
        let uniquePB = NSPasteboard.withUniqueName()
        defer { uniquePB.releaseGlobally() }

        let rtfData = Data("{\\rtf1\\ansi Important RTF}".utf8)
        let origItem = NSPasteboardItem()
        XCTAssertTrue(origItem.setString("Must not be lost", forType: .string))
        XCTAssertTrue(origItem.setData(rtfData, forType: .rtf))
        _ = uniquePB.clearContents()
        XCTAssertTrue(uniquePB.writeObjects([origItem]))

        // Simulate `pb.clearContents()` succeeding and `pb.writeObjects([item])` failing.
        let backend = DesktopInput.ClipboardBackend.makePasteboardBackend(
            pasteboardName: uniquePB.name.rawValue,
            writeObjectsOverride: { _, _ in false }
        )
        let postedKeys = SharedLockedBox<[(CGKeyCode, Bool)]>([])

        var delegates = CommandExecutor.Delegates()
        delegates.frontmostBundleID = { "com.apple.ScreenContinuity" }
        delegates.clipboardBackend = backend
        delegates.onTextKeyPosted = { code, down, _ in
            postedKeys.mutate { $0.append((code, down)) }
        }

        let executor = CommandExecutor(
            settings: DesktopInput.Settings(postEvents: false),
            physicalMonitor: PhysicalInputMonitor(),
            periodGuard: makePeriodGuardProbe(initiallyEnabled: false).guardObj,
            delegates: delegates
        )

        do {
            _ = try await executor.execute(SkydiveAppEvent.Command(kind: .text, text: "圣"))
            XCTFail("Expected executionFailed on clipboard write failure")
        } catch let err as DesktopControlError {
            guard case .executionFailed(let msg) = err else {
                return XCTFail("Expected executionFailed, got \(err)")
            }
            XCTAssertTrue(msg.contains("Failed to write text segment to clipboard"))
        }

        XCTAssertTrue(postedKeys.value.isEmpty, "Must never post Cmd+V when clipboard write fails")
        let restored = try XCTUnwrap(uniquePB.pasteboardItems)
        XCTAssertEqual(restored.count, 1, "Original clipboard item must be immediately restored after failed write")
        XCTAssertEqual(restored[0].string(forType: .string), "Must not be lost")
        XCTAssertEqual(restored[0].data(forType: .rtf), rtfData)
    }

    func testRestoreFailureSurfacesObservableTelemetryNoteInsteadOfSilentSwallow() async throws {
        let originalItems = makeRichClipboardItems()
        let store = MockClipboardStore(
            initialItems: originalItems,
            initialChangeCount: 110,
            restoreShouldSucceed: false
        )

        var delegates = CommandExecutor.Delegates()
        delegates.frontmostBundleID = { "com.apple.ScreenContinuity" }
        delegates.clipboardBackend = store.makeBackend()

        let executor = CommandExecutor(
            settings: DesktopInput.Settings(postEvents: false),
            physicalMonitor: PhysicalInputMonitor(),
            periodGuard: makePeriodGuardProbe(initiallyEnabled: false).guardObj,
            delegates: delegates
        )

        let result = try await executor.execute(SkydiveAppEvent.Command(kind: .text, text: "圣"))
        XCTAssertEqual(store.restoreCount, 1)
        XCTAssertEqual(result.telemetryNote, "clipboard_paste_restore_failed")
    }

    func testConcurrentClipboardChangeBetweenSnapshotAndWriteAbortsWithoutOverwritingUserCopy() async throws {
        let originalItems = makeRichClipboardItems()
        let store = MockClipboardStore(
            initialItems: originalItems,
            initialChangeCount: 120,
            onSnapshot: { mockStore in
                mockStore.simulateExternalCopy(text: "User copy during snapshot")
            }
        )

        var delegates = CommandExecutor.Delegates()
        delegates.frontmostBundleID = { "com.apple.ScreenContinuity" }
        delegates.clipboardBackend = store.makeBackend()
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
            XCTFail("Expected userInputConflict when clipboard changed between snapshot and write")
        } catch let err as DesktopControlError {
            guard case .userInputConflict = err else {
                return XCTFail("Expected userInputConflict, got \(err)")
            }
        }

        XCTAssertEqual(store.writeCount, 0, "Must never overwrite clipboard after concurrent change during snapshot")
        XCTAssertEqual(store.restoreCount, 0)
        XCTAssertEqual(store.events, [.snapshot])
        XCTAssertEqual(store.items.first?.entries.first?.data, Data("User copy during snapshot".utf8))
    }

    func testConcurrentClipboardChangeBetweenWriteAndCmdVAbortsWithoutPastingOrClobberingUserCopy() async throws {
        let originalItems = makeRichClipboardItems()
        let store = MockClipboardStore(
            initialItems: originalItems,
            initialChangeCount: 130,
            onAfterWrite: { mockStore in
                // User concurrently copies sensitive text after writePlainText and right before Cmd+V keyDown!
                mockStore.simulateExternalCopy(text: "User sensitive secret")
            }
        )

        var delegates = CommandExecutor.Delegates()
        delegates.frontmostBundleID = { "com.apple.ScreenContinuity" }
        delegates.clipboardBackend = store.makeBackend()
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
            XCTFail("Expected userInputConflict when clipboard mutated before Cmd+V")
        } catch let err as DesktopControlError {
            guard case .userInputConflict = err else {
                return XCTFail("Expected userInputConflict, got \(err)")
            }
        }

        XCTAssertEqual(store.writeCount, 1)
        XCTAssertEqual(store.restoreCount, 0, "Must NEVER overwrite user's new clipboard in defer")
        XCTAssertEqual(store.events, [
            .snapshot,
            .writePlainText("圣"),
        ], "Must NEVER post Cmd+V or waitAfterPaste when clipboard ownership was lost before keyDown")
        XCTAssertEqual(store.items.first?.entries.first?.data, Data("User sensitive secret".utf8))
    }

    func testCmdVKeyUpFailureConvertsToPartiallyDispatchedOutcomeUnknownAndStillRestoresClipboard() async throws {
        let originalItems = makeRichClipboardItems()
        let store = MockClipboardStore(initialItems: originalItems, initialChangeCount: 140)

        var delegates = CommandExecutor.Delegates()
        delegates.frontmostBundleID = { "com.apple.ScreenContinuity" }
        delegates.clipboardBackend = store.makeBackend()
        delegates.postTextKeyOverride = { keyCode, down, _, _ in
            if keyCode == DesktopInput.clipboardPasteKeyCode && !down {
                throw DesktopControlError.cannotCreateKeyboardEvent
            }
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
            _ = try await executor.execute(SkydiveAppEvent.Command(kind: .text, text: "圣"))
            XCTFail("Expected partiallyDispatchedOutcomeUnknown when Cmd+V keyUp throws after keyDown")
        } catch let err as DesktopControlError {
            guard case .partiallyDispatchedOutcomeUnknown(let detail) = err else {
                return XCTFail("Expected partiallyDispatchedOutcomeUnknown, got \(err)")
            }
            XCTAssertTrue(detail.contains("keyUp"))
        }

        let cmdRaw = CGEventFlags.maskCommand.rawValue
        XCTAssertEqual(store.items, originalItems, "Original clipboard must still be restored via defer after keyUp failure")
        XCTAssertEqual(store.events, [
            .snapshot,
            .writePlainText("圣"),
            .keyDown(CGKeyCode(kVK_ANSI_V), cmdRaw),
            .waitAfterPaste(DesktopInput.clipboardPasteCommitDelayUs),
            .restore(DesktopInput.ClipboardSnapshot(changeCount: 140, items: originalItems)),
        ])
    }

    @MainActor
    func testSyntheticCmdVKeyEventsCarryUserDataAndTriggerZeroFalseYieldsInPhysicalInputMonitor() throws {
        let monitor = PhysicalInputMonitor(quietPeriods: .zero)
        monitor.setObservationActive(true)
        let yieldCount = SharedLockedBox(0)
        monitor.setOnPhysicalYield { _ in yieldCount.mutate { $0 += 1 } }

        let manager = GlobalHotKeyManager(
            bindings: [],
            hotKeySignature: 0x5053_5445,
            physicalMonitor: monitor,
            onTrigger: { _ in }
        )
        manager.start()
        defer { manager.stop() }

        let syntheticDown = try XCTUnwrap(
            VirtualInput.makeKeyEvent(keyCode: DesktopInput.clipboardPasteKeyCode, down: true, flags: .maskCommand)
        )
        let syntheticUp = try XCTUnwrap(
            VirtualInput.makeKeyEvent(keyCode: DesktopInput.clipboardPasteKeyCode, down: false, flags: .maskCommand)
        )

        XCTAssertEqual(syntheticDown.getIntegerValueField(.eventSourceUserData), VirtualInput.syntheticEventUserData)
        XCTAssertEqual(syntheticUp.getIntegerValueField(.eventSourceUserData), VirtualInput.syntheticEventUserData)
        XCTAssertEqual(syntheticDown.getIntegerValueField(.keyboardEventKeycode), Int64(kVK_ANSI_V))
        XCTAssertTrue(syntheticDown.flags.contains(.maskCommand))

        XCTAssertFalse(manager.handleTapCGEvent(type: .keyDown, event: syntheticDown, timestampMonotonic: 700.0))
        XCTAssertFalse(manager.handleTapCGEvent(type: .keyUp, event: syntheticUp, timestampMonotonic: 700.018))
        XCTAssertEqual(yieldCount.value, 0, "Synthetic Cmd+V key events must never trigger PhysicalInputMonitor false yields")
        XCTAssertNil(monitor.activeYieldFence)
        XCTAssertFalse(monitor.isInterrupted())

        // Negative control: untagged physical Cmd+V keyDown MUST trigger `.keyboard` yield.
        let rawDown = try XCTUnwrap(
            CGEvent(keyboardEventSource: nil, virtualKey: DesktopInput.clipboardPasteKeyCode, keyDown: true)
        )
        rawDown.flags = .maskCommand
        XCTAssertNotEqual(rawDown.getIntegerValueField(.eventSourceUserData), VirtualInput.syntheticEventUserData)
        XCTAssertFalse(manager.handleTapCGEvent(type: .keyDown, event: rawDown, timestampMonotonic: 700.1))
        XCTAssertEqual(yieldCount.value, 1)
        XCTAssertEqual(monitor.activeYieldFence?.scope, .keyboard)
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
