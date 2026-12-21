import CoreGraphics
import Foundation

// MARK: - L2 Dual-Resolution Policy & L3 Vision Token/Session Budget Governance

/// Image detail level matching OpenAI / Azure Voice Live `input_image.detail` protocol field.
/// Verified against `voice-agent-orchestrator/src/voice_agent_orchestrator/rtclient/models.py`:
/// `"detail": "auto" | "low" | "high"`.
public enum VisionImageDetail: String, Equatable, Sendable, Codable {
    case low = "low"
    case high = "high"
    case auto = "auto"
}

/// Resolution tier for tiered vision capture and token accounting.
public enum VisionResolutionTier: String, Equatable, Sendable {
    /// ~512px wide, JPEG quality 0.55, `detail: "low"` (~15 KB, ~85 tokens).
    case lowRadar = "low_radar"
    /// 1600px wide (configurable), JPEG quality 0.78, `detail: "high"` (~1,100-1,600 tokens).
    case highSniper = "high_sniper"
}

/// The explicit triggers governing when visual frames are captured and sent.
public enum VisionFrameTrigger: String, Equatable, Sendable {
    /// Trigger 1a: User starts speaking (`speechStarted`); capture & send 1 crisp frame immediately.
    case speechOnset = "speech_onset"
    /// Trigger 1b: User stops speaking (`speechStopped`) and screen changed >= 0.08 since onset.
    case speechStoppedDiff = "speech_stopped_diff"
    /// Trigger 2: Mutating desktop action completed and `AdaptiveSettleTracker` stabilized.
    case postActionSettled = "post_action_settled"
    /// Trigger 3: Throttled (<= 0.5 fps) low-res radar tick when changedRatio >= 0.15 during listening.
    case lowRadarTick = "low_radar_tick"
    /// Trigger 4: Explicit `see_screen`, precision targeting, or ROI crop zoom.
    case explicitSniper = "explicit_sniper"
}

/// Concrete capture & encoding specification for a resolution tier.
public struct VisionTierSpec: Equatable, Sendable {
    public let tier: VisionResolutionTier
    public let maxWidth: Int
    public let jpegQuality: CGFloat
    public let detail: VisionImageDetail
    public let estimatedTokens: Int

    public init(
        tier: VisionResolutionTier,
        maxWidth: Int,
        jpegQuality: CGFloat,
        detail: VisionImageDetail,
        estimatedTokens: Int
    ) {
        self.tier = tier
        self.maxWidth = maxWidth
        self.jpegQuality = jpegQuality
        self.detail = detail
        self.estimatedTokens = estimatedTokens
    }

    public static func lowRadar() -> VisionTierSpec {
        VisionTierSpec(
            tier: .lowRadar,
            maxWidth: 512,
            jpegQuality: 0.55,
            detail: .low,
            estimatedTokens: 85
        )
    }

    public static func highSniper(maxWidth: Int = 1600) -> VisionTierSpec {
        VisionTierSpec(
            tier: .highSniper,
            maxWidth: max(512, maxWidth),
            jpegQuality: 0.78,
            detail: .high,
            estimatedTokens: 1400
        )
    }
}

/// Immutable snapshot of current vision token & frame budget consumption.
public struct VisionBudgetSnapshot: Equatable, Sendable {
    public let supportsItemDelete: Bool
    public let highFrames: Int
    public let lowFrames: Int
    public let estimatedVisionTokens: Int
    public let maxEstimatedVisionTokens: Int
    public let maxHighFramesBeforeCompaction: Int
    public let retainedImageItemCount: Int
    public let compactionPending: Bool

    public var isBudgetExceeded: Bool {
        estimatedVisionTokens >= maxEstimatedVisionTokens
            || highFrames >= maxHighFramesBeforeCompaction
    }
}

/// Governance decision returned by `VisionBudgetController` after recording frames or state transitions.
public enum VisionBudgetDecision: Equatable, Sendable {
    case ok
    /// Transport supports `conversation.item.delete`: prune these oldest image item IDs.
    case pruneItems([String])
    /// Transport lacks item delete (`gpt-live`) and budget is exceeded, but session is currently busy
    /// (mid-speech, response in flight, or tool running) — compaction deferred until idle.
    case compactionDeferredBusy(VisionBudgetSnapshot)
    /// Transport lacks item delete (`gpt-live`), budget is exceeded, AND session is idle — compact/reconnect now.
    case compactionRecommended(VisionBudgetSnapshot)
}

/// Structured telemetry counters exposed by `TieredVisionPipeline`.
public struct TieredVisionStats: Equatable, Sendable {
    public var textRadarSent: Int = 0
    public var textRadarDeduplicated: Int = 0
    public var framesSentTotal: Int = 0
    public var highSniperFramesSent: Int = 0
    public var lowRadarFramesSent: Int = 0
    public var speechOnsetFramesSent: Int = 0
    public var speechStoppedDiffFramesSent: Int = 0
    public var speechStoppedDuplicatesSkipped: Int = 0
    public var postActionFramesSent: Int = 0
    public var explicitSniperFramesSent: Int = 0
    public var staticTicksSkipped: Int = 0
    public var radarCooldownSkipped: Int = 0
    public var radarDroppedAudioP0: Int = 0
    public var radarDroppedBusy: Int = 0
    public var radarCoalesced: Int = 0
    public var itemsPruned: Int = 0
    public var compactionsTriggered: Int = 0
    public var estimatedVisionTokens: Int = 0

    public init() {}
}

/// Governs L2 trigger gating (low-radar cooldown & motion thresholds, speech-stopped diff threshold)
/// and L3 vision token budget (sliding window `conversation.item.delete` for Voice Live vs.
/// idle session compaction for native `gpt-live` where `supportsItemDelete == false`).
public struct VisionBudgetController: Sendable {
    public let lowRadarSpec: VisionTierSpec
    public let highSniperSpec: VisionTierSpec
    public let radarMinIntervalSec: Double
    public let radarChangeThreshold: Double
    public let speechStoppedDiffThreshold: Double
    public let keepScreenshots: Int
    public let maxEstimatedVisionTokens: Int
    public let maxHighFramesBeforeCompaction: Int

    public private(set) var lastLowRadarSentAt: CFAbsoluteTime?
    public private(set) var highFrames: Int = 0
    public private(set) var lowFrames: Int = 0
    public private(set) var estimatedVisionTokens: Int = 0
    public private(set) var trackedImageItemIDs: [String] = []
    public private(set) var compactionPending: Bool = false

    public private(set) var isMidSpeech: Bool = false
    public private(set) var responseInFlight: Bool = false
    public private(set) var toolExecutionInFlight: Bool = false

    public init(config: EnvConfig = .shared) {
        self.lowRadarSpec = .lowRadar()
        self.highSniperSpec = .highSniper(maxWidth: config.visionHighMaxWidth)
        self.radarMinIntervalSec = Double(config.visionRadarMinIntervalMs) / 1000.0
        self.radarChangeThreshold = config.visionRadarChangeThreshold
        self.speechStoppedDiffThreshold = 0.08
        self.keepScreenshots = config.visionKeepScreenshots
        self.maxEstimatedVisionTokens = config.visionBudgetTokens
        self.maxHighFramesBeforeCompaction = config.visionMaxHighFramesBeforeCompaction
    }

    public init(
        highMaxWidth: Int = 1600,
        radarMinIntervalSec: Double = 2.0,
        radarChangeThreshold: Double = 0.15,
        speechStoppedDiffThreshold: Double = 0.08,
        keepScreenshots: Int = 3,
        maxEstimatedVisionTokens: Int = 28_000,
        maxHighFramesBeforeCompaction: Int = 16
    ) {
        self.lowRadarSpec = .lowRadar()
        self.highSniperSpec = .highSniper(maxWidth: highMaxWidth)
        self.radarMinIntervalSec = max(0.25, radarMinIntervalSec)
        self.radarChangeThreshold = min(1.0, max(0.01, radarChangeThreshold))
        self.speechStoppedDiffThreshold = min(1.0, max(0.01, speechStoppedDiffThreshold))
        self.keepScreenshots = max(1, keepScreenshots)
        self.maxEstimatedVisionTokens = max(1000, maxEstimatedVisionTokens)
        self.maxHighFramesBeforeCompaction = max(1, maxHighFramesBeforeCompaction)
    }

    public var isSessionIdle: Bool {
        !isMidSpeech && !responseInFlight && !toolExecutionInFlight
    }

    public func spec(for tier: VisionResolutionTier) -> VisionTierSpec {
        switch tier {
        case .lowRadar: return lowRadarSpec
        case .highSniper: return highSniperSpec
        }
    }

    // MARK: - L2 Policy Checks

    /// Returns whether a low-res radar tick satisfies the cooldown window (`>= radarMinIntervalSec`).
    public func isLowRadarCooldownSatisfied(now: CFAbsoluteTime) -> Bool {
        guard let last = lastLowRadarSentAt else { return true }
        return (now - last) >= radarMinIntervalSec
    }

    /// Returns whether a low-res radar tick satisfies BOTH cooldown and motion threshold (`>= 0.15`).
    public func shouldEmitLowRadar(changedRatio: Double, now: CFAbsoluteTime, isListening: Bool) -> Bool {
        guard isListening, isSessionIdle else { return false }
        guard isLowRadarCooldownSatisfied(now: now) else { return false }
        return changedRatio >= radarChangeThreshold
    }

    /// Returns whether `speechStopped` should send a fresh diff frame given motion since `speechOnset`.
    public func shouldSendSpeechStoppedDiff(changedRatioSinceOnset: Double) -> Bool {
        changedRatioSinceOnset >= speechStoppedDiffThreshold
    }

    public mutating func markLowRadarSent(at timestamp: CFAbsoluteTime) {
        lastLowRadarSentAt = timestamp
    }

    // MARK: - L3 Budget Governance

    public func snapshot(supportsItemDelete: Bool) -> VisionBudgetSnapshot {
        VisionBudgetSnapshot(
            supportsItemDelete: supportsItemDelete,
            highFrames: highFrames,
            lowFrames: lowFrames,
            estimatedVisionTokens: estimatedVisionTokens,
            maxEstimatedVisionTokens: maxEstimatedVisionTokens,
            maxHighFramesBeforeCompaction: maxHighFramesBeforeCompaction,
            retainedImageItemCount: trackedImageItemIDs.count,
            compactionPending: compactionPending
        )
    }

    /// Records a newly sent vision frame and evaluates either sliding-window pruning
    /// (`supportsItemDelete == true`) or idle session compaction (`supportsItemDelete == false`).
    /// Note: User text item IDs (`usr_*`) must NEVER be passed as `imageItemID`.
    public mutating func recordFrameSent(
        tier: VisionResolutionTier,
        imageItemID: String? = nil,
        supportsItemDelete: Bool
    ) -> VisionBudgetDecision {
        switch tier {
        case .lowRadar:
            lowFrames += 1
            estimatedVisionTokens += lowRadarSpec.estimatedTokens
        case .highSniper:
            highFrames += 1
            estimatedVisionTokens += highSniperSpec.estimatedTokens
        }

        if supportsItemDelete {
            if let itemID = imageItemID, !itemID.isEmpty, !itemID.hasPrefix("usr_") {
                trackedImageItemIDs.append(itemID)
                var evicted: [String] = []
                while trackedImageItemIDs.count > keepScreenshots {
                    evicted.append(trackedImageItemIDs.removeFirst())
                }
                if !evicted.isEmpty {
                    return .pruneItems(evicted)
                }
            }
            return .ok
        }

        // Native gpt-live path (`supportsItemDelete == false`): govern via cumulative budget + idle compaction.
        let snap = snapshot(supportsItemDelete: false)
        if snap.isBudgetExceeded {
            compactionPending = true
            let updatedSnap = snapshot(supportsItemDelete: false)
            if isSessionIdle {
                return .compactionRecommended(updatedSnap)
            } else {
                return .compactionDeferredBusy(updatedSnap)
            }
        }
        return .ok
    }

    /// Updates session activity state and immediately checks if a deferred compaction can now run safely while idle.
    public mutating func updateActivity(
        isMidSpeech: Bool? = nil,
        responseInFlight: Bool? = nil,
        toolExecutionInFlight: Bool? = nil,
        supportsItemDelete: Bool
    ) -> VisionBudgetDecision {
        if let s = isMidSpeech { self.isMidSpeech = s }
        if let r = responseInFlight { self.responseInFlight = r }
        if let t = toolExecutionInFlight { self.toolExecutionInFlight = t }

        guard !supportsItemDelete else { return .ok }
        let snap = snapshot(supportsItemDelete: false)
        if compactionPending || snap.isBudgetExceeded {
            compactionPending = true
            let updatedSnap = snapshot(supportsItemDelete: false)
            if isSessionIdle {
                return .compactionRecommended(updatedSnap)
            }
            return .compactionDeferredBusy(updatedSnap)
        }
        return .ok
    }

    /// Resets cumulative frame/token counters after a session compaction or clean reconnect.
    public mutating func resetAfterCompaction() {
        highFrames = 0
        lowFrames = 0
        estimatedVisionTokens = 0
        trackedImageItemIDs.removeAll()
        compactionPending = false
        lastLowRadarSentAt = nil
    }
}
