import AppKit
import Carbon
import CoreGraphics
import Foundation

/// Desktop input namespace aligned 1:1 with original ChatGPT Skydive (`DesktopInput`)
/// plus `CommandExecutor` enforcing strict `release`-first held-input guards.
public enum DesktopInput {

    public enum CommandFormat: String, Codable, Sendable {
        case reply
        case appAction = "skydive_v1"
    }

    public enum Target: Equatable, Sendable {
        case localMac
        case remoteDisplay(String)

        public var isLocalMac: Bool {
            if case .localMac = self { return true }
            return false
        }
    }

    public struct Settings: Equatable, Sendable {
        public var cursorSpeedPreset: SkydiveAppEvent.CursorSpeedPreset
        public var clickPacing: ClickPacing
        public var symbolicHotkeysEnabled: Bool
        public var localModelCursorEnabled: Bool
        public var postEvents: Bool

        public init(
            cursorSpeedPreset: SkydiveAppEvent.CursorSpeedPreset = .fast,
            clickPacing: ClickPacing = .fast,
            symbolicHotkeysEnabled: Bool = true,
            localModelCursorEnabled: Bool = true,
            postEvents: Bool = true
        ) {
            self.cursorSpeedPreset = cursorSpeedPreset
            self.clickPacing = clickPacing
            self.symbolicHotkeysEnabled = symbolicHotkeysEnabled
            self.localModelCursorEnabled = localModelCursorEnabled
            self.postEvents = postEvents
        }
    }

    public struct HeldKey: Equatable, Hashable, Sendable {
        public let name: String
        public let keyCode: CGKeyCode
        public let modifierFlagRawValue: UInt64?

        public var isModifier: Bool { modifierFlagRawValue != nil }
        public var modifierFlag: CGEventFlags? { modifierFlagRawValue.map { CGEventFlags(rawValue: $0) } }

        public init(name: String, keyCode: CGKeyCode, modifierFlag: CGEventFlags? = nil) {
            self.name = name
            self.keyCode = keyCode
            self.modifierFlagRawValue = modifierFlag?.rawValue
        }
    }

    public struct HeldButton: Equatable, Hashable, Sendable {
        public let button: SkydiveAppEvent.MouseButton
        public var lastPoint: CGPoint

        public init(button: SkydiveAppEvent.MouseButton, lastPoint: CGPoint) {
            self.button = button
            self.lastPoint = lastPoint
        }
    }

    public struct State: Equatable, Sendable {
        public var heldKeys: [HeldKey] = []
        public var heldButtons: [HeldButton] = []
        public var cursorPosition: CGPoint = .zero
        public var cursorAngleDegrees: Double = 0.0

        public var hasHeldKeysOrModifiers: Bool { !heldKeys.isEmpty }
        public var hasHeldButtons: Bool { !heldButtons.isEmpty }
        public var hasAnyHeldInput: Bool { !heldKeys.isEmpty || !heldButtons.isEmpty }

        public var activeModifierFlags: CGEventFlags {
            var flags: CGEventFlags = []
            for key in heldKeys {
                if let f = key.modifierFlag { flags.insert(f) }
            }
            return flags
        }

        public var heldModifierNames: [String] {
            heldKeys.filter(\.isModifier).map(\.name)
        }

        public var heldRegularKeyNames: [String] {
            heldKeys.filter { !$0.isModifier }.map(\.name)
        }

        public var heldMouseButtonNames: [String] {
            heldButtons.map(\.button.rawValue)
        }

        public init() {}
    }

    public struct HeldInputRelease: Equatable, Sendable {
        public let releasedKeyCount: Int
        public let releasedButtonCount: Int
        public let releasedModifierCount: Int

        public var totalReleased: Int { releasedKeyCount + releasedButtonCount + releasedModifierCount }
    }

    public struct CompletedCommand: Equatable, Sendable {
        public let command: SkydiveAppEvent.Command
        public let summary: String
        public let dismissedAnnotation: Bool
        public let telemetryNote: String?
        public let screenPoint: CGPoint?
        public let postedEvents: Int
        public let deliveredUTF16Units: Int

        public init(
            command: SkydiveAppEvent.Command,
            summary: String,
            dismissedAnnotation: Bool = false,
            telemetryNote: String? = nil,
            screenPoint: CGPoint? = nil,
            postedEvents: Int = 0,
            deliveredUTF16Units: Int = 0
        ) {
            self.command = command
            self.summary = summary
            self.dismissedAnnotation = dismissedAnnotation
            self.telemetryNote = telemetryNote
            self.screenPoint = screenPoint
            self.postedEvents = max(0, postedEvents)
            self.deliveredUTF16Units = max(0, deliveredUTF16Units)
        }
    }

    public struct UserInputConflict: Error, Equatable, LocalizedError, Sendable {
        public let reason: String
        public var errorDescription: String? { reason }
    }

    /// Virtual key codes for UI-boundary keys (`return`/`enter`, `tab`, `escape`) that always
    /// retain full safe pacing rather than rapid unmodified keystroke cadence.
    public static let boundaryKeyCodes: Set<CGKeyCode> = [36, 48, 53]

    /// Bundle IDs of remote-mirroring apps whose input bridges ignore `CGEvent.keyboardSetUnicodeString`
    /// and forward raw `virtualKey: 0` (`kVK_ANSI_A`), requiring atomic clipboard paste (`Cmd+V`) instead.
    public static let clipboardPasteBundleIDs: Set<String> = [
        "com.apple.ScreenContinuity",
    ]

    private static let normalizedClipboardPasteBundleIDs: Set<String> = Set(
        clipboardPasteBundleIDs.map { $0.lowercased() }
    )

    /// Hardware virtual key code (`kVK_ANSI_V` == `9`) paired with `.maskCommand` for clipboard paste.
    public static let clipboardPasteKeyCode: CGKeyCode = CGKeyCode(kVK_ANSI_V)

    /// Key-down hold duration (µs) for synthetic `Cmd+V` paste (matches `PressPacing.standard`).
    public static let clipboardPasteKeyHoldUs: UInt32 = PressPacing.standard.keyDownHoldUs

    /// Post-`Cmd+V` settle window (µs) before restoring `NSPasteboard.general` so Continuity bridges
    /// finish reading temporary paste text before the previous clipboard contents are restored.
    public static let clipboardPasteCommitDelayUs: UInt32 = 120_000

    /// Pasteboard marker suppressing clipboard history managers for temporary agent paste items.
    public static let transientPasteboardType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    /// Pasteboard marker identifying programmatically generated paste items.
    public static let autoGeneratedPasteboardType = NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")

    /// Returns `true` when `bundleID` belongs to a remote-mirroring app whose `.text` segments must
    /// bypass `virtualKey: 0` Unicode CGEvents and route through atomic clipboard paste (`Cmd+V`).
    public static func requiresClipboardPaste(bundleID: String?) -> Bool {
        guard let normalized = bundleID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !normalized.isEmpty else {
            return false
        }
        return normalizedClipboardPasteBundleIDs.contains(normalized)
    }

    /// Complete value-type snapshot of a pasteboard's `changeCount` and all item/type `Data` payloads.
    public struct ClipboardSnapshot: Equatable, Sendable {
        public struct Entry: Equatable, Sendable {
            public let typeRawValue: String
            public let data: Data

            public init(typeRawValue: String, data: Data) {
                self.typeRawValue = typeRawValue
                self.data = data
            }
        }

        public struct Item: Equatable, Sendable {
            public let entries: [Entry]

            public init(entries: [Entry]) {
                self.entries = entries
            }
        }

        public let changeCount: Int
        public let items: [Item]

        public init(changeCount: Int, items: [Item]) {
            self.changeCount = changeCount
            self.items = items
        }
    }

    /// Result of replacing pasteboard contents with temporary plain text for `Cmd+V` paste.
    public enum ClipboardWriteResult: Equatable, Sendable {
        /// Pasteboard now holds the temporary text at `changeCount`.
        case written(changeCount: Int)
        /// Pasteboard `changeCount` already changed concurrently before writing; untouched.
        case concurrentChange
        /// Write failed; `restored` indicates whether the prior snapshot was intact or successfully restored.
        case failed(restored: Bool)
    }

    /// Injectable clipboard & paste-commit backend used by `CommandExecutor.executeText` when routing
    /// text through atomic clipboard paste. Production uses `.live` (`NSPasteboard.general`, always
    /// marshaled onto the main thread); headless tests (`postEvents == false`) default to `.noop`
    /// unless an explicit backend is injected.
    public struct ClipboardBackend: Sendable {
        public var snapshot: @Sendable () -> ClipboardSnapshot
        /// Replaces pasteboard contents with plain UTF-8 text (tagged transient + auto-generated in `.live`),
        /// guarded against concurrent `changeCount` drift vs `fallbackSnapshot.changeCount`. If writing fails
        /// after `clearContents()`, implementations must restore `fallbackSnapshot` immediately before returning.
        public var writePlainText: @Sendable (String, ClipboardSnapshot) -> ClipboardWriteResult
        public var changeCount: @Sendable () -> Int
        /// Atomically verifies `currentChangeCount == expectedChangeCount` and restores `snapshot`
        /// in a single main-thread critical section. Returns `true` if restored or intentionally
        /// skipped due to a concurrent user copy, and `false` only if restoration itself failed.
        public var restoreIfUnchanged: @Sendable (ClipboardSnapshot, Int) -> Bool
        /// Optional override for the post-`Cmd+V` commit wait (µs). When `nil`, live execution uses `usleep`.
        public var waitAfterPaste: (@Sendable (UInt32) -> Void)?

        public init(
            snapshot: @escaping @Sendable () -> ClipboardSnapshot,
            writePlainText: @escaping @Sendable (String, ClipboardSnapshot) -> ClipboardWriteResult,
            changeCount: @escaping @Sendable () -> Int,
            restoreIfUnchanged: @escaping @Sendable (ClipboardSnapshot, Int) -> Bool,
            waitAfterPaste: (@Sendable (UInt32) -> Void)? = nil
        ) {
            self.snapshot = snapshot
            self.writePlainText = writePlainText
            self.changeCount = changeCount
            self.restoreIfUnchanged = restoreIfUnchanged
            self.waitAfterPaste = waitAfterPaste
        }

        public static let live: ClipboardBackend = makePasteboardBackend(pasteboardName: nil)

        public static let noop = ClipboardBackend(
            snapshot: { ClipboardSnapshot(changeCount: 0, items: []) },
            writePlainText: { _, snapshot in .written(changeCount: snapshot.changeCount) },
            changeCount: { 0 },
            restoreIfUnchanged: { _, _ in true },
            waitAfterPaste: { _ in }
        )

        internal static func makePasteboardBackend(
            pasteboardName: String?,
            writeObjectsOverride: (@Sendable (NSPasteboard, [NSPasteboardItem]) -> Bool)? = nil,
            onMainThreadOperation: (@Sendable (String, Bool) -> Void)? = nil
        ) -> ClipboardBackend {
            let resolvePasteboard: @Sendable () -> NSPasteboard = {
                if let pasteboardName {
                    return NSPasteboard(name: NSPasteboard.Name(pasteboardName))
                }
                return NSPasteboard.general
            }
            let writeItems: @Sendable (NSPasteboard, [NSPasteboardItem]) -> Bool = { pb, items in
                if let override = writeObjectsOverride {
                    return override(pb, items)
                }
                return pb.writeObjects(items)
            }
            let restoreOnMain: @Sendable (NSPasteboard, ClipboardSnapshot) -> Bool = { pb, snapshot in
                _ = pb.clearContents()
                guard !snapshot.items.isEmpty else { return true }
                var allSetDataSucceeded = true
                let pbItems: [NSPasteboardItem] = snapshot.items.compactMap { savedItem in
                    guard !savedItem.entries.isEmpty else { return nil }
                    let pbItem = NSPasteboardItem()
                    for entry in savedItem.entries {
                        if !pbItem.setData(entry.data, forType: NSPasteboard.PasteboardType(entry.typeRawValue)) {
                            allSetDataSucceeded = false
                        }
                    }
                    return pbItem
                }
                guard !pbItems.isEmpty else { return allSetDataSucceeded }
                return pb.writeObjects(pbItems) && allSetDataSucceeded
            }
            return ClipboardBackend(
                snapshot: {
                    VirtualInput.runOnMainSync {
                        onMainThreadOperation?("snapshot", Thread.isMainThread)
                        let pb = resolvePasteboard()
                        let count = pb.changeCount
                        let items: [ClipboardSnapshot.Item] = (pb.pasteboardItems ?? []).compactMap { item in
                            let entries: [ClipboardSnapshot.Entry] = item.types.compactMap { type in
                                guard let data = item.data(forType: type) else { return nil }
                                return ClipboardSnapshot.Entry(typeRawValue: type.rawValue, data: data)
                            }
                            guard !entries.isEmpty else { return nil }
                            return ClipboardSnapshot.Item(entries: entries)
                        }
                        return ClipboardSnapshot(changeCount: count, items: items)
                    }
                },
                writePlainText: { text, fallbackSnapshot in
                    VirtualInput.runOnMainSync {
                        onMainThreadOperation?("writePlainText", Thread.isMainThread)
                        let pb = resolvePasteboard()
                        guard pb.changeCount == fallbackSnapshot.changeCount else {
                            return .concurrentChange
                        }
                        let item = NSPasteboardItem()
                        guard item.setString(text, forType: .string) else {
                            return .failed(restored: true)
                        }
                        _ = item.setData(Data(), forType: DesktopInput.transientPasteboardType)
                        _ = item.setData(Data(), forType: DesktopInput.autoGeneratedPasteboardType)
                        let clearedCount = pb.clearContents()
                        guard writeItems(pb, [item]) else {
                            let restored: Bool
                            if pb.changeCount == clearedCount {
                                restored = restoreOnMain(pb, fallbackSnapshot)
                            } else {
                                restored = true
                            }
                            return .failed(restored: restored)
                        }
                        return .written(changeCount: pb.changeCount)
                    }
                },
                changeCount: {
                    VirtualInput.runOnMainSync {
                        onMainThreadOperation?("changeCount", Thread.isMainThread)
                        return resolvePasteboard().changeCount
                    }
                },
                restoreIfUnchanged: { snapshot, expectedChangeCount in
                    VirtualInput.runOnMainSync {
                        onMainThreadOperation?("restoreIfUnchanged", Thread.isMainThread)
                        let pb = resolvePasteboard()
                        guard pb.changeCount == expectedChangeCount else { return true }
                        return restoreOnMain(pb, snapshot)
                    }
                }
            )
        }
    }

    /// Lightweight identity of a macOS application observed via Dock AX attributes or `NSWorkspace`.
    public struct DockAppIdentity: Equatable, Hashable, Sendable {
        public let bundleID: String?
        public let bundleURL: URL?
        public let localizedName: String?
        public let pid: pid_t?

        public init(
            bundleID: String? = nil,
            bundleURL: URL? = nil,
            localizedName: String? = nil,
            pid: pid_t? = nil
        ) {
            self.bundleID = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.bundleURL = bundleURL?.standardizedFileURL
            self.localizedName = localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.pid = pid
        }

        public var isEmpty: Bool {
            let hasBundleID = !(bundleID?.isEmpty ?? true)
            let hasURL = bundleURL != nil
            let hasName = !(localizedName?.isEmpty ?? true)
            return !hasBundleID && !hasURL && !hasName
        }

        public func matches(_ other: DockAppIdentity) -> Bool {
            guard !isEmpty, !other.isEmpty else { return false }
            if let a = bundleID, !a.isEmpty, let b = other.bundleID, !b.isEmpty {
                return a.caseInsensitiveCompare(b) == .orderedSame
            }
            if let a = bundleURL?.path, !a.isEmpty, let b = other.bundleURL?.path, !b.isEmpty {
                return a.caseInsensitiveCompare(b) == .orderedSame
            }
            if let a = localizedName, !a.isEmpty, let b = other.localizedName, !b.isEmpty {
                return a.caseInsensitiveCompare(b) == .orderedSame
            }
            return false
        }
    }

    /// Point-in-time snapshot of frontmost + running macOS applications used to verify whether
    /// a timed-out Dock `AXPress` (`.cannotComplete`) actually activated or launched its target app.
    public struct DockWorkspaceSnapshot: Equatable, Sendable {
        public let frontmost: DockAppIdentity?
        public let running: [DockAppIdentity]

        public init(
            frontmost: DockAppIdentity? = nil,
            running: [DockAppIdentity] = []
        ) {
            self.frontmost = frontmost
            self.running = running
        }

        public static func live() -> DockWorkspaceSnapshot {
            let workspace = NSWorkspace.shared
            let front = workspace.frontmostApplication.flatMap { app -> DockAppIdentity? in
                guard !app.isTerminated else { return nil }
                return DockAppIdentity(
                    bundleID: app.bundleIdentifier,
                    bundleURL: app.bundleURL,
                    localizedName: app.localizedName,
                    pid: app.processIdentifier
                )
            }
            let running = workspace.runningApplications.compactMap { app -> DockAppIdentity? in
                guard !app.isTerminated else { return nil }
                return DockAppIdentity(
                    bundleID: app.bundleIdentifier,
                    bundleURL: app.bundleURL,
                    localizedName: app.localizedName,
                    pid: app.processIdentifier
                )
            }
            return DockWorkspaceSnapshot(frontmost: front, running: running)
        }
    }

    /// Outcome of attempting `AXPress` on a verified macOS `AXApplicationDockItem`.
    public enum DockAXPressOutcome: Equatable, Sendable {
        /// `AXPress` returned `.success` (or timed out with verified app activation/launch via `NSWorkspace`) —
        /// Dock item was activated without posting raw mouse events.
        case pressed
        /// Target was not eligible or `AXPress` definitively did not execute (non-timeout AX error);
        /// safe to fall back to the standard `.privateState` `CGEvent` warp + click path.
        case notEligibleOrNoPress
        /// `AXPress` timed out (`.cannotComplete`) after IPC dispatch without verified app activation
        /// or launch — Dock may still be handling it, so caller must NOT double-fire a raw `CGEvent` click.
        case pressTimedOut
    }

    /// Injectable Accessibility fast-path for plain unmodified single left-clicks on verified
    /// macOS Dock application icons (`AXDockItem` / `AXApplicationDockItem`), pressing directly
    /// via `AXPress` before `CGWarpMouseCursorPosition` so Dock magnification cannot shift target
    /// hitboxes and residual modifier flags cannot trigger context menus.
    public struct DockAXBackend: Sendable {
        /// Probes `screenPoint` (with a bounded 50ms timeout in `.live`) and returns a press
        /// closure (400ms press timeout + `NSWorkspace` activation verification in `.live`) when
        /// the hit element or its immediate parent is a verified `com.apple.dock`
        /// `AXApplicationDockItem` whose frame contains `screenPoint`; returns `nil` otherwise.
        public var resolveApplicationDockItemPress: @Sendable (CGPoint) -> (@Sendable () -> DockAXPressOutcome)?

        public init(
            resolveApplicationDockItemPress: @escaping @Sendable (CGPoint) -> (@Sendable () -> DockAXPressOutcome)?
        ) {
            self.resolveApplicationDockItemPress = resolveApplicationDockItemPress
        }

        public static let live = DockAXBackend(
            resolveApplicationDockItemPress: { screenPoint in
                VirtualInput.resolveLiveApplicationDockItemPress(at: screenPoint)
            }
        )

        public static let noop = DockAXBackend(
            resolveApplicationDockItemPress: { _ in nil }
        )

        /// Builds a `DockAXBackend` whose raw `AXPress` result is verified against
        /// `workspaceSnapshotProvider` on `.cannotComplete` timeout (same verification path as `.live`).
        public static func verified(
            resolveTargetAndPress: @escaping @Sendable (CGPoint) -> (target: DockAppIdentity, press: @Sendable () -> AXError)?,
            workspaceSnapshotProvider: @escaping @Sendable () -> DockWorkspaceSnapshot = {
                DockWorkspaceSnapshot.live()
            }
        ) -> DockAXBackend {
            DockAXBackend { screenPoint in
                guard let resolved = resolveTargetAndPress(screenPoint) else { return nil }
                // Capture pre-press snapshot before `executeClick` performs its final
                // `ExecutionPermit.checkDispatch` check so revocation during snapshot capture
                // prevents `resolved.press()` from executing.
                let preSnapshot = workspaceSnapshotProvider()
                return {
                    let status = resolved.press()
                    return VirtualInput.classifyDockAXPressResult(
                        status,
                        targetApp: resolved.target,
                        prePressSnapshot: preSnapshot,
                        postPressSnapshotProvider: workspaceSnapshotProvider
                    )
                }
            }
        }
    }

    /// Keystroke timing profile for `press` commands.
    public struct PressPacing: Equatable, Sendable {
        public let keyDownHoldUs: UInt32
        public let postKeyUpSettleUs: UInt32
        public let isRapidUnmodified: Bool

        public init(
            keyDownHoldUs: UInt32,
            postKeyUpSettleUs: UInt32,
            isRapidUnmodified: Bool
        ) {
            self.keyDownHoldUs = keyDownHoldUs
            self.postKeyUpSettleUs = postKeyUpSettleUs
            self.isRapidUnmodified = isRapidUnmodified
        }

        public var totalUs: UInt32 { keyDownHoldUs + postKeyUpSettleUs }
        public var keyDownHoldNs: UInt64 { UInt64(keyDownHoldUs) * 1_000 }
        public var postKeyUpSettleNs: UInt64 { UInt64(postKeyUpSettleUs) * 1_000 }
        public var totalNs: UInt64 { UInt64(totalUs) * 1_000 }

        /// Single clean OS-safe cadence (~25ms/key) for rapid unmodified single-key presses
        /// (arrows, letters, digits, space, navigation keys) without double-sleeping in `DesktopSession`.
        public static let rapidUnmodified = PressPacing(
            keyDownHoldUs: 10_000,
            postKeyUpSettleUs: 15_000,
            isRapidUnmodified: true
        )

        /// Full safe cadence (~42ms) for modified chords (`cmd+...`, `ctrl+...`), standalone modifiers,
        /// and UI-boundary keys (`return`/`enter`, `tab`, `escape`).
        public static let standard = PressPacing(
            keyDownHoldUs: 18_000,
            postKeyUpSettleUs: 24_000,
            isRapidUnmodified: false
        )
    }

    /// Returns `true` when `chord` (with `activeModifierFlags`) is an unmodified single regular key
    /// eligible for deduplicated rapid ~25ms/key cadence.
    public static func isRapidUnmodifiedPress(
        chord: DesktopText.ParsedChord,
        activeModifierFlags: CGEventFlags = []
    ) -> Bool {
        guard chord.standaloneModifier == nil,
              let key = chord.key,
              !key.isModifier,
              chord.modifierFlags.isEmpty,
              activeModifierFlags.isEmpty,
              !boundaryKeyCodes.contains(key.keyCode) else {
            return false
        }
        return true
    }

    /// Returns `true` when `command` is a rapid unmodified `press` command eligible for deduplicated
    /// ~25ms/key cadence and speculative micro-batch watchdog tracking.
    public static func isRapidUnmodifiedPress(
        _ command: SkydiveAppEvent.Command,
        activeModifierFlags: CGEventFlags = []
    ) -> Bool {
        pressPacing(for: command, activeModifierFlags: activeModifierFlags).isRapidUnmodified
    }

    public static func pressPacing(
        for chord: DesktopText.ParsedChord,
        activeModifierFlags: CGEventFlags = []
    ) -> PressPacing {
        isRapidUnmodifiedPress(chord: chord, activeModifierFlags: activeModifierFlags)
            ? .rapidUnmodified
            : .standard
    }

    public static func pressPacing(
        for command: SkydiveAppEvent.Command,
        activeModifierFlags: CGEventFlags = []
    ) -> PressPacing {
        guard command.kind == .press,
              let rawToken = command.keyToken,
              !rawToken.isEmpty,
              let chord = try? DesktopText.Layout.parseChord(rawToken) else {
            return .standard
        }
        return pressPacing(for: chord, activeModifierFlags: activeModifierFlags)
    }

    /// Command scope taxonomy aligned with Original ChatGPT Skydive (`DesktopInput.InputScope`)
    /// used to enforce 3-scope physical input yield isolation (`pointer`, `keyboard`, `click`).
    public enum CommandInputScope: String, Equatable, Sendable {
        /// Plain pointer move without a held mouse button.
        case pointer
        /// Mouse click, drag start (`hold left|right|middle`), or active mouse drag (`move` with held button).
        case mouseButton
        /// Scroll wheel dispatch.
        case scroll
        /// Keyboard actions (`press`, `hold <key>`, `text`, `hotkey`).
        case keyboard
        /// Local desktop/canvas visual annotations and ink.
        case drawing
        /// Non-interactive / always-allowed control actions (`release`, `sleep`, `angle`, `inspect`, `confirm*`, `stop`, `hangup`, `task*`).
        case passive
    }

    public static func commandInputScope(
        for command: SkydiveAppEvent.Command,
        hasHeldMouseButton: Bool = false
    ) -> CommandInputScope {
        switch command.kind {
        case .click:
            return .mouseButton
        case .hold:
            if command.button != nil
                || (command.keyToken.flatMap(SkydiveAppEvent.MouseButton.parse) != nil) {
                return .mouseButton
            }
            return .keyboard
        case .move:
            return hasHeldMouseButton ? .mouseButton : .pointer
        case .scroll:
            return .scroll
        case .press, .text, .hotkey:
            return .keyboard
        case .box, .rect, .fill, .line, .circle, .arc, .polyline, .platter, .label, .annotationsClear, .canvas, .canvasList, .ink:
            return .drawing
        case .release, .sleep, .angle, .confirm, .confirmCancel, .inspect, .stop, .hangup, .taskActivate, .taskDismiss, .taskFinish:
            return .passive
        }
    }

    /// Guard checking held-input invariants and scoped physical-yield + picture-epoch fences
    /// strictly following original Skydive's `release`-first and `InputGuard` policies.
    public enum InputGuard {
        public static func ensureKeyNotHeld(keyCode: CGKeyCode, displayName: String, state: State) throws {
            if state.heldKeys.contains(where: { $0.keyCode == keyCode }) {
                throw DesktopControlError.keyAlreadyHeld(displayName)
            }
        }

        public static func ensureNoHeldKeysOrModifiersForText(state: State) throws {
            if state.hasHeldKeysOrModifiers {
                throw DesktopControlError.useReleaseBeforeText
            }
        }

        public static func ensureNoHeldInputsForHotkey(state: State) throws {
            if state.hasAnyHeldInput {
                throw DesktopControlError.useReleaseBeforeHotkey
            }
        }

        public static func ensureNoHeldInputsForConfirm(state: State) throws {
            if state.hasAnyHeldInput {
                throw DesktopControlError.useReleaseBeforeConfirm
            }
        }

        public static func ensureNoMouseButtonAlreadyHeld(state: State) throws {
            if state.hasHeldButtons {
                throw DesktopControlError.mouseButtonAlreadyHeld
            }
        }

        /// Enforces scoped physical-input yield isolation AND `pictureTime > fence.pictureRequiredAfter`
        /// (no stale-screenshot command replay).
        public static func ensureNoPhysicalYieldConflict(
            for command: SkydiveAppEvent.Command,
            hasHeldMouseButton: Bool,
            pictureTime: CFAbsoluteTime?,
            monitor: PhysicalInputMonitor,
            now: CFAbsoluteTime = PhysicalInputMonitor.currentMonotonicTime()
        ) throws {
            if let conflict = monitor.activeConflict(
                for: command,
                hasHeldMouseButton: hasHeldMouseButton,
                pictureTime: pictureTime,
                now: now
            ) {
                throw DesktopControlError.userInputConflict(conflict.reason)
            }
        }
    }
}

/// Core 31-command desktop execution engine (`CommandExecutor`) aligned with Skydive.
/// Strictly enforces `release`-first held-input guards, 600pt logarithmic cursor speed calibration,
/// 34 macOS Symbolic HotKeys, 4096 UTF-16 Unicode text injection, Secure Input checks, and safety policies.
public final class CommandExecutor: @unchecked Sendable {
    public struct Delegates: Sendable {
        public var onWillStartPointerActivity: (@Sendable (CGPoint) async -> Void)?
        public var onCursorMoved: (@Sendable (CGPoint) -> Void)?
        public var onCursorClicked: (@Sendable (CGPoint) -> Void)?
        public var onCursorAngleChanged: (@Sendable (Double) -> Void)?
        public var onLeftClickDismissAnnotation: (@Sendable (CGPoint) -> Bool)?
        // Visual commands must publish their windows before an immediate continuation capture.
        public var onDrawingCommand: (@MainActor @Sendable (SkydiveAppEvent.Command) throws -> String)?
        public var onCanvasCommand: (@MainActor @Sendable (SkydiveAppEvent.Command) throws -> String)?
        public var onInkCommand: (@MainActor @Sendable (SkydiveAppEvent.Ink) throws -> String)?
        public var onInspect: (@Sendable () async throws -> String)?
        public var onConfirm: (@Sendable (Double, CGPoint) async throws -> String)?
        public var onConfirmCancel: (@Sendable () async throws -> String)?
        public var onTaskCommand: (@Sendable (SkydiveAppEvent.Command) async throws -> String)?
        public var onSessionControl: (@Sendable (SkydiveAppEvent.Command) async throws -> String)?
        public var checkSafetyPolicy: (@Sendable (SkydiveAppEvent.Command, CGPoint?) -> String?)?
        public var checkSecureInput: (@Sendable () -> Bool)?
        /// Gate 2 in-flight keyboard target check invoked before every UTF-16 chunk during `text`
        /// typing. Returning a non-nil reason aborts remaining chunks immediately without stealing
        /// focus back or replaying already-delivered chunks (Issue #98).
        public var checkKeyboardInFlight: (@Sendable () -> KeyboardTargetBlockReason?)?
        /// Optional observation hook fired after each UTF-16 chunk is posted (for deterministic tests).
        public var onUnicodeChunkPosted: (@Sendable ([UInt16]) -> Void)?
        /// Optional observation hook fired after `executeText` posts a hardware key event
        /// (`Cmd+V` clipboard paste `9`, Return `36`, or Tab `48`) for deterministic tests.
        public var onTextKeyPosted: (@Sendable (CGKeyCode, Bool, CGEventFlags) -> Void)?
        /// Optional provider returning the current target app's bundle ID for text delivery routing.
        /// When `nil`, live execution (`postEvents == true`) queries `ExternalAppTracker.shared.resolveLiveTargetApp()`.
        public var frontmostBundleID: (@Sendable () -> String?)?
        /// Optional clipboard backend override for atomic clipboard-paste text delivery (Issue #157).
        /// When `nil`, uses `.live` (`NSPasteboard.general`) when `postEvents == true` and `.noop` otherwise.
        public var clipboardBackend: DesktopInput.ClipboardBackend?
        /// Optional Accessibility Dock-press backend for plain unmodified single left-clicks on
        /// `AXApplicationDockItem` icons (Issue #176). When `nil`, live execution (`postEvents == true`)
        /// uses `.live` and headless execution (`postEvents == false`) skips Dock AX probing.
        public var dockAXBackend: DesktopInput.DockAXBackend?
        /// Internal test seam observing mouse-button event posting in `executeClick` so headless
        /// unit tests can verify Dock `AXPress` bypasses raw mouse CGEvents and fallback posts them.
        internal var onClickMouseButtonPosted: (@Sendable (SkydiveAppEvent.MouseButton, Bool, CGPoint, Int, CGEventFlags) -> Void)?
        /// Internal test seam for injecting hardware key-posting failures (e.g. `Cmd+V` keyUp failure)
        /// while preserving the real `VirtualInput.postKey` default in production and ordinary tests.
        internal var postTextKeyOverride: (@Sendable (CGKeyCode, Bool, CGEventFlags, Bool) throws -> Void)?
        /// Internal test seam for observing/injecting pointer move/drag waypoint dispatch counts
        /// without warping the developer machine's live cursor during deterministic unit tests.
        internal var postPointerStepOverride: (@Sendable (CGPoint, SkydiveAppEvent.MouseButton?, CGEventFlags, Bool) throws -> Int)?
        public var sleepAsync: (@Sendable (UInt64) async -> Void)?
        public var sleepWithModeAsync: (@Sendable (UInt64, Bool) async -> DesktopSession.SleepExecutionOutcome?)?
        public var pressPacingSleepAsync: (@Sendable (UInt64) async -> Void)?

        public init() {}
    }

    private let lock = NSLock()
    public var target: DesktopInput.Target
    public var settings: DesktopInput.Settings
    public var coordinateSpace: DisplayCoordinateSpace
    public let pointerController: PointerController
    public let physicalMonitor: PhysicalInputMonitor
    public let periodGuard: PeriodSubstitutionGuard
    public let clickStateTracker: ClickStateTracker
    public var delegates: Delegates

    public struct DispatchProgress: Sendable, Equatable {
        public let postedEvents: Int
        public let deliveredUTF16Units: Int

        public init(postedEvents: Int = 0, deliveredUTF16Units: Int = 0) {
            self.postedEvents = max(0, postedEvents)
            self.deliveredUTF16Units = max(0, deliveredUTF16Units)
        }

        public var hasDispatchedOutput: Bool {
            postedEvents > 0 || deliveredUTF16Units > 0
        }
    }

    private var _state: DesktopInput.State
    private var _currentPictureMonotonicTime: CFAbsoluteTime?
    private var _postedEvents: Int = 0
    private var _deliveredUTF16Units: Int = 0

    public init(
        target: DesktopInput.Target = .localMac,
        settings: DesktopInput.Settings = DesktopInput.Settings(),
        coordinateSpace: DisplayCoordinateSpace = DisplayCoordinateSpace(
            frameWidth: 1512,
            frameHeight: 982,
            screenBounds: CGRect(x: 0, y: 0, width: 1512, height: 982)
        ),
        physicalMonitor: PhysicalInputMonitor = .shared,
        periodGuard: PeriodSubstitutionGuard = .live,
        clickStateTracker: ClickStateTracker = ClickStateTracker(),
        delegates: Delegates = Delegates()
    ) {
        self.target = target
        self.settings = settings
        self.coordinateSpace = coordinateSpace
        self.pointerController = PointerController(
            profile: PointerAccelerationProfile(defaultPreset: settings.cursorSpeedPreset)
        )
        self.physicalMonitor = physicalMonitor
        self.periodGuard = periodGuard
        self.clickStateTracker = clickStateTracker
        self.delegates = delegates
        var initial = DesktopInput.State()
        initial.cursorPosition = settings.postEvents ? VirtualInput.currentCursor() : .zero
        self._state = initial
        self._currentPictureMonotonicTime = nil
    }

    public var state: DesktopInput.State {
        lock.withLock { _state }
    }

    /// Cumulative count of real OS input events (`CGEvent` or Dock `AXPress`) dispatched by this executor.
    public var postedEvents: Int {
        lock.withLock { _postedEvents }
    }

    /// Cumulative count of UTF-16 text units delivered by `executeText` (including partial deliveries before throw).
    public var deliveredUTF16Units: Int {
        lock.withLock { _deliveredUTF16Units }
    }

    /// Exact count of OS input events posted since `baseline` (safe across thrown mid-command errors).
    public func postedEventsDelta(since baseline: Int) -> Int {
        max(0, postedEvents - baseline)
    }

    /// Exact count of UTF-16 text units delivered since `baseline` (safe across thrown mid-command errors).
    public func deliveredUTF16UnitsDelta(since baseline: Int) -> Int {
        max(0, deliveredUTF16Units - baseline)
    }

    /// Captures an atomic `(postedEvents, deliveredUTF16Units)` baseline prior to executing a command.
    public func captureDispatchProgressBaseline() -> DispatchProgress {
        lock.withLock {
            DispatchProgress(postedEvents: _postedEvents, deliveredUTF16Units: _deliveredUTF16Units)
        }
    }

    /// Computes exact `(postedEvents, deliveredUTF16Units)` delta dispatched since `baseline` (even on throw).
    public func dispatchProgressDelta(since baseline: DispatchProgress) -> DispatchProgress {
        lock.withLock {
            DispatchProgress(
                postedEvents: max(0, _postedEvents - baseline.postedEvents),
                deliveredUTF16Units: max(0, _deliveredUTF16Units - baseline.deliveredUTF16Units)
            )
        }
    }

    private func recordPostedEvents(_ count: Int) {
        guard count > 0 else { return }
        lock.withLock { _postedEvents += count }
    }

    private func recordDeliveredUTF16Units(_ count: Int) {
        guard count > 0 else { return }
        lock.withLock { _deliveredUTF16Units += count }
    }

    public var currentPictureMonotonicTime: CFAbsoluteTime? {
        lock.withLock { _currentPictureMonotonicTime }
    }

    public func updatePictureTimestamp(_ monotonicTime: CFAbsoluteTime?) {
        lock.withLock { _currentPictureMonotonicTime = monotonicTime }
    }

    public func updateSettings(_ newSettings: DesktopInput.Settings) {
        lock.withLock {
            self.settings = newSettings
            self.pointerController.profile = PointerAccelerationProfile(defaultPreset: newSettings.cursorSpeedPreset)
        }
    }

    public func updateCoordinateSpace(_ space: DisplayCoordinateSpace) {
        lock.withLock { self.coordinateSpace = space }
    }

    /// Executes any of the 32 canonical `SkydiveAppEvent.Command.Kind` commands.
    public func execute(_ command: SkydiveAppEvent.Command) async throws -> DesktopInput.CompletedCommand {
        try await execute(command, isolation: nil)
    }

    /// Let the session keep synchronous drawing delegates on its actor without moving OS input there.
    internal func execute(
        _ command: SkydiveAppEvent.Command,
        isolation: isolated (any Actor)?
    ) async throws -> DesktopInput.CompletedCommand {
        let (hasHeldButtons, pictureTime) = lock.withLock {
            (_state.hasHeldButtons, _currentPictureMonotonicTime)
        }
        do {
            try DesktopInput.InputGuard.ensureNoPhysicalYieldConflict(
                for: command,
                hasHeldMouseButton: hasHeldButtons,
                pictureTime: pictureTime,
                monitor: physicalMonitor
            )
        } catch let err as DesktopControlError {
            _ = releaseAllHeldInputs()
            throw err
        }

        switch command.kind {
        // MARK: Pointer / Mouse (4)
        case .move:
            return try await executeMove(command)
        case .click:
            return try await executeClick(command)
        case .scroll:
            return try await executeScroll(command)
        case .angle:
            return try executeAngle(command)

        // MARK: Keyboard / Text / Hotkey (5)
        case .press:
            return try await executePress(command)
        case .hold:
            return try await executeHold(command)
        case .release:
            let postedBefore = postedEvents
            let rel = releaseAllHeldInputs()
            return DesktopInput.CompletedCommand(
                command: command,
                summary: "Released \(rel.totalReleased) held input(s).",
                postedEvents: postedEventsDelta(since: postedBefore)
            )
        case .text:
            return try await executeText(command)
        case .hotkey:
            return try await executeHotkey(command)

        // MARK: Timing / Review / Inspect / Control (6)
        case .sleep:
            return try await executeSleep(command)
        case .confirm:
            return try await executeConfirm(command)
        case .confirmCancel:
            let msg = try await delegates.onConfirmCancel?() ?? "Dismissed review."
            return DesktopInput.CompletedCommand(command: command, summary: msg)
        case .inspect:
            let summary = try await delegates.onInspect?() ?? "Accessibility inspection unavailable."
            return DesktopInput.CompletedCommand(command: command, summary: summary)
        case .stop, .hangup:
            _ = releaseAllHeldInputs()
            let msg = try await delegates.onSessionControl?(command) ?? (command.kind == .stop ? "Stopped." : "Hung up.")
            return DesktopInput.CompletedCommand(command: command, summary: msg)

        // MARK: Vector & Glass Annotations (10)
        case .box, .rect, .fill, .line, .circle, .arc, .polyline, .platter, .label, .annotationsClear:
            let msg = try await delegates.onDrawingCommand?(command) ?? "Applied \(command.kind.rawValue)."
            return DesktopInput.CompletedCommand(command: command, summary: msg)

        // MARK: Canvas & Ink (3)
        case .canvas, .canvasList:
            let msg = try await delegates.onCanvasCommand?(command) ?? "Applied \(command.kind.rawValue)."
            return DesktopInput.CompletedCommand(command: command, summary: msg)
        case .ink:
            guard let ink = command.ink else { throw DesktopControlError.unknownInkTool }
            let msg = try await delegates.onInkCommand?(ink) ?? "Applied ink \(ink.tool.rawValue)."
            return DesktopInput.CompletedCommand(command: command, summary: msg)

        // MARK: Tasks (3)
        case .taskActivate, .taskDismiss, .taskFinish:
            guard let handler = delegates.onTaskCommand else {
                throw DesktopControlError.noTaskSessionAvailable
            }
            let msg = try await handler(command)
            return DesktopInput.CompletedCommand(command: command, summary: msg)
        }
    }

    // MARK: - Pointer Execution

    private func resolveScreenPoint(from point: SkydiveAppEvent.Point) throws -> CGPoint {
        let (space, currentPos) = lock.withLock {
            let cur = settings.postEvents ? VirtualInput.currentCursor() : _state.cursorPosition
            return (coordinateSpace, cur)
        }
        switch CoordinateResolver.resolveStrict(
            point.toCoordinateSpec(),
            in: space,
            currentCursor: currentPos
        ) {
        case .success(let resolved):
            return resolved
        case .failure(.outOfFrameBounds):
            throw DesktopControlError.absoluteCoordinatesOutOfPicture
        case .failure(.outOfDisplayBounds):
            throw DesktopControlError.invalidMoveCoordinates
        }
    }

    private func executeMove(_ command: SkydiveAppEvent.Command) async throws -> DesktopInput.CompletedCommand {
        guard let pt = command.point else { throw DesktopControlError.useMoveSyntax }
        let targetScreenPt = try resolveScreenPoint(from: pt)
        if let blocked = delegates.checkSafetyPolicy?(command, targetScreenPt) {
            throw DesktopControlError.safetyBlocked(blocked)
        }
        let postedBefore = postedEvents

        let (startPt, heldButton, heldFlags, postEvents, pictureTime) = lock.withLock {
            let cur = settings.postEvents ? VirtualInput.currentCursor() : _state.cursorPosition
            return (cur, _state.heldButtons.last?.button, _state.activeModifierFlags, settings.postEvents, _currentPictureMonotonicTime)
        }

        await delegates.onWillStartPointerActivity?(startPt)
        if Task.isCancelled {
            _ = releaseAllHeldInputs()
            throw CancellationError()
        }
        if let conflict = physicalMonitor.activeConflict(
            for: command,
            hasHeldMouseButton: heldButton != nil,
            pictureTime: pictureTime
        ) {
            _ = releaseAllHeldInputs()
            throw DesktopControlError.userInputConflict(conflict.reason)
        }

        let postPointerStepOverride = delegates.postPointerStepOverride
        let execResult = await VirtualInput.performOffMain { [self] () -> Result<(Int, Double, Bool), DesktopControlError> in
            var emittedSteps = 0
            do {
                try ExecutionPermit.checkDispatch(commit: false)
                let res = try self.pointerController.executeMove(
                    from: startPt,
                    to: targetScreenPt,
                    requestedSpeed: command.moveSpeed,
                    isDragging: heldButton != nil,
                    sleepEnabled: postEvents,
                    shouldCancel: {
                        self.physicalMonitor.conflictsWithPointerMove(
                            isDragging: heldButton != nil,
                            pictureTime: pictureTime
                        ) || ExecutionPermit.current?.blocksAllInteractiveDispatches == true
                    },
                    emitStep: { waypoint in
                        let posted: Int
                        if let override = postPointerStepOverride {
                            posted = try override(waypoint, heldButton, heldFlags, postEvents)
                        } else if let btn = heldButton {
                            posted = try VirtualInput.postMouseDrag(
                                to: waypoint,
                                button: btn,
                                flags: heldFlags,
                                postEvents: postEvents,
                                physicalMonitor: self.physicalMonitor,
                                pictureTime: pictureTime
                            )
                        } else {
                            posted = try VirtualInput.warpAndMoveCursor(
                                to: waypoint,
                                flags: heldFlags,
                                postEvents: postEvents,
                                physicalMonitor: self.physicalMonitor,
                                pictureTime: pictureTime
                            )
                        }
                        self.recordPostedEvents(posted)
                        emittedSteps += 1
                        self.lock.withLock {
                            self._state.cursorPosition = waypoint
                            if !self._state.heldButtons.isEmpty {
                                for i in self._state.heldButtons.indices {
                                    self._state.heldButtons[i].lastPoint = waypoint
                                }
                            }
                        }
                        self.delegates.onCursorMoved?(waypoint)
                    }
                )
                return .success(res)
            } catch DesktopControlError.userInputConflict(let reason) {
                if emittedSteps > 0 {
                    return .failure(.userInputConflict("Pointer \(heldButton != nil ? "drag" : "move") interrupted after \(emittedSteps) step(s): \(reason)"))
                }
                return .failure(.userInputConflict(reason))
            } catch let err as DesktopControlError {
                return .failure(err)
            } catch {
                return .failure(.executionFailed(error.localizedDescription))
            }
        }

        if case .failure(.userInputConflict) = execResult {
            _ = releaseAllHeldInputs()
        }
        let (steps, duration, cancelled) = try execResult.get()
        if cancelled {
            _ = releaseAllHeldInputs()
            if steps > 0 {
                throw DesktopControlError.userInputConflict("Pointer \(heldButton != nil ? "drag" : "move") interrupted after \(steps) step(s).")
            }
            throw DesktopControlError.userInputConflict("Pointer move interrupted.")
        }

        let picturePt = lock.withLock {
            CoordinateResolver.cgPointToFramePixel(targetScreenPt, in: coordinateSpace)
        }
        return DesktopInput.CompletedCommand(
            command: command,
            summary: String(format: "Moved to (%d, %d) in %d step(s) (%.0fms).", Int(picturePt.x.rounded()), Int(picturePt.y.rounded()), steps, duration * 1000.0),
            screenPoint: targetScreenPt,
            postedEvents: postedEventsDelta(since: postedBefore)
        )
    }

    private func executeClick(_ command: SkydiveAppEvent.Command) async throws -> DesktopInput.CompletedCommand {
        let button = command.button ?? .left
        let requestedCount = max(1, min(3, command.clickCount ?? 1))

        let screenPoint: CGPoint
        if let pt = command.point {
            screenPoint = try resolveScreenPoint(from: pt)
        } else {
            screenPoint = lock.withLock {
                settings.postEvents ? VirtualInput.currentCursor() : _state.cursorPosition
            }
        }

        if let blocked = delegates.checkSafetyPolicy?(command, screenPoint) {
            throw DesktopControlError.safetyBlocked(blocked)
        }

        // Track native double/triple-click state for consecutive zero-coord clicks within doubleClickInterval & 4pt.
        let resolvedClickState: Int
        if requestedCount == 1 {
            resolvedClickState = clickStateTracker.nextClickState(button: button, at: screenPoint)
        } else {
            clickStateTracker.reset()
            resolvedClickState = requestedCount
        }

        // Plain left click dismisses active annotation overlay per original Skydive semantics.
        var dismissed = false
        if button == .left && requestedCount == 1 && resolvedClickState == 1 {
            dismissed = delegates.onLeftClickDismissAnnotation?(screenPoint) ?? false
        }

        let postedBefore = postedEvents
        let (pacing, flags, postEvents, preTakeoverPoint, pictureTime) = lock.withLock {
            let cur = settings.postEvents ? VirtualInput.currentCursor() : _state.cursorPosition
            return (settings.clickPacing, _state.activeModifierFlags, settings.postEvents, cur, _currentPictureMonotonicTime)
        }
        let dockAXBackend = delegates.dockAXBackend
        let onClickMouseButtonPosted = delegates.onClickMouseButtonPosted
        let canUseDockAXPress = button == .left
            && requestedCount == 1
            && resolvedClickState == 1
            && flags.isEmpty
            && !dismissed
            && (postEvents || dockAXBackend != nil)
        let activeDockAXBackend: DesktopInput.DockAXBackend? = canUseDockAXPress
            ? (dockAXBackend ?? .live)
            : nil

        await delegates.onWillStartPointerActivity?(preTakeoverPoint)
        if Task.isCancelled {
            _ = releaseAllHeldInputs()
            throw CancellationError()
        }
        if let conflict = physicalMonitor.activeConflict(
            forCommandScope: .mouseButton,
            pictureTime: pictureTime
        ) {
            _ = releaseAllHeldInputs()
            throw DesktopControlError.userInputConflict(conflict.reason)
        }

        let clickResult = await VirtualInput.performOffMain { [self] () -> Result<DesktopInput.DockAXPressOutcome, DesktopControlError> in
            let requiresBarrier = VoiceCommitRisk.requiresBarrier(mouseButton: button)
            var postedAnyClick = false
            do {
                try ExecutionPermit.checkDispatch(commit: requiresBarrier)
                if let conflict = self.physicalMonitor.activeConflict(
                    forCommandScope: .mouseButton,
                    pictureTime: pictureTime
                ) {
                    throw DesktopControlError.userInputConflict(conflict.reason)
                }

                // Plain unmodified single left-click on a verified Dock app icon presses directly
                // via Accessibility BEFORE warping the cursor so Dock magnification cannot shift
                // adjacent icons' hitboxes and no right-click context menu can open.
                if let activeDockAXBackend,
                   let performDockPress = activeDockAXBackend.resolveApplicationDockItemPress(screenPoint) {
                    if let conflict = self.physicalMonitor.activeConflict(
                        forCommandScope: .mouseButton,
                        pictureTime: pictureTime
                    ) {
                        throw DesktopControlError.userInputConflict(conflict.reason)
                    }
                    // Check permit immediately before sync AX IPC WITHOUT holding ExecutionPermit's
                    // lock across Mach IPC so voice.brake / permit revocation stays 0ms non-blocking.
                    try ExecutionPermit.checkDispatch(commit: requiresBarrier)
                    switch performDockPress() {
                    case .pressed:
                        self.recordPostedEvents(1)
                        self.lock.withLock { self._state.cursorPosition = screenPoint }
                        self.delegates.onCursorMoved?(screenPoint)
                        self.delegates.onCursorClicked?(screenPoint)
                        if postEvents && pacing.postClickSettleUs > 0 { usleep(pacing.postClickSettleUs) }
                        return .success(.pressed)
                    case .pressTimedOut:
                        // Dock may already be handling the timed-out AXPress IPC — record 1 dispatched
                        // IPC action and do NOT fall back to a duplicate raw CGEvent click.
                        self.recordPostedEvents(1)
                        self.lock.withLock { self._state.cursorPosition = screenPoint }
                        self.delegates.onCursorMoved?(screenPoint)
                        self.delegates.onCursorClicked?(screenPoint)
                        return .success(.pressTimedOut)
                    case .notEligibleOrNoPress:
                        break
                    }
                }

                if postEvents {
                    let movePosted = try VirtualInput.warpAndMoveCursor(
                        to: screenPoint,
                        flags: flags,
                        postEvents: true,
                        physicalMonitor: self.physicalMonitor,
                        pictureTime: pictureTime
                    )
                    self.recordPostedEvents(movePosted)
                    if pacing.preClickSettleUs > 0 { usleep(pacing.preClickSettleUs) }
                }
                self.lock.withLock { self._state.cursorPosition = screenPoint }
                self.delegates.onCursorMoved?(screenPoint)
                self.delegates.onCursorClicked?(screenPoint)

                if requestedCount == 1 {
                    if let conflict = self.physicalMonitor.activeConflict(
                        forCommandScope: .mouseButton,
                        pictureTime: pictureTime
                    ) {
                        throw DesktopControlError.userInputConflict(conflict.reason)
                    }
                    let downPosted = try VirtualInput.postMouseButton(button, down: true, at: screenPoint, clickState: resolvedClickState, flags: flags, postEvents: postEvents)
                    self.recordPostedEvents(downPosted)
                    onClickMouseButtonPosted?(button, true, screenPoint, resolvedClickState, flags)
                    postedAnyClick = true
                    if postEvents && pacing.mouseDownHoldUs > 0 { usleep(pacing.mouseDownHoldUs) }
                    let upPosted = try VirtualInput.postMouseButton(button, down: false, at: screenPoint, clickState: resolvedClickState, flags: flags, postEvents: postEvents)
                    self.recordPostedEvents(upPosted)
                    onClickMouseButtonPosted?(button, false, screenPoint, resolvedClickState, flags)
                    if postEvents && pacing.postClickSettleUs > 0 { usleep(pacing.postClickSettleUs) }
                } else {
                    for c in 1...requestedCount {
                        if let conflict = self.physicalMonitor.activeConflict(
                            forCommandScope: .mouseButton,
                            pictureTime: pictureTime
                        ) {
                            if postedAnyClick {
                                throw DesktopControlError.partiallyDispatchedOutcomeUnknown(
                                    "click \(button.rawValue) interrupted after \(c - 1)/\(requestedCount) click(s)"
                                )
                            }
                            throw DesktopControlError.userInputConflict(conflict.reason)
                        }
                        do {
                            let downPosted = try VirtualInput.postMouseButton(button, down: true, at: screenPoint, clickState: c, flags: flags, postEvents: postEvents)
                            self.recordPostedEvents(downPosted)
                            onClickMouseButtonPosted?(button, true, screenPoint, c, flags)
                        } catch let err as DesktopControlError {
                            if postedAnyClick {
                                throw DesktopControlError.partiallyDispatchedOutcomeUnknown(
                                    "click \(button.rawValue) interrupted after \(c - 1)/\(requestedCount) click(s)"
                                )
                            }
                            throw err
                        }
                        postedAnyClick = true
                        if postEvents && pacing.mouseDownHoldUs > 0 { usleep(pacing.mouseDownHoldUs) }
                        let upPosted = try VirtualInput.postMouseButton(button, down: false, at: screenPoint, clickState: c, flags: flags, postEvents: postEvents)
                        self.recordPostedEvents(upPosted)
                        onClickMouseButtonPosted?(button, false, screenPoint, c, flags)
                        if postEvents {
                            if c < requestedCount && pacing.interClickDelayUs > 0 {
                                usleep(pacing.interClickDelayUs)
                            } else if c == requestedCount && pacing.postClickSettleUs > 0 {
                                usleep(pacing.postClickSettleUs)
                            }
                        }
                    }
                }
                return .success(.notEligibleOrNoPress)
            } catch let err as DesktopControlError {
                return .failure(err)
            } catch {
                return .failure(.executionFailed(error.localizedDescription))
            }
        }
        let dockAXOutcome = try clickResult.get()

        let picturePt = lock.withLock {
            CoordinateResolver.cgPointToFramePixel(screenPoint, in: coordinateSpace)
        }
        let px = Int(picturePt.x.rounded())
        let py = Int(picturePt.y.rounded())
        let baseSummary: String
        let telemetryNote: String?
        if dismissed {
            baseSummary = "Dismissed annotation."
            telemetryNote = nil
        } else {
            switch dockAXOutcome {
            case .pressed:
                baseSummary = "Activated Dock item via AXPress at (\(px), \(py))."
                telemetryNote = "dock_ax_press"
            case .pressTimedOut:
                baseSummary = "Dock AXPress timed out at (\(px), \(py)); outcome uncertain (skipped duplicate click)."
                telemetryNote = "dock_ax_press_timed_out"
            case .notEligibleOrNoPress:
                baseSummary = "Clicked \(button.rawValue) (x\(resolvedClickState)) at (\(px), \(py))."
                telemetryNote = nil
            }
        }
        return DesktopInput.CompletedCommand(
            command: command,
            summary: baseSummary,
            dismissedAnnotation: dismissed,
            telemetryNote: telemetryNote,
            screenPoint: screenPoint,
            postedEvents: postedEventsDelta(since: postedBefore)
        )
    }

    private func executeScroll(_ command: SkydiveAppEvent.Command) async throws -> DesktopInput.CompletedCommand {
        guard let dy = command.scrollDY else { throw DesktopControlError.invalidScrollArguments }
        if let blocked = delegates.checkSafetyPolicy?(command, nil) {
            throw DesktopControlError.safetyBlocked(blocked)
        }
        let postedBefore = postedEvents
        let dx = command.scrollDX ?? 0
        let (heldFlags, postEvents, pictureTime) = lock.withLock {
            (_state.activeModifierFlags, settings.postEvents, _currentPictureMonotonicTime)
        }
        let res = await VirtualInput.performOffMain { [self] () -> Result<Void, DesktopControlError> in
            do {
                if let conflict = self.physicalMonitor.activeConflict(
                    forCommandScope: .scroll,
                    pictureTime: pictureTime
                ) {
                    throw DesktopControlError.userInputConflict(conflict.reason)
                }
                if postEvents {
                    guard let ev = VirtualInput.makeScrollEvent(dy: dy, dx: dx, flags: heldFlags) else {
                        throw DesktopControlError.cannotCreateMouseEvent
                    }
                    try ExecutionPermit.post(commit: false) {
                        ev.post(tap: .cghidEventTap)
                    }
                    self.recordPostedEvents(1)
                } else {
                    try ExecutionPermit.post(commit: false) {}
                }
                return .success(())
            } catch let err as DesktopControlError {
                return .failure(err)
            } catch {
                return .failure(.executionFailed(error.localizedDescription))
            }
        }
        try res.get()
        return DesktopInput.CompletedCommand(
            command: command,
            summary: "Scrolled dy=\(dy), dx=\(dx).",
            postedEvents: postedEventsDelta(since: postedBefore)
        )
    }

    private func executeAngle(_ command: SkydiveAppEvent.Command) throws -> DesktopInput.CompletedCommand {
        guard let deg = command.angleDegrees, deg.isFinite, deg >= -360.0, deg <= 360.0 else {
            throw DesktopControlError.invalidMouseAngle
        }
        let localCursor = lock.withLock { target.isLocalMac && settings.localModelCursorEnabled }
        guard localCursor else {
            throw DesktopControlError.mouseAngleRequiresLocalCursor
        }
        lock.withLock { _state.cursorAngleDegrees = deg }
        delegates.onCursorAngleChanged?(deg)
        return DesktopInput.CompletedCommand(command: command, summary: String(format: "Set cursor angle to %.1f°.", deg))
    }

    // MARK: - Keyboard, Text & Hotkey Execution (Strict `release`-first!)

    private func executePress(_ command: SkydiveAppEvent.Command) async throws -> DesktopInput.CompletedCommand {
        guard let rawToken = command.keyToken, !rawToken.isEmpty else {
            throw DesktopControlError.invalidCommandArgument("Use press KEY.")
        }
        if let blocked = delegates.checkSafetyPolicy?(command, nil) {
            throw DesktopControlError.safetyBlocked(blocked)
        }
        try checkSecureInputIfLive()

        let chord = try DesktopText.Layout.parseChord(rawToken)
        let currentState = state

        // Strict `release`-first check: cannot tap any key/modifier that is currently held.
        if let standalone = chord.standaloneModifier {
            try DesktopInput.InputGuard.ensureKeyNotHeld(
                keyCode: standalone.keyCode,
                displayName: rawToken,
                state: currentState
            )
        }
        if let key = chord.key {
            try DesktopInput.InputGuard.ensureKeyNotHeld(
                keyCode: key.keyCode,
                displayName: rawToken,
                state: currentState
            )
        }

        let postedBefore = postedEvents
        let pacing = DesktopInput.pressPacing(for: chord, activeModifierFlags: currentState.activeModifierFlags)
        let effectiveFlags = chord.modifierFlags.union(currentState.activeModifierFlags)
        let postEvents = lock.withLock { settings.postEvents }
        let injectedSleep: (@Sendable (UInt64) async -> Void)? = delegates.pressPacingSleepAsync ?? (postEvents ? delegates.sleepAsync : nil)

        if let asyncSleep = injectedSleep {
            let tapParams: (keyCode: CGKeyCode, downFlags: CGEventFlags, upFlags: CGEventFlags, isModifierFlagsChanged: Bool)?
            if let standalone = chord.standaloneModifier {
                tapParams = (standalone.keyCode, effectiveFlags, currentState.activeModifierFlags, true)
            } else if let key = chord.key {
                tapParams = (key.keyCode, effectiveFlags, effectiveFlags, false)
            } else {
                tapParams = nil
            }
            if let tapParams {
                let downResult = await VirtualInput.performOffMain { [self] () -> Result<VirtualInput.PreallocatedKeyTap?, DesktopControlError> in
                    do {
                        let requiresCommit = VoiceCommitRisk.requiresBarrier(keyCode: tapParams.keyCode, flags: tapParams.downFlags)
                        if !postEvents {
                            try ExecutionPermit.post(commit: requiresCommit) {}
                            return .success(nil)
                        }
                        guard let pair = VirtualInput.makeKeyTapEvents(
                            keyCode: tapParams.keyCode,
                            downFlags: tapParams.downFlags,
                            upFlags: tapParams.upFlags,
                            isModifierFlagsChanged: tapParams.isModifierFlagsChanged
                        ) else {
                            throw DesktopControlError.cannotCreateKeyboardEvent
                        }
                        try ExecutionPermit.post(commit: requiresCommit) {
                            pair.down.post(tap: .cghidEventTap)
                        }
                        self.recordPostedEvents(1)
                        return .success(VirtualInput.PreallocatedKeyTap(down: pair.down, up: pair.up))
                    } catch let err as DesktopControlError {
                        return .failure(err)
                    } catch {
                        return .failure(.executionFailed(error.localizedDescription))
                    }
                }
                let preallocated = try downResult.get()
                await asyncSleep(pacing.keyDownHoldNs)
                if let preallocated {
                    await VirtualInput.performOffMain { [self] in
                        preallocated.up.post(tap: .cghidEventTap)
                        self.recordPostedEvents(1)
                    }
                }
            }
            await asyncSleep(pacing.postKeyUpSettleNs)
            return DesktopInput.CompletedCommand(
                command: command,
                summary: "Pressed \(rawToken).",
                postedEvents: postedEventsDelta(since: postedBefore)
            )
        }

        let result = await VirtualInput.performOffMain { [self] () -> Result<Void, DesktopControlError> in
            do {
                if let standalone = chord.standaloneModifier {
                    let posted = try VirtualInput.postKeyTap(
                        keyCode: standalone.keyCode,
                        flags: effectiveFlags,
                        upFlags: currentState.activeModifierFlags,
                        isModifierFlagsChanged: true,
                        holdUs: postEvents ? pacing.keyDownHoldUs : 0,
                        postEvents: postEvents
                    )
                    self.recordPostedEvents(posted)
                } else if let key = chord.key {
                    let posted = try VirtualInput.postKeyTap(
                        keyCode: key.keyCode,
                        flags: effectiveFlags,
                        holdUs: postEvents ? pacing.keyDownHoldUs : 0,
                        postEvents: postEvents
                    )
                    self.recordPostedEvents(posted)
                }
                if postEvents { usleep(pacing.postKeyUpSettleUs) }
                return .success(())
            } catch let err as DesktopControlError {
                return .failure(err)
            } catch {
                return .failure(.executionFailed(error.localizedDescription))
            }
        }
        try result.get()
        return DesktopInput.CompletedCommand(
            command: command,
            summary: "Pressed \(rawToken).",
            postedEvents: postedEventsDelta(since: postedBefore)
        )
    }

    private func executeHold(_ command: SkydiveAppEvent.Command) async throws -> DesktopInput.CompletedCommand {
        let token = command.keyToken ?? command.button?.rawValue ?? ""
        guard !token.isEmpty else {
            throw DesktopControlError.invalidCommandArgument("Use hold KEY or hold left|right|middle.")
        }
        if let blocked = delegates.checkSafetyPolicy?(command, nil) {
            throw DesktopControlError.safetyBlocked(blocked)
        }
        let postedBefore = postedEvents

        if let button = command.button ?? SkydiveAppEvent.MouseButton.parse(token) {
            let current = state
            try DesktopInput.InputGuard.ensureNoMouseButtonAlreadyHeld(state: current)
            let pt = settings.postEvents ? VirtualInput.currentCursor() : current.cursorPosition
            let postEvents = settings.postEvents
            let flags = current.activeModifierFlags

            await delegates.onWillStartPointerActivity?(pt)
            if Task.isCancelled {
                _ = releaseAllHeldInputs()
                throw CancellationError()
            }
            let pictureTime = lock.withLock { _currentPictureMonotonicTime }
            if let conflict = physicalMonitor.activeConflict(
                forCommandScope: .mouseButton,
                pictureTime: pictureTime
            ) {
                _ = releaseAllHeldInputs()
                throw DesktopControlError.userInputConflict(conflict.reason)
            }

            let res = await VirtualInput.performOffMain { [self] () -> Result<Void, DesktopControlError> in
                do {
                    // Release on interruption must see any posted hold before we leave the input queue.
                    // Lock order is strictly `CommandExecutor.lock -> ExecutionPermit.lock`.
                    try lock.withLock {
                        let posted = try VirtualInput.postMouseButton(button, down: true, at: pt, clickState: 1, flags: flags, postEvents: postEvents)
                        _postedEvents += posted
                        _state.heldButtons.append(DesktopInput.HeldButton(button: button, lastPoint: pt))
                    }
                    return .success(())
                } catch let err as DesktopControlError {
                    return .failure(err)
                } catch {
                    return .failure(.executionFailed(error.localizedDescription))
                }
            }
            try res.get()
            if ExecutionPermit.current?.isRevoked == true { _ = releaseAllHeldInputs(); throw CancellationError() }
            return DesktopInput.CompletedCommand(
                command: command,
                summary: "Holding mouse \(button.rawValue).",
                screenPoint: postEvents ? pt : nil,
                postedEvents: postedEventsDelta(since: postedBefore)
            )
        }

        try checkSecureInputIfLive()
        guard let key = DesktopText.Layout.resolveKey(token) else {
            throw DesktopControlError.keyUnavailableInLayout(token)
        }
        let current = state
        try DesktopInput.InputGuard.ensureKeyNotHeld(keyCode: key.keyCode, displayName: token, state: current)

        let heldEntry = DesktopInput.HeldKey(name: key.canonicalName, keyCode: key.keyCode, modifierFlag: key.modifierFlag)
        let newFlags: CGEventFlags = {
            var f = current.activeModifierFlags
            if let mf = key.modifierFlag { f.insert(mf) }
            return f
        }()
        let postEvents = settings.postEvents

        let res = await VirtualInput.performOffMain { [self] () -> Result<Void, DesktopControlError> in
            do {
                try lock.withLock {
                    let posted = try VirtualInput.postKey(
                        keyCode: key.keyCode,
                        down: true,
                        flags: newFlags,
                        isModifierFlagsChanged: key.isModifier,
                        postEvents: postEvents
                    )
                    _postedEvents += posted
                    _state.heldKeys.append(heldEntry)
                }
                return .success(())
            } catch let err as DesktopControlError {
                return .failure(err)
            } catch {
                return .failure(.executionFailed(error.localizedDescription))
            }
        }
        try res.get()
        if ExecutionPermit.current?.isRevoked == true { _ = releaseAllHeldInputs(); throw CancellationError() }
        return DesktopInput.CompletedCommand(
            command: command,
            summary: "Holding \(key.canonicalName).",
            postedEvents: postedEventsDelta(since: postedBefore)
        )
    }

    private func executeText(_ command: SkydiveAppEvent.Command) async throws -> DesktopInput.CompletedCommand {
        guard let payload = command.text, !payload.isEmpty else {
            throw DesktopControlError.invalidCommandArgument("Use text LITERAL.")
        }
        guard payload.utf16.count <= DesktopText.maxLiteralTextUTF16Units else {
            throw DesktopControlError.oversizedTextCommand
        }
        // Strict `release`-first: reject if ANY keys or modifiers are held!
        try DesktopInput.InputGuard.ensureNoHeldKeysOrModifiersForText(state: state)
        if let blocked = delegates.checkSafetyPolicy?(command, nil) {
            throw DesktopControlError.safetyBlocked(blocked)
        }
        try checkSecureInputIfLive()

        let postedBefore = postedEvents
        let (postEvents, pictureTime) = lock.withLock { (settings.postEvents, _currentPictureMonotonicTime) }
        let inFlightCheck = delegates.checkKeyboardInFlight
        let onChunkPosted = delegates.onUnicodeChunkPosted
        let onTextKeyPosted = delegates.onTextKeyPosted
        let frontmostBundleIDProvider = delegates.frontmostBundleID
        let clipboardBackend = delegates.clipboardBackend
        let postTextKeyOverride = delegates.postTextKeyOverride
        let totalUTF16 = payload.utf16.count
        let isShort = totalUTF16 <= DesktopText.shortTextNaturalTypingThreshold
        let chunkLimit = isShort ? 2 : DesktopText.unicodeChunkSize
        let chunkDelayUs: UInt32 = isShort ? 8_000 : 6_000
        let tokens = DesktopText.tokenizeTypeText(payload)
        let requiresBarrier = tokens.contains(.returnKey)

        let resolveFrontmostBundleID: @Sendable () -> String? = {
            if let provider = frontmostBundleIDProvider {
                return provider()
            }
            guard postEvents else { return nil }
            return ExternalAppTracker.shared.resolveLiveTargetApp().bundleID
        }

        struct TextDispatchOutcome: Sendable {
            let usedClipboardPaste: Bool
            let clipboardRestoreFailed: Bool
            let deliveredUTF16Units: Int
        }

        let res = await VirtualInput.performOffMain { [self] () -> Result<TextDispatchOutcome, DesktopControlError> in
            self.periodGuard.withDisabled {
                var postedAnyToken = false
                var deliveredUTF16Units = 0
                var usedClipboardPaste = false
                var clipboardRestoreFailed = false

                func checkInFlightTarget(_ context: String = "remaining text") throws {
                    if let blockReason = inFlightCheck?() {
                        let deliveryState: KeyboardDeliveryState = (postedAnyToken || deliveredUTF16Units > 0)
                            ? .partiallyDelivered
                            : .notStarted
                        throw DesktopControlError.keyboardTargetBlocked(
                            deliveryState: deliveryState,
                            reason: blockReason,
                            detail: "Aborted \(context) after \(deliveredUTF16Units)/\(totalUTF16) UTF-16 unit(s) without stealing focus back."
                        )
                    }
                }

                func checkKeyboardConflict() throws {
                    if let conflict = self.physicalMonitor.activeConflict(
                        forCommandScope: .keyboard,
                        pictureTime: pictureTime
                    ) {
                        if postedAnyToken {
                            throw DesktopControlError.partiallyDispatchedOutcomeUnknown(
                                "text input interrupted after partial output"
                            )
                        }
                        throw DesktopControlError.userInputConflict(conflict.reason)
                    }
                }

                func checkPermitForNonCommitStep() throws {
                    do {
                        try ExecutionPermit.checkDispatch(commit: false)
                    } catch let err as DesktopControlError {
                        if postedAnyToken {
                            throw DesktopControlError.partiallyDispatchedOutcomeUnknown(
                                "text input interrupted mid-sequence"
                            )
                        }
                        throw err
                    }
                }

                func dispatchTextKeyTap(
                    keyCode: CGKeyCode,
                    flags: CGEventFlags,
                    holdUs: UInt32,
                    interruptedMessage: String,
                    keyUpFailureMessage: String? = nil,
                    onDownDispatched: (() -> Void)? = nil
                ) throws {
                    if let postTextKeyOverride {
                        do {
                            try postTextKeyOverride(keyCode, true, flags, postEvents)
                        } catch let err as DesktopControlError {
                            if postedAnyToken {
                                throw DesktopControlError.partiallyDispatchedOutcomeUnknown(interruptedMessage)
                            }
                            throw err
                        }
                        if postEvents { self.recordPostedEvents(1) }
                        postedAnyToken = true
                        onDownDispatched?()
                        onTextKeyPosted?(keyCode, true, flags)
                        if postEvents { usleep(holdUs) }
                        do {
                            try postTextKeyOverride(keyCode, false, flags, postEvents)
                        } catch {
                            if let keyUpFailureMessage {
                                throw DesktopControlError.partiallyDispatchedOutcomeUnknown(keyUpFailureMessage)
                            }
                            throw error
                        }
                        if postEvents { self.recordPostedEvents(1) }
                        onTextKeyPosted?(keyCode, false, flags)
                    } else {
                        let posted: Int
                        do {
                            posted = try VirtualInput.postKeyTap(
                                keyCode: keyCode,
                                flags: flags,
                                holdUs: postEvents ? holdUs : 0,
                                postEvents: postEvents
                            )
                        } catch let err as DesktopControlError {
                            if postedAnyToken {
                                throw DesktopControlError.partiallyDispatchedOutcomeUnknown(interruptedMessage)
                            }
                            throw err
                        }
                        self.recordPostedEvents(posted)
                        postedAnyToken = true
                        onDownDispatched?()
                        onTextKeyPosted?(keyCode, true, flags)
                        onTextKeyPosted?(keyCode, false, flags)
                    }
                }

                do {
                    try ExecutionPermit.checkDispatch(commit: requiresBarrier)
                    for token in tokens {
                        try checkKeyboardConflict()
                        switch token {
                        case .text(let seg):
                            if DesktopInput.requiresClipboardPaste(bundleID: resolveFrontmostBundleID()) {
                                // 1. Pre-snapshot guards: never touch NSPasteboard if focus drifted or permit blocked.
                                try checkInFlightTarget()
                                try checkPermitForNonCommitStep()

                                let clipboard = clipboardBackend ?? (postEvents ? .live : .noop)
                                let savedClipboard = clipboard.snapshot()

                                // 2. Post-snapshot, pre-write re-validation: re-verify focus, physical input,
                                //    permit, and clipboard ownership so a slow snapshot never clobbers a user copy.
                                try checkInFlightTarget()
                                try checkKeyboardConflict()
                                try checkPermitForNonCommitStep()
                                if clipboard.changeCount() != savedClipboard.changeCount {
                                    if postedAnyToken {
                                        throw DesktopControlError.partiallyDispatchedOutcomeUnknown(
                                            "text input interrupted after concurrent clipboard change"
                                        )
                                    }
                                    throw DesktopControlError.userInputConflict("Clipboard changed concurrently before paste.")
                                }

                                // 3. Write temporary plain text (tagged transient/auto-generated in .live);
                                //    on failure after clearContents(), the backend restores savedClipboard immediately.
                                let writtenChangeCount: Int
                                switch clipboard.writePlainText(seg, savedClipboard) {
                                case .written(let count):
                                    writtenChangeCount = count
                                case .concurrentChange:
                                    if postedAnyToken {
                                        throw DesktopControlError.partiallyDispatchedOutcomeUnknown(
                                            "text input interrupted after concurrent clipboard change"
                                        )
                                    }
                                    throw DesktopControlError.userInputConflict("Clipboard changed concurrently before paste.")
                                case .failed(let restored):
                                    if postedAnyToken {
                                        throw DesktopControlError.partiallyDispatchedOutcomeUnknown(
                                            restored
                                                ? "text input clipboard write failed mid-sequence"
                                                : "text input clipboard write failed mid-sequence; clipboard restore failed"
                                        )
                                    }
                                    throw DesktopControlError.executionFailed(
                                        restored
                                            ? "Failed to write text segment to clipboard."
                                            : "Failed to write text segment to clipboard and failed to restore prior clipboard."
                                    )
                                }

                                var didPostPasteDown = false
                                defer {
                                    if didPostPasteDown {
                                        if let waitOverride = clipboard.waitAfterPaste {
                                            waitOverride(DesktopInput.clipboardPasteCommitDelayUs)
                                        } else if postEvents {
                                            usleep(DesktopInput.clipboardPasteCommitDelayUs)
                                        }
                                    }
                                    if !clipboard.restoreIfUnchanged(savedClipboard, writtenChangeCount) {
                                        clipboardRestoreFailed = true
                                    }
                                }

                                // 4. Post-write, pre-Cmd+V re-validation: abort without sending Cmd+V if focus
                                //    drifted, physical input intervened, permit blocked, or user updated clipboard.
                                try checkInFlightTarget()
                                try checkKeyboardConflict()
                                if clipboard.changeCount() != writtenChangeCount {
                                    if postedAnyToken {
                                        throw DesktopControlError.partiallyDispatchedOutcomeUnknown(
                                            "text input interrupted after concurrent clipboard change before Cmd+V"
                                        )
                                    }
                                    throw DesktopControlError.userInputConflict("Clipboard changed concurrently before Cmd+V; paste aborted.")
                                }
                                try checkPermitForNonCommitStep()

                                try dispatchTextKeyTap(
                                    keyCode: DesktopInput.clipboardPasteKeyCode,
                                    flags: .maskCommand,
                                    holdUs: DesktopInput.clipboardPasteKeyHoldUs,
                                    interruptedMessage: "text input interrupted mid-sequence",
                                    keyUpFailureMessage: "clipboard paste keyUp failed after Cmd+V keyDown",
                                    onDownDispatched: {
                                        didPostPasteDown = true
                                        usedClipboardPaste = true
                                        deliveredUTF16Units += seg.utf16.count
                                        self.recordDeliveredUTF16Units(seg.utf16.count)
                                    }
                                )
                            } else {
                                for chunk in DesktopText.chunkUTF16(seg, maxUnitsPerChunk: chunkLimit) {
                                    try checkInFlightTarget()
                                    let posted: Int
                                    do {
                                        posted = try VirtualInput.postUnicodeChunk(chunk, interChunkDelayUs: chunkDelayUs, postEvents: postEvents)
                                    } catch let err as DesktopControlError {
                                        if postedAnyToken {
                                            throw DesktopControlError.partiallyDispatchedOutcomeUnknown(
                                                "text input interrupted mid-sequence"
                                            )
                                        }
                                        throw err
                                    }
                                    self.recordPostedEvents(posted)
                                    postedAnyToken = true
                                    deliveredUTF16Units += chunk.count
                                    self.recordDeliveredUTF16Units(chunk.count)
                                    onChunkPosted?(chunk)
                                }
                            }
                        case .returnKey:
                            try checkInFlightTarget("multiline Return")
                            try dispatchTextKeyTap(
                                keyCode: 36,
                                flags: [],
                                holdUs: 12_000,
                                interruptedMessage: "multiline text interrupted before Return",
                                onDownDispatched: {
                                    deliveredUTF16Units += 1
                                    self.recordDeliveredUTF16Units(1)
                                }
                            )
                            if postEvents { usleep(16_000) }
                        case .tabKey:
                            try checkInFlightTarget("Tab")
                            try dispatchTextKeyTap(
                                keyCode: 48,
                                flags: [],
                                holdUs: 12_000,
                                interruptedMessage: "text input interrupted before Tab",
                                onDownDispatched: {
                                    deliveredUTF16Units += 1
                                    self.recordDeliveredUTF16Units(1)
                                }
                            )
                            if postEvents { usleep(16_000) }
                        }
                    }
                    return .success(TextDispatchOutcome(
                        usedClipboardPaste: usedClipboardPaste,
                        clipboardRestoreFailed: clipboardRestoreFailed,
                        deliveredUTF16Units: deliveredUTF16Units
                    ))
                } catch let err as DesktopControlError {
                    return .failure(err)
                } catch {
                    return .failure(.executionFailed(error.localizedDescription))
                }
            }
        }
        let outcome = try res.get()
        let telemetryNote: String?
        if outcome.clipboardRestoreFailed {
            telemetryNote = "clipboard_paste_restore_failed"
        } else if outcome.usedClipboardPaste {
            telemetryNote = "clipboard_paste"
        } else {
            telemetryNote = nil
        }
        return DesktopInput.CompletedCommand(
            command: command,
            summary: "Typed \(payload.count) character(s).",
            telemetryNote: telemetryNote,
            postedEvents: postedEventsDelta(since: postedBefore),
            deliveredUTF16Units: outcome.deliveredUTF16Units
        )
    }

    private func executeHotkey(_ command: SkydiveAppEvent.Command) async throws -> DesktopInput.CompletedCommand {
        guard let name = command.hotkeyName, let hotkey = SymbolicHotKey.parse(name) else {
            throw DesktopControlError.unsupportedHotkey
        }
        guard lock.withLock({ settings.symbolicHotkeysEnabled }) else {
            throw DesktopControlError.symbolicHotkeysDisabled
        }
        // Strict `release`-first: reject if ANY keys or mouse buttons are held!
        try DesktopInput.InputGuard.ensureNoHeldInputsForHotkey(state: state)
        if let blocked = delegates.checkSafetyPolicy?(command, nil) {
            throw DesktopControlError.safetyBlocked(blocked)
        }
        try checkSecureInputIfLive()

        let postedBefore = postedEvents
        let postEvents = lock.withLock { settings.postEvents }
        if hotkey == .showDesktop {
            if !postEvents {
                try ExecutionPermit.checkDispatch(commit: false)
                return DesktopInput.CompletedCommand(command: command, summary: "Simulated hotkey show_desktop.")
            }
            // Never invoke `triggerShowDesktop()` (which runs on the main thread) while holding
            // `ExecutionPermit`'s lock; otherwise main-thread `revoke()` deadlocks on lock inversion.
            try ExecutionPermit.checkDispatch(commit: false)
            let permit = ExecutionPermit.current
            let detail = await MainActor.run { () -> Result<String, DesktopControlError> in
                do {
                    if let permit {
                        try ExecutionPermit.$current.withValue(permit) {
                            try ExecutionPermit.checkDispatch(commit: false)
                        }
                    }
                    return .success(VirtualInput.triggerShowDesktop())
                } catch let err as DesktopControlError {
                    return .failure(err)
                } catch {
                    return .failure(.executionFailed(error.localizedDescription))
                }
            }
            let message = try detail.get()
            recordPostedEvents(1)
            return DesktopInput.CompletedCommand(
                command: command,
                summary: message,
                postedEvents: postedEventsDelta(since: postedBefore)
            )
        }

        let binding = SymbolicHotKeyDispatcher.resolveBinding(for: hotkey)
        guard binding.enabled else {
            throw DesktopControlError.executionFailed("SymbolicHotKey \(hotkey.rawValue) is disabled in macOS settings.")
        }

        let res = await VirtualInput.performOffMain { [self] () -> Result<Void, DesktopControlError> in
            do {
                let posted = try VirtualInput.postKeyTap(
                    keyCode: binding.keyCode,
                    flags: binding.flags,
                    holdUs: postEvents ? 18_000 : 0,
                    postEvents: postEvents
                )
                self.recordPostedEvents(posted)
                if postEvents { usleep(24_000) }
                return .success(())
            } catch let err as DesktopControlError {
                return .failure(err)
            } catch {
                return .failure(.executionFailed(error.localizedDescription))
            }
        }
        try res.get()
        return DesktopInput.CompletedCommand(
            command: command,
            summary: "Executed hotkey \(hotkey.rawValue).",
            postedEvents: postedEventsDelta(since: postedBefore)
        )
    }

    // MARK: - Timing & Review

    private func executeSleep(_ command: SkydiveAppEvent.Command) async throws -> DesktopInput.CompletedCommand {
        let ms = command.durationMs ?? 0.0
        guard ms.isFinite, ms >= 0.0 else { throw DesktopControlError.invalidDuration }
        let clampedMs = min(ms, 60_000.0)
        let hard = command.hardSleep
        let ns = UInt64(clampedMs * 1_000_000.0)
        let outcome: DesktopSession.SleepExecutionOutcome?
        if let sleepWithMode = delegates.sleepWithModeAsync {
            outcome = await sleepWithMode(ns, hard)
        } else {
            let start = CFAbsoluteTimeGetCurrent()
            if clampedMs > 0 {
                if let customSleep = delegates.sleepAsync {
                    await customSleep(ns)
                } else {
                    try? await Task.sleep(nanoseconds: ns)
                }
            }
            let elapsedMs = max(0.0, (CFAbsoluteTimeGetCurrent() - start) * 1000.0)
            outcome = DesktopSession.SleepExecutionOutcome(
                requestedMs: clampedMs,
                actualMs: delegates.sleepAsync != nil ? clampedMs : elapsedMs,
                requestedHard: hard,
                effectiveHard: hard,
                earlyExited: false,
                exitReason: Task.isCancelled ? .cancelled : .completed
            )
        }
        let modeSuffix = hard ? " (hard)" : ""
        let summary: String
        if let outcome {
            let actualMs = max(0.0, outcome.actualMs)
            if outcome.earlyExited {
                if let trigger = outcome.exitTrigger, !trigger.isEmpty {
                    summary = String(format: "Waited %.0fms (early exit: %@).", actualMs, trigger)
                } else {
                    summary = String(format: "Waited %.0fms (early exit).", actualMs)
                }
            } else if outcome.exitReason == .cancelled {
                summary = String(format: "Waited %.0fms (cancelled).", actualMs)
            } else {
                summary = String(format: "Waited %.0fms%@.", actualMs, modeSuffix)
            }
        } else {
            summary = String(format: "Waited %.0fms%@.", clampedMs, modeSuffix)
        }
        return DesktopInput.CompletedCommand(command: command, summary: summary)
    }

    private func executeConfirm(_ command: SkydiveAppEvent.Command) async throws -> DesktopInput.CompletedCommand {
        guard target.isLocalMac else {
            throw DesktopControlError.confirmRequiresLocalMac
        }
        try DesktopInput.InputGuard.ensureNoHeldInputsForConfirm(state: state)
        guard let ms = command.durationMs, ms.isFinite, ms > 0.0 else {
            throw DesktopControlError.confirmRequiresPositiveDuration
        }
        guard let pt = command.point, pt.isAbsolute else {
            throw DesktopControlError.confirmRequiresAbsoluteCoordinates
        }
        try ExecutionPermit.checkDispatch(commit: true)
        let screenPt = try resolveScreenPoint(from: pt)
        let msg = try await delegates.onConfirm?(ms, screenPt) ?? "Confirmed review at (\(Int(pt.x)),\(Int(pt.y)))."
        return DesktopInput.CompletedCommand(command: command, summary: msg)
    }

    // MARK: - Safe Atomic Release (Keys -> Mouse -> Modifiers)

    @discardableResult
    public func releaseAllHeldInputs() -> DesktopInput.HeldInputRelease {
        let (keys, buttons, modifiers, postEvents): ([DesktopInput.HeldKey], [DesktopInput.HeldButton], [DesktopInput.HeldKey], Bool) = lock.withLock {
            let regular = _state.heldKeys.filter { !$0.isModifier }
            let mods = _state.heldKeys.filter(\.isModifier)
            let btns = _state.heldButtons
            _state.heldKeys.removeAll()
            _state.heldButtons.removeAll()
            return (regular, btns, mods, settings.postEvents)
        }

        var remainingModFlags: CGEventFlags = []
        for m in modifiers {
            if let f = m.modifierFlag { remainingModFlags.insert(f) }
        }

        var releasedEvents = 0
        for k in keys.reversed() {
            releasedEvents += (try? VirtualInput.postKey(keyCode: k.keyCode, down: false, flags: remainingModFlags, postEvents: postEvents)) ?? 0
        }
        for b in buttons.reversed() {
            let releasePt = postEvents ? VirtualInput.currentCursor() : b.lastPoint
            releasedEvents += (try? VirtualInput.postMouseButton(b.button, down: false, at: releasePt, clickState: 1, flags: remainingModFlags, postEvents: postEvents)) ?? 0
        }
        for m in modifiers.reversed() {
            if let f = m.modifierFlag { remainingModFlags.remove(f) }
            releasedEvents += (try? VirtualInput.postKey(keyCode: m.keyCode, down: false, flags: remainingModFlags, isModifierFlagsChanged: true, postEvents: postEvents)) ?? 0
        }
        recordPostedEvents(releasedEvents)

        return DesktopInput.HeldInputRelease(
            releasedKeyCount: keys.count,
            releasedButtonCount: buttons.count,
            releasedModifierCount: modifiers.count
        )
    }

    private func checkSecureInputIfLive() throws {
        let checker = delegates.checkSecureInput ?? {
            self.settings.postEvents && SecureInputFocus.isSecureInputActive()
        }
        if checker() {
            throw DesktopControlError.secureInputActive
        }
    }
}
