import AppKit
import Foundation

/// Lightweight, non-prompting permission status monitor.
/// - Active 500ms polling during onboarding (with optional 250ms post-drag accelerated burst).
/// - Immediate refresh on `NSApplication.didBecomeActiveNotification`.
/// - Stops onboarding polling immediately once `.running` and switches to low-frequency / event-driven revocation checks.
@MainActor
public final class PermissionMonitor {
    public enum PollingMode: Equatable, Sendable {
        case stopped
        case onboarding(interval: TimeInterval)
        case monitoringRevocation(interval: TimeInterval)
    }

    public nonisolated static let defaultOnboardingInterval: TimeInterval = 0.5
    public nonisolated static let acceleratedBurstInterval: TimeInterval = 0.25
    public nonisolated static let defaultRevocationInterval: TimeInterval = 5.0

    public private(set) var mode: PollingMode = .stopped
    public private(set) var lastObservedStatus: PermissionStatus?

    private let statusProvider: @MainActor () -> PermissionStatus
    private let notificationCenter: NotificationCenter
    private let onUpdate: @MainActor (PermissionStatus) -> Void

    private var timer: Timer?
    private var burstResetWorkItem: DispatchWorkItem?
    private var becomeActiveObserver: NSObjectProtocol?
    private var lastPollTimestamp: CFAbsoluteTime = 0

    public init(
        statusProvider: @escaping @MainActor () -> PermissionStatus = { SkydivePermissions.current() },
        notificationCenter: NotificationCenter = .default,
        onUpdate: @escaping @MainActor (PermissionStatus) -> Void
    ) {
        self.statusProvider = statusProvider
        self.notificationCenter = notificationCenter
        self.onUpdate = onUpdate
    }

    deinit {
        timer?.invalidate()
        timer = nil
        burstResetWorkItem?.cancel()
        burstResetWorkItem = nil
        if let observer = becomeActiveObserver {
            notificationCenter.removeObserver(observer)
            becomeActiveObserver = nil
        }
    }

    public var isOnboardingPollingActive: Bool {
        if case .onboarding = mode { return true }
        return false
    }

    public func startOnboardingPolling(interval: TimeInterval = PermissionMonitor.defaultOnboardingInterval) {
        let clamped = max(0.15, min(0.75, interval))
        burstResetWorkItem?.cancel()
        burstResetWorkItem = nil
        mode = .onboarding(interval: clamped)
        installBecomeActiveObserverIfNeeded()
        scheduleTimer(interval: clamped)
    }

    /// Temporarily accelerates polling to 250ms (e.g. immediately after dragging the app badge
    /// into System Settings) before restoring the standard 500ms onboarding cadence.
    public func triggerAcceleratedBurst(
        interval: TimeInterval = PermissionMonitor.acceleratedBurstInterval,
        duration: TimeInterval = 3.0
    ) {
        guard case .onboarding = mode else {
            _ = pollNow(force: true)
            return
        }
        let clamped = max(0.15, min(0.5, interval))
        mode = .onboarding(interval: clamped)
        scheduleTimer(interval: clamped)
        _ = pollNow(force: true)

        burstResetWorkItem?.cancel()
        let resetItem = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, case .onboarding = self.mode else { return }
                self.startOnboardingPolling(interval: Self.defaultOnboardingInterval)
            }
        }
        burstResetWorkItem = resetItem
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.5, duration), execute: resetItem)
    }

    /// Stops high-frequency onboarding polling immediately once the app is `.running`,
    /// retaining low-frequency + app-activation checks to detect mid-session TCC revocation.
    public func switchToRunningMonitor(
        lowFrequencyInterval: TimeInterval = PermissionMonitor.defaultRevocationInterval
    ) {
        burstResetWorkItem?.cancel()
        burstResetWorkItem = nil
        installBecomeActiveObserverIfNeeded()

        if lowFrequencyInterval > 0 {
            let clamped = max(1.0, lowFrequencyInterval)
            mode = .monitoringRevocation(interval: clamped)
            scheduleTimer(interval: clamped)
        } else {
            timer?.invalidate()
            timer = nil
            mode = .monitoringRevocation(interval: 0)
        }
    }

    public func stop() {
        burstResetWorkItem?.cancel()
        burstResetWorkItem = nil
        timer?.invalidate()
        timer = nil
        if let observer = becomeActiveObserver {
            notificationCenter.removeObserver(observer)
            becomeActiveObserver = nil
        }
        mode = .stopped
    }

    @discardableResult
    public func pollNow(force: Bool = false) -> PermissionStatus {
        let now = CFAbsoluteTimeGetCurrent()
        if !force, let last = lastObservedStatus, (now - lastPollTimestamp) < 0.08 {
            return last
        }
        lastPollTimestamp = now
        let current = statusProvider()
        lastObservedStatus = current
        onUpdate(current)
        return current
    }

    private func scheduleTimer(interval: TimeInterval) {
        timer?.invalidate()
        let newTimer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.mode != .stopped else { return }
                _ = self.pollNow(force: false)
            }
        }
        newTimer.tolerance = min(0.15, interval * 0.25)
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
    }

    private func installBecomeActiveObserverIfNeeded() {
        guard becomeActiveObserver == nil else { return }
        becomeActiveObserver = notificationCenter.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.mode != .stopped else { return }
                _ = self.pollNow(force: true)
            }
        }
    }
}
