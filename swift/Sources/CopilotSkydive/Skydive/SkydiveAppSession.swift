import CoreGraphics
import Foundation

/// Task queue, inspection, picture metadata, and `confirm` / `confirm.cancel` countdown review state machine
/// aligned 1:1 with original ChatGPT Skydive (`SkydiveAppSession`).
public final class SkydiveAppSession: @unchecked Sendable {

    public enum InputKind: String, Codable, Equatable, Sendable {
        case text
        case voice
        case frame
        case task
    }

    public struct Inspection: Equatable, Sendable {
        public let timestampMonotonic: Double
        public let summary: String
        public let snapshot: UIElementTreeTransaction.Snapshot?

        public init(timestampMonotonic: Double, summary: String, snapshot: UIElementTreeTransaction.Snapshot? = nil) {
            self.timestampMonotonic = timestampMonotonic
            self.summary = summary
            self.snapshot = snapshot
        }
    }

    public struct Picture: Equatable, Sendable {
        public let width: Int
        public let height: Int
        public let displayPointsPerPixel: Double
        public let capturedAtMonotonic: Double

        public init(width: Int, height: Int, displayPointsPerPixel: Double = 1.0, capturedAtMonotonic: Double = 0.0) {
            self.width = max(1, width)
            self.height = max(1, height)
            self.displayPointsPerPixel = max(0.1, displayPointsPerPixel)
            self.capturedAtMonotonic = capturedAtMonotonic
        }
    }

    public struct TaskItem: Equatable, Identifiable, Sendable {
        public enum Status: String, Codable, Equatable, Sendable {
            case queued
            case active
            case finished
            case dismissed
        }

        public let id: String
        public var title: String
        public var status: Status

        public init(id: String, title: String, status: Status = .queued) {
            self.id = id
            self.title = title
            self.status = status
        }
    }

    public enum ActionReviewMode: String, Codable, Equatable, Sendable {
        case softPacing = "soft_pacing"
        case hardApproval = "hard_approval"
    }

    public enum ActionReviewResolution: Equatable, Sendable {
        case approved(source: String)
        case cancelled(source: String)
        case expired
        case invalidated(reason: String)
    }

    public struct ActionReviewOutcome: Equatable, Sendable {
        public let reviewID: UUID
        public let mode: ActionReviewMode
        public let resolution: ActionReviewResolution
        public let resolvedAtMonotonic: Double
        public let turnEpoch: UInt64
        public let responseGeneration: UInt64?

        public init(
            reviewID: UUID,
            mode: ActionReviewMode,
            resolution: ActionReviewResolution,
            resolvedAtMonotonic: Double,
            turnEpoch: UInt64 = 0,
            responseGeneration: UInt64? = nil
        ) {
            self.reviewID = reviewID
            self.mode = mode
            self.resolution = resolution
            self.resolvedAtMonotonic = resolvedAtMonotonic
            self.turnEpoch = turnEpoch
            self.responseGeneration = responseGeneration
        }
    }

    public struct PendingConfirmReview: Equatable, Sendable {
        public enum Phase: String, Codable, Equatable, Sendable {
            case awaitingUser
            case elapsed
            case expired
        }

        public let id: UUID
        public var reviewID: UUID { id }
        public let turnEpoch: UInt64
        public let responseGeneration: UInt64?
        public let durationMs: Double
        public let screenPoint: CGPoint
        public var targetPoint: CGPoint { screenPoint }
        public let startedAtMonotonic: Double
        public let mode: ActionReviewMode
        public var phase: Phase
        public let ruleID: String?
        public let actionSummary: String
        public let targetBundleID: String?
        public let targetWindowID: CGWindowID?
        public var axLabelBestEffort: String?
        public let expectedAXRole: String?
        public let boundCommand: SkydiveAppEvent.Command?
        public let isPaymentOrHighTrustBoundary: Bool
        public var deadlineMonotonic: Double { startedAtMonotonic + durationMs / 1000.0 }

        public init(
            id: UUID = UUID(),
            durationMs: Double,
            screenPoint: CGPoint,
            startedAtMonotonic: Double,
            mode: ActionReviewMode = .hardApproval,
            phase: Phase = .awaitingUser,
            turnEpoch: UInt64 = 0,
            responseGeneration: UInt64? = nil,
            ruleID: String? = nil,
            actionSummary: String = "",
            targetBundleID: String? = nil,
            targetWindowID: CGWindowID? = nil,
            axLabelBestEffort: String? = nil,
            expectedAXRole: String? = nil,
            boundCommand: SkydiveAppEvent.Command? = nil,
            isPaymentOrHighTrustBoundary: Bool = false
        ) {
            self.id = id
            self.turnEpoch = turnEpoch
            self.responseGeneration = responseGeneration
            self.durationMs = durationMs
            self.screenPoint = screenPoint
            self.startedAtMonotonic = startedAtMonotonic
            self.mode = mode
            self.phase = phase
            self.ruleID = ruleID
            self.actionSummary = actionSummary
            self.targetBundleID = targetBundleID
            self.targetWindowID = targetWindowID
            self.axLabelBestEffort = axLabelBestEffort
            self.expectedAXRole = expectedAXRole
            self.boundCommand = boundCommand
            self.isPaymentOrHighTrustBoundary = isPaymentOrHighTrustBoundary
        }

        public func isPastDeadline(at nowMonotonic: Double) -> Bool {
            nowMonotonic >= deadlineMonotonic
        }

        /// Verifies that the live foreground target still matches the snapshot captured when
        /// this review was created. For `.hardApproval` (`requireWindowID == true`), `nil` or `0`
        /// `windowID` and empty `bundleID` are strictly rejected fail-closed (never wildcard-passed).
        public func matchesTarget(
            bundleID currentBundleID: String?,
            windowID currentWindowID: CGWindowID?,
            requireWindowID: Bool? = nil
        ) -> Bool {
            let strictWindow = requireWindowID ?? (mode == .hardApproval)
            if strictWindow {
                guard let expectedBundle = targetBundleID, !expectedBundle.isEmpty,
                      let actualBundle = currentBundleID, !actualBundle.isEmpty,
                      actualBundle.caseInsensitiveCompare(expectedBundle) == .orderedSame else {
                    return false
                }
                guard let expectedWindow = targetWindowID, expectedWindow != 0,
                      let actualWindow = currentWindowID, actualWindow != 0,
                      actualWindow == expectedWindow else {
                    return false
                }
                return true
            }
            if let expectedBundle = targetBundleID, !expectedBundle.isEmpty {
                guard let actualBundle = currentBundleID,
                      actualBundle.caseInsensitiveCompare(expectedBundle) == .orderedSame else {
                    return false
                }
            }
            if let expectedWindow = targetWindowID, expectedWindow != 0 {
                guard let actualWindow = currentWindowID, actualWindow == expectedWindow else {
                    return false
                }
            }
            return true
        }
    }

    public typealias PendingActionReview = PendingConfirmReview

    public enum ClaimApprovalResult: Equatable, Sendable {
        case approved(PendingConfirmReview)
        case rejected(reason: String)
    }

    /// Strict allowlist of explicit approval sources permitted to approve a `.hardApproval` review.
    public static let allowedHardApprovalSources: Set<String> = [
        "hud_approve",
        "hotkey_cmd_return",
        "final_voice"
    ]

    private let lock = NSLock()
    private var tasks: [TaskItem] = []
    private var pendingReview: PendingConfirmReview?
    private var lastReviewOutcome: ActionReviewOutcome?
    private var lastInspection: Inspection?
    private var lastPicture: Picture?

    public init() {}

    // MARK: - Task Queue (`task.activate`, `task.dismiss`, `task.finish`)

    public func enqueueTask(id: String, title: String, activateImmediately: Bool = false) {
        lock.withLock {
            if activateImmediately {
                for i in tasks.indices where tasks[i].status == .active {
                    tasks[i].status = .queued
                }
            }
            let status: TaskItem.Status = activateImmediately ? .active : .queued
            if let idx = tasks.firstIndex(where: { $0.id == id }) {
                tasks[idx].title = title
                tasks[idx].status = status
            } else {
                tasks.append(TaskItem(id: id, title: title, status: status))
            }
        }
    }

    public func allTasks() -> [TaskItem] {
        lock.withLock { tasks }
    }

    public func activeTask() -> TaskItem? {
        lock.withLock { tasks.first(where: { $0.status == .active }) }
    }

    public func handleTaskCommand(_ command: SkydiveAppEvent.Command) throws -> String {
        switch command.kind {
        case .taskActivate:
            guard let id = command.taskID, !id.isEmpty else {
                throw DesktopControlError.invalidTaskID
            }
            return try lock.withLock {
                guard let idx = tasks.firstIndex(where: { $0.id == id }) else {
                    throw DesktopControlError.invalidTaskID
                }
                for i in tasks.indices where tasks[i].status == .active {
                    tasks[i].status = .queued
                }
                tasks[idx].status = .active
                return "Activated task '\(id)'."
            }

        case .taskDismiss:
            guard let id = command.taskID, !id.isEmpty else {
                throw DesktopControlError.invalidTaskID
            }
            return try lock.withLock {
                guard let idx = tasks.firstIndex(where: { $0.id == id }) else {
                    throw DesktopControlError.invalidTaskID
                }
                tasks[idx].status = .dismissed
                return "Dismissed task '\(id)'."
            }

        case .taskFinish:
            return try lock.withLock {
                let targetIdx: Int?
                if let id = command.taskID, !id.isEmpty {
                    targetIdx = tasks.firstIndex(where: { $0.id == id })
                } else {
                    targetIdx = tasks.firstIndex(where: { $0.status == .active })
                }
                guard let idx = targetIdx else {
                    throw DesktopControlError.invalidTaskID
                }
                let finishedID = tasks[idx].id
                tasks[idx].status = .finished
                if let nextIdx = tasks.firstIndex(where: { $0.status == .queued }) {
                    tasks[nextIdx].status = .active
                    return "Finished task '\(finishedID)'; activated next task '\(tasks[nextIdx].id)'."
                }
                return "Finished task '\(finishedID)'."
            }

        default:
            throw DesktopControlError.invalidCommandArgument("Not a task command: \(command.kind.rawValue)")
        }
    }

    public func taskSummaryLine() -> String? {
        lock.withLock {
            let open = tasks.filter { $0.status == .active || $0.status == .queued }
            guard !open.isEmpty else { return nil }
            let active = open.first(where: { $0.status == .active })
            let queuedCount = open.filter { $0.status == .queued }.count
            if let active {
                return "active=\(active.id) (\"\(active.title)\"), queued=\(queuedCount)"
            }
            return "queued=\(queuedCount)"
        }
    }

    // MARK: - Confirm Review State Machine (`confirm` / `confirm.cancel`)

    public var currentPendingReview: PendingConfirmReview? {
        lock.withLock { pendingReview }
    }

    public var latestReviewOutcome: ActionReviewOutcome? {
        lock.withLock { lastReviewOutcome }
    }

    public func startConfirmReview(
        durationMs: Double,
        screenPoint: CGPoint,
        mode: ActionReviewMode = .hardApproval,
        turnEpoch: UInt64 = 0,
        responseGeneration: UInt64? = nil,
        ruleID: String? = nil,
        actionSummary: String = "",
        targetBundleID: String? = nil,
        targetWindowID: CGWindowID? = nil,
        axLabelBestEffort: String? = nil,
        expectedAXRole: String? = nil,
        boundCommand: SkydiveAppEvent.Command? = nil,
        isPaymentOrHighTrustBoundary: Bool = false,
        nowMonotonic: Double = ProcessInfo.processInfo.systemUptime
    ) throws -> PendingConfirmReview {
        guard durationMs.isFinite, durationMs > 0 else {
            throw DesktopControlError.confirmRequiresPositiveDuration
        }
        return try lock.withLock {
            if let existing = pendingReview {
                let isLive = existing.phase == .awaitingUser && !existing.isPastDeadline(at: nowMonotonic)
                if isLive {
                    throw DesktopControlError.reviewPending
                }
                // Stale/expired/elapsed prior review must not wedge a fresh confirm request.
                let priorResolution: ActionReviewResolution = (existing.mode == .hardApproval)
                    ? .expired
                    : .approved(source: "soft_pacing_elapsed")
                recordTerminalOutcomeIfUnrecordedLocked(
                    review: existing,
                    resolution: priorResolution,
                    at: nowMonotonic
                )
                pendingReview = nil
            }
            let review = PendingConfirmReview(
                durationMs: durationMs,
                screenPoint: screenPoint,
                startedAtMonotonic: nowMonotonic,
                mode: mode,
                phase: .awaitingUser,
                turnEpoch: turnEpoch,
                responseGeneration: responseGeneration,
                ruleID: ruleID,
                actionSummary: actionSummary,
                targetBundleID: targetBundleID,
                targetWindowID: targetWindowID,
                axLabelBestEffort: axLabelBestEffort,
                expectedAXRole: expectedAXRole,
                boundCommand: boundCommand,
                isPaymentOrHighTrustBoundary: isPaymentOrHighTrustBoundary
            )
            pendingReview = review
            return review
        }
    }

    /// Attaches a best-effort ≤15ms AX label to the currently active review iff its `id` still matches.
    @discardableResult
    public func updateAXLabelBestEffort(_ label: String, for reviewID: UUID) -> Bool {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return lock.withLock {
            guard var review = pendingReview, review.id == reviewID else { return false }
            review.axLabelBestEffort = trimmed
            pendingReview = review
            return true
        }
    }

    /// Atomically verifies and claims approval for `expectedReviewID` at-most-once.
    /// - Enforces review ID match (prevents double-click duplicate dispatch or stale callback leaks).
    /// - For `.hardApproval`, enforces explicit approval source, non-expired deadline, optional `turnEpoch`
    ///   match, and optional `(targetBundleID, targetWindowID)` target snapshot binding. Any target or turn
    ///   drift invalidates the review immediately and fails closed.
    public func claimApprovedReview(
        expectedReviewID: UUID,
        source: String = "hud_approve",
        expectedTurnEpoch: UInt64? = nil,
        currentTargetBundleID: String? = nil,
        currentTargetWindowID: CGWindowID? = nil,
        verifyTargetSnapshot: Bool = false,
        nowMonotonic: Double = ProcessInfo.processInfo.systemUptime
    ) -> ClaimApprovalResult {
        lock.withLock {
            guard var review = pendingReview else {
                return .rejected(reason: "no_pending_review")
            }
            guard review.id == expectedReviewID else {
                return .rejected(reason: "review_id_mismatch")
            }
            let normalizedSource = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if review.mode == .hardApproval {
                guard Self.allowedHardApprovalSources.contains(normalizedSource) else {
                    return .rejected(reason: "non_explicit_approval_source")
                }
                if review.phase == .expired || review.isPastDeadline(at: nowMonotonic) {
                    review.phase = .expired
                    pendingReview = review
                    recordTerminalOutcomeIfUnrecordedLocked(
                        review: review,
                        resolution: .expired,
                        at: nowMonotonic
                    )
                    return .rejected(reason: "expired")
                }
                if let expectedTurnEpoch, review.turnEpoch != 0, review.turnEpoch != expectedTurnEpoch {
                    pendingReview = nil
                    recordTerminalOutcomeIfUnrecordedLocked(
                        review: review,
                        resolution: .invalidated(reason: "turn_changed"),
                        at: nowMonotonic
                    )
                    return .rejected(reason: "turn_changed")
                }
                if verifyTargetSnapshot && !review.matchesTarget(
                    bundleID: currentTargetBundleID,
                    windowID: currentTargetWindowID,
                    requireWindowID: true
                ) {
                    pendingReview = nil
                    recordTerminalOutcomeIfUnrecordedLocked(
                        review: review,
                        resolution: .invalidated(reason: "target_changed"),
                        at: nowMonotonic
                    )
                    return .rejected(reason: "target_changed")
                }
            }
            pendingReview = nil
            recordTerminalOutcomeIfUnrecordedLocked(
                review: review,
                resolution: .approved(source: source),
                at: nowMonotonic
            )
            return .approved(review)
        }
    }

    /// Evaluates deadline transitions on the active review without silently allowing `.hardApproval`
    /// execution. Returns the updated review if one remains tracked.
    @discardableResult
    public func evaluatePendingReview(
        nowMonotonic: Double = ProcessInfo.processInfo.systemUptime
    ) -> PendingConfirmReview? {
        lock.withLock {
            guard var review = pendingReview else { return nil }
            if review.phase == .awaitingUser && review.isPastDeadline(at: nowMonotonic) {
                switch review.mode {
                case .hardApproval:
                    review.phase = .expired
                    pendingReview = review
                    recordTerminalOutcomeIfUnrecordedLocked(
                        review: review,
                        resolution: .expired,
                        at: nowMonotonic
                    )
                case .softPacing:
                    review.phase = .elapsed
                    pendingReview = review
                }
            }
            return review
        }
    }

    /// Guard called before executing interactive desktop commands while a review is active.
    /// - `.hardApproval` is strictly fail-closed: expiry transitions to `.expired` and throws
    ///   `DesktopControlError.reviewExpired` until explicitly cancelled, invalidated, or superseded.
    /// - `.softPacing` transitions cleanly through `.elapsed` once the countdown finishes.
    public func ensureNoPendingReview(nowMonotonic: Double = ProcessInfo.processInfo.systemUptime) throws {
        try lock.withLock {
            guard var review = pendingReview else { return }
            switch review.mode {
            case .hardApproval:
                if review.phase == .expired || review.isPastDeadline(at: nowMonotonic) {
                    review.phase = .expired
                    pendingReview = review
                    recordTerminalOutcomeIfUnrecordedLocked(
                        review: review,
                        resolution: .expired,
                        at: nowMonotonic
                    )
                    throw DesktopControlError.reviewExpired
                }
                throw DesktopControlError.reviewPending

            case .softPacing:
                if review.phase == .elapsed || review.isPastDeadline(at: nowMonotonic) {
                    pendingReview = nil
                    recordTerminalOutcomeIfUnrecordedLocked(
                        review: review,
                        resolution: .approved(source: "soft_pacing_elapsed"),
                        at: nowMonotonic
                    )
                    return
                }
                throw DesktopControlError.reviewPending
            }
        }
    }

    /// Explicitly approves the pending review bound to `expectedReviewID` (e.g. user clicked
    /// Approve or pressed `⌘↩` / `Tab`). Requires a non-optional `UUID` so stale callbacks can never
    /// omit review identity and accidentally approve a replacement review.
    /// Fail-closed for expired `.hardApproval` reviews and target/turn drift: returns `false`.
    @discardableResult
    public func approvePendingReview(
        expectedReviewID: UUID,
        source: String = "hud_approve",
        expectedTurnEpoch: UInt64? = nil,
        currentTargetBundleID: String? = nil,
        currentTargetWindowID: CGWindowID? = nil,
        verifyTargetSnapshot: Bool = false,
        nowMonotonic: Double = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        if case .approved = claimApprovedReview(
            expectedReviewID: expectedReviewID,
            source: source,
            expectedTurnEpoch: expectedTurnEpoch,
            currentTargetBundleID: currentTargetBundleID,
            currentTargetWindowID: currentTargetWindowID,
            verifyTargetSnapshot: verifyTargetSnapshot,
            nowMonotonic: nowMonotonic
        ) {
            return true
        }
        return false
    }

    /// Cancels the pending review bound to `expectedReviewID` (e.g. explicit user cancel callback).
    /// Preserves any already-recorded terminal resolution (e.g., `.expired`) rather than overwriting it.
    @discardableResult
    public func cancelPendingReview(
        expectedReviewID: UUID,
        source: String = "command",
        nowMonotonic: Double = ProcessInfo.processInfo.systemUptime
    ) -> String {
        lock.withLock {
            cancelPendingReviewLocked(
                expectedReviewID: expectedReviewID,
                source: source,
                nowMonotonic: nowMonotonic
            )
        }
    }

    /// Cancels whichever review is currently active without a bound review ID.
    /// Intended strictly for model-issued `confirm.cancel` commands and session teardown.
    @discardableResult
    public func cancelActiveReview(
        source: String = "command",
        nowMonotonic: Double = ProcessInfo.processInfo.systemUptime
    ) -> String {
        lock.withLock {
            cancelPendingReviewLocked(
                expectedReviewID: nil,
                source: source,
                nowMonotonic: nowMonotonic
            )
        }
    }

    private func cancelPendingReviewLocked(
        expectedReviewID: UUID?,
        source: String,
        nowMonotonic: Double
    ) -> String {
        guard let review = pendingReview else {
            return "No pending review to cancel."
        }
        if let expectedReviewID, review.id != expectedReviewID {
            return "Pending review ID mismatch; ignored stale cancel."
        }
        pendingReview = nil
        let resolution: ActionReviewResolution = (
            review.mode == .hardApproval && (review.phase == .expired || review.isPastDeadline(at: nowMonotonic))
        ) ? .expired : .cancelled(source: source)
        recordTerminalOutcomeIfUnrecordedLocked(
            review: review,
            resolution: resolution,
            at: nowMonotonic
        )
        return "Cancelled pending review."
    }

    /// Invalidates any leftover pending review across turn boundaries (normal completion,
    /// turn failure, silent turn swap, interruption, or steering redirect).
    /// Preserves any already-recorded terminal resolution (e.g., `.expired`) rather than overwriting it.
    @discardableResult
    public func invalidatePendingReview(
        reason: String,
        nowMonotonic: Double = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        lock.withLock {
            guard let review = pendingReview else { return false }
            pendingReview = nil
            let resolution: ActionReviewResolution = (
                review.mode == .hardApproval && (review.phase == .expired || review.isPastDeadline(at: nowMonotonic))
            ) ? .expired : .invalidated(reason: reason)
            recordTerminalOutcomeIfUnrecordedLocked(
                review: review,
                resolution: resolution,
                at: nowMonotonic
            )
            return true
        }
    }

    private func recordTerminalOutcomeIfUnrecordedLocked(
        review: PendingConfirmReview,
        resolution: ActionReviewResolution,
        at nowMonotonic: Double
    ) {
        guard lastReviewOutcome?.reviewID != review.id else { return }
        lastReviewOutcome = ActionReviewOutcome(
            reviewID: review.id,
            mode: review.mode,
            resolution: resolution,
            resolvedAtMonotonic: nowMonotonic,
            turnEpoch: review.turnEpoch,
            responseGeneration: review.responseGeneration
        )
    }

    // MARK: - Inspection & Picture State

    public func recordInspection(_ inspection: Inspection) {
        lock.withLock { lastInspection = inspection }
    }

    public func latestInspection() -> Inspection? {
        lock.withLock { lastInspection }
    }

    public func recordPicture(_ picture: Picture) {
        lock.withLock { lastPicture = picture }
    }

    public func latestPicture() -> Picture? {
        lock.withLock { lastPicture }
    }
}
