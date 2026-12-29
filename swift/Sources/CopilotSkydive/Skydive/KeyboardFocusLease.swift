import Carbon
import CoreGraphics
import Foundation

extension DesktopSession {
    struct KeyboardFocusLoss {
        let reason: KeyboardTargetBlockReason
        let delivery: KeyboardDeliveryState

        var recoveryHint: String {
            "Keyboard focus lost (\(reason.rawValue), delivery_state=\(delivery.rawValue)). "
                + "Check the fresh screen and click the intended target or verify Spotlight again with hotkey spotlight "
                + "before typing, pasting or submitting."
        }
    }

    // Parse the same chords as DesktopInput, including aliases and a separately held Command.
    nonisolated static func requiresKeyboardFocus(
        _ command: SkydiveAppEvent.Command, modifiers: CGEventFlags
    ) -> Bool {
        if command.kind == .text || SpotlightInputPolicy.isCoupledCommitKey(command) { return true }
        guard command.kind == .press || command.kind == .hold,
              let chord = try? DesktopText.Layout.parseChord(command.keyToken ?? ""),
              let key = chord.key else { return false }
        switch Int(key.keyCode) {
        case kVK_Return, kVK_ANSI_KeypadEnter: return true
        case kVK_ANSI_V: return chord.modifierFlags.union(modifiers).contains(.maskCommand)
        default: return false
        }
    }

    nonisolated static func commandShortcut(
        _ command: SkydiveAppEvent.Command, modifiers: CGEventFlags
    ) -> String? {
        guard command.kind == .press,
              let chord = try? DesktopText.Layout.parseChord(command.keyToken ?? ""),
              chord.modifierFlags.union(modifiers) == .maskCommand else { return nil }
        return chord.key?.canonicalName
    }

    func requireFreshObservation() {
        replyState.requiresFreshObservation = true
        replyState.batchScreenshots.removeAll()
        replyState.batchScreenshotMetadata.removeAll()
    }

    /// System-wide AX focus can belong to a non-activating overlay. Never include
    /// window titles, labels, selected text, or the editable value in this header.
    func liveFocusedSummary(front: AppIdentity) -> String {
        let focus: KeyboardAXFocusContext?
        if let probes = keyboardTargetGuardProbes {
            focus = probes.observeTarget().axContext
        } else {
            focus = usesLiveKeyboardProbes ? .probeLive() : nil
        }
        guard let focus, focus.axAvailable, let pid = focus.focusedElementPID, pid > 0 else {
            return "\(front.name) (\(front.bundleID)) | AX focus unavailable"
        }
        let owner = focus.focusedElementBundleID ?? (pid == front.pid ? front.bundleID : nil)
        var fields = [owner ?? "unknown app"]
        for attribute in [focus.role, focus.subrole].compactMap({ $0 }) {
            if attribute.hasPrefix("AX"), attribute.count <= 64, attribute.allSatisfy(\.isLetter) {
                fields.append(attribute)
            }
        }
        fields.append("editable=\(focus.confirmsEditableInput)")
        return fields.joined(separator: " | ")
    }

    /// Re-observing the foreground app does not grant permission to replay or submit interrupted input.
    func revokeKeyboardFocus(
        _ reason: KeyboardTargetBlockReason,
        delivery: KeyboardDeliveryState,
        epoch: UInt64,
        verification: SpotlightVerificationOutcome? = nil
    ) async {
        guard epoch == turnEpoch else { return }
        requireFreshObservation()
        // Stale results alone do not imply loss of the verified query field. A retype in
        // that same field still has to produce fresh result evidence before committing.
        guard reason != .spotlightQueryStale else { return }
        keyboardFocusLoss = KeyboardFocusLoss(reason: reason, delivery: delivery)
        let priorSpotlight = spotlightOpenedByCurrentTurn
        let wasSpotlight = expectedKeyboardTarget?.isSpotlight == true || verification != nil
        expectedKeyboardTarget = nil
        expectedKeyboardModalSheet = nil
        replyState.activeKeyboardTransaction = nil
        replyState.spotlightHotReuseState = nil
        replyState.awaitingSpotlightVerification = false
        replyState.preHotkeySpotlightSnapshot = nil
        replyState.coldSpotlightLaunchAt = nil
        replyState.spotlightLaunchUnderlyingAppPID = nil
        var dismissedSpotlight = false
        if wasSpotlight {
            dismissedSpotlight = await failCleanSpotlight(epoch: epoch, verification: verification)
            guard epoch == turnEpoch else { return }
        }
        if reason == .spotlightNotQueryReady,
           delivery != .partiallyDelivered,
           delivery != .submissionUncertain,
           delivery != .submitted,
           !dismissedSpotlight,
           let priorSpotlight,
           priorSpotlight.turnEpoch == epoch,
           priorSpotlight.deliveredQueryText {
            // Retain the turn-owned Spotlight window identity for cross-round `.resultReady`
            // self-healing on a subsequent `press enter`/`up`/`down`/`tab` ONLY when a complete
            // query was delivered (never on `.partiallyDelivered` / `.submissionUncertain` / `.submitted`,
            // never for `text`, never if fail-clean dismissed it, never if focus drifted).
            revokedSpotlightRecoveryCandidate = priorSpotlight
        } else {
            revokedSpotlightRecoveryCandidate = nil
        }
        spotlightOpenedByCurrentTurn = nil
    }

    func blockUnfocusedInput(_ command: SkydiveAppEvent.Command, loss: KeyboardFocusLoss) {
        telemetry.logEvent("keyboard.target_guard_blocked", fields: KeyboardTargetGuard.telemetryFields(
            gate: "focus_lease", command: command.kind.rawValue, reason: loss.reason,
            deliveryState: .notStarted, expected: expectedKeyboardTarget, observed: nil,
            extra: ["previous_delivery_state": loss.delivery.rawValue, "skipped_commands": pendingCommands.count + 1]
        ))
        replyState.abortedBatchOnError = true
        replyState.errorDiagnostics.append("Blocked \(command.kind.rawValue) until keyboard focus is re-established.")
        pendingCommands.removeAll()
        requireFreshObservation()
    }
}
