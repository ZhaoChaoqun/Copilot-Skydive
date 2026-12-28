import AppKit
import CoreGraphics
import Foundation

/// Coordinates opening System Settings privacy panes, triggering one-shot TCC registration prompts,
/// tracking System Settings window bounds via `CGWindowListCopyWindowInfo` (requiring ZERO Accessibility
/// or Screen Recording permission and NEVER reading `kCGWindowName`), and dodging macOS Touch ID /
/// password authentication sheets.
@MainActor
public final class SystemSettingsAccessCoordinator {
    public nonisolated static let systemSettingsBundleID = "com.apple.systempreferences"
    public nonisolated static let authDialogBundleIDs: Set<String> = [
        "com.apple.LocalAuthenticationRemoteService",
        "com.apple.SecurityAgent"
    ]
    public nonisolated static let defaultMinimumWindowSize = CGSize(width: 480, height: 360)
    public nonisolated static let defaultDockGap: CGFloat = 8

    /// Lightweight metadata snapshot extracted from `CGWindowListCopyWindowInfo` without reading `kCGWindowName`.
    public struct WindowSnapshot: Equatable, Sendable {
        public let windowNumber: Int
        public let ownerPID: pid_t
        public let layer: Int
        public let boundsCG: CGRect
        public let alpha: Double
        public let isOnScreen: Bool

        public init(
            windowNumber: Int,
            ownerPID: pid_t,
            layer: Int,
            boundsCG: CGRect,
            alpha: Double = 1.0,
            isOnScreen: Bool = true
        ) {
            self.windowNumber = windowNumber
            self.ownerPID = ownerPID
            self.layer = layer
            self.boundsCG = boundsCG
            self.alpha = alpha
            self.isOnScreen = isOnScreen
        }
    }

    public enum GuideDockEdge: Equatable, Sendable {
        case below
        case right
        case left
        case above
    }

    public struct GuideDockPlacement: Equatable, Sendable {
        public let panelFrameAppKit: CGRect
        public let arrowFrameAppKit: CGRect
        public let edge: GuideDockEdge

        public init(panelFrameAppKit: CGRect, arrowFrameAppKit: CGRect, edge: GuideDockEdge) {
            self.panelFrameAppKit = panelFrameAppKit
            self.arrowFrameAppKit = arrowFrameAppKit
            self.edge = edge
        }
    }

    // MARK: - Pure Window & Layout Resolvers (100% deterministic & unit-testable)

    /// Picks the largest on-screen `layer == 0` window owned by `systemSettingsPID` meeting `minimumSize`.
    /// Never reads or filters by `kCGWindowName` (safe across all locales and before Screen Recording is granted).
    public nonisolated static func resolveMainWindowRectCG(
        from windows: [WindowSnapshot],
        systemSettingsPID: pid_t,
        minimumSize: CGSize = defaultMinimumWindowSize
    ) -> CGRect? {
        guard systemSettingsPID > 0 else { return nil }
        var bestRect: CGRect?
        var bestArea: CGFloat = 0

        for window in windows {
            guard window.ownerPID == systemSettingsPID,
                  window.layer == 0,
                  window.isOnScreen,
                  window.alpha > 0.05,
                  window.boundsCG.width >= minimumSize.width,
                  window.boundsCG.height >= minimumSize.height,
                  window.boundsCG.minX.isFinite,
                  window.boundsCG.minY.isFinite else {
                continue
            }
            let area = window.boundsCG.width * window.boundsCG.height
            if area > bestArea {
                bestArea = area
                bestRect = window.boundsCG
            }
        }
        return bestRect
    }

    /// Returns `true` while a visible Touch ID or password authentication dialog from
    /// `LocalAuthenticationRemoteService` or `SecurityAgent` is on screen.
    public nonisolated static func isAuthenticationDialogVisible(
        in windows: [WindowSnapshot],
        authPIDs: Set<pid_t>
    ) -> Bool {
        guard !authPIDs.isEmpty else { return false }
        return windows.contains { window in
            authPIDs.contains(window.ownerPID)
                && window.isOnScreen
                && window.alpha > 0.05
                && window.boundsCG.width >= 100
                && window.boundsCG.height >= 60
        }
    }

    /// Returns `true` only when System Settings (or our own app during click/drag interaction) is
    /// frontmost AND no other normal application window significantly occludes System Settings.
    public nonisolated static func isSystemSettingsForegroundAndUnoccluded(
        windows: [WindowSnapshot],
        systemSettingsPID: pid_t,
        settingsRectCG: CGRect,
        frontmostPID: pid_t?,
        ownPID: pid_t
    ) -> Bool {
        guard systemSettingsPID > 0 else { return false }
        guard let frontmostPID,
              frontmostPID == systemSettingsPID || frontmostPID == ownPID else {
            return false
        }

        let settingsArea = max(1, settingsRectCG.width * settingsRectCG.height)
        for window in windows {
            guard window.isOnScreen, window.alpha > 0.05 else { continue }
            if window.ownerPID == systemSettingsPID && window.layer == 0 && window.boundsCG == settingsRectCG {
                // Reached System Settings itself in front-to-back order without occlusion.
                return true
            }
            if window.layer == 0 && window.ownerPID != systemSettingsPID && window.ownerPID != ownPID {
                let overlap = window.boundsCG.intersection(settingsRectCG)
                if !overlap.isNull && !overlap.isEmpty {
                    let ratio = (overlap.width * overlap.height) / settingsArea
                    if ratio >= 0.35 {
                        return false
                    }
                }
            }
        }
        return true
    }

    /// Converts CoreGraphics top-left display coordinates into AppKit bottom-left coordinates using primary screen height.
    public nonisolated static func cgRectToAppKit(_ cgRect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: cgRect.minX,
            y: primaryScreenHeight - cgRect.maxY,
            width: cgRect.width,
            height: cgRect.height
        )
    }

    /// Computes docked guide panel and directional arrow rects in AppKit bottom-left coordinates.
    /// Prefers 8pt directly below System Settings, auto-falling back to right, left, and above.
    public nonisolated static func computeDockPlacement(
        settingsRectAppKit: CGRect,
        panelSize: CGSize,
        screenVisibleFrameAppKit: CGRect,
        gap: CGFloat = defaultDockGap,
        arrowSize: CGSize = CGSize(width: 28, height: 16)
    ) -> GuideDockPlacement {
        let edgeMargin: CGFloat = 6
        let minAllowedX = screenVisibleFrameAppKit.minX + edgeMargin
        let maxAllowedX = max(minAllowedX, screenVisibleFrameAppKit.maxX - panelSize.width - edgeMargin)
        let minAllowedY = screenVisibleFrameAppKit.minY + edgeMargin
        let maxAllowedY = max(minAllowedY, screenVisibleFrameAppKit.maxY - panelSize.height - edgeMargin)

        // 1. Preferred: 8pt directly below System Settings
        let belowY = settingsRectAppKit.minY - gap - panelSize.height
        if belowY >= minAllowedY {
            let panelX = clamp(settingsRectAppKit.midX - panelSize.width / 2, min: minAllowedX, max: maxAllowedX)
            let panelFrame = CGRect(x: panelX, y: belowY, width: panelSize.width, height: panelSize.height)
            let arrowCenterX = clamp(
                settingsRectAppKit.midX,
                min: panelFrame.minX + 24,
                max: panelFrame.maxX - 24
            )
            let arrowFrame = CGRect(
                x: arrowCenterX - arrowSize.width / 2,
                y: panelFrame.maxY - 2,
                width: arrowSize.width,
                height: arrowSize.height
            )
            return GuideDockPlacement(panelFrameAppKit: panelFrame, arrowFrameAppKit: arrowFrame, edge: .below)
        }

        // 2. Fallback: right of System Settings
        let rightX = settingsRectAppKit.maxX + gap
        if rightX + panelSize.width <= screenVisibleFrameAppKit.maxX - edgeMargin {
            let panelY = clamp(settingsRectAppKit.midY - panelSize.height / 2, min: minAllowedY, max: maxAllowedY)
            let panelFrame = CGRect(x: rightX, y: panelY, width: panelSize.width, height: panelSize.height)
            let arrowCenterY = clamp(
                settingsRectAppKit.midY,
                min: panelFrame.minY + 24,
                max: panelFrame.maxY - 24
            )
            let arrowFrame = CGRect(
                x: panelFrame.minX - arrowSize.height + 2,
                y: arrowCenterY - arrowSize.width / 2,
                width: arrowSize.height,
                height: arrowSize.width
            )
            return GuideDockPlacement(panelFrameAppKit: panelFrame, arrowFrameAppKit: arrowFrame, edge: .right)
        }

        // 3. Fallback: left of System Settings
        let leftX = settingsRectAppKit.minX - gap - panelSize.width
        if leftX >= minAllowedX {
            let panelY = clamp(settingsRectAppKit.midY - panelSize.height / 2, min: minAllowedY, max: maxAllowedY)
            let panelFrame = CGRect(x: leftX, y: panelY, width: panelSize.width, height: panelSize.height)
            let arrowCenterY = clamp(
                settingsRectAppKit.midY,
                min: panelFrame.minY + 24,
                max: panelFrame.maxY - 24
            )
            let arrowFrame = CGRect(
                x: panelFrame.maxX - 2,
                y: arrowCenterY - arrowSize.width / 2,
                width: arrowSize.height,
                height: arrowSize.width
            )
            return GuideDockPlacement(panelFrameAppKit: panelFrame, arrowFrameAppKit: arrowFrame, edge: .left)
        }

        // 4. Final fallback: above / clamped inside visible frame
        let aboveY = clamp(settingsRectAppKit.maxY + gap, min: minAllowedY, max: maxAllowedY)
        let panelX = clamp(settingsRectAppKit.midX - panelSize.width / 2, min: minAllowedX, max: maxAllowedX)
        let panelFrame = CGRect(x: panelX, y: aboveY, width: panelSize.width, height: panelSize.height)
        let arrowCenterX = clamp(
            settingsRectAppKit.midX,
            min: panelFrame.minX + 24,
            max: panelFrame.maxX - 24
        )
        let arrowFrame = CGRect(
            x: arrowCenterX - arrowSize.width / 2,
            y: panelFrame.minY - arrowSize.height + 2,
            width: arrowSize.width,
            height: arrowSize.height
        )
        return GuideDockPlacement(panelFrameAppKit: panelFrame, arrowFrameAppKit: arrowFrame, edge: .above)
    }

    private nonisolated static func clamp(_ value: CGFloat, min lower: CGFloat, max upper: CGFloat) -> CGFloat {
        Swift.min(Swift.max(value, lower), upper)
    }

    /// Snapshots visible WindowServer windows without requiring Accessibility or Screen Recording.
    /// Deliberately avoids reading `kCGWindowName`.
    public nonisolated static func snapshotVisibleWindows() -> [WindowSnapshot] {
        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        var result: [WindowSnapshot] = []
        result.reserveCapacity(rawList.count)
        for info in rawList {
            guard let pidNum = info[kCGWindowOwnerPID as String] as? NSNumber,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }
            let winNum = (info[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            let onScreen = (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? true
            result.append(
                WindowSnapshot(
                    windowNumber: winNum,
                    ownerPID: pid_t(pidNum.int32Value),
                    layer: layer,
                    boundsCG: bounds,
                    alpha: alpha,
                    isOnScreen: onScreen
                )
            )
        }
        return result
    }

    // MARK: - Live Tracking Coordinator

    public var onReturnToSetup: (() -> Void)?
    public var onDragEnded: (() -> Void)?
    public var onAuthDialogDismissed: (() -> Void)?

    public private(set) var activeGuidedPermission: PermissionKind?
    public private(set) var isTracking: Bool = false

    private let guidePanelController: PermissionGuidePanelController
    private let promptScreenRecordingAction: () -> Void
    private let promptAccessibilityAction: () -> Void
    private let openPaneAction: (PermissionKind) -> Void
    private let windowSnapshotProvider: () -> [WindowSnapshot]
    private let systemSettingsPIDProvider: () -> pid_t?
    private let authDialogPIDsProvider: () -> Set<pid_t>
    private let frontmostApplicationPIDProvider: () -> pid_t?
    private let ownPID: pid_t

    private var promptedKinds: Set<PermissionKind> = []
    private var trackingTimer: Timer?
    private var wasDodgingAuthDialog: Bool = false
    private var activeEra: MacOSPermissionEra = .current

    public init(
        guidePanelController: PermissionGuidePanelController? = nil,
        promptScreenRecordingAction: @escaping () -> Void = { SkydivePermissions.promptScreenRecording() },
        promptAccessibilityAction: @escaping () -> Void = { SkydivePermissions.promptAccessibility() },
        openPaneAction: @escaping (PermissionKind) -> Void = { SkydivePermissions.openPrivacyPane($0) },
        windowSnapshotProvider: @escaping () -> [WindowSnapshot] = { SystemSettingsAccessCoordinator.snapshotVisibleWindows() },
        systemSettingsPIDProvider: @escaping () -> pid_t? = {
            NSRunningApplication
                .runningApplications(withBundleIdentifier: SystemSettingsAccessCoordinator.systemSettingsBundleID)
                .first(where: { !$0.isTerminated && !$0.isHidden })?
                .processIdentifier
        },
        authDialogPIDsProvider: @escaping () -> Set<pid_t> = {
            var pids = Set<pid_t>()
            for bundleID in SystemSettingsAccessCoordinator.authDialogBundleIDs {
                for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) where !app.isTerminated {
                    pids.insert(app.processIdentifier)
                }
            }
            return pids
        },
        frontmostApplicationPIDProvider: @escaping () -> pid_t? = {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        },
        ownPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) {
        self.guidePanelController = guidePanelController ?? PermissionGuidePanelController()
        self.promptScreenRecordingAction = promptScreenRecordingAction
        self.promptAccessibilityAction = promptAccessibilityAction
        self.openPaneAction = openPaneAction
        self.windowSnapshotProvider = windowSnapshotProvider
        self.systemSettingsPIDProvider = systemSettingsPIDProvider
        self.authDialogPIDsProvider = authDialogPIDsProvider
        self.frontmostApplicationPIDProvider = frontmostApplicationPIDProvider
        self.ownPID = ownPID
    }

    deinit {
        trackingTimer?.invalidate()
        trackingTimer = nil
    }

    public func resetPromptHistory() {
        promptedKinds.removeAll()
    }

    /// Triggers one-shot TCC registration prompt (if not already prompted for this kind),
    /// deep-links into System Settings, and begins docking the companion guide panel.
    public func openSettingsAndGuide(for kind: PermissionKind, era: MacOSPermissionEra = .current) {
        activeGuidedPermission = kind
        activeEra = era

        if !promptedKinds.contains(kind) {
            promptedKinds.insert(kind)
            switch kind {
            case .screenRecording:
                promptScreenRecordingAction()
            case .accessibility:
                promptAccessibilityAction()
            case .microphone:
                break
            }
        }

        openPaneAction(kind)

        guidePanelController.configure(
            permission: kind,
            era: era,
            onReturnToSetup: { [weak self] in
                self?.stopGuiding()
                self?.onReturnToSetup?()
            },
            onOpenSettingsAgain: { [weak self] in
                self?.openPaneAction(kind)
            },
            onDragEnded: { [weak self] in
                self?.onDragEnded?()
            },
            onClose: { [weak self] in
                self?.stopGuiding()
            }
        )

        startTrackingLoop()
        tickTracking()
    }

    public func stopGuiding() {
        trackingTimer?.invalidate()
        trackingTimer = nil
        isTracking = false
        activeGuidedPermission = nil
        wasDodgingAuthDialog = false
        guidePanelController.hide(animated: true)
    }

    private func startTrackingLoop() {
        guard !isTracking else { return }
        isTracking = true
        trackingTimer?.invalidate()
        let timer = Timer(timeInterval: 0.18, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickTracking()
            }
        }
        timer.tolerance = 0.04
        RunLoop.main.add(timer, forMode: .common)
        trackingTimer = timer
    }

    internal func tickTracking() {
        guard isTracking, activeGuidedPermission != nil else { return }

        let windows = windowSnapshotProvider()
        let authPIDs = authDialogPIDsProvider()
        let authVisible = Self.isAuthenticationDialogVisible(in: windows, authPIDs: authPIDs)

        if authVisible {
            wasDodgingAuthDialog = true
            guidePanelController.hide(animated: true)
            return
        }

        if wasDodgingAuthDialog {
            wasDodgingAuthDialog = false
            onAuthDialogDismissed?()
        }

        guard let settingsPID = systemSettingsPIDProvider(),
              let settingsRectCG = Self.resolveMainWindowRectCG(from: windows, systemSettingsPID: settingsPID),
              Self.isSystemSettingsForegroundAndUnoccluded(
                  windows: windows,
                  systemSettingsPID: settingsPID,
                  settingsRectCG: settingsRectCG,
                  frontmostPID: frontmostApplicationPIDProvider(),
                  ownPID: ownPID
              ) else {
            guidePanelController.hide(animated: true)
            return
        }

        let primaryHeight = NSScreen.screens.first?.frame.height ?? (NSScreen.main?.frame.height ?? 900)
        let settingsRectAppKit = Self.cgRectToAppKit(settingsRectCG, primaryScreenHeight: primaryHeight)
        let targetScreen = NSScreen.screens.first(where: { $0.frame.intersects(settingsRectAppKit) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visibleFrame = targetScreen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)

        let placement = Self.computeDockPlacement(
            settingsRectAppKit: settingsRectAppKit,
            panelSize: guidePanelController.panelSize(for: activeEra),
            screenVisibleFrameAppKit: visibleFrame
        )
        guidePanelController.present(at: placement, animated: true)
    }
}
