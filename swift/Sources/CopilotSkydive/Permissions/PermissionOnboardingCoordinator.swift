import AppKit
import AVFoundation
import Foundation

/// Full onboarding and runtime recovery state machine modeled 1:1 on Original Skydive's `SkyPermissions`.
@MainActor
public final class PermissionOnboardingCoordinator: ObservableObject {
    public enum OnboardingStep: Equatable, Sendable {
        case installLocationRequired(InstallLocationAssessment)
        case welcome
        case corePermissions
        case screenRestartPending
        case microphone
        case ready
        case running
        case recovery(missing: Set<PermissionKind>)
    }

    public nonisolated static let onboardingCompletedKey = "skydive.onboardingCompleted"
    public nonisolated static let pendingScreenRestartKey = "skydive.pendingScreenPermissionRestart"
    public nonisolated static let screenRestartAttemptCountKey = "skydive.screenPermissionRestartAttemptCount"
    public nonisolated static let maxAutoScreenRelaunches = 1

    public nonisolated static let staleScreenRecordingRecoveryMessage =
        "检查系统设置「屏幕与系统音频录制」中勾选的是否为当前这份 Copilot Skydive 副本；若仍被拦截，请退出并重新打开，或使用菜单栏「重置引导与系统权限」。"

    @Published public private(set) var step: OnboardingStep = .welcome
    @Published public private(set) var permissions: PermissionStatus
    @Published public private(set) var isOnboardingPresented: Bool = false
    @Published public private(set) var isVerifyingScreenCapture: Bool = false
    @Published public private(set) var screenCaptureVerified: Bool = false
    @Published public private(set) var screenCaptureRecoveryMessage: String? = nil
    @Published public private(set) var lastScreenCaptureErrorCode: Int? = nil
    @Published public private(set) var microphoneAuthStatus: AVAuthorizationStatus
    @Published public private(set) var voiceSkippedForTextOnly: Bool = false
    @Published public private(set) var autoScreenRelaunchCount: Int = 0
    @Published public private(set) var didOpenScreenRecordingSettings: Bool = false
    @Published public private(set) var didOpenAccessibilitySettings: Bool = false
    @Published public private(set) var macOSEra: MacOSPermissionEra

    public let config: EnvConfig
    public let settingsCoordinator: SystemSettingsAccessCoordinator
    public private(set) var monitor: PermissionMonitor!

    public var onPresentOnboarding: (() -> Void)?
    public var onBecameRunning: (() -> Void)?
    public var onAccessibilityGranted: (() -> Void)?
    public var onRevocationStopActiveWork: (() -> Void)?

    private let state: AppState
    private let userDefaults: UserDefaults
    private let statusProvider: @MainActor () -> PermissionStatus
    private let microphoneAuthStatusProvider: @MainActor () -> AVAuthorizationStatus
    private let microphoneRequester: @Sendable () async -> Bool
    private let installLocationProvider: @MainActor () -> InstallLocationAssessment
    private let liveScreenCaptureVerifier: @Sendable () async -> ScreenCaptureVerificationResult
    private let relauncher: @MainActor (PermissionRelauncher.RelaunchAction) -> Bool

    public init(
        state: AppState,
        config: EnvConfig = .shared,
        userDefaults: UserDefaults = .standard,
        macOSEra: MacOSPermissionEra = .current,
        settingsCoordinator: SystemSettingsAccessCoordinator? = nil,
        statusProvider: @escaping @MainActor () -> PermissionStatus = { SkydivePermissions.current() },
        microphoneAuthStatusProvider: @escaping @MainActor () -> AVAuthorizationStatus = {
            SkydivePermissions.microphoneAuthorizationStatus()
        },
        microphoneRequester: @escaping @Sendable () async -> Bool = {
            await SkydivePermissions.requestMicrophoneIfNeeded()
        },
        installLocationProvider: @escaping @MainActor () -> InstallLocationAssessment = {
            SkydivePermissions.assessInstallLocation()
        },
        liveScreenCaptureVerifier: @escaping @Sendable () async -> ScreenCaptureVerificationResult = {
            await SkydivePermissions.verifyLiveScreenCapture()
        },
        relauncher: @escaping @MainActor (PermissionRelauncher.RelaunchAction) -> Bool = { action in
            PermissionRelauncher.relaunch(action: action)
        },
        notificationCenter: NotificationCenter = .default
    ) {
        self.state = state
        self.config = config
        self.userDefaults = userDefaults
        self.macOSEra = macOSEra
        self.settingsCoordinator = settingsCoordinator ?? SystemSettingsAccessCoordinator()
        self.statusProvider = statusProvider
        self.microphoneAuthStatusProvider = microphoneAuthStatusProvider
        self.microphoneRequester = microphoneRequester
        self.installLocationProvider = installLocationProvider
        self.liveScreenCaptureVerifier = liveScreenCaptureVerifier
        self.relauncher = relauncher

        let initialPermissions = statusProvider()
        self.permissions = initialPermissions
        self.microphoneAuthStatus = microphoneAuthStatusProvider()
        self.state.permissions = initialPermissions

        self.monitor = PermissionMonitor(
            statusProvider: statusProvider,
            notificationCenter: notificationCenter,
            onUpdate: { [weak self] status in
                self?.handlePermissionUpdate(status)
            }
        )

        self.settingsCoordinator.onReturnToSetup = { [weak self] in
            self?.presentOnboardingWindow()
        }
        self.settingsCoordinator.onDragEnded = { [weak self] in
            self?.monitor.triggerAcceleratedBurst()
        }
        self.settingsCoordinator.onAuthDialogDismissed = { [weak self] in
            guard let self else { return }
            _ = self.monitor.pollNow(force: true)
        }
    }

    deinit {
        // Explicit stop in shutdown(); timers are also cleaned up by PermissionMonitor & SystemSettingsAccessCoordinator.
    }

    public func shutdown() {
        monitor.stop()
        settingsCoordinator.stopGuiding()
    }

    public var hasCompletedOnboarding: Bool {
        userDefaults.bool(forKey: Self.onboardingCompletedKey)
    }

    public var isPendingScreenPermissionRestart: Bool {
        userDefaults.bool(forKey: Self.pendingScreenRestartKey)
    }

    public var isOnboardingBlockingActive: Bool {
        isOnboardingPresented && step != .running
    }

    public var voiceHotkeyDisplayLabel: String {
        config.voiceHotkeyDisplayLabel
    }

    /// Highlights Screen Recording first when both desktop permissions are missing because it may need a relaunch,
    /// while still permitting the user to grant Accessibility and Screen Recording in either order.
    public var highlightedCorePermission: PermissionKind? {
        guard step == .corePermissions else { return nil }
        if !screenCaptureVerified {
            return .screenRecording
        }
        if !permissions.accessibility {
            return .accessibility
        }
        return nil
    }

    // MARK: - Startup Entry Point

    public func start(launchContext: PermissionRelauncher.LaunchContext = .parse()) {
        let currentStatus = statusProvider()
        permissions = currentStatus
        microphoneAuthStatus = microphoneAuthStatusProvider()
        state.permissions = currentStatus

        if launchContext.shouldSkipOnboarding {
            screenCaptureVerified = currentStatus.screenRecording
            step = .running
            isOnboardingPresented = false
            monitor.stop()
            settingsCoordinator.stopGuiding()
            onBecameRunning?()
            return
        }

        let location = installLocationProvider()
        if location.requiresMoveToApplications {
            step = .installLocationRequired(location)
            presentOnboardingWindow()
            return
        }

        let resumingAfterRestart = launchContext.isAfterTCCRestart
            || userDefaults.bool(forKey: Self.pendingScreenRestartKey)
        if resumingAfterRestart {
            userDefaults.set(false, forKey: Self.pendingScreenRestartKey)
            autoScreenRelaunchCount = max(
                Self.maxAutoScreenRelaunches,
                userDefaults.integer(forKey: Self.screenRestartAttemptCountKey)
            )
            step = .corePermissions
            monitor.startOnboardingPolling()
            presentOnboardingWindow()
            Task { @MainActor [weak self] in
                await self?.reconcileScreenCaptureVerification(
                    afterRestart: true,
                    preflightWasAlreadyGranted: true
                )
            }
            return
        }

        if hasCompletedOnboarding {
            if currentStatus.canControlDesktop {
                screenCaptureVerified = true
                step = .running
                isOnboardingPresented = false
                monitor.switchToRunningMonitor()
                onBecameRunning?()
                Task { @MainActor [weak self] in
                    await self?.verifyScreenCaptureWhileRunning()
                }
            } else {
                screenCaptureVerified = false
                step = .recovery(missing: currentStatus.missingDesktopPermissions)
                monitor.startOnboardingPolling()
                presentOnboardingWindow()
                if currentStatus.screenRecording {
                    Task { @MainActor [weak self] in
                        await self?.reconcileScreenCaptureVerification(
                            afterRestart: false,
                            preflightWasAlreadyGranted: true
                        )
                    }
                }
            }
            return
        }

        step = .welcome
        presentOnboardingWindow()
    }

    // MARK: - User Actions

    public func recheckInstallLocation() {
        let location = installLocationProvider()
        if location.requiresMoveToApplications {
            step = .installLocationRequired(location)
            return
        }
        start(launchContext: PermissionRelauncher.LaunchContext(isAfterTCCRestart: false, shouldSkipOnboarding: false))
    }

    public func beginSetup() {
        let currentStatus = statusProvider()
        permissions = currentStatus
        microphoneAuthStatus = microphoneAuthStatusProvider()
        state.permissions = currentStatus
        screenCaptureRecoveryMessage = nil
        lastScreenCaptureErrorCode = nil
        step = .corePermissions
        monitor.startOnboardingPolling()

        if currentStatus.screenRecording {
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.reconcileScreenCaptureVerification(
                    afterRestart: self.autoScreenRelaunchCount >= Self.maxAutoScreenRelaunches,
                    preflightWasAlreadyGranted: true
                )
            }
        }
    }

    public func openSystemSettings(for kind: PermissionKind) {
        switch kind {
        case .screenRecording:
            didOpenScreenRecordingSettings = true
        case .accessibility:
            didOpenAccessibilitySettings = true
        case .microphone:
            break
        }
        if step != .running {
            monitor.startOnboardingPolling()
        }
        settingsCoordinator.openSettingsAndGuide(for: kind, era: macOSEra)
    }

    public func returnToCorePermissionsFromRestartPrompt() {
        step = .corePermissions
        monitor.startOnboardingPolling()
    }

    /// Triggers Screen Recording relaunch capped at 1 automatic attempt per onboarding flow.
    /// Set `manualOverride = true` only for explicit user clicks inside `.recovery` guidance.
    @discardableResult
    public func requestScreenPermissionRelaunch(manualOverride: Bool = false) -> Bool {
        if !manualOverride && autoScreenRelaunchCount >= Self.maxAutoScreenRelaunches {
            screenCaptureVerified = false
            screenCaptureRecoveryMessage = Self.staleScreenRecordingRecoveryMessage
            var missing = permissions.missingDesktopPermissions
            missing.insert(.screenRecording)
            step = .recovery(missing: missing)
            monitor.startOnboardingPolling()
            return false
        }

        autoScreenRelaunchCount = max(autoScreenRelaunchCount + 1, Self.maxAutoScreenRelaunches)
        userDefaults.set(true, forKey: Self.pendingScreenRestartKey)
        userDefaults.set(autoScreenRelaunchCount, forKey: Self.screenRestartAttemptCountKey)
        settingsCoordinator.stopGuiding()
        return relauncher(.screenPermission)
    }

    public func requestMicrophonePermission() async {
        let authStatus = microphoneAuthStatusProvider()
        microphoneAuthStatus = authStatus

        switch authStatus {
        case .authorized:
            var updated = statusProvider()
            updated.microphone = true
            permissions = updated
            state.permissions = updated
            voiceSkippedForTextOnly = false
            settingsCoordinator.stopGuiding()
            if step == .microphone {
                step = .ready
            }

        case .notDetermined:
            let granted = await microphoneRequester()
            microphoneAuthStatus = microphoneAuthStatusProvider()
            var updated = statusProvider()
            if granted {
                updated.microphone = true
            }
            permissions = updated
            state.permissions = updated
            if granted {
                voiceSkippedForTextOnly = false
                settingsCoordinator.stopGuiding()
                if step == .microphone {
                    step = .ready
                }
            }

        case .denied, .restricted:
            openSystemSettings(for: .microphone)

        @unknown default:
            openSystemSettings(for: .microphone)
        }
    }

    public func skipMicrophoneForTextOnly() {
        voiceSkippedForTextOnly = true
        settingsCoordinator.stopGuiding()
        if step == .microphone {
            step = .ready
        }
    }

    public func completeOnboarding() {
        guard permissions.canControlDesktop, screenCaptureVerified else {
            var missing = permissions.missingDesktopPermissions
            if !screenCaptureVerified {
                missing.insert(.screenRecording)
            }
            step = .recovery(missing: missing)
            monitor.startOnboardingPolling()
            return
        }
        userDefaults.set(true, forKey: Self.onboardingCompletedKey)
        userDefaults.set(false, forKey: Self.pendingScreenRestartKey)
        userDefaults.removeObject(forKey: Self.screenRestartAttemptCountKey)
        settingsCoordinator.stopGuiding()
        step = .running
        isOnboardingPresented = false
        monitor.switchToRunningMonitor()
        onBecameRunning?()
    }

    public func refreshPermissionsNow() {
        _ = monitor.pollNow(force: true)
        if permissions.screenRecording && !screenCaptureVerified && step != .welcome && step != .ready {
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.reconcileScreenCaptureVerification(
                    afterRestart: self.autoScreenRelaunchCount >= Self.maxAutoScreenRelaunches,
                    preflightWasAlreadyGranted: !self.didOpenScreenRecordingSettings
                )
            }
        }
    }

    public func openPermissionsManager() {
        let currentStatus = statusProvider()
        permissions = currentStatus
        microphoneAuthStatus = microphoneAuthStatusProvider()
        state.permissions = currentStatus

        if step == .running && !currentStatus.canControlDesktop {
            enterRecoveryForRevocation(
                missing: currentStatus.missingDesktopPermissions,
                recoveryMessage: nil
            )
            return
        }

        if step != .running {
            monitor.startOnboardingPolling()
        }
        presentOnboardingWindow()
    }

    public func handleWindowClosed() {
        settingsCoordinator.stopGuiding()
        if step == .running {
            isOnboardingPresented = false
        }
    }

    /// Resets onboarding completion state WITHOUT touching macOS TCC grants.
    public func resetOnboardingOnly() {
        userDefaults.removeObject(forKey: Self.onboardingCompletedKey)
        userDefaults.removeObject(forKey: Self.pendingScreenRestartKey)
        userDefaults.removeObject(forKey: Self.screenRestartAttemptCountKey)
        autoScreenRelaunchCount = 0
        didOpenScreenRecordingSettings = false
        didOpenAccessibilitySettings = false
        screenCaptureVerified = false
        screenCaptureRecoveryMessage = nil
        lastScreenCaptureErrorCode = nil
        voiceSkippedForTextOnly = false
        settingsCoordinator.resetPromptHistory()
        settingsCoordinator.stopGuiding()
        monitor.stop()

        let location = installLocationProvider()
        step = location.requiresMoveToApplications ? .installLocationRequired(location) : .welcome
        presentOnboardingWindow()
    }

    /// Invoked ONLY after explicit user confirmation from the MenuBar support submenu.
    @discardableResult
    public func resetOnboardingAndSystemTCC() -> Bool {
        userDefaults.removeObject(forKey: Self.onboardingCompletedKey)
        userDefaults.removeObject(forKey: Self.pendingScreenRestartKey)
        userDefaults.removeObject(forKey: Self.screenRestartAttemptCountKey)
        settingsCoordinator.stopGuiding()
        monitor.stop()
        return relauncher(.resetOnboardingAndTCC)
    }

    // MARK: - Runtime Revocation & Live Screen Capture Verification

    public func handleRuntimePermissionFailure(kind: PermissionKind, errorCode: Int? = nil) {
        guard kind != .microphone else { return }
        if kind == .screenRecording {
            screenCaptureVerified = false
            lastScreenCaptureErrorCode = errorCode
        }
        let currentStatus = statusProvider()
        permissions = currentStatus
        state.permissions = currentStatus

        var missing = currentStatus.missingDesktopPermissions
        missing.insert(kind)
        let message: String? = (kind == .screenRecording && errorCode == -3801)
            ? Self.staleScreenRecordingRecoveryMessage
            : nil
        enterRecoveryForRevocation(missing: missing, recoveryMessage: message)
    }

    public func verifyScreenCaptureWhileRunning() async {
        guard step == .running else { return }
        let result = await liveScreenCaptureVerifier()
        guard step == .running else { return }
        switch result {
        case .verified:
            screenCaptureVerified = true
            screenCaptureRecoveryMessage = nil
            lastScreenCaptureErrorCode = nil
        case .denied(let code):
            screenCaptureVerified = false
            lastScreenCaptureErrorCode = code
            var missing = permissions.missingDesktopPermissions
            missing.insert(.screenRecording)
            enterRecoveryForRevocation(
                missing: missing,
                recoveryMessage: Self.staleScreenRecordingRecoveryMessage
            )
        case .noDisplay, .unavailable:
            break
        }
    }

    public func reconcileScreenCaptureVerification(
        afterRestart: Bool,
        preflightWasAlreadyGranted: Bool = false
    ) async {
        guard permissions.screenRecording else {
            screenCaptureVerified = false
            if case .recovery = step {
                step = .recovery(missing: permissions.missingDesktopPermissions)
            }
            return
        }
        guard !isVerifyingScreenCapture else { return }

        isVerifyingScreenCapture = true
        defer { isVerifyingScreenCapture = false }

        let result = await liveScreenCaptureVerifier()
        switch result {
        case .verified:
            screenCaptureVerified = true
            screenCaptureRecoveryMessage = nil
            lastScreenCaptureErrorCode = nil
            userDefaults.removeObject(forKey: Self.screenRestartAttemptCountKey)
            advanceAfterDesktopPermissionChange(fromRecoveryOrRestart: afterRestart || isRecoveryStep)

        case .denied(let errorCode):
            screenCaptureVerified = false
            lastScreenCaptureErrorCode = errorCode
            if afterRestart
                || autoScreenRelaunchCount >= Self.maxAutoScreenRelaunches
                || preflightWasAlreadyGranted {
                screenCaptureRecoveryMessage = Self.staleScreenRecordingRecoveryMessage
                var missing = permissions.missingDesktopPermissions
                missing.insert(.screenRecording)
                step = .recovery(missing: missing)
            } else {
                settingsCoordinator.stopGuiding()
                step = .screenRestartPending
            }

        case .noDisplay, .unavailable:
            screenCaptureVerified = false
            screenCaptureRecoveryMessage = Self.staleScreenRecordingRecoveryMessage
            var missing = permissions.missingDesktopPermissions
            missing.insert(.screenRecording)
            step = .recovery(missing: missing)
        }
    }

    // MARK: - Internal Polling Handler

    internal func handlePermissionUpdate(_ newStatus: PermissionStatus) {
        let previousStatus = permissions
        permissions = newStatus
        microphoneAuthStatus = microphoneAuthStatusProvider()
        state.permissions = newStatus

        if !previousStatus.accessibility && newStatus.accessibility {
            onAccessibilityGranted?()
            state.onAccessibilityPermissionGranted?()
        }

        let screenPreflightFlippedOn = !previousStatus.screenRecording && newStatus.screenRecording

        switch step {
        case .running:
            if !newStatus.canControlDesktop {
                screenCaptureVerified = newStatus.screenRecording ? screenCaptureVerified : false
                enterRecoveryForRevocation(
                    missing: newStatus.missingDesktopPermissions,
                    recoveryMessage: nil
                )
            }

        case .corePermissions:
            if !newStatus.screenRecording {
                screenCaptureVerified = false
                return
            }
            if !screenCaptureVerified {
                if screenPreflightFlippedOn || didOpenScreenRecordingSettings {
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        await self.reconcileScreenCaptureVerification(
                            afterRestart: self.autoScreenRelaunchCount >= Self.maxAutoScreenRelaunches,
                            preflightWasAlreadyGranted: !screenPreflightFlippedOn && !self.didOpenScreenRecordingSettings
                        )
                    }
                }
            } else if newStatus.accessibility {
                advanceAfterDesktopPermissionChange(fromRecoveryOrRestart: false)
            }

        case .screenRestartPending:
            if !newStatus.screenRecording {
                screenCaptureVerified = false
                step = .corePermissions
            }

        case .recovery:
            if !newStatus.screenRecording {
                screenCaptureVerified = false
                let missing = newStatus.missingDesktopPermissions
                if !missing.isEmpty {
                    step = .recovery(missing: missing)
                }
                return
            }
            if !screenCaptureVerified {
                if screenPreflightFlippedOn {
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        await self.reconcileScreenCaptureVerification(
                            afterRestart: self.autoScreenRelaunchCount >= Self.maxAutoScreenRelaunches,
                            preflightWasAlreadyGranted: false
                        )
                    }
                } else {
                    var missing = newStatus.missingDesktopPermissions
                    missing.insert(.screenRecording)
                    step = .recovery(missing: missing)
                }
            } else if newStatus.accessibility {
                advanceAfterDesktopPermissionChange(fromRecoveryOrRestart: true)
            } else {
                step = .recovery(missing: [.accessibility])
            }

        case .microphone:
            if newStatus.microphone {
                voiceSkippedForTextOnly = false
                settingsCoordinator.stopGuiding()
                step = .ready
            }

        case .installLocationRequired, .welcome, .ready:
            break
        }
    }

    private var isRecoveryStep: Bool {
        if case .recovery = step { return true }
        return false
    }

    private func advanceAfterDesktopPermissionChange(fromRecoveryOrRestart: Bool) {
        guard permissions.accessibility && permissions.screenRecording && screenCaptureVerified else {
            if case .recovery = step {
                var missing = permissions.missingDesktopPermissions
                if !screenCaptureVerified {
                    missing.insert(.screenRecording)
                }
                step = .recovery(missing: missing)
            } else if step == .screenRestartPending {
                step = .corePermissions
            }
            return
        }

        settingsCoordinator.stopGuiding()

        if hasCompletedOnboarding && fromRecoveryOrRestart {
            step = .running
            isOnboardingPresented = false
            monitor.switchToRunningMonitor()
            onBecameRunning?()
            return
        }

        if permissions.microphone || voiceSkippedForTextOnly {
            step = .ready
        } else {
            step = .microphone
        }
    }

    private func enterRecoveryForRevocation(
        missing: Set<PermissionKind>,
        recoveryMessage: String?
    ) {
        onRevocationStopActiveWork?()
        settingsCoordinator.stopGuiding()
        screenCaptureRecoveryMessage = recoveryMessage
        step = .recovery(missing: missing.isEmpty ? [.screenRecording] : missing)
        monitor.startOnboardingPolling()
        presentOnboardingWindow()
    }

    private func presentOnboardingWindow() {
        isOnboardingPresented = true
        onPresentOnboarding?()
    }
}
