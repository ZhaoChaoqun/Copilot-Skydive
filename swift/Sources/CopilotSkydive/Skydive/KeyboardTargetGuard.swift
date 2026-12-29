import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

// MARK: - Keyboard Delivery State & Target Guard Contracts (Issue #98)

/// Structured delivery state surfaced on keyboard transaction failures so the model
/// never blindly replays partially delivered or ambiguously submitted text.
public enum KeyboardDeliveryState: String, Equatable, Sendable {
    case notStarted = "not_started"
    case partiallyDelivered = "partially_delivered"
    case fullyDelivered = "fully_delivered"
    case submitted = "submitted"
    case submissionUncertain = "submission_uncertain"
}

/// Typed reasons for hard-blocking keyboard injection in `KeyboardTargetGuard`.
public enum KeyboardTargetBlockReason: String, Equatable, Sendable {
    case secureInputActive = "secure_input_active"
    case composerFocused = "composer_focused"
    case crossAppFocusDrift = "cross_app_focus_drift"
    case processExitedOrReplaced = "process_exited_or_replaced"
    case windowChanged = "window_changed"
    case axTargetPIDMismatch = "ax_target_pid_mismatch"
    case sensitiveOverlayActive = "sensitive_overlay_active"
    case spotlightNotQueryReady = "spotlight_not_query_ready"
    case spotlightQueryStale = "spotlight_query_stale"
    case focusGenerationDrifted = "focus_generation_drifted"
    case unconfirmedTargetOwnership = "unconfirmed_target_ownership"
}

/// 3-state Gate 1 validation outcome so non-standard Electron/WebView/Terminal inputs
/// yield `.unknown` (allowed) while explicit drift / Composer / Secure Input yield `.mismatch`.
public enum KeyboardTargetValidation: Equatable, Sendable {
    case verified
    case mismatch(KeyboardTargetBlockReason)
    case unknown(String)

    public var isAllowed: Bool {
        switch self {
        case .verified, .unknown:
            return true
        case .mismatch:
            return false
        }
    }

    public var stateName: String {
        switch self {
        case .verified: return "verified"
        case .mismatch: return "mismatch"
        case .unknown: return "unknown"
        }
    }

    public var blockReason: KeyboardTargetBlockReason? {
        if case .mismatch(let reason) = self { return reason }
        return nil
    }
}

/// 3-state Spotlight overlay classification enforced by `SpotlightInputPolicy`.
public enum SpotlightOverlayState: String, Equatable, Sendable {
    /// Visible `com.apple.campo` / `com.apple.Spotlight` overlay AND verified editable query field focus.
    case queryReady = "query_ready"
    /// Visible Spotlight/Campo overlay (e.g. macOS 27.3 Layer 23 App Intent pill) where `queryFocus == nil`.
    case actionOnly = "action_only"
    /// No visible Spotlight overlay.
    case closed = "closed"
}

/// Process identity pairing `(pid, launchDate)` to guard against PID recycling across app restarts.
public struct KeyboardProcessIdentity: Equatable, Sendable {
    public let pid: pid_t
    public let launchDate: Date?
    public let bundleID: String
    public let appName: String

    public init(
        pid: pid_t,
        launchDate: Date? = nil,
        bundleID: String = "",
        appName: String = ""
    ) {
        self.pid = pid
        self.launchDate = launchDate
        self.bundleID = bundleID
        self.appName = appName
    }

    public static func from(appIdentity: AppIdentity, launchDate: Date? = nil) -> KeyboardProcessIdentity {
        let resolvedLaunchDate: Date?
        if let explicit = launchDate {
            resolvedLaunchDate = explicit
        } else if appIdentity.pid > 0 {
            resolvedLaunchDate = NSRunningApplication(processIdentifier: appIdentity.pid)?.launchDate
        } else {
            resolvedLaunchDate = nil
        }
        return KeyboardProcessIdentity(
            pid: appIdentity.pid,
            launchDate: resolvedLaunchDate,
            bundleID: appIdentity.bundleID,
            appName: appIdentity.name
        )
    }

    public func matchesProcess(_ other: KeyboardProcessIdentity) -> Bool {
        guard pid > 0, other.pid > 0, pid == other.pid else { return false }
        if let lhs = launchDate, let rhs = other.launchDate {
            return abs(lhs.timeIntervalSince(rhs)) < 0.001
        }
        return true
    }

    public static func isLiveProcessAlive(_ identity: KeyboardProcessIdentity) -> Bool {
        guard identity.pid > 0 else { return false }
        if let running = NSRunningApplication(processIdentifier: identity.pid) {
            if running.isTerminated { return false }
            if let expectedDate = identity.launchDate, let liveDate = running.launchDate {
                return abs(expectedDate.timeIntervalSince(liveDate)) < 0.001
            }
            return true
        }
        return kill(identity.pid, 0) == 0
    }
}

/// Optional Accessibility context for Gate 1 preflight validation.
public struct KeyboardAXFocusContext: Equatable, Sendable {
    public static let editableRoles: Set<String> = [
        "AXTextField",
        "AXSearchField",
        "AXTextArea",
        "AXComboBox",
        "AXTextView",
    ]

    public let axAvailable: Bool
    public let focusedElementPID: pid_t?
    public let focusedElementBundleID: String?
    public let focusedElementAppName: String?
    public let role: String?
    public let subrole: String?
    public let isEditable: Bool?
    /// Local-only AX identifier/description/title used by safety classifiers (never logged to telemetry or Tier-2 headers).
    public let identifierOrLabel: String?

    public init(
        axAvailable: Bool,
        focusedElementPID: pid_t? = nil,
        focusedElementBundleID: String? = nil,
        focusedElementAppName: String? = nil,
        role: String? = nil,
        subrole: String? = nil,
        isEditable: Bool? = nil,
        identifierOrLabel: String? = nil
    ) {
        self.axAvailable = axAvailable
        self.focusedElementPID = focusedElementPID
        self.focusedElementBundleID = focusedElementBundleID
        self.focusedElementAppName = focusedElementAppName
        self.role = role
        self.subrole = subrole
        self.isEditable = isEditable
        self.identifierOrLabel = identifierOrLabel
    }

    public var confirmsEditableInput: Bool {
        if isEditable == true { return true }
        if let role, Self.editableRoles.contains(role) { return true }
        if subrole == "AXSearchField" { return true }
        return false
    }

    public static func probeLive() -> KeyboardAXFocusContext {
        guard AXIsProcessTrusted() else {
            return KeyboardAXFocusContext(axAvailable: false)
        }
        return SecureInputFocus.withSystemWideAXElement(timeout: 0.05) { systemWide in
            var raw: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &raw)
            guard err == .success, let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else {
                return KeyboardAXFocusContext(axAvailable: true)
            }
            let axElement = raw as! AXUIElement
            var pid: pid_t = 0
            let gotPID = (AXUIElementGetPid(axElement, &pid) == .success && pid > 0)
            AXUIElementSetMessagingTimeout(axElement, 0.05)
            let live = LiveAXUIElement(axElement, maxChildren: 0)
            let role = live.role
            let subrole = live.subrole
            let combinedLabel = [live.identifier, live.descriptionText, live.title]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            var settable = DarwinBoolean(false)
            let editable: Bool?
            if AXUIElementIsAttributeSettable(axElement, kAXValueAttribute as CFString, &settable) == .success {
                editable = settable.boolValue
            } else {
                editable = nil
            }
            let runningApp = gotPID ? NSRunningApplication(processIdentifier: pid) : nil
            return KeyboardAXFocusContext(
                axAvailable: true,
                focusedElementPID: gotPID ? pid : nil,
                focusedElementBundleID: runningApp?.bundleIdentifier,
                focusedElementAppName: runningApp?.localizedName,
                role: role,
                subrole: subrole,
                isEditable: editable,
                identifierOrLabel: combinedLabel.isEmpty ? nil : combinedLabel
            )
        }
    }
}

/// Observed live keyboard target snapshot returned by injectable probes.
public struct KeyboardTargetSnapshot: Equatable, Sendable {
    public let process: KeyboardProcessIdentity
    public let windowID: CGWindowID?
    public let axContext: KeyboardAXFocusContext?
    public let spotlightState: SpotlightOverlayState?
    public let spotlightFocus: DesktopSession.SpotlightWindowSnapshot.QueryFocus?
    public let spotlightVisibleWindowIDs: Set<Int>?
    public let hasFocusedModalSheet: Bool
    public let isComposerFocused: Bool
    public let isSecureInputActive: Bool
    public let focusGeneration: UInt64
    public let focusDisposition: FocusDisposition

    public init(
        process: KeyboardProcessIdentity,
        windowID: CGWindowID? = nil,
        axContext: KeyboardAXFocusContext? = nil,
        spotlightState: SpotlightOverlayState? = nil,
        spotlightFocus: DesktopSession.SpotlightWindowSnapshot.QueryFocus? = nil,
        spotlightVisibleWindowIDs: Set<Int>? = nil,
        hasFocusedModalSheet: Bool = false,
        isComposerFocused: Bool = false,
        isSecureInputActive: Bool = false,
        focusGeneration: UInt64 = 0,
        focusDisposition: FocusDisposition = .interactiveOrSensitive
    ) {
        self.process = process
        self.windowID = windowID
        self.axContext = axContext
        self.spotlightState = spotlightState
        self.spotlightFocus = spotlightFocus
        self.spotlightVisibleWindowIDs = spotlightVisibleWindowIDs
        self.hasFocusedModalSheet = hasFocusedModalSheet
        self.isComposerFocused = isComposerFocused
        self.isSecureInputActive = isSecureInputActive
        self.focusGeneration = focusGeneration
        self.focusDisposition = focusDisposition
    }
}

/// Expected keyboard target established strictly by prior intent (turn screenshot, `click`,
/// `hotkey spotlight`, focus-establishing shortcut) — NEVER unconditionally self-seeded at `text` time.
public enum ExpectedKeyboardTarget: Equatable, Sendable {
    public enum Intent: String, Equatable, Sendable {
        case turnContext = "turn_context"
        case click = "click"
        case focusShortcut = "focus_shortcut"
        case appSwitchShortcut = "app_switch_shortcut"
        case spotlightHotkey = "spotlight_hotkey"
    }

    case app(process: KeyboardProcessIdentity, windowID: CGWindowID?, intent: Intent)
    case spotlight(intent: Intent)

    public var expectedProcess: KeyboardProcessIdentity? {
        if case .app(let process, _, _) = self { return process }
        return nil
    }

    public var expectedWindowID: CGWindowID? {
        if case .app(_, let windowID, _) = self { return windowID }
        return nil
    }

    public var intentName: String {
        switch self {
        case .app(_, _, let intent): return intent.rawValue
        case .spotlight(let intent): return intent.rawValue
        }
    }

    public var isSpotlight: Bool {
        if case .spotlight = self { return true }
        return false
    }
}

/// Coupled `text` + `press enter` transaction state tracked across Gates 1, 2, and 3.
public struct KeyboardInputTransaction: Equatable, Sendable {
    public let expectedTarget: ExpectedKeyboardTarget?
    public let baselineFocusGeneration: UInt64
    public let baselineHasModalSheet: Bool
    public let baselineSpotlightFocus: DesktopSession.SpotlightWindowSnapshot.QueryFocus?
    public let textUTF16Length: Int
    public let isSpotlightHotReuse: Bool
    public let spotlightQueryRevision: UInt64?
    public var deliveryState: KeyboardDeliveryState
    public var deliveredUTF16Units: Int

    public init(
        expectedTarget: ExpectedKeyboardTarget?,
        baselineFocusGeneration: UInt64,
        baselineHasModalSheet: Bool = false,
        baselineSpotlightFocus: DesktopSession.SpotlightWindowSnapshot.QueryFocus? = nil,
        textUTF16Length: Int,
        isSpotlightHotReuse: Bool = false,
        spotlightQueryRevision: UInt64? = nil,
        deliveryState: KeyboardDeliveryState = .notStarted,
        deliveredUTF16Units: Int = 0
    ) {
        self.expectedTarget = expectedTarget
        self.baselineFocusGeneration = baselineFocusGeneration
        self.baselineHasModalSheet = baselineHasModalSheet
        self.baselineSpotlightFocus = baselineSpotlightFocus
        self.textUTF16Length = textUTF16Length
        self.isSpotlightHotReuse = isSpotlightHotReuse
        self.spotlightQueryRevision = spotlightQueryRevision
        self.deliveryState = deliveryState
        self.deliveredUTF16Units = deliveredUTF16Units
    }
}

// MARK: - Generic 3-Gate KeyboardTargetGuard

public struct KeyboardTargetGuard: Sendable {
    public struct Probes: Sendable {
        public var observeTarget: @Sendable () -> KeyboardTargetSnapshot
        public var focusGeneration: @Sendable () -> UInt64
        public var isProcessAlive: @Sendable (KeyboardProcessIdentity) -> Bool
        public var isSecureInputActive: @Sendable () -> Bool
        public var isComposerFocused: @Sendable () -> Bool
        public var spotlightState: (@Sendable () -> SpotlightOverlayState)?
        public var spotlightFocus: (@Sendable () -> DesktopSession.SpotlightWindowSnapshot.QueryFocus?)?
        /// Lightweight `CGWindowList`-only window visibility check for Gate 2 (`in_flight` mid-typing)
        /// verifying that the already Gate-1-verified Spotlight `windowID` is still on screen without
        /// running the heavy AX query probe or 24-node AX children walk on every chunk.
        public var spotlightWindowVisible: (@Sendable (Int) -> Bool)?
        /// Optional lightweight `CGWindowList`-only visible Spotlight/Campo window ID set probe for
        /// Gate 2 coexistence checks (aborts if a brand-new Spotlight/Campo window appears alongside
        /// the still-visible Gate-1 window).
        public var spotlightVisibleWindowIDs: (@Sendable () -> Set<Int>?)?
        public var frontmostWindowID: (@Sendable (pid_t) -> CGWindowID?)?
        public var hasModalSheet: (@Sendable (pid_t) -> Bool)?

        public init(
            observeTarget: @escaping @Sendable () -> KeyboardTargetSnapshot,
            focusGeneration: @escaping @Sendable () -> UInt64 = { ExternalAppTracker.shared.currentFocusGeneration },
            isProcessAlive: @escaping @Sendable (KeyboardProcessIdentity) -> Bool = { KeyboardProcessIdentity.isLiveProcessAlive($0) },
            isSecureInputActive: @escaping @Sendable () -> Bool = { SecureInputFocus.isSecureInputActive() },
            isComposerFocused: @escaping @Sendable () -> Bool = { false },
            spotlightState: (@Sendable () -> SpotlightOverlayState)? = nil,
            spotlightFocus: (@Sendable () -> DesktopSession.SpotlightWindowSnapshot.QueryFocus?)? = nil,
            spotlightWindowVisible: (@Sendable (Int) -> Bool)? = nil,
            spotlightVisibleWindowIDs: (@Sendable () -> Set<Int>?)? = nil,
            frontmostWindowID: (@Sendable (pid_t) -> CGWindowID?)? = nil,
            hasModalSheet: (@Sendable (pid_t) -> Bool)? = nil
        ) {
            self.observeTarget = observeTarget
            self.focusGeneration = focusGeneration
            self.isProcessAlive = isProcessAlive
            self.isSecureInputActive = isSecureInputActive
            self.isComposerFocused = isComposerFocused
            self.spotlightState = spotlightState
            self.spotlightFocus = spotlightFocus
            self.spotlightWindowVisible = spotlightWindowVisible
            self.spotlightVisibleWindowIDs = spotlightVisibleWindowIDs
            self.frontmostWindowID = frontmostWindowID
            self.hasModalSheet = hasModalSheet
        }
    }

    public let probes: Probes

    public init(probes: Probes) {
        self.probes = probes
    }

    // MARK: Gate 1 — Preflight

    /// Evaluates Gate 1 preflight validation comparing `expected` (established by prior intent,
    /// NEVER self-seeded here) against `observed`.
    public func preflight(
        expected: ExpectedKeyboardTarget?,
        observed: KeyboardTargetSnapshot
    ) -> KeyboardTargetValidation {
        if observed.isSecureInputActive || probes.isSecureInputActive() {
            return .mismatch(.secureInputActive)
        }
        if observed.isComposerFocused || probes.isComposerFocused() {
            return .mismatch(.composerFocused)
        }

        guard let expected else {
            // Never unconditionally self-seed `expected` at `text` time, and NEVER allow an
            // unowned sensitive system overlay (including externally opened Spotlight/Campo,
            // even if `.queryReady`) to slip through as `.unknown`.
            if FocusDisposition.isInteractiveOrSensitiveSystemApp(
                bundleID: observed.process.bundleID,
                name: observed.process.appName
            ) {
                return .mismatch(.sensitiveOverlayActive)
            }
            if let ax = observed.axContext,
               ax.axAvailable,
               let focusedPID = ax.focusedElementPID,
               focusedPID > 0 {
                let focusedBundle = ax.focusedElementBundleID
                    ?? NSRunningApplication(processIdentifier: focusedPID)?.bundleIdentifier
                let focusedName = ax.focusedElementAppName
                    ?? NSRunningApplication(processIdentifier: focusedPID)?.localizedName
                if FocusDisposition.isInteractiveOrSensitiveSystemApp(bundleID: focusedBundle, name: focusedName) {
                    return .mismatch(.sensitiveOverlayActive)
                }
            }
            return .unknown("no_expected_target")
        }

        switch expected {
        case .spotlight:
            let effectiveSpotlightState = observed.spotlightState ?? probes.spotlightState?() ?? .closed
            switch effectiveSpotlightState {
            case .queryReady:
                return .verified
            case .actionOnly, .closed:
                return .mismatch(.spotlightNotQueryReady)
            }

        case .app(let expectedProcess, let expectedWindowID, _):
            guard probes.isProcessAlive(expectedProcess) else {
                return .mismatch(.processExitedOrReplaced)
            }

            if !expectedProcess.matchesProcess(observed.process) {
                // Never conflate persistent PID == 0 (missing ownership) with allowed Electron `.unknown`.
                if observed.process.pid <= 0 {
                    return .mismatch(.unconfirmedTargetOwnership)
                }
                if FocusDisposition.isInteractiveOrSensitiveSystemApp(
                    bundleID: observed.process.bundleID,
                    name: observed.process.appName
                ) {
                    return .mismatch(.sensitiveOverlayActive)
                }
                return .mismatch(.crossAppFocusDrift)
            }

            if let expWin = expectedWindowID {
                if let obsWin = observed.windowID {
                    if expWin != obsWin {
                        return .mismatch(.windowChanged)
                    }
                } else if let winProbe = probes.frontmostWindowID {
                    if winProbe(expectedProcess.pid) != expWin {
                        return .mismatch(.windowChanged)
                    }
                }
            }

            guard let ax = observed.axContext, ax.axAvailable else {
                return .unknown("ax_unavailable")
            }

            if let focusedPID = ax.focusedElementPID, focusedPID > 0, focusedPID != expectedProcess.pid {
                let focusedBundle = ax.focusedElementBundleID
                    ?? NSRunningApplication(processIdentifier: focusedPID)?.bundleIdentifier
                let focusedName = ax.focusedElementAppName
                    ?? NSRunningApplication(processIdentifier: focusedPID)?.localizedName
                if FocusDisposition.isInteractiveOrSensitiveSystemApp(bundleID: focusedBundle, name: focusedName) {
                    return .mismatch(.sensitiveOverlayActive)
                }
                // Never exempt an interactive/editable overlay input (e.g. NotificationCenter inline reply box)
                // as a passive overlay: only non-editable passive elements may pass as `.unknown`.
                if ax.confirmsEditableInput
                    || !FocusDisposition.isPassiveOverlayCandidate(bundleID: focusedBundle, name: focusedName) {
                    return .mismatch(.axTargetPIDMismatch)
                }
                return .unknown("passive_overlay_non_editable_ax")
            }

            if ax.confirmsEditableInput {
                return .verified
            }

            // Electron / WebView / Terminal / custom canvas controls frequently expose generic AX roles
            // (`AXWebArea`, `AXGroup`, `AXScrollArea`, `AXUnknown`, or nil) on a verified matching PID:
            // return `.unknown` (allowed) so non-standard inputs are never false-positive blocked.
            return .unknown("non_standard_ax_role:\(ax.role ?? "nil")")
        }
    }

    public func preflight(
        expected: ExpectedKeyboardTarget?
    ) -> (validation: KeyboardTargetValidation, observed: KeyboardTargetSnapshot) {
        let observed = probes.observeTarget()
        return (preflight(expected: expected, observed: observed), observed)
    }

    // MARK: Gate 2 — In-flight Multi-Chunk Guard

    /// Creates a fast, lock-free-friendly per-chunk guard closure for `CommandExecutor.executeText`.
    /// Aborts remaining UTF-16 chunks immediately on event-driven `focusGeneration` drift,
    /// `(pid, launchDate)` process exit/replacement, same-PID window switch, newly popped modal sheet
    /// (`!baselineHasModalSheet && currentHasModalSheet`), Composer focus, Secure Input, or live
    /// Spotlight/Campo dismissal / window swap.
    /// NEVER steals focus back and NEVER replays delivered chunks.
    public func makeInFlightChecker(
        expected: ExpectedKeyboardTarget?,
        baselineGeneration: UInt64,
        baselineHasModalSheet: Bool = false,
        baselineSpotlightFocus: DesktopSession.SpotlightWindowSnapshot.QueryFocus? = nil,
        baselineSpotlightWindowIDs: Set<Int>? = nil
    ) -> (@Sendable () -> KeyboardTargetBlockReason?) {
        let probes = self.probes
        return {
            if probes.isSecureInputActive() {
                return .secureInputActive
            }
            if probes.isComposerFocused() {
                return .composerFocused
            }
            if probes.focusGeneration() != baselineGeneration {
                return .focusGenerationDrifted
            }
            if let expected {
                switch expected {
                case .app(let expectedProcess, let expectedWindowID, _):
                    if !probes.isProcessAlive(expectedProcess) {
                        return .processExitedOrReplaced
                    }
                    if let expectedWindowID, let winProbe = probes.frontmostWindowID {
                        if winProbe(expectedProcess.pid) != expectedWindowID {
                            return .windowChanged
                        }
                    }
                    if let sheetProbe = probes.hasModalSheet,
                       sheetProbe(expectedProcess.pid) != baselineHasModalSheet {
                        return .windowChanged
                    }
                case .spotlight:
                    if case .window(let expectedWID) = baselineSpotlightFocus,
                       probes.spotlightVisibleWindowIDs != nil || probes.spotlightWindowVisible != nil {
                        // Gate 2 mid-typing into an already Gate-1-verified Spotlight window:
                        // rely on lightweight CGWindowList visibility of the exact Gate-1 windowID
                        // AND reject any newly opened coexisting Spotlight/Campo windowID not in the
                        // Gate-1 baseline (`!currentIDs.isSubset(of: initialIDs)`), without running
                        // the heavy AX query probe on every chunk.
                        if let idsProbe = probes.spotlightVisibleWindowIDs {
                            guard let currentIDs = idsProbe(), currentIDs.contains(expectedWID) else {
                                return .spotlightNotQueryReady
                            }
                            if let initialIDs = baselineSpotlightWindowIDs,
                               !currentIDs.isSubset(of: initialIDs) {
                                return .spotlightNotQueryReady
                            }
                        }
                        if let visibleProbe = probes.spotlightWindowVisible, !visibleProbe(expectedWID) {
                            return .spotlightNotQueryReady
                        }
                    } else {
                        if let spotState = probes.spotlightState?(), spotState != .queryReady {
                            return .spotlightNotQueryReady
                        }
                        if let expectedFocus = baselineSpotlightFocus,
                           let focusProbe = probes.spotlightFocus,
                           focusProbe() != expectedFocus {
                            return .spotlightNotQueryReady
                        }
                    }
                }
            }
            return nil
        }
    }

    // MARK: Gate 3 — Coupled Transaction Commit (`text` + `press enter`)

    /// Verifies target continuity before dispatching a coupled commit key (`press enter` / `return`)
    /// following a `text` command in the same transaction.
    public func verifyCommit(
        transaction: KeyboardInputTransaction
    ) -> (validation: KeyboardTargetValidation, observed: KeyboardTargetSnapshot) {
        let observed = probes.observeTarget()
        if observed.isSecureInputActive || probes.isSecureInputActive() {
            return (.mismatch(.secureInputActive), observed)
        }
        if observed.isComposerFocused || probes.isComposerFocused() {
            return (.mismatch(.composerFocused), observed)
        }
        if observed.focusGeneration != transaction.baselineFocusGeneration
            || probes.focusGeneration() != transaction.baselineFocusGeneration {
            return (.mismatch(.focusGenerationDrifted), observed)
        }
        if let expectedProc = transaction.expectedTarget?.expectedProcess,
           let sheetProbe = probes.hasModalSheet,
           sheetProbe(expectedProc.pid) != transaction.baselineHasModalSheet {
            return (.mismatch(.windowChanged), observed)
        }
        if transaction.expectedTarget?.isSpotlight == true,
           let expectedFocus = transaction.baselineSpotlightFocus {
            let liveFocus = observed.spotlightFocus ?? probes.spotlightFocus?()
            if liveFocus != expectedFocus {
                return (.mismatch(.spotlightNotQueryReady), observed)
            }
        }
        let preflightResult = preflight(expected: transaction.expectedTarget, observed: observed)
        return (preflightResult, observed)
    }

    // MARK: Structured Telemetry Builder

    public static func telemetryFields(
        gate: String,
        command: String,
        reason: KeyboardTargetBlockReason,
        deliveryState: KeyboardDeliveryState,
        expected: ExpectedKeyboardTarget?,
        observed: KeyboardTargetSnapshot?,
        deliveredUTF16: Int? = nil,
        totalUTF16: Int? = nil,
        extra: [String: Any] = [:]
    ) -> [String: Any] {
        var fields: [String: Any] = [
            "gate": gate,
            "command": command,
            "reason": reason.rawValue,
            "delivery_state": deliveryState.rawValue,
        ]
        if let expected {
            fields["expected_intent"] = expected.intentName
            if let proc = expected.expectedProcess {
                fields["expected_pid"] = Int(proc.pid)
                fields["expected_bundle_id"] = proc.bundleID
            } else if expected.isSpotlight {
                fields["expected_target"] = "spotlight"
            }
        }
        if let observed {
            fields["observed_pid"] = Int(observed.process.pid)
            fields["observed_bundle_id"] = observed.process.bundleID
            fields["focus_generation"] = observed.focusGeneration
            fields["focus_disposition"] = observed.focusDisposition.rawValue
            if let spot = observed.spotlightState {
                fields["spotlight_state"] = spot.rawValue
            }
        }
        if let deliveredUTF16 { fields["delivered_utf16"] = deliveredUTF16 }
        if let totalUTF16 { fields["total_utf16"] = totalUTF16 }
        for (k, v) in extra { fields[k] = v }
        return fields
    }
}

// MARK: - SpotlightInputPolicy Adapter & Hot-Reuse QueryRevision Tracker

/// Client-side Spotlight hot-reuse (`cmd+a` + `backspace`) revision state (Issue #98 Defect A).
public struct SpotlightHotReuseState: Equatable, Sendable {
    public let revision: UInt64
    public let queryFocus: DesktopSession.SpotlightWindowSnapshot.QueryFocus
    public let preReuseQueryText: String?
    public let preReuseResultDigest: String?
    public let preReuseVisualDigest: String?
    public var expectedQueryText: String?
    public var typedAt: CFAbsoluteTime?

    public init(
        revision: UInt64,
        queryFocus: DesktopSession.SpotlightWindowSnapshot.QueryFocus,
        preReuseQueryText: String? = nil,
        preReuseResultDigest: String? = nil,
        preReuseVisualDigest: String? = nil,
        expectedQueryText: String? = nil,
        typedAt: CFAbsoluteTime? = nil
    ) {
        self.revision = revision
        self.queryFocus = queryFocus
        self.preReuseQueryText = preReuseQueryText
        self.preReuseResultDigest = preReuseResultDigest
        self.preReuseVisualDigest = preReuseVisualDigest
        self.expectedQueryText = expectedQueryText
        self.typedAt = typedAt
    }
}

public enum SpotlightHotReuseRefreshStatus: Equatable, Sendable {
    case refreshed
    case pending(String)
    case lostFocus(SpotlightOverlayState)
}

/// Scoped Spotlight adapter enforcing `.queryReady` vs `.actionOnly` vs `.closed` classification
/// and bounded hot-reuse `QueryRevision` refresh verification (zero added delay on cold opens).
public enum SpotlightInputPolicy {
    /// Maximum bounded wall-clock poll window (~350ms, within 250–450ms) for Spotlight hot-reuse result refresh.
    public static let hotReuseRefreshTimeoutNs: UInt64 = 350_000_000
    /// Poll cadence while awaiting Spotlight hot-reuse query/result refresh.
    public static let hotReusePollIntervalNs: UInt64 = 25_000_000

    /// Computes a quantized 4-bit luma digest strictly over the Spotlight dropdown **results list
    /// region below the query input bar** in a 32×20 `SCStream` grayscale thumbnail (columns `6..<26`,
    /// rows `8..<16`, excluding the top search input band rows `3..<8`).
    /// Typing into the query field alone cannot mutate this digest while the top result remains stale.
    public static func spotlightResultRegionDigest(thumbnail: [UInt8]) -> String? {
        let width = 32
        let height = 20
        guard thumbnail.count == width * height else { return nil }
        var hex = ""
        hex.reserveCapacity(40)
        let digits = Array("0123456789abcdef")
        for row in stride(from: 8, to: 16, by: 2) {
            for col in stride(from: 6, to: 26, by: 2) {
                let sum = Int(thumbnail[row * width + col])
                    + Int(thumbnail[row * width + col + 1])
                    + Int(thumbnail[(row + 1) * width + col])
                    + Int(thumbnail[(row + 1) * width + col + 1])
                let bucket = min(15, max(0, (sum / 4) / 16))
                hex.append(digits[bucket])
            }
        }
        return hex
    }

    /// Classifies a `SpotlightWindowSnapshot` into `.queryReady`, `.actionOnly`, or `.closed`.
    /// - `.queryReady`: visible Spotlight/Campo window AND verified editable query field focus
    ///   (or `.injected` for bool test doubles).
    /// - `.actionOnly`: visible Spotlight/Campo window (e.g. macOS 27.3 Layer 23 App Intent pill)
    ///   with `queryFocus == nil` (or focus referencing a non-visible window ID).
    /// - `.closed`: no visible Spotlight/Campo overlay.
    public static func classify(_ snapshot: DesktopSession.SpotlightWindowSnapshot?) -> SpotlightOverlayState {
        guard let snapshot else { return .closed }
        if let focus = snapshot.queryFocus {
            switch focus {
            case .injected:
                return .queryReady
            case .window(let wid):
                if snapshot.legacySpotlightWindowIDs.contains(wid)
                    || snapshot.campoOverlayWindowIDs.contains(wid) {
                    return .queryReady
                }
                return snapshot.isVisible ? .actionOnly : .closed
            }
        }
        return snapshot.isVisible ? .actionOnly : .closed
    }

    /// Evaluates whether a hot-reused Spotlight query (`cmd+a` + `backspace` -> `text`) has positive
    /// refresh evidence against a non-nil pre-reuse baseline before allowing immediate `press enter`.
    /// Fail-closed: NEVER permits Enter without a verified pre-reuse baseline delta or explicit
    /// `queryRevision` advance. Never invoked for cold-open Spotlight launches.
    public static func evaluateHotReuseRefresh(
        state: SpotlightHotReuseState,
        snapshot: DesktopSession.SpotlightWindowSnapshot?,
        elapsedNs: UInt64,
        observedVisualDigest: String? = nil
    ) -> SpotlightHotReuseRefreshStatus {
        _ = elapsedNs
        let overlayState = classify(snapshot)
        guard overlayState == .queryReady, let snapshot, snapshot.queryFocus == state.queryFocus else {
            return .lostFocus(overlayState)
        }

        // 1. If AX exposes the live query text, require it to match what we typed.
        if let observedQuery = snapshot.queryText,
           let expectedQuery = state.expectedQueryText {
            let lhs = observedQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let rhs = expectedQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !rhs.isEmpty && lhs != rhs {
                return .pending("query_text_mismatch")
            }
        }

        // 2. If snapshot provides an explicit client/provider query revision, require revision >= expected.
        if let observedRevision = snapshot.queryRevision {
            if observedRevision < state.revision {
                return .pending("revision_stale")
            }
        }

        // 3. AX result digest evidence: requires a non-nil pre-reuse baseline AND a changed non-empty digest.
        if let currentDigest = snapshot.resultDigest {
            let trimmed = currentDigest.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return .pending("results_empty")
            }
            if let preDigest = state.preReuseResultDigest?.trimmingCharacters(in: .whitespacesAndNewlines),
               !preDigest.isEmpty {
                if trimmed == preDigest {
                    return .pending("results_still_stale")
                }
                return .refreshed
            }
        }

        // 4. Explicit revision confirmation.
        if let observedRevision = snapshot.queryRevision, observedRevision >= state.revision {
            return .refreshed
        }

        // 5. Real Spotlight results-region luma digest evidence (strictly below query bar, requires non-nil baseline).
        let effectiveVisualDigest = snapshot.visualDigest ?? observedVisualDigest
        if let curVisual = effectiveVisualDigest, !curVisual.isEmpty,
           let preVisual = state.preReuseVisualDigest, !preVisual.isEmpty {
            if curVisual != preVisual {
                return .refreshed
            }
            return .pending("visual_digest_unchanged")
        }

        // Fail closed: missing baseline or zero positive refresh evidence never authorizes Enter.
        return .pending("no_positive_refresh_evidence")
    }

    /// Splits embedded `\n` / `\r\n` / `\r` inside a `text` command targeting Spotlight so the
    /// literal query text runs through Gate 1 + Gate 2 and the trailing Return runs through the
    /// exact same Gate 3 hot-reuse freshness verification before sending Return.
    /// Scans `.unicodeScalars` so Swift's single-`Character` CRLF grapheme cluster (`"\r\n"`) is always matched.
    public static func splitEmbeddedReturnForGate3(
        _ command: SkydiveAppEvent.Command
    ) -> (current: SkydiveAppEvent.Command, deferred: [SkydiveAppEvent.Command])? {
        guard command.kind == .text, let payload = command.text, !payload.isEmpty else {
            return nil
        }
        let scalars = payload.unicodeScalars
        guard let nlIdx = scalars.firstIndex(where: { $0 == "\n" || $0 == "\r" }) else {
            return nil
        }
        let head = String(scalars[..<nlIdx])
        var nextIdx = scalars.index(after: nlIdx)
        if scalars[nlIdx] == "\r", nextIdx < scalars.endIndex, scalars[nextIdx] == "\n" {
            nextIdx = scalars.index(after: nextIdx)
        }
        let tail = String(scalars[nextIdx...])
        let enterCmd = SkydiveAppEvent.Command(kind: .press, rawLine: "press enter", keyToken: "enter")
        if head.isEmpty {
            let deferred = tail.isEmpty ? [] : [SkydiveAppEvent.Command(kind: .text, rawLine: "text \(tail)", text: tail)]
            return (current: enterCmd, deferred: deferred)
        }
        let textCmd = SkydiveAppEvent.Command(kind: .text, rawLine: "text \(head)", text: head)
        var deferred: [SkydiveAppEvent.Command] = [enterCmd]
        if !tail.isEmpty {
            deferred.append(SkydiveAppEvent.Command(kind: .text, rawLine: "text \(tail)", text: tail))
        }
        return (current: textCmd, deferred: deferred)
    }

    /// Returns `true` when `command` is an unmodified submit key (`enter` / `return` / `kp_enter`)
    /// that commits a preceding `text` command in a coupled Gate 3 transaction.
    public static func isCoupledCommitKey(
        _ command: SkydiveAppEvent.Command,
        activeModifierFlags: CGEventFlags = []
    ) -> Bool {
        guard command.kind == .press,
              activeModifierFlags.isEmpty,
              let raw = command.keyToken?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return false
        }
        return raw == "enter" || raw == "return" || raw == "kp_enter" || raw == "keypad_enter"
    }

    /// Identifies keyboard shortcuts that intentionally establish a new expected keyboard target
    /// (such as `cmd+l`, `cmd+f`, `cmd+k`, `cmd+t`, `cmd+n`, `tab`, or `cmd+tab`).
    public static func targetIntentForPress(_ command: SkydiveAppEvent.Command) -> ExpectedKeyboardTarget.Intent? {
        guard command.kind == .press,
              let raw = command.keyToken?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return nil
        }
        let parts = raw.split(separator: "+").map(String.init)
        if parts.count == 1 && parts[0] == "tab" {
            return .focusShortcut
        }
        guard parts.count >= 2 else { return nil }
        let mods = Set(parts.dropLast())
        let key = parts.last ?? ""
        let hasCmd = mods.contains("cmd") || mods.contains("command")
        if hasCmd && key == "tab" {
            return .appSwitchShortcut
        }
        if hasCmd && ["l", "f", "k", "t", "n", "o", "p", "space"].contains(key) {
            return .focusShortcut
        }
        return nil
    }
}
