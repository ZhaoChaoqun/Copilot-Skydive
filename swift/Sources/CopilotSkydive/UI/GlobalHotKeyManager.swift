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
    private let onTrigger: @MainActor (UInt32) -> Void

    private let stateLock = NSLock()
    private var isActive: Bool = false
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var eventHandlerRef: EventHandlerRef?
    private var carbonHotKeyRefs: [EventHotKeyRef] = []
    private var wakeObserver: NSObjectProtocol?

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

    public init(
        bindings: [GlobalHotKeyMatcher.Binding],
        hotKeySignature: OSType = 0x534B5944, // 'SKYD'
        deduplicator: GlobalHotKeyDeduplicator = GlobalHotKeyDeduplicator(),
        telemetry: TelemetryLogger = .shared,
        onTrigger: @escaping @MainActor (UInt32) -> Void
    ) {
        self.matcher = GlobalHotKeyMatcher(bindings: bindings)
        self.hotKeySignature = hotKeySignature
        self.deduplicator = deduplicator
        self.telemetry = telemetry
        self.onTrigger = onTrigger
    }

    deinit {
        stop()
    }

    /// Starts both the primary `CGEventTap` (when Accessibility is available) and the Carbon fallback.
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
        let tapActive = installCGEventTap()
        let carbonCount = installCarbonFallback()

        logRegistrationTelemetry(
            cgEventTapActive: tapActive,
            carbonRegisteredCount: carbonCount
        )
    }

    /// Re-verifies the `CGEventTap` and upgrades seamlessly if Accessibility was granted after startup.
    public func refreshTapIfNeeded() {
        stateLock.lock()
        guard isActive else {
            stateLock.unlock()
            return
        }
        let existingTap = eventTap
        stateLock.unlock()

        if let existingTap {
            if CFMachPortIsValid(existingTap) {
                if !CGEvent.tapIsEnabled(tap: existingTap) {
                    CGEvent.tapEnable(tap: existingTap, enable: true)
                    logTapReenabledTelemetry(reason: "refresh", active: true)
                }
                return
            }
            // Existing port became invalid; tear it down before re-creating.
            tearDownCGEventTap()
        }

        let upgraded = installCGEventTap()
        if upgraded {
            logRegistrationTelemetry(
                cgEventTapActive: true,
                carbonRegisteredCount: carbonRegisteredCount
            )
        }
    }

    /// Cleanly tears down the `CGEventTap`, Carbon hotkeys, event handler, and workspace observers.
    public func stop() {
        stateLock.lock()
        let wasActive = isActive
        isActive = false
        let tap = eventTap
        let source = runLoopSource
        let handler = eventHandlerRef
        let refs = carbonHotKeyRefs
        let observer = wakeObserver

        eventTap = nil
        runLoopSource = nil
        eventHandlerRef = nil
        carbonHotKeyRefs.removeAll()
        wakeObserver = nil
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
        if let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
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
        let eventMask = CGEventMask(1 << CGEventType.keyDown.rawValue)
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

        guard type == .keyDown else {
            return Unmanaged.passUnretained(event)
        }

        guard let keyCode = UInt32(exactly: event.getIntegerValueField(.keyboardEventKeycode)) else {
            return Unmanaged.passUnretained(event)
        }

        let isAutoRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        switch matcher.match(
            keyCode: keyCode,
            flags: event.flags,
            isAutoRepeat: isAutoRepeat
        ) {
        case .passThrough:
            return Unmanaged.passUnretained(event)
        case .swallowOnly:
            return nil
        case .triggerAndSwallow(let binding):
            DispatchQueue.main.async { [weak self] in
                self?.deliverTrigger(id: binding.id, label: binding.label, source: .cgEventTap)
            }
            return nil
        }
    }

    private func reenableTapAfterSystemDisable(reason: String) {
        stateLock.lock()
        let active = isActive
        let tap = eventTap
        stateLock.unlock()

        guard active, let tap else { return }
        if CFMachPortIsValid(tap) {
            CGEvent.tapEnable(tap: tap, enable: true)
            DispatchQueue.main.async { [weak self] in
                self?.logTapReenabledTelemetry(reason: reason, active: true)
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.refreshTapIfNeeded()
                self?.logTapReenabledTelemetry(reason: reason, active: self?.isCGEventTapActive ?? false)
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
            NSLog(
                "[CopilotSkydive] Warning: InstallEventHandler(GetEventDispatcherTarget) failed (OSStatus=%d)",
                Int(installStatus)
            )
            return 0
        }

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
            } else {
                NSLog(
                    "[CopilotSkydive] Warning: RegisterEventHotKey failed for %@ (keyCode=%u, mods=0x%X, OSStatus=%d)",
                    binding.label,
                    binding.keyCode,
                    binding.carbonModifiers,
                    Int(status)
                )
            }
        }

        stateLock.lock()
        guard isActive else {
            stateLock.unlock()
            for ref in registeredRefs {
                UnregisterEventHotKey(ref)
            }
            RemoveEventHandler(installedHandler)
            return 0
        }
        eventHandlerRef = installedHandler
        carbonHotKeyRefs = registeredRefs
        stateLock.unlock()

        return registeredRefs.count
    }

    // MARK: - Sleep / Wake Resilience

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

    private func handleSystemWake() {
        stateLock.lock()
        let active = isActive
        stateLock.unlock()
        guard active else { return }

        // Always recreate the CGEventTap on wake so stale WindowServer Mach ports are never kept.
        tearDownCGEventTap()
        let tapActive = installCGEventTap()
        logTapReenabledTelemetry(reason: "wake", active: tapActive)
    }

    // MARK: - Trigger Dispatch & Telemetry

    internal func deliverTrigger(id: UInt32, label: String, source: TriggerSource) {
        stateLock.lock()
        let active = isActive
        stateLock.unlock()
        guard active else { return }

        guard deduplicator.shouldTrigger(id: id) else { return }

        telemetry.logEvent("hotkey.triggered", fields: [
            "source": source.rawValue,
            "id": Int(id),
            "label": label
        ])
        if !telemetry.enabled && !TelemetryLogger.isRunningUnderXCTest {
            NSLog(
                "[CopilotSkydive] Hotkey triggered (source=%@, id=%u, label=%@)",
                source.rawValue,
                id,
                label
            )
        }

        MainActor.assumeIsolated {
            onTrigger(id)
        }
    }

    private func logRegistrationTelemetry(
        cgEventTapActive: Bool,
        carbonRegisteredCount: Int
    ) {
        let axTrusted = AXIsProcessTrusted()
        let bindingDescriptors: [[String: Any]] = matcher.bindings.map { binding in
            [
                "id": Int(binding.id),
                "key_code": Int(binding.keyCode),
                "modifiers": Int(binding.modifiers.rawValue),
                "label": binding.label
            ]
        }

        telemetry.logEvent("hotkey.registered", fields: [
            "cg_event_tap_active": cgEventTapActive,
            "ax_trusted": axTrusted,
            "carbon_registered_count": carbonRegisteredCount,
            "bindings": bindingDescriptors
        ])

        if !cgEventTapActive || (!telemetry.enabled && !TelemetryLogger.isRunningUnderXCTest) {
            NSLog(
                "[CopilotSkydive] Hotkeys registered (cg_event_tap_active=%@, ax_trusted=%@, carbon_registered_count=%d)",
                cgEventTapActive ? "true" : "false",
                axTrusted ? "true" : "false",
                carbonRegisteredCount
            )
        }
    }

    private func logTapReenabledTelemetry(reason: String, active: Bool) {
        telemetry.logEvent("hotkey.tap_reenabled", fields: [
            "reason": reason,
            "cg_event_tap_active": active
        ])
        if !telemetry.enabled && !TelemetryLogger.isRunningUnderXCTest {
            NSLog(
                "[CopilotSkydive] CGEventTap re-enabled (reason=%@, active=%@)",
                reason,
                active ? "true" : "false"
            )
        }
    }
}
