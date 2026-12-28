import CoreGraphics
import Foundation

/// Acoustic admission and explicit control are local. The next normal model round, not a
/// second classifier, resolves the meaning of an accepted follow-up.
struct VoiceRouter {
    enum Decision: Equatable {
        case ignore(reason: String)
        case brake, merge, steer
    }

    let policy: ActiveTurnBargeInGuard

    func route(_ text: String, metrics: SpeechUtteranceMetrics?, unacted: Bool) -> Decision {
        let segments = ActiveTurnBargeInGuard.normalizedSegments(from: text)
        let brake = ActiveTurnBargeInGuard.isStandaloneBrake(segments)
        if case .ignore(let reason) = policy.evaluate(
            segments: segments,
            peakRMS: metrics?.peakRMS,
            isBrake: brake
        ) {
            return .ignore(reason: reason)
        }
        if brake { return .brake }
        return unacted ? .merge : .steer
    }

    /// A partial hypothesis may only revoke active work; a matching revised Final can still
    /// supply a replacement goal.
    func shouldBrakePartial(_ text: String, metrics: SpeechUtteranceMetrics?) -> Bool {
        guard policy.allowsBasePeak(metrics?.peakRMS) else { return false }
        return ActiveTurnBargeInGuard.isStandaloneBrake(
            ActiveTurnBargeInGuard.normalizedSegments(from: text)
        )
    }
}

/// Delivery is tentative until the matching response generation commits its input in response
/// history (`.responseDone` / `.responseIncomplete`). Superseding an unanswered continuation
/// rolls that request back out of model history, so unacknowledged steering text stays preserved.
struct SteeringInbox {
    struct Item: Equatable {
        let id: String
        let text: String
    }

    private(set) var pending: [Item] = []
    private(set) var inFlight: [Item] = []
    private(set) var inFlightGeneration: UInt64?
    private var seen = Set<String>()
    var isEmpty: Bool { pending.isEmpty && inFlight.isEmpty }
    var hasSteered: Bool { !seen.isEmpty }

    mutating func enqueue(_ item: Item) -> Bool {
        guard seen.insert(item.id).inserted else { return false }
        pending.append(item)
        return true
    }

    mutating func deliver(forGeneration generation: UInt64? = nil) -> [Item] {
        guard !pending.isEmpty else { return [] }
        inFlight.append(contentsOf: pending)
        pending.removeAll()
        inFlightGeneration = generation
        return inFlight
    }

    @discardableResult
    mutating func acknowledge(forGeneration generation: UInt64? = nil) -> String? {
        guard !inFlight.isEmpty else { return nil }
        if let expected = inFlightGeneration, let generation, expected != generation {
            return nil
        }
        defer {
            inFlight.removeAll()
            inFlightGeneration = nil
        }
        return inFlight.map(\.text).joined(separator: "\n")
    }
}

/// Single entry in the per-turn `EffectLedger` distinguishing confirmed executed actions from
/// failed, cancelled/unexecuted, or partially-dispatched unknown-outcome actions.
struct EffectLedgerEntry: Sendable, Equatable {
    enum Status: String, Sendable, Equatable {
        case confirmedExecuted = "executed"
        case failed = "failed"
        case cancelledUnexecuted = "cancelled_unexecuted"
        case dispatchedOutcomeUnknown = "dispatched_outcome_unknown"
    }

    let description: String
    let isExternalAction: Bool
    let isVisualAction: Bool
    let status: Status
}

/// Structured per-turn action ledger. Only confirmed effects are evidence of execution;
/// prevented or cancelled commands never masquerade as executed, and interrupted multi-step
/// actions are explicitly marked `dispatchedOutcomeUnknown`.
/// Confirmed executions and uncertain dispatches are stored independently from
/// `cancelledUnexecuted`'s eviction cap so cancelled commands can never evict an executed
/// or uncertain dispatch receipt.
struct EffectLedger: Sendable, Equatable {
    static let defaultMaxEntriesPerBucket: Int = 24

    let maxEntriesPerBucket: Int
    private(set) var confirmedEntries: [EffectLedgerEntry] = []
    private(set) var unknownOutcomeEntries: [EffectLedgerEntry] = []
    private(set) var failedEntries: [EffectLedgerEntry] = []
    private(set) var cancelledEntries: [EffectLedgerEntry] = []
    private(set) var confirmedCount: Int = 0
    private(set) var cancelledCount: Int = 0
    var executingExternalAction: Bool = false

    init(maxEntriesPerBucket: Int = EffectLedger.defaultMaxEntriesPerBucket) {
        self.maxEntriesPerBucket = max(1, maxEntriesPerBucket)
    }

    var isEmpty: Bool {
        confirmedEntries.isEmpty
            && unknownOutcomeEntries.isEmpty
            && failedEntries.isEmpty
            && cancelledEntries.isEmpty
            && confirmedCount == 0
            && cancelledCount == 0
    }

    var count: Int { confirmedCount }

    /// True if any external OS action is executing, confirmed executed, or dispatched with unknown outcome.
    var hasExternalSideEffect: Bool {
        executingExternalAction
            || confirmedEntries.contains(where: \.isExternalAction)
            || unknownOutcomeEntries.contains(where: \.isExternalAction)
    }

    var confirmedExecutedDescriptions: [String] {
        confirmedEntries.map(\.description)
    }

    var confirmedExternalDescriptions: [String] {
        confirmedEntries.filter(\.isExternalAction).map(\.description)
    }

    var failedDescriptions: [String] {
        failedEntries.map(\.description)
    }

    var cancelledDescriptions: [String] {
        cancelledEntries.map(\.description)
    }

    var unknownOutcomeDescriptions: [String] {
        unknownOutcomeEntries.map(\.description)
    }

    var interruptedExternalSummary: String? {
        var parts = Array(confirmedExternalDescriptions.suffix(5))
        for unknown in unknownOutcomeDescriptions.suffix(3) {
            parts.append("unknown outcome: \(unknown)")
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: ", ")
    }

    mutating func recordExecuted(_ description: String, isExternalAction: Bool, isVisualAction: Bool) {
        confirmedCount += 1
        append(
            EffectLedgerEntry(
                description: sanitize(description),
                isExternalAction: isExternalAction,
                isVisualAction: isVisualAction,
                status: .confirmedExecuted
            ),
            to: &confirmedEntries
        )
    }

    mutating func recordFailed(_ description: String, isExternalAction: Bool, isVisualAction: Bool) {
        append(
            EffectLedgerEntry(
                description: sanitize(description),
                isExternalAction: isExternalAction,
                isVisualAction: isVisualAction,
                status: .failed
            ),
            to: &failedEntries
        )
    }

    mutating func recordCancelled(_ description: String, isExternalAction: Bool, isVisualAction: Bool) {
        cancelledCount += 1
        append(
            EffectLedgerEntry(
                description: sanitize(description),
                isExternalAction: isExternalAction,
                isVisualAction: isVisualAction,
                status: .cancelledUnexecuted
            ),
            to: &cancelledEntries
        )
    }

    mutating func recordDispatchedOutcomeUnknown(
        _ description: String,
        isExternalAction: Bool,
        isVisualAction: Bool
    ) {
        append(
            EffectLedgerEntry(
                description: sanitize(description),
                isExternalAction: isExternalAction,
                isVisualAction: isVisualAction,
                status: .dispatchedOutcomeUnknown
            ),
            to: &unknownOutcomeEntries
        )
    }

    var summary: String {
        let confirmed = Array(confirmedExecutedDescriptions.suffix(8))
        let unknown = Array(unknownOutcomeDescriptions.suffix(6))
        let failed = Array(failedDescriptions.suffix(6))
        let cancelled = Array(cancelledDescriptions.suffix(6))
        var parts: [String] = [
            "Confirmed executed (\(confirmedCount)): \(confirmed.isEmpty ? "none" : confirmed.joined(separator: "; "))"
        ]
        if !unknown.isEmpty {
            parts.append(
                "Dispatched outcome unknown (inspect fresh screen before acting): \(unknown.joined(separator: "; "))"
            )
        }
        if !failed.isEmpty {
            parts.append("Failed: \(failed.joined(separator: "; "))")
        }
        if cancelledCount > 0 {
            let detail = cancelled.isEmpty ? "" : " (\(cancelled.joined(separator: "; ")))"
            parts.append("Cancelled/unexecuted: \(cancelledCount)\(detail)")
        } else {
            parts.append("Cancelled/unexecuted: 0")
        }
        return "[EffectLedger] " + parts.joined(separator: ". ") + ". Only confirmed effects are evidence of execution."
    }

    private func sanitize(_ description: String) -> String {
        String(description.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
    }

    private func append(_ entry: EffectLedgerEntry, to bucket: inout [EffectLedgerEntry]) {
        guard !entry.description.isEmpty else { return }
        bucket.append(entry)
        if bucket.count > maxEntriesPerBucket {
            bucket.removeFirst(bucket.count - maxEntriesPerBucket)
        }
    }
}

/// One permit per execution plan. The runner suspends asynchronously on MainActor via
/// `waitForCommit()`. An atomic mutex around `(permit check + CGEvent.post)` on the serial
/// input queue guarantees `revoke()` and HID posting are mutually exclusive, while never
/// blocking `VirtualInput.inputQueue` in a condition wait: a late `.held` throws
/// `DesktopControlError.withheldBeforeDispatch` immediately back to MainActor so the runner
/// awaits asynchronously and revalidates `(pid, windowID, displayID)` focus before retrying.
/// Never gate key-up or mouse-up: cancellation must always be able to release a down event.
final class ExecutionPermit: @unchecked Sendable {
    @TaskLocal static var current: ExecutionPermit?

    private enum Phase { case open, held, yielding, revoked }
    private let lock = NSLock()
    private var phase = Phase.open
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    var isRevoked: Bool { lock.withLock { phase == .revoked } }
    var isHeld: Bool { lock.withLock { phase == .held } }
    var isYielding: Bool { lock.withLock { phase == .yielding } }

    func hold() {
        lock.withLock {
            if phase == .open { phase = .held }
        }
    }

    func release() { transition(to: .open) }
    func yieldPlan() { transition(to: .yielding) }
    func revoke() { transition(to: .revoked) }

    private func transition(to next: Phase) {
        let suspended = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard phase != .revoked, next != .open || phase == .held else { return [] }
            phase = next
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        for waiter in suspended { waiter.resume() }
    }

    /// Suspends asynchronously on MainActor without blocking any worker queue.
    /// Responds immediately to task cancellation and rechecks after wakeup in case
    /// another speech onset won the race.
    @MainActor
    func waitForCommit() async -> Bool {
        while isHeld && !Task.isCancelled {
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let parked = lock.withLock {
                        guard phase == .held, !Task.isCancelled else { return false }
                        waiters[waiterID] = continuation
                        return true
                    }
                    if !parked { continuation.resume() }
                }
            } onCancel: {
                let cancelled = self.lock.withLock { self.waiters.removeValue(forKey: waiterID) }
                cancelled?.resume()
            }
        }
        return !Task.isCancelled && lock.withLock { phase == .open }
    }

    /// Pre-flight non-blocking check before multi-step setup or cursor warp.
    static func checkDispatch(commit: Bool) throws {
        try post(commit: commit) {}
    }

    /// Only the final, synchronous `CGEvent.post` belongs under the lock, never pacing sleeps
    /// and never condition waits. If a commit-risk action observes `.held` or `.yielding` on the
    /// worker queue, throws `.withheldBeforeDispatch` immediately so MainActor awaits cleanly
    /// and revalidates focus before any retry.
    static func post(commit: Bool, _ body: () -> Void) throws {
        guard let permit = current else { body(); return }
        try permit.lock.withLock {
            switch permit.phase {
            case .open:
                body()
            case .held, .yielding:
                if commit {
                    throw DesktopControlError.withheldBeforeDispatch
                }
                body()
            case .revoked:
                throw DesktopControlError.userInputConflict("Voice input superseded this operation.")
            }
        }
    }
}
