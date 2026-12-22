import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation

public struct PermissionStatus: Equatable, Sendable {
    public var accessibility: Bool
    public var screenRecording: Bool
    public var microphone: Bool

    public var allGranted: Bool {
        accessibility && screenRecording && microphone
    }
}

public typealias Permissions = SkydivePermissions

public enum SkydivePermissions {
    public static func current() -> PermissionStatus {
        let ax = AXIsProcessTrusted()
        let scr = CGPreflightScreenCaptureAccess()
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let mic = (micStatus == .authorized)
        return PermissionStatus(accessibility: ax, screenRecording: scr, microphone: mic)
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
