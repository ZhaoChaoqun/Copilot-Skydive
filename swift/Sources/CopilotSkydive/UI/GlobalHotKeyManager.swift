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

/// Lean global hotkey manager (`CGEventTap` primary + Carbon fallback + wake rebuild) for `⌃⌥Space` and `⌥K`,
/// with a decoupled, on-demand high-priority background `CFRunLoop` physical input tap (Accessibility-only,
/// zero new Input Monitoring TCC prompt, zero idle main-thread overhead).
public final class GlobalHotKeyManager: @unchecked Sendable {
    public enum TriggerSource: String, Equatable, Sendable {
        case cgEventTap = "cg_event_tap"
        case carbon = "carbon"
    }

    /// Main-thread hotkey & review-key tap mask: strictly `.keyDown | .keyUp` only so idle desktop
    /// pointer/scrolling has zero overhead on `CFRunLoopGetMain()`.
    public static let hotKeyEventMask: CGEventMask =
        (CGEventMask(1) << CGEventType.keyDown.rawValue)
        | (CGEventMask(1) << CGEventType.keyUp.rawValue)

    /// High-frequency physical input tap mask enabled ONLY while `isPhysicalInputObservationEnabled == true`
    /// on a dedicated background `CFRunLoop` thread (still `.cgSessionEventTap` + `.defaultTap` so it
    /// requires only existing Accessibility permission — zero new Input Monitoring TCC popup).
    public static let physicalInputEventMask: CGEventMask = {
        let types: [CGEventType] = [
            .keyDown,
            .keyUp,
            .flagsChanged,
            .mouseMoved,
            .leftMouseDown,
            .leftMouseUp,
            .rightMouseDown,
            .rightMouseUp,
            .otherMouseDown,
            .otherMouseUp,
            .leftMouseDragged,
            .rightMouseDragged,
            .otherMouseDragged,
            .scrollWheel
        ]
        return types.reduce(CGEventMask(0)) { mask, type in
            mask | (CGEventMask(1) << type.rawValue)
        }
    }()

    public let matcher: GlobalHotKeyMatcher
    public let hotKeySignature: OSType
    public let physicalMonitor: PhysicalInputMonitor?

    private let deduplicator: GlobalHotKeyDeduplicator
    private let onPassThroughKeyDown: (@MainActor (_ keyCode: CGKeyCode, _ flags: CGEventFlags, _ isAutoRepeat: Bool, _ isSynthetic: Bool, _ timestamp: CFAbsoluteTime) -> Void)?
    private let onPhysicalInput: (@Sendable (ObservedPhysicalInputEvent) -> Void)?
    private let onTrigger: @MainActor (UInt32) -> Void
    private let onRelease: (@MainActor (UInt32) -> Void)?
    private let lock = NSLock()
    private var keyDownInterceptor: (@Sendable (_ keyCode: CGKeyCode, _ flags: CGEventFlags, _ isAutoRepeat: Bool, _ isSynthetic: Bool) -> Bool)?
    private var keyUpInterceptor: (@Sendable (_ keyCode: CGKeyCode, _ isSynthetic: Bool) -> Bool)?
    private var pressedHotKeyIDByKeyCode: [UInt32: UInt32] = [:]
    private var heldHotKeyIDs: Set<UInt32> = []
    private var isActive = false
    private var _physicalObservationOverride: Bool? = nil
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var physicalEventTap: CFMachPort?
    private var physicalRunLoopSource: CFRunLoopSource?
    private var physicalTapThread: Thread?
    private var physicalTapRunLoop: CFRunLoop?
    private var observationObserverID: UUID?
    private var eventHandlerRef: EventHandlerRef?
    private var carbonHotKeyRefs: [EventHotKeyRef] = []
    private var wakeObserver: NSObjectProtocol?

    public var bindings: [GlobalHotKeyMatcher.Binding] { matcher.bindings }
    public var isCGEventTapActive: Bool {
        lock.withLock { eventTap.map { CFMachPortIsValid($0) && CGEvent.tapIsEnabled(tap: $0) } ?? false }
    }
    public var isPhysicalEventTapActive: Bool {
        lock.withLock { physicalEventTap.map { CFMachPortIsValid($0) && CGEvent.tapIsEnabled(tap: $0) } ?? false }
    }
    public var carbonRegisteredCount: Int { lock.withLock { carbonHotKeyRefs.count } }

    /// Explicitly enables or disables physical input observation on this manager (when `nil`,
    /// automatically follows `physicalMonitor?.isObservationActive`).
    public func setPhysicalInputObservationEnabled(_ enabled: Bool?) {
        lock.withLock { _physicalObservationOverride = enabled }
        syncPhysicalEventTapState()
    }

    public var isPhysicalInputObservationEnabled: Bool {
        let override = lock.withLock { _physicalObservationOverride }
        if let override { return override }
        return physicalMonitor?.isObservationActive ?? (onPhysicalInput != nil)
    }

    public init(
        bindings: [GlobalHotKeyMatcher.Binding],
        hotKeySignature: OSType = 0x534B5944,
        deduplicator: GlobalHotKeyDeduplicator = GlobalHotKeyDeduplicator(),
        keyDownInterceptor: (@Sendable (_ keyCode: CGKeyCode, _ flags: CGEventFlags, _ isAutoRepeat: Bool, _ isSynthetic: Bool) -> Bool)? = nil,
        keyUpInterceptor: (@Sendable (_ keyCode: CGKeyCode, _ isSynthetic: Bool) -> Bool)? = nil,
        physicalMonitor: PhysicalInputMonitor? = nil,
        onPhysicalInput: (@Sendable (ObservedPhysicalInputEvent) -> Void)? = nil,
        onPassThroughKeyDown: (@MainActor (_ keyCode: CGKeyCode, _ flags: CGEventFlags, _ isAutoRepeat: Bool, _ isSynthetic: Bool, _ timestamp: CFAbsoluteTime) -> Void)? = nil,
        onRelease: (@MainActor (UInt32) -> Void)? = nil,
        onTrigger: @escaping @MainActor (UInt32) -> Void
    ) {
        self.matcher = GlobalHotKeyMatcher(bindings: bindings)
        self.hotKeySignature = hotKeySignature
        self.deduplicator = deduplicator
        self.keyDownInterceptor = keyDownInterceptor
        self.keyUpInterceptor = keyUpInterceptor
        self.physicalMonitor = physicalMonitor
        self.onPhysicalInput = onPhysicalInput
        self.onPassThroughKeyDown = onPassThroughKeyDown
        self.onRelease = onRelease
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
            syncPhysicalEventTapState()
            return
        }
        installWakeObserver()
        _ = installCGEventTap()
        installCarbonFallback()
        if let monitor = physicalMonitor {
            let obsID = monitor.addObservationStateObserver { [weak self] _ in
                self?.syncPhysicalEventTapState()
            }
            lock.withLock { observationObserverID = obsID }
        }
        syncPhysicalEventTapState()
    }

    public func refreshTapIfNeeded() {
        let (active, existing) = lock.withLock { (isActive, eventTap) }
        guard active, !IsSecureEventInputEnabled() else { return }
        if let existing {
            if CFMachPortIsValid(existing) {
                if !CGEvent.tapIsEnabled(tap: existing) { CGEvent.tapEnable(tap: existing, enable: true) }
            } else {
                tearDownCGEventTap()
                _ = installCGEventTap()
            }
        } else {
            _ = installCGEventTap()
        }
        syncPhysicalEventTapState()
    }

    public func stop() {
        let (wasActive, tap, source, handler, refs, wake, obsID) = lock.withLock {
            () -> (Bool, CFMachPort?, CFRunLoopSource?, EventHandlerRef?, [EventHotKeyRef], NSObjectProtocol?, UUID?) in
            let state = (isActive, eventTap, runLoopSource, eventHandlerRef, carbonHotKeyRefs, wakeObserver, observationObserverID)
            isActive = false
            eventTap = nil
            runLoopSource = nil
            eventHandlerRef = nil
            carbonHotKeyRefs.removeAll()
            wakeObserver = nil
            observationObserverID = nil
            pressedHotKeyIDByKeyCode.removeAll()
            heldHotKeyIDs.removeAll()
            return state
        }
        if let obsID { physicalMonitor?.removeObservationStateObserver(obsID) }
        tearDownPhysicalEventTap()
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        for ref in refs { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
        if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
        if wasActive { deduplicator.reset() }
    }

    /// Unified O(1), non-blocking event router shared by unit tests and live taps.
    /// Returns `true` when the event should be swallowed (matched non-synthetic global hotkey);
    /// returns `false` to pass through.
    @discardableResult
    public func handleTapCGEvent(
        type: CGEventType,
        event: CGEvent,
        timestampMonotonic: CFAbsoluteTime = PhysicalInputMonitor.currentMonotonicTime()
    ) -> Bool {
        let active = lock.withLock { isActive }
        guard active else { return false }

        // ALWAYS filter synthetic agent events FIRST — before hotkey matching — so synthetic
        // `⌥K` / `⌃⌥Space` never self-triggers Skydive hotkeys or wipes real held modifiers.
        if event.getIntegerValueField(.eventSourceUserData) == VirtualInput.syntheticEventUserData {
            return false
        }

        if type == .keyUp {
            if let code = UInt32(exactly: event.getIntegerValueField(.keyboardEventKeycode)) {
                let releasedHotKeyID = lock.withLock { pressedHotKeyIDByKeyCode.removeValue(forKey: code) }
                if let releasedHotKeyID {
                    DispatchQueue.main.async { [weak self] in
                        self?.deliverRelease(id: releasedHotKeyID)
                    }
                }
                let upInterceptor = lock.withLock { keyUpInterceptor }
                if let upInterceptor, upInterceptor(CGKeyCode(code), false) {
                    return true
                }
            }
            if isPhysicalInputObservationEnabled {
                handlePhysicalNonKeyDownEvent(type: type, event: event, timestampMonotonic: timestampMonotonic)
            }
            return false
        }

        if type == .keyDown {
            let swallow = handleHotKeyDownEvent(event, forwardToPhysicalMonitor: true, timestampMonotonic: timestampMonotonic)
            return swallow
        }

        guard isPhysicalInputObservationEnabled else {
            return false
        }
        handlePhysicalNonKeyDownEvent(type: type, event: event, timestampMonotonic: timestampMonotonic)
        return false
    }

    /// Main-thread hotkey & review-key tap handler (`.keyDown` / `.keyUp` only — never routes pointer/scroll traffic on main).
    private func handleMainHotKeyTapEvent(type: CGEventType, event: CGEvent) -> Bool {
        let active = lock.withLock { isActive }
        guard active else { return false }
        if event.getIntegerValueField(.eventSourceUserData) == VirtualInput.syntheticEventUserData {
            return false
        }
        if type == .keyUp {
            guard let code = UInt32(exactly: event.getIntegerValueField(.keyboardEventKeycode)) else { return false }
            let releasedHotKeyID = lock.withLock { pressedHotKeyIDByKeyCode.removeValue(forKey: code) }
            if let releasedHotKeyID {
                DispatchQueue.main.async { [weak self] in
                    self?.deliverRelease(id: releasedHotKeyID)
                }
            }
            let upInterceptor = lock.withLock { keyUpInterceptor }
            if let upInterceptor, upInterceptor(CGKeyCode(code), false) {
                return true
            }
            return false
        }
        guard type == .keyDown else { return false }
        // Only forward `.keyDown` to physicalMonitor from the main tap when the background physical
        // tap is NOT active (prevents double delivery when both taps are running).
        let shouldForwardToPhysical = !isPhysicalEventTapActive
        return handleHotKeyDownEvent(
            event,
            forwardToPhysicalMonitor: shouldForwardToPhysical,
            timestampMonotonic: PhysicalInputMonitor.currentMonotonicTime()
        )
    }

    /// Background-thread high-frequency physical tap handler. Never swallows events (hotkey swallowing
    /// belongs exclusively to the main `.keyDown` tap) and never blocks WindowServer.
    private func handleBackgroundPhysicalTapEvent(type: CGEventType, event: CGEvent) {
        let active = lock.withLock { isActive }
        guard active, isPhysicalInputObservationEnabled else { return }
        if event.getIntegerValueField(.eventSourceUserData) == VirtualInput.syntheticEventUserData {
            return
        }
        let now = PhysicalInputMonitor.currentMonotonicTime()
        if type == .keyDown {
            guard let code = UInt32(exactly: event.getIntegerValueField(.keyboardEventKeycode)) else { return }
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            switch matcher.match(keyCode: code, flags: event.flags, isAutoRepeat: isRepeat) {
            case .swallowOnly:
                return
            case .triggerAndSwallow:
                physicalMonitor?.recordGlobalHotKeyTriggered()
                return
            case .passThrough:
                let observed = ObservedPhysicalInputEvent(
                    kind: .keyDown,
                    keyCode: CGKeyCode(code),
                    flags: event.flags,
                    isAutoRepeat: isRepeat,
                    isSynthetic: false,
                    timestampMonotonic: now
                )
                dispatchObservedPhysicalInput(observed)
                return
            }
        }
        handlePhysicalNonKeyDownEvent(type: type, event: event, timestampMonotonic: now)
    }

    private func handleHotKeyDownEvent(
        _ event: CGEvent,
        forwardToPhysicalMonitor: Bool,
        timestampMonotonic: CFAbsoluteTime
    ) -> Bool {
        guard let code = UInt32(exactly: event.getIntegerValueField(.keyboardEventKeycode)) else {
            return false
        }
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        switch matcher.match(keyCode: code, flags: event.flags, isAutoRepeat: isRepeat) {
        case .swallowOnly:
            return true
        case .triggerAndSwallow(let binding):
            if onRelease != nil {
                lock.withLock { pressedHotKeyIDByKeyCode[binding.keyCode] = binding.id }
            }
            physicalMonitor?.recordGlobalHotKeyTriggered()
            DispatchQueue.main.async { [weak self] in
                self?.deliverTrigger(id: binding.id, source: .cgEventTap)
            }
            return true
        case .passThrough:
            let keyCode = CGKeyCode(code)
            let flags = event.flags
            let interceptor = lock.withLock { keyDownInterceptor }
            if let interceptor, interceptor(keyCode, flags, isRepeat, false) {
                return true
            }
            if !isRepeat, onPassThroughKeyDown != nil {
                let wallNow = CFAbsoluteTimeGetCurrent()
                DispatchQueue.main.async { [weak self] in
                    self?.deliverPassThroughKeyDown(
                        keyCode: keyCode,
                        flags: flags,
                        isAutoRepeat: isRepeat,
                        isSynthetic: false,
                        timestamp: wallNow
                    )
                }
            }
            if forwardToPhysicalMonitor && isPhysicalInputObservationEnabled {
                let observed = ObservedPhysicalInputEvent(
                    kind: .keyDown,
                    keyCode: keyCode,
                    flags: flags,
                    isAutoRepeat: isRepeat,
                    isSynthetic: false,
                    timestampMonotonic: timestampMonotonic
                )
                dispatchObservedPhysicalInput(observed)
            }
            return false
        }
    }

    private func handlePhysicalNonKeyDownEvent(
        type: CGEventType,
        event: CGEvent,
        timestampMonotonic: CFAbsoluteTime
    ) {
        let observed: ObservedPhysicalInputEvent?
        switch type {
        case .keyUp:
            guard let code = UInt32(exactly: event.getIntegerValueField(.keyboardEventKeycode)) else { return }
            observed = ObservedPhysicalInputEvent(
                kind: .keyUp,
                keyCode: CGKeyCode(code),
                flags: event.flags,
                isSynthetic: false,
                timestampMonotonic: timestampMonotonic
            )
        case .flagsChanged:
            observed = ObservedPhysicalInputEvent(
                kind: .flagsChanged,
                flags: event.flags,
                isSynthetic: false,
                timestampMonotonic: timestampMonotonic
            )
        case .mouseMoved:
            observed = ObservedPhysicalInputEvent(
                kind: .mouseMoved,
                location: event.location,
                deltaX: CGFloat(event.getDoubleValueField(.mouseEventDeltaX)),
                deltaY: CGFloat(event.getDoubleValueField(.mouseEventDeltaY)),
                flags: event.flags,
                isSynthetic: false,
                timestampMonotonic: timestampMonotonic
            )
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            observed = ObservedPhysicalInputEvent(
                kind: .mouseDown,
                location: event.location,
                mouseButtonNumber: Self.mouseButtonNumber(for: type, event: event),
                flags: event.flags,
                isSynthetic: false,
                timestampMonotonic: timestampMonotonic
            )
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            observed = ObservedPhysicalInputEvent(
                kind: .mouseUp,
                location: event.location,
                mouseButtonNumber: Self.mouseButtonNumber(for: type, event: event),
                flags: event.flags,
                isSynthetic: false,
                timestampMonotonic: timestampMonotonic
            )
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            observed = ObservedPhysicalInputEvent(
                kind: .mouseDragged,
                location: event.location,
                deltaX: CGFloat(event.getDoubleValueField(.mouseEventDeltaX)),
                deltaY: CGFloat(event.getDoubleValueField(.mouseEventDeltaY)),
                mouseButtonNumber: Self.mouseButtonNumber(for: type, event: event),
                flags: event.flags,
                isSynthetic: false,
                timestampMonotonic: timestampMonotonic
            )
        case .scrollWheel:
            // Ignore trackpad inertia / momentum tail events after fingers lift.
            if event.getIntegerValueField(.scrollWheelEventMomentumPhase) != 0 {
                return
            }
            let pointDY = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
            let pointDX = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
            let dy = abs(pointDY) > 0.001 ? pointDY : event.getDoubleValueField(.scrollWheelEventDeltaAxis1)
            let dx = abs(pointDX) > 0.001 ? pointDX : event.getDoubleValueField(.scrollWheelEventDeltaAxis2)
            observed = ObservedPhysicalInputEvent(
                kind: .scrollWheel,
                location: event.location,
                scrollDeltaY: dy,
                scrollDeltaX: dx,
                flags: event.flags,
                isSynthetic: false,
                timestampMonotonic: timestampMonotonic
            )
        default:
            observed = nil
        }

        if let observed {
            dispatchObservedPhysicalInput(observed)
        }
    }

    private static func mouseButtonNumber(for type: CGEventType, event: CGEvent) -> Int {
        switch type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged:
            return 0
        case .rightMouseDown, .rightMouseUp, .rightMouseDragged:
            return 1
        default:
            let raw = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            return raw > 0 ? raw : 2
        }
    }

    private func dispatchObservedPhysicalInput(_ observed: ObservedPhysicalInputEvent) {
        if let monitor = physicalMonitor {
            _ = monitor.handleObservedTapEvent(observed)
        }
        onPhysicalInput?(observed)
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
            let swallow = mgr.handleMainHotKeyTapEvent(type: type, event: event)
            return swallow ? nil : Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: Self.hotKeyEventMask,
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

    private func syncPhysicalEventTapState() {
        // Under XCTest, unit tests drive `handleTapCGEvent` directly without spawning OS-level event tap threads.
        guard !SystemCursorVisibilityGuard.isXCTestEnvironment else { return }
        let shouldObserve = lock.withLock { isActive }
            && isPhysicalInputObservationEnabled
            && (physicalMonitor != nil || onPhysicalInput != nil)
            && !IsSecureEventInputEnabled()

        if !shouldObserve {
            let existing = lock.withLock { physicalEventTap }
            if let existing, CFMachPortIsValid(existing), CGEvent.tapIsEnabled(tap: existing) {
                CGEvent.tapEnable(tap: existing, enable: false)
            }
            return
        }

        let existing = lock.withLock { physicalEventTap }
        if let existing {
            if CFMachPortIsValid(existing) {
                if !CGEvent.tapIsEnabled(tap: existing) {
                    CGEvent.tapEnable(tap: existing, enable: true)
                }
                return
            }
            tearDownPhysicalEventTap()
        }
        installPhysicalEventTapOnBackgroundRunLoop()
    }

    private func installPhysicalEventTapOnBackgroundRunLoop() {
        let canStart = lock.withLock { isActive && physicalEventTap == nil && physicalTapThread == nil }
        guard canStart else { return }

        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let mgr = Unmanaged<GlobalHotKeyManager>.fromOpaque(userInfo).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                DispatchQueue.global(qos: .userInteractive).async { [weak mgr] in
                    mgr?.syncPhysicalEventTapState()
                }
                return Unmanaged.passUnretained(event)
            }
            mgr.handleBackgroundPhysicalTapEvent(type: type, event: event)
            return Unmanaged.passUnretained(event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .tailAppendEventTap,
            options: .defaultTap,
            eventsOfInterest: Self.physicalInputEventMask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            return
        }

        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            let rl = CFRunLoopGetCurrent()
            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            if let self {
                let keepRunning = self.lock.withLock { () -> Bool in
                    guard self.isActive, self.physicalEventTap === tap else { return false }
                    self.physicalTapRunLoop = rl
                    return true
                }
                ready.signal()
                if keepRunning {
                    CFRunLoopRun()
                }
            } else {
                ready.signal()
            }
            CGEvent.tapEnable(tap: tap, enable: false)
            CFRunLoopRemoveSource(rl, source, .commonModes)
            CFMachPortInvalidate(tap)
        }
        thread.name = "com.copilot.skydive.physical-input-tap"
        thread.qualityOfService = .userInteractive

        let stored = lock.withLock { () -> Bool in
            guard isActive, physicalEventTap == nil else { return false }
            physicalEventTap = tap
            physicalRunLoopSource = source
            physicalTapThread = thread
            return true
        }
        guard stored else {
            CFMachPortInvalidate(tap)
            return
        }
        thread.start()
        _ = ready.wait(timeout: .now() + 0.5)
    }

    private func tearDownPhysicalEventTap() {
        let (tap, source, rl) = lock.withLock { () -> (CFMachPort?, CFRunLoopSource?, CFRunLoop?) in
            let state = (physicalEventTap, physicalRunLoopSource, physicalTapRunLoop)
            physicalEventTap = nil
            physicalRunLoopSource = nil
            physicalTapThread = nil
            physicalTapRunLoop = nil
            return state
        }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let rl {
            if let source { CFRunLoopRemoveSource(rl, source, .commonModes) }
            CFRunLoopStop(rl)
            CFRunLoopWakeUp(rl)
        } else if let tap {
            CFMachPortInvalidate(tap)
        }
    }

    private func installCarbonFallback() {
        var eventTypes = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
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
            let kind = GetEventKind(eventRef)
            if kind == UInt32(kEventHotKeyReleased) {
                DispatchQueue.main.async { [weak mgr] in mgr?.deliverRelease(id: firedID) }
            } else {
                DispatchQueue.main.async { [weak mgr] in mgr?.deliverTrigger(id: firedID, source: .carbon) }
            }
            return noErr
        }
        let target = GetEventDispatcherTarget()
        var handler: EventHandlerRef?
        guard InstallEventHandler(target, callback, eventTypes.count, &eventTypes, Unmanaged.passUnretained(self).toOpaque(), &handler) == noErr,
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
            self.tearDownPhysicalEventTap()
            _ = self.installCGEventTap()
            self.syncPhysicalEventTapState()
        }
        lock.withLock { wakeObserver = obs }
    }

    internal func deliverTrigger(id: UInt32, source: TriggerSource) {
        _ = source
        guard lock.withLock({ isActive }), deduplicator.shouldTrigger(id: id) else { return }
        if onRelease != nil {
            lock.withLock { _ = heldHotKeyIDs.insert(id) }
        }
        MainActor.assumeIsolated { onTrigger(id) }
    }

    internal func deliverRelease(id: UInt32) {
        guard let onRelease else { return }
        let shouldDeliver = lock.withLock { () -> Bool in
            guard isActive else { return false }
            return heldHotKeyIDs.remove(id) != nil
        }
        guard shouldDeliver else { return }
        MainActor.assumeIsolated { onRelease(id) }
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
