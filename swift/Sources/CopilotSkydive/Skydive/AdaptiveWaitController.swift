import AppKit
import CoreGraphics
import Foundation

// MARK: - Turn Epoch Coordinator

/// Thread-safe turn-epoch coordinator allowing off-MainActor sleeps (`performAdaptiveSleep`,
/// inter-command settle sleeps, post-action settle sleeps) to observe `turnEpoch` and wake
/// immediately whenever the epoch advances.
internal final class TurnEpochCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var _epoch: UInt64 = 0
    private var nextWaiterID: UInt64 = 0
    private var waiters: [UInt64: @Sendable () -> Void] = [:]

    var currentEpoch: UInt64 {
        lock.withLock { _epoch }
    }

    @discardableResult
    func advance() -> UInt64 {
        let (newEpoch, callbacks): (UInt64, [@Sendable () -> Void]) = lock.withLock {
            _epoch &+= 1
            let cbs = Array(waiters.values)
            waiters.removeAll()
            return (_epoch, cbs)
        }
        for cancel in callbacks {
            cancel()
        }
        return newEpoch
    }

    func registerCancelHandler(
        expectedEpoch: UInt64,
        onCancel: @escaping @Sendable () -> Void
    ) -> UInt64? {
        lock.withLock {
            guard _epoch == expectedEpoch else { return nil }
            nextWaiterID &+= 1
            let id = nextWaiterID
            waiters[id] = onCancel
            return id
        }
    }

    func unregisterCancelHandler(_ id: UInt64) {
        lock.withLock {
            _ = waiters.removeValue(forKey: id)
        }
    }
}

// MARK: - Inter-Command Pacing, Early-Exit Sleep & Post-Action Motion Stabilization

extension DesktopSession {

    public nonisolated static let fastPostActionSettleNs: UInt64 = 100_000_000
    public nonisolated static let defaultPostEnterSettleNs: UInt64 = 350_000_000
    public nonisolated static let uiTriggerTransitionSettleNs: UInt64 = 80_000_000
    public nonisolated static let keyboardPacingSettleNs: UInt64 = 30_000_000
    public nonisolated static let windowTransitionSettleNs: UInt64 = 280_000_000

    /// Returns `true` when `keyToken` is a commit key (`enter` / `return` / `kp_enter` / `keypad_enter`,
    /// or `cmd+enter` / `cmd+return`) that submits chat/form UI, excluding soft-newline chords (`shift+enter`).
    public nonisolated static func isPostEnterSettleCommitKey(_ keyToken: String?) -> Bool {
        guard let raw = keyToken?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return false
        }
        switch raw {
        case "enter", "return", "kp_enter", "keypad_enter",
             "cmd+enter", "cmd+return", "command+enter", "command+return":
            return true
        default:
            return false
        }
    }

    /// Returns `true` when the executed command batch ended with a commit key (`press enter` / `press return`)
    /// NOT followed by `stop` or an explicit `sleep`, and NOT submitting a Spotlight launcher query,
    /// so Electron/web chat apps finish rendering the committed UI before the continuation screenshot.
    public nonisolated static func shouldApplyPostEnterSettle(
        executedCommands: [SkydiveAppEvent.Command],
        isSpotlightContext: Bool = false
    ) -> Bool {
        guard !isSpotlightContext, let last = executedCommands.last else { return false }
        if last.kind == .stop || last.kind == .sleep {
            return false
        }
        let launchedSpotlightInBatch = executedCommands.contains {
            $0.kind == .hotkey && $0.hotkeyName.flatMap(SymbolicHotKey.parse) == .spotlight
        }
        guard !launchedSpotlightInBatch else { return false }
        return last.kind == .press && isPostEnterSettleCommitKey(last.keyToken)
    }

    /// Lightweight pure-sleep transition pacing between consecutive commands within the same open-loop batch,
    /// completely decoupled from screen capture:
    /// - Explicit `sleep` or pointer chaining (`move -> click/hold`, `hold -> move`, `move -> release`): `0 ms`.
    /// - Consecutive rapid unmodified `press` commands (`up`/`down`/`left`/`right`/letters/digits/space, no modifiers
    ///   held, excluding UI-boundary keys `return`/`tab`/`escape`): `0 ms` here because `DesktopInput.executePress`
    ///   already applies a single clean ~25 ms/key cadence (preventing double-sleeping).
    /// - UI triggers (`click` / `hotkey`) followed by another action: `80 ms` so Spotlight, menus, and text inputs
    ///   finish acquiring focus before keystrokes arrive.
    /// - Other consecutive keyboard commands (modified hotkeys `cmd+...`/`ctrl+...`, `return`/`tab`/`escape`,
    ///   `press <-> text`, `text <-> text`): `30 ms` to preserve safe pacing.
    public nonisolated static func interCommandSettleNs(
        previous: SkydiveAppEvent.Command,
        next: SkydiveAppEvent.Command,
        activeModifierFlags: CGEventFlags = []
    ) -> UInt64 {
        if next.kind == .sleep {
            return 0
        }
        if previous.kind == .move && (next.kind == .click || next.kind == .hold || next.kind == .release) {
            return 0
        }
        if previous.kind == .hold && next.kind == .move {
            return 0
        }
        if previous.kind == .click || previous.kind == .hotkey {
            return uiTriggerTransitionSettleNs
        }
        if DesktopInput.isRapidUnmodifiedPress(previous, activeModifierFlags: activeModifierFlags)
            && DesktopInput.isRapidUnmodifiedPress(next, activeModifierFlags: activeModifierFlags) {
            return 0
        }
        if (previous.kind == .press || previous.kind == .text)
            && (next.kind == .press || next.kind == .text) {
            return keyboardPacingSettleNs
        }
        return 0
    }

    /// Returns `true` ONLY when every observation-requiring command executed in the batch is a
    /// rapid unmodified `press` command (excluding modified shortcuts like `cmd+t`/`cmd+tab`,
    /// UI-boundary keys `return`/`tab`/`escape`, `text`, pointer, hotkey, and wait commands),
    /// qualifying for SCStream 32×20 motion-stabilized early capture instead of a blind 100ms wait.
    public nonisolated static func isRapidKeyboardContinuation(
        executedCommands: [SkydiveAppEvent.Command],
        activeModifierFlags: CGEventFlags = []
    ) -> Bool {
        let observed = executedCommands.filter { observationRequiringCommands.contains($0.kind) }
        guard !observed.isEmpty else { return false }
        return observed.allSatisfy {
            DesktopInput.isRapidUnmodifiedPress($0, activeModifierFlags: activeModifierFlags)
        }
    }

    /// 100% generic, app-agnostic early-exit detector for long `sleep` waits (`>= 500ms`).
    /// Uses only two universal OS/visual signals — frontmost application PID transitions and
    /// 32x20 grayscale luma thumbnail diffs (global MAD + 4x4 block max-MAD) from the live
    /// 15 fps `SCStream` buffer — with zero per-app special cases:
    /// - App switches & macro jumps: exits as soon as a foreground PID switch or global visual jump
    ///   (`baselineMAD >= 8.0`) is followed by 2 consecutive quiet frames (`interFrameMAD <= 2.2`)
    ///   after `minFloorMs` (`200ms`).
    /// - Localized same-window transitions (e.g. in-app tab switch or new chat message appearing):
    ///   detects localized visual change via `4x4` tile `thumbnailMaxBlockMAD >= 6.0` and exits once
    ///   `>= 2` consecutive frames stabilize locally (`interFrameBlockMAD <= 2.5` and
    ///   `interFrameMAD <= 2.2`) after `localMinFloorMs` (`240ms`), while never prematurely exiting on
    ///   zero-change frames or still-animating spinners/progress indicators.
    /// - Continuous-motion apps (live camera preview, video players, animations): once an OS
    ///   foreground app switch or macro visual jump has occurred and inter-frame deltas remain in
    ///   a bounded steady-motion band (not a full-window layout flash) for 3–4 consecutive polls
    ///   after a brief grace period, exits early instead of blocking for the full sleep duration.
    /// - Sequence-aware: when `SCStream` frame `sequence` is provided, duplicate polls within one
    ///   5-vsync jitter interval (`85ms` > `83.3ms` on 60 Hz displays) do not falsely count as fresh
    ///   quiet frames, while full damage-free `.idle` intervals cleanly advance settle counts.
    public struct EarlyExitWaitDetector: Sendable {
        public static let activationThresholdMs: Double = 500.0
        /// Slightly above 60 Hz 5-vsync `SCStream` jitter (`83.3ms`) with timer-slack margin over
        /// `sameSequenceQuietIntervalMs` so static `.idle` intervals never miss a quiet poll.
        public static let pollIntervalMs: Double = 88.0
        public static let minFloorMs: Double = 200.0
        public static let localMinFloorMs: Double = 240.0
        public static let sameSequenceQuietIntervalMs: Double = 84.0
        public static let macroJumpThreshold: Double = 8.0
        public static let localJumpThreshold: Double = 6.0
        public static let settleThreshold: Double = 2.2
        public static let localSettleThreshold: Double = 2.5
        public static let steadyMotionCeiling: Double = 18.0
        public static let noSwitchSteadyMotionCeiling: Double = 14.0

        private let baselinePID: pid_t?
        private let baselineThumb: [UInt8]?
        private var previousThumb: [UInt8]?
        private var lastSequence: UInt64?
        private var lastVisualSampleElapsedMs: Double = 0.0
        private var appSwitchElapsedMs: Double?
        private var macroJumpElapsedMs: Double?
        private var localJumpElapsedMs: Double?
        private var consecutiveQuietFrames: Int = 0
        private var consecutiveLocalQuietFrames: Int = 0
        private var consecutiveSteadyFrames: Int = 0
        public private(set) var lastExitTrigger: String? = nil

        public init(
            baselinePID: pid_t?,
            baselineThumb: [UInt8]?,
            initialSequence: UInt64? = nil
        ) {
            self.baselinePID = baselinePID
            self.baselineThumb = baselineThumb
            self.previousThumb = baselineThumb
            self.lastSequence = initialSequence
        }

        /// Seeds visual/PID changes that already occurred during the immediately preceding OS action
        /// before `sleep` began (e.g. a fast same-window repaint inside `click` or `press enter`),
        /// keeping quiet frame counts at `0` so the detector still requires `>= 2` settled frames
        /// past the minimum floor before exiting early.
        public mutating func seedStartState(
            currentPID: pid_t?,
            currentThumb: [UInt8]?,
            sequence: UInt64? = nil
        ) {
            if let basePID = baselinePID, let curPID = currentPID, curPID != basePID, appSwitchElapsedMs == nil {
                appSwitchElapsedMs = 0.0
            }
            if let cur = currentThumb {
                if let base = baselineThumb {
                    if macroJumpElapsedMs == nil,
                       ScreenCaptureManager.thumbnailMAD(cur, base) >= Self.macroJumpThreshold {
                        macroJumpElapsedMs = 0.0
                    }
                    if localJumpElapsedMs == nil,
                       ScreenCaptureManager.thumbnailMaxBlockMAD(cur, base) >= Self.localJumpThreshold {
                        localJumpElapsedMs = 0.0
                    }
                }
                previousThumb = cur
                if let seq = sequence {
                    lastSequence = seq
                }
                lastVisualSampleElapsedMs = 0.0
            }
        }

        public mutating func observe(
            elapsedMs: Double,
            currentPID: pid_t?,
            currentThumb: [UInt8]?,
            sequence: UInt64? = nil
        ) -> Bool {
            if let basePID = baselinePID, let curPID = currentPID, curPID != basePID, appSwitchElapsedMs == nil {
                appSwitchElapsedMs = elapsedMs
            }

            var interFrameMAD: Double? = nil
            if let cur = currentThumb {
                let isDuplicateSequence = (sequence != nil && lastSequence != nil && sequence == lastSequence)
                if isDuplicateSequence {
                    // Damage-driven SCStream delivers `.idle` heartbeats without incrementing `sequence`
                    // once the screen becomes static. Only count a quiet interval after a full 5-vsync
                    // frame period (`84ms` > `83.3ms`) has elapsed without new damage.
                    if (elapsedMs - lastVisualSampleElapsedMs) >= Self.sameSequenceQuietIntervalMs {
                        lastVisualSampleElapsedMs = elapsedMs
                        interFrameMAD = 0.0
                        consecutiveQuietFrames += 1
                        if localJumpElapsedMs != nil {
                            consecutiveLocalQuietFrames += 1
                        }
                        consecutiveSteadyFrames += 1
                    }
                } else {
                    if let seq = sequence {
                        lastSequence = seq
                    }
                    lastVisualSampleElapsedMs = elapsedMs
                    var latchedLocalJumpThisPoll = false
                    if let base = baselineThumb {
                        if macroJumpElapsedMs == nil {
                            let baseMAD = ScreenCaptureManager.thumbnailMAD(cur, base)
                            if baseMAD >= Self.macroJumpThreshold {
                                macroJumpElapsedMs = elapsedMs
                            }
                        }
                        if localJumpElapsedMs == nil {
                            let baseBlockMAD = ScreenCaptureManager.thumbnailMaxBlockMAD(cur, base)
                            if baseBlockMAD >= Self.localJumpThreshold {
                                localJumpElapsedMs = elapsedMs
                                latchedLocalJumpThisPoll = true
                                consecutiveLocalQuietFrames = 0
                            }
                        }
                    }
                    if let prev = previousThumb {
                        let delta = ScreenCaptureManager.thumbnailMAD(cur, prev)
                        let blockDelta = ScreenCaptureManager.thumbnailMaxBlockMAD(cur, prev)
                        interFrameMAD = delta
                        if delta <= Self.settleThreshold {
                            consecutiveQuietFrames += 1
                        } else {
                            consecutiveQuietFrames = 0
                        }
                        if latchedLocalJumpThisPoll || localJumpElapsedMs == nil {
                            // Never pre-accumulate quiet frames before `localJumpElapsedMs` latches
                            // or on the poll that crosses `localJumpThreshold` (prevents slow fade-ins
                            // from prematurely exiting mid-animation).
                            consecutiveLocalQuietFrames = 0
                        } else if delta <= Self.settleThreshold && blockDelta <= Self.localSettleThreshold {
                            consecutiveLocalQuietFrames += 1
                        } else {
                            consecutiveLocalQuietFrames = 0
                        }
                        if delta <= Self.steadyMotionCeiling {
                            consecutiveSteadyFrames += 1
                        } else {
                            consecutiveSteadyFrames = 0
                        }
                    }
                    previousThumb = cur
                }
            }

            let hasMacroEvent = (appSwitchElapsedMs != nil || macroJumpElapsedMs != nil)

            // Path 1: App switch or macro visual jump settled (2 consecutive quiet frames past `minFloorMs`).
            if elapsedMs >= Self.minFloorMs, hasMacroEvent, consecutiveQuietFrames >= 2 {
                lastExitTrigger = appSwitchElapsedMs != nil ? "pid_switch" : "macro_jump"
                return true
            }

            // Path 1b: Localized same-window visual transition (e.g. tab switch or new message bubble)
            // settled locally (`>= 2` consecutive locally quiet frames past `localMinFloorMs`).
            if elapsedMs >= Self.localMinFloorMs, localJumpElapsedMs != nil, consecutiveLocalQuietFrames >= 2 {
                lastExitTrigger = "local_jump"
                return true
            }

            guard elapsedMs >= Self.minFloorMs, hasMacroEvent else { return false }

            // Path 2: Foreground app switched + live/continuous-motion surface (e.g. camera, video, animation)
            // where pixels keep changing smoothly after the new window is up.
            if let switchAt = appSwitchElapsedMs {
                let sinceSwitch = elapsedMs - switchAt
                if sinceSwitch >= 400.0 && (macroJumpElapsedMs != nil || sinceSwitch >= 600.0) {
                    if currentThumb == nil || consecutiveSteadyFrames >= 3 {
                        lastExitTrigger = "steady_motion_switch"
                        return true
                    }
                }
            }

            // Path 3: Same-app macro visual jump (e.g. in-app video/modal/tab transition) followed by
            // sustained bounded motion for >= 400ms.
            if let jumpAt = macroJumpElapsedMs,
               elapsedMs - jumpAt >= 400.0,
               let delta = interFrameMAD,
               delta <= Self.noSwitchSteadyMotionCeiling,
               consecutiveSteadyFrames >= 4 {
                lastExitTrigger = "steady_motion_jump"
                return true
            }

            return false
        }
    }

    // MARK: - Epoch-Aware & Adaptive Sleep Primitives

    @discardableResult
    internal func bumpTurnEpoch() -> UInt64 {
        let next = epochCoordinator.advance()
        keyboardFocusLoss = nil
        expectedKeyboardModalSheet = nil
        syncPhysicalYieldDispatchState()
        return next
    }

    /// Epoch-aware sleep primitive backed by `Task.sleep`: wakes immediately (< 5ms) when either
    /// the enclosing Swift `Task` is cancelled OR `coordinator` advances past `expectedEpoch`.
    /// Returns `true` if the full duration elapsed without cancellation/epoch change, `false` otherwise.
    internal nonisolated static func sleepCheckingEpoch(
        nanoseconds: UInt64,
        expectedEpoch: UInt64,
        coordinator: TurnEpochCoordinator
    ) async -> Bool {
        guard nanoseconds > 0 else {
            return !Task.isCancelled && coordinator.currentEpoch == expectedEpoch
        }
        guard !Task.isCancelled, coordinator.currentEpoch == expectedEpoch else {
            return false
        }

        let sleepTask = Task {
            try await Task.sleep(nanoseconds: nanoseconds)
        }
        guard let token = coordinator.registerCancelHandler(expectedEpoch: expectedEpoch, onCancel: {
            sleepTask.cancel()
        }) else {
            sleepTask.cancel()
            return false
        }

        return await withTaskCancellationHandler {
            defer { coordinator.unregisterCancelHandler(token) }
            do {
                try await sleepTask.value
                return !Task.isCancelled && coordinator.currentEpoch == expectedEpoch
            } catch {
                return false
            }
        } onCancel: {
            sleepTask.cancel()
            coordinator.unregisterCancelHandler(token)
        }
    }

    /// Outcome returned by `performAdaptiveSleep` for deterministic testing and `sleep.executed` telemetry.
    public struct SleepExecutionOutcome: Equatable, Sendable {
        public enum ExitReason: String, Sendable {
            case completed
            case earlyExit = "early_exit"
            case cancelled
        }

        public let requestedMs: Double
        public let actualMs: Double
        public let requestedHard: Bool
        public let effectiveHard: Bool
        public let earlyExited: Bool
        public let exitReason: ExitReason
        public let exitTrigger: String?

        public init(
            requestedMs: Double,
            actualMs: Double,
            requestedHard: Bool,
            effectiveHard: Bool,
            earlyExited: Bool,
            exitReason: ExitReason,
            exitTrigger: String? = nil
        ) {
            self.requestedMs = requestedMs
            self.actualMs = actualMs
            self.requestedHard = requestedHard
            self.effectiveHard = effectiveHard
            self.earlyExited = earlyExited
            self.exitReason = exitReason
            self.exitTrigger = exitTrigger
        }

        public var telemetryFields: [String: Any] {
            var fields: [String: Any] = [
                "requested_mode": requestedHard ? "hard" : "soft",
                "effective_mode": effectiveHard ? "hard" : "soft",
                "requested_ms": Int(requestedMs.rounded()),
                "actual_ms": Int(actualMs.rounded()),
                "saved_ms": max(0, Int((requestedMs - actualMs).rounded())),
                "early_exited": earlyExited,
                "exit_reason": exitReason.rawValue,
            ]
            if let exitTrigger, !exitTrigger.isEmpty {
                fields["exit_trigger"] = exitTrigger
            }
            return fields
        }
    }

    /// Adaptive app-agnostic sleep used by `CommandExecutor` for `sleep` commands:
    /// - When `hard == true` OR duration `< 500ms`, runs strict literal sleep (`sleepCheckingEpoch`,
    ///   `<5ms` interruptible on `turnEpoch`/cancellation) and NEVER invokes `EarlyExitWaitDetector`.
    /// - When `hard == false` AND duration `>= 500ms`, polls `EarlyExitWaitDetector` every `85ms`
    ///   (above 60 Hz 5-vsync `SCStream` jitter) using only frontmost PID + live `SCStream` 32x20
    ///   luma thumbnails (global MAD + 4x4 localized block max-MAD) so both app switches and
    ///   localized same-window UI updates exit cleanly once settled, while never exceeding the
    ///   requested sleep budget.
    /// - Observes both `Task.isCancelled` and `turnEpoch` via `TurnEpochCoordinator` so any
    ///   interrupt or new turn wakes the sleep immediately without leaking across turns.
    @discardableResult
    internal nonisolated static func performAdaptiveSleep(
        nanoseconds: UInt64,
        hard: Bool = false,
        expectedEpoch: UInt64,
        coordinator: TurnEpochCoordinator,
        frontmostPIDProvider: (@Sendable () async -> pid_t?)? = nil,
        streamThumbnailProvider: (@Sendable () -> [UInt8]?)? = nil,
        streamSampleProvider: (@Sendable () -> ScreenCaptureManager.StreamThumbnailSample?)? = nil,
        preActionBaselinePID: pid_t? = nil,
        preActionBaselineSample: ScreenCaptureManager.StreamThumbnailSample? = nil
    ) async -> SleepExecutionOutcome {
        let requestedMs = Double(nanoseconds) / 1_000_000.0
        let effectiveHard = hard || requestedMs < EarlyExitWaitDetector.activationThresholdMs
        let isAborted: () -> Bool = {
            Task.isCancelled || coordinator.currentEpoch != expectedEpoch
        }
        guard !isAborted() else {
            return SleepExecutionOutcome(
                requestedMs: requestedMs,
                actualMs: 0.0,
                requestedHard: hard,
                effectiveHard: effectiveHard,
                earlyExited: false,
                exitReason: .cancelled
            )
        }

        let start = CFAbsoluteTimeGetCurrent()
        if effectiveHard {
            let completed: Bool
            if nanoseconds > 0 {
                completed = await sleepCheckingEpoch(
                    nanoseconds: nanoseconds,
                    expectedEpoch: expectedEpoch,
                    coordinator: coordinator
                )
            } else {
                completed = !isAborted()
            }
            let actualMs = max(0.0, (CFAbsoluteTimeGetCurrent() - start) * 1000.0)
            return SleepExecutionOutcome(
                requestedMs: requestedMs,
                actualMs: actualMs,
                requestedHard: hard,
                effectiveHard: true,
                earlyExited: false,
                exitReason: (completed && !isAborted()) ? .completed : .cancelled
            )
        }

        let resolvePID: @Sendable () async -> pid_t? = frontmostPIDProvider ?? {
            await MainActor.run {
                let expectedPID = ExternalAppTracker.shared.lastExternalApp()?.pid
                let expectedWin = expectedPID.flatMap { $0 > 0 ? SecureInputFocus.frontmostWindowID(forPID: $0) : nil }
                let obs = SecureInputFocus.observeLiveForegroundFocus(
                    expectedPID: expectedPID,
                    expectedWindowID: expectedWin
                )
                // Do not let a confirmed non-interactive passive overlay flicker look like an app switch.
                if obs.disposition == .passiveOverlay, let expectedPID, expectedPID > 0 {
                    return expectedPID
                }
                return obs.rawFrontmost.pid > 0 ? obs.rawFrontmost.pid : nil
            }
        }
        let resolveSample: @Sendable () -> (thumb: [UInt8]?, sequence: UInt64?) = {
            if let sampleProvider = streamSampleProvider {
                guard let sample = sampleProvider() else { return (nil, nil) }
                return (sample.thumbnail, sample.sequence)
            }
            if let thumbProvider = streamThumbnailProvider {
                return (thumbProvider(), nil)
            }
            guard let sample = ScreenCaptureManager.shared.latestStreamThumbnailSample() else {
                return (nil, nil)
            }
            return (sample.thumbnail, sample.sequence)
        }

        let startPID = await resolvePID()
        guard !isAborted() else {
            let actualMs = max(0.0, (CFAbsoluteTimeGetCurrent() - start) * 1000.0)
            return SleepExecutionOutcome(
                requestedMs: requestedMs,
                actualMs: actualMs,
                requestedHard: hard,
                effectiveHard: false,
                earlyExited: false,
                exitReason: .cancelled
            )
        }
        let startSample = resolveSample()
        let effectiveBasePID = preActionBaselinePID ?? startPID
        let effectiveBaseThumb = preActionBaselineSample?.thumbnail ?? startSample.thumb
        let effectiveBaseSeq = preActionBaselineSample?.sequence ?? startSample.sequence
        var detector = EarlyExitWaitDetector(
            baselinePID: effectiveBasePID,
            baselineThumb: effectiveBaseThumb,
            initialSequence: effectiveBaseSeq
        )
        if preActionBaselinePID != nil || preActionBaselineSample != nil {
            detector.seedStartState(
                currentPID: startPID,
                currentThumb: startSample.thumb,
                sequence: startSample.sequence
            )
        }
        let pollNs = UInt64(EarlyExitWaitDetector.pollIntervalMs * 1_000_000.0)

        var earlyExited = false
        var cancelled = false
        while !isAborted() {
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            let remainingMs = requestedMs - elapsedMs
            if remainingMs <= 1.0 {
                break
            }
            let stepNs = min(pollNs, UInt64(remainingMs * 1_000_000.0))
            let completedStep = await sleepCheckingEpoch(
                nanoseconds: stepNs,
                expectedEpoch: expectedEpoch,
                coordinator: coordinator
            )
            if !completedStep || isAborted() {
                cancelled = true
                break
            }

            let nowElapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            if nowElapsedMs >= requestedMs {
                break
            }
            let curPID = await resolvePID()
            if isAborted() {
                cancelled = true
                break
            }
            let curSample = resolveSample()
            if detector.observe(
                elapsedMs: nowElapsedMs,
                currentPID: curPID,
                currentThumb: curSample.thumb,
                sequence: curSample.sequence
            ) {
                earlyExited = true
                break
            }
        }
        if isAborted() && !earlyExited {
            cancelled = true
        }
        let actualMs = max(0.0, (CFAbsoluteTimeGetCurrent() - start) * 1000.0)
        let exitReason: SleepExecutionOutcome.ExitReason = earlyExited
            ? .earlyExit
            : (cancelled ? .cancelled : .completed)
        return SleepExecutionOutcome(
            requestedMs: requestedMs,
            actualMs: actualMs,
            requestedHard: hard,
            effectiveHard: false,
            earlyExited: earlyExited,
            exitReason: exitReason,
            exitTrigger: earlyExited ? detector.lastExitTrigger : nil
        )
    }

    // MARK: - Batch Pacing & Post-Action Settle

    /// Applies lightweight inter-command transition pacing when needed.
    /// Returns `true` if the epoch is still active and execution should continue, `false` if cancelled.
    internal func waitInterCommandSettleIfNeeded(
        previous: SkydiveAppEvent.Command,
        next: SkydiveAppEvent.Command,
        lastExecutedAt: CFAbsoluteTime?,
        epoch: UInt64
    ) async -> Bool {
        let requiredNs = Self.interCommandSettleNs(
            previous: previous,
            next: next,
            activeModifierFlags: commandExecutor.state.activeModifierFlags
        )
        guard requiredNs > 0 else { return true }
        let elapsedNs: UInt64
        if let prevAt = lastExecutedAt {
            let deltaSec = max(0, CFAbsoluteTimeGetCurrent() - prevAt)
            elapsedNs = UInt64(min(Double(UInt64.max), deltaSec * 1_000_000_000.0))
        } else {
            elapsedNs = 0
        }
        if elapsedNs < requiredNs {
            let remainingNs = requiredNs - elapsedNs
            if let customSleep = env.postActionSleep {
                await customSleep(remainingNs)
            } else {
                _ = await Self.sleepCheckingEpoch(
                    nanoseconds: remainingNs,
                    expectedEpoch: epoch,
                    coordinator: epochCoordinator
                )
            }
            guard !Task.isCancelled, epoch == turnEpoch else { return false }
        }
        return true
    }

    internal func performPostActionSettleBeforeContinuation(epoch: UInt64) async {
        if postEnterSettleNs > 0,
           Self.shouldApplyPostEnterSettle(
               executedCommands: replyState.executedCommandEntries,
               isSpotlightContext: replyState.submittedSpotlightCommitInBatch
                   || expectedKeyboardTarget?.isSpotlight == true
           ),
           !isSpotlightVisibleForRecheck() {
            let settleNs = postEnterSettleNs
            let startedAt = CFAbsoluteTimeGetCurrent()
            let interrupted: Bool
            if let customSleep = env.postActionSleep {
                await customSleep(settleNs)
                interrupted = Task.isCancelled || epoch != turnEpoch || yieldingToPhysicalInput || executionPermit.isRevoked
            } else {
                let completed = await Self.sleepCheckingEpoch(
                    nanoseconds: settleNs,
                    expectedEpoch: epoch,
                    coordinator: epochCoordinator
                )
                interrupted = !completed || Task.isCancelled || epoch != turnEpoch || yieldingToPhysicalInput || executionPermit.isRevoked
            }
            let elapsedMs = max(0.0, (CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0)
            telemetry.logEvent("capture.post_enter_settle", fields: [
                "requested_ms": Int((Double(settleNs) / 1_000_000.0).rounded()),
                "actual_ms": Int(elapsedMs.rounded()),
                "interrupted": interrupted,
                "key": replyState.executedCommandEntries.last?.keyToken ?? "",
            ])
            return
        }

        let isRapidKeyboard = Self.isRapidKeyboardContinuation(
            executedCommands: replyState.executedCommandEntries,
            activeModifierFlags: commandExecutor.state.activeModifierFlags
        )
        if isRapidKeyboard {
            let hasTestOverrideWithoutStreamHook = (env.streamThumbnail == nil) && (
                env.captureFrame != nil
                || env.captureFrameWithWidth != nil
                || env.postActionSleep != nil
            )
            if !hasTestOverrideWithoutStreamHook {
                let coordinator = self.epochCoordinator
                let sleepFn: @Sendable (UInt64) async -> Bool
                if let customSleep = env.postActionSleep {
                    sleepFn = { ns in
                        await customSleep(ns)
                        return !Task.isCancelled && coordinator.currentEpoch == epoch
                    }
                } else {
                    sleepFn = { ns in
                        await Self.sleepCheckingEpoch(
                            nanoseconds: ns,
                            expectedEpoch: epoch,
                            coordinator: coordinator
                        )
                    }
                }

                let outcome: ScreenCaptureManager.MotionStabilizationOutcome
                if let injectedThumb = env.streamThumbnail {
                    outcome = await ScreenCaptureManager.waitForMotionStabilization(
                        baselineThumb: nil,
                        sampleThumbnail: injectedThumb,
                        nowMs: nil,
                        isCancelled: {
                            Task.isCancelled || coordinator.currentEpoch != epoch
                        },
                        sleepNs: sleepFn
                    )
                } else {
                    outcome = await ScreenCaptureManager.shared.waitForMotionStabilization(
                        targetDisplayID: currentTargetDisplayIDForStream(),
                        baselineThumb: replyState.batchBaselineThumb,
                        isCancelled: {
                            Task.isCancelled || coordinator.currentEpoch != epoch
                        },
                        sleepNs: sleepFn
                    )
                }

                if outcome.reason != .unavailable {
                    telemetry.logEvent(
                        "capture.motion_stabilized_settle",
                        fields: [
                            "reason": outcome.reason.rawValue,
                            "elapsed_ms": Int(outcome.elapsedMs.rounded()),
                            "polls": outcome.polls,
                            "saw_motion": outcome.sawMotion,
                        ]
                    )
                    return
                }
            }
        }

        let settleNs = Self.fastPostActionSettleNs
        if let customSleep = env.postActionSleep {
            await customSleep(settleNs)
        } else {
            _ = await Self.sleepCheckingEpoch(
                nanoseconds: settleNs,
                expectedEpoch: epoch,
                coordinator: epochCoordinator
            )
        }
    }

    // MARK: - Rapid Press Micro-Batch Watchdog Pacing

    public nonisolated static let defaultTransientOverlayReverifyTimeoutNs: UInt64 = 350_000_000
    public nonisolated static let transientOverlayReverifyPollIntervalNs: UInt64 = 25_000_000

    /// Waits briefly (bounded by real wall-clock monotonic deadline, epoch- & cancellation-aware)
    /// when a transient `.passiveOverlay` or `.unknown` / `PID == 0` focus state flickers so
    /// keystrokes are NEVER posted into an overlay or unowned target, resuming ONLY after confirming
    /// valid `(expectedPID, expectedWindowID)` focus.
    /// - When `expectedPID > 0`, requires matching PID and (when `expectedWindowID != nil`) exact
    ///   matching non-nil `expectedAppWindowID`.
    /// - When `expectedPID <= 0` (e.g. step 1 arrived with `PID == 0` and no cached PID), polls until
    ///   a valid non-overlay external PID (`> 0`) is confirmed, or fails closed at deadline.
    internal func waitForTransientOverlayClearIfNeeded(
        expectedPID: pid_t,
        expectedWindowID: CGWindowID?,
        initialObservation: ForegroundFocusObservation,
        epoch: UInt64
    ) async -> (confirmed: Bool, finalObservation: ForegroundFocusObservation) {
        let isConfirmed: (ForegroundFocusObservation) -> Bool = { obs in
            guard obs.rawFrontmost.pid > 0, obs.disposition != .unknown else { return false }
            if expectedPID > 0 {
                guard obs.rawFrontmost.pid == expectedPID else { return false }
                if let expWin = expectedWindowID {
                    return obs.expectedAppWindowID == expWin
                }
                return true
            }
            // No prior cached PID: require a real non-overlay external application to be confirmed.
            return obs.disposition != .passiveOverlay
                && !FocusDisposition.isPassiveOverlayCandidate(
                    bundleID: obs.rawFrontmost.bundleID,
                    name: obs.rawFrontmost.name
                )
                && !FocusDisposition.isInteractiveOrSensitiveSystemApp(
                    bundleID: obs.rawFrontmost.bundleID,
                    name: obs.rawFrontmost.name
                )
        }

        if isConfirmed(initialObservation) {
            return (true, initialObservation)
        }
        if expectedPID > 0,
           initialObservation.disposition == .interactiveOrSensitive,
           initialObservation.rawFrontmost.pid != expectedPID {
            return (false, initialObservation)
        }
        if expectedPID <= 0,
           initialObservation.rawFrontmost.pid > 0,
           FocusDisposition.isInteractiveOrSensitiveSystemApp(
               bundleID: initialObservation.rawFrontmost.bundleID,
               name: initialObservation.rawFrontmost.name
           ) {
            return (false, initialObservation)
        }

        let pollNs = Self.transientOverlayReverifyPollIntervalNs
        let timeoutNs = transientOverlayReverifyTimeoutNs
        let maxPolls = max(1, Int(timeoutNs / pollNs))
        let startMonotonic = monotonicNowProvider()
        let deadlineMonotonic = startMonotonic + (Double(timeoutNs) / 1_000_000_000.0)
        let useSimulatedClock = (env.postActionSleep != nil)
        var simulatedElapsedNs: UInt64 = 0
        var latest = initialObservation

        for attempt in 0..<maxPolls {
            guard !Task.isCancelled, epoch == turnEpoch, !yieldingToPhysicalInput else {
                return (false, latest)
            }
            if useSimulatedClock {
                if simulatedElapsedNs >= timeoutNs { break }
                if let customSleep = env.postActionSleep {
                    await customSleep(pollNs)
                }
                simulatedElapsedNs &+= pollNs
            } else {
                let remainingSec = deadlineMonotonic - monotonicNowProvider()
                if remainingSec <= 0 { break }
                let stepNs = min(pollNs, UInt64(max(1.0, remainingSec * 1_000_000_000.0)))
                let ok = await Self.sleepCheckingEpoch(
                    nanoseconds: stepNs,
                    expectedEpoch: epoch,
                    coordinator: epochCoordinator
                )
                if !ok {
                    return (false, latest)
                }
            }
            guard !Task.isCancelled, epoch == turnEpoch, !yieldingToPhysicalInput else {
                return (false, latest)
            }
            latest = observeForegroundFocusForSession(
                expectedPID: expectedPID > 0 ? expectedPID : nil,
                expectedWindowID: expectedWindowID
            )
            // Post-probe monotonic deadline check: a slow synchronous AX probe finishing past
            // the 350ms deadline must not authorize stale dispatch.
            if !useSimulatedClock && monotonicNowProvider() > deadlineMonotonic {
                return (false, latest)
            }
            if isConfirmed(latest) {
                telemetry.logEvent(
                    "focus.transient_overlay_recovered",
                    fields: [
                        "initial_disposition": initialObservation.disposition.rawValue,
                        "initial_bundle_id": initialObservation.rawFrontmost.bundleID,
                        "resolved_pid": Int(latest.rawFrontmost.pid),
                        "polls": attempt + 1,
                    ]
                )
                return (true, latest)
            }
            if expectedPID > 0,
               latest.disposition == .interactiveOrSensitive,
               latest.rawFrontmost.pid != expectedPID {
                return (false, latest)
            }
            if expectedPID <= 0,
               latest.rawFrontmost.pid > 0,
               FocusDisposition.isInteractiveOrSensitiveSystemApp(
                   bundleID: latest.rawFrontmost.bundleID,
                   name: latest.rawFrontmost.name
               ) {
                return (false, latest)
            }
        }
        return (false, latest)
    }

    /// Evaluates pre-step watchdog guards for rapid consecutive unmodified `press` bursts (>= 3 steps)
    /// and refreshes the live SCStream baseline thumbnail. Integrates 3-state `FocusDisposition`:
    /// never posts keys during passive overlay flicker or `.unknown` / `PID == 0` focus; resumes only
    /// after confirming valid PID/window focus, and immediately aborts on `.interactiveOrSensitive`.
    /// Returns `true` to execute the step, or `false` if the burst was aborted or cancelled.
    internal func prepareRapidPressBurstPreStep(
        isRapidPressStep: Bool,
        activeModFlags: CGEventFlags,
        frontBeforePID: pid_t,
        epoch: UInt64
    ) async -> Bool {
        if isRapidPressStep {
            let trackedInitialPID: pid_t = {
                if replyState.rapidPressBurstWatchdog.isActive && replyState.rapidPressBurstWatchdog.initialPID > 0 {
                    return replyState.rapidPressBurstWatchdog.initialPID
                }
                if replyState.rapidPressRunInitialPID > 0 {
                    return replyState.rapidPressRunInitialPID
                }
                return frontBeforePID
            }()
            let trackedInitialWindowID: CGWindowID? = replyState.rapidPressBurstWatchdog.isActive
                ? replyState.rapidPressBurstWatchdog.initialWindowID
                : replyState.rapidPressRunInitialWindowID

            var focusObs = observeForegroundFocusForSession(
                expectedPID: trackedInitialPID > 0 ? trackedInitialPID : nil,
                expectedWindowID: trackedInitialWindowID
            )

            if replyState.consecutiveRapidPressCount == 0 {
                // Even on step 1, NEVER skip re-verification or seed initialPID = 0 when focus is
                // a passive overlay, `.unknown`, or PID == 0 (with or without a cached external PID).
                if focusObs.rawFrontmost.pid <= 0
                    || focusObs.disposition == .passiveOverlay
                    || focusObs.disposition == .unknown {
                    let recoveryPID: pid_t = {
                        if let cached = ExternalAppTracker.shared.lastExternalApp()?.pid, cached > 0 {
                            return cached
                        }
                        if trackedInitialPID > 0,
                           !FocusDisposition.isPassiveOverlayCandidate(
                               bundleID: focusObs.rawFrontmost.bundleID,
                               name: focusObs.rawFrontmost.name
                           ) {
                            return trackedInitialPID
                        }
                        return 0
                    }()
                    let recoveryWin = recoveryPID > 0 ? currentFrontmostWindowID(forPID: recoveryPID) : nil
                    let result = await waitForTransientOverlayClearIfNeeded(
                        expectedPID: recoveryPID,
                        expectedWindowID: recoveryWin,
                        initialObservation: focusObs,
                        epoch: epoch
                    )
                    guard !Task.isCancelled, epoch == turnEpoch, !yieldingToPhysicalInput else {
                        return false
                    }
                    focusObs = result.finalObservation
                    if !result.confirmed || focusObs.rawFrontmost.pid <= 0 {
                        let queuedAhead = RapidPressBurstWatchdog.countLeadingRapidUnmodifiedPresses(
                            in: pendingCommands.map(\.command),
                            activeModifierFlags: activeModFlags
                        )
                        let decision = RapidPressBurstWatchdog.AbortDecision(
                            reason: .foregroundAppChanged,
                            abortedCount: 1 + queuedAhead,
                            executedInBurst: 0,
                            diagnostic: RapidPressBurstWatchdog.diagnosticMessage(
                                reason: .foregroundAppChanged,
                                abortedCount: 1 + queuedAhead
                            )
                        )
                        abortRapidPressBurst(decision, includesCurrentUnfiredCommand: true)
                        return false
                    }
                }
                replyState.rapidPressRunInitialPID = focusObs.rawFrontmost.pid
                replyState.rapidPressRunInitialWindowID = focusObs.expectedAppWindowID
                // Capture initial baseline reading on step 1 for live SCStream (zero side effect on
                // injected test sequences for < 3-step batches).
                replyState.rapidPressRunInitialReading = (env.streamThumbnail == nil)
                    ? currentWatchdogThumbnailReading()
                    : nil
            }

            let queuedAhead = RapidPressBurstWatchdog.countLeadingRapidUnmodifiedPresses(
                in: pendingCommands.map(\.command),
                activeModifierFlags: activeModFlags
            )
            let projectedBurstLength = replyState.consecutiveRapidPressCount + 1 + queuedAhead
            let effectiveInitialPID = replyState.rapidPressBurstWatchdog.isActive
                ? replyState.rapidPressBurstWatchdog.initialPID
                : (replyState.rapidPressRunInitialPID != 0 ? replyState.rapidPressRunInitialPID : focusObs.rawFrontmost.pid)
            let effectiveInitialWindowID = replyState.rapidPressBurstWatchdog.isActive
                ? replyState.rapidPressBurstWatchdog.initialWindowID
                : replyState.rapidPressRunInitialWindowID

            if replyState.rapidPressBurstWatchdog.isActive {
                switch replyState.rapidPressBurstWatchdog.evaluatePreStepFocus(
                    currentPID: focusObs.rawFrontmost.pid,
                    currentDisposition: focusObs.disposition,
                    currentWindowID: focusObs.expectedAppWindowID,
                    queuedPressCountIncludingCurrent: 1 + queuedAhead
                ) {
                case .proceed:
                    break
                case .abort(let preAbort):
                    abortRapidPressBurst(preAbort, includesCurrentUnfiredCommand: true)
                    return false
                case .pauseAndReverify:
                    let reverify = await waitForTransientOverlayClearIfNeeded(
                        expectedPID: effectiveInitialPID,
                        expectedWindowID: effectiveInitialWindowID,
                        initialObservation: focusObs,
                        epoch: epoch
                    )
                    guard !Task.isCancelled, epoch == turnEpoch, !yieldingToPhysicalInput else {
                        return false
                    }
                    if !reverify.confirmed {
                        let decision = RapidPressBurstWatchdog.AbortDecision(
                            reason: .foregroundAppChanged,
                            abortedCount: 1 + queuedAhead,
                            executedInBurst: replyState.rapidPressBurstWatchdog.executedSteps,
                            diagnostic: RapidPressBurstWatchdog.diagnosticMessage(
                                reason: .foregroundAppChanged,
                                abortedCount: 1 + queuedAhead
                            )
                        )
                        abortRapidPressBurst(decision, includesCurrentUnfiredCommand: true)
                        return false
                    }
                }
            } else if projectedBurstLength >= RapidPressBurstWatchdog.minimumBurstLength {
                replyState.rapidPressBurstWatchdog.beginIfNeeded(
                    initialPID: effectiveInitialPID,
                    initialReading: replyState.rapidPressRunInitialReading ?? currentWatchdogThumbnailReading(),
                    priorExecutedSteps: replyState.consecutiveRapidPressCount,
                    initialWindowID: effectiveInitialWindowID
                )
                if replyState.consecutiveRapidPressCount > 0 {
                    switch replyState.rapidPressBurstWatchdog.evaluatePreStepFocus(
                        currentPID: focusObs.rawFrontmost.pid,
                        currentDisposition: focusObs.disposition,
                        currentWindowID: focusObs.expectedAppWindowID,
                        queuedPressCountIncludingCurrent: 1 + queuedAhead
                    ) {
                    case .proceed:
                        break
                    case .abort(let decision):
                        abortRapidPressBurst(decision, includesCurrentUnfiredCommand: true)
                        return false
                    case .pauseAndReverify:
                        let reverify = await waitForTransientOverlayClearIfNeeded(
                            expectedPID: effectiveInitialPID,
                            expectedWindowID: effectiveInitialWindowID,
                            initialObservation: focusObs,
                            epoch: epoch
                        )
                        guard !Task.isCancelled, epoch == turnEpoch, !yieldingToPhysicalInput else {
                            return false
                        }
                        if !reverify.confirmed {
                            let decision = RapidPressBurstWatchdog.AbortDecision(
                                reason: .foregroundAppChanged,
                                abortedCount: 1 + queuedAhead,
                                executedInBurst: replyState.consecutiveRapidPressCount,
                                diagnostic: RapidPressBurstWatchdog.diagnosticMessage(
                                    reason: .foregroundAppChanged,
                                    abortedCount: 1 + queuedAhead
                                )
                            )
                            abortRapidPressBurst(decision, includesCurrentUnfiredCommand: true)
                            return false
                        }
                    }
                }
            }
        } else {
            replyState.rapidPressBurstWatchdog.reset()
            replyState.consecutiveRapidPressCount = 0
            replyState.rapidPressRunInitialPID = 0
            replyState.rapidPressRunInitialWindowID = nil
            replyState.rapidPressRunInitialReading = nil
        }

        // Refresh pre-command live SCStream baseline before each rapid unmodified `press` so
        // motion-stabilized early capture compares against the immediately preceding step rather
        // than a stale step-1 baseline from earlier in a multi-key burst.
        if isRapidPressStep,
           env.streamThumbnail == nil,
           env.captureFrame == nil,
           env.captureFrameWithWidth == nil,
           env.postActionSleep == nil {
            replyState.batchBaselineThumb = ScreenCaptureManager.shared.latestStreamThumbnail(
                for: currentTargetDisplayIDForStream()
            )
        }

        return true
    }

    /// Evaluates post-step micro-batch watchdog checks (Tier 1 PID/disposition change + Tier 2 2-consecutive-no-ops).
    /// Returns `true` to continue draining, or `false` if the burst was aborted.
    internal func recordRapidPressBurstPostStep(
        isRapidPressStep: Bool,
        frontAfterPID: pid_t,
        stepStartedAt: CFAbsoluteTime
    ) -> Bool {
        guard isRapidPressStep else { return true }
        replyState.consecutiveRapidPressCount += 1
        guard replyState.rapidPressBurstWatchdog.isActive else { return true }
        let remainingRapidPress = RapidPressBurstWatchdog.countLeadingRapidUnmodifiedPresses(
            in: pendingCommands.map(\.command),
            activeModifierFlags: commandExecutor.state.activeModifierFlags
        )
        let focusObs = observeForegroundFocusForSession(
            expectedPID: replyState.rapidPressBurstWatchdog.initialPID,
            expectedWindowID: replyState.rapidPressBurstWatchdog.initialWindowID
        )
        let effectivePID = focusObs.rawFrontmost.pid > 0 ? focusObs.rawFrontmost.pid : frontAfterPID
        if let abortDecision = replyState.rapidPressBurstWatchdog.recordExecutedStep(
            currentPID: effectivePID,
            currentDisposition: focusObs.disposition,
            currentWindowID: focusObs.expectedAppWindowID,
            reading: currentWatchdogThumbnailReading(),
            stepStartedAt: stepStartedAt,
            remainingQueuedPressCount: remainingRapidPress
        ) {
            abortRapidPressBurst(abortDecision)
            return false
        }
        return true
    }

    internal func abortRapidPressBurst(
        _ decision: RapidPressBurstWatchdog.AbortDecision,
        includesCurrentUnfiredCommand: Bool = false
    ) {
        let droppedPending = pendingCommands.count + (includesCurrentUnfiredCommand ? 1 : 0)
        let effectiveAbortedCount = max(decision.abortedCount, droppedPending)
        let diagnostic = RapidPressBurstWatchdog.diagnosticMessage(
            reason: decision.reason,
            abortedCount: effectiveAbortedCount
        )
        replyState.abortedBatchOnError = true
        replyState.errorDiagnostics.append(diagnostic)
        telemetry.logEvent(
            "rapid_press_burst.aborted",
            fields: [
                "reason": decision.reason.rawValue,
                "aborted_steps": effectiveAbortedCount,
                "executed_steps": decision.executedInBurst,
            ]
        )
        pendingCommands.removeAll()
    }
}
