import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

/// AppKit publishes window numbers on the main thread; capture never needs to visit AppKit.
final class CaptureVisibleOverlayWindowRegistry: @unchecked Sendable {
    static let shared = CaptureVisibleOverlayWindowRegistry()

    /// Identity changes only on a membership change, including close/reopen with a reused ID.
    final class Snapshot: Sendable {
        let windowIDs: Set<CGWindowID>

        fileprivate init(_ windowIDs: Set<CGWindowID>) {
            self.windowIDs = windowIDs
        }
    }

    private let lock = NSLock()
    private var byOwner: [ObjectIdentifier: Set<CGWindowID>] = [:]
    private var current = Snapshot([])

    var snapshot: Snapshot { lock.withLock { current } }

    /// Replace one controller's complete set atomically. An empty set unregisters it.
    func setWindowNumbers(_ numbers: Set<Int>, for owner: ObjectIdentifier) {
        let ids = Set(numbers.compactMap { $0 > 0 ? CGWindowID(exactly: $0) : nil })
        lock.withLock {
            guard byOwner[owner, default: []] != ids else { return }
            byOwner[owner] = ids.isEmpty ? nil : ids
            let allIDs = byOwner.values.reduce(into: Set<CGWindowID>()) { $0.formUnion($1) }
            if allIDs != current.windowIDs { current = Snapshot(allIDs) }
        }
    }
}

/// SCWindow cannot be constructed in tests. Keep the policy independent of ScreenCaptureKit.
protocol CaptureWindowIdentity {
    var windowID: CGWindowID { get }
    var ownerPID: pid_t? { get }
}

extension SCWindow: CaptureWindowIdentity {
    var ownerPID: pid_t? { owningApplication?.processID }
}

func filterExceptedWindows<Window: CaptureWindowIdentity>(
    from windows: [Window], allowedWindowIDs: Set<CGWindowID>, ownPID: pid_t
) -> [Window] {
    guard !allowedWindowIDs.isEmpty else { return [] }
    return windows.filter { allowedWindowIDs.contains($0.windowID) && $0.ownerPID == ownPID }
}

/// Never fall back to capturing every window if our application is missing during startup.
func excludedCaptureApplications<App>(
    from applications: [App], ownPID: pid_t, processID: (App) -> pid_t
) throws -> [App] {
    let excludedApps = applications.filter { processID($0) == ownPID }
    guard !excludedApps.isEmpty else {
        throw NSError(domain: "CopilotSkydive.Capture", code: -5, userInfo: [
            NSLocalizedDescriptionKey: "无法在截屏中排除本应用的控制窗口"
        ])
    }
    return excludedApps
}

extension SCShareableContent {
    func captureFilter(for display: SCDisplay, allowedWindowIDs: Set<CGWindowID>) throws -> SCContentFilter {
        let myPID = ProcessInfo.processInfo.processIdentifier
        let excludedApps = try excludedCaptureApplications(from: applications, ownPID: myPID, processID: \.processID)
        let exceptions = filterExceptedWindows(from: windows, allowedWindowIDs: allowedWindowIDs, ownPID: myPID)
        return SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: exceptions)
    }
}
