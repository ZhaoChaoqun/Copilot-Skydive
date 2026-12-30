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

/// Bounded active-turn incomplete steering-fragment coalescer (default 650 ms window).
/// Holds dangling trailing-connector fragments (e.g. `"send a message to..."` -> `"myself, leave early."`)
/// so rapid two-part steering arrives as ONE clean round while never delaying complete commands,
/// standalone directional/speed commands, or 0 ms brakes.
struct SteeringFragmentCoalescer {
    static let defaultWindowMs: Double = 650.0
    private static let maxFragments = 3
    private static let trailingBoundaryTrimSet = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "。.,，!！?？;；:：、…"))

    let windowMs: Double
    private var fragments: [String] = []
    private var utteranceIDs: [String] = []
    private var firstBufferedAt: TimeInterval?

    init(windowMs: Double = SteeringFragmentCoalescer.defaultWindowMs) {
        self.windowMs = max(10.0, windowMs)
    }

    var isEmpty: Bool { fragments.isEmpty }

    mutating func cancel() {
        fragments.removeAll()
        utteranceIDs.removeAll()
        firstBufferedAt = nil
    }

    @discardableResult
    mutating func flush() -> (text: String, utteranceID: String?)? {
        guard !fragments.isEmpty else { return nil }
        let combined = AzureTranscriptionClient.joinContinuationSegments(fragments)
        let uid = utteranceIDs.last
        cancel()
        guard !combined.isEmpty else { return nil }
        return (combined, uid)
    }

    func remainingWindowMs(now: TimeInterval) -> Double {
        guard !fragments.isEmpty, let firstAt = firstBufferedAt else { return 0.0 }
        return max(0.0, windowMs - max(0.0, (now - firstAt) * 1000.0))
    }

    mutating func evaluate(
        _ text: String,
        utteranceID: String?,
        now: TimeInterval
    ) -> (text: String, shouldFlush: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", false) }

        if let firstAt = firstBufferedAt, (now - firstAt) * 1000.0 >= windowMs {
            fragments.append(trimmed)
            if let uid = utteranceID, !uid.isEmpty { utteranceIDs.append(uid) }
            let combined = AzureTranscriptionClient.joinContinuationSegments(fragments)
            cancel()
            return (combined, true)
        }

        if fragments.isEmpty {
            if Self.looksLikeIncompleteSteeringFragment(trimmed) {
                fragments = [trimmed]
                utteranceIDs = utteranceID.flatMap { $0.isEmpty ? nil : [$0] } ?? []
                firstBufferedAt = now
                return (trimmed, false)
            }
            return (trimmed, true)
        }

        fragments.append(trimmed)
        if let uid = utteranceID, !uid.isEmpty { utteranceIDs.append(uid) }
        let combined = AzureTranscriptionClient.joinContinuationSegments(fragments)
        let elapsedMs = firstBufferedAt.map { max(0.0, (now - $0) * 1000.0) } ?? windowMs
        if Self.looksLikeIncompleteSteeringFragment(combined)
            && elapsedMs < windowMs
            && fragments.count < Self.maxFragments {
            return (combined, false)
        }
        cancel()
        return (combined, true)
    }

    static func looksLikeIncompleteSteeringFragment(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasSuffix("...") || trimmed.hasSuffix("…") {
            return true
        }

        let compact = ActiveTurnBargeInGuard.normalizedSegments(from: trimmed).joined()
        let immediateSingleCommands: Set<String> = [
            "上", "下", "左", "右", "往上", "往下", "往左", "往右", "向上", "向下", "向左", "向右",
            "快点", "慢点", "更快", "更慢", "换", "换个", "换一个",
            "up", "down", "left", "right", "faster", "slower"
        ]
        if immediateSingleCommands.contains(compact) {
            return false
        }

        let stripped = trimmed.trimmingCharacters(in: trailingBoundaryTrimSet)
        guard !stripped.isEmpty else { return false }

        let trailingConnectorsZH = [
            "然后再", "然后帮我", "然后把", "然后给", "然后",
            "并且", "而且", "顺便", "接着", "另外", "还有", "但是", "不过",
            "再帮我", "再把", "再给", "再",
            "请帮我", "帮我把", "帮我给", "帮我", "给我",
            "改一下", "改成", "换成", "发给", "如果", "把", "先", "给"
        ]
        if trailingConnectorsZH.contains(where: { stripped.hasSuffix($0) }) {
            return true
        }

        let loneIncompleteVerbsZH: Set<String> = ["打开", "启动", "切到", "发", "发送", "查", "找", "搜", "写", "点"]
        if loneIncompleteVerbsZH.contains(stripped) {
            return true
        }

        let enWords = stripped.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard !enWords.isEmpty else { return false }

        if enWords.count >= 2 {
            let lastTwo = (enWords[enWords.count - 2], enWords[enWords.count - 1])
            let trailingTwoWordConnectorsEN: [(String, String)] = [
                ("and", "then"), ("help", "me"), ("can", "you"), ("could", "you"),
                ("switch", "to"), ("change", "to"), ("send", "to"), ("move", "to"),
                ("give", "it"), ("tell", "him"), ("tell", "her")
            ]
            if trailingTwoWordConnectorsEN.contains(where: { $0 == lastTwo }) {
                return true
            }
        }

        let trailingSingleConnectorsEN: Set<String> = [
            "and", "then", "also", "but", "so", "or", "because", "if", "to", "for", "with"
        ]
        if let lastWord = enWords.last, trailingSingleConnectorsEN.contains(lastWord) {
            return true
        }

        let loneIncompleteVerbsEN: Set<String> = [
            "open", "launch", "send", "check", "search", "click", "type", "message", "please"
        ]
        if enWords.count == 1, let only = enWords.first, loneIncompleteVerbsEN.contains(only) {
            return true
        }
        return false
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
    /// Used for no-replay safety guards (interrupt prewarm invalidation, steering/barge-in safety).
    var hasExternalSideEffect: Bool {
        executingExternalAction
            || confirmedEntries.contains(where: \.isExternalAction)
            || unknownOutcomeEntries.contains(where: \.isExternalAction)
    }

    /// True ONLY when at least one external OS action has verified confirmed execution AND no
    /// external OS action ended with an unknown/partial outcome. Used by Early Planner stage
    /// settlement so partial or uncertain dispatches (even after an earlier confirmed click/move)
    /// never advance `cumulativeExecutedPrefix` or swallow arriving Final.
    var hasConfirmedExternalExecution: Bool {
        confirmedEntries.contains(where: \.isExternalAction)
            && !unknownOutcomeEntries.contains(where: \.isExternalAction)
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
        let confirmed = Array(confirmedExternalDescriptions.suffix(5))
        let unknown = Array(unknownOutcomeDescriptions.suffix(3))
        var sections: [String] = []
        if !confirmed.isEmpty {
            sections.append("confirmed: \(confirmed.joined(separator: ", "))")
        }
        if !unknown.isEmpty {
            sections.append("unknown outcome: \(unknown.joined(separator: ", "))")
        }
        guard !sections.isEmpty else { return nil }
        return sections.joined(separator: "; ")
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

/// Orthogonal reasons that temporarily block dispatches on an `ExecutionPermit`.
/// Setting or clearing one blocker never clears any other active blocker.
enum ExecutionBlocker: Hashable, Sendable, CaseIterable {
    /// Spoken correction / active voice commit barrier: blocks `commit == true` while allowing
    /// non-commit safe reads, draws, and navigation.
    case voiceCorrection
    /// Physical user input yield: blocks all interactive external dispatches regardless of `commit`.
    case physicalYield
    /// Local hard confirmation gate pending explicit user approval: blocks all interactive external
    /// dispatches regardless of `commit`.
    case pendingApproval
    /// In-flight semantic early-handoff verification (~14–28 ms, bounded at 350 ms): pauses
    /// interactive external dispatches on the running early turn until compatibility is confirmed
    /// or the contradicted early turn is revoked.
    case earlyHandoffVerification
}

/// One permit per execution plan. The runner suspends asynchronously on MainActor via
/// `waitForCommit()`. An atomic mutex around `(permit check + CGEvent.post)` on the serial
/// input queue guarantees `revoke()` and HID posting are mutually exclusive, while never
/// blocking `VirtualInput.inputQueue` in a condition wait and never jumping synchronously to
/// the main thread under the lock: a blocked dispatch throws `DesktopControlError.withheldBeforeDispatch`
/// immediately back to MainActor so the runner awaits asynchronously and revalidates
/// `(pid, windowID, displayID)` focus before retrying.
/// Never gate key-up or mouse-up: cancellation must always be able to release a down event.
final class ExecutionPermit: @unchecked Sendable {
    @TaskLocal static var current: ExecutionPermit?

    private enum Lifecycle { case active, yielding, revoked }
    private let lock = NSLock()
    private var lifecycle = Lifecycle.active
    private var blockers: Set<ExecutionBlocker> = []
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    var isRevoked: Bool { lock.withLock { lifecycle == .revoked } }
    var isHeld: Bool { lock.withLock { lifecycle == .active && !blockers.isEmpty } }
    var isYielding: Bool { lock.withLock { lifecycle == .yielding } }
    var activeBlockers: Set<ExecutionBlocker> {
        lock.withLock { lifecycle == .revoked ? [] : blockers }
    }
    var isBlocked: Bool {
        lock.withLock { lifecycle != .revoked && !blockers.isEmpty }
    }
    var blocksAllInteractiveDispatches: Bool {
        lock.withLock {
            lifecycle == .revoked
                || blockers.contains(.physicalYield)
                || blockers.contains(.pendingApproval)
                || blockers.contains(.earlyHandoffVerification)
        }
    }

    func hasBlocker(_ blocker: ExecutionBlocker) -> Bool {
        lock.withLock { lifecycle != .revoked && blockers.contains(blocker) }
    }

    func blocksDispatch(commit: Bool) -> Bool {
        lock.withLock { blocksDispatchLocked(commit: commit) }
    }

    func addBlocker(_ blocker: ExecutionBlocker) {
        lock.withLock {
            guard lifecycle != .revoked else { return }
            blockers.insert(blocker)
        }
    }

    func removeBlocker(_ blocker: ExecutionBlocker) {
        let suspended = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard blockers.remove(blocker) != nil else { return [] }
            guard lifecycle == .active else { return [] }
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        for waiter in suspended { waiter.resume() }
    }

    func hold() { addBlocker(.voiceCorrection) }
    func releaseHold() { removeBlocker(.voiceCorrection) }
    func release() { releaseHold() }

    func yieldPlan() {
        let suspended = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard lifecycle == .active else { return [] }
            lifecycle = .yielding
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        for waiter in suspended { waiter.resume() }
    }

    func revoke() {
        let suspended = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard lifecycle != .revoked else { return [] }
            lifecycle = .revoked
            blockers.removeAll()
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        for waiter in suspended { waiter.resume() }
    }

    /// Suspends asynchronously on MainActor without blocking any worker queue until
    /// dispatches with `commit` are no longer blocked, or the permit yields/revokes/cancels.
    @MainActor
    func waitForDispatch(commit: Bool) async -> Bool {
        while !Task.isCancelled {
            let shouldPark = lock.withLock {
                lifecycle == .active && blocksDispatchLocked(commit: commit)
            }
            guard shouldPark else { break }
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let parked = lock.withLock {
                        guard lifecycle == .active,
                              blocksDispatchLocked(commit: commit),
                              !Task.isCancelled else { return false }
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
        return !Task.isCancelled && lock.withLock {
            lifecycle == .active && !blocksDispatchLocked(commit: commit)
        }
    }

    /// Convenience forwarder awaiting commit-barrier clearance (`commit: true`).
    @MainActor
    func waitForCommit() async -> Bool {
        await waitForDispatch(commit: true)
    }

    /// Pre-flight non-blocking check before multi-step setup or cursor warp.
    static func checkDispatch(commit: Bool) throws {
        try post(commit: commit) {}
    }

    /// Only the final, strictly non-blocking `CGEvent.post` belongs under the lock — never pacing
    /// sleeps, never condition waits, and never synchronous main-thread jumps (`DispatchQueue.main.sync`).
    /// A blocked dispatch throws `.withheldBeforeDispatch` immediately so MainActor awaits cleanly
    /// and revalidates focus before any retry.
    static func post(commit: Bool, _ body: () -> Void) throws {
        guard let permit = current else { body(); return }
        try permit.lock.withLock {
            if permit.lifecycle == .revoked {
                throw DesktopControlError.userInputConflict("Voice input superseded this operation.")
            }
            if permit.blocksDispatchLocked(commit: commit) {
                throw DesktopControlError.withheldBeforeDispatch
            }
            body()
        }
    }

    private func blocksDispatchLocked(commit: Bool) -> Bool {
        switch lifecycle {
        case .revoked:
            return true
        case .yielding:
            return commit
                || blockers.contains(.physicalYield)
                || blockers.contains(.pendingApproval)
                || blockers.contains(.earlyHandoffVerification)
        case .active:
            if blockers.contains(.physicalYield)
                || blockers.contains(.pendingApproval)
                || blockers.contains(.earlyHandoffVerification) {
                return true
            }
            return commit && blockers.contains(.voiceCorrection)
        }
    }
}
