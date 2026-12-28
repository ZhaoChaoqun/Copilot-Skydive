import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

public extension VoiceHotkeySpec {
    var cgEventModifierFlags: CGEventFlags {
        var flags: CGEventFlags = []
        if (carbonModifiers & UInt32(cmdKey)) != 0 { flags.insert(.maskCommand) }
        if (carbonModifiers & UInt32(optionKey)) != 0 { flags.insert(.maskAlternate) }
        if (carbonModifiers & UInt32(shiftKey)) != 0 { flags.insert(.maskShift) }
        if (carbonModifiers & UInt32(controlKey)) != 0 { flags.insert(.maskControl) }
        return flags
    }
}

/// Pure, allocation-free matcher for `CGEvent` keyboard events against registered global hotkey bindings.
public struct GlobalHotKeyMatcher: Equatable, Sendable {
    public struct Binding: Equatable, Sendable {
        public let id: UInt32
        public let keyCode: UInt32
        public let modifiers: CGEventFlags
        public let label: String

        public init(id: UInt32, keyCode: UInt32, modifiers: CGEventFlags, label: String) {
            self.id = id
            self.keyCode = keyCode
            self.modifiers = modifiers.intersection(GlobalHotKeyMatcher.relevantModifiers)
            self.label = label
        }

        public var carbonModifiers: UInt32 {
            var carbon: UInt32 = 0
            if modifiers.contains(.maskCommand) { carbon |= UInt32(cmdKey) }
            if modifiers.contains(.maskAlternate) { carbon |= UInt32(optionKey) }
            if modifiers.contains(.maskShift) { carbon |= UInt32(shiftKey) }
            if modifiers.contains(.maskControl) { carbon |= UInt32(controlKey) }
            return carbon
        }
    }

    public enum MatchResult: Equatable, Sendable {
        case passThrough
        case triggerAndSwallow(Binding)
        case swallowOnly
    }

    public static let relevantModifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskShift, .maskControl]
    public let bindings: [Binding]

    public init(bindings: [Binding]) { self.bindings = bindings }

    public func match(keyCode: UInt32, flags: CGEventFlags, isAutoRepeat: Bool) -> MatchResult {
        let normalized = flags.intersection(Self.relevantModifiers)
        for binding in bindings where binding.keyCode == keyCode && binding.modifiers == normalized {
            return isAutoRepeat ? .swallowOnly : .triggerAndSwallow(binding)
        }
        return .passThrough
    }
}

/// Suppresses duplicate hotkey triggers for the same binding within `window` seconds (default 150ms).
public final class GlobalHotKeyDeduplicator: @unchecked Sendable {
    public static let defaultWindow: TimeInterval = 0.150
    private let window: TimeInterval
    private let clock: @Sendable () -> TimeInterval
    private let lock = NSLock()
    private var lastTriggeredAt: [UInt32: TimeInterval] = [:]

    public init(
        window: TimeInterval = defaultWindow,
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.window = max(0.0, window)
        self.clock = clock
    }

    public func shouldTrigger(id: UInt32) -> Bool {
        lock.withLock {
            let now = clock()
            if let prev = lastTriggeredAt[id], now >= prev, (now - prev + 1e-9) < window {
                return false
            }
            lastTriggeredAt[id] = now
            return true
        }
    }

    public func reset() { lock.withLock { lastTriggeredAt.removeAll() } }
}

/// Lean global hotkey manager (`CGEventTap` primary + Carbon fallback + wake rebuild) for `⌃⌥Space` and `⌥K`.
public final class GlobalHotKeyManager: @unchecked Sendable {
    public enum TriggerSource: String, Equatable, Sendable {
        case cgEventTap = "cg_event_tap"
        case carbon = "carbon"
    }

    public let matcher: GlobalHotKeyMatcher
    public let hotKeySignature: OSType

    private let deduplicator: GlobalHotKeyDeduplicator
    private let onPassThroughKeyDown: (@MainActor (_ keyCode: CGKeyCode, _ flags: CGEventFlags, _ isAutoRepeat: Bool, _ isSynthetic: Bool, _ timestamp: CFAbsoluteTime) -> Void)?
    private let onTrigger: @MainActor (UInt32) -> Void
    private let lock = NSLock()
    private var keyDownInterceptor: (@Sendable (_ keyCode: CGKeyCode, _ flags: CGEventFlags, _ isAutoRepeat: Bool, _ isSynthetic: Bool) -> Bool)?
    private var keyUpInterceptor: (@Sendable (_ keyCode: CGKeyCode, _ isSynthetic: Bool) -> Bool)?
    private var isActive = false
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var eventHandlerRef: EventHandlerRef?
    private var carbonHotKeyRefs: [EventHotKeyRef] = []
    private var wakeObserver: NSObjectProtocol?

    public var bindings: [GlobalHotKeyMatcher.Binding] { matcher.bindings }
    public var isCGEventTapActive: Bool {
        lock.withLock { eventTap.map { CFMachPortIsValid($0) && CGEvent.tapIsEnabled(tap: $0) } ?? false }
    }
    public var carbonRegisteredCount: Int { lock.withLock { carbonHotKeyRefs.count } }

    public init(
        bindings: [GlobalHotKeyMatcher.Binding],
        hotKeySignature: OSType = 0x534B5944,
        deduplicator: GlobalHotKeyDeduplicator = GlobalHotKeyDeduplicator(),
        keyDownInterceptor: (@Sendable (_ keyCode: CGKeyCode, _ flags: CGEventFlags, _ isAutoRepeat: Bool, _ isSynthetic: Bool) -> Bool)? = nil,
        keyUpInterceptor: (@Sendable (_ keyCode: CGKeyCode, _ isSynthetic: Bool) -> Bool)? = nil,
        onPassThroughKeyDown: (@MainActor (_ keyCode: CGKeyCode, _ flags: CGEventFlags, _ isAutoRepeat: Bool, _ isSynthetic: Bool, _ timestamp: CFAbsoluteTime) -> Void)? = nil,
        onTrigger: @escaping @MainActor (UInt32) -> Void
    ) {
        self.matcher = GlobalHotKeyMatcher(bindings: bindings)
        self.hotKeySignature = hotKeySignature
        self.deduplicator = deduplicator
        self.keyDownInterceptor = keyDownInterceptor
        self.keyUpInterceptor = keyUpInterceptor
        self.onPassThroughKeyDown = onPassThroughKeyDown
        self.onTrigger = onTrigger
    }

    /// Sets or clears a synchronous keyDown interceptor evaluated before passthrough / Double-Escape.
    public func setKeyDownInterceptor(
        _ interceptor: (@Sendable (_ keyCode: CGKeyCode, _ flags: CGEventFlags, _ isAutoRepeat: Bool, _ isSynthetic: Bool) -> Bool)?
    ) {
        lock.withLock { keyDownInterceptor = interceptor }
    }

    deinit { stop() }

    public func start() {
        let alreadyActive = lock.withLock { () -> Bool in
            if isActive { return true }
            isActive = true
            return false
        }
        if alreadyActive {
            refreshTapIfNeeded()
            return
        }
        installWakeObserver()
        _ = installCGEventTap()
        installCarbonFallback()
    }

    public func refreshTapIfNeeded() {
        let (active, existing) = lock.withLock { (isActive, eventTap) }
        guard active, !IsSecureEventInputEnabled() else { return }
        if let existing {
            if CFMachPortIsValid(existing) {
                if !CGEvent.tapIsEnabled(tap: existing) { CGEvent.tapEnable(tap: existing, enable: true) }
                return
            }
            tearDownCGEventTap()
        }
        _ = installCGEventTap()
    }

    public func stop() {
        let (wasActive, tap, source, handler, refs, wake) = lock.withLock { () -> (Bool, CFMachPort?, CFRunLoopSource?, EventHandlerRef?, [EventHotKeyRef], NSObjectProtocol?) in
            let state = (isActive, eventTap, runLoopSource, eventHandlerRef, carbonHotKeyRefs, wakeObserver)
            isActive = false
            eventTap = nil
            runLoopSource = nil
            eventHandlerRef = nil
            carbonHotKeyRefs.removeAll()
            wakeObserver = nil
            return state
        }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        for ref in refs { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
        if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
        if wasActive { deduplicator.reset() }
    }

    @discardableResult
    private func installCGEventTap() -> Bool {
        guard lock.withLock({ isActive && eventTap == nil }) else { return isCGEventTapActive }
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let mgr = Unmanaged<GlobalHotKeyManager>.fromOpaque(userInfo).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                DispatchQueue.main.async { [weak mgr] in mgr?.refreshTapIfNeeded() }
                return Unmanaged.passUnretained(event)
            }
            if type == .keyUp {
                guard let code = UInt32(exactly: event.getIntegerValueField(.keyboardEventKeycode)) else {
                    return Unmanaged.passUnretained(event)
                }
                let isSynthetic = event.getIntegerValueField(.eventSourceUserData) == VirtualInput.syntheticEventUserData
                let (active, upInterceptor) = mgr.lock.withLock { (mgr.isActive, mgr.keyUpInterceptor) }
                if active, let upInterceptor, upInterceptor(CGKeyCode(code), isSynthetic) {
                    return nil
                }
                return Unmanaged.passUnretained(event)
            }
            guard type == .keyDown,
                  let code = UInt32(exactly: event.getIntegerValueField(.keyboardEventKeycode)) else {
                return Unmanaged.passUnretained(event)
            }
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            switch mgr.matcher.match(keyCode: code, flags: event.flags, isAutoRepeat: isRepeat) {
            case .passThrough:
                let isSynthetic = event.getIntegerValueField(.eventSourceUserData) == VirtualInput.syntheticEventUserData
                let (active, interceptor) = mgr.lock.withLock { (mgr.isActive, mgr.keyDownInterceptor) }
                if active, let interceptor, interceptor(CGKeyCode(code), event.flags, isRepeat, isSynthetic) {
                    return nil
                }
                if !isRepeat, mgr.onPassThroughKeyDown != nil, active {
                    let keyCode = CGKeyCode(code)
                    let flags = event.flags
                    let now = CFAbsoluteTimeGetCurrent()
                    DispatchQueue.main.async { [weak mgr] in
                        mgr?.deliverPassThroughKeyDown(
                            keyCode: keyCode,
                            flags: flags,
                            isAutoRepeat: isRepeat,
                            isSynthetic: isSynthetic,
                            timestamp: now
                        )
                    }
                }
                return Unmanaged.passUnretained(event)
            case .swallowOnly:
                return mgr.lock.withLock { mgr.isActive } ? nil : Unmanaged.passUnretained(event)
            case .triggerAndSwallow(let binding):
                guard mgr.lock.withLock({ mgr.isActive }) else { return Unmanaged.passUnretained(event) }
                DispatchQueue.main.async { [weak mgr] in
                    mgr?.deliverTrigger(id: binding.id, source: .cgEventTap)
                }
                return nil
            }
        }
        let eventsMask: CGEventMask = (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.keyUp.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventsMask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            return false
        }
        let stored = lock.withLock { () -> Bool in
            guard isActive, eventTap == nil else { return false }
            eventTap = tap
            runLoopSource = source
            return true
        }
        guard stored else {
            CFMachPortInvalidate(tap)
            return false
        }
        let mainRL = CFRunLoopGetMain()
        CFRunLoopAddSource(mainRL, source, .commonModes)
        CFRunLoopWakeUp(mainRL)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    private func tearDownCGEventTap() {
        let (tap, source) = lock.withLock { () -> (CFMachPort?, CFRunLoopSource?) in
            let pair = (eventTap, runLoopSource)
            eventTap = nil
            runLoopSource = nil
            return pair
        }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
    }

    private func installCarbonFallback() {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let callback: EventHandlerUPP = { _, eventRef, userData -> OSStatus in
            guard let eventRef, let userData else { return OSStatus(eventNotHandledErr) }
            var hkID = EventHotKeyID()
            let status = GetEventParameter(
                eventRef, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &hkID
            )
            guard status == noErr else { return status }
            let mgr = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
            guard hkID.signature == mgr.hotKeySignature else { return OSStatus(eventNotHandledErr) }
            let firedID = hkID.id
            DispatchQueue.main.async { [weak mgr] in mgr?.deliverTrigger(id: firedID, source: .carbon) }
            return noErr
        }
        let target = GetEventDispatcherTarget()
        var handler: EventHandlerRef?
        guard InstallEventHandler(target, callback, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &handler) == noErr,
              let handler else { return }
        var refs: [EventHotKeyRef] = []
        for binding in matcher.bindings {
            var ref: EventHotKeyRef?
            let hkID = EventHotKeyID(signature: hotKeySignature, id: binding.id)
            if RegisterEventHotKey(binding.keyCode, binding.carbonModifiers, hkID, target, 0, &ref) == noErr, let ref {
                refs.append(ref)
            }
        }
        let stored = lock.withLock { () -> Bool in
            guard isActive else { return false }
            eventHandlerRef = handler
            carbonHotKeyRefs = refs
            return true
        }
        if !stored {
            for ref in refs { UnregisterEventHotKey(ref) }
            RemoveEventHandler(handler)
        }
    }

    private func installWakeObserver() {
        let obs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.lock.withLock({ self.isActive }), !IsSecureEventInputEnabled() else { return }
            self.tearDownCGEventTap()
            _ = self.installCGEventTap()
        }
        lock.withLock { wakeObserver = obs }
    }

    internal func deliverTrigger(id: UInt32, source: TriggerSource) {
        _ = source
        guard lock.withLock({ isActive }), deduplicator.shouldTrigger(id: id) else { return }
        MainActor.assumeIsolated { onTrigger(id) }
    }

    internal func deliverPassThroughKeyDown(
        keyCode: CGKeyCode,
        flags: CGEventFlags,
        isAutoRepeat: Bool,
        isSynthetic: Bool,
        timestamp: CFAbsoluteTime
    ) {
        guard lock.withLock({ isActive }), let observer = onPassThroughKeyDown else { return }
        MainActor.assumeIsolated {
            observer(keyCode, flags, isAutoRepeat, isSynthetic, timestamp)
        }
    }
}
