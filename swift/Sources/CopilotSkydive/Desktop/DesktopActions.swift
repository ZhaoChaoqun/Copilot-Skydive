import AppKit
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

/// Continuously observes macOS application activations and tracks the most recent
/// external (non-CopilotSkydive) frontmost application so text submission or overlay focus
/// never causes desktop operations to target CopilotSkydive itself.
public final class ExternalAppTracker: @unchecked Sendable {
    public static let shared = ExternalAppTracker()

    public let ownPID: pid_t
    public let ownBundleID: String

    private let lock = NSLock()
    private var lastExternal: AppIdentity?
    private var observerToken: NSObjectProtocol?

    public init(ownPID: pid_t = getpid(), ownBundleID: String = Bundle.main.bundleIdentifier ?? "com.copilot.skydive") {
        self.ownPID = ownPID
        self.ownBundleID = ownBundleID
    }

    deinit {
        if let token = observerToken {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
    }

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
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.recordIfExternal(app)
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
    public func recordCandidate(pid: pid_t, name: String, bundleID: String) -> Bool {
        guard !isSelfApp(pid: pid, bundleID: bundleID, name: name) else { return false }
        let identity = AppIdentity(name: name.isEmpty ? "Unknown" : name, bundleID: bundleID, pid: pid)
        lock.lock()
        lastExternal = identity
        lock.unlock()
        return true
    }

    public func lastExternalApp() -> AppIdentity? {
        lock.lock()
        let current = lastExternal
        lock.unlock()
        return current
    }

    public func clear() {
        lock.lock()
        lastExternal = nil
        lock.unlock()
    }

    /// Pure resolution helper for unit testing and runtime fallback:
    /// 1) current frontmost if external
    /// 2) last recorded external app if alive
    /// 3) topmost external layer-0 window from `CGWindowListCopyWindowInfo`
    public func resolveTargetApp(
        currentFrontmost: AppIdentity?,
        windowFallback: [AppIdentity],
        isProcessAlive: (pid_t) -> Bool = { pid in
            guard pid > 0 else { return false }
            if let running = NSRunningApplication(processIdentifier: pid) {
                return !running.isTerminated
            }
            return kill(pid, 0) == 0
        }
    ) -> AppIdentity {
        if let front = currentFrontmost, !isSelfApp(pid: front.pid, bundleID: front.bundleID, name: front.name) {
            recordCandidate(pid: front.pid, name: front.name, bundleID: front.bundleID)
            return front
        }
        if let saved = lastExternalApp(), isProcessAlive(saved.pid) {
            return saved
        }
        if let win = windowFallback.first(where: { !isSelfApp(pid: $0.pid, bundleID: $0.bundleID, name: $0.name) }) {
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
            recordCandidate(pid: front.pid, name: front.name, bundleID: front.bundleID)
            return front
        }
        if let saved = lastExternalApp(),
           let running = NSRunningApplication(processIdentifier: saved.pid),
           !running.isTerminated {
            return saved
        }
        return resolveTargetApp(currentFrontmost: front, windowFallback: Self.topExternalLayer0Windows(excluding: self))
    }

    @discardableResult
    public func reactivateLastExternalApp() -> Bool {
        let target: AppIdentity?
        if let saved = lastExternalApp(),
           let running = NSRunningApplication(processIdentifier: saved.pid),
           !running.isTerminated {
            target = saved
        } else {
            target = Self.topExternalLayer0Windows(excluding: self).first
        }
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
            guard let b = info[kCGWindowBounds as String] as? [String: Any],
                  let w = b["Width"] as? Double, let h = b["Height"] as? Double,
                  w >= 60, h >= 40 else { continue }
            result.append(AppIdentity(name: name.isEmpty ? "Unknown" : name, bundleID: bundleID, pid: pid))
        }
        return result
    }
}

/// Detects if the user triggers the global double-Escape emergency brake while the agent is acting.
/// Retains historical `threshold` / `cursorProvider` / `settle(at:)` signatures for compatibility
/// without falsely aborting actions on 28px cursor jitter.
public final class InterruptGuard: @unchecked Sendable {
    public static let defaultMovementThreshold: CGFloat = 28.0

    private let lock = NSLock()
    private let escapeDetector: DoubleEscapeDetector?
    private var _interruptReason: String?

    public init(
        threshold: CGFloat = InterruptGuard.defaultMovementThreshold,
        escapeDetector: DoubleEscapeDetector? = ActionGate.shared.escapeDetector,
        cursorProvider: (@Sendable () -> CGPoint)? = nil
    ) {
        _ = threshold
        _ = cursorProvider
        self.escapeDetector = escapeDetector
    }

    public var interruptReason: String? {
        lock.lock()
        defer { lock.unlock() }
        return _interruptReason
    }

    public func settle(at point: CGPoint? = nil) {
        _ = point
    }

    public func checkInterrupted() -> Bool {
        if let esc = escapeDetector, esc.isTriggered {
            lock.lock()
            _interruptReason = "用户双击 Esc 触发紧急刹车"
            lock.unlock()
            return true
        }
        return false
    }
}

/// Tunable click timing cadence (modeled after native Skydive's `ClickPacing`).
/// `.fast` keeps single-click fixed sleep overhead at ~36ms while preserving macOS/Electron double-click recognition.
public struct ClickPacing: Equatable, Sendable {
    public let preClickSettleUs: UInt32
    public let mouseDownHoldUs: UInt32
    public let interClickDelayUs: UInt32
    public let postClickSettleUs: UInt32

    public init(
        preClickSettleUs: UInt32,
        mouseDownHoldUs: UInt32,
        interClickDelayUs: UInt32,
        postClickSettleUs: UInt32
    ) {
        self.preClickSettleUs = preClickSettleUs
        self.mouseDownHoldUs = mouseDownHoldUs
        self.interClickDelayUs = interClickDelayUs
        self.postClickSettleUs = postClickSettleUs
    }

    /// Snappy default cadence tuned for macOS & Electron reliability (~36ms single click, ~68ms double click).
    public static let fast = ClickPacing(
        preClickSettleUs: 10_000,
        mouseDownHoldUs: 14_000,
        interClickDelayUs: 18_000,
        postClickSettleUs: 12_000
    )

    /// Fixed sleep overhead for a single click (`pre + downHold + post`) in microseconds.
    public var singleClickOverheadUs: UInt32 {
        preClickSettleUs + mouseDownHoldUs + postClickSettleUs
    }

    /// Fixed sleep overhead for a double click (`pre + downHold + inter + downHold + post`) in microseconds.
    public var doubleClickOverheadUs: UInt32 {
        preClickSettleUs + mouseDownHoldUs + interClickDelayUs + mouseDownHoldUs + postClickSettleUs
    }
}

/// Guards mutating keyboard/click actions against accidental self-focus drift (inspired by native Skydive's
/// `SyntheticAppFocusEnforcer`): if `CopilotSkydive` itself holds frontmost focus, reactivates the last
/// external application briefly before injecting synthetic events so input is never swallowed by our overlay.
public enum SyntheticAppFocusEnforcer {
    public static let defaultReactivationSettleUs: UInt32 = 25_000

    /// Returns `true` if self-focus drift was detected and external app reactivation was triggered.
    @discardableResult
    public static func ensureExternalAppFocusedAsync(
        isSelfFrontmost: @Sendable () async -> Bool = {
            await MainActor.run {
                guard let front = NSWorkspace.shared.frontmostApplication else { return false }
                return ExternalAppTracker.shared.isSelfApp(
                    pid: front.processIdentifier,
                    bundleID: front.bundleIdentifier,
                    name: front.localizedName
                )
            }
        },
        reactivateExternalApp: @Sendable () async -> Bool = {
            await MainActor.run {
                ExternalAppTracker.shared.reactivateLastExternalApp()
            }
        },
        settleUs: UInt32 = SyntheticAppFocusEnforcer.defaultReactivationSettleUs
    ) async -> Bool {
        guard await isSelfFrontmost() else { return false }
        let reactivated = await reactivateExternalApp()
        if reactivated && settleUs > 0 {
            try? await Task.sleep(nanoseconds: UInt64(settleUs) * 1_000)
        }
        return reactivated
    }
}

/// User-configurable default pointer movement speed preset.
public enum CursorSpeedPreset: String, CaseIterable, Codable, Equatable, Sendable {
    case fast
    case balanced
    case deliberate

    public static let userDefaultsKey = "com.copilot.skydive.cursorSpeedPreset"
    /// Unheld moves faster than 6000 desktop pt/s snap instantaneously (0ms).
    public static let immediateSpeedThresholdPtPerSec: Double = 6000.0
    /// Distance reference (pt) for logarithmic preset timing: `(600 / rate) * log2(1 + distance / 600)`.
    public static let logCalibrationDistancePt: Double = 600.0
    public static let minPresetDurationSeconds: Double = 0.04
    public static let maxPresetDurationSeconds: Double = 1.5
    public static let minExplicitDurationSeconds: Double = 0.016
    public static let maxExplicitDurationSeconds: Double = 10.0

    /// Calibrated desktop points/sec rate for timed presets (`nil` for instant `.fast`).
    public var calibratedRatePtPerSec: Double? {
        switch self {
        case .fast: return nil
        case .balanced: return 1200.0
        case .deliberate: return 650.0
        }
    }

    public var menuTitle: String {
        switch self {
        case .fast: return "极速 Fast (瞬移)"
        case .balanced: return "均衡 Balanced (1200 pt/s)"
        case .deliberate: return "沉稳 Deliberate (650 pt/s)"
        }
    }

    public static func loadSaved(defaults: UserDefaults = .standard) -> CursorSpeedPreset {
        guard let raw = defaults.string(forKey: userDefaultsKey),
              let preset = CursorSpeedPreset(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else {
            return .fast
        }
        return preset
    }

    public func save(defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.userDefaultsKey)
    }
}

/// Pure timed interpolation plan computed for `DesktopActions.move(to:...)`.
public struct CursorMovementPlan: Equatable, Sendable {
    public let isImmediate: Bool
    public let durationSeconds: Double
    public let steps: Int
    public let stepDelayUs: UInt32

    public init(isImmediate: Bool, durationSeconds: Double, steps: Int, stepDelayUs: UInt32) {
        self.isImmediate = isImmediate
        self.durationSeconds = durationSeconds
        self.steps = steps
        self.stepDelayUs = stepDelayUs
    }

    /// Computes step count and timing cadence for a pointer move over `distance` desktop points.
    public static func plan(
        distance: Double,
        isDragging: Bool,
        explicitSpeedPtPerSec: Double?,
        preset: CursorSpeedPreset
    ) -> CursorMovementPlan {
        let safeDistance = max(0.0, distance.isFinite ? distance : 0.0)

        // 1. Explicit `SPEED` override (positive finite >= 1.0 pt/s)
        if let speed = explicitSpeedPtPerSec, speed.isFinite, speed >= 1.0 {
            if !isDragging && speed > CursorSpeedPreset.immediateSpeedThresholdPtPerSec {
                return CursorMovementPlan(isImmediate: true, durationSeconds: 0.0, steps: 1, stepDelayUs: 0)
            }
            if safeDistance < 0.5 {
                return CursorMovementPlan(isImmediate: true, durationSeconds: 0.0, steps: 1, stepDelayUs: 0)
            }
            let rawDuration = safeDistance / speed
            let duration = min(
                CursorSpeedPreset.maxExplicitDurationSeconds,
                max(CursorSpeedPreset.minExplicitDurationSeconds, rawDuration)
            )
            let steps = max(2, min(480, Int((duration * 60.0).rounded())))
            let stepDelayUs = UInt32(((duration / Double(steps)) * 1_000_000.0).rounded())
            return CursorMovementPlan(isImmediate: false, durationSeconds: duration, steps: steps, stepDelayUs: stepDelayUs)
        }

        // 2. Preset behavior when `SPEED` is omitted
        guard let rate = preset.calibratedRatePtPerSec else {
            // `.fast`: unheld moves snap in 0ms; held drags use crisp 8-step ~48ms interpolation for macOS reliability.
            if !isDragging {
                return CursorMovementPlan(isImmediate: true, durationSeconds: 0.0, steps: 1, stepDelayUs: 0)
            }
            let steps = DesktopActions.dragStepCount
            let delayUs = DesktopActions.dragStepDelayUs
            let duration = Double(steps) * Double(delayUs) / 1_000_000.0
            return CursorMovementPlan(isImmediate: false, durationSeconds: duration, steps: steps, stepDelayUs: delayUs)
        }

        if safeDistance < 0.5 {
            return CursorMovementPlan(isImmediate: true, durationSeconds: 0.0, steps: 1, stepDelayUs: 0)
        }

        let cal = CursorSpeedPreset.logCalibrationDistancePt
        let rawDuration = (cal / rate) * log2(1.0 + safeDistance / cal)
        let duration = min(
            CursorSpeedPreset.maxPresetDurationSeconds,
            max(CursorSpeedPreset.minPresetDurationSeconds, rawDuration)
        )
        let steps = max(2, min(480, Int((duration * 60.0).rounded())))
        let stepDelayUs = UInt32(((duration / Double(steps)) * 1_000_000.0).rounded())
        return CursorMovementPlan(isImmediate: false, durationSeconds: duration, steps: steps, stepDelayUs: stepDelayUs)
    }
}

/// Thread-safe native macOS multi-click sequence tracker so consecutive `click` commands for the same
/// button within `NSEvent.doubleClickInterval` and 4pt naturally emit `mouseEventClickState` 1 -> 2 -> 3.
public final class ClickStateTracker: @unchecked Sendable {
    public static let shared = ClickStateTracker()
    public static let maxDistancePt: CGFloat = 4.0
    public static let fallbackDoubleClickInterval: TimeInterval = 0.5

    private let lock = NSLock()
    private var lastButton: TrackedMouseButton?
    private var lastPoint: CGPoint?
    private var lastTime: CFAbsoluteTime?
    private var lastClickState: Int = 0

    public init() {}

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        lastButton = nil
        lastPoint = nil
        lastTime = nil
        lastClickState = 0
    }

    /// Resolves and records the next native `mouseEventClickState` (1, 2, or 3) for `button` at `point`.
    public func nextClickState(
        button: TrackedMouseButton,
        at point: CGPoint,
        now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent(),
        doubleClickInterval: TimeInterval? = nil
    ) -> Int {
        let interval: TimeInterval = {
            if let explicit = doubleClickInterval, explicit > 0 { return explicit }
            let sys = NSEvent.doubleClickInterval
            return sys > 0.05 ? sys : Self.fallbackDoubleClickInterval
        }()

        lock.lock()
        defer { lock.unlock() }

        let nextState: Int
        if let prevBtn = lastButton,
           let prevPt = lastPoint,
           let prevTime = lastTime,
           prevBtn == button,
           (now - prevTime) >= 0,
           (now - prevTime) <= interval,
           hypot(point.x - prevPt.x, point.y - prevPt.y) <= Self.maxDistancePt {
            nextState = lastClickState < 3 ? (lastClickState + 1) : 1
        } else {
            nextState = 1
        }

        lastButton = button
        lastPoint = point
        lastTime = now
        lastClickState = nextState
        return nextState
    }
}

/// Tokenized segment for `DesktopActions.typeLiteralText`, supporting `\n` (Return) and `\t` (Tab).
public enum TypeTextToken: Equatable, Sendable {
    case text(String)
    case returnKey
    case tabKey
}

/// Temporarily disables macOS global `NSAutomaticPeriodSubstitutionEnabled` (double-space -> `. `)
/// while posting synthetic Unicode text, restoring the exact original preference in `defer`.
public struct PeriodSubstitutionGuard: Sendable {
    public static let preferenceKey = "NSAutomaticPeriodSubstitutionEnabled"

    public let readEnabled: @Sendable () -> Bool?
    public let writeEnabled: @Sendable (Bool) -> Void

    public init(
        readEnabled: @escaping @Sendable () -> Bool?,
        writeEnabled: @escaping @Sendable (Bool) -> Void
    ) {
        self.readEnabled = readEnabled
        self.writeEnabled = writeEnabled
    }

    public static let live = PeriodSubstitutionGuard(
        readEnabled: {
            guard let raw = CFPreferencesCopyValue(
                preferenceKey as CFString,
                kCFPreferencesAnyApplication,
                kCFPreferencesCurrentUser,
                kCFPreferencesAnyHost
            ) else {
                return nil
            }
            if let num = raw as? NSNumber {
                return num.boolValue
            }
            return raw as? Bool
        },
        writeEnabled: { newValue in
            CFPreferencesSetValue(
                preferenceKey as CFString,
                newValue as CFBoolean,
                kCFPreferencesAnyApplication,
                kCFPreferencesCurrentUser,
                kCFPreferencesAnyHost
            )
            CFPreferencesSynchronize(
                kCFPreferencesAnyApplication,
                kCFPreferencesCurrentUser,
                kCFPreferencesAnyHost
            )
        }
    )

    public func withDisabled<T>(_ body: () -> T) -> T {
        let wasEnabled = (readEnabled() == true)
        if wasEnabled {
            writeEnabled(false)
        }
        defer {
            if wasEnabled {
                writeEnabled(true)
            }
        }
        return body()
    }
}

/// Lightweight plain-text snapshot of `NSPasteboard.general` used by clipboard helpers.
public struct PasteboardSnapshot: Sendable, Equatable {
    fileprivate let stringValue: String?

    public init(stringValue: String? = nil) {
        self.stringValue = stringValue
    }
}

/// Execution path planned by `DesktopActions.resolveOpenAppPath(runningPID:windows:)`.
public enum OpenAppExecutionPath: Equatable, Sendable {
    /// Target regular app is already running with an on-screen window (<3ms direct activation).
    case directActivate
    /// Target regular app is running but has no visible on-screen window (reopen via `/usr/bin/open -a`).
    case reopenViaOpenCommand
    /// Target app is not currently running (launch via `/usr/bin/open -a`).
    case launchNewProcess
}

/// Pure value representation of a running macOS application used for deterministic candidate filtering and testing.
public struct RunningAppCandidate: Equatable, Sendable {
    public let pid: pid_t
    public let localizedName: String
    public let bundleIdentifier: String
    public let bundleURL: URL?
    public let activationPolicy: NSApplication.ActivationPolicy
    public let isTerminated: Bool

    public init(
        pid: pid_t,
        localizedName: String,
        bundleIdentifier: String,
        bundleURL: URL? = nil,
        activationPolicy: NSApplication.ActivationPolicy,
        isTerminated: Bool = false
    ) {
        self.pid = pid
        self.localizedName = localizedName
        self.bundleIdentifier = bundleIdentifier
        self.bundleURL = bundleURL
        self.activationPolicy = activationPolicy
        self.isTerminated = isTerminated
    }

    public var bundleDisplayName: String {
        bundleURL?.deletingPathExtension().lastPathComponent ?? ""
    }
}

/// Native macOS desktop input executor via `CGEvent`, `NSPasteboard`, and `NSWorkspace`.
/// All `CGEvent` / `usleep` / `Process` work executes off the main thread on a dedicated serial queue;
/// `NSPasteboard.general` access is always safely dispatched onto the main thread with a main-thread
/// re-entrancy guard (never self-deadlocking via `DispatchQueue.main.sync`).
public enum DesktopActions {
    public static let maxLiteralTextUTF16Units: Int = 4096
    public static let shortTextNaturalTypingThreshold: Int = 40
    public static let unicodeChunkSize: Int = 20
    public static let dragStepCount: Int = 8
    public static let dragStepDelayUs: UInt32 = 6_000
    public static let transientPasteboardType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    public static let autoGeneratedPasteboardType = NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")

    private static let inputQueue = DispatchQueue(
        label: "com.copilot.skydive.desktop-input",
        qos: .userInteractive
    )

    /// Executes `work` synchronously on the main thread without deadlocking if already on the main thread.
    @discardableResult
    public static func runOnMainSync<T>(_ work: () -> T) -> T {
        if Thread.isMainThread {
            return work()
        }
        return DispatchQueue.main.sync(execute: work)
    }

    /// Runs a blocking desktop input closure on the dedicated serial background input queue.
    public static func performOffMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { cont in
            inputQueue.async {
                cont.resume(returning: work())
            }
        }
    }

    public static func currentCursor() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    public static func isSecureInputEnabled() -> Bool {
        IsSecureEventInputEnabled()
    }

    public static func restoreCursor(_ point: CGPoint) {
        CGWarpMouseCursorPosition(point)
        if let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            move.post(tap: .cghidEventTap)
        }
    }

    public static func restoreCursorAsync(_ point: CGPoint) async {
        await performOffMain {
            restoreCursor(point)
        }
    }

    /// Moves the cursor to `point` honoring `speedPtPerSec` (linear `distance/speed` override) and
    /// `preset` (`.fast` 0ms unheld / 8-step drag, `.balanced` 1200pt/s log curve, `.deliberate` 650pt/s log curve):
    /// - Posts `.mouseMoved` when unheld, or `.leftMouseDragged`/`.rightMouseDragged`/`.otherMouseDragged`
    ///   when a mouse button is held via `hold`, carrying active held modifier flags.
    /// - Invokes `onStep` on every interpolated waypoint so `AgentCursorPanel` glides smoothly in sync,
    ///   checking `InterruptGuard` on every step and atomically releasing held inputs if interrupted.
    @discardableResult
    public static func move(
        to point: CGPoint,
        from startOverride: CGPoint? = nil,
        speedPtPerSec: Double? = nil,
        preset: CursorSpeedPreset = .fast,
        guard: InterruptGuard? = nil,
        inputTracker: L2InputTracker = .shared,
        registry: HeldInputRegistry = .shared,
        postEvents: Bool = true,
        onStep: (@Sendable (CGPoint) -> Void)? = nil,
        eventObserver: ((_ eventType: CGEventType, _ point: CGPoint, _ flags: CGEventFlags) -> Void)? = nil
    ) -> Bool {
        if `guard`?.checkInterrupted() == true {
            _ = releaseAllHeldInputs(inputTracker: inputTracker, registry: registry, postEvents: postEvents)
            return false
        }

        let heldButton = registry.heldMouseButton()
        let heldModifiers = registry.activeModifierFlags()
        let isDragging = (heldButton != nil)
        let startPoint: CGPoint = {
            if let explicit = startOverride { return explicit }
            if isDragging, let recorded = registry.currentMousePosition() { return recorded }
            return postEvents ? currentCursor() : .zero
        }()
        let distance = hypot(Double(point.x - startPoint.x), Double(point.y - startPoint.y))
        let plan = CursorMovementPlan.plan(
            distance: distance,
            isDragging: isDragging,
            explicitSpeedPtPerSec: speedPtPerSec,
            preset: preset
        )

        let (eventType, cgBtn): (CGEventType, CGMouseButton) = {
            switch heldButton {
            case .left: return (.leftMouseDragged, .left)
            case .right: return (.rightMouseDragged, .right)
            case .middle: return (.otherMouseDragged, .center)
            case nil: return (.mouseMoved, .left)
            }
        }()

        if plan.isImmediate || plan.steps <= 1 {
            if postEvents {
                CGWarpMouseCursorPosition(point)
            }
            if let ev = CGEvent(mouseEventSource: nil, mouseType: eventType, mouseCursorPosition: point, mouseButton: cgBtn) {
                if !heldModifiers.isEmpty {
                    ev.flags = heldModifiers
                }
                eventObserver?(eventType, point, ev.flags)
                if postEvents {
                    ev.post(tap: .cghidEventTap)
                }
            }
            onStep?(point)
            if let btn = heldButton {
                registry.updateMousePosition(point)
                inputTracker.updateMousePosition(point, for: btn)
            }
            if postEvents {
                `guard`?.settle(at: point)
            }
            return true
        }

        let waypoints = dragWaypoints(from: startPoint, to: point, steps: plan.steps)
        for waypoint in waypoints {
            if `guard`?.checkInterrupted() == true {
                _ = releaseAllHeldInputs(inputTracker: inputTracker, registry: registry, postEvents: postEvents)
                return false
            }
            if postEvents {
                CGWarpMouseCursorPosition(waypoint)
            }
            if let ev = CGEvent(mouseEventSource: nil, mouseType: eventType, mouseCursorPosition: waypoint, mouseButton: cgBtn) {
                if !heldModifiers.isEmpty {
                    ev.flags = heldModifiers
                }
                eventObserver?(eventType, waypoint, ev.flags)
                if postEvents {
                    ev.post(tap: .cghidEventTap)
                }
            }
            onStep?(waypoint)
            if let btn = heldButton {
                registry.updateMousePosition(waypoint)
                inputTracker.updateMousePosition(waypoint, for: btn)
            }
            if postEvents {
                `guard`?.settle(at: waypoint)
                if plan.stepDelayUs > 0 {
                    usleep(plan.stepDelayUs)
                }
            }
        }
        return true
    }

    /// Pointer move off the main thread supporting speed presets, explicit linear speed,
    /// smooth dragging when a mouse button is held, and live cursor-overlay step updates.
    @discardableResult
    public static func moveAsync(
        to point: CGPoint,
        from startOverride: CGPoint? = nil,
        speedPtPerSec: Double? = nil,
        preset: CursorSpeedPreset = .fast,
        guard: InterruptGuard? = nil,
        onStep: (@Sendable (CGPoint) -> Void)? = nil
    ) async -> Bool {
        await performOffMain {
            move(
                to: point,
                from: startOverride,
                speedPtPerSec: speedPtPerSec,
                preset: preset,
                guard: `guard`,
                onStep: onStep
            )
        }
    }

    /// Computes effective `CGEventFlags` for a mouse click by unioning any explicit modifiers with
    /// modifiers currently held via `hold` (`HeldInputRegistry`), so orthogonal `hold opt` + `click`
    /// always carries `.maskAlternate` without clearing held inputs.
    public static func effectiveClickModifierFlags(
        explicitModifiers: [String] = [],
        registry: HeldInputRegistry = .shared
    ) -> CGEventFlags {
        modifierFlags(explicitModifiers).union(registry.activeModifierFlags())
    }

    @discardableResult
    public static func click(
        at point: CGPoint,
        button: String = "left",
        count: Int = 1,
        modifiers: [String] = [],
        pacing: ClickPacing = .fast,
        guard: InterruptGuard? = nil,
        inputTracker: L2InputTracker = .shared,
        registry: HeldInputRegistry = .shared,
        clickTracker: ClickStateTracker = .shared,
        now: CFAbsoluteTime? = nil,
        doubleClickInterval: TimeInterval? = nil,
        postEvents: Bool = true,
        eventObserver: ((_ clickState: Int, _ downFlags: CGEventFlags, _ upFlags: CGEventFlags) -> Void)? = nil
    ) -> Bool {
        if `guard`?.checkInterrupted() == true {
            inputTracker.releaseAllHeldInputsAtomically()
            return false
        }

        let heldFlags = registry.activeModifierFlags()
        let explicitFlags = modifierFlags(modifiers)
        let effectiveFlags = heldFlags.union(explicitFlags)
        // Only record/release transient modifiers; never clear modifiers actively held via `hold`.
        let transientFlags = explicitFlags.subtracting(heldFlags)

        let trackedBtn = TrackedMouseButton.from(name: button)
        let (downType, upType, cgBtn): (CGEventType, CGEventType, CGMouseButton) = {
            switch button.lowercased() {
            case "right":  return (.rightMouseDown, .rightMouseUp, .right)
            case "middle": return (.otherMouseDown, .otherMouseUp, .center)
            default:       return (.leftMouseDown, .leftMouseUp, .left)
            }
        }()

        if postEvents {
            let liveCursor = currentCursor()
            if hypot(liveCursor.x - point.x, liveCursor.y - point.y) > 1.0 {
                CGWarpMouseCursorPosition(point)
            }
            if pacing.preClickSettleUs > 0 {
                usleep(pacing.preClickSettleUs)
            }
        }

        let totalClicks = max(1, min(2, count))
        for clickIndex in 1...totalClicks {
            if `guard`?.checkInterrupted() == true {
                inputTracker.releaseAllHeldInputsAtomically()
                return false
            }
            let clickState: Int = {
                if totalClicks == 1 {
                    return clickTracker.nextClickState(
                        button: trackedBtn,
                        at: point,
                        now: now ?? CFAbsoluteTimeGetCurrent(),
                        doubleClickInterval: doubleClickInterval
                    )
                }
                return clickIndex
            }()
            if let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: point, mouseButton: cgBtn),
               let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: point, mouseButton: cgBtn) {
                down.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
                up.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
                if !effectiveFlags.isEmpty {
                    down.flags = effectiveFlags
                    up.flags = effectiveFlags
                }
                eventObserver?(clickState, down.flags, up.flags)

                // L2 commit point: once mouseDown/transient modifiers are posted, guarantee atomic release even on interruption
                inputTracker.beginL2Commit()
                if !transientFlags.isEmpty {
                    inputTracker.recordModifiersDown(transientFlags)
                }
                inputTracker.recordMouseDown(trackedBtn, at: point)
                if postEvents {
                    down.post(tap: .cghidEventTap)
                    if pacing.mouseDownHoldUs > 0 {
                        usleep(pacing.mouseDownHoldUs)
                    }
                    up.post(tap: .cghidEventTap)
                }
                inputTracker.recordMouseUp(trackedBtn)
                if !transientFlags.isEmpty {
                    inputTracker.recordModifiersUp(transientFlags)
                }
                inputTracker.endL2Commit()
                if postEvents {
                    if clickIndex < totalClicks {
                        if pacing.interClickDelayUs > 0 {
                            usleep(pacing.interClickDelayUs)
                        }
                    } else if pacing.postClickSettleUs > 0 {
                        usleep(pacing.postClickSettleUs)
                    }
                }
            }
        }
        if postEvents {
            `guard`?.settle(at: point)
        }
        return true
    }

    @discardableResult
    public static func clickAsync(
        at point: CGPoint,
        button: String = "left",
        count: Int = 1,
        modifiers: [String] = [],
        pacing: ClickPacing = .fast,
        guard: InterruptGuard? = nil
    ) async -> Bool {
        await performOffMain {
            click(at: point, button: button, count: count, modifiers: modifiers, pacing: pacing, guard: `guard`)
        }
    }

    /// Interpolated linear waypoints used by `move(to:)` while a mouse button is held (8 steps by default).
    public static func dragWaypoints(
        from start: CGPoint,
        to end: CGPoint,
        steps: Int = DesktopActions.dragStepCount
    ) -> [CGPoint] {
        let count = max(1, steps)
        return (1...count).map { i in
            let t = CGFloat(i) / CGFloat(count)
            return CGPoint(
                x: start.x + (end.x - start.x) * t,
                y: start.y + (end.y - start.y) * t
            )
        }
    }

    public static func scroll(at point: CGPoint?, dx: Int, dy: Int, guard: InterruptGuard? = nil) {
        if `guard`?.checkInterrupted() == true { return }
        if let point {
            move(to: point, guard: `guard`)
            usleep(20_000)
        }
        if `guard`?.checkInterrupted() == true { return }
        // Negative dy scrolls up (wheel delta positive); positive dy scrolls down (wheel delta negative)
        let wheelY = Int32(-dy)
        let wheelX = Int32(-dx)
        if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: wheelY, wheel2: wheelX, wheel3: 0) {
            ev.post(tap: .cghidEventTap)
        }
    }

    public static func scrollAsync(at point: CGPoint?, dx: Int, dy: Int, guard: InterruptGuard? = nil) async {
        await performOffMain {
            scroll(at: point, dx: dx, dy: dy, guard: `guard`)
        }
    }

    /// Splits a string into UTF-16 `UniChar` chunks suitable for `CGEvent.keyboardSetUnicodeString`,
    /// never splitting a surrogate pair across chunk boundaries.
    public static func chunkUTF16(_ text: String, maxUnitsPerChunk: Int = unicodeChunkSize) -> [[UniChar]] {
        let units = Array(text.utf16)
        guard !units.isEmpty else { return [] }
        let limit = max(2, maxUnitsPerChunk)
        var chunks: [[UniChar]] = []
        var idx = 0
        while idx < units.count {
            var end = min(units.count, idx + limit)
            if end < units.count && (0xD800...0xDBFF).contains(units[end - 1]) {
                end -= 1
            }
            if end <= idx {
                end = min(units.count, idx + 1)
            }
            chunks.append(Array(units[idx..<end]))
            idx = end
        }
        return chunks
    }

    /// Splits arbitrary Unicode text into literal segments, `\n` Return keystrokes, and `\t` Tab keystrokes.
    public static func tokenizeTypeText(_ text: String) -> [TypeTextToken] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var tokens: [TypeTextToken] = []
        var buffer = ""

        func flushBuffer() {
            if !buffer.isEmpty {
                tokens.append(.text(buffer))
                buffer = ""
            }
        }

        for ch in normalized {
            switch ch {
            case "\n":
                flushBuffer()
                tokens.append(.returnKey)
            case "\t":
                flushBuffer()
                tokens.append(.tabKey)
            default:
                buffer.append(ch)
            }
        }
        flushBuffer()
        return tokens
    }

    /// Captures the current plain-text string from `pasteboard` (default `.general`) safely on the main thread.
    public static func snapshotPasteboard(pasteboard: NSPasteboard = .general) -> PasteboardSnapshot {
        PasteboardSnapshot(stringValue: readClipboardString(pasteboard: pasteboard))
    }

    /// Reads the current plain-text string from `pasteboard` (default `.general`) safely on the main thread.
    public static func readClipboardString(pasteboard: NSPasteboard = .general) -> String? {
        runOnMainSync {
            pasteboard.string(forType: .string)
        }
    }

    private static func writeClipboardStringOnMain(
        _ str: String,
        markTransient: Bool,
        pasteboard: NSPasteboard
    ) -> Int {
        pasteboard.clearContents()
        if markTransient {
            let item = NSPasteboardItem()
            item.setString(str, forType: .string)
            item.setData(Data(), forType: Self.transientPasteboardType)
            item.setData(Data(), forType: Self.autoGeneratedPasteboardType)
            pasteboard.writeObjects([item])
        } else {
            pasteboard.setString(str, forType: .string)
        }
        return pasteboard.changeCount
    }

    private static func restoreClipboardSnapshotOnMain(
        _ snapshot: PasteboardSnapshot,
        ifChangeCountEquals expectedChangeCount: Int,
        pasteboard: NSPasteboard
    ) {
        guard pasteboard.changeCount == expectedChangeCount else { return }
        pasteboard.clearContents()
        if let str = snapshot.stringValue {
            pasteboard.setString(str, forType: .string)
        }
    }

    /// Atomically reads the prior plain-text string and writes `str` in a single main-thread hop.
    public static func swapClipboardString(
        _ str: String,
        markTransient: Bool = false,
        pasteboard: NSPasteboard = .general
    ) -> (previous: PasteboardSnapshot, changeCount: Int) {
        runOnMainSync {
            let previous = PasteboardSnapshot(stringValue: pasteboard.string(forType: .string))
            let count = writeClipboardStringOnMain(str, markTransient: markTransient, pasteboard: pasteboard)
            return (previous, count)
        }
    }

    /// Writes `str` to `pasteboard` (default `.general`) safely on the main thread and returns the resulting `changeCount`.
    /// When `markTransient` is `true`, tags the item with `org.nspasteboard.TransientType` and
    /// `org.nspasteboard.AutoGeneratedType` so clipboard history managers ignore it.
    @discardableResult
    public static func setClipboardString(
        _ str: String,
        markTransient: Bool = false,
        pasteboard: NSPasteboard = .general
    ) -> Int {
        runOnMainSync {
            writeClipboardStringOnMain(str, markTransient: markTransient, pasteboard: pasteboard)
        }
    }

    /// Restores a previously captured lightweight `PasteboardSnapshot` on `pasteboard` (default `.general`)
    /// if nobody else modified it since `expectedChangeCount`.
    public static func restorePasteboard(
        _ snapshot: PasteboardSnapshot,
        ifChangeCountEquals expectedChangeCount: Int,
        pasteboard: NSPasteboard = .general
    ) {
        runOnMainSync {
            restoreClipboardSnapshotOnMain(snapshot, ifChangeCountEquals: expectedChangeCount, pasteboard: pasteboard)
        }
    }

    /// Temporarily places `str` on `pasteboard` (default `.general`), invokes `operation()`, and restores the prior clipboard string.
    /// Combines save + write into a single main-thread hop; safe from both `@MainActor` and background threads.
    public static func withTemporaryClipboardString(
        _ str: String,
        markTransient: Bool = false,
        pasteboard: NSPasteboard = .general,
        operation: () -> Void
    ) {
        let (saved, writtenChangeCount) = swapClipboardString(str, markTransient: markTransient, pasteboard: pasteboard)
        operation()
        restorePasteboard(saved, ifChangeCountEquals: writtenChangeCount, pasteboard: pasteboard)
    }

    private static func postUnicodeChunk(
        _ units: [UniChar],
        interChunkDelayUs: UInt32,
        inputTracker: L2InputTracker,
        postEvents: Bool
    ) {
        guard !units.isEmpty else { return }
        if postEvents,
           let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
           let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
            down.flags = []
            up.flags = []
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            inputTracker.beginL2Commit()
            down.post(tap: .cghidEventTap)
            usleep(4_000)
            up.post(tap: .cghidEventTap)
            inputTracker.endL2Commit()
            if interChunkDelayUs > 0 {
                usleep(interChunkDelayUs)
            }
        }
    }

    private static func postBareVirtualKey(
        keyCode: CGKeyCode,
        inputTracker: L2InputTracker,
        postEvents: Bool
    ) {
        guard postEvents else { return }
        let source = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) {
            down.flags = []
            up.flags = []
            inputTracker.beginL2Commit()
            inputTracker.recordKeyDown(keyCode)
            down.post(tap: .cghidEventTap)
            usleep(12_000)
            up.post(tap: .cghidEventTap)
            inputTracker.recordKeyUp(keyCode)
            inputTracker.endL2Commit()
            usleep(16_000)
        }
    }

    /// 1:1 original ChatGPT Skydive `text <literal>` executor:
    /// - Zero `NSPasteboard` mutation (never touches user's clipboard!).
    /// - Rejects text exceeding `maxLiteralTextUTF16Units` (4096) with `"Oversized text command."`.
    /// - Wraps injection in `PeriodSubstitutionGuard` so double-spaces are never rewritten into `. `.
    /// - Streams UTF-16 chunks directly via `CGEventKeyboardSetUnicodeString` with clean `flags = []`
    ///   (natural 1–2 char cadence for short text <= 40 UTF-16 units; smooth 20-unit chunks for longer text;
    ///   `\n` -> Return keyCode 36, `\t` -> Tab keyCode 48).
    @discardableResult
    public static func typeLiteralText(
        _ text: String,
        guard: InterruptGuard? = nil,
        inputTracker: L2InputTracker = .shared,
        periodGuard: PeriodSubstitutionGuard = .live,
        postEvents: Bool = true,
        eventObserver: ((_ token: TypeTextToken, _ chunks: [[UniChar]]) -> Void)? = nil
    ) -> (ok: Bool, error: String?) {
        let totalUTF16 = text.utf16.count
        guard totalUTF16 <= maxLiteralTextUTF16Units else {
            return (false, "Oversized text command.")
        }
        guard !text.isEmpty else { return (true, nil) }
        if `guard`?.checkInterrupted() == true {
            inputTracker.releaseAllHeldInputsAtomically()
            return (false, `guard`?.interruptReason ?? "用户打断操作")
        }

        let isShortNatural = totalUTF16 <= shortTextNaturalTypingThreshold
        let chunkLimit = isShortNatural ? 2 : unicodeChunkSize
        let chunkDelayUs: UInt32 = isShortNatural ? 8_000 : 6_000
        let tokens = tokenizeTypeText(text)

        return periodGuard.withDisabled {
            for token in tokens {
                if `guard`?.checkInterrupted() == true {
                    inputTracker.releaseAllHeldInputsAtomically()
                    return (false, `guard`?.interruptReason ?? "用户打断操作")
                }
                switch token {
                case .text(let seg):
                    let chunks = chunkUTF16(seg, maxUnitsPerChunk: chunkLimit)
                    eventObserver?(token, chunks)
                    for chunk in chunks {
                        if `guard`?.checkInterrupted() == true {
                            inputTracker.releaseAllHeldInputsAtomically()
                            return (false, `guard`?.interruptReason ?? "用户打断操作")
                        }
                        postUnicodeChunk(
                            chunk,
                            interChunkDelayUs: chunkDelayUs,
                            inputTracker: inputTracker,
                            postEvents: postEvents
                        )
                    }
                case .returnKey:
                    eventObserver?(token, [])
                    postBareVirtualKey(keyCode: 36, inputTracker: inputTracker, postEvents: postEvents)
                case .tabKey:
                    eventObserver?(token, [])
                    postBareVirtualKey(keyCode: 48, inputTracker: inputTracker, postEvents: postEvents)
                }
            }
            return (true, nil)
        }
    }

    /// Non-blocking async literal text entry on `inputQueue`, keeping `@MainActor` free.
    @discardableResult
    public static func typeLiteralTextAsync(
        _ text: String,
        guard: InterruptGuard? = nil
    ) async -> (ok: Bool, error: String?) {
        await performOffMain {
            typeLiteralText(text, guard: `guard`)
        }
    }

    /// Checks whether `chord` attempts to tap a key/modifier that is currently held in `registry`.
    /// Returns a clear user/model-facing error message when re-entry must be blocked, or `nil` if safe.
    public static func validatePressKeysAgainstHeldInputs(
        _ chord: String,
        registry: HeldInputRegistry = .shared
    ) -> String? {
        let trimmed = chord.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.contains("+"), let target = parseHoldTarget(trimmed) {
            switch target {
            case .key(let keyCode, _), .modifier(let keyCode, _, _):
                if registry.contains(target) || registry.isKeyCodeHeld(keyCode) {
                    return "\(trimmed) is already held. Use release before tapping it."
                }
            case .mouseButton:
                break
            }
        }
        let parsed = parseChord(trimmed)
        if let keyCode = parsed.keyCode, registry.isKeyCodeHeld(keyCode) {
            return "\(trimmed) is already held. Use release before tapping it."
        }
        return nil
    }

    @discardableResult
    public static func pressKeys(
        _ chord: String,
        repeatCount: Int = 1,
        guard: InterruptGuard? = nil,
        inputTracker: L2InputTracker = .shared,
        registry: HeldInputRegistry = .shared,
        postEvents: Bool = true
    ) -> Bool {
        if validatePressKeysAgainstHeldInputs(chord, registry: registry) != nil {
            return false
        }
        let parsed = parseChord(chord)
        guard let keyCode = parsed.keyCode else { return true }
        let heldFlags = registry.activeModifierFlags()
        let effectiveFlags = parsed.flags.union(heldFlags)
        let transientFlags = parsed.flags.subtracting(heldFlags)
        let reps = max(1, min(20, repeatCount))
        let source = CGEventSource(stateID: .hidSystemState)
        for _ in 0..<reps {
            if `guard`?.checkInterrupted() == true {
                inputTracker.releaseAllHeldInputsAtomically()
                return false
            }
            if let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
               let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) {
                down.flags = effectiveFlags
                up.flags = effectiveFlags
                inputTracker.beginL2Commit()
                if !transientFlags.isEmpty {
                    inputTracker.recordModifiersDown(transientFlags)
                }
                inputTracker.recordKeyDown(keyCode)
                if postEvents {
                    down.post(tap: .cghidEventTap)
                    usleep(18_000)
                    up.post(tap: .cghidEventTap)
                }
                inputTracker.recordKeyUp(keyCode)
                if !transientFlags.isEmpty {
                    inputTracker.recordModifiersUp(transientFlags)
                }
                inputTracker.endL2Commit()
                if postEvents {
                    usleep(28_000)
                }
            }
        }
        return true
    }

    @discardableResult
    public static func pressKeysAsync(_ chord: String, repeatCount: Int = 1, guard: InterruptGuard? = nil) async -> Bool {
        await performOffMain {
            pressKeys(chord, repeatCount: repeatCount, guard: `guard`)
        }
    }

    /// Pure candidate selection for `openApp`: strictly restricts matches to non-terminated
    /// `.regular` GUI applications (never `.accessory` / `.prohibited` WebView, Widget, or Helper processes),
    /// prioritizing exact `bundleIdentifier` / `localizedName` / bundle-name matches ahead of fuzzy matches.
    public static func selectRunningAppCandidate(
        named query: String,
        from candidates: [RunningAppCandidate]
    ) -> RunningAppCandidate? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }

        let regular = candidates.filter { !$0.isTerminated && $0.activationPolicy == .regular }
        guard !regular.isEmpty else { return nil }

        // 1. Exact bundleIdentifier match
        if let exactBundle = regular.first(where: {
            !$0.bundleIdentifier.isEmpty && $0.bundleIdentifier.caseInsensitiveCompare(needle) == .orderedSame
        }) {
            return exactBundle
        }
        // 2. Exact localizedName match
        if let exactName = regular.first(where: {
            !$0.localizedName.isEmpty && $0.localizedName.caseInsensitiveCompare(needle) == .orderedSame
        }) {
            return exactName
        }
        // 3. Exact bundle filename match (e.g. "Calendar" -> /System/Applications/Calendar.app even on Chinese locale)
        if let exactBundleName = regular.first(where: {
            let bn = $0.bundleDisplayName
            return !bn.isEmpty && bn.caseInsensitiveCompare(needle) == .orderedSame
        }) {
            return exactBundleName
        }
        // 4. LocalizedName prefix match (shortest name wins to prefer primary app over longer variants)
        let prefixMatches = regular.filter {
            !$0.localizedName.isEmpty && $0.localizedName.lowercased().hasPrefix(needle.lowercased())
        }
        if let bestPrefix = prefixMatches.min(by: { $0.localizedName.count < $1.localizedName.count }) {
            return bestPrefix
        }
        // 5. Fuzzy contains on localizedName -> bundleDisplayName -> bundleIdentifier
        let nameContains = regular.filter {
            $0.localizedName.localizedCaseInsensitiveContains(needle)
        }
        if let bestName = nameContains.min(by: { $0.localizedName.count < $1.localizedName.count }) {
            return bestName
        }
        let bundleNameContains = regular.filter {
            !$0.bundleDisplayName.isEmpty && $0.bundleDisplayName.localizedCaseInsensitiveContains(needle)
        }
        if let bestBundleName = bundleNameContains.min(by: { $0.bundleDisplayName.count < $1.bundleDisplayName.count }) {
            return bestBundleName
        }
        let bundleIDContains = regular.filter {
            !$0.bundleIdentifier.isEmpty && $0.bundleIdentifier.localizedCaseInsensitiveContains(needle)
        }
        if let bestBundleID = bundleIDContains.min(by: { $0.bundleIdentifier.count < $1.bundleIdentifier.count }) {
            return bestBundleID
        }
        return nil
    }

    /// Known macOS web browsers detected for Fail-Open `open_app` web-app fallback.
    public static let knownBrowserBundleIDs: Set<String> = [
        "com.google.chrome",
        "com.google.chrome.canary",
        "com.microsoft.edgemac",
        "com.microsoft.edgemac.beta",
        "com.microsoft.edgemac.dev",
        "com.apple.safari",
        "com.apple.safaritechnologypreview",
        "company.thebrowser.browser",
        "company.thebrowser.dia",
        "com.brave.browser",
        "org.mozilla.firefox",
        "com.kagi.kagimacos",
        "com.vivaldi.vivaldi",
        "com.operasoftware.opera"
    ]

    public static let knownBrowserNames: Set<String> = [
        "google chrome", "microsoft edge", "safari", "arc", "dia",
        "brave browser", "firefox", "orion", "vivaldi", "opera"
    ]

    /// Pure filter returning localized display names of currently running regular web browsers.
    public static func runningBrowsers(from candidates: [RunningAppCandidate]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for candidate in candidates {
            guard !candidate.isTerminated, candidate.activationPolicy == .regular else { continue }
            let bid = candidate.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let name = candidate.localizedName.trimmingCharacters(in: .whitespacesAndNewlines)
            let bundleName = candidate.bundleDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let isBrowser = (!bid.isEmpty && knownBrowserBundleIDs.contains(bid))
                || knownBrowserNames.contains(name.lowercased())
                || knownBrowserNames.contains(bundleName.lowercased())
            guard isBrowser else { continue }
            let display = !name.isEmpty ? name : bundleName
            guard !display.isEmpty else { continue }
            let key = display.lowercased()
            if seen.insert(key).inserted {
                result.append(display)
            }
        }
        return result
    }

    /// Queries currently running regular macOS web browsers for Fail-Open `open_app` fallback.
    public static func runningBrowsers() -> [String] {
        let candidates = NSWorkspace.shared.runningApplications.map {
            RunningAppCandidate(
                pid: $0.processIdentifier,
                localizedName: $0.localizedName ?? "",
                bundleIdentifier: $0.bundleIdentifier ?? "",
                bundleURL: $0.bundleURL,
                activationPolicy: $0.activationPolicy,
                isTerminated: $0.isTerminated
            )
        }
        return runningBrowsers(from: candidates)
    }

    /// Structured Fail-Open payload returned when `open_app` targets an app not installed locally.
    public static func failOpenNotInstalledPayload(
        appName: String,
        runningBrowsers: [String]
    ) -> [String: Any] {
        let browserNote = runningBrowsers.isEmpty
            ? "open a browser web app"
            : "check open tabs in \(runningBrowsers.joined(separator: ", ")) or open web app"
        return [
            "ok": false,
            "installed": false,
            "app": appName,
            "requested_app": appName,
            "running_browsers": runningBrowsers,
            "hint": "App not installed locally; \(browserNote)"
        ]
    }

    /// Finds the best matching currently running `.regular` `NSRunningApplication` for `query`.
    public static func findRunningRegularApp(named query: String) -> NSRunningApplication? {
        let running = NSWorkspace.shared.runningApplications
        let candidates = running.map {
            RunningAppCandidate(
                pid: $0.processIdentifier,
                localizedName: $0.localizedName ?? "",
                bundleIdentifier: $0.bundleIdentifier ?? "",
                bundleURL: $0.bundleURL,
                activationPolicy: $0.activationPolicy,
                isTerminated: $0.isTerminated
            )
        }
        guard let selected = selectRunningAppCandidate(named: query, from: candidates) else {
            return nil
        }
        return running.first(where: { $0.processIdentifier == selected.pid && !$0.isTerminated })
    }

    @discardableResult
    private static func launchViaOpenCommand(target: String) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-a", target]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    /// Returns `true` when `pid` has at least one visible on-screen layer-0 window in `windows`.
    public static func hasVisibleWindow(forPID pid: pid_t, in windows: [WindowEntry]) -> Bool {
        guard pid > 0 else { return false }
        return windows.contains { $0.pid == pid }
    }

    /// Pure planner deciding whether `openApp` can take the <3ms direct activation fast path
    /// (already running regular app with a visible on-screen window) or must invoke `/usr/bin/open`
    /// (running with no visible window, or not yet running).
    public static func resolveOpenAppPath(
        runningPID: pid_t?,
        windows: [WindowEntry]
    ) -> OpenAppExecutionPath {
        guard let pid = runningPID, pid > 0 else {
            return .launchNewProcess
        }
        return hasVisibleWindow(forPID: pid, in: windows)
            ? .directActivate
            : .reopenViaOpenCommand
    }

    public static func openApp(named name: String) -> Result<String, NSError> {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(NSError(domain: "CopilotSkydive.Actions", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "应用名称为空"
            ]))
        }

        let bundleURLFromID = NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed)

        // Match already-running `.regular` app only (never helper/WebView/Widget background processes).
        let running: NSRunningApplication? = findRunningRegularApp(named: trimmed) ?? {
            guard let url = bundleURLFromID else { return nil }
            return NSWorkspace.shared.runningApplications.first { app in
                !app.isTerminated
                    && app.activationPolicy == .regular
                    && (app.bundleURL?.standardizedFileURL == url.standardizedFileURL
                        || (app.bundleIdentifier?.caseInsensitiveCompare(trimmed) == .orderedSame))
            }
        }()

        if let running {
            let executionPath = resolveOpenAppPath(
                runningPID: running.processIdentifier,
                windows: listWindows()
            )
            if executionPath == .reopenViaOpenCommand {
                let reopenTarget = running.bundleURL?.path ?? running.localizedName ?? trimmed
                // App is running with no visible on-screen window: trigger macOS reopen (`rapp`) via `/usr/bin/open -a`.
                let reopened = launchViaOpenCommand(target: reopenTarget)
                if !reopened, let url = running.bundleURL ?? bundleURLFromID {
                    let cfg = NSWorkspace.OpenConfiguration()
                    cfg.activates = true
                    NSWorkspace.shared.openApplication(at: url, configuration: cfg)
                }
            }
            running.unhide()
            runOnMainSync { NSApp?.yieldActivation(to: running) }
            running.activate(options: [.activateAllWindows])
            return .success("Activated \(running.localizedName ?? trimmed)")
        }

        // Not currently running as a regular app: launch by resolved bundle URL or app name.
        if let url = bundleURLFromID {
            if launchViaOpenCommand(target: url.path) {
                return .success("Opened \(trimmed)")
            }
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: cfg)
            return .success("Opened \(trimmed)")
        }

        if launchViaOpenCommand(target: trimmed) {
            return .success("Launched \(trimmed)")
        }
        return .failure(NSError(domain: "CopilotSkydive.Actions", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "无法打开应用：\(trimmed)"
        ]))
    }

    public static func openAppAsync(named name: String) async -> Result<String, NSError> {
        await performOffMain {
            openApp(named: name)
        }
    }

    /// Returns the frontmost external (non-CopilotSkydive) application using pure `NSWorkspace` tracking.
    public static func frontmostApp() -> (name: String, bundleID: String, pid: pid_t) {
        let app = ExternalAppTracker.shared.resolveLiveTargetApp()
        return (app.name, app.bundleID, app.pid)
    }

    /// Lists visible on-screen layer-0 windows using pure `CGWindowListCopyWindowInfo` (zero cross-process AX IPC).
    public static func listWindows() -> [WindowEntry] {
        guard let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let frontPID = frontmostApp().pid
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

    /// Resolves the topmost on-screen layer-0 window frame for `pid` via pure `CGWindowListCopyWindowInfo`.
    public static func activeWindowFrame(pid: pid_t) -> CGRect? {
        guard pid > 0, !ExternalAppTracker.shared.isSelfApp(pid: pid) else { return nil }
        return listWindows().first(where: { $0.pid == pid })?.frame
    }

    /// Activates a running regular macOS application using `NSRunningApplication.activate()` + `CGWindowListCopyWindowInfo`
    /// window lookup (zero cross-process AX IPC).
    public static func focusWindow(
        appName: String,
        titleContains: String? = nil,
        windowIndex: Int? = nil
    ) -> Result<(app: String, title: String, pid: pid_t), NSError> {
        let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(NSError(domain: "CopilotSkydive.Actions", code: -3, userInfo: [
                NSLocalizedDescriptionKey: "请指定要聚焦的应用名称"
            ]))
        }
        guard let running = findRunningRegularApp(named: trimmed) else {
            return .failure(NSError(domain: "CopilotSkydive.Actions", code: -4, userInfo: [
                NSLocalizedDescriptionKey: "未找到正在运行的应用：\(trimmed)"
            ]))
        }
        running.unhide()
        runOnMainSync { NSApp?.yieldActivation(to: running) }
        running.activate(options: [.activateAllWindows])

        let appWindows = listWindows().filter { $0.pid == running.processIdentifier }
        let matchedTitle: String = {
            if let needle = titleContains?.trimmingCharacters(in: .whitespacesAndNewlines), !needle.isEmpty,
               let match = appWindows.first(where: { $0.title.localizedCaseInsensitiveContains(needle) }) {
                return match.title
            }
            if let idx = windowIndex, idx >= 0, idx < appWindows.count {
                return appWindows[idx].title
            }
            return appWindows.first?.title ?? ""
        }()
        let resolvedApp = running.localizedName ?? trimmed
        return .success((app: resolvedApp, title: matchedTitle, pid: running.processIdentifier))
    }

    public static func focusWindowAsync(
        appName: String,
        titleContains: String? = nil,
        windowIndex: Int? = nil
    ) async -> Result<(app: String, title: String, pid: pid_t), NSError> {
        await performOffMain {
            focusWindow(appName: appName, titleContains: titleContains, windowIndex: windowIndex)
        }
    }

    public static func openURL(_ raw: String) -> Result<String, NSError> {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return .failure(NSError(domain: "CopilotSkydive.Actions", code: -2, userInfo: [
                NSLocalizedDescriptionKey: "仅允许打开 http/https URL"
            ]))
        }
        NSWorkspace.shared.open(url)
        return .success("Opened \(raw)")
    }

    // MARK: - macOS Symbolic System Shortcuts

    public struct SymbolicHotKeyBinding: Equatable, Sendable {
        public let enabled: Bool
        public let keyCode: CGKeyCode
        public let flags: CGEventFlags
        public let source: String

        public init(enabled: Bool, keyCode: CGKeyCode, flags: CGEventFlags, source: String = "plist") {
            self.enabled = enabled
            self.keyCode = keyCode
            self.flags = flags
            self.source = source
        }
    }

    /// Semantic macOS system shortcuts backed by `com.apple.symbolichotkeys` (and clean fallbacks such as
    /// hiding non-Finder regular apps when Show Desktop hotkey 36 is disabled).
    public enum SymbolicShortcut: String, CaseIterable, Equatable, Sendable {
        case showDesktop = "show_desktop"
        case missionControl = "mission_control"
        case applicationWindows = "application_windows"
        case spaceLeft = "space_left"
        case spaceRight = "space_right"
        case spotlight = "spotlight"
        case toggleDockAutohide = "toggle_dock_autohide"
        case screenshotRegionToClipboard = "screenshot_region_to_clipboard"

        public var hotKeyID: Int {
            switch self {
            case .showDesktop: return 36
            case .missionControl: return 32
            case .applicationWindows: return 33
            case .spaceLeft: return 79
            case .spaceRight: return 81
            case .spotlight: return 64
            case .toggleDockAutohide: return 52
            case .screenshotRegionToClipboard: return 31
            }
        }

        public var defaultKeyCode: CGKeyCode {
            switch self {
            case .showDesktop: return 103                 // F11
            case .missionControl: return 126              // Up Arrow
            case .applicationWindows: return 125          // Down Arrow
            case .spaceLeft: return 123                   // Left Arrow
            case .spaceRight: return 124                  // Right Arrow
            case .spotlight: return 49                    // Space
            case .toggleDockAutohide: return 2            // D
            case .screenshotRegionToClipboard: return 21  // 4
            }
        }

        public var defaultFlags: CGEventFlags {
            switch self {
            case .showDesktop: return [.maskSecondaryFn]
            case .missionControl: return [.maskControl]
            case .applicationWindows: return [.maskControl]
            case .spaceLeft: return [.maskControl]
            case .spaceRight: return [.maskControl]
            case .spotlight: return [.maskCommand]
            case .toggleDockAutohide: return [.maskCommand, .maskAlternate]
            case .screenshotRegionToClipboard: return [.maskCommand, .maskControl, .maskShift]
            }
        }

        public static func parse(_ raw: String) -> SymbolicShortcut? {
            let normalized = raw
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: "-", with: "_")
                .replacingOccurrences(of: " ", with: "_")
            switch normalized {
            case "show_desktop", "showdesktop", "desktop", "hide_all_windows":
                return .showDesktop
            case "mission_control", "missioncontrol", "expose":
                return .missionControl
            case "application_windows", "applicationwindows", "app_windows", "app_expose":
                return .applicationWindows
            case "space_left", "spaceleft", "prev_space", "previous_space", "desktop_left":
                return .spaceLeft
            case "space_right", "spaceright", "next_space", "desktop_right":
                return .spaceRight
            case "spotlight", "spotlight_search":
                return .spotlight
            case "toggle_dock_autohide", "dock_autohide", "toggle_dock":
                return .toggleDockAutohide
            case "screenshot_region_to_clipboard", "screenshot_clipboard", "capture_region_clipboard":
                return .screenshotRegionToClipboard
            default:
                return nil
            }
        }

        /// Resolves the active keyCode & modifier flags for `shortcut` from a `com.apple.symbolichotkeys`
        /// `AppleSymbolicHotKeys` dictionary, falling back cleanly to macOS defaults when unspecified.
        public static func resolveBinding(
            for shortcut: SymbolicShortcut,
            plistHotKeys: [String: Any]?
        ) -> SymbolicHotKeyBinding {
            guard let entry = plistHotKeys?[String(shortcut.hotKeyID)] as? [String: Any] else {
                return SymbolicHotKeyBinding(
                    enabled: true,
                    keyCode: shortcut.defaultKeyCode,
                    flags: shortcut.defaultFlags,
                    source: "default"
                )
            }

            let enabled: Bool = {
                if let b = entry["enabled"] as? Bool { return b }
                if let n = entry["enabled"] as? NSNumber { return n.boolValue }
                return true
            }()

            if let valueDict = entry["value"] as? [String: Any],
               let params = valueDict["parameters"] as? [Any],
               params.count >= 3,
               let rawKeyCode = (params[1] as? NSNumber)?.intValue,
               let rawModifiers = (params[2] as? NSNumber)?.uint64Value,
               rawKeyCode >= 0 && rawKeyCode < 0xFFFF {
                let modifierMask: UInt64 =
                    CGEventFlags.maskShift.rawValue
                    | CGEventFlags.maskControl.rawValue
                    | CGEventFlags.maskAlternate.rawValue
                    | CGEventFlags.maskCommand.rawValue
                    | CGEventFlags.maskSecondaryFn.rawValue
                let flags = CGEventFlags(rawValue: rawModifiers & modifierMask)
                return SymbolicHotKeyBinding(
                    enabled: enabled,
                    keyCode: CGKeyCode(rawKeyCode),
                    flags: flags,
                    source: "plist"
                )
            }

            return SymbolicHotKeyBinding(
                enabled: enabled,
                keyCode: shortcut.defaultKeyCode,
                flags: shortcut.defaultFlags,
                source: "default"
            )
        }
    }

    /// Reads `AppleSymbolicHotKeys` from `com.apple.symbolichotkeys` user defaults.
    public static func readSymbolicHotKeysDictionary() -> [String: Any]? {
        if let dict = UserDefaults(suiteName: "com.apple.symbolichotkeys")?.dictionary(forKey: "AppleSymbolicHotKeys") {
            return dict
        }
        return CFPreferencesCopyAppValue(
            "AppleSymbolicHotKeys" as CFString,
            "com.apple.symbolichotkeys" as CFString
        ) as? [String: Any]
    }

    /// Pure filter selecting regular running applications to hide for `show_desktop` fallback:
    /// excludes Copilot Skydive itself, Finder (`com.apple.finder`, never spawns a new Finder window),
    /// terminated processes, and non-regular (`.accessory`/`.prohibited`) background helpers.
    public static func selectAppsToHideForShowDesktop(
        from candidates: [RunningAppCandidate],
        selfTracker: ExternalAppTracker = .shared
    ) -> [RunningAppCandidate] {
        candidates.filter { candidate in
            guard !candidate.isTerminated, candidate.activationPolicy == .regular else { return false }
            if selfTracker.isSelfApp(
                pid: candidate.pid,
                bundleID: candidate.bundleIdentifier,
                name: candidate.localizedName
            ) {
                return false
            }
            if candidate.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "com.apple.finder" {
                return false
            }
            return true
        }
    }

    private static func postVirtualKeyChord(
        keyCode: CGKeyCode,
        flags: CGEventFlags,
        guard: InterruptGuard? = nil,
        inputTracker: L2InputTracker = .shared
    ) -> Bool {
        if `guard`?.checkInterrupted() == true {
            inputTracker.releaseAllHeldInputsAtomically()
            return false
        }
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return false
        }
        down.flags = flags
        up.flags = flags
        inputTracker.beginL2Commit()
        inputTracker.recordModifiersDown(flags)
        inputTracker.recordKeyDown(keyCode)
        down.post(tap: .cghidEventTap)
        usleep(18_000)
        up.post(tap: .cghidEventTap)
        inputTracker.recordKeyUp(keyCode)
        inputTracker.recordModifiersUp(flags)
        inputTracker.endL2Commit()
        usleep(28_000)
        return true
    }

    private typealias CoreDockSendNotificationFn = @convention(c) (CFString, UnsafeMutableRawPointer?) -> Void

    private static let resolvedCoreDockSendNotification: CoreDockSendNotificationFn? = {
        guard let handle = dlopen(
            "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices",
            RTLD_LAZY
        ) else {
            return nil
        }
        guard let sym = dlsym(handle, "CoreDockSendNotification") else {
            return nil
        }
        return unsafeBitCast(sym, to: CoreDockSendNotificationFn.self)
    }()

    /// Thread-safe internal test hooks allowing unit tests to exercise both the `CoreDockSendNotification`
    /// SPI primary path and the public AppKit fallback path without disturbing the live desktop.
    internal final class ShowDesktopHooks: @unchecked Sendable {
        static let shared = ShowDesktopHooks()
        private let lock = NSLock()
        private var _spiOverride: ((String) -> Bool)?
        private var _fallbackOverride: (() -> (activatedFinder: Bool, hiddenCount: Int))?

        var spiOverride: ((String) -> Bool)? {
            get { lock.lock(); defer { lock.unlock() }; return _spiOverride }
            set { lock.lock(); defer { lock.unlock() }; _spiOverride = newValue }
        }

        var fallbackOverride: (() -> (activatedFinder: Bool, hiddenCount: Int))? {
            get { lock.lock(); defer { lock.unlock() }; return _fallbackOverride }
            set { lock.lock(); defer { lock.unlock() }; _fallbackOverride = newValue }
        }
    }

    private static let showDesktopDockNotification = "com.apple.showdesktop.awake"

    /// Invokes macOS Dock's native `CoreDockSendNotification("com.apple.showdesktop.awake", nil)` on the main thread.
    /// Returns `true` if the symbol was resolved and invoked, or `false` if unavailable so caller can fall back.
    private static func invokeCoreDockShowDesktopNotification() -> Bool {
        if let override = ShowDesktopHooks.shared.spiOverride {
            return override(showDesktopDockNotification)
        }
        guard let fn = resolvedCoreDockSendNotification else {
            return false
        }
        runOnMainSync {
            fn(showDesktopDockNotification as CFString, nil)
        }
        return true
    }

    /// Pure public AppKit fallback when `CoreDockSendNotification` is unavailable:
    /// unhides and activates Finder first (so macOS retains a desktop host without opening a new Finder window),
    /// then hides all remaining regular non-self applications.
    private static func showDesktopViaAppKitFallback() -> (activatedFinder: Bool, hiddenCount: Int) {
        if let override = ShowDesktopHooks.shared.fallbackOverride {
            return override()
        }
        return runOnMainSync {
            let running = NSWorkspace.shared.runningApplications
            var activatedFinder = false
            if let finder = running.first(where: {
                !$0.isTerminated
                    && $0.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "com.apple.finder"
            }) {
                finder.unhide()
                activatedFinder = finder.activate(options: [])
            }
            let candidates = running.map {
                RunningAppCandidate(
                    pid: $0.processIdentifier,
                    localizedName: $0.localizedName ?? "",
                    bundleIdentifier: $0.bundleIdentifier ?? "",
                    bundleURL: $0.bundleURL,
                    activationPolicy: $0.activationPolicy,
                    isTerminated: $0.isTerminated
                )
            }
            let hidePIDs = Set(selectAppsToHideForShowDesktop(from: candidates).map(\.pid))
            var count = 0
            for app in running where hidePIDs.contains(app.processIdentifier) && !app.isHidden {
                if app.hide() {
                    count += 1
                }
            }
            return (activatedFinder, count)
        }
    }

    /// Executes a semantic macOS system shortcut (`show_desktop`, `mission_control`, `application_windows`,
    /// `space_left`, `space_right`, `spotlight`, `toggle_dock_autohide`, `screenshot_region_to_clipboard`).
    /// For `show_desktop`, prioritizes `CoreDockSendNotification("com.apple.showdesktop.awake", nil)` regardless
    /// of whether SymbolicHotKey 36 (`Fn+F11`) is enabled, falling back to public AppKit Finder activation +
    /// hiding non-self regular apps when the symbol is unavailable.
    @discardableResult
    public static func executeSymbolicShortcut(
        _ name: String,
        guard: InterruptGuard? = nil,
        inputTracker: L2InputTracker = .shared
    ) -> (ok: Bool, detail: String) {
        if `guard`?.checkInterrupted() == true {
            inputTracker.releaseAllHeldInputsAtomically()
            return (false, "Interrupted before executing symbolic shortcut '\(name)'")
        }
        guard let shortcut = SymbolicShortcut.parse(name) else {
            let supported = SymbolicShortcut.allCases.map(\.rawValue).joined(separator: ", ")
            return (false, "Unsupported symbolic shortcut '\(name)'. Supported: \(supported)")
        }

        if shortcut == .showDesktop {
            if invokeCoreDockShowDesktopNotification() {
                return (true, "Executed show_desktop via CoreDockSendNotification (\(showDesktopDockNotification))")
            }
            let fallback = showDesktopViaAppKitFallback()
            return (true, "Showed desktop via AppKit fallback (finder_activated=\(fallback.activatedFinder), hidden=\(fallback.hiddenCount))")
        }

        let binding = SymbolicShortcut.resolveBinding(
            for: shortcut,
            plistHotKeys: readSymbolicHotKeysDictionary()
        )

        guard binding.enabled else {
            return (false, "SymbolicHotKey \(shortcut.hotKeyID) (\(shortcut.rawValue)) is disabled in macOS Keyboard Shortcuts")
        }

        let posted = postVirtualKeyChord(
            keyCode: binding.keyCode,
            flags: binding.flags,
            guard: `guard`,
            inputTracker: inputTracker
        )
        if posted {
            return (true, "Executed \(shortcut.rawValue) via SymbolicHotKey \(shortcut.hotKeyID) (source=\(binding.source), keyCode=\(binding.keyCode))")
        }
        return (false, "Failed to post CGEvent for \(shortcut.rawValue) (SymbolicHotKey \(shortcut.hotKeyID))")
    }

    @discardableResult
    public static func executeSymbolicShortcutAsync(
        _ name: String,
        guard: InterruptGuard? = nil
    ) async -> (ok: Bool, detail: String) {
        await performOffMain {
            executeSymbolicShortcut(name, guard: `guard`)
        }
    }

    // MARK: - Stateful Input Hold & Atomic Release Primitives

    public enum HeldInputTarget: Equatable, Hashable, Sendable {
        case mouseButton(TrackedMouseButton)
        case modifier(keyCode: CGKeyCode, flagRawValue: UInt64, name: String)
        case key(keyCode: CGKeyCode, name: String)

        public var modifierFlag: CGEventFlags? {
            if case .modifier(_, let raw, _) = self {
                return CGEventFlags(rawValue: raw)
            }
            return nil
        }

        public var displayName: String {
            switch self {
            case .mouseButton(let btn): return "mouse:\(btn.rawValue)"
            case .modifier(_, _, let name): return "modifier:\(name)"
            case .key(_, let name): return "key:\(name)"
            }
        }
    }

    /// Thread-safe registry tracking held mouse buttons, modifiers, and keys for `holdInput` / `releaseAllHeldInputs`.
    public final class HeldInputRegistry: @unchecked Sendable {
        public static let shared = HeldInputRegistry()

        private let lock = NSLock()
        private var heldOrder: [HeldInputTarget] = []
        private var mousePoints: [TrackedMouseButton: CGPoint] = [:]

        public init() {}

        @discardableResult
        public func recordHold(_ target: HeldInputTarget, at point: CGPoint? = nil) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if case .mouseButton(let btn) = target, let point {
                mousePoints[btn] = point
            }
            if heldOrder.contains(target) {
                return false
            }
            heldOrder.append(target)
            return true
        }

        public func removeHold(_ target: HeldInputTarget) -> (removed: Bool, point: CGPoint?) {
            lock.lock()
            defer { lock.unlock() }
            guard let idx = heldOrder.firstIndex(of: target) else {
                return (false, nil)
            }
            heldOrder.remove(at: idx)
            if case .mouseButton(let btn) = target {
                return (true, mousePoints.removeValue(forKey: btn))
            }
            return (true, nil)
        }

        public func takeAllHeld() -> [(target: HeldInputTarget, point: CGPoint?)] {
            lock.lock()
            defer { lock.unlock() }
            let result: [(target: HeldInputTarget, point: CGPoint?)] = heldOrder.map { target in
                if case .mouseButton(let btn) = target {
                    return (target, mousePoints[btn])
                }
                return (target, nil)
            }
            heldOrder.removeAll()
            mousePoints.removeAll()
            return result
        }

        public func snapshot() -> [HeldInputTarget] {
            lock.lock()
            defer { lock.unlock() }
            return heldOrder
        }

        public func contains(_ target: HeldInputTarget) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return heldOrder.contains(target)
        }

        public func isKeyCodeHeld(_ keyCode: CGKeyCode) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return heldOrder.contains { item in
                switch item {
                case .key(let code, _), .modifier(let code, _, _):
                    return code == keyCode
                case .mouseButton:
                    return false
                }
            }
        }

        public func activeModifierFlags() -> CGEventFlags {
            lock.lock()
            defer { lock.unlock() }
            var flags: CGEventFlags = []
            for item in heldOrder {
                if let f = item.modifierFlag {
                    flags.insert(f)
                }
            }
            return flags
        }

        public func heldMouseButton() -> TrackedMouseButton? {
            lock.lock()
            defer { lock.unlock() }
            for item in heldOrder.reversed() {
                if case .mouseButton(let btn) = item {
                    return btn
                }
            }
            return nil
        }

        public func currentMousePosition() -> CGPoint? {
            lock.lock()
            defer { lock.unlock() }
            for item in heldOrder.reversed() {
                if case .mouseButton(let btn) = item, let pt = mousePoints[btn] {
                    return pt
                }
            }
            return nil
        }

        public func updateMousePosition(_ point: CGPoint) {
            lock.lock()
            defer { lock.unlock() }
            for key in mousePoints.keys {
                mousePoints[key] = point
            }
        }
    }

    /// Parses a `hold`/`release` target name into a mouse button (`left`/`right`/`middle`),
    /// modifier key (`cmd`/`shift`/`opt`/`ctrl`/`fn`), or standard keyboard key.
    public static func parseHoldTarget(_ raw: String) -> HeldInputTarget? {
        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        guard !normalized.isEmpty else { return nil }

        // Explicit `key:` prefix bypasses mouse left/right ambiguity (e.g. `key:left` -> left arrow).
        if normalized.hasPrefix("key:") {
            let keyToken = String(normalized.dropFirst(4))
            if let code = virtualKeyCode(for: keyToken) {
                return .key(keyCode: code, name: keyToken)
            }
            return nil
        }

        switch normalized {
        case "left", "left_mouse", "mouse_left", "left_button", "left_click", "lmb":
            return .mouseButton(.left)
        case "right", "right_mouse", "mouse_right", "right_button", "right_click", "rmb":
            return .mouseButton(.right)
        case "middle", "middle_mouse", "mouse_middle", "middle_button", "middle_click", "mmb":
            return .mouseButton(.middle)

        case "shift", "left_shift", "lshift":
            return .modifier(keyCode: 56, flagRawValue: CGEventFlags.maskShift.rawValue, name: "shift")
        case "right_shift", "rshift":
            return .modifier(keyCode: 60, flagRawValue: CGEventFlags.maskShift.rawValue, name: "right_shift")
        case "cmd", "command", "meta", "super", "left_cmd", "left_command":
            return .modifier(keyCode: 55, flagRawValue: CGEventFlags.maskCommand.rawValue, name: "cmd")
        case "right_cmd", "right_command":
            return .modifier(keyCode: 54, flagRawValue: CGEventFlags.maskCommand.rawValue, name: "right_cmd")
        case "opt", "option", "alt", "left_opt", "left_option", "left_alt":
            return .modifier(keyCode: 58, flagRawValue: CGEventFlags.maskAlternate.rawValue, name: "opt")
        case "right_opt", "right_option", "right_alt":
            return .modifier(keyCode: 61, flagRawValue: CGEventFlags.maskAlternate.rawValue, name: "right_opt")
        case "ctrl", "control", "left_ctrl", "left_control":
            return .modifier(keyCode: 59, flagRawValue: CGEventFlags.maskControl.rawValue, name: "ctrl")
        case "right_ctrl", "right_control":
            return .modifier(keyCode: 62, flagRawValue: CGEventFlags.maskControl.rawValue, name: "right_ctrl")
        case "fn", "function", "globe":
            return .modifier(keyCode: 63, flagRawValue: CGEventFlags.maskSecondaryFn.rawValue, name: "fn")

        case "left_arrow", "arrow_left":
            return .key(keyCode: 123, name: "left")
        case "right_arrow", "arrow_right":
            return .key(keyCode: 124, name: "right")
        case "up_arrow", "arrow_up":
            return .key(keyCode: 126, name: "up")
        case "down_arrow", "arrow_down":
            return .key(keyCode: 125, name: "down")

        default:
            if let code = virtualKeyCode(for: normalized) {
                return .key(keyCode: code, name: normalized)
            }
            return nil
        }
    }

    /// Presses and holds a mouse button (`left`/`right`/`middle`), modifier (`cmd`/`shift`/`opt`/`ctrl`/`fn`),
    /// or keyboard key until released via `releaseAllHeldInputs()`.
    /// Rejects re-entrant holds when a mouse button or the same key/modifier is already held.
    @discardableResult
    public static func holdInput(
        target: String,
        at point: CGPoint? = nil,
        guard: InterruptGuard? = nil,
        inputTracker: L2InputTracker = .shared,
        registry: HeldInputRegistry = .shared,
        postEvents: Bool = true,
        eventObserver: ((_ target: HeldInputTarget) -> Void)? = nil
    ) -> (ok: Bool, detail: String) {
        if `guard`?.checkInterrupted() == true {
            _ = releaseAllHeldInputs(inputTracker: inputTracker, registry: registry, postEvents: postEvents)
            return (false, "Interrupted before holding '\(target)'")
        }
        guard let parsed = parseHoldTarget(target) else {
            return (false, "Unsupported hold target '\(target)'")
        }

        switch parsed {
        case .mouseButton(let btn):
            if registry.heldMouseButton() != nil {
                return (false, "Mouse button is already held.")
            }
            let resolvedPoint = point ?? (postEvents ? currentCursor() : .zero)
            let (downType, cgBtn): (CGEventType, CGMouseButton) = {
                switch btn {
                case .right: return (.rightMouseDown, .right)
                case .middle: return (.otherMouseDown, .center)
                case .left: return (.leftMouseDown, .left)
                }
            }()
            if postEvents, let explicitPoint = point {
                move(to: explicitPoint, guard: `guard`, inputTracker: inputTracker, registry: registry, postEvents: postEvents)
            }
            registry.recordHold(parsed, at: resolvedPoint)
            let activeFlags = registry.activeModifierFlags()
            inputTracker.beginL2Commit()
            inputTracker.recordMouseDown(btn, at: resolvedPoint)
            eventObserver?(parsed)
            if postEvents,
               let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: resolvedPoint, mouseButton: cgBtn) {
                if !activeFlags.isEmpty {
                    down.flags = activeFlags
                }
                down.post(tap: .cghidEventTap)
            }
            inputTracker.endL2Commit()
            return (true, "Holding \(parsed.displayName)")

        case .modifier(let keyCode, let flagRaw, _):
            if registry.contains(parsed) || registry.isKeyCodeHeld(keyCode) {
                return (false, "\(parsed.displayName) is already held. Use release before holding it again.")
            }
            let flag = CGEventFlags(rawValue: flagRaw)
            registry.recordHold(parsed)
            let activeFlags = registry.activeModifierFlags()
            inputTracker.beginL2Commit()
            inputTracker.recordModifiersDown(flag)
            inputTracker.recordKeyDown(keyCode)
            eventObserver?(parsed)
            if postEvents {
                let source = CGEventSource(stateID: .hidSystemState)
                if let ev = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true) {
                    ev.type = .flagsChanged
                    ev.flags = activeFlags
                    ev.post(tap: .cghidEventTap)
                }
            }
            inputTracker.endL2Commit()
            return (true, "Holding \(parsed.displayName)")

        case .key(let keyCode, _):
            if registry.contains(parsed) || registry.isKeyCodeHeld(keyCode) {
                return (false, "\(parsed.displayName) is already held. Use release before holding it again.")
            }
            registry.recordHold(parsed)
            let activeFlags = registry.activeModifierFlags()
            inputTracker.beginL2Commit()
            inputTracker.recordKeyDown(keyCode)
            eventObserver?(parsed)
            if postEvents {
                let source = CGEventSource(stateID: .hidSystemState)
                if let ev = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true) {
                    ev.flags = activeFlags
                    ev.post(tap: .cghidEventTap)
                }
            }
            inputTracker.endL2Commit()
            return (true, "Holding \(parsed.displayName)")
        }
    }

    private static func releaseSingleTarget(
        _ target: HeldInputTarget,
        at recordedPoint: CGPoint?,
        remainingModifierFlags: CGEventFlags,
        inputTracker: L2InputTracker,
        postEvents: Bool
    ) {
        switch target {
        case .mouseButton(let btn):
            let releasePoint = postEvents ? currentCursor() : (recordedPoint ?? .zero)
            let (upType, cgBtn): (CGEventType, CGMouseButton) = {
                switch btn {
                case .right: return (.rightMouseUp, .right)
                case .middle: return (.otherMouseUp, .center)
                case .left: return (.leftMouseUp, .left)
                }
            }()
            if postEvents,
               let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: releasePoint, mouseButton: cgBtn) {
                if !remainingModifierFlags.isEmpty {
                    up.flags = remainingModifierFlags
                }
                up.post(tap: .cghidEventTap)
            }
            inputTracker.recordMouseUp(btn)

        case .modifier(let keyCode, let flagRaw, _):
            let flag = CGEventFlags(rawValue: flagRaw)
            if postEvents {
                let source = CGEventSource(stateID: .hidSystemState)
                if let ev = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) {
                    ev.type = .flagsChanged
                    ev.flags = remainingModifierFlags
                    ev.post(tap: .cghidEventTap)
                }
            }
            inputTracker.recordKeyUp(keyCode)
            inputTracker.recordModifiersUp(flag)

        case .key(let keyCode, _):
            if postEvents {
                let source = CGEventSource(stateID: .hidSystemState)
                if let ev = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) {
                    ev.flags = remainingModifierFlags
                    ev.post(tap: .cghidEventTap)
                }
            }
            inputTracker.recordKeyUp(keyCode)
        }
    }

    /// Releases a specific held target (or all held inputs when `target` is empty or `"all"`).
    @discardableResult
    public static func releaseInput(
        target: String,
        inputTracker: L2InputTracker = .shared,
        registry: HeldInputRegistry = .shared,
        postEvents: Bool = true
    ) -> (ok: Bool, releasedCount: Int, detail: String) {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "all" {
            let count = releaseAllHeldInputs(inputTracker: inputTracker, registry: registry, postEvents: postEvents)
            return (true, count, "Released \(count) held input(s)")
        }
        guard let parsed = parseHoldTarget(trimmed) else {
            return (false, 0, "Unsupported release target '\(target)'")
        }
        let removed = registry.removeHold(parsed)
        let remainingFlags = registry.activeModifierFlags()
        if removed.removed {
            releaseSingleTarget(
                parsed,
                at: removed.point,
                remainingModifierFlags: remainingFlags,
                inputTracker: inputTracker,
                postEvents: postEvents
            )
            return (true, 1, "Released \(parsed.displayName)")
        }
        return (true, 0, "\(parsed.displayName) was not held")
    }

    /// Atomically releases every held key, mouse button, and modifier (in safe order: keys -> mouse -> modifiers)
    /// and invokes `L2InputTracker.releaseAllHeldInputsAtomically()`. Returns the number of released inputs.
    @discardableResult
    public static func releaseAllHeldInputs(
        inputTracker: L2InputTracker = .shared,
        registry: HeldInputRegistry = .shared,
        postEvents: Bool = true
    ) -> Int {
        let held = registry.takeAllHeld()

        var keys: [(target: HeldInputTarget, point: CGPoint?)] = []
        var buttons: [(target: HeldInputTarget, point: CGPoint?)] = []
        var modifiers: [(target: HeldInputTarget, point: CGPoint?)] = []
        for entry in held {
            switch entry.target {
            case .key: keys.append(entry)
            case .mouseButton: buttons.append(entry)
            case .modifier: modifiers.append(entry)
            }
        }

        var remainingModFlags: CGEventFlags = []
        for entry in modifiers {
            if let f = entry.target.modifierFlag {
                remainingModFlags.insert(f)
            }
        }

        for entry in keys.reversed() {
            releaseSingleTarget(
                entry.target,
                at: entry.point,
                remainingModifierFlags: remainingModFlags,
                inputTracker: inputTracker,
                postEvents: postEvents
            )
        }
        for entry in buttons.reversed() {
            releaseSingleTarget(
                entry.target,
                at: entry.point,
                remainingModifierFlags: remainingModFlags,
                inputTracker: inputTracker,
                postEvents: postEvents
            )
        }
        for entry in modifiers.reversed() {
            if let f = entry.target.modifierFlag {
                remainingModFlags.remove(f)
            }
            releaseSingleTarget(
                entry.target,
                at: entry.point,
                remainingModifierFlags: remainingModFlags,
                inputTracker: inputTracker,
                postEvents: postEvents
            )
        }

        let trackerReleased = inputTracker.releaseAllHeldInputsAtomically()
        return max(held.count, trackerReleased)
    }

    @discardableResult
    public static func holdInputAsync(
        target: String,
        at point: CGPoint? = nil,
        guard: InterruptGuard? = nil
    ) async -> (ok: Bool, detail: String) {
        await performOffMain {
            holdInput(target: target, at: point, guard: `guard`)
        }
    }

    @discardableResult
    public static func releaseInputAsync(target: String) async -> (ok: Bool, releasedCount: Int, detail: String) {
        await performOffMain {
            releaseInput(target: target)
        }
    }

    @discardableResult
    public static func releaseAllHeldInputsAsync() async -> Int {
        await performOffMain {
            releaseAllHeldInputs()
        }
    }

    // MARK: - Key chord parser

    public static func parseChord(_ chord: String) -> (keyCode: CGKeyCode?, flags: CGEventFlags) {
        let parts = chord
            .lowercased()
            .replacingOccurrences(of: " ", with: "")
            .split(separator: "+")
            .map(String.init)
        var flags: CGEventFlags = []
        var keyName = ""
        for p in parts {
            switch p {
            case "cmd", "command", "meta", "super": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt", "opt", "option": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            case "fn", "function", "globe": flags.insert(.maskSecondaryFn)
            default: keyName = p
            }
        }
        return (virtualKeyCode(for: keyName), flags)
    }

    private static func modifierFlags(_ mods: [String]) -> CGEventFlags {
        var f: CGEventFlags = []
        for m in mods {
            switch m.lowercased() {
            case "cmd", "command": f.insert(.maskCommand)
            case "shift": f.insert(.maskShift)
            case "alt", "opt", "option": f.insert(.maskAlternate)
            case "ctrl", "control": f.insert(.maskControl)
            case "fn", "function", "globe": f.insert(.maskSecondaryFn)
            default: break
            }
        }
        return f
    }

    public static func virtualKeyCode(for name: String) -> CGKeyCode? {
        let table: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
            "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
            "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36, "enter": 36,
            "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45,
            "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50, "backspace": 51, "delete": 51,
            "esc": 53, "escape": 53,
            "f5": 96, "f6": 97, "f7": 98, "f3": 99, "f8": 100, "f9": 101, "f11": 103, "f10": 109,
            "f12": 111, "home": 115, "pageup": 116, "forwarddelete": 117, "f4": 118, "end": 119,
            "f2": 120, "pagedown": 121, "f1": 122, "left": 123, "right": 124, "down": 125, "up": 126
        ]
        return table[name.lowercased()]
    }
}
