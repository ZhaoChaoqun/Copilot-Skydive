import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

/// Thread-safe, balanced coordinator for hiding/showing the macOS hardware system cursor
/// strictly while the floating virtual `AgentCursor` is visible.
///
/// Uses CoreGraphics `CGDisplayHideCursor` / `CGDisplayShowCursor` alongside optional
/// background cursor control (`CGSSetConnectionProperty(..., "SetsCursorInBackground", kCFBooleanTrue)`)
/// resolved via `dlopen`/`dlsym` with graceful fallback. Under `XCTest`, live CoreGraphics calls
/// are strictly suppressed so unit tests never hide the host Mac's real cursor.
public final class SystemCursorVisibilityGuard: @unchecked Sendable {
    public struct Operations: Sendable {
        public var enableBackgroundCursor: @Sendable () -> Bool
        public var hideCursor: @Sendable () -> Void
        public var showCursor: @Sendable () -> Void

        public init(
            enableBackgroundCursor: @escaping @Sendable () -> Bool = { true },
            hideCursor: @escaping @Sendable () -> Void = {},
            showCursor: @escaping @Sendable () -> Void = {}
        ) {
            self.enableBackgroundCursor = enableBackgroundCursor
            self.hideCursor = hideCursor
            self.showCursor = showCursor
        }

        public static let live = Operations(
            enableBackgroundCursor: {
                guard !SystemCursorVisibilityGuard.isXCTestEnvironment else { return false }
                VirtualInput.disableLocalEventsSuppressionIfLive()
                return SystemCursorVisibilityGuard.enableSetsCursorInBackgroundLive()
            },
            hideCursor: {
                guard !SystemCursorVisibilityGuard.isXCTestEnvironment else { return }
                VirtualInput.disableLocalEventsSuppressionIfLive()
                CGDisplayHideCursor(CGMainDisplayID())
            },
            showCursor: {
                guard !SystemCursorVisibilityGuard.isXCTestEnvironment else { return }
                CGDisplayShowCursor(CGMainDisplayID())
            }
        )
    }

    public static let shared = SystemCursorVisibilityGuard()

    /// True whenever executing inside an `XCTest` runner (`swift test` or Xcode).
    public static var isXCTestEnvironment: Bool {
        NSClassFromString("XCTestCase") != nil
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    private typealias CGSMainConnectionIDFn = @convention(c) () -> Int32
    private typealias CGSSetConnectionPropertyFn = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32

    private struct BackgroundCursorSPI {
        let mainConnectionID: CGSMainConnectionIDFn
        let setConnectionProperty: CGSSetConnectionPropertyFn
    }

    private static let resolvedBackgroundCursorSPI: BackgroundCursorSPI? = {
        let frameworkPaths = [
            "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
            "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices",
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
        ]
        for path in frameworkPaths {
            guard let handle = dlopen(path, RTLD_LAZY) else { continue }
            if let cidSym = dlsym(handle, "CGSMainConnectionID"),
               let setSym = dlsym(handle, "CGSSetConnectionProperty") {
                return BackgroundCursorSPI(
                    mainConnectionID: unsafeBitCast(cidSym, to: CGSMainConnectionIDFn.self),
                    setConnectionProperty: unsafeBitCast(setSym, to: CGSSetConnectionPropertyFn.self)
                )
            }
        }
        return nil
    }()

    @discardableResult
    internal static func enableSetsCursorInBackgroundLive() -> Bool {
        guard !isXCTestEnvironment else { return false }
        guard let spi = resolvedBackgroundCursorSPI else { return false }
        let cid = spi.mainConnectionID()
        let status = spi.setConnectionProperty(
            cid,
            cid,
            "SetsCursorInBackground" as CFString,
            kCFBooleanTrue as CFTypeRef
        )
        return status == 0
    }

    private let lock = NSRecursiveLock()
    private let operations: Operations
    private let respectXCTestGuard: Bool
    private var _hideDepth: Int = 0
    private var _backgroundCursorConfigured: Bool = false
    private var _backgroundCursorEnabled: Bool = false

    public init() {
        self.operations = .live
        self.respectXCTestGuard = true
    }

    public init(operations: Operations, respectXCTestGuard: Bool = false) {
        self.operations = operations
        self.respectXCTestGuard = respectXCTestGuard
    }

    public var hideDepth: Int {
        lock.withLock { _hideDepth }
    }

    public var isHidden: Bool {
        lock.withLock { _hideDepth > 0 }
    }

    public var isBackgroundCursorEnabled: Bool {
        lock.withLock { _backgroundCursorEnabled }
    }

    /// Increments `hideDepth` and invokes OS hide only on the `0 -> 1` transition.
    @discardableResult
    public func acquireHidden() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let previous = _hideDepth
        _hideDepth += 1
        if previous == 0 {
            if !respectXCTestGuard || !Self.isXCTestEnvironment {
                if !_backgroundCursorConfigured {
                    _backgroundCursorConfigured = true
                    _backgroundCursorEnabled = operations.enableBackgroundCursor()
                }
                operations.hideCursor()
            }
        }
        return _hideDepth
    }

    /// Decrements `hideDepth` (clamped at 0) and invokes OS show only on the `1 -> 0` transition.
    @discardableResult
    public func releaseHidden() -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard _hideDepth > 0 else { return 0 }
        _hideDepth -= 1
        if _hideDepth == 0 {
            if !respectXCTestGuard || !Self.isXCTestEnvironment {
                operations.showCursor()
            }
        }
        return _hideDepth
    }

    /// Collapses any active `hideDepth > 0` directly to `0` and invokes OS show once.
    /// Strictly idempotent when already at `0`.
    public func forceShowAll() {
        lock.lock()
        defer { lock.unlock() }
        guard _hideDepth > 0 else { return }
        _hideDepth = 0
        if !respectXCTestGuard || !Self.isXCTestEnvironment {
            operations.showCursor()
        }
    }
}

/// Low-level virtual input event posting layer (`CGEvent`, `CGWarpMouseCursorPosition`, `CoreDockSendNotification`)
/// aligned with original Skydive (`VirtualInput`), supporting headless unit-test injection.
public enum VirtualInput {
    /// Marker stamped onto `.eventSourceUserData` for all agent-synthesized CGEvents (mouse, scroll,
    /// keyboard, and unicode) so `PhysicalInputMonitor` and hotkey taps never mistake agent input
    /// for physical user input.
    public static let syntheticEventUserData: Int64 = 0x534B_5944_5649

    @inline(__always)
    internal static func tagSyntheticEvent(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: syntheticEventUserData)
    }

    /// Returns an isolated `.privateState` event source (`CGEventSourceCreate(-1)`) so agent-synthesized
    /// CGEvents never inherit residual modifier flags from `.combinedSessionState` or `.hidSystemState`
    /// and never contaminate host hardware modifier state.
    @inline(__always)
    internal static func makePrivateEventSource() -> CGEventSource? {
        CGEventSource(stateID: .privateState)
    }

    private static let inputQueue = DispatchQueue(
        label: "com.copilot.skydive.virtual-input",
        qos: .userInteractive
    )

    /// Executes `work` synchronously on the main thread without self-deadlocking if already on main.
    @discardableResult
    public static func runOnMainSync<T>(_ work: () -> T) -> T {
        if Thread.isMainThread { return work() }
        return DispatchQueue.main.sync(execute: work)
    }

    /// Runs a blocking desktop input closure off the main thread on the serial input queue.
    public static func performOffMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        let permit = ExecutionPermit.current
        return await withCheckedContinuation { cont in
            inputQueue.async {
                cont.resume(returning: ExecutionPermit.$current.withValue(permit, operation: work))
            }
        }
    }

    public static func currentCursor() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    /// Disables macOS's default 0.25s `CGWarpMouseCursorPosition` local-event suppression window
    /// so physical user mouse movement is delivered immediately during interpolated agent moves.
    /// Strictly a no-op under `XCTest` so unit tests never mutate host session event-source state.
    internal static func disableLocalEventsSuppressionIfLive(
        underXCTest: Bool = SystemCursorVisibilityGuard.isXCTestEnvironment
    ) {
        guard !underXCTest else { return }
        if let source = CGEventSource(stateID: .combinedSessionState) {
            source.localEventsSuppressionInterval = 0.0
        }
    }

    /// Warps only the hardware cursor position without posting a synthetic `.mouseMoved` event.
    /// Strictly a no-op under `XCTest` so tests never move the host Mac's real pointer.
    public static func warpHardwareCursorPositionWithoutEvent(
        to point: CGPoint,
        underXCTest: Bool = SystemCursorVisibilityGuard.isXCTestEnvironment
    ) {
        guard !underXCTest else { return }
        disableLocalEventsSuppressionIfLive(underXCTest: underXCTest)
        CGWarpMouseCursorPosition(point)
    }

    /// Registers a programmatic warp with `physicalMonitor` and restores the hardware cursor to `point`
    /// without emitting a synthetic `.mouseMoved` event (no-op on the real OS cursor under `XCTest`).
    public static func restoreHardwareCursor(
        to point: CGPoint,
        physicalMonitor: PhysicalInputMonitor = .shared,
        underXCTest: Bool = SystemCursorVisibilityGuard.isXCTestEnvironment
    ) {
        physicalMonitor.recordProgrammaticWarp(to: point)
        warpHardwareCursorPositionWithoutEvent(to: point, underXCTest: underXCTest)
    }

    internal static func makeMoveEvent(
        to point: CGPoint,
        flags: CGEventFlags = [],
        eventSourceProvider: () -> CGEventSource? = makePrivateEventSource
    ) -> CGEvent? {
        guard let source = eventSourceProvider(),
              let move = CGEvent(
                  mouseEventSource: source,
                  mouseType: .mouseMoved,
                  mouseCursorPosition: point,
                  mouseButton: .left
              ) else {
            return nil
        }
        tagSyntheticEvent(move)
        move.flags = flags
        return move
    }

    @discardableResult
    public static func warpAndMoveCursor(
        to point: CGPoint,
        flags: CGEventFlags = [],
        postEvents: Bool = true,
        physicalMonitor: PhysicalInputMonitor = .shared,
        pictureTime: CFAbsoluteTime? = nil
    ) throws -> Int {
        var interrupted = false
        if !postEvents {
            try ExecutionPermit.post(commit: false) {
                if physicalMonitor.conflictsWithPointerMove(isDragging: false, pictureTime: pictureTime) {
                    interrupted = true
                }
            }
            if interrupted {
                throw DesktopControlError.userInputConflict("Pointer move interrupted.")
            }
            return 0
        }
        disableLocalEventsSuppressionIfLive()
        let move = makeMoveEvent(to: point, flags: flags)
        var posted = 0
        try ExecutionPermit.post(commit: false) {
            if physicalMonitor.conflictsWithPointerMove(isDragging: false, pictureTime: pictureTime) {
                interrupted = true
                return
            }
            physicalMonitor.recordProgrammaticWarp(to: point)
            CGWarpMouseCursorPosition(point)
            if let move {
                move.post(tap: .cghidEventTap)
                posted = 1
            }
        }
        if interrupted {
            throw DesktopControlError.userInputConflict("Pointer move interrupted.")
        }
        return posted
    }

    internal static func makeDragEvent(
        to point: CGPoint,
        button: SkydiveAppEvent.MouseButton,
        flags: CGEventFlags = [],
        eventSourceProvider: () -> CGEventSource? = makePrivateEventSource
    ) -> CGEvent? {
        let (dragType, cgBtn): (CGEventType, CGMouseButton) = {
            switch button {
            case .left: return (.leftMouseDragged, .left)
            case .right: return (.rightMouseDragged, .right)
            case .middle: return (.otherMouseDragged, .center)
            }
        }()
        guard let source = eventSourceProvider(),
              let ev = CGEvent(
                  mouseEventSource: source,
                  mouseType: dragType,
                  mouseCursorPosition: point,
                  mouseButton: cgBtn
              ) else {
            return nil
        }
        tagSyntheticEvent(ev)
        ev.flags = flags
        return ev
    }

    @discardableResult
    public static func postMouseDrag(
        to point: CGPoint,
        button: SkydiveAppEvent.MouseButton,
        flags: CGEventFlags = [],
        postEvents: Bool = true,
        physicalMonitor: PhysicalInputMonitor = .shared,
        pictureTime: CFAbsoluteTime? = nil
    ) throws -> Int {
        var interrupted = false
        if !postEvents {
            try ExecutionPermit.post(commit: false) {
                if physicalMonitor.conflictsWithPointerMove(isDragging: true, pictureTime: pictureTime) {
                    interrupted = true
                }
            }
            if interrupted {
                throw DesktopControlError.userInputConflict("Pointer drag interrupted.")
            }
            return 0
        }
        disableLocalEventsSuppressionIfLive()
        let ev = makeDragEvent(to: point, button: button, flags: flags)
        var posted = 0
        try ExecutionPermit.post(commit: false) {
            if physicalMonitor.conflictsWithPointerMove(isDragging: true, pictureTime: pictureTime) {
                interrupted = true
                return
            }
            physicalMonitor.recordProgrammaticWarp(to: point)
            CGWarpMouseCursorPosition(point)
            if let ev {
                ev.post(tap: .cghidEventTap)
                posted = 1
            }
        }
        if interrupted {
            throw DesktopControlError.userInputConflict("Pointer drag interrupted.")
        }
        return posted
    }

    internal static func makeMouseButtonEvent(
        _ button: SkydiveAppEvent.MouseButton,
        down: Bool,
        at point: CGPoint,
        clickState: Int = 1,
        flags: CGEventFlags = [],
        eventSourceProvider: () -> CGEventSource? = makePrivateEventSource
    ) -> CGEvent? {
        let (eventType, cgBtn): (CGEventType, CGMouseButton) = {
            switch (button, down) {
            case (.left, true): return (.leftMouseDown, .left)
            case (.left, false): return (.leftMouseUp, .left)
            case (.right, true): return (.rightMouseDown, .right)
            case (.right, false): return (.rightMouseUp, .right)
            case (.middle, true): return (.otherMouseDown, .center)
            case (.middle, false): return (.otherMouseUp, .center)
            }
        }()
        guard let source = eventSourceProvider(),
              let ev = CGEvent(
                  mouseEventSource: source,
                  mouseType: eventType,
                  mouseCursorPosition: point,
                  mouseButton: cgBtn
              ) else {
            return nil
        }
        tagSyntheticEvent(ev)
        ev.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
        ev.flags = flags
        return ev
    }

    @discardableResult
    public static func postMouseButton(
        _ button: SkydiveAppEvent.MouseButton,
        down: Bool,
        at point: CGPoint,
        clickState: Int = 1,
        flags: CGEventFlags = [],
        postEvents: Bool = true
    ) throws -> Int {
        let requiresCommit = VoiceCommitRisk.requiresBarrier(mouseButton: button)
        if !postEvents {
            if down { try ExecutionPermit.post(commit: requiresCommit) {} }
            return 0
        }
        guard let ev = makeMouseButtonEvent(button, down: down, at: point, clickState: clickState, flags: flags) else {
            throw DesktopControlError.cannotCreateMouseEvent
        }
        if down { try ExecutionPermit.post(commit: requiresCommit) { ev.post(tap: .cghidEventTap) } }
        else { ev.post(tap: .cghidEventTap) }
        return 1
    }

    internal static func makeScrollEvent(
        dy: Int,
        dx: Int,
        flags: CGEventFlags = [],
        eventSourceProvider: () -> CGEventSource? = makePrivateEventSource
    ) -> CGEvent? {
        let wheelY = Int32(-dy)
        let wheelX = Int32(-dx)
        guard let source = eventSourceProvider(),
              let ev = CGEvent(
                  scrollWheelEvent2Source: source,
                  units: .pixel,
                  wheelCount: 2,
                  wheel1: wheelY,
                  wheel2: wheelX,
                  wheel3: 0
              ) else {
            return nil
        }
        tagSyntheticEvent(ev)
        ev.flags = flags
        return ev
    }

    @discardableResult
    public static func postScroll(dy: Int, dx: Int, flags: CGEventFlags = [], postEvents: Bool = true) -> Int {
        guard postEvents else { return 0 }
        if let ev = makeScrollEvent(dy: dy, dx: dx, flags: flags) {
            ev.post(tap: .cghidEventTap)
            return 1
        }
        return 0
    }

    internal static func makeKeyEvent(
        keyCode: CGKeyCode,
        down: Bool,
        flags: CGEventFlags = [],
        isModifierFlagsChanged: Bool = false,
        eventSourceProvider: () -> CGEventSource? = makePrivateEventSource
    ) -> CGEvent? {
        guard let source = eventSourceProvider(),
              let ev = CGEvent(
                  keyboardEventSource: source,
                  virtualKey: keyCode,
                  keyDown: down
              ) else {
            return nil
        }
        tagSyntheticEvent(ev)
        if isModifierFlagsChanged {
            ev.type = .flagsChanged
        }
        ev.flags = flags
        return ev
    }

    /// Pre-allocates both key-down and key-up events from isolated `.privateState` sources before
    /// posting either one, preventing half-dispatched stuck keys if `up` allocation fails.
    internal static func makeKeyTapEvents(
        keyCode: CGKeyCode,
        downFlags: CGEventFlags = [],
        upFlags: CGEventFlags? = nil,
        isModifierFlagsChanged: Bool = false,
        eventSourceProvider: () -> CGEventSource? = makePrivateEventSource
    ) -> (down: CGEvent, up: CGEvent)? {
        guard let down = makeKeyEvent(
                  keyCode: keyCode,
                  down: true,
                  flags: downFlags,
                  isModifierFlagsChanged: isModifierFlagsChanged,
                  eventSourceProvider: eventSourceProvider
              ),
              let up = makeKeyEvent(
                  keyCode: keyCode,
                  down: false,
                  flags: upFlags ?? downFlags,
                  isModifierFlagsChanged: isModifierFlagsChanged,
                  eventSourceProvider: eventSourceProvider
              ) else {
            return nil
        }
        return (down, up)
    }

    /// Sendable container carrying a pre-allocated `(down, up)` keyboard event pair across
    /// an async hold sleep on `CommandExecutor` without risking key-up allocation failure.
    internal struct PreallocatedKeyTap: @unchecked Sendable {
        let down: CGEvent
        let up: CGEvent
    }

    @discardableResult
    public static func postKey(
        keyCode: CGKeyCode,
        down: Bool,
        flags: CGEventFlags = [],
        isModifierFlagsChanged: Bool = false,
        postEvents: Bool = true
    ) throws -> Int {
        let requiresCommit = VoiceCommitRisk.requiresBarrier(keyCode: keyCode, flags: flags)
        if !postEvents {
            if down { try ExecutionPermit.post(commit: requiresCommit) {} }
            return 0
        }
        guard let ev = makeKeyEvent(
            keyCode: keyCode,
            down: down,
            flags: flags,
            isModifierFlagsChanged: isModifierFlagsChanged
        ) else {
            throw DesktopControlError.cannotCreateKeyboardEvent
        }
        if down {
            try ExecutionPermit.post(commit: requiresCommit) {
                ev.post(tap: .cghidEventTap)
            }
        } else {
            ev.post(tap: .cghidEventTap)
        }
        return 1
    }

    /// Atomically pre-allocates BOTH `down` and `up` keyboard events before posting either one.
    /// If either event fails to allocate, throws `DesktopControlError.cannotCreateKeyboardEvent`
    /// with 0 events posted. Returns the exact count of real CGEvents posted (`2` when live, `0` when dry-run).
    @discardableResult
    public static func postKeyTap(
        keyCode: CGKeyCode,
        flags: CGEventFlags = [],
        upFlags: CGEventFlags? = nil,
        isModifierFlagsChanged: Bool = false,
        holdUs: UInt32 = 0,
        postEvents: Bool = true
    ) throws -> Int {
        try postKeyTap(
            keyCode: keyCode,
            flags: flags,
            upFlags: upFlags,
            isModifierFlagsChanged: isModifierFlagsChanged,
            holdUs: holdUs,
            postEvents: postEvents,
            eventSourceProvider: makePrivateEventSource,
            eventFactory: nil,
            postEvent: { $0.post(tap: .cghidEventTap) },
            sleepUs: { usleep($0) }
        )
    }

    @discardableResult
    internal static func postKeyTap(
        keyCode: CGKeyCode,
        flags: CGEventFlags = [],
        upFlags: CGEventFlags? = nil,
        isModifierFlagsChanged: Bool = false,
        holdUs: UInt32 = 0,
        postEvents: Bool = true,
        eventSourceProvider: () -> CGEventSource?,
        eventFactory: ((CGKeyCode, Bool, CGEventFlags, Bool, () -> CGEventSource?) -> CGEvent?)? = nil,
        postEvent: (CGEvent) -> Void,
        sleepUs: (UInt32) -> Void = { usleep($0) }
    ) throws -> Int {
        let requiresCommit = VoiceCommitRisk.requiresBarrier(keyCode: keyCode, flags: flags)
        if !postEvents {
            try ExecutionPermit.post(commit: requiresCommit) {}
            return 0
        }
        let down: CGEvent?
        let up: CGEvent?
        if let eventFactory {
            down = eventFactory(keyCode, true, flags, isModifierFlagsChanged, eventSourceProvider)
            up = eventFactory(keyCode, false, upFlags ?? flags, isModifierFlagsChanged, eventSourceProvider)
        } else if let pair = makeKeyTapEvents(
            keyCode: keyCode,
            downFlags: flags,
            upFlags: upFlags,
            isModifierFlagsChanged: isModifierFlagsChanged,
            eventSourceProvider: eventSourceProvider
        ) {
            down = pair.down
            up = pair.up
        } else {
            down = nil
            up = nil
        }
        guard let down, let up else {
            throw DesktopControlError.cannotCreateKeyboardEvent
        }
        try ExecutionPermit.post(commit: requiresCommit) {
            postEvent(down)
        }
        if holdUs > 0 {
            sleepUs(holdUs)
        }
        // Never gate key-up on ExecutionPermit: cancellation must always release a posted down event.
        postEvent(up)
        return 2
    }

    internal static func makeUnicodeChunkEvents(
        _ units: [UniChar],
        eventSourceProvider: () -> CGEventSource? = makePrivateEventSource
    ) -> (down: CGEvent, up: CGEvent)? {
        guard !units.isEmpty,
              let downSource = eventSourceProvider(),
              let upSource = eventSourceProvider(),
              let down = CGEvent(keyboardEventSource: downSource, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: upSource, virtualKey: 0, keyDown: false) else {
            return nil
        }
        tagSyntheticEvent(down)
        tagSyntheticEvent(up)
        down.flags = []
        up.flags = []
        down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        return (down, up)
    }

    // MARK: - Dock Application Item Direct `AXPress` (Zero Magnification Drift)

    internal enum DockAXCandidateMatch: Equatable, Sendable {
        case hit
        case parent
        case none
    }

    internal static let liveDockAXTimeoutSeconds: Float = 0.05
    internal static let liveDockAXPressTimeoutSeconds: Float = 0.40

    internal static func classifyDockAXPressError(_ error: AXError) -> DesktopInput.DockAXPressOutcome {
        switch error {
        case .success:
            return .pressed
        case .cannotComplete:
            return .pressTimedOut
        default:
            return .notEligibleOrNoPress
        }
    }

    internal static func extractDockItemTargetIdentity(from element: AXUIElement) -> DesktopInput.DockAppIdentity {
        var urlRaw: CFTypeRef?
        var appURL: URL?
        if AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &urlRaw) == .success {
            if let url = urlRaw as? URL {
                appURL = url
            } else if let str = urlRaw as? String, let url = URL(string: str) {
                appURL = url
            }
        }
        let bundleID = appURL.flatMap { Bundle(url: $0)?.bundleIdentifier }
        var titleRaw: CFTypeRef?
        var title: String?
        if AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleRaw) == .success {
            title = titleRaw as? String
        }
        return DesktopInput.DockAppIdentity(
            bundleID: bundleID,
            bundleURL: appURL,
            localizedName: title
        )
    }

    internal static func didTargetAppActivateOrLaunch(
        targetApp: DesktopInput.DockAppIdentity,
        pre: DesktopInput.DockWorkspaceSnapshot?,
        post: DesktopInput.DockWorkspaceSnapshot
    ) -> Bool {
        guard !targetApp.isEmpty else { return false }

        let postFrontmostMatches = post.frontmost.map { targetApp.matches($0) } ?? false
        let preFrontmostMatches = pre?.frontmost.map { targetApp.matches($0) } ?? false
        if postFrontmostMatches && !preFrontmostMatches {
            return true
        }

        let postMatchingRunning = post.running.filter { targetApp.matches($0) }
        guard !postMatchingRunning.isEmpty, let pre else {
            return false
        }
        let preMatchingRunning = pre.running.filter { targetApp.matches($0) }
        if preMatchingRunning.isEmpty {
            return true
        }
        let prePIDs = Set(preMatchingRunning.compactMap(\.pid))
        let postPIDs = Set(postMatchingRunning.compactMap(\.pid))
        return !postPIDs.isEmpty && !postPIDs.subtracting(prePIDs).isEmpty
    }

    /// Classifies an `AXPress` result on a verified `AXApplicationDockItem`, verifying `.cannotComplete`
    /// timeouts against `NSWorkspace` activation/launch state so a slow Dock launch animation that
    /// actually succeeded resolves cleanly to `.pressed` while genuine timeouts stay `.pressTimedOut`.
    internal static func classifyDockAXPressResult(
        _ error: AXError,
        targetApp: DesktopInput.DockAppIdentity?,
        prePressSnapshot: DesktopInput.DockWorkspaceSnapshot?,
        postPressSnapshotProvider: () -> DesktopInput.DockWorkspaceSnapshot
    ) -> DesktopInput.DockAXPressOutcome {
        switch error {
        case .success:
            return .pressed
        case .cannotComplete:
            guard let targetApp, !targetApp.isEmpty else {
                return .pressTimedOut
            }
            let postSnapshot = postPressSnapshotProvider()
            return didTargetAppActivateOrLaunch(targetApp: targetApp, pre: prePressSnapshot, post: postSnapshot)
                ? .pressed
                : .pressTimedOut
        default:
            return .notEligibleOrNoPress
        }
    }

    internal static func isVerifiedApplicationDockItem(
        _ element: (any UIElementProtocol)?,
        ownerBundleID: String?,
        at screenPoint: CGPoint
    ) -> Bool {
        guard ownerBundleID == "com.apple.dock",
              let element,
              element.role == kAXDockItemRole,
              element.subrole == kAXApplicationDockItemSubrole,
              let frame = element.frame,
              frame.contains(screenPoint) else {
            return false
        }
        return true
    }

    internal static func resolveApplicationDockItemCandidate(
        hit: (any UIElementProtocol)?,
        parent: (any UIElementProtocol)?,
        ownerBundleID: String?,
        at screenPoint: CGPoint
    ) -> DockAXCandidateMatch {
        if isVerifiedApplicationDockItem(hit, ownerBundleID: ownerBundleID, at: screenPoint) {
            return .hit
        }
        if isVerifiedApplicationDockItem(parent, ownerBundleID: ownerBundleID, at: screenPoint) {
            return .parent
        }
        return .none
    }

    internal static func shouldProbeLiveDockAX(topmostOwnerBundleID: String?) -> Bool {
        guard let topmostOwnerBundleID, !topmostOwnerBundleID.isEmpty else {
            return true
        }
        return topmostOwnerBundleID == "com.apple.dock"
    }

    /// Probes the live macOS Accessibility tree at `screenPoint` (bounded by a 50ms probe timeout)
    /// and returns an `AXPress` action closure (using a 400ms press timeout + `NSWorkspace`
    /// activation/launch verification on `.cannotComplete`) if the hit element or its immediate
    /// parent is a verified `com.apple.dock` `AXApplicationDockItem` containing `screenPoint`.
    /// Intended for off-main execution inside `VirtualInput.performOffMain`.
    internal static func resolveLiveApplicationDockItemPress(
        at screenPoint: CGPoint,
        probeTimeout: Float = liveDockAXTimeoutSeconds,
        pressTimeout: Float = liveDockAXPressTimeoutSeconds,
        workspaceSnapshotProvider: @escaping @Sendable () -> DesktopInput.DockWorkspaceSnapshot = {
            DesktopInput.DockWorkspaceSnapshot.live()
        }
    ) -> (@Sendable () -> DesktopInput.DockAXPressOutcome)? {
        guard !SystemCursorVisibilityGuard.isXCTestEnvironment else { return nil }
        guard AXIsProcessTrusted() else { return nil }
        // Fast-skip AX IPC for ordinary clicks inside non-Dock app windows (avoids 5–50ms
        // Electron/browser AX stalls when the topmost window is clearly not com.apple.dock).
        if let topmostPID = ActionSafetyPolicy.topmostWindowOwnerPID(at: screenPoint),
           let topmostBundleID = NSRunningApplication(processIdentifier: topmostPID)?.bundleIdentifier,
           !shouldProbeLiveDockAX(topmostOwnerBundleID: topmostBundleID) {
            return nil
        }
        let hitElement = SecureInputFocus.withSystemWideAXElement(timeout: probeTimeout) { root -> AXUIElement? in
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(root, Float(screenPoint.x), Float(screenPoint.y), &hit) == .success else {
                return nil
            }
            return hit
        }
        guard let hitElement else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(hitElement, &pid) == .success, pid > 0,
              let ownerBundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
              ownerBundleID == "com.apple.dock" else {
            return nil
        }

        AXUIElementSetMessagingTimeout(hitElement, probeTimeout)
        let liveHit = LiveAXUIElement(hitElement, maxChildren: 0)
        let dockElement: LiveAXUIElement
        if resolveApplicationDockItemCandidate(hit: liveHit, parent: nil, ownerBundleID: ownerBundleID, at: screenPoint) == .hit {
            dockElement = liveHit
        } else {
            var parentRaw: CFTypeRef?
            guard AXUIElementCopyAttributeValue(hitElement, kAXParentAttribute as CFString, &parentRaw) == .success,
                  let parentRef = parentRaw,
                  CFGetTypeID(parentRef) == AXUIElementGetTypeID() else {
                return nil
            }
            let parentElement = parentRef as! AXUIElement
            var parentPID: pid_t = 0
            guard AXUIElementGetPid(parentElement, &parentPID) == .success, parentPID == pid else {
                return nil
            }
            AXUIElementSetMessagingTimeout(parentElement, probeTimeout)
            let liveParent = LiveAXUIElement(parentElement, maxChildren: 0)
            guard resolveApplicationDockItemCandidate(hit: liveHit, parent: liveParent, ownerBundleID: ownerBundleID, at: screenPoint) == .parent else {
                return nil
            }
            dockElement = liveParent
        }

        // Capture target identity upfront while Dock responds to hit-test so a `.cannotComplete`
        // timeout can verify activation/launch strictly via `NSWorkspace` without re-querying Dock AX.
        let targetIdentity = extractDockItemTargetIdentity(from: dockElement.element)

        return {
            let preSnapshot = workspaceSnapshotProvider()
            AXUIElementSetMessagingTimeout(dockElement.element, pressTimeout)
            let status = AXUIElementPerformAction(dockElement.element, kAXPressAction as CFString)
            return classifyDockAXPressResult(
                status,
                targetApp: targetIdentity,
                prePressSnapshot: preSnapshot,
                postPressSnapshotProvider: workspaceSnapshotProvider
            )
        }
    }

    @discardableResult
    public static func postUnicodeChunk(_ units: [UniChar], interChunkDelayUs: UInt32, postEvents: Bool = true) throws -> Int {
        guard !units.isEmpty else { return 0 }
        if !postEvents {
            try ExecutionPermit.post(commit: false) {}
            return 0
        }
        guard let (down, up) = makeUnicodeChunkEvents(units) else {
            throw DesktopControlError.cannotCreateKeyboardEvent
        }
        try ExecutionPermit.post(commit: false) { down.post(tap: .cghidEventTap) }
        usleep(4_000)
        up.post(tap: .cghidEventTap)
        if interChunkDelayUs > 0 {
            usleep(interChunkDelayUs)
        }
        return 2
    }

    // MARK: - CoreDock `show_desktop` Fast Path + AppKit Fallback

    private typealias CoreDockSendNotificationFn = @convention(c) (CFString, UnsafeMutableRawPointer?) -> Void

    private static let resolvedCoreDockSendNotification: CoreDockSendNotificationFn? = {
        guard let handle = dlopen(
            "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices",
            RTLD_LAZY
        ) else { return nil }
        guard let sym = dlsym(handle, "CoreDockSendNotification") else { return nil }
        return unsafeBitCast(sym, to: CoreDockSendNotificationFn.self)
    }()

    public static let showDesktopDockNotification = "com.apple.showdesktop.awake"

    internal final class ShowDesktopHooks: @unchecked Sendable {
        static let shared = ShowDesktopHooks()
        private let lock = NSLock()
        private var _spiOverride: ((String) -> Bool)?
        private var _fallbackOverride: (() -> (activatedFinder: Bool, hiddenCount: Int))?

        var spiOverride: ((String) -> Bool)? {
            get { lock.withLock { _spiOverride } }
            set { lock.withLock { _spiOverride = newValue } }
        }

        var fallbackOverride: (() -> (activatedFinder: Bool, hiddenCount: Int))? {
            get { lock.withLock { _fallbackOverride } }
            set { lock.withLock { _fallbackOverride = newValue } }
        }
    }

    public static func triggerShowDesktop() -> String {
        if let override = ShowDesktopHooks.shared.spiOverride, override(showDesktopDockNotification) {
            return "Executed show_desktop via CoreDockSendNotification (\(showDesktopDockNotification))"
        }
        if ShowDesktopHooks.shared.spiOverride == nil, let fn = resolvedCoreDockSendNotification {
            runOnMainSync {
                fn(showDesktopDockNotification as CFString, nil)
            }
            return "Executed show_desktop via CoreDockSendNotification (\(showDesktopDockNotification))"
        }
        if let fb = ShowDesktopHooks.shared.fallbackOverride {
            let res = fb()
            return "Showed desktop via AppKit fallback (finder_activated=\(res.activatedFinder), hidden=\(res.hiddenCount))"
        }
        let res: (Bool, Int) = runOnMainSync {
            let running = NSWorkspace.shared.runningApplications
            var activatedFinder = false
            if let finder = running.first(where: {
                !$0.isTerminated && $0.bundleIdentifier?.lowercased() == "com.apple.finder"
            }) {
                finder.unhide()
                activatedFinder = finder.activate(options: [])
            }
            var hiddenCount = 0
            for app in running where !app.isTerminated && app.activationPolicy == .regular && !app.isHidden {
                let bid = app.bundleIdentifier?.lowercased() ?? ""
                if bid == "com.apple.finder" { continue }
                if ExternalAppTracker.shared.isSelfApp(pid: app.processIdentifier, bundleID: bid, name: app.localizedName) {
                    continue
                }
                if app.hide() { hiddenCount += 1 }
            }
            return (activatedFinder, hiddenCount)
        }
        return "Showed desktop via AppKit fallback (finder_activated=\(res.0), hidden=\(res.1))"
    }
}
