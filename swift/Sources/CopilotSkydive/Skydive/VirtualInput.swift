import AppKit
import CoreGraphics
import Darwin
import Foundation

/// Low-level virtual input event posting layer (`CGEvent`, `CGWarpMouseCursorPosition`, `CoreDockSendNotification`)
/// aligned with original Skydive (`VirtualInput`), supporting headless unit-test injection.
public enum VirtualInput {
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
        await withCheckedContinuation { cont in
            inputQueue.async {
                cont.resume(returning: work())
            }
        }
    }

    public static func currentCursor() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    public static func warpAndMoveCursor(to point: CGPoint, flags: CGEventFlags = [], postEvents: Bool = true) {
        guard postEvents else { return }
        CGWarpMouseCursorPosition(point)
        if let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            if !flags.isEmpty { move.flags = flags }
            move.post(tap: .cghidEventTap)
        }
    }

    public static func postMouseDrag(
        to point: CGPoint,
        button: SkydiveAppEvent.MouseButton,
        flags: CGEventFlags = [],
        postEvents: Bool = true
    ) {
        guard postEvents else { return }
        let (dragType, cgBtn): (CGEventType, CGMouseButton) = {
            switch button {
            case .left: return (.leftMouseDragged, .left)
            case .right: return (.rightMouseDragged, .right)
            case .middle: return (.otherMouseDragged, .center)
            }
        }()
        CGWarpMouseCursorPosition(point)
        if let ev = CGEvent(mouseEventSource: nil, mouseType: dragType, mouseCursorPosition: point, mouseButton: cgBtn) {
            if !flags.isEmpty { ev.flags = flags }
            ev.post(tap: .cghidEventTap)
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
        guard postEvents else { return }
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
        ev.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
        if !flags.isEmpty { ev.flags = flags }
        ev.post(tap: .cghidEventTap)
    }

    public static func postScroll(dy: Int, dx: Int, postEvents: Bool = true) {
        guard postEvents else { return }
        let wheelY = Int32(-dy)
        let wheelX = Int32(-dx)
        if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: wheelY, wheel2: wheelX, wheel3: 0) {
            ev.post(tap: .cghidEventTap)
        }
    }

    public static func postKey(
        keyCode: CGKeyCode,
        down: Bool,
        flags: CGEventFlags = [],
        isModifierFlagsChanged: Bool = false,
        postEvents: Bool = true
    ) throws {
        guard postEvents else { return }
        let source = CGEventSource(stateID: .hidSystemState)
        guard let ev = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down) else {
            throw DesktopControlError.cannotCreateKeyboardEvent
        }
        if isModifierFlagsChanged {
            ev.type = .flagsChanged
        }
        ev.flags = flags
        ev.post(tap: .cghidEventTap)
    }

    public static func postUnicodeChunk(_ units: [UniChar], interChunkDelayUs: UInt32, postEvents: Bool = true) throws {
        guard !units.isEmpty else { return }
        guard postEvents else { return }
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else {
            throw DesktopControlError.cannotCreateKeyboardEvent
        }
        down.flags = []
        up.flags = []
        down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        down.post(tap: .cghidEventTap)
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
