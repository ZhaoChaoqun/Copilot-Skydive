import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

public enum PermissionKind: String, CaseIterable, Equatable, Hashable, Sendable {
    case screenRecording = "screen"
    case accessibility = "accessibility"
    case microphone = "microphone"

    public var displayName: String {
        switch self {
        case .screenRecording: return "屏幕录制"
        case .accessibility: return "辅助功能"
        case .microphone: return "麦克风"
        }
    }

    public var privacyPaneIdentifier: String { rawValue }

    public var privacyAnchor: String {
        switch self {
        case .screenRecording: return "Privacy_ScreenCapture"
        case .accessibility: return "Privacy_Accessibility"
        case .microphone: return "Privacy_Microphone"
        }
    }
}

public struct PermissionStatus: Equatable, Sendable {
    public var accessibility: Bool
    public var screenRecording: Bool
    public var microphone: Bool

    public init(accessibility: Bool, screenRecording: Bool, microphone: Bool) {
        self.accessibility = accessibility
        self.screenRecording = screenRecording
        self.microphone = microphone
    }

    public var allGranted: Bool {
        accessibility && screenRecording && microphone
    }

    public var canControlDesktop: Bool {
        accessibility && screenRecording
    }

    public var canUseVoice: Bool {
        microphone
    }

    public var missingDesktopPermissions: Set<PermissionKind> {
        var missing: Set<PermissionKind> = []
        if !screenRecording { missing.insert(.screenRecording) }
        if !accessibility { missing.insert(.accessibility) }
        return missing
    }
}

/// Classifies macOS TCC / System Settings UX eras so onboarding copy and drag-in affordances
/// adapt accurately across macOS 15–26, 27.0–27.2, and 27.3+.
public enum MacOSPermissionEra: Equatable, Sendable {
    /// macOS 15.x – 26.x: classic Accessibility & Screen Recording lists, drag-app supported.
    case legacy15To26
    /// macOS 27.0 – 27.2: Device Control and Data Access wording.
    case deviceControl270To272
    /// macOS >= 27.3: System & App Protection Override / Recently Requested list (do NOT force drag-in).
    case autonomousControl273Plus

    public static func classify(_ version: OperatingSystemVersion) -> MacOSPermissionEra {
        if version.majorVersion >= 28 {
            return .autonomousControl273Plus
        }
        if version.majorVersion == 27 {
            return version.minorVersion >= 3 ? .autonomousControl273Plus : .deviceControl270To272
        }
        return .legacy15To26
    }

    public static var current: MacOSPermissionEra {
        classify(ProcessInfo.processInfo.operatingSystemVersion)
    }

    public var supportsDirectAppDrop: Bool {
        switch self {
        case .legacy15To26, .deviceControl270To272:
            return true
        case .autonomousControl273Plus:
            return false
        }
    }

    public func settingsGuidance(for kind: PermissionKind) -> String {
        switch (self, kind) {
        case (.autonomousControl273Plus, .screenRecording):
            return "在系统设置的「Recently Requested（最近请求）」或「屏幕与系统音频录制」列表中找到 Copilot Skydive 并开启开关。"
        case (.autonomousControl273Plus, .accessibility):
            return "在系统设置的「Recently Requested（最近请求）」或「System & App Protection Override / 辅助功能」列表中勾选 Copilot Skydive。"
        case (.autonomousControl273Plus, .microphone):
            return "在系统设置「麦克风」列表中开启 Copilot Skydive 开关。"
        case (.deviceControl270To272, .screenRecording):
            return "在「设备控制与数据访问 / 屏幕与系统音频录制」列表中开启 Copilot Skydive，或将下方图标拖入列表。"
        case (.deviceControl270To272, .accessibility):
            return "在「设备控制 / 辅助功能」列表中开启 Copilot Skydive，或将下方图标拖入列表。"
        case (.deviceControl270To272, .microphone):
            return "在系统设置「麦克风」列表中开启 Copilot Skydive。"
        case (.legacy15To26, .screenRecording):
            return "在「屏幕与系统音频录制」列表中开启 Copilot Skydive 开关，或将下方图标拖入列表。"
        case (.legacy15To26, .accessibility):
            return "在「辅助功能」列表中开启 Copilot Skydive 开关，或将下方图标拖入列表。"
        case (.legacy15To26, .microphone):
            return "在「麦克风」列表中开启 Copilot Skydive 开关。"
        }
    }
}

/// Evaluates whether the running `.app` bundle is installed in a stable Applications location
/// before requesting macOS TCC grants (DMG mounts, App Translocation, and `~/Downloads` break TCC stability).
public struct InstallLocationAssessment: Equatable, Sendable {
    public let isStableApplicationLocation: Bool
    public let isAppTranslocated: Bool
    public let isReadOnlyVolumeOrDMG: Bool
    public let bundlePath: String

    public init(
        isStableApplicationLocation: Bool,
        isAppTranslocated: Bool,
        isReadOnlyVolumeOrDMG: Bool,
        bundlePath: String
    ) {
        self.isStableApplicationLocation = isStableApplicationLocation
        self.isAppTranslocated = isAppTranslocated
        self.isReadOnlyVolumeOrDMG = isReadOnlyVolumeOrDMG
        self.bundlePath = bundlePath
    }

    public static let standardApplicationsBundlePath = "/Applications/Copilot Skydive.app"

    public var requiresMoveToApplications: Bool {
        !isStableApplicationLocation || isAppTranslocated || isReadOnlyVolumeOrDMG
    }

    public static func installedApplicationPath(
        homeDirectory: String = NSHomeDirectory(),
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> String? {
        if fileExists(standardApplicationsBundlePath) {
            return standardApplicationsBundlePath
        }
        let normalizedHome = URL(fileURLWithPath: homeDirectory).standardizedFileURL.path
        let userAppPath = normalizedHome.hasSuffix("/")
            ? "\(normalizedHome)Applications/Copilot Skydive.app"
            : "\(normalizedHome)/Applications/Copilot Skydive.app"
        if fileExists(userAppPath) {
            return userAppPath
        }
        return nil
    }

    public static func assess(
        bundlePath: String,
        homeDirectory: String = NSHomeDirectory(),
        isVolumeReadOnly: ((String) -> Bool)? = nil
    ) -> InstallLocationAssessment {
        let normalizedPath = URL(fileURLWithPath: bundlePath).standardizedFileURL.path
        let normalizedHome = URL(fileURLWithPath: homeDirectory).standardizedFileURL.path

        let isTranslocated = normalizedPath.localizedCaseInsensitiveContains("/AppTranslocation/")
        let isMountedVolume = normalizedPath.hasPrefix("/Volumes/")
        let readOnlyCheck: Bool = {
            if let isVolumeReadOnly {
                return isVolumeReadOnly(normalizedPath)
            }
            let url = URL(fileURLWithPath: normalizedPath)
            if let values = try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]),
               values.volumeIsReadOnly == true {
                return true
            }
            return false
        }()
        let isReadOnlyOrDMG = isMountedVolume || readOnlyCheck

        let isAppBundle = normalizedPath.lowercased().hasSuffix(".app")
        let systemAppsPrefix = "/Applications/"
        let userAppsPrefix = normalizedHome.hasSuffix("/")
            ? "\(normalizedHome)Applications/"
            : "\(normalizedHome)/Applications/"

        let inStableAppsDir: Bool
        if isAppBundle {
            inStableAppsDir = normalizedPath.hasPrefix(systemAppsPrefix)
                || normalizedPath.hasPrefix(userAppsPrefix)
        } else {
            // Unpackaged SwiftPM debug/test binary (not a `.app` bundle) is treated as stable
            // unless translocated or on a read-only/mounted volume.
            inStableAppsDir = true
        }

        let stable = inStableAppsDir && !isTranslocated && !isReadOnlyOrDMG
        return InstallLocationAssessment(
            isStableApplicationLocation: stable,
            isAppTranslocated: isTranslocated,
            isReadOnlyVolumeOrDMG: isReadOnlyOrDMG,
            bundlePath: normalizedPath
        )
    }
}

public enum ScreenCaptureVerificationResult: Equatable, Sendable {
    case verified
    case denied(errorCode: Int)
    case noDisplay
    case unavailable
}

public typealias Permissions = SkydivePermissions

public enum SkydivePermissions {
    public typealias LiveScreenCaptureProbe = @Sendable () async -> ScreenCaptureVerificationResult

    public static func current() -> PermissionStatus {
        let ax = AXIsProcessTrusted()
        let scr = CGPreflightScreenCaptureAccess()
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let mic = (micStatus == .authorized)
        return PermissionStatus(accessibility: ax, screenRecording: scr, microphone: mic)
    }

    public static func microphoneAuthorizationStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    public static func assessInstallLocation(
        bundlePath: String = Bundle.main.bundlePath,
        homeDirectory: String = NSHomeDirectory(),
        isVolumeReadOnly: ((String) -> Bool)? = nil
    ) -> InstallLocationAssessment {
        InstallLocationAssessment.assess(
            bundlePath: bundlePath,
            homeDirectory: homeDirectory,
            isVolumeReadOnly: isVolumeReadOnly
        )
    }

    /// Runs a real, immediately-discarded 1-frame ScreenCaptureKit probe after confirming
    /// non-prompting `CGPreflightScreenCaptureAccess()` is true, catching stale-TCC / wrong-copy
    /// `-3801` false positives without ever persisting or uploading the captured image.
    public static func verifyLiveScreenCapture(
        preflightProvider: (() -> Bool)? = nil,
        probe: LiveScreenCaptureProbe? = nil
    ) async -> ScreenCaptureVerificationResult {
        let preflightOK = preflightProvider?() ?? CGPreflightScreenCaptureAccess()
        guard preflightOK else {
            return .denied(errorCode: -3801)
        }
        if let probe {
            return await probe()
        }
        return await performLiveScreenCaptureProbe()
    }

    public static func classifyScreenCaptureError(_ error: NSError) -> ScreenCaptureVerificationResult {
        let isSCStreamDomain = (error.domain == SCStreamErrorDomain
            || error.domain == "com.apple.ScreenCaptureKit.SCStreamErrorDomain")
        guard isSCStreamDomain else {
            return .unavailable
        }
        if error.code == -3801 || error.code == SCStreamError.userDeclined.rawValue {
            return .denied(errorCode: error.code)
        }
        if error.code == SCStreamError.noDisplayList.rawValue {
            return .noDisplay
        }
        return .unavailable
    }

    private static func performLiveScreenCaptureProbe() async -> ScreenCaptureVerificationResult {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let mainID = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
                return .noDisplay
            }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            config.width = 64
            config.height = 64
            config.showsCursor = false
            config.capturesAudio = false
            // Discard immediately; never save or upload this verification frame.
            _ = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            return .verified
        } catch let error as NSError {
            return classifyScreenCaptureError(error)
        }
    }

    public static func requestMicrophoneIfNeeded() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default:
            return false
        }
    }

    public static func promptAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    public static func promptScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
    }

    public static func openPrivacyPane(_ kind: PermissionKind) {
        openPrivacyPane(kind.privacyPaneIdentifier)
    }

    public static func openPrivacyPane(_ pane: String) {
        let anchor: String
        switch pane {
        case "accessibility": anchor = "Privacy_Accessibility"
        case "screen": anchor = "Privacy_ScreenCapture"
        case "microphone": anchor = "Privacy_Microphone"
        default: anchor = "Privacy"
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}
