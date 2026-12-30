import Foundation
import os

// MARK: - SpeechChainTracker (Cross-UID Voice Chain & Layer-0/Layer-1 Coordination)

/// Tracks a logical multi-segment voice chain across short inter-segment pauses (`<= chainContinuationWindowMs`,
/// default `1200ms`), fixing the `u024 -> 91ms pause -> u025` `deferred_voice_fragments` split gap while
/// preserving a monotonic `startedAtMonotonic` clock across segments and coordinating Layer-0 local prep
/// short-circuiting against Layer-1 cloud `Microsoft-Decision-1.1` sidecar ticks.
public struct SpeechChainTracker: Sendable, Equatable {
    public static let defaultChainContinuationWindowMs: Double = 1200.0
    public static let defaultInactivityTTLSeconds: TimeInterval = UnactedVoiceFragmentBuffer.defaultMaxWindowSeconds
    public static let defaultMaxRetentionTTLSeconds: TimeInterval = UnactedVoiceFragmentBuffer.defaultMaxTotalRetentionSeconds
    public static let defaultMaxDeferredFragments: Int = UnactedVoiceFragmentBuffer.defaultMaxFragments

    public struct DeferredFragment: Sendable, Equatable {
        public let text: String
        public let utteranceID: String
        public let capturedAtMonotonic: TimeInterval

        public init(text: String, utteranceID: String, capturedAtMonotonic: TimeInterval) {
            self.text = text
            self.utteranceID = utteranceID
            self.capturedAtMonotonic = capturedAtMonotonic
        }
    }

    public struct ActiveChain: Sendable, Equatable {
        public let chainID: String
        public let startedAtMonotonic: TimeInterval
        public var utteranceIDs: [String]
        public var deferredEntries: [DeferredFragment]
        public var lastDeferredActivityAtMonotonic: TimeInterval?
        public var livePartialText: String
        public var lastSegmentEndedAtMonotonic: TimeInterval?
        public var earlyPlannerDispatched: Bool
        public var earlyPlannerInFlight: Bool
        public var earlyPlannerStageCount: Int
        public var dispatchedPartialText: String?
        public var dispatchedPrefixes: [String]
        public var cumulativeExecutedPrefix: String?
        public var braked: Bool

        public init(
            chainID: String,
            startedAtMonotonic: TimeInterval,
            utteranceIDs: [String] = [],
            deferredEntries: [DeferredFragment] = [],
            lastDeferredActivityAtMonotonic: TimeInterval? = nil,
            livePartialText: String = "",
            lastSegmentEndedAtMonotonic: TimeInterval? = nil,
            earlyPlannerDispatched: Bool = false,
            earlyPlannerInFlight: Bool = false,
            earlyPlannerStageCount: Int = 0,
            dispatchedPartialText: String? = nil,
            dispatchedPrefixes: [String] = [],
            cumulativeExecutedPrefix: String? = nil,
            braked: Bool = false
        ) {
            self.chainID = chainID
            self.startedAtMonotonic = startedAtMonotonic
            self.utteranceIDs = utteranceIDs
            self.deferredEntries = deferredEntries
            self.lastDeferredActivityAtMonotonic = lastDeferredActivityAtMonotonic
            self.livePartialText = livePartialText
            self.lastSegmentEndedAtMonotonic = lastSegmentEndedAtMonotonic
            self.earlyPlannerDispatched = earlyPlannerDispatched
            self.earlyPlannerInFlight = earlyPlannerInFlight
            self.earlyPlannerStageCount = earlyPlannerStageCount
            self.dispatchedPartialText = dispatchedPartialText
            self.dispatchedPrefixes = dispatchedPrefixes
            self.cumulativeExecutedPrefix = cumulativeExecutedPrefix
            self.braked = braked
        }

        public var deferredFragments: [String] {
            deferredEntries.map(\.text)
        }

        public var hasDeferredBoundary: Bool { !deferredEntries.isEmpty }

        public var joinedDeferredPrefix: String {
            AzureTranscriptionClient.joinContinuationSegments(deferredFragments)
        }

        /// Character count of the ASR-finalized deferred prefix (0 when no deferred segments exist).
        public var deferredPrefixLength: Int {
            joinedDeferredPrefix.count
        }

        /// Combined cross-UID transcript (`deferred_voice_fragments` + live streaming partial).
        public var combinedChainText: String {
            Self.joinChainText(deferredTexts: deferredFragments, livePartial: livePartialText)
        }

        fileprivate static func joinChainText(deferredTexts: [String], livePartial: String) -> String {
            var parts = deferredTexts
            let live = livePartial.trimmingCharacters(in: .whitespacesAndNewlines)
            if !live.isEmpty {
                parts.append(live)
            }
            return AzureTranscriptionClient.joinContinuationSegments(parts)
        }

        fileprivate func effectiveDeferredActivityAnchor() -> TimeInterval? {
            guard let latestCaptured = deferredEntries.map(\.capturedAtMonotonic).max() else { return nil }
            return lastDeferredActivityAtMonotonic.map { max($0, latestCaptured) } ?? latestCaptured
        }

        fileprivate func retainedDeferredEntries(
            at now: TimeInterval,
            inactivityTTLSeconds: TimeInterval,
            maxRetentionTTLSeconds: TimeInterval
        ) -> [DeferredFragment] {
            guard !deferredEntries.isEmpty, let anchor = effectiveDeferredActivityAnchor() else {
                return []
            }
            if (now - anchor) > inactivityTTLSeconds {
                return []
            }
            return deferredEntries.filter { (now - $0.capturedAtMonotonic) <= maxRetentionTTLSeconds }
        }

        public func elapsedMs(at now: TimeInterval) -> Double {
            max(0.0, (now - startedAtMonotonic) * 1000.0)
        }

        public func containsUtterance(_ utteranceID: String?) -> Bool {
            guard let uid = utteranceID, !uid.isEmpty else { return false }
            return utteranceIDs.contains(uid)
        }
    }

    public let chainContinuationWindowMs: Double
    public let inactivityTTLSeconds: TimeInterval
    public let maxRetentionTTLSeconds: TimeInterval
    public let maxDeferredFragments: Int
    private var nextSequence: UInt64 = 0
    public private(set) var activeChain: ActiveChain?

    public init(
        chainContinuationWindowMs: Double = SpeechChainTracker.defaultChainContinuationWindowMs,
        inactivityTTLSeconds: TimeInterval = SpeechChainTracker.defaultInactivityTTLSeconds,
        maxRetentionTTLSeconds: TimeInterval? = nil,
        maxDeferredFragments: Int = SpeechChainTracker.defaultMaxDeferredFragments
    ) {
        self.chainContinuationWindowMs = max(0.0, chainContinuationWindowMs)
        self.inactivityTTLSeconds = max(0.0, inactivityTTLSeconds)
        let defaultMaxCap = max(self.inactivityTTLSeconds * 2.0, self.inactivityTTLSeconds)
        self.maxRetentionTTLSeconds = max(self.inactivityTTLSeconds, maxRetentionTTLSeconds ?? defaultMaxCap)
        self.maxDeferredFragments = max(1, maxDeferredFragments)
    }

    @discardableResult
    private func pruneDeferredEntries(
        in chain: inout ActiveChain,
        at now: TimeInterval
    ) -> [DeferredFragment] {
        guard !chain.deferredEntries.isEmpty, let anchor = chain.effectiveDeferredActivityAnchor() else {
            chain.lastDeferredActivityAtMonotonic = nil
            return []
        }
        let evicted: [DeferredFragment]
        if (now - anchor) > inactivityTTLSeconds {
            evicted = chain.deferredEntries
            chain.deferredEntries.removeAll()
            chain.lastDeferredActivityAtMonotonic = nil
        } else {
            var dropped: [DeferredFragment] = []
            chain.deferredEntries.removeAll { entry in
                if (now - entry.capturedAtMonotonic) > maxRetentionTTLSeconds {
                    dropped.append(entry)
                    return true
                }
                return false
            }
            evicted = dropped
            if chain.deferredEntries.isEmpty {
                chain.lastDeferredActivityAtMonotonic = nil
            }
        }
        if !evicted.isEmpty {
            removeEvictedUtteranceIDs(from: &chain, evicted: evicted)
        }
        return evicted
    }

    private func removeEvictedUtteranceIDs(
        from chain: inout ActiveChain,
        evicted: [DeferredFragment]
    ) {
        let stillReferenced = Set(chain.deferredEntries.map(\.utteranceID))
        let toRemove = Set(evicted.map(\.utteranceID)).subtracting(stillReferenced)
        if !toRemove.isEmpty {
            chain.utteranceIDs.removeAll { toRemove.contains($0) }
        }
    }

    /// Evicts deferred fragments that exceeded `inactivityTTLSeconds` (15s) or `maxRetentionTTLSeconds` (30s),
    /// removing evicted fragment UIDs from `activeChain.utteranceIDs`.
    @discardableResult
    public mutating func pruneExpiredDeferredFragments(at now: TimeInterval) -> [DeferredFragment] {
        guard var chain = activeChain else { return [] }
        let evicted = pruneDeferredEntries(in: &chain, at: now)
        activeChain = chain
        return evicted
    }

    /// Extends the deferred-fragment inactivity anchor while admitted speech continues within the
    /// active retention window (never revives already-expired entries; still enforces the 30s hard cap).
    @discardableResult
    public mutating func noteSpeechActivity(at now: TimeInterval) -> [DeferredFragment] {
        guard var chain = activeChain else { return [] }
        let evicted = pruneDeferredEntries(in: &chain, at: now)
        if !chain.deferredEntries.isEmpty {
            chain.lastDeferredActivityAtMonotonic = max(chain.lastDeferredActivityAtMonotonic ?? now, now)
        }
        activeChain = chain
        return evicted
    }

    /// UID-guarded variant: prunes expired deferred fragments and ONLY extends the inactivity anchor
    /// when `utteranceID` explicitly belongs to `activeChain` (anonymous or stranger UIDs never extend TTL).
    @discardableResult
    public mutating func noteSpeechActivity(utteranceID: String?, at now: TimeInterval) -> [DeferredFragment] {
        guard var chain = activeChain else { return [] }
        let evicted = pruneDeferredEntries(in: &chain, at: now)
        if let uid = utteranceID, !uid.isEmpty,
           chain.utteranceIDs.contains(uid),
           !chain.deferredEntries.isEmpty {
            chain.lastDeferredActivityAtMonotonic = max(chain.lastDeferredActivityAtMonotonic ?? now, now)
        }
        activeChain = chain
        return evicted
    }

    /// Reconciles `activeChain.deferredEntries` against an authoritative `UnactedVoiceFragmentBuffer`
    /// retention set so fragments evicted by the buffer can never linger in `SpeechChainTracker`.
    @discardableResult
    public mutating func reconcileDeferredFragments(
        retainingUtteranceIDs: Set<String>,
        maxCount: Int? = nil
    ) -> [DeferredFragment] {
        guard var chain = activeChain, !chain.deferredEntries.isEmpty else { return [] }
        var evicted: [DeferredFragment] = []
        chain.deferredEntries.removeAll { entry in
            if !retainingUtteranceIDs.contains(entry.utteranceID) {
                evicted.append(entry)
                return true
            }
            return false
        }
        if let maxCount, maxCount >= 0, chain.deferredEntries.count > maxCount {
            let overflow = chain.deferredEntries.count - maxCount
            evicted.append(contentsOf: chain.deferredEntries.prefix(overflow))
            chain.deferredEntries.removeFirst(overflow)
        }
        if chain.deferredEntries.isEmpty {
            chain.lastDeferredActivityAtMonotonic = nil
        }
        if !evicted.isEmpty {
            removeEvictedUtteranceIDs(from: &chain, evicted: evicted)
            activeChain = chain
        }
        return evicted
    }

    /// Starts a new logical speech chain, or inherits the existing `chainID` and `startedAtMonotonic`
    /// clock when `hasUnactedPrior == true` and `now` arrives within `<= chainContinuationWindowMs`
    /// of the previous segment ending.
    @discardableResult
    public mutating func onSpeechStarted(
        utteranceID: String,
        at now: TimeInterval,
        hasUnactedPrior: Bool
    ) -> (chain: ActiveChain, inherited: Bool) {
        if hasUnactedPrior, var existing = activeChain {
            let referenceEnd = existing.lastSegmentEndedAtMonotonic ?? existing.startedAtMonotonic
            let gapMs = max(0.0, (now - referenceEnd) * 1000.0)
            if gapMs <= chainContinuationWindowMs + 1e-6 {
                _ = pruneDeferredEntries(in: &existing, at: now)
                if !utteranceID.isEmpty && !existing.utteranceIDs.contains(utteranceID) {
                    existing.utteranceIDs.append(utteranceID)
                }
                existing.livePartialText = ""
                activeChain = existing
                return (existing, true)
            }
        }
        nextSequence &+= 1
        let chainID = "chain_\(nextSequence)"
        let chain = ActiveChain(
            chainID: chainID,
            startedAtMonotonic: now,
            utteranceIDs: utteranceID.isEmpty ? [] : [utteranceID]
        )
        activeChain = chain
        return (chain, false)
    }

    /// Marks a tracked VAD segment stopped without destroying the chain so a quick follow-up
    /// segment (`<= 1200ms`) can inherit `chainID` and `startedAtMonotonic`.
    /// Requires explicit tracked UID membership so an unknown or anonymous (`nil`) UID can never hijack the chain.
    public mutating func onSpeechStopped(utteranceID: String?, at now: TimeInterval) {
        guard var chain = activeChain,
              let uid = utteranceID,
              !uid.isEmpty,
              chain.utteranceIDs.contains(uid) else {
            return
        }
        _ = pruneDeferredEntries(in: &chain, at: now)
        chain.lastSegmentEndedAtMonotonic = now
        activeChain = chain
    }

    /// Records a finalized deferred voice fragment (`u024`) onto the active chain.
    /// Requires a non-empty `utteranceID` and explicit tracked UID membership when an active chain already exists.
    /// Applies the exact same `inactivityTTLSeconds` (15s), `maxRetentionTTLSeconds` (30s), and
    /// `maxDeferredFragments` (4) retention rules as `UnactedVoiceFragmentBuffer`.
    @discardableResult
    public mutating func recordDeferredFinal(
        _ text: String,
        utteranceID: String?,
        at capturedAt: TimeInterval,
        now: TimeInterval? = nil
    ) -> ActiveChain? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let uid = utteranceID,
              !uid.isEmpty else {
            return nil
        }
        let effectiveNow = now ?? capturedAt
        if activeChain == nil {
            guard (effectiveNow - capturedAt) <= inactivityTTLSeconds else {
                return nil
            }
            nextSequence &+= 1
            activeChain = ActiveChain(
                chainID: "chain_\(nextSequence)",
                startedAtMonotonic: effectiveNow,
                utteranceIDs: [uid]
            )
        }
        guard var chain = activeChain, chain.utteranceIDs.contains(uid) else {
            return nil
        }
        _ = pruneDeferredEntries(in: &chain, at: effectiveNow)
        let allowedAge = chain.deferredEntries.isEmpty ? inactivityTTLSeconds : maxRetentionTTLSeconds
        guard (effectiveNow - capturedAt) <= allowedAge else {
            if !chain.deferredEntries.contains(where: { $0.utteranceID == uid }),
               chain.utteranceIDs.last != uid {
                chain.utteranceIDs.removeAll { $0 == uid }
            }
            activeChain = chain
            return chain
        }
        chain.deferredEntries.append(DeferredFragment(
            text: trimmed,
            utteranceID: uid,
            capturedAtMonotonic: capturedAt
        ))
        let latestActivity = max(capturedAt, effectiveNow)
        chain.lastDeferredActivityAtMonotonic = max(
            chain.lastDeferredActivityAtMonotonic ?? latestActivity,
            latestActivity
        )
        if chain.deferredEntries.count > maxDeferredFragments {
            let overflow = chain.deferredEntries.count - maxDeferredFragments
            let dropped = Array(chain.deferredEntries.prefix(overflow))
            chain.deferredEntries.removeFirst(overflow)
            removeEvictedUtteranceIDs(from: &chain, evicted: dropped)
        }
        if chain.lastSegmentEndedAtMonotonic == nil {
            chain.lastSegmentEndedAtMonotonic = effectiveNow
        }
        activeChain = chain
        return chain
    }

    /// Updates the live streaming partial text on the active chain for a tracked non-empty `utteranceID`.
    /// Prunes expired deferred fragments before extending the activity anchor so expired fragments are never revived.
    /// Creates a fresh chain only when `activeChain == nil`; never lets an unknown or anonymous UID hijack an existing chain.
    @discardableResult
    public mutating func updateLivePartial(
        _ text: String,
        utteranceID: String?,
        at now: TimeInterval
    ) -> ActiveChain? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let uid = utteranceID, !uid.isEmpty else { return nil }
        if activeChain == nil {
            nextSequence &+= 1
            activeChain = ActiveChain(
                chainID: "chain_\(nextSequence)",
                startedAtMonotonic: now,
                utteranceIDs: [uid]
            )
        }
        guard var chain = activeChain else { return nil }
        _ = pruneDeferredEntries(in: &chain, at: now)
        guard chain.utteranceIDs.contains(uid) else {
            activeChain = chain
            return nil
        }
        if !trimmed.isEmpty && !chain.deferredEntries.isEmpty {
            chain.lastDeferredActivityAtMonotonic = max(chain.lastDeferredActivityAtMonotonic ?? now, now)
        }
        chain.livePartialText = trimmed
        activeChain = chain
        return chain
    }

    /// Records that an early planner stage has been dispatched for `chainID`.
    public mutating func markEarlyPlannerDispatched(
        chainID: String,
        partialText: String,
        stageIndex: Int? = nil
    ) {
        guard var chain = activeChain, chain.chainID == chainID else { return }
        chain.earlyPlannerDispatched = true
        chain.earlyPlannerInFlight = true
        chain.earlyPlannerStageCount = stageIndex ?? (chain.earlyPlannerStageCount + 1)
        chain.dispatchedPartialText = partialText
        if !partialText.isEmpty, !chain.dispatchedPrefixes.contains(partialText) {
            chain.dispatchedPrefixes.append(partialText)
        }
        activeChain = chain
    }

    /// Marks the active early planner stage settled (Red Line 1 unlock + Red Line 2 executed-prefix tracking).
    public mutating func markEarlyPlannerStageSettled(
        chainID: String,
        settledPrefix: String,
        executedExternalActions: Bool
    ) {
        guard var chain = activeChain, chain.chainID == chainID else { return }
        chain.earlyPlannerInFlight = false
        if executedExternalActions, !settledPrefix.isEmpty {
            chain.cumulativeExecutedPrefix = settledPrefix
        }
        activeChain = chain
    }

    /// Marks `chainID` as braked/cancelled so any late in-flight sidecar verdict is discarded.
    public mutating func markBraked(chainID: String) {
        guard var chain = activeChain, chain.chainID == chainID else { return }
        chain.braked = true
        activeChain = chain
    }

    /// Non-mutating combined transcript view at `now`, automatically excluding expired deferred fragments.
    public func combinedChainText(at now: TimeInterval) -> String {
        guard let chain = activeChain else { return "" }
        let retained = chain.retainedDeferredEntries(
            at: now,
            inactivityTTLSeconds: inactivityTTLSeconds,
            maxRetentionTTLSeconds: maxRetentionTTLSeconds
        )
        return ActiveChain.joinChainText(
            deferredTexts: retained.map(\.text),
            livePartial: chain.livePartialText
        )
    }

    /// Non-mutating `utteranceIDs` view at `now`, automatically excluding evicted deferred fragment UIDs.
    public func utteranceIDs(at now: TimeInterval) -> [String] {
        guard let chain = activeChain else { return [] }
        let retained = chain.retainedDeferredEntries(
            at: now,
            inactivityTTLSeconds: inactivityTTLSeconds,
            maxRetentionTTLSeconds: maxRetentionTTLSeconds
        )
        let retainedUIDs = Set(retained.map(\.utteranceID))
        let expiredDeferredUIDs = Set(chain.deferredEntries.map(\.utteranceID)).subtracting(retainedUIDs)
        return chain.utteranceIDs.filter { !expiredDeferredUIDs.contains($0) }
    }

    /// Composes the full Final transcript across any non-expired retained deferred segments of `chainID`
    /// plus the arriving `finalSegment`.
    public func composeFinalText(
        finalSegment: String,
        forChainID chainID: String,
        at now: TimeInterval? = nil
    ) -> String {
        let trimmed = finalSegment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let chain = activeChain, chain.chainID == chainID else {
            return trimmed
        }
        let retainedTexts: [String]
        if let now {
            retainedTexts = chain.retainedDeferredEntries(
                at: now,
                inactivityTTLSeconds: inactivityTTLSeconds,
                maxRetentionTTLSeconds: maxRetentionTTLSeconds
            ).map(\.text)
        } else {
            retainedTexts = chain.deferredFragments
        }
        return Self.composeFinalText(finalSegment: trimmed, deferredTexts: retainedTexts)
    }

    public static func composeFinalText(finalSegment: String, deferredTexts: [String]) -> String {
        let trimmed = finalSegment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !deferredTexts.isEmpty else { return trimmed }
        let deferredJoined = AzureTranscriptionClient.joinContinuationSegments(deferredTexts)
        if !deferredJoined.isEmpty,
           PartialASRShadowEvaluator.normalize(trimmed).hasPrefix(PartialASRShadowEvaluator.normalize(deferredJoined)) {
            return trimmed
        }
        return AzureTranscriptionClient.joinContinuationSegments(deferredTexts + [trimmed])
    }

    /// Returns whether `utteranceID` explicitly belongs to `chainID`.
    /// Anonymous (`nil` / empty) and untracked UIDs NEVER match an active chain.
    public func matchesChain(utteranceID: String?, chainID: String) -> Bool {
        guard let chain = activeChain,
              chain.chainID == chainID,
              let uid = utteranceID,
              !uid.isEmpty else {
            return false
        }
        return chain.utteranceIDs.contains(uid)
    }

    /// Returns whether a new `speechStarted` at `now` would inherit the active chain.
    public func canInherit(at now: TimeInterval) -> Bool {
        guard let existing = activeChain else { return false }
        let referenceEnd = existing.lastSegmentEndedAtMonotonic ?? existing.startedAtMonotonic
        return max(0.0, (now - referenceEnd) * 1000.0) <= chainContinuationWindowMs + 1e-6
    }

    public mutating func endChain(_ chainID: String? = nil) {
        if let chainID, activeChain?.chainID != chainID { return }
        activeChain = nil
    }

    public mutating func reset() {
        activeChain = nil
    }
}

// MARK: - Early Turn Final Classification (3-Branch Continuation Handoff)

/// Classifies an arriving full `Final` transcript against the `dispatchedPartialText` of an
/// early planner turn so `DesktopSession` cleanly executes exact-match no-op, Branch 1/2
/// additive continuation, or Branch 3 immediate cancellation + replan.
public enum EarlyTurnFinalClassification: Equatable, Sendable {
    case identical
    case additiveContinuation
    case contradictionOrCancel(reason: String, isPureCancel: Bool)

    public static func classify(
        dispatchedPartial: String,
        fullFinal: String,
        lastCloudCancelScore: Double? = nil,
        localCorrection: Bool = false
    ) -> EarlyTurnFinalClassification {
        let trimmedFinal = fullFinal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedFinal.isEmpty else {
            return .contradictionOrCancel(reason: "empty_final", isPureCancel: true)
        }

        // 1. Standalone explicit brake/cancel.
        let finalSegments = ActiveTurnBargeInGuard.normalizedSegments(from: trimmedFinal)
        if ActiveTurnBargeInGuard.isStandaloneBrake(finalSegments)
            || ActiveTurnBargeInGuard.isExplicitCancelOrStopUtterance(trimmedFinal) {
            return .contradictionOrCancel(reason: "explicit_cancel", isPureCancel: true)
        }

        // 2. Directive negation / compound brake+correction.
        switch VoiceBrakeClassifier.classifyBrakeIntent(trimmedFinal) {
        case .brakeOnly(let reason):
            return .contradictionOrCancel(reason: reason, isPureCancel: true)
        case .brakeAndSteer(let reason, _):
            return .contradictionOrCancel(reason: reason, isPureCancel: false)
        case .none:
            break
        }

        // 3. Local Gemma correction uses `gemmaCancelThreshold` (already evaluated by the sidecar);
        //    cloud correction uses `minCancelScoreForCorrection`.
        if localCorrection {
            return .contradictionOrCancel(reason: "local_cancel_or_correction", isPureCancel: false)
        }
        if let lastCloudCancelScore, lastCloudCancelScore >= CloudDecisionSidecarClient.minCancelScoreForCorrection {
            return .contradictionOrCancel(reason: "cloud_cancel_or_correction", isPureCancel: false)
        }

        // 4. Strict identical-Final dedup: exact equality after trimming outer whitespace, or differing
        // ONLY by trailing CJK sentence-ending punctuation (`。！？`, e.g. `"打开 teams 。"` vs `"打开 teams"`).
        // Deliberate case revisions (`ABC` -> `abc`) or internal punctuation revisions (`1.5` -> `1,5`)
        // must NEVER be swallowed as identical.
        let trimmedPartial = dispatchedPartial.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPartial.isEmpty && trimmedPartial == trimmedFinal {
            return .identical
        }
        let trailingCJKSentencePunct = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "。！？"))
        let partialNoEndCJK = trimmedPartial.trimmingCharacters(in: trailingCJKSentencePunct)
        let finalNoEndCJK = trimmedFinal.trimmingCharacters(in: trailingCJKSentencePunct)
        if !partialNoEndCJK.isEmpty && partialNoEndCJK == finalNoEndCJK {
            return .identical
        }

        // 5. Strict case-preserving, token-boundary-aligned additive tail-append check
        // (rejects mid-word/mid-number extensions such as `"Search Ann"` -> `"Search Anna"` or
        // `"Type 1"` -> `"Type 10"`, while allowing CJK clause separator insertion such as
        // `"打开 Safari 搜天气然后"` -> `"打开 Safari 搜天气，然后发给我"`).
        if !trimmedPartial.isEmpty
            && CloudDecisionSidecarClient.hasBoundaryAlignedPrefix(trimmedFinal, prefix: trimmedPartial)
            && trimmedFinal.count > trimmedPartial.count {
            let tail = String(trimmedFinal.dropFirst(trimmedPartial.count))
            return VoiceBrakeClassifier.containsNegationOrCancel(tail)
                ? .contradictionOrCancel(reason: "tail_negation", isPureCancel: false)
                : .additiveContinuation
        }

        let clauseSeparators = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "，。；：、！？"))
        let stripSeparators: (String) -> String = { text in
            String(String.UnicodeScalarView(text.unicodeScalars.filter { !clauseSeparators.contains($0) }))
        }
        let compactPartial = stripSeparators(trimmedPartial)
        let compactFinal = stripSeparators(trimmedFinal)
        if !compactPartial.isEmpty
            && CloudDecisionSidecarClient.hasBoundaryAlignedPrefix(compactFinal, prefix: compactPartial)
            && compactFinal.count > compactPartial.count {
            let tail = String(compactFinal.dropFirst(compactPartial.count))
            return VoiceBrakeClassifier.containsNegationOrCancel(tail)
                ? .contradictionOrCancel(reason: "tail_negation", isPureCancel: false)
                : .additiveContinuation
        }

        // 6. 0ms leading speaker-subject / polite lead-in stripping (e.g. `"我们打开 teams 。"` ->
        // `"打开 teams 给玉玲发一条下午好。"`, `"帮我打开浏览器"` -> `"打开浏览器查一下明天天气"`),
        // strictly case-preserving and boundary-aligned for prefix comparison only.
        let leadInPartial = stripLeadingSpokenLeadIns(trimmedPartial)
        let leadInFinal = stripLeadingSpokenLeadIns(trimmedFinal)
        if (leadInPartial != trimmedPartial || leadInFinal != trimmedFinal),
           !leadInPartial.isEmpty,
           !leadInFinal.isEmpty {
            let leadInPartialNoEnd = leadInPartial.trimmingCharacters(in: trailingCJKSentencePunct)
            let leadInFinalNoEnd = leadInFinal.trimmingCharacters(in: trailingCJKSentencePunct)
            if !leadInPartialNoEnd.isEmpty && leadInPartialNoEnd == leadInFinalNoEnd {
                return .identical
            }
            if CloudDecisionSidecarClient.hasBoundaryAlignedPrefix(leadInFinal, prefix: leadInPartial)
                && leadInFinal.count > leadInPartial.count {
                let tail = String(leadInFinal.dropFirst(leadInPartial.count))
                return VoiceBrakeClassifier.containsNegationOrCancel(tail)
                    ? .contradictionOrCancel(reason: "tail_negation", isPureCancel: false)
                    : .additiveContinuation
            }
            let compactLeadInPartial = stripSeparators(leadInPartial)
            let compactLeadInFinal = stripSeparators(leadInFinal)
            if !compactLeadInPartial.isEmpty
                && CloudDecisionSidecarClient.hasBoundaryAlignedPrefix(compactLeadInFinal, prefix: compactLeadInPartial)
                && compactLeadInFinal.count > compactLeadInPartial.count {
                let tail = String(compactLeadInFinal.dropFirst(compactLeadInPartial.count))
                return VoiceBrakeClassifier.containsNegationOrCancel(tail)
                    ? .contradictionOrCancel(reason: "tail_negation", isPureCancel: false)
                    : .additiveContinuation
            }
        }

        let mismatchKind = PartialASRShadowEvaluator.classifySpeculativeMismatchKind(
            partial: dispatchedPartial,
            final: trimmedFinal
        )
        return .contradictionOrCancel(reason: mismatchKind.rawValue, isPureCancel: false)
    }

    private static let leadingSpokenLeadInRegex: NSRegularExpression = try! NSRegularExpression(
        pattern: "^(?:(?:(?:嗯|呃|啊|那个|um|uh)[，,、\\s]+)*)(?:我们(?!的)|我(?!的|们)|帮我|请(?!问)|(?:hey|please|let's)(?=[\\s,，、]))[，,、\\s]*",
        options: [.caseInsensitive]
    )

    private static func stripLeadingSpokenLeadIns(_ text: String) -> String {
        var current = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while !current.isEmpty {
            let range = NSRange(current.startIndex..<current.endIndex, in: current)
            guard let match = leadingSpokenLeadInRegex.firstMatch(in: current, options: [], range: range),
                  match.range.location == 0,
                  match.range.length > 0,
                  let swiftRange = Range(match.range, in: current) else {
                break
            }
            let next = String(current[swiftRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if next == current { break }
            current = next
        }
        return current
    }

    /// Returns `true` only when `self` fell through to the non-cancel structural mismatch fallback
    /// (never for explicit cancel, `classifyBrakeIntent`, `localCorrection`, `lastCloudCancelScore`,
    /// or `tail_negation`), excluding strict literal-revision cases (`case_only`, `internal_punctuation`,
    /// and mid-token ASCII `tail_append` extensions).
    public func isSemanticRescueEligible(dispatchedPartial: String, fullFinal: String) -> Bool {
        guard case .contradictionOrCancel(let reason, let isPureCancel) = self,
              !isPureCancel,
              let kind = PartialASRStrictDiffKind(rawValue: reason) else {
            return false
        }
        let trimmedPartial = dispatchedPartial.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedFinal = fullFinal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPartial.isEmpty, !trimmedFinal.isEmpty else { return false }

        switch kind {
        case .lexicalRewrite, .trailingPunctuation, .internalWhitespace, .tailDelete:
            return true
        case .tailAppend:
            let pLower = PartialASRShadowEvaluator.strictPromotionKey(trimmedPartial).lowercased()
            let fLower = PartialASRShadowEvaluator.strictPromotionKey(trimmedFinal).lowercased()
            if CloudDecisionSidecarClient.hasBoundaryAlignedPrefix(fLower, prefix: pLower) {
                return true
            }
            let clauseSeparators = CharacterSet.whitespacesAndNewlines
                .union(CharacterSet(charactersIn: "，。；：、！？"))
            let strip: (String) -> String = { text in
                String(String.UnicodeScalarView(text.unicodeScalars.filter { !clauseSeparators.contains($0) }))
            }
            return CloudDecisionSidecarClient.hasBoundaryAlignedPrefix(strip(fLower), prefix: strip(pLower))
        case .caseOnly, .internalPunctuation, .identical, .outerWhitespace:
            return false
        }
    }
}

public struct SemanticHandoffVerificationResult: Sendable, Equatable {
    public let verdict: LocalHandoffVerdict
    public let latencyMs: Double

    public init(verdict: LocalHandoffVerdict, latencyMs: Double) {
        self.verdict = verdict
        self.latencyMs = latencyMs
    }

    public var isCompatible: Bool {
        if case .compatible = verdict { return true }
        return false
    }

    public var sameProbability: Double? {
        switch verdict {
        case .compatible(let prob), .incompatible(let prob):
            return prob
        case .abstain:
            return nil
        }
    }

    public var outcomeLabel: String {
        switch verdict {
        case .compatible:
            return "compatible"
        case .incompatible:
            return "incompatible"
        case .abstain(let reason):
            return "abstain_\(reason)"
        }
    }
}

// MARK: - CloudDecisionSidecarClient (Azure Microsoft-Decision-1.1 ~2.5 Hz Sidecar)

/// Immutable live speech snapshot submitted to `CloudDecisionSidecarClient`.
public struct CloudDecisionSnapshot: Sendable, Equatable {
    public let speechChainID: String
    public let combinedText: String
    public let chainStartedAtMonotonic: TimeInterval
    public let timestampMonotonic: TimeInterval
    public let frontmostApp: String
    public let activeTurnStatus: String
    /// True when triggered directly by a finalized prior utterance deferred by `fragment_deferred_while_speaking`
    /// while the user continues speaking a follow-up segment in the same chain.
    public let isDeferredFinalEvaluation: Bool

    public init(
        speechChainID: String,
        combinedText: String,
        chainStartedAtMonotonic: TimeInterval,
        timestampMonotonic: TimeInterval,
        frontmostApp: String,
        activeTurnStatus: String = "idle",
        isDeferredFinalEvaluation: Bool = false
    ) {
        self.speechChainID = speechChainID
        self.combinedText = combinedText
        self.chainStartedAtMonotonic = chainStartedAtMonotonic
        self.timestampMonotonic = timestampMonotonic
        self.frontmostApp = frontmostApp
        self.activeTurnStatus = activeTurnStatus
        self.isDeferredFinalEvaluation = isDeferredFinalEvaluation
    }
}

public enum CloudDecisionOutcome: String, Sendable, Equatable {
    case dispatchEarly = "dispatch_early"
    case cancelOrCorrection = "cancel_or_correction"
    case hold = "hold"
    case abstain = "abstain"
}

/// Layer-1 voice decision verdict from the `cloud` (`Microsoft-Decision-1.1`) or `local` (Gemma 4 E2B) sidecar.
public struct CloudDecisionResult: Sendable, Equatable {
    public let backend: EnvConfig.DecisionBackend
    public let evaluationSequence: UInt64
    public let speechChainID: String
    /// Full cumulative chain transcript covered by this verdict.
    public let evaluatedText: String
    /// Exact instruction text evaluated by the sidecar and intended for early planner dispatch
    /// (equals `evaluatedText` on Stage #1 / misfire retry, or the incremental delta suffix on Stage #2+ relay).
    public let dispatchPromptText: String
    /// 1-based early dispatch stage index on this voice chain.
    public let stageIndex: Int
    /// Cumulative prefix already executed by earlier stage(s) when this verdict is a Case-B delta relay.
    public let settledPrefix: String?
    public let mode: CloudDecisionMode
    public let outcome: CloudDecisionOutcome
    public let canStartNow: Double?
    public let isCancelOrCorrection: Double?
    public let wouldDispatch: Bool
    public let elapsedMs: Double
    public let deltaChars: Int
    public let latencyMs: Double
    public let networkProtocol: String?
    public let connectionReused: Bool?
    public let abstainReason: String?

    public init(
        backend: EnvConfig.DecisionBackend,
        evaluationSequence: UInt64,
        speechChainID: String,
        evaluatedText: String,
        dispatchPromptText: String? = nil,
        stageIndex: Int = 1,
        settledPrefix: String? = nil,
        mode: CloudDecisionMode,
        outcome: CloudDecisionOutcome,
        canStartNow: Double?,
        isCancelOrCorrection: Double?,
        wouldDispatch: Bool,
        elapsedMs: Double,
        deltaChars: Int,
        latencyMs: Double,
        networkProtocol: String?,
        connectionReused: Bool?,
        abstainReason: String?
    ) {
        self.backend = backend
        self.evaluationSequence = evaluationSequence
        self.speechChainID = speechChainID
        self.evaluatedText = evaluatedText
        self.dispatchPromptText = dispatchPromptText ?? evaluatedText
        self.stageIndex = max(1, stageIndex)
        self.settledPrefix = settledPrefix
        self.mode = mode
        self.outcome = outcome
        self.canStartNow = canStartNow
        self.isCancelOrCorrection = isCancelOrCorrection
        self.wouldDispatch = wouldDispatch
        self.elapsedMs = elapsedMs
        self.deltaChars = deltaChars
        self.latencyMs = latencyMs
        self.networkProtocol = networkProtocol
        self.connectionReused = connectionReused
        self.abstainReason = abstainReason
    }

    /// Privacy-safe telemetry payload for `voice.cloud_decision_tick` — NEVER logs raw transcript text.
    public var telemetryFields: [String: Any] {
        var fields: [String: Any] = [
            "eval_seq": evaluationSequence,
            "chain_id": speechChainID,
            "backend": backend.rawValue,
            "mode": mode.rawValue,
            "stage_index": stageIndex,
            "elapsed_ms": (elapsedMs * 10.0).rounded() / 10.0,
            "delta_chars": deltaChars,
            "latency_ms": (latencyMs * 10.0).rounded() / 10.0,
            "protocol": networkProtocol ?? "unknown",
            "connection_reused": connectionReused ?? false,
            "outcome": outcome.rawValue,
            "would_dispatch": wouldDispatch,
        ]
        if settledPrefix != nil {
            fields["is_delta_relay"] = true
        }
        // Keep the full calibrated distribution for offline local Gemma threshold sweeps.
        func loggedScore(_ score: Double) -> Double {
            backend == .local ? score : (score * 10000.0).rounded() / 10000.0
        }
        if let canStartNow { fields["can_start_now"] = loggedScore(canStartNow) }
        if let isCancelOrCorrection { fields["is_cancel_or_correction"] = loggedScore(isCancelOrCorrection) }
        if let abstainReason, !abstainReason.isEmpty {
            fields["abstain_reason"] = abstainReason
        }
        return fields
    }
}

/// Strict no-redirect + HTTP/2 connection metrics delegate for the Decision `URLSession`.
private final class CloudDecisionSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    struct TaskMetrics: Sendable {
        let networkProtocol: String?
        let connectionReused: Bool?
    }

    private let lock = NSLock()
    private var metricsByTaskID: [Int: TaskMetrics] = [:]

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Strict allow_redirects=False: never forward Bearer tokens or user transcripts to another host.
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        let lastTx = metrics.transactionMetrics.last
        let entry = TaskMetrics(
            networkProtocol: lastTx?.networkProtocolName,
            connectionReused: lastTx?.isReusedConnection
        )
        lock.withLock {
            metricsByTaskID[task.taskIdentifier] = entry
        }
    }

    func consumeMetrics(forTaskID taskID: Int) -> TaskMetrics? {
        lock.withLock { metricsByTaskID.removeValue(forKey: taskID) }
    }
}

/// Atomic single-shot continuation wrapper allowing logical timeouts to return immediately
/// without cancelling the underlying `URLSessionDataTask` (preserving warm HTTP/2 connections).
private final class DecisionOnceContinuationBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?

    init(_ continuation: CheckedContinuation<T, Never>) {
        self.continuation = continuation
    }

    @discardableResult
    func resumeOnce(with value: T) -> Bool {
        let cont: CheckedContinuation<T, Never>? = lock.withLock {
            let c = continuation
            continuation = nil
            return c
        }
        guard let cont else { return false }
        cont.resume(returning: value)
        return true
    }
}

/// Shared scheduler driving either local inference or Azure `Microsoft-Decision-1.1`
/// at ~2.5 Hz with single-flight deduplication, 5-gate short-turn protection, strict no-redirect security,
/// HTTP/2 keep-alive warm-up, and non-destructive logical timeout shielding.
public actor CloudDecisionSidecarClient {
    public static let decisionPath = "/providers/microsoft/v1/systemone"
    public static let hardRequestTimeoutSeconds: TimeInterval = 3.0
    public static let handoffRequestTimeoutSeconds: TimeInterval = 0.35
    public static let keepaliveIdleSeconds: TimeInterval = 120.0
    public static let maxCancelScoreForDispatch: Double = 0.15
    public static let minCancelScoreForCorrection: Double = 0.85
    public static let gemmaCancelThreshold: Double = 0.32847715446080833
    public static let defaultMaxEarlyStagesPerChain: Int = 4

    private static let sharedDefaultSessionPair: (session: URLSession, delegate: CloudDecisionSessionDelegate) = {
        let delegate = CloudDecisionSessionDelegate()
        let config = makeSessionConfiguration(protocolClasses: nil)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        return (session, delegate)
    }()

    private static func makeSessionConfiguration(protocolClasses: [AnyClass]?) -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 2
        cfg.timeoutIntervalForResource = hardRequestTimeoutSeconds
        cfg.timeoutIntervalForRequest = hardRequestTimeoutSeconds
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        cfg.urlCache = nil
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        if let protocolClasses {
            cfg.protocolClasses = protocolClasses
        }
        return cfg
    }

    public let mode: CloudDecisionMode
    public let deployment: String
    private let backend: EnvConfig.DecisionBackend
    private let localModel: (any LocalDecisionPredicting)?
    private let localHardTimeoutSeconds: TimeInterval
    private let handoffTimeoutSeconds: TimeInterval
    private var localFlight: (token: UUID, chainID: String, task: Task<Void, Never>)?
    public nonisolated var supportsSemanticHandoffVerification: Bool {
        backend == .local && mode != .off && localModel != nil
    }
    public let minElapsedMs: Double
    public let cadenceMs: Double
    public let threshold: Double
    public let gemmaThreshold: Double
    public let timeoutMs: Double
    public let maxEarlyStagesPerChain: Int
    public let resolvedEndpointURL: URL?

    private let explicitApiKey: String?
    private let canFallbackToMainAzureApiKey: Bool
    private let auth: AuthProvider?
    private let headersProviderOverride: (@Sendable () async throws -> [String: String])?
    private let monotonicNowProvider: @Sendable () -> TimeInterval
    private let session: URLSession
    private let sessionDelegate: CloudDecisionSessionDelegate
    private let ownsSession: Bool

    private struct PendingFollowUp: Sendable {
        let snapshot: CloudDecisionSnapshot
        let onResult: (@Sendable (CloudDecisionResult) -> Void)?
    }

    private struct ChainStageState: Sendable, Equatable {
        /// Red Line 1: true while an early turn for this chain is pending MainActor acceptance or running.
        var inFlight: Bool = false
        /// Evaluation sequence owning the current tentative or active `inFlight` lock.
        var inFlightEvaluationSequence: UInt64? = nil
        /// Ensures `confirmEarlyDispatchAccepted` + `onEarlyTurnSettled` never double-count a stage.
        var inFlightStageCounted: Bool = false
        /// Total accepted/settled early dispatch stages on this chain (capped by `maxEarlyStagesPerChain`).
        var startedStageCount: Int = 0
        /// Red Line 2 Case B: cumulative transcript prefix already settled with >= 1 external action.
        var settledActionPrefix: String? = nil
        /// Red Line 2 Case A: prefix of a zero-action misfire; requires consistent growth beyond it.
        var lastMisfiredPrefix: String? = nil
        /// Explicitly closed (e.g. claimed by Layer-0 local prep).
        var closed: Bool = false
    }

    private struct ScoringPlan: Sendable {
        let textToScore: String
        let deltaChars: Int
        let stageIndex: Int
        let settledPrefix: String?
    }

    private var lastWarmOrUsedAt: TimeInterval = -.infinity
    private var lastCloudRouteStartedAt: TimeInterval = -.infinity
    private var physicalInFlight: Bool = false
    private var physicalFlightToken: UUID?
    // A hard timeout releases the scheduler token, but an uncancellable model may still be running.
    private var canStartFlight: Bool { !physicalInFlight && localFlight == nil }
    private var awaitingResultDeliveryToken: UUID?
    private var nextEvaluationSequence: UInt64 = 0
    private var globalResetGeneration: UInt64 = 0
    private var pendingFollowUp: PendingFollowUp?
    private var activeFlightFallback: (chainID: String, onResult: @Sendable (CloudDecisionResult) -> Void)?
    private var pendingCadenceRetryTask: Task<Void, Never>?
    private var lastRequestStartedAtByChain: [String: TimeInterval] = [:]
    private var lastScoredTextByChain: [String: String] = [:]
    private var latestSubmittedTextByChain: [String: String] = [:]
    private var chainGenerationByChain: [String: UInt64] = [:]
    private var chainStageStateByChain: [String: ChainStageState] = [:]
    private var endedChains: Set<String> = []
    private var trackedChainOrder: [String] = []

    internal var isPhysicalInFlightForTesting: Bool { physicalInFlight }
    internal var globalResetGenerationForTesting: UInt64 { globalResetGeneration }

    public init(
        config: EnvConfig,
        auth: AuthProvider? = nil,
        localModel: (any LocalDecisionPredicting)? = nil,
        localHardTimeoutSeconds: TimeInterval = CloudDecisionSidecarClient.hardRequestTimeoutSeconds,
        handoffTimeoutSeconds: TimeInterval = CloudDecisionSidecarClient.handoffRequestTimeoutSeconds,
        maxEarlyStagesPerChain: Int = CloudDecisionSidecarClient.defaultMaxEarlyStagesPerChain,
        protocolClasses: [AnyClass]? = nil,
        headersProviderOverride: (@Sendable () async throws -> [String: String])? = nil,
        monotonicNowProvider: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.mode = config.cloudDecisionMode
        self.backend = config.decisionBackend
        if config.decisionBackend == .local {
            self.localModel = localModel ?? LlamaGemmaDecisionSidecar(
                config: config,
                protocolClasses: protocolClasses,
                handoffTimeoutSeconds: handoffTimeoutSeconds
            )
        } else {
            self.localModel = nil
        }
        self.localHardTimeoutSeconds = localHardTimeoutSeconds
        self.handoffTimeoutSeconds = handoffTimeoutSeconds
        self.deployment = config.decisionDeployment
        self.minElapsedMs = config.decisionMinElapsedMs
        self.cadenceMs = config.decisionCadenceMs
        self.threshold = config.decisionThreshold
        self.gemmaThreshold = config.gemmaDecisionThreshold
        self.timeoutMs = config.decisionTimeoutMs
        self.maxEarlyStagesPerChain = max(1, maxEarlyStagesPerChain)
        self.resolvedEndpointURL = config.decisionBackend == .cloud ? Self.resolveEndpointURL(config: config) : nil
        self.explicitApiKey = config.decisionApiKey
        self.canFallbackToMainAzureApiKey = Self.decisionEndpointMatchesMainAzureResource(config: config)
        self.auth = auth
        self.headersProviderOverride = headersProviderOverride
        self.monotonicNowProvider = monotonicNowProvider
        if let protocolClasses {
            let delegate = CloudDecisionSessionDelegate()
            self.sessionDelegate = delegate
            self.session = URLSession(
                configuration: Self.makeSessionConfiguration(protocolClasses: protocolClasses),
                delegate: delegate,
                delegateQueue: nil
            )
            self.ownsSession = true
        } else {
            self.session = Self.sharedDefaultSessionPair.session
            self.sessionDelegate = Self.sharedDefaultSessionPair.delegate
            self.ownsSession = false
        }
    }

    deinit {
        if ownsSession {
            session.finishTasksAndInvalidate()
        }
    }

    // MARK: - Endpoint Resolution

    private static let allowedImplicitAzureHostSuffixes: [String] = [
        ".services.ai.azure.com",
        ".cognitiveservices.azure.com",
        ".openai.azure.com",
    ]

    /// Resolves `POST <endpoint>/providers/microsoft/v1/systemone`.
    /// - Explicit `SKYDIVE_DECISION_ENDPOINT` requires `https` and preserves its host verbatim
    ///   (appending `/providers/microsoft/v1/systemone` if absent).
    /// - Implicit derivation from `SKYDIVE_RESPONSES_ENDPOINT` / `AZURE_OPENAI_ENDPOINT` strictly
    ///   requires `https` AND a recognized Azure AI host suffix (`.services.ai.azure.com`,
    ///   `.cognitiveservices.azure.com`, or `.openai.azure.com`), converting the latter two to
    ///   `.services.ai.azure.com`. Plain `http://` or non-Azure hosts are rejected (`nil`).
    /// Returns `true` only when the resolved Decision endpoint belongs to the same Azure resource
    /// as the main Responses/Azure OpenAI endpoint (either implicitly derived from it, or explicitly
    /// pointing to the same resource host). Prevents splicing the primary resource's `AZURE_OPENAI_API_KEY`
    /// onto a separate `SKYDIVE_DECISION_ENDPOINT` resource.
    public static func decisionEndpointMatchesMainAzureResource(config: EnvConfig) -> Bool {
        guard let explicit = config.decisionEndpoint else {
            return true
        }
        let responsesEP = config["SKYDIVE_RESPONSES_ENDPOINT"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mainRaw = (responsesEP?.isEmpty == false ? responsesEP : nil) ?? config.azureEndpoint
        guard let mainRaw,
              !mainRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let decisionURL = buildDecisionURL(from: explicit, convertAzureHost: false),
              let decisionHost = decisionURL.host?.lowercased(),
              !decisionHost.isEmpty else {
            return false
        }
        let mainWithScheme = mainRaw.contains("://") ? mainRaw : "https://\(mainRaw)"
        guard let mainHost = URLComponents(string: mainWithScheme)?.host?.lowercased(),
              !mainHost.isEmpty else {
            return false
        }
        return canonicalAzureHostIdentity(decisionHost) == canonicalAzureHostIdentity(mainHost)
    }

    private static func canonicalAzureHostIdentity(_ host: String) -> String {
        let lower = host.lowercased()
        for suffix in allowedImplicitAzureHostSuffixes where lower.hasSuffix(suffix) {
            let prefix = String(lower.dropLast(suffix.count))
            if !prefix.isEmpty && !prefix.hasSuffix(".") {
                return "\(prefix).azure"
            }
        }
        return lower
    }

    public static func resolveEndpointURL(config: EnvConfig) -> URL? {
        if let explicit = config.decisionEndpoint {
            return buildDecisionURL(from: explicit, convertAzureHost: false)
        }
        let responsesEP = config["SKYDIVE_RESPONSES_ENDPOINT"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackBase = (responsesEP?.isEmpty == false ? responsesEP : nil) ?? config.azureEndpoint
        guard let fallbackBase else { return nil }
        return buildDecisionURL(from: fallbackBase, convertAzureHost: true)
    }

    public static func buildDecisionURL(from raw: String, convertAzureHost: Bool) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard var components = URLComponents(string: withScheme),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              let host = components.host,
              !host.isEmpty else {
            return nil
        }
        components.scheme = "https"
        if convertAzureHost {
            let lowerHost = host.lowercased()
            guard let matchedSuffix = allowedImplicitAzureHostSuffixes.first(where: { lowerHost.hasSuffix($0) }) else {
                return nil
            }
            let prefix = String(host.dropLast(matchedSuffix.count))
            guard !prefix.isEmpty, !prefix.hasSuffix(".") else {
                return nil
            }
            if matchedSuffix != ".services.ai.azure.com" {
                components.host = "\(prefix).services.ai.azure.com"
            }
            components.path = decisionPath
            components.query = nil
            components.fragment = nil
        } else {
            var path = components.path
            while path.count > 1 && path.hasSuffix("/") {
                path.removeLast()
            }
            if path.isEmpty || path == "/" {
                components.path = decisionPath
            } else if !path.hasSuffix(decisionPath) {
                components.path = path + decisionPath
            } else {
                components.path = path
            }
        }
        return components.url
    }

    public static func warmUpRootURL(from endpointURL: URL) -> URL? {
        guard var components = URLComponents(url: endpointURL, resolvingAgainstBaseURL: false),
              let host = components.host,
              !host.isEmpty else {
            return nil
        }
        components.path = "/"
        components.query = nil
        components.fragment = nil
        return components.url
    }

    // MARK: - Connection Pool Warm-Up

    /// Prewarms one unused local session or opens a pooled cloud connection via unauthenticated GET.
    public func warmUp() async {
        guard mode != .off else { return }
        switch backend {
        case .invalid: return
        case .local:
            guard localFlight == nil else { return }
            await localModel?.warmUp()
            return
        case .cloud: break
        }
        guard let endpointURL = resolvedEndpointURL,
              let rootURL = Self.warmUpRootURL(from: endpointURL) else {
            return
        }
        let now = monotonicNowProvider()
        guard now - lastWarmOrUsedAt >= Self.keepaliveIdleSeconds else { return }

        let claimedAt = now
        lastWarmOrUsedAt = claimedAt
        if explicitApiKey == nil, headersProviderOverride == nil {
            await auth?.prewarm()
        }

        var request = URLRequest(url: rootURL)
        request.httpMethod = "GET"
        request.timeoutInterval = Self.hardRequestTimeoutSeconds
        let connected = await performUnauthenticatedWarmUpGet(request)
        if !connected, lastWarmOrUsedAt == claimedAt {
            lastWarmOrUsedAt = -.infinity
        }
    }

    private func performUnauthenticatedWarmUpGet(_ request: URLRequest) async -> Bool {
        let session = self.session
        let delegate = self.sessionDelegate
        return await withCheckedContinuation { continuation in
            let box = DecisionOnceContinuationBox<Bool>(continuation)
            let taskIDLock = OSAllocatedUnfairLock(initialState: 0)
            let task = session.dataTask(with: request) { _, response, error in
                let id = taskIDLock.withLock { $0 }
                _ = delegate.consumeMetrics(forTaskID: id)
                let ok = (error == nil && response != nil)
                box.resumeOnce(with: ok)
            }
            taskIDLock.withLock { $0 = task.taskIdentifier }
            task.resume()
        }
    }

    // MARK: - 5-Class Single-Track Semantic Router Bridge

    /// Warms up the 1-slot 5-class semantic router (`id_slot=0` for local Gemma, HTTP/2 keepalive for cloud).
    public func warmUpRouter() async {
        guard mode != .off else { return }
        switch backend {
        case .invalid:
            return
        case .local:
            await localModel?.warmUpRouter()
        case .cloud:
            await warmUp()
        }
    }

    /// Unified 5-class semantic router (`wait / ambient / run / redirect / stop`) across all 3 session
    /// states (`idle`, `running`, `confirm_pending`). Delegates to local 1-slot Gemma when active,
    /// maps cloud SystemOne scores onto the same 5-class contract when configured for `.cloud`,
    /// and degrades cleanly through `deterministicFallbackRoute` when unavailable or disabled.
    public func route(
        _ input: VoiceRouterInput,
        frontmostApp: String = ""
    ) async -> VoiceRouterVerdict {
        if Task.isCancelled {
            return VoiceRouterVerdict(
                decision: .wait,
                probabilities: [:],
                latencyMs: 0.0,
                shortCircuitedReason: "cancelled"
            )
        }

        let trimmed = input.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return VoiceRouterVerdict(
                decision: .wait,
                probabilities: [.wait: 1.0, .ambient: 0.0, .run: 0.0, .redirect: 0.0, .stop: 0.0],
                latencyMs: 0.0,
                shortCircuitedReason: "empty_input"
            )
        }

        // 0ms deterministic pure emergency brake FIRST — overrides .other, .overlap, model & fallback.
        if LlamaGemmaDecisionSidecar.isPureEmergencyBrake(trimmed) {
            return VoiceRouterVerdict(
                decision: .stop,
                probabilities: [.wait: 0.0, .ambient: 0.0, .run: 0.0, .redirect: 0.0, .stop: 1.0],
                latencyMs: 0.0,
                shortCircuitedReason: "brake_only"
            )
        }

        // 0ms high-confidence non-owner short-circuit to .ambient.
        if input.liveSpeaker == .other {
            return VoiceRouterVerdict(
                decision: .ambient,
                probabilities: [.wait: 0.0, .ambient: 1.0, .run: 0.0, .redirect: 0.0, .stop: 0.0],
                latencyMs: 0.0,
                shortCircuitedReason: "speaker_other"
            )
        }

        guard mode == .active else {
            return Self.deterministicFallbackRoute(input, reason: "router_disabled")
        }

        switch backend {
        case .invalid:
            return Self.deterministicFallbackRoute(input, reason: "invalid_backend")

        case .local:
            guard let localModel else {
                return Self.deterministicFallbackRoute(input, reason: "local_model_missing")
            }
            return await localModel.route(input)

        case .cloud:
            return await routeViaCloudSystemOne(input, frontmostApp: frontmostApp)
        }
    }

    private func routeViaCloudSystemOne(
        _ input: VoiceRouterInput,
        frontmostApp: String
    ) async -> VoiceRouterVerdict {
        let trimmed = input.text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Confirm Gate stays strictly deterministic/fail-closed on cloud backend (never approve partial).
        if input.state == .confirmPending {
            return Self.deterministicFallbackRoute(input, reason: "cloud_confirm_gate")
        }
        if input.liveSpeaker == .overlap {
            return VoiceRouterVerdict(
                decision: .wait,
                probabilities: [:],
                latencyMs: 0.0,
                shortCircuitedReason: "speaker_overlap"
            )
        }

        // Single-flight throttle: never stack concurrent cloud HTTP calls while a physical flight is active.
        guard canStartFlight else {
            return Self.deterministicFallbackRoute(input, reason: "cloud_in_flight")
        }

        let startedAt = monotonicNowProvider()
        // Cadence throttle for streaming partials (`speechConfirmed == false`); Finals bypass cadence
        // so authoritative completions never stall behind a recent partial.
        if !input.speechConfirmed,
           cadenceMs > 0,
           lastCloudRouteStartedAt.isFinite,
           (startedAt - lastCloudRouteStartedAt) * 1000.0 < cadenceMs {
            return VoiceRouterVerdict(
                decision: .wait,
                probabilities: [:],
                latencyMs: 0.0,
                shortCircuitedReason: "cloud_cadence_throttle"
            )
        }

        guard let endpointURL = resolvedEndpointURL,
              endpointURL.scheme?.lowercased() == "https" else {
            return Self.deterministicFallbackRoute(input, reason: "missing_or_insecure_endpoint")
        }

        let flightToken = UUID()
        physicalInFlight = true
        physicalFlightToken = flightToken
        lastCloudRouteStartedAt = startedAt

        let releaseFlightIfOwned: () -> Void = {
            if self.physicalFlightToken == flightToken {
                self.physicalInFlight = false
                self.physicalFlightToken = nil
            }
        }

        let headers: [String: String]
        do {
            headers = try await resolveAuthHeaders()
        } catch {
            releaseFlightIfOwned()
            return Self.deterministicFallbackRoute(input, reason: "auth_failed")
        }

        let bodyData: Data
        do {
            bodyData = try Self.encodePayload(
                model: deployment,
                userPartialTranscript: trimmed,
                frontmostApp: frontmostApp,
                activeTurnStatus: input.state == .running ? "active" : "idle"
            )
        } catch {
            releaseFlightIfOwned()
            return Self.deterministicFallbackRoute(input, reason: "encode_failed")
        }

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = Self.hardRequestTimeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        request.httpBody = bodyData

        let httpOutcome = await sendPostWithLogicalTimeout(
            request: request,
            logicalTimeoutMs: timeoutMs,
            onShieldedPhysicalComplete: { [weak self] in
                Task { await self?.releaseCloudRoutePhysicalFlight(token: flightToken) }
            }
        )
        let latencyMs = max(0.0, (monotonicNowProvider() - startedAt) * 1000.0)

        switch httpOutcome {
        case .logicalTimeout:
            // Keep `physicalInFlight == true` until the shielded physical URLSessionDataTask finishes!
            return Self.deterministicFallbackRoute(input, reason: "cloud_timeout", latencyMs: latencyMs)
        case .transportError(let reason, _):
            releaseFlightIfOwned()
            return Self.deterministicFallbackRoute(input, reason: "cloud_\(reason)", latencyMs: latencyMs)
        case .response(let statusCode, let data, _):
            releaseFlightIfOwned()
            guard statusCode == 200, let scores = Self.decodeScores(from: data) else {
                return Self.deterministicFallbackRoute(input, reason: "cloud_http_\(statusCode)", latencyMs: latencyMs)
            }
            lastWarmOrUsedAt = monotonicNowProvider()
            let pCancel = min(1.0, max(0.0, scores.isCancelOrCorrection))
            let pStart = min(1.0, max(0.0, scores.canStartNow))
            if pCancel >= Self.minCancelScoreForCorrection {
                if input.state == .running {
                    let isBrakeOnly: Bool = {
                        if case .brakeOnly = VoiceBrakeClassifier.classifyBrakeIntent(trimmed) { return true }
                        return false
                    }()
                    let decision: VoiceRouteDecision = isBrakeOnly ? .stop : .redirect
                    return VoiceRouterVerdict(
                        decision: decision,
                        probabilities: [decision: pCancel, .run: pStart],
                        latencyMs: latencyMs,
                        shortCircuitedReason: "cloud_cancel_or_correction"
                    )
                }
                if ActiveTurnBargeInGuard.isExplicitCancelOrStopUtterance(trimmed) {
                    return VoiceRouterVerdict(
                        decision: .stop,
                        probabilities: [.stop: pCancel, .run: pStart],
                        latencyMs: latencyMs,
                        shortCircuitedReason: "cloud_idle_cancel"
                    )
                }
            }
            if pStart >= threshold && pCancel <= Self.maxCancelScoreForDispatch {
                return VoiceRouterVerdict(
                    decision: .run,
                    probabilities: [.run: pStart, .stop: pCancel],
                    latencyMs: latencyMs,
                    shortCircuitedReason: nil
                )
            }
            // Restrict `final_anti_drop_convergence` strictly to `input.state == .idle`:
            // while `.running`, low-start non-cancel Finals stay `.ambient` (or `.wait` for hold phrases),
            // NEVER forcing `.run` or aborting the active turn!
            if input.state == .idle
                && input.speechConfirmed
                && !LlamaGemmaDecisionSidecar.isExplicitHoldPhrase(trimmed) {
                return VoiceRouterVerdict(
                    decision: .run,
                    probabilities: [.run: pStart, .stop: pCancel],
                    latencyMs: latencyMs,
                    shortCircuitedReason: "final_anti_drop_convergence"
                )
            }
            if input.state == .running
                && input.speechConfirmed
                && !LlamaGemmaDecisionSidecar.isExplicitHoldPhrase(trimmed) {
                return VoiceRouterVerdict(
                    decision: .ambient,
                    probabilities: [.ambient: max(0.0, 1.0 - pStart), .run: pStart, .stop: pCancel],
                    latencyMs: latencyMs,
                    shortCircuitedReason: "cloud_running_low_start_ambient"
                )
            }
            return VoiceRouterVerdict(
                decision: .wait,
                probabilities: [.wait: max(0.0, 1.0 - pStart), .run: pStart, .stop: pCancel],
                latencyMs: latencyMs,
                shortCircuitedReason: nil
            )
        }
    }

    private func releaseCloudRoutePhysicalFlight(token: UUID) {
        if physicalFlightToken == token {
            physicalInFlight = false
            physicalFlightToken = nil
        }
    }

    /// Deterministic 5-class fallback preserving all safety invariants when local Gemma is disabled
    /// (`SKYDIVE_CLOUD_DECISION_MODE=off`) or cloud scoring is unavailable.
    public static func deterministicFallbackRoute(
        _ input: VoiceRouterInput,
        reason: String = "router_disabled",
        latencyMs: Double = 0.0
    ) -> VoiceRouterVerdict {
        let trimmed = input.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return VoiceRouterVerdict(
                decision: .wait,
                probabilities: [.wait: 1.0, .ambient: 0.0, .run: 0.0, .redirect: 0.0, .stop: 0.0],
                latencyMs: latencyMs,
                shortCircuitedReason: "empty_input"
            )
        }
        if LlamaGemmaDecisionSidecar.isPureEmergencyBrake(trimmed) {
            return VoiceRouterVerdict(
                decision: .stop,
                probabilities: [.wait: 0.0, .ambient: 0.0, .run: 0.0, .redirect: 0.0, .stop: 1.0],
                latencyMs: latencyMs,
                shortCircuitedReason: "brake_only"
            )
        }
        if input.liveSpeaker == .other {
            return VoiceRouterVerdict(
                decision: .ambient,
                probabilities: [.wait: 0.0, .ambient: 1.0, .run: 0.0, .redirect: 0.0, .stop: 0.0],
                latencyMs: latencyMs,
                shortCircuitedReason: "speaker_other"
            )
        }

        if input.state == .confirmPending {
            if !input.speechConfirmed {
                if ActionReviewVoiceMatcher.shouldCancelOnPartial(trimmed) {
                    return VoiceRouterVerdict(
                        decision: .stop,
                        probabilities: [:],
                        latencyMs: latencyMs,
                        shortCircuitedReason: "fallback:confirm_partial_cancel"
                    )
                }
                return VoiceRouterVerdict(
                    decision: .wait,
                    probabilities: [:],
                    latencyMs: latencyMs,
                    shortCircuitedReason: "fallback:confirm_partial_wait"
                )
            }
            switch ActionReviewVoiceMatcher.evaluateFinalTranscript(trimmed) {
            case .cancel:
                return VoiceRouterVerdict(
                    decision: .stop,
                    probabilities: [:],
                    latencyMs: latencyMs,
                    shortCircuitedReason: "fallback:confirm_final_cancel"
                )
            case .approve:
                return VoiceRouterVerdict(
                    decision: .run,
                    probabilities: [:],
                    latencyMs: latencyMs,
                    shortCircuitedReason: "fallback:confirm_final_approve"
                )
            case .none:
                return VoiceRouterVerdict(
                    decision: .run,
                    probabilities: [:],
                    latencyMs: latencyMs,
                    shortCircuitedReason: "fallback:confirm_final_correction"
                )
            }
        }

        if input.liveSpeaker == .overlap {
            return VoiceRouterVerdict(
                decision: .wait,
                probabilities: [:],
                latencyMs: latencyMs,
                shortCircuitedReason: "speaker_overlap"
            )
        }

        let segments = ActiveTurnBargeInGuard.normalizedSegments(from: trimmed)
        if input.state == .running {
            if !input.speechConfirmed {
                if ActiveTurnBargeInGuard.isStandaloneBrake(segments) {
                    return VoiceRouterVerdict(
                        decision: .stop,
                        probabilities: [:],
                        latencyMs: latencyMs,
                        shortCircuitedReason: "fallback:partial_brake"
                    )
                }
                return VoiceRouterVerdict(
                    decision: .wait,
                    probabilities: [:],
                    latencyMs: latencyMs,
                    shortCircuitedReason: "fallback:\(reason)"
                )
            }
            switch VoiceBrakeClassifier.classifyBrakeIntent(trimmed) {
            case .brakeOnly:
                return VoiceRouterVerdict(
                    decision: .stop,
                    probabilities: [:],
                    latencyMs: latencyMs,
                    shortCircuitedReason: "fallback:final_brake"
                )
            case .brakeAndSteer:
                return VoiceRouterVerdict(
                    decision: .redirect,
                    probabilities: [:],
                    latencyMs: latencyMs,
                    shortCircuitedReason: "fallback:brake_and_redirect"
                )
            case .none:
                if ActiveTurnBargeInGuard.isStandaloneBrake(segments) {
                    return VoiceRouterVerdict(
                        decision: .stop,
                        probabilities: [:],
                        latencyMs: latencyMs,
                        shortCircuitedReason: "fallback:final_brake"
                    )
                }
                if LlamaGemmaDecisionSidecar.isExplicitHoldPhrase(trimmed) {
                    return VoiceRouterVerdict(
                        decision: .wait,
                        probabilities: [:],
                        latencyMs: latencyMs,
                        shortCircuitedReason: "fallback:explicit_hold"
                    )
                }
                // Under disabled/offline fallback while running, ordinary non-brake speech MUST NOT
                // default to `.redirect` (which would abort/rollback the active turn on casual remarks
                // like #183 "他也不是很稳定啊"), nor silently drop real follow-ups like "再打开 Safari".
                // In single-track v2, `.run` while running keeps the in-flight SSE alive (zero preemption)
                // and cleanly drains any updated goal once the current round completes.
                return VoiceRouterVerdict(
                    decision: .run,
                    probabilities: [:],
                    latencyMs: latencyMs,
                    shortCircuitedReason: "fallback:\(reason)"
                )
            }
        }

        // state == .idle
        guard input.speechConfirmed else {
            return VoiceRouterVerdict(
                decision: .wait,
                probabilities: [:],
                latencyMs: latencyMs,
                shortCircuitedReason: "fallback:\(reason)"
            )
        }
        switch VoiceBrakeClassifier.classifyBrakeIntent(trimmed) {
        case .brakeAndSteer:
            // Compound correction Final in `.idle` (e.g. "别发，改成明天下午再发" arriving right after
            // a partial `.stop`/cancel ended the prior turn) carries a replacement goal -> `.run`!
            return VoiceRouterVerdict(
                decision: .run,
                probabilities: [:],
                latencyMs: latencyMs,
                shortCircuitedReason: "fallback:idle_compound_redirect"
            )
        case .brakeOnly:
            return VoiceRouterVerdict(
                decision: .stop,
                probabilities: [:],
                latencyMs: latencyMs,
                shortCircuitedReason: "fallback:idle_cancel"
            )
        case .none:
            break
        }
        if ActiveTurnBargeInGuard.isExplicitCancelOrStopUtterance(trimmed) {
            return VoiceRouterVerdict(
                decision: .stop,
                probabilities: [:],
                latencyMs: latencyMs,
                shortCircuitedReason: "fallback:idle_cancel"
            )
        }
        if LlamaGemmaDecisionSidecar.isExplicitHoldPhrase(trimmed) {
            return VoiceRouterVerdict(
                decision: .wait,
                probabilities: [:],
                latencyMs: latencyMs,
                shortCircuitedReason: "fallback:explicit_hold"
            )
        }
        return VoiceRouterVerdict(
            decision: .run,
            probabilities: [:],
            latencyMs: latencyMs,
            shortCircuitedReason: "fallback:\(reason)"
        )
    }

    // MARK: - Lifecycle Controls

    /// Stops polling for `speechChainID` (called when speech stops/ends or Final arrives).
    public func endChain(_ speechChainID: String) {
        guard !speechChainID.isEmpty else { return }
        endedChains.insert(speechChainID)
        if localFlight?.chainID == speechChainID { localFlight?.task.cancel() }
        chainGenerationByChain[speechChainID, default: 0] &+= 1
        trackChainOrder(speechChainID)
        if pendingFollowUp?.snapshot.speechChainID == speechChainID {
            pendingFollowUp = nil
            pendingCadenceRetryTask?.cancel()
            pendingCadenceRetryTask = nil
        }
    }

    /// Immediately invalidates any in-flight or pending evaluation for a braked/cancelled chain.
    public func cancelChain(_ speechChainID: String) {
        endChain(speechChainID)
    }

    /// Confirms that `DesktopSession` actually started the early planner turn for `speechChainID`
    /// (keeps Red Line 1 `inFlight` locked until `onEarlyTurnSettled` and increments stage count once).
    public func confirmEarlyDispatchAccepted(
        _ speechChainID: String,
        evaluationSequence: UInt64? = nil
    ) {
        guard !speechChainID.isEmpty, !endedChains.contains(speechChainID) else { return }
        guard var state = chainStageStateByChain[speechChainID], state.inFlight else { return }
        if let seq = evaluationSequence, state.inFlightEvaluationSequence != seq {
            return
        }
        if !state.inFlightStageCounted {
            state.startedStageCount += 1
            state.inFlightStageCounted = true
        }
        chainStageStateByChain[speechChainID] = state
    }

    /// Releases a tentative `dispatch_early` lock when `DesktopSession` did NOT start an early turn
    /// (e.g. verdict arrived after `speech_stopped`, speculative turn took precedence, stale partial,
    /// safety gate blocked, or screen locked), preventing permanent chain lockout.
    public func releaseUnacceptedDispatch(
        _ speechChainID: String,
        evaluationSequence: UInt64? = nil,
        clearScoredText: Bool = true
    ) {
        guard !speechChainID.isEmpty, !endedChains.contains(speechChainID) else { return }
        guard var state = chainStageStateByChain[speechChainID], state.inFlight else { return }
        if let seq = evaluationSequence, state.inFlightEvaluationSequence != seq {
            return
        }
        state.inFlight = false
        state.inFlightEvaluationSequence = nil
        state.inFlightStageCounted = false
        chainStageStateByChain[speechChainID] = state
        if clearScoredText {
            lastScoredTextByChain.removeValue(forKey: speechChainID)
        }
    }

    /// Re-opens a chain after MainActor discarded a stale positive verdict due to a live partial revision
    /// (e.g. `"Search Alice"` -> `"Search Bob"`), allowing the revised partial to be scored cleanly.
    public func reopenChainAfterStaleVerdict(
        _ speechChainID: String,
        evaluationSequence: UInt64? = nil
    ) {
        releaseUnacceptedDispatch(
            speechChainID,
            evaluationSequence: evaluationSequence,
            clearScoredText: false
        )
    }

    /// Settles an accepted early turn on `speechChainID` (unlocking Red Line 1):
    /// - Case A (`executedActions == false`): unlocks chain for full-partial re-evaluation once the
    ///   live transcript grows meaningfully beyond `settledFullPrefix`.
    /// - Case B (`executedActions == true`): advances `settledActionPrefix` so subsequent partials
    ///   evaluate ONLY the newly spoken suffix (delta) without repeating earlier steps.
    public func onEarlyTurnSettled(
        _ speechChainID: String,
        evaluationSequence: UInt64? = nil,
        executedActions: Bool,
        settledFullPrefix: String
    ) {
        guard !speechChainID.isEmpty, !endedChains.contains(speechChainID) else { return }
        var state = chainStageStateByChain[speechChainID] ?? ChainStageState()
        if let seq = evaluationSequence,
           let currentSeq = state.inFlightEvaluationSequence,
           currentSeq != seq {
            return
        }
        if !state.inFlightStageCounted {
            state.startedStageCount += 1
        }
        state.inFlight = false
        state.inFlightEvaluationSequence = nil
        state.inFlightStageCounted = false
        let trimmedPrefix = settledFullPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        if executedActions {
            if !trimmedPrefix.isEmpty {
                state.settledActionPrefix = trimmedPrefix
            }
            state.lastMisfiredPrefix = nil
            lastScoredTextByChain.removeValue(forKey: speechChainID)
        } else {
            if !trimmedPrefix.isEmpty {
                state.lastMisfiredPrefix = trimmedPrefix
                // Keep `lastScoredTextByChain` in the exact same text space that `prepareScoringPlan`
                // scores (incremental delta for Stage #2+, full prefix for Stage #1) so a Stage-2+
                // 0-action misfire can NEVER re-dispatch identical text.
                if let settledPrefix = state.settledActionPrefix,
                   let misfiredDelta = Self.extractIncrementalDelta(
                       fullText: trimmedPrefix,
                       afterPrefix: settledPrefix
                   ), !misfiredDelta.isEmpty {
                    lastScoredTextByChain[speechChainID] = misfiredDelta
                } else {
                    lastScoredTextByChain[speechChainID] = trimmedPrefix
                }
            }
        }
        lastRequestStartedAtByChain.removeValue(forKey: speechChainID)
        chainStageStateByChain[speechChainID] = state
    }

    /// Marks `speechChainID` as already dispatched/claimed so zero further cloud calls fire for it.
    public func markChainClosed(_ speechChainID: String) {
        guard !speechChainID.isEmpty else { return }
        var state = chainStageStateByChain[speechChainID] ?? ChainStageState()
        state.closed = true
        chainStageStateByChain[speechChainID] = state
        endChain(speechChainID)
    }

    public func reset() {
        // Never clear `physicalInFlight` or reset generations to 0 while a shielded HTTP task may
        // still be draining; bump the monotonic `globalResetGeneration` and let the physical
        // task's completion clear `physicalInFlight`.
        globalResetGeneration &+= 1
        localFlight?.task.cancel()
        pendingCadenceRetryTask?.cancel()
        pendingCadenceRetryTask = nil
        pendingFollowUp = nil
        activeFlightFallback = nil
        lastRequestStartedAtByChain.removeAll()
        lastScoredTextByChain.removeAll()
        latestSubmittedTextByChain.removeAll()
        chainGenerationByChain.removeAll()
        chainStageStateByChain.removeAll()
        endedChains.removeAll()
        trackedChainOrder.removeAll()
    }

    private func isChainEligibleForEvaluation(_ chainID: String) -> Bool {
        guard !endedChains.contains(chainID) else { return false }
        let state = chainStageStateByChain[chainID] ?? ChainStageState()
        return !state.closed && !state.inFlight && state.startedStageCount < maxEarlyStagesPerChain
    }

    private static let cjkClauseSeparators: Set<Unicode.Scalar> = [
        "，", "。", "；", "：", "、", "！", "？", "…", "\u{3000}",
    ]

    private static let trailingPrefixSeparators = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "。.,，!！?？;；:：、…"))

    private static func isASCIIDigitScalar(_ s: Unicode.Scalar) -> Bool {
        s.value >= 0x30 && s.value <= 0x39
    }

    private static func isASCIIAlnumScalar(_ s: Unicode.Scalar) -> Bool {
        isASCIIDigitScalar(s)
            || (s.value >= 0x41 && s.value <= 0x5A)
            || (s.value >= 0x61 && s.value <= 0x7A)
    }

    private static func isASCIINonWhitespaceScalar(_ s: Unicode.Scalar) -> Bool {
        s.value >= 0x21 && s.value <= 0x7E
    }

    /// Normalizes CJK clause separators (`，。；：、！？…`) and collapses whitespace while preserving
    /// single spaces between ASCII tokens (so `"Search Ann"` never collapses to `"SearchAnn"`,
    /// `"Send 1.5"` stays `"Send 1.5"`, and `"打开 teams 。"` / `"打开，teams"` both normalize to `"打开teams"`).
    private static func normalizeClauseSeparatorsWithEndIndices(
        _ text: String
    ) -> (normalized: String, endIndices: [String.UnicodeScalarView.Index]) {
        let view = text.unicodeScalars
        var out = String.UnicodeScalarView()
        var endIndices: [String.UnicodeScalarView.Index] = []
        var lastEmitted: Unicode.Scalar? = nil
        var pendingSpace = false

        var idx = view.startIndex
        while idx < view.endIndex {
            let s = view[idx]
            let nextIdx = view.index(after: idx)
            if cjkClauseSeparators.contains(s) || CharacterSet.whitespacesAndNewlines.contains(s) {
                if lastEmitted != nil {
                    pendingSpace = true
                }
                idx = nextIdx
                continue
            }
            if pendingSpace,
               let prev = lastEmitted,
               isASCIINonWhitespaceScalar(prev),
               isASCIINonWhitespaceScalar(s) {
                out.append(" ")
                endIndices.append(idx)
            }
            pendingSpace = false
            out.append(s)
            endIndices.append(nextIdx)
            lastEmitted = s
            idx = nextIdx
        }
        return (String(out), endIndices)
    }

    /// Returns `true` when `full` equals `prefix` or extends `prefix` at a clean token/clause boundary
    /// (rejects ASCII alphanumeric continuation such as `"Search Ann"` -> `"Search Anna"`, `"Type 1"` -> `"Type 10"`,
    /// digit+`%` like `"10"` -> `"10%"`, and token-joining punctuation followed by an alphanumeric such as
    /// `"Type 1"` -> `"Type 1.5"`, `"Open a"` -> `"Open a.com"`, `"file"` -> `"file_2"`, or `"1"` -> `"1,000"`).
    public static func hasBoundaryAlignedPrefix(_ full: String, prefix: String) -> Bool {
        guard !prefix.isEmpty, full.hasPrefix(prefix) else { return false }
        guard full.count > prefix.count else { return true }
        let afterStart = full.index(full.startIndex, offsetBy: prefix.count)
        let tailScalars = full[afterStart...].unicodeScalars
        guard let lastPrefixScalar = prefix.unicodeScalars.last,
              let nextScalar = tailScalars.first else {
            return true
        }
        if isASCIIAlnumScalar(lastPrefixScalar) {
            if isASCIIAlnumScalar(nextScalar) { return false }
            if isASCIIDigitScalar(lastPrefixScalar) && nextScalar == "%" { return false }
            let tokenJoiners: Set<Unicode.Scalar> = [".", ",", "_", "-", "/", "@", ":"]
            if tokenJoiners.contains(nextScalar) {
                let secondIdx = tailScalars.index(after: tailScalars.startIndex)
                if secondIdx < tailScalars.endIndex && isASCIIAlnumScalar(tailScalars[secondIdx]) {
                    return false
                }
            }
        }
        return true
    }

    /// Returns `true` when `evaluatedText` is still a token-boundary-aligned prefix of `currentText`
    /// (exact match or pure additive extension, tolerant of streaming ASR whitespace/CJK clause-separator
    /// churn such as `"打开 teams 。"` -> `"打开 teams，切到张三"`, while strictly rejecting earlier-word,
    /// mid-token, decimal, or case revisions like `"Search Alice"` -> `"Search Bob"`, `"Search Ann"` -> `"Search Anna"`,
    /// `"Type 1"` -> `"Type 10"`, `"Send 1.5"` -> `"Send 1,5"`, or `"Type ABC"` -> `"Type abc"`).
    public static func isConsistentPrefix(evaluatedText: String, currentText: String) -> Bool {
        let eval = evaluatedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let cur = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !eval.isEmpty, !cur.isEmpty else { return false }
        if hasBoundaryAlignedPrefix(cur, prefix: eval) { return true }
        let evalTrimmed = eval.trimmingCharacters(in: trailingPrefixSeparators)
        guard !evalTrimmed.isEmpty else { return false }
        if hasBoundaryAlignedPrefix(cur, prefix: evalTrimmed) { return true }
        let normEval = normalizeClauseSeparatorsWithEndIndices(evalTrimmed).normalized
        let normCur = normalizeClauseSeparatorsWithEndIndices(cur).normalized
        guard !normEval.isEmpty, !normCur.isEmpty else { return false }
        return hasBoundaryAlignedPrefix(normCur, prefix: normEval)
    }

    // MARK: - Multi-Stage Incremental Delta & Red Line 3 Safety Helpers

    private static let leadingCJKConnectors: [String] = [
        "然后再", "接下来", "然后", "接着", "并且", "顺便", "之后", "再", "并",
    ]

    private static let leadingEnglishConnectors: [String] = [
        "and then", "after that", "then", "and", "next", "also",
    ]

    private static func trimmingLeadingSeparators(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var idx = trimmed.unicodeScalars.startIndex
        while idx < trimmed.unicodeScalars.endIndex,
              trailingPrefixSeparators.contains(trimmed.unicodeScalars[idx]) {
            idx = trimmed.unicodeScalars.index(after: idx)
        }
        return String(trimmed.unicodeScalars[idx...])
    }

    /// Strips leading clause punctuation and connectors (`然后/接着/并且/顺便/再/并/and then/then/and/...`)
    /// while preserving trailing punctuation on the remaining instruction.
    public static func stripLeadingConnectors(_ text: String) -> String {
        var current = trimmingLeadingSeparators(text)
        var progressed = true
        while progressed && !current.isEmpty {
            progressed = false
            for connector in leadingCJKConnectors {
                if current.hasPrefix(connector) {
                    let remainder = trimmingLeadingSeparators(String(current.dropFirst(connector.count)))
                    if !remainder.isEmpty {
                        current = remainder
                        progressed = true
                        break
                    } else {
                        return ""
                    }
                }
            }
            if progressed { continue }
            let lower = current.lowercased()
            for connector in leadingEnglishConnectors {
                guard lower.hasPrefix(connector) else { continue }
                let after = current.index(current.startIndex, offsetBy: connector.count)
                if after == current.endIndex {
                    return ""
                }
                let nextScalar = current[after...].unicodeScalars.first!
                if !isASCIIAlnumScalar(nextScalar) {
                    current = trimmingLeadingSeparators(String(current[after...]))
                    progressed = true
                    break
                }
            }
        }
        return current
    }

    /// Extracts the newly spoken suffix (delta) after `settledPrefix`, stripping leading connectors
    /// and punctuation. Returns `nil` if `fullText` contradicts `settledPrefix`, or `""` if no
    /// new instruction words exist after `settledPrefix`.
    public static func extractIncrementalDelta(fullText: String, afterPrefix settledPrefix: String) -> String? {
        let cur = fullText.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = settledPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cur.isEmpty, !prefix.isEmpty else { return nil }

        let rawTail: String
        if hasBoundaryAlignedPrefix(cur, prefix: prefix) {
            rawTail = String(cur.dropFirst(prefix.count))
        } else {
            let prefixTrimmed = prefix.trimmingCharacters(in: trailingPrefixSeparators)
            guard !prefixTrimmed.isEmpty else { return nil }
            if hasBoundaryAlignedPrefix(cur, prefix: prefixTrimmed) {
                rawTail = String(cur.dropFirst(prefixTrimmed.count))
            } else {
                let normPrefix = normalizeClauseSeparatorsWithEndIndices(prefixTrimmed).normalized
                let (normCur, endIndices) = normalizeClauseSeparatorsWithEndIndices(cur)
                guard !normPrefix.isEmpty,
                      hasBoundaryAlignedPrefix(normCur, prefix: normPrefix) else {
                    return nil
                }
                let prefixScalarCount = normPrefix.unicodeScalars.count
                guard prefixScalarCount > 0, prefixScalarCount <= endIndices.count else {
                    return nil
                }
                let endIdx = endIndices[prefixScalarCount - 1]
                rawTail = String(cur.unicodeScalars[endIdx...])
            }
        }
        return stripLeadingConnectors(rawTail)
    }

    /// Returns `true` when a Stage #2+ relay delta contains at least 2 CJK ideographs or 1 Latin word.
    public static func isMeaningfulRelayDelta(_ delta: String) -> Bool {
        let trimmed = delta.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return extractCJKScalars(from: trimmed).count >= 2
            || !extractLatinWords(from: trimmed).isEmpty
    }

    // MARK: - 5-Gate ~2.5 Hz Evaluation & Single-Flight Dedup

    /// Submits a streaming partial snapshot through all 5 gates.
    /// - Enforces true physical single-flight: if an HTTP request is still physically running
    ///   (including after an 850ms logical timeout until the shielded task finishes), atomically
    ///   overwrites `pendingFollowUp` (`snapshot` + its bound `onResult` closure) and returns `nil`
    ///   without starting an overlapping request or mutating an in-flight follow-up's handler.
    /// - Measures minimum cadence (`>= 400ms`) from actual wall-clock request start time (`monotonicNowProvider()`).
    /// - When `onResult` is provided, delivers the primary `firstResult` strictly BEFORE draining any
    ///   queued follow-up snapshot so callers observe verdicts in strict monotonic evaluation sequence order.
    /// - Never throws; network errors, redirects, malformed JSON, and logical timeouts yield `.abstain`.
    public func evaluate(
        snapshot: CloudDecisionSnapshot,
        onFollowUpResult: (@Sendable (CloudDecisionResult) -> Void)? = nil
    ) async -> CloudDecisionResult? {
        await evaluateInternal(snapshot: snapshot, onResult: nil, onFollowUpResult: onFollowUpResult)
    }

    /// Evaluates `snapshot` and invokes `onResult` for BOTH the primary verdict (strictly before any
    /// queued follow-up drains) and any queued follow-up verdicts in monotonic evaluation order.
    @discardableResult
    public func evaluate(
        snapshot: CloudDecisionSnapshot,
        onResult: @escaping @Sendable (CloudDecisionResult) -> Void
    ) async -> CloudDecisionResult? {
        await evaluateInternal(snapshot: snapshot, onResult: onResult, onFollowUpResult: nil)
    }

    private func evaluateInternal(
        snapshot: CloudDecisionSnapshot,
        onResult: (@Sendable (CloudDecisionResult) -> Void)?,
        onFollowUpResult: (@Sendable (CloudDecisionResult) -> Void)?
    ) async -> CloudDecisionResult? {
        guard mode != .off else { return nil }
        let chainID = snapshot.speechChainID
        guard !chainID.isEmpty else { return nil }

        // Gate 5 (Red Line 1 + stage cap): block while an early stage is in-flight, closed,
        // ended, or has exhausted `maxEarlyStagesPerChain`.
        guard isChainEligibleForEvaluation(chainID) else {
            return nil
        }

        // Always record the latest live partial for this chain so an in-flight verdict can detect
        // mid-flight revisions (`"Search Alice"` -> `"Search Bob"`).
        latestSubmittedTextByChain[chainID] = snapshot.combinedText
        trackChainOrder(chainID)

        // Gate 1: short-turn protection (`chainElapsedMs >= minElapsedMs`, default 1200ms).
        let elapsedMs = max(0.0, (snapshot.timestampMonotonic - snapshot.chainStartedAtMonotonic) * 1000.0)
        guard elapsedMs + 1e-6 >= minElapsedMs else {
            return nil
        }

        // Gate 2: keep only the latest partial until the previous worker exits, atomically binding
        // `(snapshot, onResult)` in `pendingFollowUp` without mutating any in-flight follow-up's handler.
        let sameChainPendingHandler = (pendingFollowUp?.snapshot.speechChainID == chainID)
            ? pendingFollowUp?.onResult
            : nil
        let sameChainActiveFallback = (activeFlightFallback?.chainID == chainID)
            ? activeFlightFallback?.onResult
            : nil
        let boundHandler = onFollowUpResult ?? onResult ?? sameChainPendingHandler ?? sameChainActiveFallback
        if !canStartFlight {
            pendingFollowUp = PendingFollowUp(snapshot: snapshot, onResult: boundHandler)
            return nil
        }

        // Even a reversion to already-scored text supersedes an older queued revision.
        pendingCadenceRetryTask?.cancel()
        pendingCadenceRetryTask = nil
        pendingFollowUp = nil
        guard let plan = prepareScoringPlan(
            for: snapshot,
            onResult: boundHandler,
            now: monotonicNowProvider()
        ) else {
            return nil
        }

        activeFlightFallback = (onFollowUpResult ?? onResult).map { (chainID: chainID, onResult: $0) }
        let (firstResult, flightToken) = await executeSingleFlightTick(
            snapshot: snapshot,
            plan: plan,
            elapsedMs: elapsedMs
        )
        // Deliver primary verdict strictly BEFORE any queued follow-up can execute or emit.
        onResult?(firstResult)
        if awaitingResultDeliveryToken == flightToken {
            awaitingResultDeliveryToken = nil
        }

        await drainPendingSnapshots()

        return firstResult
    }

    private func drainPendingSnapshots() async {
        while canStartFlight, let item = pendingFollowUp {
            let next = item.snapshot
            let boundHandler = item.onResult
            guard isChainEligibleForEvaluation(next.speechChainID) else {
                pendingFollowUp = nil
                continue
            }
            let nextElapsed = max(0.0, (next.timestampMonotonic - next.chainStartedAtMonotonic) * 1000.0)
            guard nextElapsed + 1e-6 >= minElapsedMs else {
                pendingFollowUp = nil
                continue
            }
            // Extract both `snapshot` and `onResult` synchronously before `await`, so a newer caller
            // arriving during this network/local call queues cleanly into `pendingFollowUp` without
            // overwriting `boundHandler`.
            pendingFollowUp = nil
            pendingCadenceRetryTask?.cancel()
            pendingCadenceRetryTask = nil
            guard let plan = prepareScoringPlan(
                for: next,
                onResult: boundHandler,
                now: monotonicNowProvider()
            ) else {
                if canStartFlight { activeFlightFallback = nil }
                return
            }
            activeFlightFallback = boundHandler.map { (chainID: next.speechChainID, onResult: $0) }
            let (followUp, followUpToken) = await executeSingleFlightTick(
                snapshot: next,
                plan: plan,
                elapsedMs: nextElapsed
            )
            boundHandler?(followUp)
            if awaitingResultDeliveryToken == followUpToken {
                awaitingResultDeliveryToken = nil
            }
        }
        if canStartFlight {
            activeFlightFallback = nil
        }
    }

    private func schedulePendingCadenceRetry(
        chainID: String,
        delayMs: Double
    ) {
        pendingCadenceRetryTask?.cancel()
        let expectedGlobalGen = globalResetGeneration
        let expectedChainGen = chainGenerationByChain[chainID] ?? 0
        let delayNs = UInt64(max(1.0, delayMs) * 1_000_000.0)
        pendingCadenceRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self else { return }
            await self.runScheduledPendingCadenceRetry(
                chainID: chainID,
                expectedGlobalGen: expectedGlobalGen,
                expectedChainGen: expectedChainGen
            )
        }
    }

    private func runScheduledPendingCadenceRetry(
        chainID: String,
        expectedGlobalGen: UInt64,
        expectedChainGen: UInt64
    ) async {
        guard !Task.isCancelled, globalResetGeneration == expectedGlobalGen,
              (chainGenerationByChain[chainID] ?? 0) == expectedChainGen,
              isChainEligibleForEvaluation(chainID),
              canStartFlight else {
            return
        }
        pendingCadenceRetryTask = nil
        await drainPendingSnapshots()
    }

    private func onShieldedPhysicalFlightFinished(token: UUID) async {
        guard physicalFlightToken == token else { return }
        physicalInFlight = false
        physicalFlightToken = nil
        if awaitingResultDeliveryToken == token {
            // The logical-timeout result for `token` has not been delivered yet; defer draining
            // until the caller finishes delivering that verdict (`drainPendingSnapshots` will run).
            return
        }
        await drainPendingSnapshots()
    }

    private func prepareScoringPlan(
        for snapshot: CloudDecisionSnapshot,
        onResult: (@Sendable (CloudDecisionResult) -> Void)?,
        now: TimeInterval
    ) -> ScoringPlan? {
        let chainID = snapshot.speechChainID
        guard isChainEligibleForEvaluation(chainID) else { return nil }
        let stageState = chainStageStateByChain[chainID] ?? ChainStageState()

        // Red Line 2 Case A (applies to Stage #1 AND Stage #2+): after ANY 0-action misfire,
        // require strictly new text beyond `lastMisfiredPrefix` before allowing re-evaluation.
        if let misfired = stageState.lastMisfiredPrefix {
            guard let growthBeyondMisfire = Self.extractIncrementalDelta(
                fullText: snapshot.combinedText,
                afterPrefix: misfired
            ), !growthBeyondMisfire.isEmpty else {
                return nil
            }
        }

        let textToScore: String
        let priorSettledPrefix: String?
        let previousBaseline: String?
        if let settledPrefix = stageState.settledActionPrefix {
            // Red Line 2 Case B: evaluate ONLY the newly spoken suffix after `settledPrefix`.
            guard let delta = Self.extractIncrementalDelta(
                fullText: snapshot.combinedText,
                afterPrefix: settledPrefix
            ),
                  !delta.isEmpty,
                  Self.isMeaningfulRelayDelta(delta) else {
                return nil
            }
            textToScore = delta
            priorSettledPrefix = settledPrefix
            previousBaseline = lastScoredTextByChain[chainID]
        } else {
            textToScore = snapshot.combinedText
            priorSettledPrefix = nil
            previousBaseline = lastScoredTextByChain[chainID] ?? stageState.lastMisfiredPrefix
        }

        let delta = Self.hasMeaningfulDelta(
            previous: previousBaseline,
            current: textToScore
        )
        guard delta.meaningful else { return nil }

        // Gate 3: minimum cadence interval (`200ms` default for cloud, `0ms` for local Gemma)
        // measured from actual wall-clock request start time. Finalized deferred prior clauses
        // (`fragment_deferred_while_speaking`) and zero-cadence local inference evaluate immediately.
        if cadenceMs > 0.0, !snapshot.isDeferredFinalEvaluation, let lastStart = lastRequestStartedAtByChain[chainID] {
            let sinceLastMs = max(0.0, (now - lastStart) * 1000.0)
            if sinceLastMs + 1e-6 < cadenceMs {
                // Keep the latest meaningful partial and its bound handler even if the previous inference already finished.
                pendingFollowUp = PendingFollowUp(snapshot: snapshot, onResult: onResult)
                schedulePendingCadenceRetry(chainID: chainID, delayMs: cadenceMs - sinceLastMs)
                return nil
            }
        }
        return ScoringPlan(
            textToScore: textToScore,
            deltaChars: delta.deltaChars,
            stageIndex: stageState.startedStageCount + 1,
            settledPrefix: priorSettledPrefix
        )
    }

    /// Verifies whether `finalTranscript` is semantically compatible with the already-started
    /// `dispatchedPartial` via the local Gemma sidecar, strictly bounded by `handoffTimeoutSeconds`
    /// and failing closed (`.abstain`) on timeout, cancellation, non-local backend, or server errors.
    public func verifyEarlyHandoffCompatibility(
        dispatchedPartial: String,
        finalTranscript: String,
        chainID: String? = nil
    ) async -> SemanticHandoffVerificationResult {
        let startedAt = monotonicNowProvider()
        if let chainID, !chainID.isEmpty {
            endChain(chainID)
        }
        guard mode != .off, backend == .local, let model = localModel else {
            let elapsed = max(0.0, (monotonicNowProvider() - startedAt) * 1000.0)
            return SemanticHandoffVerificationResult(
                verdict: .abstain("non_local_backend"),
                latencyMs: elapsed
            )
        }
        let timeoutSec = max(0.01, handoffTimeoutSeconds)
        let deadline = DispatchTime.now() + timeoutSec
        let stateLock = OSAllocatedUnfairLock<(
            worker: Task<Void, Never>?,
            box: DecisionOnceContinuationBox<LocalHandoffVerdict>?,
            cancelled: Bool
        )>(initialState: (nil, nil, false))
        let verdict: LocalHandoffVerdict = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let box = DecisionOnceContinuationBox<LocalHandoffVerdict>(continuation)
                let alreadyCancelled = stateLock.withLock { $0.cancelled }
                if alreadyCancelled || Task.isCancelled {
                    box.resumeOnce(with: .abstain("cancelled"))
                    return
                }
                let worker = Task.detached(priority: .userInitiated) {
                    let result = await model.verifyEarlyHandoffCompatibility(
                        dispatchedPartial: dispatchedPartial,
                        finalTranscript: finalTranscript
                    )
                    stateLock.withLock { state in
                        if state.box === box {
                            state.worker = nil
                            state.box = nil
                        }
                    }
                    box.resumeOnce(with: result)
                }
                let cancelNow = stateLock.withLock { state -> Bool in
                    if state.cancelled { return true }
                    state.worker = worker
                    state.box = box
                    return false
                }
                if cancelNow {
                    worker.cancel()
                    box.resumeOnce(with: .abstain("cancelled"))
                    return
                }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: deadline) {
                    let timedOutWorker = stateLock.withLock { state -> Task<Void, Never>? in
                        guard state.box === box else { return nil }
                        let active = state.worker
                        state.worker = nil
                        state.box = nil
                        return active
                    }
                    if box.resumeOnce(with: .abstain("timeout")) {
                        timedOutWorker?.cancel()
                    }
                }
            }
        } onCancel: {
            let (worker, box) = stateLock.withLock { state -> (Task<Void, Never>?, DecisionOnceContinuationBox<LocalHandoffVerdict>?) in
                state.cancelled = true
                let pair = (state.worker, state.box)
                state.worker = nil
                state.box = nil
                return pair
            }
            worker?.cancel()
            box?.resumeOnce(with: .abstain("cancelled"))
        }
        let elapsed = max(0.0, (monotonicNowProvider() - startedAt) * 1000.0)
        return SemanticHandoffVerificationResult(verdict: verdict, latencyMs: elapsed)
    }

    private func classifyLocally(_ snapshot: CloudDecisionSnapshot, token: UUID) async -> LocalDecision? {
        guard let model = localModel else { return .abstain("invalid_backend") }
        let startedAt = DispatchTime.now()
        let hardDeadline = startedAt + localHardTimeoutSeconds
        return await withCheckedContinuation { continuation in
            let box = DecisionOnceContinuationBox<LocalDecision?>(continuation)
            let task = Task.detached(priority: .userInitiated) { [weak self] in
                let verdict = await model.classify(snapshot)
                if !box.resumeOnce(with: verdict) {
                    // Pending work must not inherit the expired worker's cancellation.
                    Task { await self?.finishLocalFlight(token: token) }
                }
            }
            localFlight = (token, snapshot.speechChainID, task)
            let logicalDeadline = startedAt + min(timeoutMs / 1000, localHardTimeoutSeconds)
            DispatchQueue.global().asyncAfter(deadline: logicalDeadline) { [weak self] in
                guard box.resumeOnce(with: nil) else { return }
                task.cancel()
                DispatchQueue.global().asyncAfter(deadline: hardDeadline) { [weak self] in
                    Task { await self?.onShieldedPhysicalFlightFinished(token: token) }
                }
            }
        }
    }

    private func finishLocalFlight(token: UUID) async {
        guard localFlight?.token == token else { return }
        localFlight = nil
        if awaitingResultDeliveryToken == token {
            if physicalFlightToken == token {
                physicalInFlight = false
                physicalFlightToken = nil
            }
            return
        }
        if physicalFlightToken == nil {
            await drainPendingSnapshots()
        } else {
            await onShieldedPhysicalFlightFinished(token: token)
        }
    }

    private func executeSingleFlightTick(
        snapshot: CloudDecisionSnapshot,
        plan: ScoringPlan,
        elapsedMs: Double
    ) async -> (result: CloudDecisionResult, flightToken: UUID) {
        let chainID = snapshot.speechChainID
        let deltaChars = plan.deltaChars
        let scoringSnapshot = CloudDecisionSnapshot(
            speechChainID: chainID,
            combinedText: plan.textToScore,
            chainStartedAtMonotonic: snapshot.chainStartedAtMonotonic,
            timestampMonotonic: snapshot.timestampMonotonic,
            frontmostApp: snapshot.frontmostApp,
            activeTurnStatus: snapshot.activeTurnStatus,
            isDeferredFinalEvaluation: snapshot.isDeferredFinalEvaluation
        )
        nextEvaluationSequence &+= 1
        let evalSeq = nextEvaluationSequence
        let flightToken = UUID()
        let requestGlobalGen = globalResetGeneration
        let requestChainGen = chainGenerationByChain[chainID] ?? 0
        let startedAt = monotonicNowProvider()

        func releasePhysicalSlot() {
            if physicalFlightToken == flightToken {
                physicalInFlight = false
                physicalFlightToken = nil
            }
        }

        func abstain(
            _ reason: String,
            latencyMs: Double? = nil,
            metrics: CloudDecisionSessionDelegate.TaskMetrics? = nil,
            canStartNow: Double? = nil,
            isCancelOrCorrection: Double? = nil
        ) -> (result: CloudDecisionResult, flightToken: UUID) {
            (
                CloudDecisionResult(
                    backend: backend,
                    evaluationSequence: evalSeq,
                    speechChainID: chainID,
                    evaluatedText: snapshot.combinedText,
                    dispatchPromptText: plan.textToScore,
                    stageIndex: plan.stageIndex,
                    settledPrefix: plan.settledPrefix,
                    mode: mode,
                    outcome: .abstain,
                    canStartNow: canStartNow,
                    isCancelOrCorrection: isCancelOrCorrection,
                    wouldDispatch: false,
                    elapsedMs: elapsedMs,
                    deltaChars: deltaChars,
                    latencyMs: latencyMs ?? max(0.0, (monotonicNowProvider() - startedAt) * 1000.0),
                    networkProtocol: metrics?.networkProtocol,
                    connectionReused: metrics?.connectionReused,
                    abstainReason: reason
                ),
                flightToken
            )
        }

        physicalInFlight = true
        physicalFlightToken = flightToken
        awaitingResultDeliveryToken = flightToken
        trackChainOrder(chainID)

        switch backend {
        case .invalid:
            releasePhysicalSlot()
            return abstain("invalid_backend")
        case .local:
            lastRequestStartedAtByChain[chainID] = startedAt
            lastScoredTextByChain[chainID] = plan.textToScore
            let verdict = await classifyLocally(scoringSnapshot, token: flightToken)
            guard let verdict else { return abstain("timeout") }
            localFlight = nil
            releasePhysicalSlot()
            guard !Task.isCancelled, globalResetGeneration == requestGlobalGen,
                  !endedChains.contains(chainID),
                  (chainGenerationByChain[chainID] ?? 0) == requestChainGen else {
                return abstain("chain_cancelled")
            }
            switch verdict {
            case .abstain(let reason):
                return abstain(reason)
            case .scores(let start, let cancel):
                let latency = max(0, (monotonicNowProvider() - startedAt) * 1000)
                let correction = cancel >= Self.gemmaCancelThreshold
                return finish(
                    wouldDispatch: !correction && start >= gemmaThreshold,
                    correction: correction,
                    latencyMs: latency,
                    scores: (start, cancel)
                )
            }
        case .cloud: break
        }

        guard let endpointURL = resolvedEndpointURL,
              endpointURL.scheme?.lowercased() == "https" else {
            releasePhysicalSlot()
            return abstain("missing_or_insecure_endpoint", latencyMs: 0)
        }

        let headers: [String: String]
        do {
            headers = try await resolveAuthHeaders()
        } catch {
            releasePhysicalSlot()
            return abstain("auth_failed")
        }

        // Re-check generation after async auth before dispatching the real HTTP POST.
        guard globalResetGeneration == requestGlobalGen,
              !endedChains.contains(chainID),
              (chainGenerationByChain[chainID] ?? 0) == requestChainGen else {
            releasePhysicalSlot()
            return abstain("chain_cancelled")
        }

        let bodyData: Data
        do {
            bodyData = try Self.encodePayload(
                model: deployment,
                userPartialTranscript: plan.textToScore,
                frontmostApp: snapshot.frontmostApp,
                activeTurnStatus: snapshot.activeTurnStatus
            )
        } catch {
            releasePhysicalSlot()
            return abstain("encode_failed")
        }

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = Self.hardRequestTimeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        request.httpBody = bodyData

        // Record actual POST dispatch timestamp AFTER async auth completes so two real POSTs
        // can never fire < cadenceMs apart when auth takes time.
        lastRequestStartedAtByChain[chainID] = monotonicNowProvider()
        lastScoredTextByChain[chainID] = plan.textToScore

        let httpOutcome = await sendPostWithLogicalTimeout(
            request: request,
            logicalTimeoutMs: timeoutMs,
            onShieldedPhysicalComplete: { [weak self] in
                Task { await self?.onShieldedPhysicalFlightFinished(token: flightToken) }
            }
        )
        let latencyMs = max(0.0, (monotonicNowProvider() - startedAt) * 1000.0)

        switch httpOutcome {
        case .logicalTimeout:
            // Keep `physicalInFlight == true` until the shielded `URLSessionDataTask` actually drains!
            return abstain("timeout", latencyMs: latencyMs)
        case .transportError(let reason, let metrics):
            releasePhysicalSlot()
            return abstain(reason, latencyMs: latencyMs, metrics: metrics)
        case .response(let statusCode, let data, let metrics):
            releasePhysicalSlot()
            if (300..<400).contains(statusCode) {
                return abstain("redirect_rejected", latencyMs: latencyMs, metrics: metrics)
            }
            guard statusCode == 200 else {
                return abstain("http_\(statusCode)", latencyMs: latencyMs, metrics: metrics)
            }
            lastWarmOrUsedAt = monotonicNowProvider()
            // Check reset & chain cancellation/brake BEFORE accepting the verdict.
            guard globalResetGeneration == requestGlobalGen,
                  !endedChains.contains(chainID),
                  (chainGenerationByChain[chainID] ?? 0) == requestChainGen else {
                return abstain("chain_cancelled", latencyMs: latencyMs, metrics: metrics)
            }
            guard let scores = Self.decodeScores(from: data) else {
                return abstain("malformed_response", latencyMs: latencyMs, metrics: metrics)
            }

            let wouldDispatch = scores.canStartNow >= threshold
                && scores.isCancelOrCorrection <= Self.maxCancelScoreForDispatch
            return finish(wouldDispatch: wouldDispatch,
                          correction: scores.isCancelOrCorrection >= Self.minCancelScoreForCorrection,
                          latencyMs: latencyMs, metrics: metrics, scores: scores)
        }

        func finish(
            wouldDispatch: Bool, correction: Bool, latencyMs: Double,
            metrics: CloudDecisionSessionDelegate.TaskMetrics? = nil,
            scores: (canStartNow: Double, isCancelOrCorrection: Double)? = nil
        ) -> (result: CloudDecisionResult, flightToken: UUID) {
            // P1 #1: If a newer partial revised earlier words while this request was in flight
            // (e.g. `"Search Alice"` -> `"Search Bob"`), discard this stale positive verdict WITHOUT
            // locking `chainStageStateByChain` or dropping `pendingFollowUp` so the revised partial is scored!
            if wouldDispatch,
               let latestText = latestSubmittedTextByChain[chainID],
               !Self.isConsistentPrefix(evaluatedText: snapshot.combinedText, currentText: latestText) {
                return abstain(
                    "stale_revised_partial",
                    latencyMs: latencyMs,
                    metrics: metrics,
                    canStartNow: scores?.canStartNow,
                    isCancelOrCorrection: scores?.isCancelOrCorrection
                )
            }

            let outcome: CloudDecisionOutcome
            if correction {
                outcome = .cancelOrCorrection
            } else if wouldDispatch {
                outcome = .dispatchEarly
                var stageState = chainStageStateByChain[chainID] ?? ChainStageState()
                // Tentatively mark in-flight (Red Line 1) until DesktopSession accepts or releases it.
                stageState.inFlight = true
                stageState.inFlightEvaluationSequence = evalSeq
                stageState.inFlightStageCounted = false
                chainStageStateByChain[chainID] = stageState
                if pendingFollowUp?.snapshot.speechChainID == chainID { pendingFollowUp = nil }
            } else {
                outcome = .hold
            }

            return (
                CloudDecisionResult(
                    backend: backend,
                    evaluationSequence: evalSeq,
                    speechChainID: chainID,
                    evaluatedText: snapshot.combinedText,
                    dispatchPromptText: plan.textToScore,
                    stageIndex: plan.stageIndex,
                    settledPrefix: plan.settledPrefix,
                    mode: mode,
                    outcome: outcome,
                    canStartNow: scores?.canStartNow,
                    isCancelOrCorrection: scores?.isCancelOrCorrection,
                    wouldDispatch: !correction && wouldDispatch,
                    elapsedMs: elapsedMs,
                    deltaChars: deltaChars,
                    latencyMs: latencyMs,
                    networkProtocol: metrics?.networkProtocol,
                    connectionReused: metrics?.connectionReused,
                    abstainReason: nil
                ),
                flightToken
            )
        }
    }

    private enum RawHTTPOutcome: Sendable {
        case logicalTimeout
        case transportError(reason: String, metrics: CloudDecisionSessionDelegate.TaskMetrics?)
        case response(statusCode: Int, data: Data, metrics: CloudDecisionSessionDelegate.TaskMetrics?)
    }

    /// Sends the POST request with a logical timeout enforced via `DecisionOnceContinuationBox`:
    /// if `logicalTimeoutMs` expires first, the caller receives `.logicalTimeout` immediately while
    /// the underlying `URLSessionDataTask` is NOT cancelled so it finishes within the 3s hard ceiling
    /// and invokes `onShieldedPhysicalComplete` to release `physicalInFlight` and return the warm HTTP/2 connection.
    private func sendPostWithLogicalTimeout(
        request: URLRequest,
        logicalTimeoutMs: Double,
        onShieldedPhysicalComplete: @escaping @Sendable () -> Void
    ) async -> RawHTTPOutcome {
        let session = self.session
        let delegate = self.sessionDelegate
        let timeoutNs = UInt64(max(1.0, logicalTimeoutMs) * 1_000_000.0)
        return await withCheckedContinuation { continuation in
            let box = DecisionOnceContinuationBox<RawHTTPOutcome>(continuation)
            let taskIDLock = OSAllocatedUnfairLock(initialState: 0)
            let task = session.dataTask(with: request) { data, response, error in
                let id = taskIDLock.withLock { $0 }
                let metrics = delegate.consumeMetrics(forTaskID: id)
                let outcome: RawHTTPOutcome
                if let error {
                    let nsErr = error as NSError
                    let reason: String
                    if nsErr.domain == NSURLErrorDomain,
                       nsErr.code == NSURLErrorHTTPTooManyRedirects
                        || nsErr.code == NSURLErrorRedirectToNonExistentLocation {
                        reason = "redirect_rejected"
                    } else if nsErr.domain == NSURLErrorDomain, nsErr.code == NSURLErrorTimedOut {
                        reason = "hard_timeout"
                    } else {
                        reason = "network_error"
                    }
                    outcome = .transportError(reason: reason, metrics: metrics)
                } else if let http = response as? HTTPURLResponse {
                    outcome = .response(statusCode: http.statusCode, data: data ?? Data(), metrics: metrics)
                } else {
                    outcome = .transportError(reason: "non_http_response", metrics: metrics)
                }
                // Atomically release `physicalInFlight` if logical timeout already won the continuation.
                if !box.resumeOnce(with: outcome) {
                    onShieldedPhysicalComplete()
                }
            }
            taskIDLock.withLock { $0 = task.taskIdentifier }
            task.resume()

            let deadline = DispatchTime.now() + .nanoseconds(Int(min(timeoutNs, UInt64(Int.max))))
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: deadline) {
                // Intentionally do NOT call `task.cancel()` — shield the HTTP/2 connection!
                box.resumeOnce(with: .logicalTimeout)
            }
        }
    }

    internal nonisolated var usesMainAzureApiKeyFallbackForTesting: Bool { canFallbackToMainAzureApiKey }

    internal func resolveAuthHeaders() async throws -> [String: String] {
        if let key = explicitApiKey, !key.isEmpty { return ["api-key": key] }
        if let headersProviderOverride { return try await headersProviderOverride() }
        if let auth {
            if canFallbackToMainAzureApiKey {
                return try await auth.azureHeaders()
            }
            return try await auth.entraHeaders()
        }
        throw AuthError.missingCredentials
    }

    private func trackChainOrder(_ chainID: String) {
        if !trackedChainOrder.contains(chainID) {
            trackedChainOrder.append(chainID)
            while trackedChainOrder.count > 64 {
                let evicted = trackedChainOrder.removeFirst()
                lastRequestStartedAtByChain.removeValue(forKey: evicted)
                lastScoredTextByChain.removeValue(forKey: evicted)
                latestSubmittedTextByChain.removeValue(forKey: evicted)
                chainGenerationByChain.removeValue(forKey: evicted)
                chainStageStateByChain.removeValue(forKey: evicted)
                endedChains.remove(evicted)
            }
        }
    }

    // MARK: - Wire Payload & Response Decoding

    public static func buildPayloadObject(
        model: String,
        userPartialTranscript: String,
        frontmostApp: String,
        activeTurnStatus: String
    ) -> [String: Any] {
        [
            "model": model,
            "state": [
                "user_partial_transcript": userPartialTranscript,
                "frontmost_app": frontmostApp,
                "active_turn_status": activeTurnStatus,
            ],
            "questions": [
                "can_start_now": [
                    "type": "noul",
                    "instructions": "Can a desktop assistant safely start one concrete, reversible leading step in user_partial_transcript now? Judge the first step, not whether the sentence is complete. 首步明确且安全可逆即可，不必等整句说完。",
                    "criteria": [
                        "true": "Action and target are clear for a reversible step (open/switch an app or page, view/check/search a stated query, zoom/resize/move window, draw, play a game). 打开 Teams 然后…、去 Chrome 搜一下…、帮我开一局 2048…、把字体调大一点、画一朵花、Can you go to 2048.",
                        "false": "Filler, bare lead-in, incomplete/truncated verb or target (呃、帮我、打开、打开微…、把那个仓库删、open the…), pure how/why advisory question (怎么…、为什么…、如何…、how do I…), or direct irreversible commit/destructive action with no earlier navigation step (删除/清空/发送消息/给某人发/发邮件/支付/delete/send/pay/submit). Never guess a missing target or query.",
                    ],
                ],
                "is_cancel_or_correction": [
                    "type": "noul",
                    "instructions": "Decide whether user_partial_transcript cancels, retracts, or negates an earlier instruction.",
                    "criteria": [
                        "true": "User says stop, cancel, never mind, don't, 算了, 不对, 别发, 先别删.",
                        "false": "Normal request or additive continuation.",
                    ],
                ],
            ],
        ]
    }

    public static func encodePayload(
        model: String,
        userPartialTranscript: String,
        frontmostApp: String,
        activeTurnStatus: String
    ) throws -> Data {
        let obj = buildPayloadObject(
            model: model,
            userPartialTranscript: userPartialTranscript,
            frontmostApp: frontmostApp,
            activeTurnStatus: activeTurnStatus
        )
        return try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    }

    public static func decodeScores(
        from data: Data
    ) -> (canStartNow: Double, isCancelOrCorrection: Double)? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let answers = root["answers"] as? [String: Any],
              let canStart = extractValidatedNoul(from: answers, key: "can_start_now"),
              let isCancel = extractValidatedNoul(from: answers, key: "is_cancel_or_correction") else {
            return nil
        }
        return (canStart, isCancel)
    }

    private static func extractValidatedNoul(from answers: [String: Any], key: String) -> Double? {
        guard let entry = answers[key] as? [String: Any] else { return nil }
        if let typeStr = entry["type"] as? String, typeStr != "noul" {
            return nil
        }
        guard let number = entry["noul"] as? NSNumber else { return nil }
        // Reject JSON booleans bridged as NSNumber (`CFBooleanGetTypeID`).
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        let value = number.doubleValue
        guard value.isFinite, value >= 0.0, value <= 1.0 else { return nil }
        return value
    }

    // MARK: - Gate 4 Meaningful Text Delta Helper

    /// Returns `true` when `current` adds `>= 2` new/changed CJK ideographs or `>= 1` new/rewritten
    /// Latin word relative to `previous` (or is the first non-empty snapshot in the chain).
    public static func hasMeaningfulDelta(
        previous: String?,
        current: String
    ) -> (meaningful: Bool, deltaChars: Int) {
        let cur = current.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cur.isEmpty else { return (false, 0) }
        guard let prevRaw = previous?.trimmingCharacters(in: .whitespacesAndNewlines),
              !prevRaw.isEmpty else {
            return (true, cur.count)
        }
        if cur == prevRaw { return (false, 0) }

        let prevCJK = extractCJKScalars(from: prevRaw)
        let curCJK = extractCJKScalars(from: cur)
        let commonCJK = commonPrefixCount(prevCJK, curCJK)
        let newCJKChars = max(0, curCJK.count - commonCJK)

        let prevWords = extractLatinWords(from: prevRaw)
        let curWords = extractLatinWords(from: cur)
        let newLatinWords: Int = {
            if curWords.count > prevWords.count {
                return curWords.count - prevWords.count
            }
            var changed = 0
            for idx in 0..<curWords.count {
                let cw = curWords[idx]
                let pw = idx < prevWords.count ? prevWords[idx] : ""
                if cw != pw {
                    // Ignore pure incremental typing extension on the final incomplete word (e.g. "saf" -> "safa").
                    let isTrailingPrefixExtension = (idx == curWords.count - 1) && !pw.isEmpty && cw.hasPrefix(pw)
                    if !isTrailingPrefixExtension {
                        changed += 1
                    }
                }
            }
            return changed
        }()

        let meaningful = (newCJKChars >= 2) || (newLatinWords >= 1)
        let rawDelta = abs(cur.count - prevRaw.count)
        let effectiveDelta = max(rawDelta, newCJKChars + (newLatinWords > 0 ? max(1, newLatinWords) : 0))
        return (meaningful, effectiveDelta)
    }

    private static func extractCJKScalars(from text: String) -> [UInt32] {
        var result: [UInt32] = []
        for s in text.unicodeScalars {
            switch s.value {
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FA1F:
                result.append(s.value)
            default:
                break
            }
        }
        return result
    }

    private static func extractLatinWords(from text: String) -> [String] {
        var words: [String] = []
        var buf = ""
        for s in text.lowercased().unicodeScalars {
            if (s.value >= 0x30 && s.value <= 0x39) || (s.value >= 0x61 && s.value <= 0x7A) {
                buf.unicodeScalars.append(s)
            } else if !buf.isEmpty {
                words.append(buf)
                buf = ""
            }
        }
        if !buf.isEmpty { words.append(buf) }
        return words
    }

    private static func commonPrefixCount(_ lhs: [UInt32], _ rhs: [UInt32]) -> Int {
        let limit = min(lhs.count, rhs.count)
        var i = 0
        while i < limit && lhs[i] == rhs[i] { i += 1 }
        return i
    }
}

// MARK: - RouterRecentAmbientBuffer (Bounded Read-Only Tier-2 Ambient Context)

/// Bounded FIFO value-type buffer holding recent ambient / side-chat utterances (`chat` / non-owner speech)
/// for optional Tier-2 read-only background context without mutating Tier-1 KV prefixes.
/// Enforces hard caps on entry count (`maxEntries = 3`), total characters (`maxTotalChars = 200`),
/// and entry age (`ttlSeconds = 90.0`).
public struct RouterRecentAmbientBuffer: Sendable, Equatable {
    public static let defaultMaxEntries: Int = 3
    public static let defaultMaxTotalChars: Int = 200
    public static let defaultTTLSeconds: TimeInterval = 90.0

    public struct Entry: Sendable, Equatable {
        public let text: String
        public let speaker: LiveSpeakerHint
        public let capturedAt: TimeInterval
        public let utteranceID: String?

        public init(
            text: String,
            speaker: LiveSpeakerHint,
            capturedAt: TimeInterval,
            utteranceID: String? = nil
        ) {
            self.text = text
            self.speaker = speaker
            self.capturedAt = capturedAt
            self.utteranceID = (utteranceID?.isEmpty == false) ? utteranceID : nil
        }
    }

    public let maxEntries: Int
    public let maxTotalChars: Int
    public let ttlSeconds: TimeInterval
    private let clock: @Sendable () -> TimeInterval
    private var entries: [Entry] = []

    public init(
        maxEntries: Int = RouterRecentAmbientBuffer.defaultMaxEntries,
        maxTotalChars: Int = RouterRecentAmbientBuffer.defaultMaxTotalChars,
        ttlSeconds: TimeInterval = RouterRecentAmbientBuffer.defaultTTLSeconds,
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.maxEntries = max(1, maxEntries)
        self.maxTotalChars = max(1, maxTotalChars)
        self.ttlSeconds = max(0.0, ttlSeconds)
        self.clock = clock
    }

    public static func == (lhs: RouterRecentAmbientBuffer, rhs: RouterRecentAmbientBuffer) -> Bool {
        lhs.maxEntries == rhs.maxEntries
            && lhs.maxTotalChars == rhs.maxTotalChars
            && lhs.ttlSeconds == rhs.ttlSeconds
            && lhs.entries == rhs.entries
    }

    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }

    /// Appends a sanitized ambient utterance at `now`, evicting expired entries first, deduplicating
    /// partial->final revisions with the same `utteranceID`, and enforcing `maxEntries` and `maxTotalChars`.
    public mutating func append(
        _ text: String,
        speaker: LiveSpeakerHint,
        utteranceID: String? = nil,
        at now: TimeInterval
    ) {
        pruneExpired(at: now)
        let sanitized = Self.sanitize(text)
        guard !sanitized.isEmpty else { return }

        let boundedText = sanitized.count > maxTotalChars
            ? String(sanitized.prefix(maxTotalChars))
            : sanitized

        let normalizedUID = (utteranceID?.isEmpty == false) ? utteranceID : nil
        let entry = Entry(text: boundedText, speaker: speaker, capturedAt: now, utteranceID: normalizedUID)
        if let normalizedUID,
           let existingIdx = entries.lastIndex(where: { $0.utteranceID == normalizedUID }) {
            entries[existingIdx] = entry
        } else {
            entries.append(entry)
        }

        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }

        var totalChars = entries.reduce(0) { $0 + $1.text.count }
        while totalChars > maxTotalChars && entries.count > 1 {
            let dropped = entries.removeFirst()
            totalChars -= dropped.text.count
        }
    }

    /// Convenience overload reading the injected monotonic clock.
    public mutating func append(_ text: String, speaker: LiveSpeakerHint, utteranceID: String? = nil) {
        append(text, speaker: speaker, utteranceID: utteranceID, at: clock())
    }

    /// Returns all non-expired entries visible at `now` in chronological order (guarding `now < capturedAt`).
    public func snapshot(at now: TimeInterval) -> [Entry] {
        let ttl = ttlSeconds
        return entries.filter { Self.isActive($0, at: now, ttlSeconds: ttl) }
    }

    /// Convenience overload reading the injected monotonic clock.
    public func snapshot() -> [Entry] {
        snapshot(at: clock())
    }

    /// Number of non-expired entries active at `now` (guarding `now < capturedAt`).
    public func activeCount(at now: TimeInterval) -> Int {
        snapshot(at: now).count
    }

    /// Convenience overload reading the injected monotonic clock.
    public func activeCount() -> Int {
        activeCount(at: clock())
    }

    /// Evicts entries outside `[0, ttlSeconds]` relative to `now`.
    public mutating func pruneExpired(at now: TimeInterval) {
        let ttl = ttlSeconds
        entries.removeAll { !Self.isActive($0, at: now, ttlSeconds: ttl) }
    }

    /// Convenience overload reading the injected monotonic clock.
    public mutating func pruneExpired() {
        pruneExpired(at: clock())
    }

    /// Formats active ambient entries as a bounded read-only `[Recent ambient]` Tier-2 context block
    /// with escaped quotes and bracket/BiDi neutralization, or returns `nil` when none remain.
    public func formatTier2Block(at now: TimeInterval) -> String? {
        let active = snapshot(at: now)
        guard !active.isEmpty else { return nil }
        var lines: [String] = ["[Recent ambient] (read-only background context; not an active command):"]
        lines.reserveCapacity(active.count + 1)
        for entry in active {
            lines.append("- (\(entry.speaker.rawValue)) \"\(entry.text)\"")
        }
        return lines.joined(separator: "\n")
    }

    /// Convenience overload reading the injected monotonic clock.
    public func formatTier2Block() -> String? {
        formatTier2Block(at: clock())
    }

    /// Removes all buffered ambient entries.
    public mutating func clear() {
        entries.removeAll()
    }

    private static func isActive(_ entry: Entry, at now: TimeInterval, ttlSeconds: TimeInterval) -> Bool {
        let age = now - entry.capturedAt
        return age.isFinite && age >= 0.0 && age <= ttlSeconds
    }

    private static func sanitize(_ raw: String) -> String {
        var cleaned = String.UnicodeScalarView()
        cleaned.reserveCapacity(raw.unicodeScalars.count)
        for scalar in raw.unicodeScalars {
            // Strip ASCII/Unicode control chars and format/BiDi override/isolate characters.
            let category = scalar.properties.generalCategory
            if category == .control || category == .format {
                if scalar == "\n" || scalar == "\r" || scalar == "\t" {
                    cleaned.append(" ")
                }
                continue
            }
            switch scalar {
            case "[", "<":
                cleaned.append("(")
            case "]", ">":
                cleaned.append(")")
            case "\"":
                cleaned.append("'")
            default:
                cleaned.append(scalar)
            }
        }
        return String(cleaned)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
