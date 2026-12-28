import AppKit
import Foundation

// MARK: - Completed Prep Record & Safety Context

/// Structured receipt recorded when `LocalAppPrepExecutor` opens/focuses an app locally via
/// `NSWorkspace` during mid-utterance speech with zero LLM tokens and zero Responses API calls.
public struct CompletedPrepRecord: Sendable, Equatable {
    public let appName: String
    public let bundleID: String
    public let executedAtMonotonic: TimeInterval
    public let utteranceID: String
    public let clauseText: String
    public let durationMs: Double
    public let alreadyFrontmost: Bool

    public init(
        appName: String,
        bundleID: String,
        executedAtMonotonic: TimeInterval,
        utteranceID: String,
        clauseText: String,
        durationMs: Double,
        alreadyFrontmost: Bool = false
    ) {
        self.appName = appName
        self.bundleID = bundleID
        self.executedAtMonotonic = executedAtMonotonic
        self.utteranceID = utteranceID
        self.clauseText = clauseText
        self.durationMs = durationMs
        self.alreadyFrontmost = alreadyFrontmost
    }

    /// Formats the concise Tier-2 dynamic context line injected ONLY into the per-turn dynamic header
    /// (never the static Tier-1 system prompt, keeping KV Prompt Cache 100% intact).
    public func tier2ContextLine(nowMonotonic: TimeInterval) -> String {
        if alreadyFrontmost {
            return "[Prep executed: \(appName) was already frontmost while user was speaking; inspect the current screenshot and continue directly with the remaining instruction without re-opening it.]"
        }
        let ageSeconds = max(0.0, nowMonotonic - executedAtMonotonic)
        let ageText = String(format: "%.1fs", ageSeconds)
        return "[Prep executed: Opened \(appName) locally \(ageText) ago while user was speaking; inspect the current screenshot and continue directly with the remaining instruction without re-opening it.]"
    }
}

/// Live safety snapshot checked right at the local app launch boundary before any app activation.
public struct PrepSafetyContext: Sendable, Equatable {
    public let isMuted: Bool
    public let isTextComposing: Bool
    public let hasPendingConfirmReview: Bool
    public let isPhysicalTakeoverActive: Bool
    public let executionPermitBlocksInteractive: Bool
    public let isActiveTurn: Bool
    public let isVoiceSessionActive: Bool
    public let isStaleTurnEpoch: Bool

    public init(
        isMuted: Bool = false,
        isTextComposing: Bool = false,
        hasPendingConfirmReview: Bool = false,
        isPhysicalTakeoverActive: Bool = false,
        executionPermitBlocksInteractive: Bool = false,
        isActiveTurn: Bool = false,
        isVoiceSessionActive: Bool = true,
        isStaleTurnEpoch: Bool = false
    ) {
        self.isMuted = isMuted
        self.isTextComposing = isTextComposing
        self.hasPendingConfirmReview = hasPendingConfirmReview
        self.isPhysicalTakeoverActive = isPhysicalTakeoverActive
        self.executionPermitBlocksInteractive = executionPermitBlocksInteractive
        self.isActiveTurn = isActiveTurn
        self.isVoiceSessionActive = isVoiceSessionActive
        self.isStaleTurnEpoch = isStaleTurnEpoch
    }

    public var blockingReason: String? {
        if isMuted { return "muted" }
        if !isVoiceSessionActive { return "voice_inactive" }
        if isStaleTurnEpoch { return "stale_turn_epoch" }
        if isTextComposing { return "text_composing" }
        if hasPendingConfirmReview { return "pending_confirm_review" }
        if isPhysicalTakeoverActive { return "physical_takeover" }
        if executionPermitBlocksInteractive { return "execution_permit_blocked" }
        if isActiveTurn { return "active_turn" }
        return nil
    }
}

/// Outcome of a zero-token local prep execution attempt.
public enum PrepExecutionOutcome: Sendable, Equatable {
    case executed(CompletedPrepRecord)
    case skippedAlreadyFrontmost(CompletedPrepRecord)
    case skippedDuplicate(utteranceID: String, bundleID: String)
    case blocked(reason: String)
    case failed(reason: String)
}

// MARK: - LocalAppPrepExecutor

/// Zero-token local macOS app pre-launcher executing `.dispatchPrep` via `NSWorkspace`.
///
/// Hard invariants:
/// - **NEVER** touches `ResponsesClient` / `RealtimeTransport` or mutates `previous_response_id` / KV cache.
/// - Deduplicates strictly per `(utteranceID, bundleID)` so each app launches at most once per utterance.
/// - Re-evaluates live `PrepSafetyContext` (`isTextComposing`, `ExecutionPermit`, physical takeover,
///   pending confirm review, mute, turn epoch), `Task.isCancelled`, and executor `generation` right at
///   the launch boundary, and discards late completions across `resetAll()`.
/// - Skips `openApplication` when target `bundleIdentifier` is already frontmost.
public final class LocalAppPrepExecutor: @unchecked Sendable {
    public typealias AppLauncher = @Sendable (LocalPrepAppTarget) async throws -> Void
    public typealias FrontmostBundleIDProvider = @Sendable () -> String?
    public typealias LiveSafetyProvider = @Sendable () async -> PrepSafetyContext

    private static let maxTrackedUtterances = 32

    private let lock = NSLock()
    private let launcher: AppLauncher
    private let frontmostBundleIDProvider: FrontmostBundleIDProvider
    private let monotonicNowProvider: @Sendable () -> TimeInterval

    private var generation: UInt64 = 0
    private var dispatchedByUtterance: [String: Set<String>] = [:]
    private var completedByUtterance: [String: [CompletedPrepRecord]] = [:]
    private var cancelledUtterances: Set<String> = []
    private var utteranceOrder: [String] = []

    /// Default live macOS `NSWorkspace` launcher (never activates under XCTest unless explicitly injected).
    public static let liveLauncher: AppLauncher = { target in
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.addsToRecentItems = false
        _ = try await NSWorkspace.shared.openApplication(at: target.appURL, configuration: config)
    }

    /// Safe no-op launcher used as the default inside XCTest when no mock launcher is injected.
    public static let noopLauncher: AppLauncher = { _ in }

    public static let liveFrontmostBundleIDProvider: FrontmostBundleIDProvider = {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }

    public init(
        launcher: @escaping AppLauncher = LocalAppPrepExecutor.liveLauncher,
        frontmostBundleIDProvider: @escaping FrontmostBundleIDProvider = LocalAppPrepExecutor.liveFrontmostBundleIDProvider,
        monotonicNowProvider: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.launcher = launcher
        self.frontmostBundleIDProvider = frontmostBundleIDProvider
        self.monotonicNowProvider = monotonicNowProvider
    }

    /// Convenience overload evaluating a static safety snapshot.
    @discardableResult
    public func executePrep(
        target: LocalPrepAppTarget,
        utteranceID: String,
        clauseText: String,
        safety: PrepSafetyContext
    ) async -> PrepExecutionOutcome {
        await executePrep(
            target: target,
            utteranceID: utteranceID,
            clauseText: clauseText,
            safetyProvider: { safety }
        )
    }

    /// Executes an idempotent local app launch/focus for `.dispatchPrep` with zero LLM tokens,
    /// capturing `expectedGeneration` before the first `await` and verifying live `safetyProvider`,
    /// `Task.isCancelled`, and `expectedGeneration` AFTER `frontmostBundleIDProvider()` right at launch.
    @discardableResult
    public func executePrep(
        target: LocalPrepAppTarget,
        utteranceID: String,
        clauseText: String,
        safetyProvider: LiveSafetyProvider
    ) async -> PrepExecutionOutcome {
        guard !utteranceID.isEmpty else {
            return .blocked(reason: "missing_utterance_id")
        }
        guard !Task.isCancelled else {
            return .blocked(reason: "task_cancelled")
        }

        // Capture generation synchronously BEFORE the first `await` so a `resetAll()` during
        // `safetyProvider()` can never reserve or execute into the new generation.
        let expectedGeneration = lock.withLock { generation }

        let initialSafety = await safetyProvider()
        if let reason = initialSafety.blockingReason {
            return .blocked(reason: reason)
        }
        guard !Task.isCancelled else {
            return .blocked(reason: "task_cancelled")
        }

        let normalizedBundleID = target.bundleID.lowercased()

        // Atomically verify expectedGeneration + check cancellation + reserve `(utteranceID, bundleID)`.
        let reservationError: PrepExecutionOutcome? = lock.withLock {
            guard generation == expectedGeneration else {
                return .blocked(reason: "utterance_cancelled_or_reset")
            }
            if cancelledUtterances.contains(utteranceID) {
                return .blocked(reason: "utterance_cancelled")
            }
            var dispatched = dispatchedByUtterance[utteranceID] ?? []
            if !dispatched.insert(normalizedBundleID).inserted {
                return .skippedDuplicate(utteranceID: utteranceID, bundleID: target.bundleID)
            }
            dispatchedByUtterance[utteranceID] = dispatched
            trackUtteranceOrderLocked(utteranceID)
            return nil
        }
        if let reservationError {
            return reservationError
        }

        func releaseReservationIfCurrentGeneration() {
            lock.withLock {
                guard generation == expectedGeneration else { return }
                _ = dispatchedByUtterance[utteranceID]?.remove(normalizedBundleID)
            }
        }

        // Query frontmost app BEFORE the final safety/cancellation/generation gate so any `resetAll()`
        // or cancellation occurring during `frontmostBundleIDProvider()` or `safetyProvider()` prevents launch.
        let liveFrontBundle = frontmostBundleIDProvider()?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        // Final launch-boundary live re-verification right before invoking `launcher`.
        let liveSafety = await safetyProvider()
        if let reason = liveSafety.blockingReason {
            releaseReservationIfCurrentGeneration()
            return .blocked(reason: reason)
        }
        if Task.isCancelled {
            releaseReservationIfCurrentGeneration()
            return .blocked(reason: "task_cancelled")
        }
        let stillValidBeforeLaunch: Bool = lock.withLock {
            generation == expectedGeneration && !cancelledUtterances.contains(utteranceID)
        }
        if !stillValidBeforeLaunch {
            releaseReservationIfCurrentGeneration()
            return .blocked(reason: "utterance_cancelled_or_reset")
        }

        // Skip `openApplication` completely when the target app is already frontmost.
        if let liveFrontBundle,
           !liveFrontBundle.isEmpty,
           liveFrontBundle == normalizedBundleID {
            let now = monotonicNowProvider()
            let record = CompletedPrepRecord(
                appName: target.canonicalName,
                bundleID: target.bundleID,
                executedAtMonotonic: now,
                utteranceID: utteranceID,
                clauseText: clauseText,
                durationMs: 0.0,
                alreadyFrontmost: true
            )
            let recorded: Bool = lock.withLock {
                guard !Task.isCancelled,
                      generation == expectedGeneration,
                      !cancelledUtterances.contains(utteranceID) else {
                    return false
                }
                completedByUtterance[utteranceID, default: []].append(record)
                trackUtteranceOrderLocked(utteranceID)
                return true
            }
            return recorded
                ? .skippedAlreadyFrontmost(record)
                : .blocked(reason: "utterance_cancelled_or_reset")
        }

        let startedAt = monotonicNowProvider()
        do {
            try await launcher(target)
        } catch {
            releaseReservationIfCurrentGeneration()
            return .failed(reason: error.localizedDescription)
        }
        let finishedAt = monotonicNowProvider()
        let durationMs = max(0.0, (finishedAt - startedAt) * 1000.0)

        let record = CompletedPrepRecord(
            appName: target.canonicalName,
            bundleID: target.bundleID,
            executedAtMonotonic: finishedAt,
            utteranceID: utteranceID,
            clauseText: clauseText,
            durationMs: durationMs,
            alreadyFrontmost: false
        )

        let committed: Bool = lock.withLock {
            guard !Task.isCancelled,
                  generation == expectedGeneration,
                  !cancelledUtterances.contains(utteranceID) else {
                return false
            }
            completedByUtterance[utteranceID, default: []].append(record)
            trackUtteranceOrderLocked(utteranceID)
            return true
        }
        if !committed {
            return .blocked(reason: "stale_generation_or_cancelled")
        }
        return .executed(record)
    }

    /// Peeks completed prep records for `utteranceID` without consuming them (safe for speculative turns).
    public func peekCompletedPreps(forUtteranceID utteranceID: String?) -> [CompletedPrepRecord] {
        guard let utteranceID, !utteranceID.isEmpty else { return [] }
        return lock.withLock {
            guard !cancelledUtterances.contains(utteranceID) else { return [] }
            return completedByUtterance[utteranceID] ?? []
        }
    }

    /// Consumes ONLY the exact completed prep records that were actually peeked into a promoted
    /// speculative header, leaving any late-arriving unseen records intact.
    @discardableResult
    public func consumeCompletedPreps(matching recordsToConsume: [CompletedPrepRecord]) -> [CompletedPrepRecord] {
        guard !recordsToConsume.isEmpty else { return [] }
        return lock.withLock {
            var consumed: [CompletedPrepRecord] = []
            for target in recordsToConsume {
                guard var list = completedByUtterance[target.utteranceID] else { continue }
                if let idx = list.firstIndex(of: target) {
                    consumed.append(list.remove(at: idx))
                    if list.isEmpty {
                        completedByUtterance.removeValue(forKey: target.utteranceID)
                    } else {
                        completedByUtterance[target.utteranceID] = list
                    }
                }
            }
            return consumed
        }
    }

    /// Consumes and returns completed prep records across one or more `utteranceIDs` (used when Final commits).
    @discardableResult
    public func consumeCompletedPreps(forUtteranceIDs utteranceIDs: [String]) -> [CompletedPrepRecord] {
        let nonEmpty = utteranceIDs.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return [] }
        return lock.withLock {
            var records: [CompletedPrepRecord] = []
            for uid in nonEmpty {
                guard !cancelledUtterances.contains(uid) else {
                    completedByUtterance.removeValue(forKey: uid)
                    continue
                }
                if let list = completedByUtterance.removeValue(forKey: uid) {
                    records.append(contentsOf: list)
                }
            }
            return records
        }
    }

    /// Marks `utteranceID` as cancelled/braked and discards any unconsumed prep receipts for it.
    public func cancelUtterance(_ utteranceID: String?) {
        guard let utteranceID, !utteranceID.isEmpty else { return }
        lock.withLock {
            cancelledUtterances.insert(utteranceID)
            completedByUtterance.removeValue(forKey: utteranceID)
            trackUtteranceOrderLocked(utteranceID)
        }
    }

    /// Clears all tracked deduplication and receipt state and bumps `generation` so any in-flight
    /// launches from a prior session/reset can never publish stale receipts into the new epoch.
    public func resetAll() {
        lock.withLock {
            generation &+= 1
            dispatchedByUtterance.removeAll()
            completedByUtterance.removeAll()
            cancelledUtterances.removeAll()
            utteranceOrder.removeAll()
        }
    }

    private func trackUtteranceOrderLocked(_ utteranceID: String) {
        if !utteranceOrder.contains(utteranceID) {
            utteranceOrder.append(utteranceID)
            while utteranceOrder.count > Self.maxTrackedUtterances {
                let evicted = utteranceOrder.removeFirst()
                dispatchedByUtterance.removeValue(forKey: evicted)
                completedByUtterance.removeValue(forKey: evicted)
                cancelledUtterances.remove(evicted)
            }
        }
    }
}
