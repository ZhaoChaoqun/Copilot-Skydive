import AppKit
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

    public static func warpAndMoveCursor(
        to point: CGPoint,
        flags: CGEventFlags = [],
        postEvents: Bool = true,
        physicalMonitor: PhysicalInputMonitor = .shared,
        pictureTime: CFAbsoluteTime? = nil
    ) throws {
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
            return
        }
        disableLocalEventsSuppressionIfLive()
        let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)
        if let move {
            tagSyntheticEvent(move)
            if !flags.isEmpty { move.flags = flags }
        }
        try ExecutionPermit.post(commit: false) {
            if physicalMonitor.conflictsWithPointerMove(isDragging: false, pictureTime: pictureTime) {
                interrupted = true
                return
            }
            physicalMonitor.recordProgrammaticWarp(to: point)
            CGWarpMouseCursorPosition(point)
            move?.post(tap: .cghidEventTap)
        }
        if interrupted {
            throw DesktopControlError.userInputConflict("Pointer move interrupted.")
        }
    }

    public static func postMouseDrag(
        to point: CGPoint,
        button: SkydiveAppEvent.MouseButton,
        flags: CGEventFlags = [],
        postEvents: Bool = true,
        physicalMonitor: PhysicalInputMonitor = .shared,
        pictureTime: CFAbsoluteTime? = nil
    ) throws {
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
            return
        }
        let (dragType, cgBtn): (CGEventType, CGMouseButton) = {
            switch button {
            case .left: return (.leftMouseDragged, .left)
            case .right: return (.rightMouseDragged, .right)
            case .middle: return (.otherMouseDragged, .center)
            }
        }()
        disableLocalEventsSuppressionIfLive()
        let ev = CGEvent(mouseEventSource: nil, mouseType: dragType, mouseCursorPosition: point, mouseButton: cgBtn)
        if let ev {
            tagSyntheticEvent(ev)
            if !flags.isEmpty { ev.flags = flags }
        }
        try ExecutionPermit.post(commit: false) {
            if physicalMonitor.conflictsWithPointerMove(isDragging: true, pictureTime: pictureTime) {
                interrupted = true
                return
            }
            physicalMonitor.recordProgrammaticWarp(to: point)
            CGWarpMouseCursorPosition(point)
            ev?.post(tap: .cghidEventTap)
        }
        if interrupted {
            throw DesktopControlError.userInputConflict("Pointer drag interrupted.")
        }
    }

    public static func postMouseButton(
        _ button: SkydiveAppEvent.MouseButton,
        down: Bool,
        at point: CGPoint,
        clickState: Int = 1,
        flags: CGEventFlags = [],
        postEvents: Bool = true
    ) throws {
        let requiresCommit = VoiceCommitRisk.requiresBarrier(mouseButton: button)
        if !postEvents {
            if down { try ExecutionPermit.post(commit: requiresCommit) {} }
            return
        }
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
        guard let ev = CGEvent(mouseEventSource: nil, mouseType: eventType, mouseCursorPosition: point, mouseButton: cgBtn) else {
            throw DesktopControlError.cannotCreateMouseEvent
        }
        tagSyntheticEvent(ev)
        ev.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
        if !flags.isEmpty { ev.flags = flags }
        if down { try ExecutionPermit.post(commit: requiresCommit) { ev.post(tap: .cghidEventTap) } }
        else { ev.post(tap: .cghidEventTap) }
    }

    internal static func makeScrollEvent(dy: Int, dx: Int) -> CGEvent? {
        let wheelY = Int32(-dy)
        let wheelX = Int32(-dx)
        guard let ev = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: wheelY,
            wheel2: wheelX,
            wheel3: 0
        ) else {
            return nil
        }
        tagSyntheticEvent(ev)
        return ev
    }

    public static func postScroll(dy: Int, dx: Int, postEvents: Bool = true) {
        guard postEvents else { return }
        if let ev = makeScrollEvent(dy: dy, dx: dx) {
            ev.post(tap: .cghidEventTap)
        }
    }

    internal static func makeKeyEvent(
        keyCode: CGKeyCode,
        down: Bool,
        flags: CGEventFlags = [],
        isModifierFlagsChanged: Bool = false
    ) -> CGEvent? {
        // Use an isolated `.privateState` event source so synthetic modifier flags (e.g. `press cmd+m`)
        // never contaminate global `.hidSystemState` or `.combinedSessionState` hardware hold state.
        let source = CGEventSource(stateID: .privateState)
        guard let ev = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down) else {
            return nil
        }
        tagSyntheticEvent(ev)
        if isModifierFlagsChanged {
            ev.type = .flagsChanged
        }
        ev.flags = flags
        return ev
    }

    public static func postKey(
        keyCode: CGKeyCode,
        down: Bool,
        flags: CGEventFlags = [],
        isModifierFlagsChanged: Bool = false,
        postEvents: Bool = true
    ) throws {
        let requiresCommit = VoiceCommitRisk.requiresBarrier(keyCode: keyCode, flags: flags)
        if !postEvents {
            if down { try ExecutionPermit.post(commit: requiresCommit) {} }
            return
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
    }

    internal static func makeUnicodeChunkEvents(_ units: [UniChar]) -> (down: CGEvent, up: CGEvent)? {
        guard !units.isEmpty,
              let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else {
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

    public static func postUnicodeChunk(_ units: [UniChar], interChunkDelayUs: UInt32, postEvents: Bool = true) throws {
        guard !units.isEmpty else { return }
        if !postEvents {
            try ExecutionPermit.post(commit: false) {}
            return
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
