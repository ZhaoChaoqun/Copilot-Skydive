import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Darwin
import Foundation

public struct WindowEntry: Sendable {
    public let appName: String
    public let pid: pid_t
    public let title: String
    public let frame: CGRect
    public let isFrontmost: Bool

    public init(
        appName: String,
        pid: pid_t,
        title: String,
        frame: CGRect,
        isFrontmost: Bool
    ) {
        self.appName = appName
        self.pid = pid
        self.title = title
        self.frame = frame
        self.isFrontmost = isFrontmost
    }
}

public struct WindowSnapshot: Equatable, Sendable {
    public let windowID: CGWindowID?
    public let pid: pid_t?
    public let frame: CGRect?

    public init(windowID: CGWindowID? = nil, pid: pid_t? = nil, frame: CGRect? = nil) {
        self.windowID = windowID
        self.pid = pid
        self.frame = frame
    }
}

public struct AppIdentity: Equatable, Sendable {
    public let name: String
    public let bundleID: String
    public let pid: pid_t

    public init(name: String, bundleID: String, pid: pid_t) {
        self.name = name
        self.bundleID = bundleID
        self.pid = pid
    }
}

/// 3-state focus classifier for transient macOS system overlays and focus transitions (Issue #74).
/// Intentionally decoupled from `ExternalAppTracker.isSelfApp` so self-filtering stays pure.
public enum FocusDisposition: String, Equatable, Sendable {
    /// Non-interactive transient system HUD/notification banner (`com.apple.OSDUIHelper`,
    /// `com.apple.notificationcenterui`, non-interactive `com.apple.UserNotificationCenter`)
    /// confirmed non-interactive while the original app's AX focused window remains unchanged.
    case passiveOverlay = "passive_overlay"
    /// Interactive or sensitive system/application surface that MUST NEVER be ignored
    /// (`com.apple.SecurityAgent`, `com.apple.LocalAuthenticationRemoteService`,
    /// `com.apple.controlcenter`, `com.apple.Spotlight`, `com.apple.campo`, `com.apple.Siri`,
    /// interactive modal/permission dialogs, or another interactive app).
    case interactiveOrSensitive = "interactive_or_sensitive"
    /// Focus evidence is unavailable (AX unavailable, PID == 0) or contradictory — fail-safe
    /// pause/re-verify and abort if original focus cannot be confirmed.
    case unknown = "unknown"
}

/// Structured Accessibility / focus evidence used to classify a foreground focus change.
public struct FocusOverlayEvidence: Equatable, Sendable {
    public let axAvailable: Bool
    public let candidateIsInteractive: Bool?
    public let originalWindowUnchanged: Bool?
    public let contradictoryEvidence: Bool

    public init(
        axAvailable: Bool,
        candidateIsInteractive: Bool? = nil,
        originalWindowUnchanged: Bool? = nil,
        contradictoryEvidence: Bool = false
    ) {
        self.axAvailable = axAvailable
        self.candidateIsInteractive = candidateIsInteractive
        self.originalWindowUnchanged = originalWindowUnchanged
        self.contradictoryEvidence = contradictoryEvidence
    }
}

/// Snapshot of live foreground focus including raw frontmost app, disposition, and window ID.
public struct ForegroundFocusObservation: Equatable, Sendable {
    public let rawFrontmost: AppIdentity
    public let disposition: FocusDisposition
    public let evidence: FocusOverlayEvidence
    public let expectedAppWindowID: CGWindowID?

    public init(
        rawFrontmost: AppIdentity,
        disposition: FocusDisposition,
        evidence: FocusOverlayEvidence = FocusOverlayEvidence(axAvailable: true),
        expectedAppWindowID: CGWindowID? = nil
    ) {
        self.rawFrontmost = rawFrontmost
        self.disposition = disposition
        self.evidence = evidence
        self.expectedAppWindowID = expectedAppWindowID
    }
}

extension FocusDisposition {
    /// Known non-interactive transient macOS system overlay candidates (lowercased bundle IDs).
    /// Note: `com.apple.UserNotificationCenter` can also host interactive permission dialogs,
    /// so it is classified `.passiveOverlay` ONLY when AX evidence confirms non-interactive
    /// AND the original app's focused window has not changed.
    public static let passiveOverlayCandidateBundleIDs: Set<String> = [
        "com.apple.osduihelper",
        "com.apple.notificationcenterui",
        "com.apple.usernotificationcenter",
    ]

    public static let passiveOverlayCandidateNames: Set<String> = [
        "OSDUIHelper",
        "NotificationCenter",
        "Notification Center",
        "通知中心",
        "UserNotificationCenter",
        "用户通知中心",
    ]

    /// Interactive or sensitive system overlays that MUST NEVER be ignored.
    public static let interactiveOrSensitiveSystemBundleIDs: Set<String> = [
        "com.apple.securityagent",
        "com.apple.localauthenticationremoteservice",
        "com.apple.controlcenter",
        "com.apple.spotlight",
        "com.apple.campo",
        "com.apple.siri",
        "com.apple.coreservicesuiagent",
        "com.apple.loginwindow",
        "com.apple.screensaver.engine",
    ]

    public static let interactiveOrSensitiveSystemNames: Set<String> = [
        "SecurityAgent",
        "LocalAuthenticationRemoteService",
        "ControlCenter",
        "Control Center",
        "控制中心",
        "Spotlight",
        "聚焦",
        "Siri",
        "Siri AI",
        "CoreServicesUIAgent",
        "loginwindow",
    ]

    public static func isPassiveOverlayCandidate(bundleID: String?, name: String?) -> Bool {
        if let bid = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !bid.isEmpty {
            return passiveOverlayCandidateBundleIDs.contains(bid)
        }
        if let n = name?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty {
            return passiveOverlayCandidateNames.contains(n)
        }
        return false
    }

    public static func isInteractiveOrSensitiveSystemApp(bundleID: String?, name: String?) -> Bool {
        if let bid = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !bid.isEmpty {
            return interactiveOrSensitiveSystemBundleIDs.contains(bid)
        }
        if let n = name?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty {
            return interactiveOrSensitiveSystemNames.contains(n)
        }
        return false
    }

    /// Classifies `candidate` into `.passiveOverlay`, `.interactiveOrSensitive`, or `.unknown`.
    /// - PID <= 0 -> `.unknown` (fail-safe pause/re-verify).
    /// - Known interactive/sensitive system prompts (`SecurityAgent`, `LocalAuthenticationRemoteService`,
    ///   `controlcenter`, `Spotlight`, `campo`, `Siri`) -> `.interactiveOrSensitive` even without AX.
    /// - Confirmed interactive modal/dialog (`evidence.candidateIsInteractive == true`) -> `.interactiveOrSensitive`.
    /// - Known passive overlay candidate -> `.passiveOverlay` ONLY when AX is available, evidence is
    ///   non-contradictory, `candidateIsInteractive == false`, AND `originalWindowUnchanged == true`;
    ///   if `originalWindowUnchanged == false` -> `.interactiveOrSensitive`; otherwise `.unknown`.
    /// - Any other external app -> `.unknown` if evidence is contradictory, else `.interactiveOrSensitive`.
    public static func classify(
        candidate: AppIdentity,
        evidence: FocusOverlayEvidence
    ) -> FocusDisposition {
        guard candidate.pid > 0 else {
            return .unknown
        }
        if isInteractiveOrSensitiveSystemApp(bundleID: candidate.bundleID, name: candidate.name) {
            return .interactiveOrSensitive
        }
        if evidence.candidateIsInteractive == true {
            return .interactiveOrSensitive
        }
        if isPassiveOverlayCandidate(bundleID: candidate.bundleID, name: candidate.name) {
            if evidence.contradictoryEvidence || !evidence.axAvailable {
                return .unknown
            }
            if evidence.candidateIsInteractive == false && evidence.originalWindowUnchanged == true {
                return .passiveOverlay
            }
            if evidence.originalWindowUnchanged == false {
                return .interactiveOrSensitive
            }
            return .unknown
        }
        if evidence.contradictoryEvidence {
            return .unknown
        }
        return .interactiveOrSensitive
    }
}

/// Continuously observes macOS application activations and tracks the most recent external
/// (non-CopilotSkydive) frontmost application so overlay focus never swallows synthetic desktop events.
public final class ExternalAppTracker: @unchecked Sendable {
    public static let shared = ExternalAppTracker()

    public let ownPID: pid_t
    public let ownBundleID: String

    private let lock = NSLock()
    private var lastExternal: AppIdentity?
    private var observerToken: NSObjectProtocol?
    private var _focusGeneration: UInt64 = 0

    public init(ownPID: pid_t = getpid(), ownBundleID: String = Bundle.main.bundleIdentifier ?? "com.copilot.skydive") {
        self.ownPID = ownPID
        self.ownBundleID = ownBundleID
    }

    deinit {
        if let token = observerToken {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
    }

    /// Monotonic event-driven focus generation bumped on every `NSWorkspace` application activation.
    public var currentFocusGeneration: UInt64 {
        lock.withLock { _focusGeneration }
    }

    @discardableResult
    public func bumpFocusGeneration() -> UInt64 {
        lock.withLock {
            _focusGeneration &+= 1
            return _focusGeneration
        }
    }

    /// Pure self-app filter — NEVER expanded to absorb third-party or macOS system overlays.
    public func isSelfApp(pid: pid_t, bundleID: String? = nil, name: String? = nil) -> Bool {
        if pid <= 0 { return true }
        if pid == ownPID { return true }
        if let bid = bundleID, !bid.isEmpty {
            if bid == ownBundleID || bid == "com.copilot.skydive" {
                return true
            }
        }
        if let n = name, (n == "Copilot Skydive" || n == "CopilotSkydive") {
            return true
        }
        return false
    }

    /// Returns `true` for system overlay daemons that must NEVER overwrite `lastExternal`
    /// or be returned as the reactivation target of `reactivateLastExternalApp()`.
    public func isNonRecordableSystemOverlay(bundleID: String?, name: String?) -> Bool {
        FocusDisposition.isPassiveOverlayCandidate(bundleID: bundleID, name: name)
            || FocusDisposition.isInteractiveOrSensitiveSystemApp(bundleID: bundleID, name: name)
    }

    public func startObserving() {
        lock.lock()
        let already = (observerToken != nil)
        lock.unlock()
        if !already {
            captureFrontmostIfExternal()
            let token = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let self else { return }
                _ = self.bumpFocusGeneration()
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self.recordIfExternal(app)
            }
            lock.lock()
            observerToken = token
            lock.unlock()
        }
    }

    public func captureFrontmostIfExternal() {
        recordIfExternal(NSWorkspace.shared.frontmostApplication)
    }

    public func recordIfExternal(_ app: NSRunningApplication?) {
        guard let app, !app.isTerminated else { return }
        recordCandidate(
            pid: app.processIdentifier,
            name: app.localizedName ?? "Unknown",
            bundleID: app.bundleIdentifier ?? ""
        )
    }

    @discardableResult
    public func recordCandidate(
        pid: pid_t,
        name: String,
        bundleID: String,
        disposition: FocusDisposition? = nil
    ) -> Bool {
        guard !isSelfApp(pid: pid, bundleID: bundleID, name: name) else { return false }
        if disposition == .passiveOverlay || disposition == .unknown {
            return false
        }
        if isNonRecordableSystemOverlay(bundleID: bundleID, name: name) {
            return false
        }
        let identity = AppIdentity(name: name.isEmpty ? "Unknown" : name, bundleID: bundleID, pid: pid)
        lock.withLock { lastExternal = identity }
        return true
    }

    public func lastExternalApp() -> AppIdentity? {
        lock.withLock {
            guard let saved = lastExternal,
                  !isSelfApp(pid: saved.pid, bundleID: saved.bundleID, name: saved.name),
                  !FocusDisposition.isPassiveOverlayCandidate(bundleID: saved.bundleID, name: saved.name) else {
                return nil
            }
            return saved
        }
    }

    public func clear() {
        lock.withLock { lastExternal = nil }
    }

    public func resolveTargetApp(
        currentFrontmost: AppIdentity?,
        windowFallback: [AppIdentity],
        currentFrontmostDisposition: FocusDisposition? = nil,
        isProcessAlive: (pid_t) -> Bool = { pid in
            guard pid > 0 else { return false }
            if let running = NSRunningApplication(processIdentifier: pid) {
                return !running.isTerminated
            }
            return kill(pid, 0) == 0
        }
    ) -> AppIdentity {
        if let front = currentFrontmost, !isSelfApp(pid: front.pid, bundleID: front.bundleID, name: front.name) {
            let effectiveDisposition: FocusDisposition
            if let explicit = currentFrontmostDisposition {
                effectiveDisposition = explicit
            } else if FocusDisposition.isInteractiveOrSensitiveSystemApp(bundleID: front.bundleID, name: front.name) {
                effectiveDisposition = .interactiveOrSensitive
            } else if FocusDisposition.isPassiveOverlayCandidate(bundleID: front.bundleID, name: front.name) {
                // Without confirmed AX non-interactive + unchanged-window evidence, treat as `.unknown` (fail-safe).
                effectiveDisposition = .unknown
            } else {
                effectiveDisposition = .interactiveOrSensitive
            }

            switch effectiveDisposition {
            case .passiveOverlay:
                // Passive overlay confirmed non-interactive while original window is unchanged:
                // never overwrite `lastExternal`; fall through to saved external / non-passive fallback.
                break
            case .interactiveOrSensitive:
                // Never ignore interactive/sensitive overlays or regular app switches; record only normal apps.
                if !isNonRecordableSystemOverlay(bundleID: front.bundleID, name: front.name) {
                    recordCandidate(pid: front.pid, name: front.name, bundleID: front.bundleID, disposition: effectiveDisposition)
                }
                return front
            case .unknown:
                // Fail-safe: never overwrite `lastExternal`, and do NOT silently pretend focus stayed unchanged.
                return front
            }
        }
        if let saved = lastExternalApp(), isProcessAlive(saved.pid) {
            return saved
        }
        if let win = windowFallback.first(where: {
            !isSelfApp(pid: $0.pid, bundleID: $0.bundleID, name: $0.name)
                && !FocusDisposition.isPassiveOverlayCandidate(bundleID: $0.bundleID, name: $0.name)
        }) {
            recordCandidate(pid: win.pid, name: win.name, bundleID: win.bundleID)
            return win
        }
        return AppIdentity(name: "Unknown", bundleID: "", pid: 0)
    }

    public func resolveLiveTargetApp() -> AppIdentity {
        let front: AppIdentity? = NSWorkspace.shared.frontmostApplication.map {
            AppIdentity(
                name: $0.localizedName ?? "Unknown",
                bundleID: $0.bundleIdentifier ?? "",
                pid: $0.processIdentifier
            )
        }
        if let front, !isSelfApp(pid: front.pid, bundleID: front.bundleID, name: front.name) {
            let disposition: FocusDisposition
            if FocusDisposition.isInteractiveOrSensitiveSystemApp(bundleID: front.bundleID, name: front.name) {
                disposition = .interactiveOrSensitive
            } else if FocusDisposition.isPassiveOverlayCandidate(bundleID: front.bundleID, name: front.name) {
                let expected = lastExternalApp()
                let expectedWin = expected.flatMap { SecureInputFocus.frontmostWindowID(forPID: $0.pid) }
                let evidence = SecureInputFocus.probeFocusOverlayEvidenceLive(
                    candidate: front,
                    expectedPID: expected?.pid,
                    expectedWindowID: expectedWin
                )
                disposition = FocusDisposition.classify(candidate: front, evidence: evidence)
            } else {
                disposition = .interactiveOrSensitive
            }
            if disposition != .passiveOverlay {
                if disposition == .interactiveOrSensitive,
                   !isNonRecordableSystemOverlay(bundleID: front.bundleID, name: front.name) {
                    recordCandidate(pid: front.pid, name: front.name, bundleID: front.bundleID, disposition: disposition)
                }
                return front
            }
            // Confirmed `.passiveOverlay`: fall through to saved external / non-passive window fallback.
        }
        if let saved = lastExternalApp(),
           let running = NSRunningApplication(processIdentifier: saved.pid),
           !running.isTerminated {
            return saved
        }
        return resolveTargetApp(
            currentFrontmost: front,
            windowFallback: Self.topExternalLayer0Windows(excluding: self),
            currentFrontmostDisposition: front.flatMap {
                FocusDisposition.isPassiveOverlayCandidate(bundleID: $0.bundleID, name: $0.name) ? .passiveOverlay : nil
            }
        )
    }

    /// Resolves the reactivation target without activating it (deterministic test seam for `reactivateLastExternalApp`).
    /// Never returns self or any passive/system overlay.
    public func resolveReactivationTarget(
        windowFallback: [AppIdentity],
        isProcessAlive: (pid_t) -> Bool = { pid in
            guard pid > 0 else { return false }
            if let running = NSRunningApplication(processIdentifier: pid) {
                return !running.isTerminated
            }
            return kill(pid, 0) == 0
        }
    ) -> AppIdentity? {
        if let saved = lastExternalApp(),
           !isSelfApp(pid: saved.pid, bundleID: saved.bundleID, name: saved.name),
           !isNonRecordableSystemOverlay(bundleID: saved.bundleID, name: saved.name),
           isProcessAlive(saved.pid) {
            return saved
        }
        return windowFallback.first {
            $0.pid > 0
                && !isSelfApp(pid: $0.pid, bundleID: $0.bundleID, name: $0.name)
                && !isNonRecordableSystemOverlay(bundleID: $0.bundleID, name: $0.name)
                && isProcessAlive($0.pid)
        }
    }

    @discardableResult
    public func reactivateLastExternalApp() -> Bool {
        if NSClassFromString("XCTestCase") != nil {
            return false
        }
        let target = resolveReactivationTarget(
            windowFallback: Self.topExternalLayer0Windows(excluding: self)
        )
        guard let target, target.pid > 0,
              let running = NSRunningApplication(processIdentifier: target.pid),
              !running.isTerminated else { return false }
        return running.activate(options: [.activateAllWindows])
    }

    private static func topExternalLayer0Windows(excluding tracker: ExternalAppTracker) -> [AppIdentity] {
        guard let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var result: [AppIdentity] = []
        for info in infoList {
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            if layer != 0 { continue }
            let pid = pid_t(info[kCGWindowOwnerPID as String] as? Int ?? 0)
            let name = info[kCGWindowOwnerName as String] as? String ?? ""
            let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
            if tracker.isSelfApp(pid: pid, bundleID: bundleID, name: name) { continue }
            if FocusDisposition.isPassiveOverlayCandidate(bundleID: bundleID, name: name) { continue }
            guard let b = info[kCGWindowBounds as String] as? [String: Any],
                  let w = b["Width"] as? Double, let h = b["Height"] as? Double,
                  w >= 60, h >= 40 else { continue }
            result.append(AppIdentity(name: name.isEmpty ? "Unknown" : name, bundleID: bundleID, pid: pid))
        }
        return result
    }
}

/// Secure Input detection & external app focus guard aligned with original Skydive (`SecureInputFocus`).
public enum SecureInputFocus {
    private static let systemWideAXLock = NSLock()

    /// Serializes temporary timeout overrides on the process-wide `AXUIElementCreateSystemWide()`
    /// singleton so concurrent AX probes never race on `AXUIElementSetMessagingTimeout`.
    public static func withSystemWideAXElement<T>(
        timeout: Float = 0.05,
        _ body: (AXUIElement) -> T
    ) -> T {
        systemWideAXLock.withLock {
            let systemWide = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(systemWide, timeout)
            defer { AXUIElementSetMessagingTimeout(systemWide, 0) }
            return body(systemWide)
        }
    }

    public static func isSecureInputActive() -> Bool {
        IsSecureEventInputEnabled()
    }

    /// Returns `true` when `app` represents the macOS lock screen (`loginwindow`).
    public static func isLockScreenApp(_ app: AppIdentity?) -> Bool {
        guard let app else { return false }
        let bundle = app.bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if bundle == "com.apple.loginwindow" {
            return true
        }
        let name = app.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return name == "loginwindow"
    }

    /// Evaluates a CoreGraphics session dictionary (`CGSessionCopyCurrentDictionary()`)
    /// for `CGSSessionScreenIsLocked == true`.
    public static func isSessionDictionaryScreenLocked(_ sessionDict: [String: Any]?) -> Bool {
        guard let sessionDict else { return false }
        if let locked = sessionDict["CGSSessionScreenIsLocked"] as? Bool {
            return locked
        }
        if let lockedNum = sessionDict["CGSSessionScreenIsLocked"] as? NSNumber {
            return lockedNum.boolValue
        }
        return false
    }

    /// Injectable macOS screen-lock detector: returns `true` when
    /// `CGSessionCopyCurrentDictionary()` reports `CGSSessionScreenIsLocked == true`
    /// OR the frontmost app is `com.apple.loginwindow` / `loginwindow`.
    public static func isScreenLocked(
        sessionDictionaryProvider: () -> [String: Any]? = {
            CGSessionCopyCurrentDictionary() as? [String: Any]
        },
        frontmostAppProvider: () -> AppIdentity? = rawFrontmostApp
    ) -> Bool {
        if isSessionDictionaryScreenLocked(sessionDictionaryProvider()) {
            return true
        }
        if isLockScreenApp(frontmostAppProvider()) {
            return true
        }
        return false
    }

    public static func ensureKeyboardInjectionAllowed(
        checkSecureInput: () -> Bool = isSecureInputActive
    ) throws {
        if checkSecureInput() {
            throw DesktopControlError.secureInputActive
        }
    }

    public static func frontmostExternalApp() -> AppIdentity {
        ExternalAppTracker.shared.resolveLiveTargetApp()
    }

    /// Reads the raw current frontmost `NSRunningApplication` without hiding transient overlays.
    public static func rawFrontmostApp() -> AppIdentity? {
        guard let app = NSWorkspace.shared.frontmostApplication, !app.isTerminated else {
            return nil
        }
        return AppIdentity(
            name: app.localizedName ?? "Unknown",
            bundleID: app.bundleIdentifier ?? "",
            pid: app.processIdentifier
        )
    }

    /// Probes Accessibility / WindowServer evidence for `candidate` against an optional expected app/window.
    /// Guards the process-wide `AXUIElementCreateSystemWide()` timeout with `systemWideAXLock`.
    public static func probeFocusOverlayEvidenceLive(
        candidate: AppIdentity,
        expectedPID: pid_t?,
        expectedWindowID: CGWindowID?
    ) -> FocusOverlayEvidence {
        guard candidate.pid > 0 else {
            return FocusOverlayEvidence(axAvailable: false)
        }
        guard AXIsProcessTrusted() else {
            return FocusOverlayEvidence(axAvailable: false)
        }

        let (focusedAppPID, focusedElementPID, focusedElementRole): (pid_t, pid_t, String?) = withSystemWideAXElement(timeout: 0.05) { systemWide in
            var appPID: pid_t = 0
            var appRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &appRef) == .success,
               let ref = appRef, CFGetTypeID(ref) == AXUIElementGetTypeID() {
                _ = AXUIElementGetPid(ref as! AXUIElement, &appPID)
            }

            var elemPID: pid_t = 0
            var elemRole: String? = nil
            var elemRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &elemRef) == .success,
               let ref = elemRef, CFGetTypeID(ref) == AXUIElementGetTypeID() {
                let axEl = ref as! AXUIElement
                _ = AXUIElementGetPid(axEl, &elemPID)
                AXUIElementSetMessagingTimeout(axEl, 0.05)
                elemRole = LiveAXUIElement(axEl, maxChildren: 0).role
            }
            return (appPID, elemPID, elemRole)
        }

        var candidateHasModalDialog = false
        let candidateAppAX = AXUIElementCreateApplication(candidate.pid)
        AXUIElementSetMessagingTimeout(candidateAppAX, 0.05)
        var candidateFocusedWin: CFTypeRef?
        if AXUIElementCopyAttributeValue(candidateAppAX, kAXFocusedWindowAttribute as CFString, &candidateFocusedWin) == .success,
           let ref = candidateFocusedWin, CFGetTypeID(ref) == AXUIElementGetTypeID() {
            let winEl = LiveAXUIElement(ref as! AXUIElement, maxChildren: 0)
            let role = winEl.role ?? ""
            let subrole = winEl.subrole ?? ""
            if role == "AXSheet"
                || subrole == "AXDialog"
                || subrole == "AXSystemDialog"
                || subrole == "AXSheet"
                || subrole == "AXStandardWindow" {
                candidateHasModalDialog = true
            }
        }

        let candidateOwnsKeyboardFocus = (focusedElementPID == candidate.pid) && (focusedElementRole != nil)
        let candidateIsInteractive = candidateOwnsKeyboardFocus || candidateHasModalDialog

        var originalWindowUnchanged: Bool? = nil
        if let expPID = expectedPID, expPID > 0 {
            let expAppAX = AXUIElementCreateApplication(expPID)
            AXUIElementSetMessagingTimeout(expAppAX, 0.05)
            var expFocusedWin: CFTypeRef?
            let winErr = AXUIElementCopyAttributeValue(
                expAppAX,
                kAXFocusedWindowAttribute as CFString,
                &expFocusedWin
            )
            // Only confirm or negate window continuity when AX succeeds; AX lookup failure
            // leaves `originalWindowUnchanged == nil` -> `.unknown` (never falsely `.changed`).
            if winErr == .success, expFocusedWin != nil {
                if let expWinID = expectedWindowID {
                    if let currentWinID = frontmostWindowID(forPID: expPID) {
                        originalWindowUnchanged = (currentWinID == expWinID)
                    } else {
                        originalWindowUnchanged = nil
                    }
                } else {
                    originalWindowUnchanged = true
                }
            }
        }

        let contradictory: Bool = {
            if focusedAppPID > 0 && focusedAppPID != candidate.pid {
                if let expPID = expectedPID, expPID > 0 {
                    return focusedAppPID != expPID
                }
                return true
            }
            return false
        }()

        return FocusOverlayEvidence(
            axAvailable: true,
            candidateIsInteractive: candidateIsInteractive,
            originalWindowUnchanged: originalWindowUnchanged,
            contradictoryEvidence: contradictory
        )
    }

    /// Observes live foreground focus with full 3-state `FocusDisposition` classification for watchdogs
    /// and keyboard guards. Never silently hides a passive overlay so callers pause before posting keys.
    public static func observeLiveForegroundFocus(
        expectedPID: pid_t?,
        expectedWindowID: CGWindowID?
    ) -> ForegroundFocusObservation {
        let currentExpectedWinID = expectedPID.flatMap { $0 > 0 ? frontmostWindowID(forPID: $0) : nil }
        guard let raw = rawFrontmostApp() else {
            return ForegroundFocusObservation(
                rawFrontmost: AppIdentity(name: "Unknown", bundleID: "", pid: 0),
                disposition: .unknown,
                evidence: FocusOverlayEvidence(axAvailable: false),
                expectedAppWindowID: currentExpectedWinID
            )
        }
        if ExternalAppTracker.shared.isSelfApp(pid: raw.pid, bundleID: raw.bundleID, name: raw.name) {
            let resolved = ExternalAppTracker.shared.resolveLiveTargetApp()
            let evidence = FocusOverlayEvidence(axAvailable: AXIsProcessTrusted())
            let disp: FocusDisposition = resolved.pid > 0 ? .interactiveOrSensitive : .unknown
            return ForegroundFocusObservation(
                rawFrontmost: resolved,
                disposition: disp,
                evidence: evidence,
                expectedAppWindowID: currentExpectedWinID
            )
        }
        if let expPID = expectedPID, raw.pid == expPID {
            let unchanged = (expectedWindowID == nil) || (currentExpectedWinID == expectedWindowID)
            let evidence = FocusOverlayEvidence(
                axAvailable: true,
                candidateIsInteractive: false,
                originalWindowUnchanged: unchanged
            )
            return ForegroundFocusObservation(
                rawFrontmost: raw,
                disposition: .interactiveOrSensitive,
                evidence: evidence,
                expectedAppWindowID: currentExpectedWinID
            )
        }
        let evidence: FocusOverlayEvidence
        if FocusDisposition.isPassiveOverlayCandidate(bundleID: raw.bundleID, name: raw.name) {
            evidence = probeFocusOverlayEvidenceLive(
                candidate: raw,
                expectedPID: expectedPID,
                expectedWindowID: expectedWindowID
            )
        } else {
            evidence = FocusOverlayEvidence(axAvailable: AXIsProcessTrusted())
        }
        let disposition = FocusDisposition.classify(candidate: raw, evidence: evidence)
        return ForegroundFocusObservation(
            rawFrontmost: raw,
            disposition: disposition,
            evidence: evidence,
            expectedAppWindowID: currentExpectedWinID
        )
    }

    /// Lists visible on-screen layer-0 windows using pure `CGWindowListCopyWindowInfo`.
    public static func listVisibleWindows() -> [WindowEntry] {
        guard let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let frontPID = frontmostExternalApp().pid
        var entries: [WindowEntry] = []
        for info in infoList {
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            if layer != 0 { continue }
            let appName = info[kCGWindowOwnerName as String] as? String ?? ""
            let pid = pid_t(info[kCGWindowOwnerPID as String] as? Int ?? 0)
            if ExternalAppTracker.shared.isSelfApp(pid: pid, name: appName) { continue }
            let title = info[kCGWindowName as String] as? String ?? ""
            guard let b = info[kCGWindowBounds as String] as? [String: Any],
                  let x = b["X"] as? Double, let y = b["Y"] as? Double,
                  let w = b["Width"] as? Double, let h = b["Height"] as? Double,
                  w >= 60, h >= 40 else { continue }
            entries.append(WindowEntry(
                appName: appName,
                pid: pid,
                title: title,
                frame: CGRect(x: x, y: y, width: w, height: h),
                isFrontmost: pid == frontPID
            ))
        }
        return entries
    }

    public static func activeWindowFrame(pid: pid_t) -> CGRect? {
        guard pid > 0, !ExternalAppTracker.shared.isSelfApp(pid: pid) else { return nil }
        return listVisibleWindows().first(where: { $0.pid == pid })?.frame
    }

    private typealias AXGetWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    // This SPI is not guaranteed to exist on every macOS version. Resolve it once, at runtime.
    private static let getAXWindow: AXGetWindow? = {
        guard let handle = dlopen(nil, RTLD_LAZY),
              let symbol = dlsym(handle, "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: AXGetWindow.self)
    }()

    internal static func axWindowID(_ element: AXUIElement) -> CGWindowID? {
        var id = kCGNullWindowID
        guard let getAXWindow, getAXWindow(element, &id) == .success, id != kCGNullWindowID else { return nil }
        return id
    }

    private static func ownedWindow(_ attribute: String, in app: AXUIElement, pid: pid_t) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, attribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        let window = ref as! AXUIElement
        var owner: pid_t = 0
        guard AXUIElementGetPid(window, &owner) == .success, owner == pid else { return nil }
        AXUIElementSetMessagingTimeout(window, 0.05)
        return window
    }

    /// Layer-0 z-order includes non-key windows (e.g. the Chrome Omnibox dropdown).
    /// A real focused window must still beat the previous main window, including for dialogs.
    internal static func keyboardWindowID(
        axID: (String) -> CGWindowID?,
        cgFallback: () -> CGWindowID?
    ) -> CGWindowID? {
        axID(kAXFocusedWindowAttribute) ?? axID(kAXMainWindowAttribute) ?? cgFallback()
    }

    public static func frontmostWindowID(forPID pid: pid_t) -> CGWindowID? {
        guard pid > 0, !ExternalAppTracker.shared.isSelfApp(pid: pid) else { return nil }
        guard AXIsProcessTrusted(), getAXWindow != nil else { return firstLayerZeroWindowID(forPID: pid) }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        return keyboardWindowID(
            axID: { attribute in ownedWindow(attribute, in: app, pid: pid).flatMap(axWindowID) },
            cgFallback: { firstLayerZeroWindowID(forPID: pid) }
        )
    }

    private static func firstLayerZeroWindowID(forPID pid: pid_t) -> CGWindowID? {
        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }
        for info in infoList {
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            if layer != 0 { continue }
            let ownerPID = pid_t(info[kCGWindowOwnerPID as String] as? Int ?? 0)
            if ownerPID != pid { continue }
            guard let b = info[kCGWindowBounds as String] as? [String: Any],
                  let w = b["Width"] as? Double, let h = b["Height"] as? Double,
                  w >= 60, h >= 40 else { continue }
            if let num = info[kCGWindowNumber as String] as? NSNumber {
                let wid = CGWindowID(num.uint32Value)
                if wid != kCGNullWindowID {
                    return wid
                }
            }
        }
        return nil
    }

    /// Returns `true` when `pid` currently presents a focused modal sheet or system/app dialog
    /// (`AXSheet`, `AXDialog`, `AXSystemDialog`, or non-empty `AXSheets` on its focused window),
    /// allowing Gate 2 to catch same-PID modal sheets even when the layer-0 `CGWindowID` is unchanged.
    public static func hasFocusedModalSheet(forPID pid: pid_t) -> Bool {
        guard pid > 0, !ExternalAppTracker.shared.isSelfApp(pid: pid), AXIsProcessTrusted() else {
            return false
        }
        let appAX = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appAX, 0.05)
        guard let winAX = ownedWindow(kAXFocusedWindowAttribute, in: appAX, pid: pid)
            ?? ownedWindow(kAXMainWindowAttribute, in: appAX, pid: pid) else { return false }
        let liveWin = LiveAXUIElement(winAX, maxChildren: 0)
        let role = liveWin.role ?? ""
        let subrole = liveWin.subrole ?? ""
        if role == "AXSheet" || subrole == "AXSheet" || subrole == "AXDialog" || subrole == "AXSystemDialog" {
            return true
        }
        var modal: CFTypeRef?
        if AXUIElementCopyAttributeValue(winAX, kAXModalAttribute as CFString, &modal) == .success,
           modal as? Bool == true {
            return true
        }
        var sheetsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(winAX, "AXSheets" as CFString, &sheetsRef) == .success,
           let sheets = sheetsRef as? [Any], !sheets.isEmpty {
            return true
        }
        return false
    }
}
