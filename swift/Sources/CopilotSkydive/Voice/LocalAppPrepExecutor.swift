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

    public init(
        appName: String,
        bundleID: String,
        executedAtMonotonic: TimeInterval,
        utteranceID: String,
        clauseText: String,
        durationMs: Double
    ) {
        self.appName = appName
        self.bundleID = bundleID
        self.executedAtMonotonic = executedAtMonotonic
        self.utteranceID = utteranceID
        self.clauseText = clauseText
        self.durationMs = durationMs
    }

    /// Formats the concise Tier-2 dynamic context line injected ONLY into the per-turn dynamic header
    /// (never the static Tier-1 system prompt, keeping KV Prompt Cache 100% intact).
    public func tier2ContextLine(nowMonotonic: TimeInterval) -> String {
        let ageSeconds = max(0.0, nowMonotonic - executedAtMonotonic)
        let ageText = String(format: "%.1fs", ageSeconds)
        return "[Prep executed: Opened \(appName) locally \(ageText) ago while user was speaking; inspect the current screenshot and continue directly with the remaining instruction without re-opening it.]"
    }
}

/// Live safety snapshot checked before any local app launch may execute.
public struct PrepSafetyContext: Sendable, Equatable {
    public let isMuted: Bool
    public let hasPendingConfirmReview: Bool
    public let isPhysicalTakeoverActive: Bool
    public let executionPermitBlocksInteractive: Bool
    public let isActiveTurn: Bool
    public let isVoiceSessionActive: Bool

    public init(
        isMuted: Bool = false,
        hasPendingConfirmReview: Bool = false,
        isPhysicalTakeoverActive: Bool = false,
        executionPermitBlocksInteractive: Bool = false,
        isActiveTurn: Bool = false,
        isVoiceSessionActive: Bool = true
    ) {
        self.isMuted = isMuted
        self.hasPendingConfirmReview = hasPendingConfirmReview
        self.isPhysicalTakeoverActive = isPhysicalTakeoverActive
        self.executionPermitBlocksInteractive = executionPermitBlocksInteractive
        self.isActiveTurn = isActiveTurn
        self.isVoiceSessionActive = isVoiceSessionActive
    }

    public var blockingReason: String? {
        if isMuted { return "muted" }
        if !isVoiceSessionActive { return "voice_inactive" }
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
/// - Respects `ExecutionPermit`, physical takeover yield, pending confirm review, and mute state.
/// - Supports an injectable `AppLauncher` closure for 100% deterministic unit tests.
public final class LocalAppPrepExecutor: @unchecked Sendable {
    public typealias AppLauncher = @Sendable (LocalPrepAppTarget) async throws -> Void

    private static let maxTrackedUtterances = 32

    private let lock = NSLock()
    private let launcher: AppLauncher
    private let monotonicNowProvider: @Sendable () -> TimeInterval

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

    public init(
        launcher: @escaping AppLauncher = LocalAppPrepExecutor.liveLauncher,
        monotonicNowProvider: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.launcher = launcher
        self.monotonicNowProvider = monotonicNowProvider
    }

    /// Executes an idempotent local app launch/focus for `.dispatchPrep` with zero LLM tokens.
    @discardableResult
    public func executePrep(
        target: LocalPrepAppTarget,
        utteranceID: String,
        clauseText: String,
        safety: PrepSafetyContext
    ) async -> PrepExecutionOutcome {
        guard !utteranceID.isEmpty else {
            return .blocked(reason: "missing_utterance_id")
        }
        if let reason = safety.blockingReason {
            return .blocked(reason: reason)
        }

        let normalizedBundleID = target.bundleID.lowercased()

        // Atomically check cancellation + deduplicate + reserve `(utteranceID, bundleID)` before launching.
        let reservationError: PrepExecutionOutcome? = lock.withLock {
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

        let startedAt = monotonicNowProvider()
        do {
            try await launcher(target)
        } catch {
            lock.withLock {
                _ = dispatchedByUtterance[utteranceID]?.remove(normalizedBundleID)
            }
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
            durationMs: durationMs
        )

        let wasCancelledInFlight: Bool = lock.withLock {
            if cancelledUtterances.contains(utteranceID) {
                return true
            }
            completedByUtterance[utteranceID, default: []].append(record)
            trackUtteranceOrderLocked(utteranceID)
            return false
        }
        if wasCancelledInFlight {
            return .blocked(reason: "utterance_cancelled_in_flight")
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

    /// Clears all tracked deduplication and receipt state (used on session reset / disconnect).
    public func resetAll() {
        lock.withLock {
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
