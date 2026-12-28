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
        case verifying
        case running
        case recovery(missing: Set<PermissionKind>)
    }

    public nonisolated static let onboardingCompletedKey = "skydive.onboardingCompleted"
    public nonisolated static let pendingScreenRestartKey = "skydive.pendingScreenPermissionRestart"
    public nonisolated static let screenRestartAttemptCountKey = "skydive.screenPermissionRestartAttemptCount"
    public nonisolated static let maxAutoScreenRelaunches = 1

    public nonisolated static let staleScreenRecordingRecoveryMessage =
        "检查系统设置「屏幕与系统音频录制」中勾选的是否为当前这份 Copilot Skydive 副本；若仍被拦截，请退出并重新打开，或使用菜单栏「重置引导与系统权限」。"
    public nonisolated static let unavailableScreenRecordingRecoveryMessage =
        "当前未能完成屏幕录制实时画面验证（可能无可用显示器或 ScreenCaptureKit 暂时不可用）。请确认显示器与权限后点击「重新检查」。"

    @Published public private(set) var step: OnboardingStep = .welcome
    @Published public private(set) var permissions: PermissionStatus
    @Published public private(set) var isOnboardingPresented: Bool = false
    @Published public private(set) var isVerifyingScreenCapture: Bool = false
    @Published public private(set) var screenCaptureVerified: Bool = false
    @Published public private(set) var screenCaptureRecoveryMessage: String? = nil
    @Published public private(set) var lastScreenCaptureErrorCode: Int? = nil
    @Published public private(set) var installHandoffNotice: String? = nil
    @Published public private(set) var microphoneAuthStatus: AVAuthorizationStatus
    @Published public private(set) var voiceSkippedForTextOnly: Bool = false
    @Published public private(set) var autoScreenRelaunchCount: Int = 0
    @Published public private(set) var didOpenScreenRecordingSettings: Bool = false
    @Published public private(set) var didOpenAccessibilitySettings: Bool = false
    @Published public private(set) var macOSEra: MacOSPermissionEra
    public private(set) var isOnboardingBypassed: Bool = false
    public private(set) var onboardingGeneration: UInt64 = 0
    public private(set) var verificationGeneration: UInt64 = 0

    public let config: EnvConfig
    public let settingsCoordinator: SystemSettingsAccessCoordinator
    public private(set) var monitor: PermissionMonitor!

    public var onPresentOnboarding: (() -> Void)?
    public var onBecameRunning: (() -> Void)?
    public var onAccessibilityGranted: (() -> Void)?
    public var onMicrophoneRevoked: (() -> Void)?
    public var onRevocationStopActiveWork: (() -> Void)?

    private let state: AppState
    private let userDefaults: UserDefaults
    private let statusProvider: @MainActor () -> PermissionStatus
    private let microphoneAuthStatusProvider: @MainActor () -> AVAuthorizationStatus
    private let microphoneRequester: @Sendable () async -> Bool
    private let installLocationProvider: @MainActor () -> InstallLocationAssessment
    private let installedApplicationPathProvider: @MainActor () -> String?
    private let liveScreenCaptureVerifier: @Sendable () async -> ScreenCaptureVerificationResult
    private let relauncher: @MainActor (PermissionRelauncher.RelaunchAction) -> Bool
    private var isShutdown: Bool = false
    private var activeVerificationTask: Task<Void, Never>?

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
        installedApplicationPathProvider: @escaping @MainActor () -> String? = {
            InstallLocationAssessment.installedApplicationPath()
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
        self.installedApplicationPathProvider = installedApplicationPathProvider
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
        isShutdown = true
        advanceOnboardingGeneration()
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
        step != .running
    }

    public var voiceHotkeyDisplayLabel: String {
        config.voiceHotkeyDisplayLabel
    }

    public var installedApplicationsCopyPath: String? {
        installedApplicationPathProvider()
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

    // MARK: - Generation Helpers

    private func advanceOnboardingGeneration() {
        onboardingGeneration &+= 1
        invalidateScreenVerification(clearVerifiedFlag: true)
    }

    private func invalidateScreenVerification(clearVerifiedFlag: Bool = true) {
        activeVerificationTask?.cancel()
        activeVerificationTask = nil
        verificationGeneration &+= 1
        isVerifyingScreenCapture = false
        if clearVerifiedFlag {
            screenCaptureVerified = false
        }
    }

    private func scheduleVerificationTask(_ operation: @escaping @MainActor () async -> Void) {
        activeVerificationTask?.cancel()
        activeVerificationTask = Task { @MainActor in
            await operation()
        }
    }

    // MARK: - Startup Entry Point

    public func start(launchContext: PermissionRelauncher.LaunchContext = .parse()) {
        isShutdown = false
        advanceOnboardingGeneration()
        installHandoffNotice = nil
        screenCaptureRecoveryMessage = nil
        lastScreenCaptureErrorCode = nil

        let currentStatus = statusProvider()
        permissions = currentStatus
        microphoneAuthStatus = microphoneAuthStatusProvider()
        state.permissions = currentStatus

        if launchContext.shouldSkipOnboarding {
            isOnboardingBypassed = true
            screenCaptureVerified = currentStatus.screenRecording
            step = .running
            isOnboardingPresented = false
            monitor.stop()
            settingsCoordinator.stopGuiding()
            onBecameRunning?()
            return
        }

        isOnboardingBypassed = false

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
            scheduleVerificationTask { [weak self] in
                await self?.reconcileScreenCaptureVerification(
                    afterRestart: true,
                    preflightWasAlreadyGranted: true
                )
            }
            return
        }

        if hasCompletedOnboarding {
            if currentStatus.canControlDesktop {
                // Returning users MUST pass live 1-frame capture verification in `.verifying`
                // before transitioning to `.running` or warming up `ScreenCaptureManager`.
                screenCaptureVerified = false
                step = .verifying
                isOnboardingPresented = false
                monitor.switchToRunningMonitor()
                scheduleVerificationTask { [weak self] in
                    await self?.verifyReturningUserScreenCapture()
                }
            } else {
                screenCaptureVerified = false
                step = .recovery(missing: currentStatus.missingDesktopPermissions)
                monitor.startOnboardingPolling()
                presentOnboardingWindow()
                if currentStatus.screenRecording {
                    scheduleVerificationTask { [weak self] in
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
        installHandoffNotice = nil
        let location = installLocationProvider()
        if location.requiresMoveToApplications {
            step = .installLocationRequired(location)
            return
        }
        start(launchContext: PermissionRelauncher.LaunchContext(isAfterTCCRestart: false, shouldSkipOnboarding: false))
    }

    /// Launches the copy already installed under `/Applications` (or `~/Applications`) and quits
    /// the current DMG / AppTranslocation copy cleanly so the installed copy never bounces back.
    @discardableResult
    public func relaunchFromInstalledApplicationsCopy() -> Bool {
        guard let installedPath = installedApplicationPathProvider() else {
            installHandoffNotice = "未在「应用程序」中找到 Copilot Skydive.app，请先将应用拖入「应用程序」文件夹。"
            return false
        }
        installHandoffNotice = nil
        settingsCoordinator.stopGuiding()
        let wasPolling = monitor.isOnboardingPollingActive
        monitor.stop()
        let launched = relauncher(.launchInstalledApp(targetPath: installedPath))
        if !launched {
            installHandoffNotice = "无法启动「应用程序」中的 Copilot Skydive.app，请退出当前窗口后手动从「应用程序」打开。"
            if wasPolling {
                monitor.startOnboardingPolling()
            }
        }
        return launched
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
            scheduleVerificationTask { [weak self] in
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
    /// Rolls back persisted UserDefaults and restores monitor polling if helper launch fails.
    @discardableResult
    public func requestScreenPermissionRelaunch(manualOverride: Bool = false) -> Bool {
        if !manualOverride && autoScreenRelaunchCount >= Self.maxAutoScreenRelaunches {
            invalidateScreenVerification()
            screenCaptureRecoveryMessage = Self.staleScreenRecordingRecoveryMessage
            var missing = permissions.missingDesktopPermissions
            missing.insert(.screenRecording)
            step = .recovery(missing: missing)
            monitor.startOnboardingPolling()
            return false
        }

        let previousCount = autoScreenRelaunchCount
        let previousPendingValue = userDefaults.object(forKey: Self.pendingScreenRestartKey)
        let previousStoredCount = userDefaults.object(forKey: Self.screenRestartAttemptCountKey)

        let nextCount = max(previousCount + 1, Self.maxAutoScreenRelaunches)
        autoScreenRelaunchCount = nextCount
        userDefaults.set(true, forKey: Self.pendingScreenRestartKey)
        userDefaults.set(nextCount, forKey: Self.screenRestartAttemptCountKey)
        settingsCoordinator.stopGuiding()

        let launched = relauncher(.screenPermission)
        if launched {
            advanceOnboardingGeneration()
            return true
        }

        // Roll back persisted state cleanly if Process.run() failed.
        autoScreenRelaunchCount = previousCount
        restoreUserDefaultsValue(previousPendingValue, forKey: Self.pendingScreenRestartKey)
        restoreUserDefaultsValue(previousStoredCount, forKey: Self.screenRestartAttemptCountKey)
        if step != .running {
            monitor.startOnboardingPolling()
        }
        return false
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
            let capturedGen = onboardingGeneration
            let granted = await microphoneRequester()
            guard !isShutdown, onboardingGeneration == capturedGen else { return }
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
        let latest = statusProvider()
        permissions = latest
        state.permissions = latest
        guard latest.canControlDesktop, screenCaptureVerified else {
            invalidateScreenVerification()
            var missing = latest.missingDesktopPermissions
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
        if step == .verifying {
            scheduleVerificationTask { [weak self] in
                await self?.verifyReturningUserScreenCapture()
            }
            return
        }
        if permissions.screenRecording && !screenCaptureVerified && step != .welcome && step != .ready {
            scheduleVerificationTask { [weak self] in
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

        if !isOnboardingBypassed && step == .running && !currentStatus.canControlDesktop {
            enterRecoveryForRevocation(
                missing: currentStatus.missingDesktopPermissions,
                recoveryMessage: nil
            )
            return
        }

        if step != .running && step != .verifying {
            monitor.startOnboardingPolling()
        }
        presentOnboardingWindow()
    }

    public func handleWindowClosed() {
        settingsCoordinator.stopGuiding()
        if step == .running || step == .verifying {
            isOnboardingPresented = false
        }
    }

    /// Resets onboarding completion state WITHOUT touching macOS TCC grants.
    public func resetOnboardingOnly() {
        isOnboardingBypassed = false
        advanceOnboardingGeneration()
        userDefaults.removeObject(forKey: Self.onboardingCompletedKey)
        userDefaults.removeObject(forKey: Self.pendingScreenRestartKey)
        userDefaults.removeObject(forKey: Self.screenRestartAttemptCountKey)
        autoScreenRelaunchCount = 0
        didOpenScreenRecordingSettings = false
        didOpenAccessibilitySettings = false
        screenCaptureRecoveryMessage = nil
        lastScreenCaptureErrorCode = nil
        installHandoffNotice = nil
        voiceSkippedForTextOnly = false
        settingsCoordinator.resetPromptHistory()
        settingsCoordinator.stopGuiding()
        monitor.stop()

        let location = installLocationProvider()
        step = location.requiresMoveToApplications ? .installLocationRequired(location) : .welcome
        presentOnboardingWindow()
    }

    /// Invoked ONLY after explicit user confirmation from the MenuBar support submenu.
    /// Rolls back persisted defaults and restores monitor polling if helper launch fails.
    @discardableResult
    public func resetOnboardingAndSystemTCC() -> Bool {
        let previousCompleted = userDefaults.object(forKey: Self.onboardingCompletedKey)
        let previousPending = userDefaults.object(forKey: Self.pendingScreenRestartKey)
        let previousCount = userDefaults.object(forKey: Self.screenRestartAttemptCountKey)
        let previousStep = step

        userDefaults.removeObject(forKey: Self.onboardingCompletedKey)
        userDefaults.removeObject(forKey: Self.pendingScreenRestartKey)
        userDefaults.removeObject(forKey: Self.screenRestartAttemptCountKey)
        settingsCoordinator.stopGuiding()
        monitor.stop()

        let launched = relauncher(.resetOnboardingAndTCC)
        if launched {
            advanceOnboardingGeneration()
            return true
        }

        // Roll back persisted keys and restore monitor if relaunch failed.
        restoreUserDefaultsValue(previousCompleted, forKey: Self.onboardingCompletedKey)
        restoreUserDefaultsValue(previousPending, forKey: Self.pendingScreenRestartKey)
        restoreUserDefaultsValue(previousCount, forKey: Self.screenRestartAttemptCountKey)
        if previousStep == .running {
            monitor.switchToRunningMonitor()
        } else if !isOnboardingBypassed {
            monitor.startOnboardingPolling()
        }
        return false
    }

    private func restoreUserDefaultsValue(_ value: Any?, forKey key: String) {
        if let value {
            userDefaults.set(value, forKey: key)
        } else {
            userDefaults.removeObject(forKey: key)
        }
    }

    // MARK: - Runtime Revocation & Live Screen Capture Verification

    public func handleRuntimePermissionFailure(kind: PermissionKind, errorCode: Int? = nil) {
        let currentStatus = statusProvider()
        permissions = currentStatus
        microphoneAuthStatus = microphoneAuthStatusProvider()
        state.permissions = currentStatus

        if kind == .microphone {
            onMicrophoneRevoked?()
            return
        }

        if kind == .screenRecording {
            invalidateScreenVerification()
            lastScreenCaptureErrorCode = errorCode
        }

        if isOnboardingBypassed {
            TelemetryLogger.shared.logError(
                "Permission failure (\(kind.rawValue), code: \(errorCode.map(String.init) ?? "none")) observed while onboarding is bypassed",
                context: "permissions_bypass"
            )
            return
        }

        var missing = currentStatus.missingDesktopPermissions
        missing.insert(kind)
        let message: String? = (kind == .screenRecording && errorCode == -3801)
            ? Self.staleScreenRecordingRecoveryMessage
            : nil
        enterRecoveryForRevocation(missing: missing, recoveryMessage: message)
    }

    /// Blocking live verification for returning users before `.running` and before `ScreenCaptureManager.warmUp()`.
    public func verifyReturningUserScreenCapture() async {
        guard !isShutdown, !isOnboardingBypassed, step == .verifying else { return }
        guard !isVerifyingScreenCapture else { return }

        let capturedOnboardingGen = onboardingGeneration
        let capturedVerificationGen = verificationGeneration
        isVerifyingScreenCapture = true
        defer {
            if onboardingGeneration == capturedOnboardingGen
                && verificationGeneration == capturedVerificationGen {
                isVerifyingScreenCapture = false
            }
        }

        let result = await liveScreenCaptureVerifier()

        guard !isShutdown,
              onboardingGeneration == capturedOnboardingGen,
              verificationGeneration == capturedVerificationGen,
              step == .verifying else {
            return
        }
        isVerifyingScreenCapture = false

        let latestStatus = statusProvider()
        permissions = latestStatus
        microphoneAuthStatus = microphoneAuthStatusProvider()
        state.permissions = latestStatus

        guard latestStatus.canControlDesktop else {
            invalidateScreenVerification()
            enterRecoveryForRevocation(
                missing: latestStatus.missingDesktopPermissions,
                recoveryMessage: nil
            )
            return
        }

        switch result {
        case .verified:
            screenCaptureVerified = true
            screenCaptureRecoveryMessage = nil
            lastScreenCaptureErrorCode = nil
            step = .running
            isOnboardingPresented = false
            monitor.switchToRunningMonitor()
            onBecameRunning?()

        case .denied(let code):
            invalidateScreenVerification()
            lastScreenCaptureErrorCode = code
            var missing = latestStatus.missingDesktopPermissions
            missing.insert(.screenRecording)
            enterRecoveryForRevocation(
                missing: missing,
                recoveryMessage: Self.staleScreenRecordingRecoveryMessage
            )

        case .noDisplay, .unavailable:
            // Do NOT falsely mark screenCaptureVerified = true or enter `.running`.
            invalidateScreenVerification()
            var missing = latestStatus.missingDesktopPermissions
            missing.insert(.screenRecording)
            enterRecoveryForRevocation(
                missing: missing,
                recoveryMessage: Self.unavailableScreenRecordingRecoveryMessage
            )
        }
    }

    public func reconcileScreenCaptureVerification(
        afterRestart: Bool,
        preflightWasAlreadyGranted: Bool = false
    ) async {
        guard !isShutdown, !isOnboardingBypassed else { return }
        guard permissions.screenRecording else {
            invalidateScreenVerification()
            if case .recovery = step {
                step = .recovery(missing: permissions.missingDesktopPermissions)
            }
            return
        }
        guard !isVerifyingScreenCapture else { return }

        let capturedOnboardingGen = onboardingGeneration
        let capturedVerificationGen = verificationGeneration
        isVerifyingScreenCapture = true
        defer {
            if onboardingGeneration == capturedOnboardingGen
                && verificationGeneration == capturedVerificationGen {
                isVerifyingScreenCapture = false
            }
        }

        let result = await liveScreenCaptureVerifier()

        guard !isShutdown,
              onboardingGeneration == capturedOnboardingGen,
              verificationGeneration == capturedVerificationGen else {
            return
        }
        isVerifyingScreenCapture = false

        let latestStatus = statusProvider()
        permissions = latestStatus
        microphoneAuthStatus = microphoneAuthStatusProvider()
        state.permissions = latestStatus

        guard latestStatus.screenRecording else {
            invalidateScreenVerification()
            let missing = latestStatus.missingDesktopPermissions
            if case .recovery = step {
                step = .recovery(missing: missing.isEmpty ? [.screenRecording] : missing)
            }
            return
        }

        switch result {
        case .verified:
            screenCaptureVerified = true
            screenCaptureRecoveryMessage = nil
            lastScreenCaptureErrorCode = nil
            userDefaults.removeObject(forKey: Self.screenRestartAttemptCountKey)
            advanceAfterDesktopPermissionChange(fromRecoveryOrRestart: afterRestart || isRecoveryStep)

        case .denied(let errorCode):
            invalidateScreenVerification()
            lastScreenCaptureErrorCode = errorCode
            if afterRestart
                || autoScreenRelaunchCount >= Self.maxAutoScreenRelaunches
                || preflightWasAlreadyGranted {
                screenCaptureRecoveryMessage = Self.staleScreenRecordingRecoveryMessage
                var missing = latestStatus.missingDesktopPermissions
                missing.insert(.screenRecording)
                step = .recovery(missing: missing)
            } else {
                settingsCoordinator.stopGuiding()
                step = .screenRestartPending
            }

        case .noDisplay, .unavailable:
            invalidateScreenVerification()
            screenCaptureRecoveryMessage = Self.unavailableScreenRecordingRecoveryMessage
            var missing = latestStatus.missingDesktopPermissions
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
        let screenWasRevoked = previousStatus.screenRecording && !newStatus.screenRecording
        let micWasRevoked = previousStatus.microphone && !newStatus.microphone

        if screenWasRevoked {
            invalidateScreenVerification()
        }

        if isOnboardingBypassed {
            if micWasRevoked {
                onMicrophoneRevoked?()
            }
            return
        }

        switch step {
        case .running:
            if !newStatus.canControlDesktop {
                if !newStatus.screenRecording {
                    invalidateScreenVerification()
                }
                enterRecoveryForRevocation(
                    missing: newStatus.missingDesktopPermissions,
                    recoveryMessage: nil
                )
            } else if micWasRevoked {
                onMicrophoneRevoked?()
            }

        case .verifying:
            if !newStatus.canControlDesktop {
                invalidateScreenVerification()
                enterRecoveryForRevocation(
                    missing: newStatus.missingDesktopPermissions,
                    recoveryMessage: nil
                )
            }

        case .corePermissions:
            if !newStatus.screenRecording {
                invalidateScreenVerification()
                return
            }
            if !screenCaptureVerified {
                if screenPreflightFlippedOn || didOpenScreenRecordingSettings {
                    scheduleVerificationTask { [weak self] in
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
                invalidateScreenVerification()
                step = .corePermissions
            }

        case .recovery:
            if !newStatus.screenRecording {
                invalidateScreenVerification()
                let missing = newStatus.missingDesktopPermissions
                if !missing.isEmpty {
                    step = .recovery(missing: missing)
                }
                return
            }
            if !screenCaptureVerified {
                if screenPreflightFlippedOn {
                    scheduleVerificationTask { [weak self] in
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
            if !newStatus.canControlDesktop {
                if !newStatus.screenRecording {
                    invalidateScreenVerification()
                }
                step = .recovery(missing: newStatus.missingDesktopPermissions)
                monitor.startOnboardingPolling()
                return
            }
            if newStatus.microphone {
                voiceSkippedForTextOnly = false
                settingsCoordinator.stopGuiding()
                step = .ready
            }

        case .ready:
            if !newStatus.canControlDesktop {
                if !newStatus.screenRecording {
                    invalidateScreenVerification()
                }
                step = .recovery(missing: newStatus.missingDesktopPermissions)
                monitor.startOnboardingPolling()
                return
            }
            if micWasRevoked {
                onMicrophoneRevoked?()
            }

        case .installLocationRequired, .welcome:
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
        guard !isOnboardingBypassed else { return }
        let shouldClearVerified = isVerifyingScreenCapture
            || !screenCaptureVerified
            || missing.contains(.screenRecording)
        invalidateScreenVerification(clearVerifiedFlag: shouldClearVerified)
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
