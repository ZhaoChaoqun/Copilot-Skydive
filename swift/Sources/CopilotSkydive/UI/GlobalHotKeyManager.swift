import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

// MARK: - VoiceHotkeySpec CGEventFlags Conversion

public extension VoiceHotkeySpec {
    /// Converts Carbon modifier bitmask (`cmdKey`, `optionKey`, `shiftKey`, `controlKey`)
    /// into CoreGraphics `CGEventFlags` for `CGEventTap` matching.
    var cgEventModifierFlags: CGEventFlags {
        var flags: CGEventFlags = []
        if (carbonModifiers & UInt32(cmdKey)) != 0 {
            flags.insert(.maskCommand)
        }
        if (carbonModifiers & UInt32(optionKey)) != 0 {
            flags.insert(.maskAlternate)
        }
        if (carbonModifiers & UInt32(shiftKey)) != 0 {
            flags.insert(.maskShift)
        }
        if (carbonModifiers & UInt32(controlKey)) != 0 {
            flags.insert(.maskControl)
        }
        return flags
    }
}

// MARK: - Pure Hotkey Matcher

/// Pure, allocation-free matcher for `CGEvent` keyboard events against registered global hotkey bindings.
public struct GlobalHotKeyMatcher: Equatable, Sendable {
    public struct Binding: Equatable, Sendable {
        public let id: UInt32
        public let keyCode: UInt32
        public let modifiers: CGEventFlags
        public let label: String

        public init(
            id: UInt32,
            keyCode: UInt32,
            modifiers: CGEventFlags,
            label: String
        ) {
            self.id = id
            self.keyCode = keyCode
            self.modifiers = modifiers.intersection(GlobalHotKeyMatcher.relevantModifiers)
            self.label = label
        }

        /// Carbon modifier bitmask derived from `modifiers` for fallback `RegisterEventHotKey` registration.
        public var carbonModifiers: UInt32 {
            var carbon: UInt32 = 0
            if modifiers.contains(.maskCommand) {
                carbon |= UInt32(cmdKey)
            }
            if modifiers.contains(.maskAlternate) {
                carbon |= UInt32(optionKey)
            }
            if modifiers.contains(.maskShift) {
                carbon |= UInt32(shiftKey)
            }
            if modifiers.contains(.maskControl) {
                carbon |= UInt32(controlKey)
            }
            return carbon
        }
    }

    public enum MatchResult: Equatable, Sendable {
        case passThrough
        case triggerAndSwallow(Binding)
        case swallowOnly
    }

    /// Primary modifier mask; ignores noise flags like CapsLock (`.maskAlphaShift`),
    /// Fn (`.maskSecondaryFn`), and NumericPad (`.maskNumericPad`).
    public static let relevantModifiers: CGEventFlags = [
        .maskCommand,
        .maskAlternate,
        .maskShift,
        .maskControl
    ]

    public let bindings: [Binding]

    public init(bindings: [Binding]) {
        self.bindings = bindings
    }

    /// Evaluates a `keyDown` event in O(bindings.count) with zero heap allocations.
    public func match(
        keyCode: UInt32,
        flags: CGEventFlags,
        isAutoRepeat: Bool
    ) -> MatchResult {
        let normalizedFlags = flags.intersection(Self.relevantModifiers)
        for binding in bindings where binding.keyCode == keyCode && binding.modifiers == normalizedFlags {
            return isAutoRepeat ? .swallowOnly : .triggerAndSwallow(binding)
        }
        return .passThrough
    }
}

// MARK: - Cross-Backend Deduplicator

/// Suppresses duplicate hotkey triggers for the same binding ID within a short window
/// (default `150 ms`) so `CGEventTap` and the Carbon fallback never double-fire.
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

    /// Returns `true` when `id` is allowed to trigger now (recording the timestamp),
    /// or `false` when it was already triggered within `window` seconds.
    public func shouldTrigger(id: UInt32) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let now = clock()
        if let previous = lastTriggeredAt[id] {
            let elapsed = now - previous
            // Small epsilon prevents IEEE-754 boundary rounding (e.g. 1.15 - 1.0 = 0.1499999999999999)
            // from suppressing a trigger at exact `window`.
            if elapsed >= 0.0 && (elapsed + 1e-9) < window {
                return false
            }
        }
        lastTriggeredAt[id] = now
        return true
    }

    public func reset() {
        lock.lock()
        lastTriggeredAt.removeAll()
        lock.unlock()
    }
}

// MARK: - Dual-Layer Global Hotkey Manager

/// Global hotkey manager backed by an active `CGEvent.tapCreate` (swallowing matching keystrokes
/// before third-party IMEs or foreground apps see them) with a hardened Carbon
/// `RegisterEventHotKey` fallback on `GetEventDispatcherTarget()` for pre-Accessibility startup
/// and macOS Secure Event Input fields.
public final class GlobalHotKeyManager: @unchecked Sendable {
    public enum TriggerSource: String, Equatable, Sendable {
        case cgEventTap = "cg_event_tap"
        case carbon = "carbon"
    }

    public let matcher: GlobalHotKeyMatcher
    public let hotKeySignature: OSType

    private let deduplicator: GlobalHotKeyDeduplicator
    private let telemetry: TelemetryLogger
    private let secureInputCheck: @Sendable () -> Bool
    private let onTrigger: @MainActor (UInt32) -> Void

    private let stateLock = NSLock()
    private var isActive: Bool = false
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var eventHandlerRef: EventHandlerRef?
    private var carbonHotKeyRefs: [EventHotKeyRef] = []
    private var wakeObserver: NSObjectProtocol?
    private var inputSourceObserver: NSObjectProtocol?
    private var _lastKnownInputSourceID: String?

    public var bindings: [GlobalHotKeyMatcher.Binding] {
        matcher.bindings
    }

    public var isCGEventTapActive: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let tap = eventTap else { return false }
        return CFMachPortIsValid(tap) && CGEvent.tapIsEnabled(tap: tap)
    }

    public var carbonRegisteredCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return carbonHotKeyRefs.count
    }

    public var isSecureEventInputEnabled: Bool {
        secureInputCheck()
    }

    public var lastKnownInputSourceID: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _lastKnownInputSourceID
    }

    /// Reads the current macOS keyboard input source identifier via TIS.
    public static func currentKeyboardInputSourceID() -> String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let rawPtr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else {
            return nil
        }
        return Unmanaged<CFString>.fromOpaque(rawPtr).takeUnretainedValue() as String
    }

    public init(
        bindings: [GlobalHotKeyMatcher.Binding],
        hotKeySignature: OSType = 0x534B5944, // 'SKYD'
        deduplicator: GlobalHotKeyDeduplicator = GlobalHotKeyDeduplicator(),
        telemetry: TelemetryLogger = .shared,
        secureInputCheck: @escaping @Sendable () -> Bool = { IsSecureEventInputEnabled() },
        onTrigger: @escaping @MainActor (UInt32) -> Void
    ) {
        self.matcher = GlobalHotKeyMatcher(bindings: bindings)
        self.hotKeySignature = hotKeySignature
        self.deduplicator = deduplicator
        self.telemetry = telemetry
        self.secureInputCheck = secureInputCheck
        self.onTrigger = onTrigger
    }

    deinit {
        stop()
    }

    /// Starts both the primary `CGEventTap` (when Accessibility is available) and the Carbon fallback,
    /// and subscribes to wake and input-source notifications.
    public func start() {
        stateLock.lock()
        if isActive {
            stateLock.unlock()
            refreshTapIfNeeded()
            return
        }
        isActive = true
        stateLock.unlock()

        installWakeObserver()
        installInputSourceObserver()

        let tapActive = installCGEventTap()
        let carbonCount = installCarbonFallback()

        if secureInputCheck() {
            logSecureInputTelemetry(context: "start")
        }

        logRegistrationTelemetry(
            cgEventTapActive: tapActive,
            carbonRegisteredCount: carbonCount
        )
    }

    /// Re-verifies the `CGEventTap` and upgrades seamlessly if Accessibility was granted after startup.
    /// Avoids thrashing tap creation while macOS Secure Event Input (e.g. password field) is active.
    public func refreshTapIfNeeded() {
        stateLock.lock()
        guard isActive else {
            stateLock.unlock()
            return
        }
        let existingTap = eventTap
        stateLock.unlock()

        let secureInputActive = secureInputCheck()

        if let existingTap {
            if CFMachPortIsValid(existingTap) {
                if !CGEvent.tapIsEnabled(tap: existingTap) {
                    CGEvent.tapEnable(tap: existingTap, enable: true)
                    logTapReenabledTelemetry(reason: "refresh", active: true, secureEventInput: secureInputActive)
                }
                return
            }
            if secureInputActive {
                logSecureInputTelemetry(context: "refresh_deferred")
                return
            }
            tearDownCGEventTap()
        } else if secureInputActive {
            logSecureInputTelemetry(context: "refresh_deferred")
            return
        }

        let upgraded = installCGEventTap()
        if upgraded {
            logRegistrationTelemetry(
                cgEventTapActive: true,
                carbonRegisteredCount: carbonRegisteredCount
            )
        }
    }

    /// Cleanly tears down the `CGEventTap`, Carbon hotkeys, event handler, and workspace/TIS observers.
    public func stop() {
        stateLock.lock()
        let wasActive = isActive
        isActive = false
        let tap = eventTap
        let source = runLoopSource
        let handler = eventHandlerRef
        let refs = carbonHotKeyRefs
        let wakeObs = wakeObserver
        let inputObs = inputSourceObserver

        eventTap = nil
        runLoopSource = nil
        eventHandlerRef = nil
        carbonHotKeyRefs.removeAll()
        wakeObserver = nil
        inputSourceObserver = nil
        stateLock.unlock()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let tap {
            CFMachPortInvalidate(tap)
        }
        for ref in refs {
            UnregisterEventHotKey(ref)
        }
        if let handler {
            RemoveEventHandler(handler)
        }
        if let wakeObs {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObs)
        }
        if let inputObs {
            DistributedNotificationCenter.default().removeObserver(inputObs)
        }
        if wasActive {
            deduplicator.reset()
        }
    }

    // MARK: - Primary Layer: Active CGEventTap

    @discardableResult
    private func installCGEventTap() -> Bool {
        stateLock.lock()
        guard isActive, eventTap == nil else {
            let active = eventTap.map { CFMachPortIsValid($0) && CGEvent.tapIsEnabled(tap: $0) } ?? false
            stateLock.unlock()
            return active
        }
        stateLock.unlock()

        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }
            let manager = Unmanaged<GlobalHotKeyManager>.fromOpaque(userInfo).takeUnretainedValue()
            return manager.handleCGEvent(type: type, event: event)
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let eventMask: CGEventMask = (CGEventMask(1) << CGEventType.keyDown.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: callback,
            userInfo: selfPtr
        ) else {
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return false
        }

        stateLock.lock()
        guard isActive, eventTap == nil else {
            stateLock.unlock()
            CFMachPortInvalidate(tap)
            return false
        }
        eventTap = tap
        runLoopSource = source
        stateLock.unlock()

        let mainRunLoop = CFRunLoopGetMain()
        CFRunLoopAddSource(mainRunLoop, source, .commonModes)
        CFRunLoopWakeUp(mainRunLoop)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    private func tearDownCGEventTap() {
        stateLock.lock()
        let tap = eventTap
        let source = runLoopSource
        eventTap = nil
        runLoopSource = nil
        stateLock.unlock()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let tap {
            CFMachPortInvalidate(tap)
        }
    }

    /// Hot-path `CGEventTap` handler: strictly O(1) and non-blocking on normal keystrokes.
    private func handleCGEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let reason = (type == .tapDisabledByTimeout) ? "timeout" : "user_input"
            reenableTapAfterSystemDisable(reason: reason)
            return Unmanaged.passUnretained(event)
        }

        guard type == .keyDown,
              let keyCode = UInt32(exactly: event.getIntegerValueField(.keyboardEventKeycode)) else {
            return Unmanaged.passUnretained(event)
        }
        let isAutoRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let shouldSwallow = processKeyDown(
            keyCode: keyCode,
            flags: event.flags,
            isAutoRepeat: isAutoRepeat
        )
        return shouldSwallow ? nil : Unmanaged.passUnretained(event)
    }

    /// Evaluates a `keyDown` event; returns `true` when the event should be swallowed.
    internal func processKeyDown(
        keyCode: UInt32,
        flags: CGEventFlags,
        isAutoRepeat: Bool
    ) -> Bool {
        switch matcher.match(
            keyCode: keyCode,
            flags: flags,
            isAutoRepeat: isAutoRepeat
        ) {
        case .passThrough:
            return false
        case .swallowOnly:
            stateLock.lock()
            let canSwallow = isActive
            stateLock.unlock()
            return canSwallow
        case .triggerAndSwallow(let binding):
            stateLock.lock()
            let canDeliver = isActive
            stateLock.unlock()
            guard canDeliver else { return false }

            DispatchQueue.main.async { [weak self] in
                self?.deliverTrigger(id: binding.id, label: binding.label, source: .cgEventTap)
            }
            return true
        }
    }

    private func reenableTapAfterSystemDisable(reason: String) {
        stateLock.lock()
        let active = isActive
        let tap = eventTap
        stateLock.unlock()

        guard active, let tap else { return }
        let secureInputActive = secureInputCheck()

        if CFMachPortIsValid(tap) {
            CGEvent.tapEnable(tap: tap, enable: true)
            DispatchQueue.main.async { [weak self] in
                self?.logTapReenabledTelemetry(
                    reason: reason,
                    active: true,
                    secureEventInput: secureInputActive
                )
            }
        } else if secureInputActive {
            DispatchQueue.main.async { [weak self] in
                self?.logSecureInputTelemetry(context: "tap_disabled_\(reason)")
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.refreshTapIfNeeded()
                self?.logTapReenabledTelemetry(
                    reason: reason,
                    active: self?.isCGEventTapActive ?? false,
                    secureEventInput: false
                )
            }
        }
    }

    // MARK: - Secondary Fallback Layer: Hardened Carbon Hotkeys

    private func installCarbonFallback() -> Int {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let callback: EventHandlerUPP = { _, eventRef, userData -> OSStatus in
            guard let eventRef, let userData else {
                return OSStatus(eventNotHandledErr)
            }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr else { return status }

            let manager = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
            guard hotKeyID.signature == manager.hotKeySignature else {
                return OSStatus(eventNotHandledErr)
            }

            let firedID = hotKeyID.id
            let label = manager.matcher.bindings.first(where: { $0.id == firedID })?.label ?? "id:\(firedID)"
            DispatchQueue.main.async { [weak manager] in
                manager?.deliverTrigger(id: firedID, label: label, source: .carbon)
            }
            return noErr
        }

        let target = GetEventDispatcherTarget()
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        var installedHandler: EventHandlerRef?
        let installStatus = InstallEventHandler(
            target,
            callback,
            1,
            &eventType,
            selfPtr,
            &installedHandler
        )
        guard installStatus == noErr, let installedHandler else {
            return 0
        }

        stateLock.lock()
        guard isActive else {
            stateLock.unlock()
            RemoveEventHandler(installedHandler)
            return 0
        }
        eventHandlerRef = installedHandler
        stateLock.unlock()

        return registerCarbonHotKeyBindings()
    }

    private func registerCarbonHotKeyBindings() -> Int {
        stateLock.lock()
        guard isActive else {
            stateLock.unlock()
            return 0
        }
        let hasHandler = (eventHandlerRef != nil)
        let alreadyRegistered = carbonHotKeyRefs.count
        stateLock.unlock()

        if !hasHandler {
            return installCarbonFallback()
        }
        if alreadyRegistered > 0 {
            return alreadyRegistered
        }

        let target = GetEventDispatcherTarget()
        var registeredRefs: [EventHotKeyRef] = []
        for binding in matcher.bindings {
            let hotKeyID = EventHotKeyID(signature: hotKeySignature, id: binding.id)
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                binding.keyCode,
                binding.carbonModifiers,
                hotKeyID,
                target,
                0,
                &ref
            )
            if status == noErr, let ref {
                registeredRefs.append(ref)
            }
        }

        stateLock.lock()
        guard isActive, carbonHotKeyRefs.isEmpty else {
            let existingCount = carbonHotKeyRefs.count
            stateLock.unlock()
            for ref in registeredRefs {
                UnregisterEventHotKey(ref)
            }
            return existingCount
        }
        carbonHotKeyRefs = registeredRefs
        stateLock.unlock()

        return registeredRefs.count
    }

    // MARK: - Sleep / Wake & Input Source Resilience

    private func installWakeObserver() {
        let observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleSystemWake()
        }

        stateLock.lock()
        guard isActive else {
            stateLock.unlock()
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            return
        }
        wakeObserver = observer
        stateLock.unlock()
    }

    private func installInputSourceObserver() {
        let initialSourceID = Self.currentKeyboardInputSourceID()
        let notificationName = Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)
        let observer = DistributedNotificationCenter.default().addObserver(
            forName: notificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleInputSourceChanged()
        }

        stateLock.lock()
        guard isActive else {
            stateLock.unlock()
            DistributedNotificationCenter.default().removeObserver(observer)
            return
        }
        _lastKnownInputSourceID = initialSourceID
        inputSourceObserver = observer
        stateLock.unlock()
    }

    internal func handleSystemWake() {
        stateLock.lock()
        let active = isActive
        stateLock.unlock()
        guard active else { return }

        if secureInputCheck() {
            logSecureInputTelemetry(context: "wake_deferred")
            return
        }

        tearDownCGEventTap()
        let tapActive = installCGEventTap()
        logTapReenabledTelemetry(reason: "wake", active: tapActive, secureEventInput: false)
    }

    internal func handleInputSourceChanged(overrideInputSourceID: String? = nil) {
        let inputSourceID = overrideInputSourceID ?? Self.currentKeyboardInputSourceID() ?? "unknown"

        stateLock.lock()
        let active = isActive
        let unchanged = (_lastKnownInputSourceID == inputSourceID)
        if active && !unchanged {
            _lastKnownInputSourceID = inputSourceID
        }
        stateLock.unlock()

        // Deduplicate identical TIS notifications (e.g. Sogou Pinyin firing repeated identical events).
        guard active, !unchanged else { return }

        if !secureInputCheck() {
            refreshTapIfNeeded()
        }
    }

    // MARK: - Trigger Dispatch & Telemetry

    internal func deliverTrigger(id: UInt32, label: String, source: TriggerSource) {
        stateLock.lock()
        let canDeliver = isActive
        stateLock.unlock()
        guard canDeliver else { return }

        guard deduplicator.shouldTrigger(id: id) else { return }

        telemetry.logEvent("hotkey.triggered", fields: [
            "source": source.rawValue,
            "id": Int(id),
            "label": label
        ])

        MainActor.assumeIsolated {
            onTrigger(id)
        }
    }

    private func logRegistrationTelemetry(
        cgEventTapActive: Bool,
        carbonRegisteredCount: Int
    ) {
        let axTrusted = AXIsProcessTrusted()
        let secureInputActive = secureInputCheck()
        telemetry.logEvent("hotkey.registered", fields: [
            "cg_event_tap_active": cgEventTapActive,
            "ax_trusted": axTrusted,
            "secure_event_input": secureInputActive,
            "carbon_registered_count": carbonRegisteredCount
        ])
    }

    private func logTapReenabledTelemetry(
        reason: String,
        active: Bool,
        secureEventInput: Bool
    ) {
        telemetry.logEvent("hotkey.tap_reenabled", fields: [
            "reason": reason,
            "cg_event_tap_active": active,
            "secure_event_input": secureEventInput
        ])
    }

    private func logSecureInputTelemetry(context: String) {
        telemetry.logEvent("hotkey.secure_input_active", fields: [
            "context": context,
            "secure_event_input": true,
            "cg_event_tap_active": isCGEventTapActive
        ])
    }
}
