import CoreGraphics
import Foundation

/// Lightweight two-tier watchdog guarding speculative rapid unmodified `press` bursts
/// (`>= 3` consecutive unmodified `press` steps in a batch):
/// - **Tier 1 (1-step immediate abort)**: aborts remaining queued `press` steps the moment
///   the frontmost external app PID changes mid-burst.
/// - **Tier 2 (2-consecutive-no-ops abort)**: when a 32×20 luma thumbnail provider is available,
///   tracks local `max-block diff` (`ScreenCaptureManager.thumbnailMaxBlockMAD`) across burst steps
///   and aborts remaining queued `press` steps after 2 consecutive no-ops (`maxBlockDiff < noOpThreshold`).
public struct RapidPressBurstWatchdog: Sendable {
    /// Minimum consecutive rapid unmodified `press` count in a burst before the watchdog activates.
    public static let minimumBurstLength: Int = 3
    /// Local `4×4` `max-block diff` below this threshold is classified as a visual no-op.
    public static let defaultNoOpThreshold: Double = 3.5
    /// Consecutive visual no-ops required before aborting remaining queued `press` steps.
    public static let defaultMaxConsecutiveNoOps: Int = 2
    /// Minimum elapsed seconds without a new `SCStream` sequence tick before treating silence
    /// from the 15 fps damage-driven stream as a visual no-op (95 ms tolerates 60 Hz 5-vsync
    /// 83.3 ms delivery jitter without false aborts).
    public static let defaultStreamNoDamageIntervalSeconds: TimeInterval = 0.095

    public enum AbortReason: String, Equatable, Sendable {
        case foregroundAppChanged = "foreground_app_changed"
        case consecutiveVisualNoOps = "consecutive_visual_no_ops"
    }

    /// Pre-step focus evaluation result integrating 3-state `FocusDisposition` (Issue #74).
    public enum PreStepFocusAction: Equatable, Sendable {
        case proceed
        /// Do NOT post a key yet; pause briefly and re-verify original PID/window focus.
        case pauseAndReverify(FocusDisposition)
        case abort(AbortDecision)
    }

    public struct ThumbnailReading: Equatable, Sendable {
        public let thumbnail: [UInt8]
        /// Optional monotonic frame sequence from `SCStream`. When `nil` (e.g. direct unit-test hook),
        /// every reading is treated as an independent fresh observation for the current step.
        public let sequence: UInt64?
        public let timestamp: CFAbsoluteTime

        public init(
            thumbnail: [UInt8],
            sequence: UInt64? = nil,
            timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
        ) {
            self.thumbnail = thumbnail
            self.sequence = sequence
            self.timestamp = timestamp
        }
    }

    public struct AbortDecision: Equatable, Sendable {
        public let reason: AbortReason
        public let abortedCount: Int
        public let executedInBurst: Int
        public let diagnostic: String

        public init(
            reason: AbortReason,
            abortedCount: Int,
            executedInBurst: Int,
            diagnostic: String
        ) {
            self.reason = reason
            self.abortedCount = abortedCount
            self.executedInBurst = executedInBurst
            self.diagnostic = diagnostic
        }
    }

    public let noOpThreshold: Double
    public let maxConsecutiveNoOps: Int
    public let streamNoDamageIntervalSeconds: TimeInterval

    public private(set) var isActive: Bool = false
    public private(set) var initialPID: pid_t = 0
    public private(set) var initialWindowID: CGWindowID? = nil
    public private(set) var executedSteps: Int = 0
    public private(set) var consecutiveNoOps: Int = 0
    public private(set) var lastMaxBlockMAD: Double? = nil

    private var lastEvaluatedThumb: [UInt8]? = nil
    private var lastEvaluatedSequence: UInt64? = nil
    private var lastEvaluatedAt: CFAbsoluteTime = 0
    private var pendingAbortReason: AbortReason? = nil

    public init(
        noOpThreshold: Double = defaultNoOpThreshold,
        maxConsecutiveNoOps: Int = defaultMaxConsecutiveNoOps,
        streamNoDamageIntervalSeconds: TimeInterval = defaultStreamNoDamageIntervalSeconds
    ) {
        self.noOpThreshold = max(0.0, noOpThreshold)
        self.maxConsecutiveNoOps = max(1, maxConsecutiveNoOps)
        self.streamNoDamageIntervalSeconds = max(0.0, streamNoDamageIntervalSeconds)
    }

    public mutating func reset() {
        isActive = false
        initialPID = 0
        initialWindowID = nil
        executedSteps = 0
        consecutiveNoOps = 0
        lastMaxBlockMAD = nil
        lastEvaluatedThumb = nil
        lastEvaluatedSequence = nil
        lastEvaluatedAt = 0
        pendingAbortReason = nil
    }

    /// Starts tracking a burst when not yet active.
    public mutating func beginIfNeeded(
        initialPID: pid_t,
        initialReading: ThumbnailReading?,
        priorExecutedSteps: Int = 0,
        now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent(),
        initialWindowID: CGWindowID? = nil
    ) {
        guard !isActive else { return }
        isActive = true
        self.initialPID = initialPID
        self.initialWindowID = initialWindowID
        executedSteps = max(0, priorExecutedSteps)
        consecutiveNoOps = 0
        lastMaxBlockMAD = nil
        lastEvaluatedThumb = initialReading?.thumbnail
        lastEvaluatedSequence = initialReading?.sequence
        lastEvaluatedAt = now
        pendingAbortReason = nil
    }

    /// Pre-step focus evaluation honoring 3-state `FocusDisposition` (Issue #74):
    /// - `.interactiveOrSensitive` on a shifted PID aborts immediately.
    /// - `.passiveOverlay` or `.unknown` (or PID <= 0) pauses key dispatch until original
    ///   PID/window focus is confirmed restored (caller aborts fail-safely if unconfirmed).
    public mutating func evaluatePreStepFocus(
        currentPID: pid_t,
        currentDisposition: FocusDisposition,
        currentWindowID: CGWindowID? = nil,
        queuedPressCountIncludingCurrent: Int
    ) -> PreStepFocusAction {
        guard isActive, executedSteps > 0, queuedPressCountIncludingCurrent > 0 else { return .proceed }
        let totalBurst = executedSteps + queuedPressCountIncludingCurrent
        guard totalBurst >= Self.minimumBurstLength else { return .proceed }

        if let reason = pendingAbortReason {
            return .abort(makeAbortDecision(reason: reason, abortedCount: queuedPressCountIncludingCurrent))
        }

        if initialPID <= 0 || currentPID <= 0 {
            return .pauseAndReverify(.unknown)
        }

        if currentPID != initialPID {
            switch currentDisposition {
            case .passiveOverlay:
                return .pauseAndReverify(.passiveOverlay)
            case .unknown:
                return .pauseAndReverify(.unknown)
            case .interactiveOrSensitive:
                pendingAbortReason = .foregroundAppChanged
                return .abort(makeAbortDecision(reason: .foregroundAppChanged, abortedCount: queuedPressCountIncludingCurrent))
            }
        }

        if let expectedWin = initialWindowID {
            guard let currentWin = currentWindowID else {
                // Known original window disappeared / unreadable: must re-verify, never assume match.
                return .pauseAndReverify(.unknown)
            }
            if currentWin != expectedWin {
                pendingAbortReason = .foregroundAppChanged
                return .abort(makeAbortDecision(reason: .foregroundAppChanged, abortedCount: queuedPressCountIncludingCurrent))
            }
        }

        if currentDisposition == .unknown {
            return .pauseAndReverify(.unknown)
        }

        return .proceed
    }

    /// Pre-step check for streaming batches where later `press` steps arrive in subsequent chunks:
    /// aborts before firing step `k` if a prior step already triggered a burst abort condition or if
    /// the foreground PID already shifted to an interactive/sensitive app.
    public mutating func checkPreStepAbort(
        currentPID: pid_t,
        currentDisposition: FocusDisposition = .interactiveOrSensitive,
        currentWindowID: CGWindowID? = nil,
        queuedPressCountIncludingCurrent: Int
    ) -> AbortDecision? {
        switch evaluatePreStepFocus(
            currentPID: currentPID,
            currentDisposition: currentDisposition,
            currentWindowID: currentWindowID,
            queuedPressCountIncludingCurrent: queuedPressCountIncludingCurrent
        ) {
        case .abort(let decision):
            return decision
        case .proceed, .pauseAndReverify:
            return nil
        }
    }

    /// Records a completed rapid unmodified `press` step and returns an `AbortDecision` when
    /// remaining queued `press` steps in a `>= 3` step burst must be aborted immediately.
    /// Pass `stepStartedAt` so lagging `SCStream` frames rendered before this keystroke started
    /// sync the baseline without falsely incrementing `consecutiveNoOps`.
    public mutating func recordExecutedStep(
        currentPID: pid_t,
        currentDisposition: FocusDisposition = .interactiveOrSensitive,
        currentWindowID: CGWindowID? = nil,
        reading: ThumbnailReading?,
        stepStartedAt: CFAbsoluteTime? = nil,
        now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent(),
        remainingQueuedPressCount: Int
    ) -> AbortDecision? {
        guard isActive else { return nil }
        executedSteps += 1
        let totalBurst = executedSteps + max(0, remainingQueuedPressCount)

        // Tier 1: 1-step immediate abort on interactive/sensitive foreground app PID or window change.
        // Passive overlays and `.unknown` defer to the pre-step pause/re-verify gate (never posting keys
        // during flicker, and aborting fail-safely if original focus is not confirmed).
        if initialPID > 0 && currentPID > 0 && currentPID != initialPID {
            switch currentDisposition {
            case .interactiveOrSensitive:
                pendingAbortReason = .foregroundAppChanged
                if remainingQueuedPressCount > 0 && totalBurst >= Self.minimumBurstLength {
                    return makeAbortDecision(reason: .foregroundAppChanged, abortedCount: remainingQueuedPressCount)
                }
                return nil
            case .passiveOverlay, .unknown:
                return nil
            }
        }
        if let expectedWin = initialWindowID, let currentWin = currentWindowID, currentWin != expectedWin {
            pendingAbortReason = .foregroundAppChanged
            if remainingQueuedPressCount > 0 && totalBurst >= Self.minimumBurstLength {
                return makeAbortDecision(reason: .foregroundAppChanged, abortedCount: remainingQueuedPressCount)
            }
            return nil
        }

        // Tier 2: 2-consecutive-no-ops abort via local 4×4 max-block diff on 32×20 luma thumbnails.
        if let reading {
            if let prevThumb = lastEvaluatedThumb {
                let hasDistinctSequence: Bool
                if let seq = reading.sequence, let prevSeq = lastEvaluatedSequence {
                    hasDistinctSequence = (seq != prevSeq)
                } else {
                    hasDistinctSequence = true
                }

                if hasDistinctSequence {
                    let diff = ScreenCaptureManager.thumbnailMaxBlockMAD(reading.thumbnail, prevThumb)
                    lastMaxBlockMAD = diff
                    lastEvaluatedThumb = reading.thumbnail
                    lastEvaluatedSequence = reading.sequence
                    lastEvaluatedAt = now

                    let isLaggingPreStepFrame = (reading.sequence != nil)
                        && (stepStartedAt.map { reading.timestamp < $0 } ?? false)
                    if diff >= noOpThreshold {
                        consecutiveNoOps = 0
                    } else if !isLaggingPreStepFrame {
                        consecutiveNoOps += 1
                    }
                } else if (now - lastEvaluatedAt) >= streamNoDamageIntervalSeconds {
                    // Damage-driven SCStream stayed silent across a full frame interval: count as no-op.
                    lastMaxBlockMAD = 0.0
                    lastEvaluatedAt = now
                    consecutiveNoOps += 1
                }
            } else {
                lastEvaluatedThumb = reading.thumbnail
                lastEvaluatedSequence = reading.sequence
                lastEvaluatedAt = now
            }

            if consecutiveNoOps >= maxConsecutiveNoOps {
                pendingAbortReason = .consecutiveVisualNoOps
                if remainingQueuedPressCount > 0 && totalBurst >= Self.minimumBurstLength {
                    return makeAbortDecision(
                        reason: .consecutiveVisualNoOps,
                        abortedCount: remainingQueuedPressCount
                    )
                }
            }
        }

        return nil
    }

    /// Counts how many leading commands in `commands` form a contiguous rapid unmodified `press` run.
    public static func countLeadingRapidUnmodifiedPresses(
        in commands: [SkydiveAppEvent.Command],
        activeModifierFlags: CGEventFlags = []
    ) -> Int {
        var count = 0
        for cmd in commands {
            if DesktopInput.isRapidUnmodifiedPress(cmd, activeModifierFlags: activeModifierFlags) {
                count += 1
            } else {
                break
            }
        }
        return count
    }

    public static func diagnosticMessage(reason: AbortReason, abortedCount: Int) -> String {
        let noun = abortedCount == 1 ? "step" : "steps"
        switch reason {
        case .foregroundAppChanged:
            return "Aborted remaining \(abortedCount) queued press \(noun): foreground app changed"
        case .consecutiveVisualNoOps:
            return "Aborted remaining \(abortedCount) queued press \(noun): 2 consecutive steps had no visible screen change"
        }
    }

    private func makeAbortDecision(reason: AbortReason, abortedCount: Int) -> AbortDecision {
        AbortDecision(
            reason: reason,
            abortedCount: abortedCount,
            executedInBurst: executedSteps,
            diagnostic: Self.diagnosticMessage(reason: reason, abortedCount: abortedCount)
        )
    }
}
