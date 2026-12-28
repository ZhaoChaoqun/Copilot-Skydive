import AppKit
import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import XCTest
@testable import CopilotSkydive

final class PermissionOnboardingTests: XCTestCase {

    // MARK: - Helpers

    @MainActor
    private func makeIsolatedFixtures() throws -> (state: AppState, defaults: UserDefaults, cleanup: () -> Void) {
        let suiteName = "skydive.permissions.test.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let state = AppState(userDefaults: defaults)
        return (state, defaults, { defaults.removePersistentDomain(forName: suiteName) })
    }

    private func stableAppAssessment(
        path: String = "/Applications/Copilot Skydive.app"
    ) -> InstallLocationAssessment {
        InstallLocationAssessment(
            isStableApplicationLocation: true,
            isAppTranslocated: false,
            isReadOnlyVolumeOrDMG: false,
            bundlePath: path
        )
    }

    // MARK: - 1. PermissionStatus & MacOSPermissionEra & InstallLocationAssessment

    func testPermissionStatusSeparatesDesktopControlFromVoiceCapability() {
        let textOnly = PermissionStatus(accessibility: true, screenRecording: true, microphone: false)
        XCTAssertTrue(textOnly.canControlDesktop)
        XCTAssertFalse(textOnly.canUseVoice)
        XCTAssertFalse(textOnly.allGranted)
        XCTAssertTrue(textOnly.missingDesktopPermissions.isEmpty)

        let voiceOnly = PermissionStatus(accessibility: false, screenRecording: true, microphone: true)
        XCTAssertFalse(voiceOnly.canControlDesktop)
        XCTAssertTrue(voiceOnly.canUseVoice)
        XCTAssertFalse(voiceOnly.allGranted)
        XCTAssertEqual(voiceOnly.missingDesktopPermissions, [.accessibility])

        let all = PermissionStatus(accessibility: true, screenRecording: true, microphone: true)
        XCTAssertTrue(all.canControlDesktop)
        XCTAssertTrue(all.canUseVoice)
        XCTAssertTrue(all.allGranted)
    }

    func testMacOSPermissionEraClassification() {
        XCTAssertEqual(
            MacOSPermissionEra.classify(OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0)),
            .legacy15To26
        )
        XCTAssertTrue(MacOSPermissionEra.legacy15To26.supportsDirectAppDrop)

        XCTAssertEqual(
            MacOSPermissionEra.classify(OperatingSystemVersion(majorVersion: 26, minorVersion: 4, patchVersion: 1)),
            .legacy15To26
        )

        XCTAssertEqual(
            MacOSPermissionEra.classify(OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)),
            .deviceControl270To272
        )
        XCTAssertEqual(
            MacOSPermissionEra.classify(OperatingSystemVersion(majorVersion: 27, minorVersion: 1, patchVersion: 0)),
            .deviceControl270To272
        )
        XCTAssertEqual(
            MacOSPermissionEra.classify(OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 9)),
            .deviceControl270To272
        )
        XCTAssertTrue(MacOSPermissionEra.deviceControl270To272.supportsDirectAppDrop)

        XCTAssertEqual(
            MacOSPermissionEra.classify(OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)),
            .autonomousControl273Plus
        )
        XCTAssertEqual(
            MacOSPermissionEra.classify(OperatingSystemVersion(majorVersion: 27, minorVersion: 4, patchVersion: 0)),
            .autonomousControl273Plus
        )
        XCTAssertEqual(
            MacOSPermissionEra.classify(OperatingSystemVersion(majorVersion: 28, minorVersion: 0, patchVersion: 0)),
            .autonomousControl273Plus
        )
        XCTAssertFalse(MacOSPermissionEra.autonomousControl273Plus.supportsDirectAppDrop)
    }

    func testInstallLocationAssessmentDetectsDMGTranslocationDownloadsAndStableApps() {
        let home = "/Users/tester"

        let systemApps = InstallLocationAssessment.assess(
            bundlePath: "/Applications/Copilot Skydive.app",
            homeDirectory: home,
            isVolumeReadOnly: { _ in false }
        )
        XCTAssertTrue(systemApps.isStableApplicationLocation)
        XCTAssertFalse(systemApps.isAppTranslocated)
        XCTAssertFalse(systemApps.isReadOnlyVolumeOrDMG)
        XCTAssertFalse(systemApps.requiresMoveToApplications)

        let userApps = InstallLocationAssessment.assess(
            bundlePath: "/Users/tester/Applications/Copilot Skydive.app",
            homeDirectory: home,
            isVolumeReadOnly: { _ in false }
        )
        XCTAssertTrue(userApps.isStableApplicationLocation)
        XCTAssertFalse(userApps.requiresMoveToApplications)

        let dmgMount = InstallLocationAssessment.assess(
            bundlePath: "/Volumes/Copilot Skydive/Copilot Skydive.app",
            homeDirectory: home,
            isVolumeReadOnly: { _ in true }
        )
        XCTAssertFalse(dmgMount.isStableApplicationLocation)
        XCTAssertTrue(dmgMount.isReadOnlyVolumeOrDMG)
        XCTAssertTrue(dmgMount.requiresMoveToApplications)

        let translocated = InstallLocationAssessment.assess(
            bundlePath: "/private/var/folders/ab/cd/T/AppTranslocation/1234-5678/d/Copilot Skydive.app",
            homeDirectory: home,
            isVolumeReadOnly: { _ in false }
        )
        XCTAssertFalse(translocated.isStableApplicationLocation)
        XCTAssertTrue(translocated.isAppTranslocated)
        XCTAssertTrue(translocated.requiresMoveToApplications)

        let downloads = InstallLocationAssessment.assess(
            bundlePath: "/Users/tester/Downloads/Copilot Skydive.app",
            homeDirectory: home,
            isVolumeReadOnly: { _ in false }
        )
        XCTAssertFalse(downloads.isStableApplicationLocation)
        XCTAssertFalse(downloads.isAppTranslocated)
        XCTAssertFalse(downloads.isReadOnlyVolumeOrDMG)
        XCTAssertTrue(downloads.requiresMoveToApplications)
    }

    func testVerifyLiveScreenCaptureRespectsPreflightAndCatchesStale3801() async {
        let probeCalledWhenPreflightFalse = LockedFlag()
        let deniedByPreflight = await SkydivePermissions.verifyLiveScreenCapture(
            preflightProvider: { false },
            probe: {
                probeCalledWhenPreflightFalse.set(true)
                return .verified
            }
        )
        XCTAssertEqual(deniedByPreflight, .denied(errorCode: -3801))
        XCTAssertFalse(probeCalledWhenPreflightFalse.value, "Live probe must not execute when preflight is false")

        let staleDenied = await SkydivePermissions.verifyLiveScreenCapture(
            preflightProvider: { true },
            probe: { .denied(errorCode: -3801) }
        )
        XCTAssertEqual(staleDenied, .denied(errorCode: -3801))

        let verified = await SkydivePermissions.verifyLiveScreenCapture(
            preflightProvider: { true },
            probe: { .verified }
        )
        XCTAssertEqual(verified, .verified)
    }

    // MARK: - 2. Onboarding State Machine Transitions (Both Orders, Mic Allow & Skip, Install Location)

    @MainActor
    func testInstallLocationRequiredBlocksBeforeWelcomeUntilMovedToApplications() throws {
        let (state, defaults, cleanup) = try makeIsolatedFixtures()
        defer { cleanup() }

        var location = InstallLocationAssessment.assess(
            bundlePath: "/Volumes/Copilot Skydive/Copilot Skydive.app",
            homeDirectory: "/Users/tester",
            isVolumeReadOnly: { _ in true }
        )
        let coordinator = PermissionOnboardingCoordinator(
            state: state,
            userDefaults: defaults,
            statusProvider: { PermissionStatus(accessibility: false, screenRecording: false, microphone: false) },
            microphoneAuthStatusProvider: { .notDetermined },
            installLocationProvider: { location },
            liveScreenCaptureVerifier: { .verified }
        )
        defer { coordinator.shutdown() }

        coordinator.start(launchContext: .init())
        XCTAssertEqual(coordinator.step, .installLocationRequired(location))
        XCTAssertTrue(coordinator.isOnboardingPresented)

        location = stableAppAssessment()
        coordinator.recheckInstallLocation()
        XCTAssertEqual(coordinator.step, .welcome)
    }

    @MainActor
    func testFullOnboardingFlowScreenRecordingFirstThenAccessibilityAndMicrophoneAllowed() async throws {
        let (state, defaults, cleanup) = try makeIsolatedFixtures()
        defer { cleanup() }

        let currentPerms = LockedValue(PermissionStatus(accessibility: false, screenRecording: false, microphone: false))
        let micStatus = LockedValue<AVAuthorizationStatus>(.notDetermined)
        var becameRunningCount = 0
        var axGrantedCount = 0

        let coordinator = PermissionOnboardingCoordinator(
            state: state,
            userDefaults: defaults,
            statusProvider: { currentPerms.value },
            microphoneAuthStatusProvider: { micStatus.value },
            microphoneRequester: {
                micStatus.value = .authorized
                currentPerms.mutate { $0.microphone = true }
                return true
            },
            installLocationProvider: { self.stableAppAssessment() },
            liveScreenCaptureVerifier: { .verified }
        )
        defer { coordinator.shutdown() }
        coordinator.onBecameRunning = { becameRunningCount += 1 }
        coordinator.onAccessibilityGranted = { axGrantedCount += 1 }

        coordinator.start(launchContext: .init())
        XCTAssertEqual(coordinator.step, .welcome)

        coordinator.beginSetup()
        XCTAssertEqual(coordinator.step, .corePermissions)
        XCTAssertEqual(coordinator.highlightedCorePermission, .screenRecording)
        XCTAssertTrue(coordinator.monitor.isOnboardingPollingActive)

        // Grant Screen Recording first (no relaunch needed when live capture succeeds immediately)
        currentPerms.mutate { $0.screenRecording = true }
        coordinator.handlePermissionUpdate(currentPerms.value)
        let screenVerified = await waitUntil { await MainActor.run { coordinator.screenCaptureVerified } }
        XCTAssertTrue(screenVerified)
        XCTAssertEqual(coordinator.step, .corePermissions)
        XCTAssertEqual(coordinator.highlightedCorePermission, .accessibility)

        // Grant Accessibility second -> advances to .microphone
        currentPerms.mutate { $0.accessibility = true }
        coordinator.handlePermissionUpdate(currentPerms.value)
        XCTAssertEqual(axGrantedCount, 1)
        XCTAssertEqual(coordinator.step, .microphone)

        // Allow Microphone -> advances to .ready
        await coordinator.requestMicrophonePermission()
        XCTAssertEqual(coordinator.step, .ready)
        XCTAssertTrue(coordinator.permissions.canUseVoice)

        // Finish onboarding -> .running, persists flag, stops onboarding polling
        coordinator.completeOnboarding()
        XCTAssertEqual(coordinator.step, .running)
        XCTAssertFalse(coordinator.isOnboardingPresented)
        XCTAssertTrue(coordinator.hasCompletedOnboarding)
        XCTAssertFalse(coordinator.monitor.isOnboardingPollingActive)
        XCTAssertEqual(becameRunningCount, 1)
    }

    @MainActor
    func testFullOnboardingFlowAccessibilityFirstThenScreenRecordingAndSkipMicrophoneTextOnly() async throws {
        let (state, defaults, cleanup) = try makeIsolatedFixtures()
        defer { cleanup() }

        var currentPerms = PermissionStatus(accessibility: false, screenRecording: false, microphone: false)
        let micStatus: AVAuthorizationStatus = .notDetermined

        let coordinator = PermissionOnboardingCoordinator(
            state: state,
            userDefaults: defaults,
            statusProvider: { currentPerms },
            microphoneAuthStatusProvider: { micStatus },
            installLocationProvider: { self.stableAppAssessment() },
            liveScreenCaptureVerifier: { .verified }
        )
        defer { coordinator.shutdown() }

        coordinator.start(launchContext: .init())
        coordinator.beginSetup()
        XCTAssertEqual(coordinator.step, .corePermissions)

        // Grant Accessibility FIRST
        currentPerms.accessibility = true
        coordinator.handlePermissionUpdate(currentPerms)
        XCTAssertEqual(coordinator.step, .corePermissions)
        XCTAssertEqual(coordinator.highlightedCorePermission, .screenRecording)

        // Grant Screen Recording SECOND -> advances straight to .microphone once live capture verifies
        currentPerms.screenRecording = true
        coordinator.handlePermissionUpdate(currentPerms)
        let reachedMic = await waitUntil { await MainActor.run { coordinator.step == .microphone } }
        XCTAssertTrue(reachedMic)

        // Skip voice for text-only mode -> passes onboarding with canControlDesktop == true & canUseVoice == false
        coordinator.skipMicrophoneForTextOnly()
        XCTAssertTrue(coordinator.voiceSkippedForTextOnly)
        XCTAssertEqual(coordinator.step, .ready)

        coordinator.completeOnboarding()
        XCTAssertEqual(coordinator.step, .running)
        XCTAssertTrue(coordinator.permissions.canControlDesktop)
        XCTAssertFalse(coordinator.permissions.canUseVoice)
        XCTAssertTrue(coordinator.hasCompletedOnboarding)
    }

    @MainActor
    func testMicrophoneDeniedOpensSystemSettingsInsteadOfNativePrompt() async throws {
        let (state, defaults, cleanup) = try makeIsolatedFixtures()
        defer { cleanup() }

        var openedPanes: [PermissionKind] = []
        let nativeRequestCount = LockedValue(0)
        let settingsCoordinator = SystemSettingsAccessCoordinator(
            promptScreenRecordingAction: {},
            promptAccessibilityAction: {},
            openPaneAction: { openedPanes.append($0) },
            windowSnapshotProvider: { [] },
            systemSettingsPIDProvider: { nil },
            authDialogPIDsProvider: { [] }
        )
        let currentPerms = PermissionStatus(accessibility: true, screenRecording: true, microphone: false)
        let coordinator = PermissionOnboardingCoordinator(
            state: state,
            userDefaults: defaults,
            settingsCoordinator: settingsCoordinator,
            statusProvider: { currentPerms },
            microphoneAuthStatusProvider: { .denied },
            microphoneRequester: {
                nativeRequestCount.mutate { $0 += 1 }
                return false
            },
            installLocationProvider: { self.stableAppAssessment() },
            liveScreenCaptureVerifier: { .verified }
        )
        defer { coordinator.shutdown() }

        coordinator.start(launchContext: .init())
        coordinator.beginSetup()
        let reachedMic = await waitUntil { await MainActor.run { coordinator.step == .microphone } }
        XCTAssertTrue(reachedMic)

        await coordinator.requestMicrophonePermission()
        XCTAssertEqual(nativeRequestCount.value, 0, "Must not re-invoke native AVCaptureDevice prompt when already .denied")
        XCTAssertEqual(openedPanes, [.microphone])
    }

    // MARK: - 3. Screen Recording Relaunch Cap (Max 1 Auto-Relaunch) & Stale -3801 Recovery

    @MainActor
    func testScreenRecordingRestartPendingCapsAutomaticRelaunchAtOneAndSurfacesRecoveryOnPersistent3801() async throws {
        let (state, defaults, cleanup) = try makeIsolatedFixtures()
        defer { cleanup() }

        var currentPerms = PermissionStatus(accessibility: false, screenRecording: false, microphone: false)
        var relaunchedActions: [PermissionRelauncher.RelaunchAction] = []

        let coordinator1 = PermissionOnboardingCoordinator(
            state: state,
            userDefaults: defaults,
            statusProvider: { currentPerms },
            microphoneAuthStatusProvider: { .notDetermined },
            installLocationProvider: { self.stableAppAssessment() },
            liveScreenCaptureVerifier: { .denied(errorCode: -3801) },
            relauncher: { action in
                relaunchedActions.append(action)
                return true
            }
        )
        defer { coordinator1.shutdown() }

        coordinator1.start(launchContext: .init())
        coordinator1.beginSetup()
        XCTAssertEqual(coordinator1.step, .corePermissions)

        // User toggles Screen Recording ON in Settings -> preflight flips false -> true, live capture still -3801 until restart
        currentPerms.screenRecording = true
        coordinator1.handlePermissionUpdate(currentPerms)
        let enteredRestartPending = await waitUntil {
            await MainActor.run { coordinator1.step == .screenRestartPending }
        }
        XCTAssertTrue(enteredRestartPending)

        // Attempt #1: allowed (persists pendingScreenRestartKey & count = 1)
        XCTAssertTrue(coordinator1.requestScreenPermissionRelaunch())
        XCTAssertEqual(relaunchedActions, [.screenPermission])
        XCTAssertTrue(coordinator1.isPendingScreenPermissionRestart)

        // Attempt #2 in same flow (auto): blocked by cap = 1 -> enters recovery with exact guidance!
        XCTAssertFalse(coordinator1.requestScreenPermissionRelaunch())
        XCTAssertEqual(relaunchedActions.count, 1, "Must cap automatic Screen Recording relaunch at 1 per flow")
        XCTAssertEqual(
            coordinator1.screenCaptureRecoveryMessage,
            PermissionOnboardingCoordinator.staleScreenRecordingRecoveryMessage
        )
        if case .recovery(let missing) = coordinator1.step {
            XCTAssertTrue(missing.contains(.screenRecording))
        } else {
            XCTFail("Expected .recovery step after auto-relaunch cap reached, got \(coordinator1.step)")
        }

        // Simulate relaunched app process starting with `--skydive-after-tcc-restart` while -3801 persists
        defaults.set(true, forKey: PermissionOnboardingCoordinator.pendingScreenRestartKey)
        currentPerms = PermissionStatus(accessibility: true, screenRecording: true, microphone: false)
        var relaunchCountAfterRestart = 0

        let coordinator2 = PermissionOnboardingCoordinator(
            state: state,
            userDefaults: defaults,
            statusProvider: { currentPerms },
            microphoneAuthStatusProvider: { .notDetermined },
            installLocationProvider: { self.stableAppAssessment() },
            liveScreenCaptureVerifier: { .denied(errorCode: -3801) },
            relauncher: { _ in
                relaunchCountAfterRestart += 1
                return true
            }
        )
        defer { coordinator2.shutdown() }

        coordinator2.start(launchContext: .init(isAfterTCCRestart: true, shouldSkipOnboarding: false))
        XCTAssertFalse(
            coordinator2.isPendingScreenPermissionRestart,
            "One-shot pendingScreenPermissionRestart flag must be cleared on restart launch"
        )
        let enteredRecovery = await waitUntil {
            await MainActor.run {
                if case .recovery(let missing) = coordinator2.step {
                    return missing.contains(.screenRecording)
                }
                return false
            }
        }
        XCTAssertTrue(enteredRecovery, "Persistent -3801 after restart must enter recovery instead of looping")
        XCTAssertEqual(relaunchCountAfterRestart, 0)
        XCTAssertEqual(
            coordinator2.screenCaptureRecoveryMessage,
            PermissionOnboardingCoordinator.staleScreenRecordingRecoveryMessage
        )
    }

    @MainActor
    func testStaleScreenRecordingPreflightTrueWith3801NeverFalselySucceeds() async throws {
        let (state, defaults, cleanup) = try makeIsolatedFixtures()
        defer { cleanup() }

        // Preflight reports true (stale wrong-copy TCC), yet live capture returns -3801
        let stalePerms = PermissionStatus(accessibility: true, screenRecording: true, microphone: true)
        let coordinator = PermissionOnboardingCoordinator(
            state: state,
            userDefaults: defaults,
            statusProvider: { stalePerms },
            microphoneAuthStatusProvider: { .authorized },
            installLocationProvider: { self.stableAppAssessment() },
            liveScreenCaptureVerifier: { .denied(errorCode: -3801) }
        )
        defer { coordinator.shutdown() }

        coordinator.start(launchContext: .init())
        coordinator.beginSetup()

        let caughtStale = await waitUntil {
            await MainActor.run {
                if case .recovery(let missing) = coordinator.step {
                    return missing.contains(.screenRecording)
                        && !coordinator.screenCaptureVerified
                        && coordinator.screenCaptureRecoveryMessage == PermissionOnboardingCoordinator.staleScreenRecordingRecoveryMessage
                }
                return false
            }
        }
        XCTAssertTrue(caughtStale, "Stale preflight == true with live -3801 must enter recovery guidance, never .ready/.running")
    }

    @MainActor
    func testAfterTCCRestartWithVerifiedCaptureSeamlesslyAdvances() async throws {
        let (state, defaults, cleanup) = try makeIsolatedFixtures()
        defer { cleanup() }

        defaults.set(true, forKey: PermissionOnboardingCoordinator.pendingScreenRestartKey)
        let perms = PermissionStatus(accessibility: true, screenRecording: true, microphone: false)
        let coordinator = PermissionOnboardingCoordinator(
            state: state,
            userDefaults: defaults,
            statusProvider: { perms },
            microphoneAuthStatusProvider: { .notDetermined },
            installLocationProvider: { self.stableAppAssessment() },
            liveScreenCaptureVerifier: { .verified }
        )
        defer { coordinator.shutdown() }

        coordinator.start(launchContext: .init(isAfterTCCRestart: true, shouldSkipOnboarding: false))
        let advancedToMic = await waitUntil {
            await MainActor.run {
                coordinator.step == .microphone && coordinator.screenCaptureVerified
            }
        }
        XCTAssertTrue(advancedToMic, "Verified screen capture after --skydive-after-tcc-restart must advance seamlessly")
        XCTAssertNil(coordinator.screenCaptureRecoveryMessage)
    }

    // MARK: - 4. Mid-Session Revocation & Returning Onboarded User & QA/Skip Bypass

    @MainActor
    func testMidSessionRevocationStopsActiveWorkAndRecoversCleanlyWithoutReplay() async throws {
        let (state, defaults, cleanup) = try makeIsolatedFixtures()
        defer { cleanup() }

        defaults.set(true, forKey: PermissionOnboardingCoordinator.onboardingCompletedKey)
        var currentPerms = PermissionStatus(accessibility: true, screenRecording: true, microphone: true)
        var stopActiveWorkCount = 0
        var becameRunningCount = 0

        let coordinator = PermissionOnboardingCoordinator(
            state: state,
            userDefaults: defaults,
            statusProvider: { currentPerms },
            microphoneAuthStatusProvider: { .authorized },
            installLocationProvider: { self.stableAppAssessment() },
            liveScreenCaptureVerifier: { .verified }
        )
        defer { coordinator.shutdown() }
        coordinator.onRevocationStopActiveWork = { stopActiveWorkCount += 1 }
        coordinator.onBecameRunning = { becameRunningCount += 1 }

        // Returning onboarded user enters `.verifying` first, then transitions to `.running` once live probe succeeds.
        coordinator.start(launchContext: .init())
        XCTAssertEqual(coordinator.step, .verifying)
        XCTAssertEqual(becameRunningCount, 0, "Must not enter .running before live 1-frame capture verifies")

        let enteredRunning = await waitUntil { await MainActor.run { coordinator.step == .running } }
        XCTAssertTrue(enteredRunning)
        XCTAssertFalse(coordinator.isOnboardingPresented)
        XCTAssertTrue(coordinator.screenCaptureVerified)
        XCTAssertEqual(becameRunningCount, 1)

        // Revoke Accessibility mid-session -> stops voice/capture cleanly & enters .recovery
        currentPerms.accessibility = false
        coordinator.handlePermissionUpdate(currentPerms)
        XCTAssertEqual(stopActiveWorkCount, 1)
        XCTAssertEqual(coordinator.step, .recovery(missing: [.accessibility]))
        XCTAssertTrue(coordinator.isOnboardingPresented)
        XCTAssertTrue(coordinator.monitor.isOnboardingPollingActive)

        // Restore Accessibility -> returns straight to .running
        currentPerms.accessibility = true
        coordinator.handlePermissionUpdate(currentPerms)
        XCTAssertEqual(coordinator.step, .running)
        XCTAssertFalse(coordinator.isOnboardingPresented)
        XCTAssertFalse(coordinator.monitor.isOnboardingPollingActive)
        XCTAssertEqual(becameRunningCount, 2)
    }

    @MainActor
    func testReturningUserStaysInVerifyingUntilLiveCaptureSucceedsAndRecoversOn3801WithoutCallingOnBecameRunning() async throws {
        let (state, defaults, cleanup) = try makeIsolatedFixtures()
        defer { cleanup() }

        defaults.set(true, forKey: PermissionOnboardingCoordinator.onboardingCompletedKey)
        let probeGate = AsyncProbeGate()
        var becameRunningCount = 0

        let coordinator = PermissionOnboardingCoordinator(
            state: state,
            userDefaults: defaults,
            statusProvider: { PermissionStatus(accessibility: true, screenRecording: true, microphone: true) },
            microphoneAuthStatusProvider: { .authorized },
            installLocationProvider: { self.stableAppAssessment() },
            liveScreenCaptureVerifier: { await probeGate.wait() }
        )
        defer { coordinator.shutdown() }
        coordinator.onBecameRunning = { becameRunningCount += 1 }

        coordinator.start(launchContext: .init())
        let startedVerifying = await waitUntil { await MainActor.run { coordinator.isVerifyingScreenCapture } }
        XCTAssertTrue(startedVerifying)
        XCTAssertEqual(coordinator.step, .verifying)
        XCTAssertFalse(coordinator.screenCaptureVerified)
        XCTAssertEqual(becameRunningCount, 0)

        // Resolve live capture with stale -3801 -> must transition to `.recovery` and NEVER call onBecameRunning
        probeGate.resolve(.denied(errorCode: -3801))
        let enteredRecovery = await waitUntil {
            await MainActor.run {
                if case .recovery(let missing) = coordinator.step {
                    return missing.contains(.screenRecording)
                }
                return false
            }
        }
        XCTAssertTrue(enteredRecovery)
        XCTAssertFalse(coordinator.screenCaptureVerified)
        XCTAssertEqual(becameRunningCount, 0)
        XCTAssertEqual(
            coordinator.screenCaptureRecoveryMessage,
            PermissionOnboardingCoordinator.staleScreenRecordingRecoveryMessage
        )
    }

    @MainActor
    func testReturningUserUnavailableCaptureDoesNotFalselyMarkVerifiedOrEnterRunning() async throws {
        let (state, defaults, cleanup) = try makeIsolatedFixtures()
        defer { cleanup() }

        defaults.set(true, forKey: PermissionOnboardingCoordinator.onboardingCompletedKey)
        var becameRunningCount = 0

        let coordinator = PermissionOnboardingCoordinator(
            state: state,
            userDefaults: defaults,
            statusProvider: { PermissionStatus(accessibility: true, screenRecording: true, microphone: true) },
            microphoneAuthStatusProvider: { .authorized },
            installLocationProvider: { self.stableAppAssessment() },
            liveScreenCaptureVerifier: { .unavailable }
        )
        defer { coordinator.shutdown() }
        coordinator.onBecameRunning = { becameRunningCount += 1 }

        coordinator.start(launchContext: .init())
        let settled = await waitUntil { await MainActor.run { coordinator.step != .verifying } }
        XCTAssertTrue(settled)
        XCTAssertFalse(coordinator.screenCaptureVerified, "Unavailable capture must NEVER mark screenCaptureVerified = true")
        XCTAssertEqual(becameRunningCount, 0, "Unavailable capture must NEVER enter .running")
        if case .recovery(let missing) = coordinator.step {
            XCTAssertTrue(missing.contains(.screenRecording))
        } else {
            XCTFail("Expected .recovery when returning user probe returns .unavailable, got \(coordinator.step)")
        }
    }

    @MainActor
    func testStaleAsyncCaptureProbeAcrossResetAndRevocationIsIgnoredByGeneration() async throws {
        let (state, defaults, cleanup) = try makeIsolatedFixtures()
        defer { cleanup() }

        // Case A: Stale probe ignored across resetOnboardingOnly()
        let resetGate = AsyncProbeGate()
        let permsA = LockedValue(PermissionStatus(accessibility: true, screenRecording: true, microphone: true))
        let coordinatorA = PermissionOnboardingCoordinator(
            state: state,
            userDefaults: defaults,
            statusProvider: { permsA.value },
            microphoneAuthStatusProvider: { .authorized },
            installLocationProvider: { self.stableAppAssessment() },
            liveScreenCaptureVerifier: { await resetGate.wait() }
        )
        defer { coordinatorA.shutdown() }

        coordinatorA.start(launchContext: .init())
        coordinatorA.beginSetup()
        let probeStartedA = await waitUntil { await MainActor.run { coordinatorA.isVerifyingScreenCapture } }
        XCTAssertTrue(probeStartedA)

        let genBeforeReset = coordinatorA.onboardingGeneration
        coordinatorA.resetOnboardingOnly()
        XCTAssertGreaterThan(coordinatorA.onboardingGeneration, genBeforeReset)
        XCTAssertEqual(coordinatorA.step, .welcome)

        // Late `.verified` result from pre-reset probe must be discarded completely
        resetGate.resolve(.verified)
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(coordinatorA.step, .welcome)
        XCTAssertFalse(coordinatorA.screenCaptureVerified)

        // Case B: Stale probe ignored across mid-flight Screen Recording revocation
        let revokeGate = AsyncProbeGate()
        let permsB = LockedValue(PermissionStatus(accessibility: true, screenRecording: false, microphone: false))
        let coordinatorB = PermissionOnboardingCoordinator(
            state: state,
            userDefaults: defaults,
            statusProvider: { permsB.value },
            microphoneAuthStatusProvider: { .notDetermined },
            installLocationProvider: { self.stableAppAssessment() },
            liveScreenCaptureVerifier: { await revokeGate.wait() }
        )
        defer { coordinatorB.shutdown() }

        coordinatorB.start(launchContext: .init())
        coordinatorB.beginSetup()
        permsB.mutate { $0.screenRecording = true }
        coordinatorB.handlePermissionUpdate(permsB.value)
        let probeStartedB = await waitUntil { await MainActor.run { coordinatorB.isVerifyingScreenCapture } }
        XCTAssertTrue(probeStartedB)

        let verGenBeforeRevoke = coordinatorB.verificationGeneration
        permsB.mutate { $0.screenRecording = false }
        coordinatorB.handlePermissionUpdate(permsB.value)
        XCTAssertGreaterThan(coordinatorB.verificationGeneration, verGenBeforeRevoke)

        revokeGate.resolve(.verified)
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(coordinatorB.step, .corePermissions)
        XCTAssertFalse(coordinatorB.screenCaptureVerified, "Revoked screen permission must discard stale .verified probe")

        // Case C: Screen Recording revoked while in .microphone / .ready invalidates verification immediately
        let permsC = LockedValue(PermissionStatus(accessibility: true, screenRecording: true, microphone: false))
        let coordinatorC = PermissionOnboardingCoordinator(
            state: state,
            userDefaults: defaults,
            statusProvider: { permsC.value },
            microphoneAuthStatusProvider: { .notDetermined },
            installLocationProvider: { self.stableAppAssessment() },
            liveScreenCaptureVerifier: { .verified }
        )
        defer { coordinatorC.shutdown() }

        coordinatorC.start(launchContext: .init())
        coordinatorC.beginSetup()
        let reachedMic = await waitUntil { await MainActor.run { coordinatorC.step == .microphone } }
        XCTAssertTrue(reachedMic)
        XCTAssertTrue(coordinatorC.screenCaptureVerified)

        permsC.mutate { $0.screenRecording = false }
        coordinatorC.handlePermissionUpdate(permsC.value)
        XCTAssertFalse(coordinatorC.screenCaptureVerified)
        XCTAssertEqual(coordinatorC.step, .recovery(missing: [.screenRecording]))
    }

    @MainActor
    func testStandaloneMicrophoneRevocationFiresCallbackWithoutEnteringRecovery() async throws {
        let (state, defaults, cleanup) = try makeIsolatedFixtures()
        defer { cleanup() }

        defaults.set(true, forKey: PermissionOnboardingCoordinator.onboardingCompletedKey)
        var currentPerms = PermissionStatus(accessibility: true, screenRecording: true, microphone: true)
        var micRevokedCount = 0
        var stopAllCount = 0

        let coordinator = PermissionOnboardingCoordinator(
            state: state,
            userDefaults: defaults,
            statusProvider: { currentPerms },
            microphoneAuthStatusProvider: { currentPerms.microphone ? .authorized : .denied },
            installLocationProvider: { self.stableAppAssessment() },
            liveScreenCaptureVerifier: { .verified }
        )
        defer { coordinator.shutdown() }
        coordinator.onMicrophoneRevoked = { micRevokedCount += 1 }
        coordinator.onRevocationStopActiveWork = { stopAllCount += 1 }

        coordinator.start(launchContext: .init())
        let running = await waitUntil { await MainActor.run { coordinator.step == .running } }
        XCTAssertTrue(running)

        // Revoke Microphone while Accessibility + Screen Recording remain granted
        currentPerms.microphone = false
        coordinator.handlePermissionUpdate(currentPerms)

        XCTAssertEqual(micRevokedCount, 1, "Standalone mic revocation must invoke onMicrophoneRevoked")
        XCTAssertEqual(stopAllCount, 0, "Standalone mic revocation must not trigger full desktop recovery teardown")
        XCTAssertEqual(coordinator.step, .running, "Text-only mode must remain .running when mic is revoked")
        XCTAssertFalse(coordinator.isOnboardingPresented)
        XCTAssertTrue(coordinator.permissions.canControlDesktop)
        XCTAssertFalse(coordinator.permissions.canUseVoice)
    }

    @MainActor
    func testSkipOnboardingEnvironmentAndQAControlSocketBypassPersistsOnRuntime3801() throws {
        let envSkip = PermissionRelauncher.LaunchContext.parse(
            arguments: ["CopilotSkydive"],
            environment: ["SKYDIVE_SKIP_ONBOARDING": "1"]
        )
        XCTAssertTrue(envSkip.shouldSkipOnboarding)
        XCTAssertFalse(envSkip.isAfterTCCRestart)

        let qaSocketSkip = PermissionRelauncher.LaunchContext.parse(
            arguments: ["CopilotSkydive", "--qa-control-socket", "/tmp/qa.sock"],
            environment: [:]
        )
        XCTAssertTrue(qaSocketSkip.shouldSkipOnboarding)

        let afterRestart = PermissionRelauncher.LaunchContext.parse(
            arguments: ["CopilotSkydive", "--skydive-after-tcc-restart"],
            environment: [:]
        )
        XCTAssertTrue(afterRestart.isAfterTCCRestart)
        XCTAssertFalse(afterRestart.shouldSkipOnboarding)

        let (state, defaults, cleanup) = try makeIsolatedFixtures()
        defer { cleanup() }

        var becameRunning = false
        var presentedOnboarding = false
        let coordinator = PermissionOnboardingCoordinator(
            state: state,
            userDefaults: defaults,
            statusProvider: { PermissionStatus(accessibility: false, screenRecording: false, microphone: false) },
            installLocationProvider: {
                InstallLocationAssessment(
                    isStableApplicationLocation: false,
                    isAppTranslocated: true,
                    isReadOnlyVolumeOrDMG: false,
                    bundlePath: "/private/var/folders/AppTranslocation/Copilot Skydive.app"
                )
            }
        )
        defer { coordinator.shutdown() }
        coordinator.onBecameRunning = { becameRunning = true }
        coordinator.onPresentOnboarding = { presentedOnboarding = true }

        coordinator.start(launchContext: qaSocketSkip)
        XCTAssertEqual(coordinator.step, .running)
        XCTAssertTrue(coordinator.isOnboardingBypassed)
        XCTAssertFalse(coordinator.isOnboardingPresented)
        XCTAssertTrue(becameRunning)

        // Runtime -3801 during QA bypass must record error code without popping onboarding/recovery UI
        coordinator.handleRuntimePermissionFailure(kind: .screenRecording, errorCode: -3801)
        XCTAssertEqual(coordinator.lastScreenCaptureErrorCode, -3801)
        XCTAssertEqual(coordinator.step, .running)
        XCTAssertFalse(coordinator.isOnboardingPresented)
        XCTAssertFalse(presentedOnboarding)
    }

    func testClassifyScreenCaptureErrorDistinguishes3801DeniedFrom3803Unavailable() {
        let userDeclined = NSError(
            domain: "com.apple.ScreenCaptureKit.SCStreamErrorDomain",
            code: -3801
        )
        XCTAssertEqual(
            SkydivePermissions.classifyScreenCaptureError(userDeclined),
            .denied(errorCode: -3801)
        )

        let failedToStart = NSError(
            domain: "com.apple.ScreenCaptureKit.SCStreamErrorDomain",
            code: -3803
        )
        XCTAssertEqual(
            SkydivePermissions.classifyScreenCaptureError(failedToStart),
            .unavailable,
            "Non-permission SCStreamErrorDomain code -3803 must classify as .unavailable, not .denied"
        )

        let unrelatedDomain3801 = NSError(
            domain: "com.example.UnrelatedDomain",
            code: -3801
        )
        XCTAssertEqual(
            SkydivePermissions.classifyScreenCaptureError(unrelatedDomain3801),
            .unavailable,
            "Unrelated error domain sharing code -3801 must not be misclassified as Screen Recording .denied"
        )
    }

    @MainActor
    func testAccessibilityFailureMidVerificationResetsInFlightFlagSoRecoveryVerificationSucceeds() async throws {
        let (state, defaults, cleanup) = try makeIsolatedFixtures()
        defer { cleanup() }

        defaults.set(true, forKey: PermissionOnboardingCoordinator.onboardingCompletedKey)
        let firstProbeGate = AsyncProbeGate()
        let probeCallCount = LockedValue(0)
        var currentPerms = PermissionStatus(accessibility: true, screenRecording: true, microphone: true)

        let coordinator = PermissionOnboardingCoordinator(
            state: state,
            userDefaults: defaults,
            statusProvider: { currentPerms },
            microphoneAuthStatusProvider: { .authorized },
            installLocationProvider: { self.stableAppAssessment() },
            liveScreenCaptureVerifier: {
                let idx = probeCallCount.mutateAndReturn { count -> Int in
                    count += 1
                    return count
                }
                if idx == 1 {
                    return await firstProbeGate.wait()
                }
                return .verified
            }
        )
        defer { coordinator.shutdown() }

        coordinator.start(launchContext: .init())
        let verifyingStarted = await waitUntil { await MainActor.run { coordinator.isVerifyingScreenCapture } }
        XCTAssertTrue(verifyingStarted)
        XCTAssertEqual(coordinator.step, .verifying)

        // Accessibility failure mid-verification must cancel/invalidate the in-flight probe and reset isVerifyingScreenCapture
        currentPerms.accessibility = false
        coordinator.handleRuntimePermissionFailure(kind: .accessibility)
        XCTAssertFalse(coordinator.isVerifyingScreenCapture, "Entering .recovery mid-verification must reset isVerifyingScreenCapture")
        XCTAssertEqual(coordinator.step, .recovery(missing: [.accessibility]))

        // Even if the superseded first probe resolves later, it must be ignored without corrupting state
        firstProbeGate.resolve(.denied(errorCode: -3801))
        try await Task.sleep(nanoseconds: 40_000_000)

        // Restore Accessibility & trigger recovery re-check -> subsequent verification MUST run and succeed into .running
        currentPerms.accessibility = true
        coordinator.refreshPermissionsNow()
        let recovered = await waitUntil {
            await MainActor.run { coordinator.step == .running && coordinator.screenCaptureVerified }
        }
        XCTAssertTrue(recovered, "Subsequent recovery verification must run cleanly and transition to .running")
        XCTAssertGreaterThanOrEqual(probeCallCount.value, 2)
    }

    // MARK: - 5. CGWindowList Resolver, Coordinate Flip, Dock Placement & Auth Dialog Dodge

    func testCGWindowListMainWindowResolverPicksLargestLayerZeroWindowWithoutWindowName() {
        let settingsPID: pid_t = 4200
        let otherPID: pid_t = 9999

        let windows: [SystemSettingsAccessCoordinator.WindowSnapshot] = [
            // Another app's huge window (must ignore)
            .init(windowNumber: 1, ownerPID: otherPID, layer: 0, boundsCG: CGRect(x: 0, y: 0, width: 1400, height: 900)),
            // System Settings menu/popover at layer 25 (must ignore)
            .init(windowNumber: 2, ownerPID: settingsPID, layer: 25, boundsCG: CGRect(x: 100, y: 100, width: 800, height: 600)),
            // System Settings tiny tooltip/accessory (must ignore: < 480x360)
            .init(windowNumber: 3, ownerPID: settingsPID, layer: 0, boundsCG: CGRect(x: 150, y: 150, width: 320, height: 200)),
            // System Settings offscreen window (must ignore)
            .init(windowNumber: 4, ownerPID: settingsPID, layer: 0, boundsCG: CGRect(x: 100, y: 100, width: 900, height: 700), isOnScreen: false),
            // System Settings invisible alpha=0 window (must ignore)
            .init(windowNumber: 5, ownerPID: settingsPID, layer: 0, boundsCG: CGRect(x: 100, y: 100, width: 900, height: 700), alpha: 0.0),
            // Smaller valid System Settings subwindow
            .init(windowNumber: 6, ownerPID: settingsPID, layer: 0, boundsCG: CGRect(x: 200, y: 120, width: 520, height: 400)),
            // Main System Settings window (largest valid layer-0 rect)
            .init(windowNumber: 7, ownerPID: settingsPID, layer: 0, boundsCG: CGRect(x: 300, y: 140, width: 715, height: 580))
        ]

        let resolved = SystemSettingsAccessCoordinator.resolveMainWindowRectCG(
            from: windows,
            systemSettingsPID: settingsPID
        )
        XCTAssertEqual(resolved, CGRect(x: 300, y: 140, width: 715, height: 580))

        // Flip CG top-left (y=140, h=580 -> maxY=720) to AppKit bottom-left on 982pt tall primary screen:
        // AppKit y = 982 - 720 = 262
        let flipped = SystemSettingsAccessCoordinator.cgRectToAppKit(
            CGRect(x: 300, y: 140, width: 715, height: 580),
            primaryScreenHeight: 982
        )
        XCTAssertEqual(flipped, CGRect(x: 300, y: 262, width: 715, height: 580))
    }

    func testGuideDockPlacementPrefersBelowWithRightLeftAndAboveFallbacks() {
        let visibleFrame = CGRect(x: 0, y: 70, width: 1440, height: 875) // Dock 70pt at bottom
        let panelSize = CGSize(width: 440, height: 152)

        // 1. Plenty of space below -> docks 8pt directly below System Settings
        let centeredSettings = CGRect(x: 360, y: 320, width: 715, height: 540)
        let below = SystemSettingsAccessCoordinator.computeDockPlacement(
            settingsRectAppKit: centeredSettings,
            panelSize: panelSize,
            screenVisibleFrameAppKit: visibleFrame
        )
        XCTAssertEqual(below.edge, .below)
        XCTAssertEqual(below.panelFrameAppKit.maxY, centeredSettings.minY - 8, accuracy: 0.5)

        // 2. Settings touching bottom Dock on left side -> falls back to .right
        let bottomLeftSettings = CGRect(x: 40, y: 80, width: 715, height: 540)
        let right = SystemSettingsAccessCoordinator.computeDockPlacement(
            settingsRectAppKit: bottomLeftSettings,
            panelSize: panelSize,
            screenVisibleFrameAppKit: visibleFrame
        )
        XCTAssertEqual(right.edge, .right)
        XCTAssertEqual(right.panelFrameAppKit.minX, bottomLeftSettings.maxX + 8, accuracy: 0.5)

        // 3. Settings touching bottom-right corner -> falls back to .left
        let bottomRightSettings = CGRect(x: 700, y: 80, width: 715, height: 540)
        let left = SystemSettingsAccessCoordinator.computeDockPlacement(
            settingsRectAppKit: bottomRightSettings,
            panelSize: panelSize,
            screenVisibleFrameAppKit: visibleFrame
        )
        XCTAssertEqual(left.edge, .left)
        XCTAssertEqual(left.panelFrameAppKit.maxX, bottomRightSettings.minX - 8, accuracy: 0.5)

        // 4. Settings wide & touching bottom -> falls back to .above
        let fullWidthBottomSettings = CGRect(x: 120, y: 80, width: 1200, height: 540)
        let above = SystemSettingsAccessCoordinator.computeDockPlacement(
            settingsRectAppKit: fullWidthBottomSettings,
            panelSize: panelSize,
            screenVisibleFrameAppKit: visibleFrame
        )
        XCTAssertEqual(above.edge, .above)
        XCTAssertGreaterThanOrEqual(above.panelFrameAppKit.minY, visibleFrame.minY)
        XCTAssertLessThanOrEqual(above.panelFrameAppKit.maxY, visibleFrame.maxY)
    }

    @MainActor
    func testAuthenticationDialogDetectionDodgesAndTriggersImmediateRecheckOnDismissal() {
        let settingsPID: pid_t = 5000
        let authPID: pid_t = 6000
        let otherAppPID: pid_t = 7000
        let ownPID: pid_t = 8000
        var authPresent = false
        var frontmostPID: pid_t = settingsPID
        var occludingWindowPresent = false
        var authDismissedCallbackCount = 0

        let guideController = PermissionGuidePanelController()
        let coordinator = SystemSettingsAccessCoordinator(
            guidePanelController: guideController,
            promptScreenRecordingAction: {},
            promptAccessibilityAction: {},
            openPaneAction: { _ in },
            windowSnapshotProvider: {
                var list: [SystemSettingsAccessCoordinator.WindowSnapshot] = []
                if occludingWindowPresent {
                    list.append(
                        .init(windowNumber: 12, ownerPID: otherAppPID, layer: 0, boundsCG: CGRect(x: 180, y: 100, width: 900, height: 650))
                    )
                }
                list.append(
                    .init(windowNumber: 10, ownerPID: settingsPID, layer: 0, boundsCG: CGRect(x: 200, y: 120, width: 720, height: 560))
                )
                if authPresent {
                    list.append(
                        .init(windowNumber: 11, ownerPID: authPID, layer: 100, boundsCG: CGRect(x: 420, y: 240, width: 360, height: 220))
                    )
                }
                return list
            },
            systemSettingsPIDProvider: { settingsPID },
            authDialogPIDsProvider: { [authPID] },
            frontmostApplicationPIDProvider: { frontmostPID },
            ownPID: ownPID
        )
        defer { coordinator.stopGuiding() }

        coordinator.onAuthDialogDismissed = { authDismissedCallbackCount += 1 }
        coordinator.openSettingsAndGuide(for: .screenRecording, era: .legacy15To26)
        XCTAssertTrue(guideController.panelForTesting.isVisible)
        XCTAssertTrue(guideController.arrowWindowForTesting.ignoresMouseEvents)
        XCTAssertFalse(guideController.panelForTesting.canBecomeKey)
        XCTAssertTrue(guideController.panelForTesting.styleMask.contains(.nonactivatingPanel))

        // Touch ID / SecurityAgent dialog appears -> guide panel dodges immediately
        authPresent = true
        coordinator.tickTracking()
        XCTAssertFalse(guideController.panelForTesting.isVisible)
        XCTAssertEqual(authDismissedCallbackCount, 0)

        // Auth dialog dismissed -> guide restores & immediately triggers permission re-check
        authPresent = false
        coordinator.tickTracking()
        XCTAssertTrue(guideController.panelForTesting.isVisible)
        XCTAssertEqual(authDismissedCallbackCount, 1)

        // User switches to another foreground app (e.g. Chrome/Teams) -> guide panel hides immediately
        frontmostPID = otherAppPID
        coordinator.tickTracking()
        XCTAssertFalse(guideController.panelForTesting.isVisible)

        // Returning focus to our own app (during drag/click) while System Settings is unoccluded keeps guide visible
        frontmostPID = ownPID
        coordinator.tickTracking()
        XCTAssertTrue(guideController.panelForTesting.isVisible)

        // Another normal app window occluding System Settings -> hides guide panel
        occludingWindowPresent = true
        coordinator.tickTracking()
        XCTAssertFalse(guideController.panelForTesting.isVisible)
    }

    @MainActor
    func testDraggableAppBadgeAcceptsFirstMouseAndCreatesFileURLDraggingItem() {
        let appURL = URL(fileURLWithPath: "/Applications/Copilot Skydive.app")
        let badge = DraggableAppBadgeNSView(bundleURL: appURL, appName: "Copilot Skydive")
        XCTAssertTrue(badge.acceptsFirstMouse(for: nil), "DraggableAppBadgeNSView must accept first mouse click-drag")
        let item = badge.makeDraggingItem(centeredAt: NSPoint(x: 40, y: 24))
        XCTAssertEqual(item.item as? URL, appURL)
    }

    // MARK: - 6. PermissionRelauncher Space-Safe Arguments, Fail-Closed Timeout, Single-Instance & Rollback

    func testPermissionRelauncherSafelyHandlesSpacesAndNeverCallsTCCUtilForScreenPermission() {
        let spacedPath = "/Applications/Copilot Skydive.app"
        let screenSpec = PermissionRelauncher.buildCommandSpec(
            action: .screenPermission,
            currentPID: 12345,
            appBundlePath: spacedPath,
            bundleIdentifier: "com.copilot.skydive"
        )
        XCTAssertEqual(screenSpec.executablePath, "/bin/sh")
        XCTAssertEqual(screenSpec.arguments.count, 5)
        XCTAssertEqual(screenSpec.arguments[0], "-c")
        XCTAssertEqual(screenSpec.arguments[3], "12345")
        XCTAssertEqual(screenSpec.arguments[4], spacedPath, "App path with spaces must be passed as a discrete argument")
        XCTAssertFalse(
            screenSpec.arguments[1].contains(spacedPath),
            "Shell script must reference \"$2\" instead of interpolating app path"
        )
        XCTAssertTrue(screenSpec.arguments[1].contains("--skydive-after-tcc-restart"))
        XCTAssertTrue(screenSpec.arguments[1].contains("exit 1"))
        XCTAssertFalse(
            screenSpec.arguments.joined(separator: " ").contains("tccutil"),
            ".screenPermission relaunch must NEVER invoke tccutil"
        )

        let resetSpec = PermissionRelauncher.buildCommandSpec(
            action: .resetOnboardingAndTCC,
            currentPID: 54321,
            appBundlePath: spacedPath,
            bundleIdentifier: "com.copilot.skydive"
        )
        XCTAssertEqual(resetSpec.executablePath, "/bin/sh")
        XCTAssertEqual(resetSpec.arguments.count, 6)
        XCTAssertEqual(resetSpec.arguments[3], "54321")
        XCTAssertEqual(resetSpec.arguments[4], spacedPath)
        XCTAssertEqual(resetSpec.arguments[5], "com.copilot.skydive")
        XCTAssertTrue(resetSpec.arguments[1].contains("/usr/bin/tccutil reset All \"$bundle_id\""))
        XCTAssertTrue(resetSpec.arguments[1].contains("exit 1"))
    }

    func testRelaunchScriptFailsClosedWithNonZeroExitWhenOldPIDSurvivesTimeout() throws {
        // Point at current live test process PID with maxWaitIterations = 1 (~50ms);
        // script MUST abort with exit status 1 and NEVER run `open` or `tccutil`.
        let livePID = ProcessInfo.processInfo.processIdentifier
        for action: PermissionRelauncher.RelaunchAction in [
            .screenPermission,
            .resetOnboardingAndTCC,
            .launchInstalledApp(targetPath: "/nonexistent/Copilot Skydive.app")
        ] {
            let spec = PermissionRelauncher.buildCommandSpec(
                action: action,
                currentPID: livePID,
                appBundlePath: "/nonexistent/Copilot Skydive.app",
                bundleIdentifier: "com.copilot.skydive.nonexistent",
                maxWaitIterations: 1
            )
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: spec.executablePath)
            proc.arguments = spec.arguments
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            try proc.run()
            proc.waitUntilExit()
            XCTAssertEqual(
                proc.terminationStatus,
                1,
                "Relaunch script for \(action) must fail closed (exit 1) when old PID remains alive"
            )
        }
    }

    @MainActor
    func testSingleInstanceFileLockPreventsDualInstancesAndRelaunchFailureRollsBackState() throws {
        // 1. Process-level flock prevents acquiring a second exclusive lock on the same file
        let lockURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-lock-test-\(UUID().uuidString).lock")
        defer { try? FileManager.default.removeItem(at: lockURL) }

        let firstFD = try XCTUnwrap(PermissionRelauncher.acquireInstanceFileLock(at: lockURL))
        defer {
            _ = flock(firstFD, LOCK_UN)
            close(firstFD)
        }
        XCTAssertNil(
            PermissionRelauncher.acquireInstanceFileLock(at: lockURL),
            "Second exclusive lock acquisition must fail while first instance holds the lock"
        )

        // 2. Failed Process.run() rolls back persisted pending/count & restores monitor polling
        let (state, defaults, cleanup) = try makeIsolatedFixtures()
        defer { cleanup() }

        let coordinator = PermissionOnboardingCoordinator(
            state: state,
            userDefaults: defaults,
            statusProvider: { PermissionStatus(accessibility: false, screenRecording: true, microphone: false) },
            installLocationProvider: { self.stableAppAssessment() },
            liveScreenCaptureVerifier: { .denied(errorCode: -3801) },
            relauncher: { _ in false }
        )
        defer { coordinator.shutdown() }

        coordinator.start(launchContext: .init())
        coordinator.beginSetup()
        XCTAssertFalse(coordinator.requestScreenPermissionRelaunch())
        XCTAssertFalse(coordinator.isPendingScreenPermissionRestart, "Failed relaunch must roll back pending flag")
        XCTAssertEqual(coordinator.autoScreenRelaunchCount, 0, "Failed relaunch must roll back attempt counter")
        XCTAssertTrue(coordinator.monitor.isOnboardingPollingActive, "Failed relaunch must keep onboarding polling active")

        // 3. DMG handoff invokes .launchInstalledApp with /Applications/Copilot Skydive.app
        var launchedTargets: [PermissionRelauncher.RelaunchAction] = []
        let dmgLocation = InstallLocationAssessment.assess(
            bundlePath: "/Volumes/Copilot Skydive/Copilot Skydive.app",
            homeDirectory: "/Users/tester",
            isVolumeReadOnly: { _ in true }
        )
        let dmgCoordinator = PermissionOnboardingCoordinator(
            state: state,
            userDefaults: defaults,
            statusProvider: { PermissionStatus(accessibility: false, screenRecording: false, microphone: false) },
            installLocationProvider: { dmgLocation },
            installedApplicationPathProvider: { "/Applications/Copilot Skydive.app" },
            relauncher: { action in
                launchedTargets.append(action)
                return true
            }
        )
        defer { dmgCoordinator.shutdown() }

        dmgCoordinator.start(launchContext: .init())
        XCTAssertEqual(dmgCoordinator.step, .installLocationRequired(dmgLocation))
        XCTAssertTrue(dmgCoordinator.relaunchFromInstalledApplicationsCopy())
        XCTAssertEqual(launchedTargets, [.launchInstalledApp(targetPath: "/Applications/Copilot Skydive.app")])
    }

    // MARK: - 7. MenuBar Support Submenu Confirmation & Packaging Script Contracts

    @MainActor
    func testMenuBarSupportSubmenuResetActionsAndConfirmationGuard() throws {
        _ = NSApplication.shared
        let (state, _, cleanup) = try makeIsolatedFixtures()
        defer { cleanup() }

        var openedPermissions = 0
        var resetOnboardingCount = 0
        var resetTCCCount = 0
        var confirmShouldAccept = false

        state.onOpenPermissions = { openedPermissions += 1 }
        state.onResetOnboarding = { resetOnboardingCount += 1 }
        state.onResetOnboardingAndTCC = { resetTCCCount += 1 }

        let menuBar = MenuBarController(state: state, onToggleComposer: {}, onFocusText: {})
        defer { menuBar.stop() }
        menuBar.confirmResetTCCPrompt = { confirmShouldAccept }

        let statusMenu = try XCTUnwrap(menuBar.statusMenuForTesting)
        let permsIdx = try XCTUnwrap(statusMenu.items.firstIndex(where: { $0.title == "权限设置…" }))
        statusMenu.performActionForItem(at: permsIdx)
        XCTAssertEqual(openedPermissions, 1)

        let supportMenu = try XCTUnwrap(menuBar.supportSubmenuForTesting)
        let resetOnboardingIdx = try XCTUnwrap(supportMenu.items.firstIndex(where: { $0.title == "重置首次引导" }))
        supportMenu.performActionForItem(at: resetOnboardingIdx)
        XCTAssertEqual(resetOnboardingCount, 1)
        XCTAssertEqual(resetTCCCount, 0)

        let resetTCCIdx = try XCTUnwrap(supportMenu.items.firstIndex(where: { $0.title == "重置引导与系统权限（TCC）" }))
        // User cancels confirmation -> must NOT reset TCC
        confirmShouldAccept = false
        supportMenu.performActionForItem(at: resetTCCIdx)
        XCTAssertEqual(resetTCCCount, 0)

        // User confirms -> invokes TCC reset callback
        confirmShouldAccept = true
        supportMenu.performActionForItem(at: resetTCCIdx)
        XCTAssertEqual(resetTCCCount, 1)
    }

    func testBetaPackagingScriptsMaintainDistributionAndLocalDevContracts() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // CopilotSkydiveTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // swift
            .deletingLastPathComponent() // repo root

        let buildScript = try String(
            contentsOf: repoRoot.appendingPathComponent("scripts/build_swift_app.sh"),
            encoding: .utf8
        )
        XCTAssertTrue(buildScript.contains("SKYDIVE_DISTRIBUTION_BUILD"))
        XCTAssertTrue(buildScript.contains("SKYDIVE_REQUIRE_DEVELOPER_ID"))
        XCTAssertTrue(buildScript.contains("Developer ID Application:"))
        XCTAssertTrue(buildScript.contains("--options runtime"))
        XCTAssertTrue(
            buildScript.contains("com.apple.security.device.audio-input"),
            "Hardened Runtime signing must include com.apple.security.device.audio-input entitlement"
        )
        XCTAssertTrue(buildScript.contains("--entitlements"))
        XCTAssertFalse(buildScript.contains("LSUIElement"))

        let dmgScript = try String(
            contentsOf: repoRoot.appendingPathComponent("scripts/package_beta_dmg.sh"),
            encoding: .utf8
        )
        XCTAssertTrue(dmgScript.contains("SKYDIVE_DISTRIBUTION_BUILD=1"))
        XCTAssertTrue(dmgScript.contains("pick_identity_sha1"))
        XCTAssertTrue(dmgScript.contains("is_developer_id_identity"))
        XCTAssertTrue(dmgScript.contains("ln -s /Applications"))
        XCTAssertTrue(dmgScript.contains("README-内测安装说明.txt"))
        XCTAssertTrue(dmgScript.contains("xattr -dr com.apple.quarantine"))
        XCTAssertTrue(dmgScript.contains("SKYDIVE_NOTARY_PROFILE"))
        XCTAssertTrue(dmgScript.contains("xcrun notarytool submit"))
        XCTAssertTrue(dmgScript.contains("xcrun stapler staple"))
    }
}

private final class AsyncProbeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<ScreenCaptureVerificationResult, Never>?
    private var pendingResult: ScreenCaptureVerificationResult?

    func wait() async -> ScreenCaptureVerificationResult {
        await withCheckedContinuation { cont in
            lock.withLock {
                if let result = pendingResult {
                    pendingResult = nil
                    cont.resume(returning: result)
                } else {
                    continuation = cont
                }
            }
        }
    }

    func resolve(_ result: ScreenCaptureVerificationResult) {
        let cont: CheckedContinuation<ScreenCaptureVerificationResult, Never>? = lock.withLock {
            if let existing = continuation {
                continuation = nil
                return existing
            }
            pendingResult = result
            return nil
        }
        cont?.resume(returning: result)
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false

    var value: Bool { lock.withLock { _value } }
    func set(_ newValue: Bool) { lock.withLock { _value = newValue } }
}

private final class LockedValue<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ initial: T) {
        self._value = initial
    }

    var value: T {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }

    func mutate(_ block: (inout T) -> Void) {
        lock.withLock { block(&_value) }
    }

    func mutateAndReturn<R>(_ block: (inout T) -> R) -> R {
        lock.withLock { block(&_value) }
    }
}
