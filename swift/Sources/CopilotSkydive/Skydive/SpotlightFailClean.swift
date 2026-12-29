import AppKit
import ApplicationServices

extension DesktopSession {
    /// Stronger than permission to type: only a cold launch with an unambiguous
    /// WindowServer identity can confer permission to dismiss a lost overlay.
    internal struct SpotlightDismissalTarget: Equatable, Sendable {
        let epoch: UInt64
        let windowID: CGWindowID
        let ownerPID: pid_t
        let source: SpotlightWindowSource

        init?(snapshot: SpotlightWindowSnapshot, epoch: UInt64) {
            guard let pid = snapshot.systemOwnerPID, pid > 0,
                  snapshot.legacySpotlightWindowIDs.count + snapshot.campoOverlayWindowIDs.count == 1,
                  let id = snapshot.allVisibleWindowIDs.first, id > 0,
                  let windowID = CGWindowID(exactly: id) else { return nil }
            self.epoch = epoch
            self.windowID = windowID
            ownerPID = pid
            source = snapshot.legacySpotlightWindowIDs.isEmpty ? .campoSearchBar : .legacySpotlight
        }
    }

    /// The post-failure probe may only revoke a previously bound target, never discover one.
    /// A successful AX request alone is not evidence that the overlay actually disappeared.
    @discardableResult
    internal func failCleanSpotlight(
        epoch: UInt64,
        verification: SpotlightVerificationOutcome? = nil
    ) async -> Bool {
        var result = "ownership_unproven"
        defer { telemetry.logEvent("spotlight.fail_clean", fields: ["outcome": result]) }
        let candidate = verification == nil
            ? spotlightOpenedByCurrentTurn?.dismissalTarget : verification?.dismissalTarget
        guard let target = candidate, target.epoch == epoch, canDismissSpotlight(epoch),
              let current = spotlightPreflight(), current.overlayState == .actionOnly,
              SpotlightDismissalTarget(snapshot: current, epoch: epoch) == target else { return false }

        result = "dismissal_unavailable"
        let sent = dismissSpotlightWindowForTesting?(target) ?? dismissSpotlightWindow(target)
        guard sent else { return false }
        result = "exit_unconfirmed"
        let interval = Self.spotlightVerificationPollIntervalNs
        let attempts = Self.spotlightVerificationTimeoutNs / interval
        for attempt in 0...attempts {
            guard !Task.isCancelled, epoch == turnEpoch else { return false }
            if let observed = spotlightWindowVisibilitySnapshotForContinuation() {
                if !observed.isVisible && observed.queryFocus == nil {
                    result = "exit_confirmed"
                    return true
                }
                guard SpotlightDismissalTarget(snapshot: observed, epoch: epoch) == target else { return false }
            }
            guard attempt < attempts else { break }
            if let sleep = env.postActionSleep {
                await sleep(interval)
            } else if !(await Self.sleepCheckingEpoch(
                nanoseconds: interval, expectedEpoch: epoch, coordinator: epochCoordinator
            )) { return false }
        }
        return false
    }

    private func canDismissSpotlight(_ epoch: UInt64) -> Bool {
        !Task.isCancelled && turnEpoch == epoch && !yieldingToSteering && !yieldingToPhysicalInput
            && !executionPermit.blocksDispatch(commit: true) && !physicalMonitor.isInterrupted()
    }

    /// Operate on the exact AX window, never the current keyboard recipient. If the OS
    /// exposes neither AXCancel nor a close button, leave it open; never synthesize Esc.
    private func dismissSpotlightWindow(_ target: SpotlightDismissalTarget) -> Bool {
        let bundleID = target.source == .legacySpotlight ? "com.apple.Spotlight" : "com.apple.campo"
        guard commandExecutor.settings.postEvents, !SystemCursorVisibilityGuard.isXCTestEnvironment,
              AXIsProcessTrusted(), !SecureInputFocus.isSecureInputActive(),
              NSRunningApplication(processIdentifier: target.ownerPID)?.bundleIdentifier == bundleID else {
            return false
        }
        let app = AXUIElementCreateApplication(target.ownerPID)
        AXUIElementSetMessagingTimeout(app, 0.05)
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw) == .success,
              let windows = raw as? [AXUIElement],
              let window = windows.first(where: { SecureInputFocus.axWindowID($0) == target.windowID })
        else { return false }
        AXUIElementSetMessagingTimeout(window, 0.05)
        var pid: pid_t = 0
        // A nil query can also mean the AX read timed out. Require affirmative
        // evidence of a different recipient or a non-editable control before dismissal.
        let focus = KeyboardAXFocusContext.probeLive()
        guard AXUIElementGetPid(window, &pid) == .success, pid == target.ownerPID,
              let focusedPID = focus.focusedElementPID,
              focusedPID != pid || (focus.role != nil && !focus.confirmsEditableInput),
              canDismissSpotlight(target.epoch) else { return false }
        let status = AXUIElementPerformAction(window, kAXCancelAction as CFString)
        guard status == .actionUnsupported else { return status == .success }
        guard AXUIElementCopyAttributeValue(window, kAXCloseButtonAttribute as CFString, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return false }
        let close = raw as! AXUIElement
        AXUIElementSetMessagingTimeout(close, 0.05)
        guard AXUIElementGetPid(close, &pid) == .success, pid == target.ownerPID,
              canDismissSpotlight(target.epoch) else { return false }
        return AXUIElementPerformAction(close, kAXPressAction as CFString) == .success
    }
}
