import CoreGraphics
import Foundation

// MARK: - L0-L3 Tiered Vision Pipeline Orchestrator

/// Outcome of handling `speechStopped` relative to the earlier `speechOnset` capture.
public enum SpeechStoppedOutcome: Sendable {
    /// Onset frame was already sent and screen changed `< 0.08` since onset; duplicate upload skipped.
    case skippedUnchanged(frame: CapturedFrame?, changedRatio: Double)
    /// Screen changed `>= 0.08` since onset; fresh diff frame captured and sent.
    case sentDiffFrame(frame: CapturedFrame, changedRatio: Double)
    /// No prior onset frame existed (e.g. direct `speechStopped`); initial crisp frame captured and sent.
    case sentInitialFrame(frame: CapturedFrame)
    /// Capture unavailable (e.g. missing screen recording permission).
    case noFrameAvailable
}

/// Outcome of evaluating one background low-res radar tick.
public enum LowRadarTickOutcome: Equatable, Sendable {
    case sent(changedRatio: Double)
    case coalesced(changedRatio: Double)
    case skippedDisabled
    case skippedNotListening
    case skippedBusy
    case skippedCooldown
    case seededBaseline
    case skippedBelowMotionThreshold(changedRatio: Double)
    case droppedAudioP0(RadarDropReason)
    case noFrameAvailable
}

/// Coordinates the full 4-Layer Tiered Vision Pipeline (L0-L3):
/// - **L0**: `FrameMotionDetector` (16x16 luma grid + dHash + noise filter), `AdaptiveSettleTracker`, `ScreenContextSummary`.
/// - **L1**: Deduplicated 1-line `[UI]` text radar via `RealtimeTransport.sendContextHint(_:)` (0 image bytes).
/// - **L2**: Four explicit triggers (`speechOnset`, `postActionSettled`, `lowRadarTick`, `explicitSniper` + ROI crop)
///           across two resolution tiers (`lowRadar` 512px/`detail: "low"` and `highSniper` 1600px/`detail: "high"`).
/// - **L3**: Audio-P0 anti-HoL-blocking `PriorityTransportQueue`, `VisionBudgetController` (item delete vs. idle
///           compaction for `gpt-live`), and structured `TelemetryLogger` instrumentation.
public actor TieredVisionPipeline {
    public typealias CaptureProvider = @Sendable (
        _ fresh: Bool,
        _ maxWidth: Int,
        _ jpegQuality: CGFloat,
        _ roiScreenRect: CGRect?
    ) async -> CapturedFrame?

    public typealias ContextProvider = @Sendable () -> ScreenContextSnapshot
    public typealias ClockProvider = @Sendable () -> CFAbsoluteTime

    public let config: EnvConfig
    public let motionDetector: FrameMotionDetector
    public let settleTracker: AdaptiveSettleTracker
    public let transportQueue: PriorityTransportQueue
    public let telemetry: TelemetryLogger

    private var contextSummary = ScreenContextSummary()
    private var budgetController: VisionBudgetController
    private var statsValue = TieredVisionStats()

    private let captureProvider: CaptureProvider
    private let contextProvider: ContextProvider
    private let clockProvider: ClockProvider
    private var onCompactionRecommended: (@Sendable (VisionBudgetSnapshot) async -> Void)?

    private var lastSentFingerprint: FrameFingerprint?
    private var lastSeenRadarFingerprint: FrameFingerprint?
    private var lastSentFrame: CapturedFrame?

    private var speechOnsetFingerprint: FrameFingerprint?
    private var speechOnsetFrame: CapturedFrame?
    private var speechOnsetFrameSent: Bool = false

    private var radarLoopTask: Task<Void, Never>?

    public init(
        config: EnvConfig = .shared,
        telemetry: TelemetryLogger = .shared,
        motionDetector: FrameMotionDetector = FrameMotionDetector(),
        settleTracker: AdaptiveSettleTracker? = nil,
        budgetController: VisionBudgetController? = nil,
        transportQueue: PriorityTransportQueue? = nil,
        captureProvider: CaptureProvider? = nil,
        contextProvider: ContextProvider? = nil,
        clockProvider: ClockProvider? = nil,
        onCompactionRecommended: (@Sendable (VisionBudgetSnapshot) async -> Void)? = nil
    ) {
        self.config = config
        self.telemetry = telemetry
        self.motionDetector = motionDetector
        self.settleTracker = settleTracker ?? AdaptiveSettleTracker(detector: motionDetector)
        self.budgetController = budgetController ?? VisionBudgetController(config: config)
        self.transportQueue = transportQueue ?? PriorityTransportQueue()
        self.captureProvider = captureProvider ?? { fresh, maxWidth, jpegQuality, roiScreenRect in
            try? await ScreenCaptureManager.shared.captureFrame(
                fresh: fresh,
                maxWidth: maxWidth,
                jpegQuality: jpegQuality,
                roiScreenRect: roiScreenRect
            )
        }
        self.contextProvider = contextProvider ?? {
            ScreenContextSummary.captureLiveSnapshot()
        }
        self.clockProvider = clockProvider ?? { CFAbsoluteTimeGetCurrent() }
        self.onCompactionRecommended = onCompactionRecommended
    }

    public func setCompactionHandler(_ handler: (@Sendable (VisionBudgetSnapshot) async -> Void)?) {
        self.onCompactionRecommended = handler
    }

    public func stats() -> TieredVisionStats {
        statsValue
    }

    public func budgetSnapshot(supportsItemDelete: Bool) -> VisionBudgetSnapshot {
        budgetController.snapshot(supportsItemDelete: supportsItemDelete)
    }

    public func queueMetrics() async -> PriorityQueueMetrics {
        await transportQueue.metrics()
    }

    public func highSniperSpec() -> VisionTierSpec {
        budgetController.highSniperSpec
    }

    public func lowRadarSpec() -> VisionTierSpec {
        budgetController.lowRadarSpec
    }

    // MARK: - L3 Audio P0 Forwarding

    /// Enqueues 24kHz PCM16 audio on the P0 lane so real-time audio is never blocked behind radar images.
    public func enqueueAudioPCM16(_ pcmData: Data, transport: RealtimeTransport) async {
        guard !pcmData.isEmpty else { return }
        await transportQueue.enqueueAudioPCM(byteCount: pcmData.count) {
            await transport.appendAudioPCM16(pcmData)
        }
    }

    // MARK: - L1 Foreground Text Radar (Zero Image Bytes)

    /// Emits a deduplicated 1-line `[UI]` context hint on app/window/focus transitions via
    /// `RealtimeTransport.sendContextHint(_:)` using zero image bytes.
    @discardableResult
    public func emitTextRadarIfChanged(
        _ explicitSnapshot: ScreenContextSnapshot? = nil,
        transport: RealtimeTransport
    ) async -> String? {
        guard config.visionTieredEnabled else { return nil }
        let snapshot = explicitSnapshot ?? contextProvider()
        guard let line = contextSummary.emitIfChanged(snapshot) else {
            statsValue.textRadarDeduplicated += 1
            return nil
        }

        do {
            try await transportQueue.enqueueControlAndSniper(label: "l1_text_radar") {
                try await transport.sendContextHint(line)
            }
            statsValue.textRadarSent += 1
            telemetry.logEvent("vision_text_radar", fields: [
                "app": snapshot.appName,
                "chars": line.count,
                "approx_tokens": ScreenContextSummary.approximateTokenCount(line)
            ])
            return line
        } catch {
            // Allow retry on next tick if transient send failure occurred.
            contextSummary.reset()
            return nil
        }
    }

    // MARK: - L2 Trigger 1: Speech Onset & Speech Stopped

    /// Trigger 1a (`speechOnset`): immediately captures and sends 1 crisp frame on P1 when the user
    /// starts speaking so the frame is already uploaded before `speechStopped` arrives.
    @discardableResult
    public func handleSpeechOnset(
        transport: RealtimeTransport,
        frontmostApp: String? = nil,
        caption: String? = nil
    ) async -> CapturedFrame? {
        _ = await updateSessionActivity(
            isMidSpeech: true,
            supportsItemDelete: transport.supportsItemDelete
        )
        await transportQueue.dropPendingRadar(reason: .interrupted)

        let spec = budgetController.highSniperSpec
        guard let frame = await captureProvider(false, spec.maxWidth, spec.jpegQuality, nil) else {
            speechOnsetFingerprint = nil
            speechOnsetFrame = nil
            speechOnsetFrameSent = false
            return nil
        }

        let fp = motionDetector.fingerprint(from: frame)
        let diffRatio = lastSentFingerprint.map { motionDetector.compare($0, fp).changedRatio } ?? 1.0
        let appLabel = frontmostApp ?? contextProvider().appName
        let resolvedCaption = caption ?? "[Frontmost app: \(appLabel)] Current desktop screenshot at speech onset"

        do {
            try await transportQueue.enqueueControlAndSniper(label: "speech_onset_frame") {
                try await transport.sendScreenAttachment(frame.jpegData, caption: resolvedCaption, detail: spec.detail)
            }
            speechOnsetFingerprint = fp
            speechOnsetFrame = frame
            speechOnsetFrameSent = true
            lastSentFingerprint = fp
            lastSeenRadarFingerprint = fp
            lastSentFrame = frame
            await recordFrameAccounting(
                trigger: .speechOnset,
                tier: .highSniper,
                frame: frame,
                changedRatio: diffRatio,
                isROI: false,
                supportsItemDelete: transport.supportsItemDelete
            )
            return frame
        } catch {
            speechOnsetFingerprint = nil
            speechOnsetFrame = nil
            speechOnsetFrameSent = false
            return frame
        }
    }

    /// Trigger 1b (`speechStopped`): skips redundant capture/upload when screen `changedRatio < 0.08`
    /// since `speechOnset`; otherwise captures and sends a fresh diff frame on P1.
    public func handleSpeechStopped(
        transport: RealtimeTransport,
        frontmostApp: String,
        memoryContext: String = ""
    ) async -> SpeechStoppedOutcome {
        // Atomically transition from mid-speech directly into response-in-flight so there is
        // never a transient idle window between `speechStopped` and `response.create` that
        // could prematurely fire idle session compaction.
        _ = await updateSessionActivity(
            isMidSpeech: false,
            responseInFlight: true,
            supportsItemDelete: transport.supportsItemDelete
        )

        let spec = budgetController.highSniperSpec

        if speechOnsetFrameSent, let onsetFP = speechOnsetFingerprint {
            defer {
                speechOnsetFrameSent = false
                speechOnsetFingerprint = nil
                speechOnsetFrame = nil
            }

            if let curFrame = await captureProvider(false, spec.maxWidth, spec.jpegQuality, nil) {
                let curFP = motionDetector.fingerprint(from: curFrame)
                let diff = motionDetector.compare(onsetFP, curFP)

                if !budgetController.shouldSendSpeechStoppedDiff(changedRatioSinceOnset: diff.changedRatio) {
                    statsValue.speechStoppedDuplicatesSkipped += 1
                    if !memoryContext.isEmpty {
                        try? await transportQueue.enqueueControlAndSniper(label: "speech_memory_hint") {
                            try await transport.sendContextHint(memoryContext)
                        }
                    }
                    return .skippedUnchanged(frame: speechOnsetFrame ?? curFrame, changedRatio: diff.changedRatio)
                }

                let baseCaption = "[Frontmost app: \(frontmostApp)] Updated desktop screenshot after screen change during speech"
                let caption = memoryContext.isEmpty ? baseCaption : "\(baseCaption)\n\(memoryContext)"
                try? await transportQueue.enqueueControlAndSniper(label: "speech_stopped_diff") {
                    try await transport.sendScreenAttachment(curFrame.jpegData, caption: caption, detail: spec.detail)
                }
                lastSentFingerprint = curFP
                lastSeenRadarFingerprint = curFP
                lastSentFrame = curFrame
                await recordFrameAccounting(
                    trigger: .speechStoppedDiff,
                    tier: .highSniper,
                    frame: curFrame,
                    changedRatio: diff.changedRatio,
                    isROI: false,
                    supportsItemDelete: transport.supportsItemDelete
                )
                return .sentDiffFrame(frame: curFrame, changedRatio: diff.changedRatio)
            } else {
                statsValue.speechStoppedDuplicatesSkipped += 1
                return .skippedUnchanged(frame: speechOnsetFrame, changedRatio: 0.0)
            }
        }

        // No prior onset frame existed — send 1 initial crisp frame before response.create.
        speechOnsetFrameSent = false
        speechOnsetFingerprint = nil
        speechOnsetFrame = nil

        guard let frame = await captureProvider(false, spec.maxWidth, spec.jpegQuality, nil) else {
            return .noFrameAvailable
        }
        let fp = motionDetector.fingerprint(from: frame)
        let diffRatio = lastSentFingerprint.map { motionDetector.compare($0, fp).changedRatio } ?? 1.0
        let baseCaption = "[Frontmost app: \(frontmostApp)] Current desktop screenshot for the user's voice request"
        let caption = memoryContext.isEmpty ? baseCaption : "\(baseCaption)\n\(memoryContext)"

        try? await transportQueue.enqueueControlAndSniper(label: "speech_initial_frame") {
            try await transport.sendScreenAttachment(frame.jpegData, caption: caption, detail: spec.detail)
        }
        lastSentFingerprint = fp
        lastSeenRadarFingerprint = fp
        lastSentFrame = frame
        await recordFrameAccounting(
            trigger: .speechOnset,
            tier: .highSniper,
            frame: frame,
            changedRatio: diffRatio,
            isROI: false,
            supportsItemDelete: transport.supportsItemDelete
        )
        return .sentInitialFrame(frame: frame)
    }

    // MARK: - L2 Trigger 2: Post-Action Settled Capture

    /// Trigger 2 (`postActionSettled`): waits adaptively via `AdaptiveSettleTracker` until UI motion
    /// stabilizes (hard cap 900ms), then captures a fresh `highSniper` frame.
    public func capturePostActionSettled(
        beforeFrame: CapturedFrame?,
        beforeThumbnail: [UInt8]?,
        timeoutMs: Int = 900,
        skipLivePolling: Bool = false
    ) async -> (changed: Bool, frame: CapturedFrame?, settleResult: SettleResult) {
        let beforeFP: FrameFingerprint?
        if let f = beforeFrame {
            beforeFP = motionDetector.fingerprint(from: f)
        } else if let thumb = beforeThumbnail, !thumb.isEmpty {
            beforeFP = motionDetector.fingerprint(fromLuma: thumb, width: 32, height: 20)
        } else {
            beforeFP = nil
        }

        let settle: SettleResult
        if skipLivePolling {
            let spec = budgetController.highSniperSpec
            let after = await captureProvider(true, spec.maxWidth, spec.jpegQuality, nil)
            let afterFP = after.map { motionDetector.fingerprint(from: $0) }
            let diffRatio: Double
            if let b = beforeFP, let a = afterFP {
                diffRatio = motionDetector.compare(b, a).changedRatio
            } else {
                diffRatio = 1.0
            }
            let changed = (beforeFP == nil) || (diffRatio >= settleTracker.motionThreshold)
            settle = SettleResult(
                screenChanged: changed,
                settled: true,
                timedOut: false,
                elapsedMs: 0,
                pollCount: 1,
                peakChangedRatio: diffRatio,
                finalFingerprint: afterFP
            )
            if let after, let afterFP {
                lastSentFingerprint = afterFP
                lastSeenRadarFingerprint = afterFP
                lastSentFrame = after
            }
            return (changed, after, settle)
        }

        let lowSpec = budgetController.lowRadarSpec
        let detector = self.motionDetector
        let capture = self.captureProvider
        settle = await settleTracker.waitUntilSettled(before: beforeFP, timeoutMs: timeoutMs) {
            guard let probe = await capture(false, lowSpec.maxWidth, lowSpec.jpegQuality, nil) else {
                return nil
            }
            return detector.fingerprint(from: probe)
        }

        if Task.isCancelled {
            return (settle.screenChanged, nil, settle)
        }

        let highSpec = budgetController.highSniperSpec
        let finalFrame = await captureProvider(true, highSpec.maxWidth, highSpec.jpegQuality, nil)
        if let finalFrame {
            let fp = motionDetector.fingerprint(from: finalFrame)
            lastSentFingerprint = fp
            lastSeenRadarFingerprint = fp
            lastSentFrame = finalFrame
        }
        return (settle.screenChanged, finalFrame, settle)
    }

    // MARK: - L2 Trigger 3: Low-Res Radar Tick

    /// Trigger 3 (`lowRadarTick`): evaluates L1 text radar first (0 image bytes), then gates a
    /// `lowRadar` (`512px`, `q=0.55`, `detail: "low"`) frame by listening state, cooldown (`>= 2.0s`),
    /// L0 motion (`changedRatio >= 0.15`), and L3 P0 audio backlog protection (`<= 60ms`).
    @discardableResult
    public func evaluateLowRadarTick(
        transport: RealtimeTransport,
        isVoiceListening: Bool,
        isMuted: Bool,
        snapshot: ScreenContextSnapshot? = nil
    ) async -> LowRadarTickOutcome {
        guard config.visionTieredEnabled else { return .skippedDisabled }
        guard isVoiceListening, !isMuted else { return .skippedNotListening }

        // L1 text radar runs independently with zero image bytes whenever app/window/focus changes.
        _ = await emitTextRadarIfChanged(snapshot, transport: transport)

        guard budgetController.isSessionIdle else {
            statsValue.radarDroppedBusy += 1
            return .skippedBusy
        }

        let now = clockProvider()
        guard budgetController.isLowRadarCooldownSatisfied(now: now) else {
            statsValue.radarCooldownSkipped += 1
            return .skippedCooldown
        }

        let spec = budgetController.lowRadarSpec
        guard let frame = await captureProvider(false, spec.maxWidth, spec.jpegQuality, nil) else {
            return .noFrameAvailable
        }

        let fp = motionDetector.fingerprint(from: frame)
        guard let baseline = lastSentFingerprint ?? lastSeenRadarFingerprint else {
            // Seed baseline on first listening tick so static initial screen emits zero frames.
            lastSeenRadarFingerprint = fp
            statsValue.staticTicksSkipped += 1
            return .seededBaseline
        }

        let diff = motionDetector.compare(baseline, fp)
        guard diff.changedRatio >= budgetController.radarChangeThreshold else {
            statsValue.staticTicksSkipped += 1
            return .skippedBelowMotionThreshold(changedRatio: diff.changedRatio)
        }

        // Route via L3 P2 single-slot coalescing lane with P0 audio backlog protection.
        let caption = "[Low-res screen radar update]"
        let changedRatio = diff.changedRatio
        let supportsDelete = transport.supportsItemDelete

        let outcome = await transportQueue.enqueueLowRadar(label: "low_radar_tick") { [weak self] in
            do {
                try await transport.sendScreenAttachment(frame.jpegData, caption: caption, detail: spec.detail)
                await self?.completeLowRadarSend(
                    frame: frame,
                    fingerprint: fp,
                    changedRatio: changedRatio,
                    supportsItemDelete: supportsDelete
                )
            } catch {
                // Swallow transient radar errors; radar is best-effort and non-critical.
            }
        }

        switch outcome {
        case .enqueued:
            return .sent(changedRatio: changedRatio)
        case .coalesced:
            statsValue.radarCoalesced += 1
            return .coalesced(changedRatio: changedRatio)
        case .dropped(let reason):
            await recordRadarDropTelemetry(reason: reason)
            return .droppedAudioP0(reason)
        }
    }

    private func completeLowRadarSend(
        frame: CapturedFrame,
        fingerprint: FrameFingerprint,
        changedRatio: Double,
        supportsItemDelete: Bool
    ) async {
        budgetController.markLowRadarSent(at: clockProvider())
        lastSentFingerprint = fingerprint
        lastSeenRadarFingerprint = fingerprint
        lastSentFrame = frame
        await recordFrameAccounting(
            trigger: .lowRadarTick,
            tier: .lowRadar,
            frame: frame,
            changedRatio: changedRatio,
            isROI: false,
            supportsItemDelete: supportsItemDelete
        )
    }

    private func recordRadarDropTelemetry(reason: RadarDropReason) async {
        switch reason {
        case .audioBacklog, .audioCongested:
            statsValue.radarDroppedAudioP0 += 1
            let m = await transportQueue.metrics()
            telemetry.logEvent("vision_radar_dropped_audio_p0", fields: [
                "reason": reason.rawValue,
                "audio_backlog_ms": (m.estimatedAudioBacklogMs * 10.0).rounded() / 10.0,
                "pending_audio_bytes": m.pendingAudioBytes
            ])
        case .responseInFlight, .toolExecutionInFlight, .interrupted:
            statsValue.radarDroppedBusy += 1
        }
    }

    // MARK: - L2 Trigger 4: Explicit Sniper & ROI Crop

    /// Trigger 4 (`explicitSniper`): captures a crisp `highSniper` (default 1600px, `detail: "high"`)
    /// full display frame or an optional screen-coordinate ROI crop preserving `DisplayGeometry` mapping.
    public func captureExplicitSniper(
        roiScreenRect: CGRect? = nil,
        aroundCursor: Bool = false,
        roiSize: CGSize = CGSize(width: 640, height: 400),
        maxWidth: Int? = nil
    ) async -> CapturedFrame? {
        let spec = budgetController.highSniperSpec
        let resolvedMaxWidth = maxWidth ?? spec.maxWidth
        let resolvedROI: CGRect?
        if let explicit = roiScreenRect {
            resolvedROI = explicit
        } else if aroundCursor, let cursor = CGEvent(source: nil)?.location {
            let bounds = ScreenCaptureManager.shared.activeDisplayBounds().rect
            resolvedROI = Self.clampedROIRect(around: cursor, size: roiSize, within: bounds)
        } else {
            resolvedROI = nil
        }

        let frame = await captureProvider(true, resolvedMaxWidth, spec.jpegQuality, resolvedROI)
        if let frame, resolvedROI == nil {
            let fp = motionDetector.fingerprint(from: frame)
            lastSentFingerprint = fp
            lastSeenRadarFingerprint = fp
            lastSentFrame = frame
        }
        return frame
    }

    /// Computes a screen-coordinate ROI rectangle centered on `point` and clamped inside `displayBounds`.
    public nonisolated static func clampedROIRect(
        around point: CGPoint,
        size: CGSize,
        within displayBounds: CGRect
    ) -> CGRect {
        let w = min(displayBounds.width, max(64.0, size.width))
        let h = min(displayBounds.height, max(64.0, size.height))
        var x = point.x - w / 2.0
        var y = point.y - h / 2.0
        x = max(displayBounds.minX, min(x, displayBounds.maxX - w))
        y = max(displayBounds.minY, min(y, displayBounds.maxY - h))
        return CGRect(x: x, y: y, width: w, height: h)
    }

    // MARK: - L3 Accounting, Activity Tracking & Compaction

    /// Records externally-sent frames (e.g. from `submitTextPrompt`, `see_screen`, or post-action tool output)
    /// into budget accounting, L0 baseline, and telemetry.
    @discardableResult
    public func recordExternalFrameSent(
        trigger: VisionFrameTrigger,
        tier: VisionResolutionTier,
        frame: CapturedFrame,
        imageItemID: String? = nil,
        changedRatio: Double? = nil,
        isROI: Bool = false,
        supportsItemDelete: Bool
    ) async -> VisionBudgetDecision {
        let fp = motionDetector.fingerprint(from: frame)
        let ratio = changedRatio ?? (lastSentFingerprint.map { motionDetector.compare($0, fp).changedRatio } ?? 1.0)
        if !isROI {
            lastSentFingerprint = fp
            lastSeenRadarFingerprint = fp
            lastSentFrame = frame
        }
        return await recordFrameAccounting(
            trigger: trigger,
            tier: tier,
            frame: frame,
            imageItemID: imageItemID,
            changedRatio: ratio,
            isROI: isROI,
            supportsItemDelete: supportsItemDelete
        )
    }

    @discardableResult
    private func recordFrameAccounting(
        trigger: VisionFrameTrigger,
        tier: VisionResolutionTier,
        frame: CapturedFrame,
        imageItemID: String? = nil,
        changedRatio: Double,
        isROI: Bool,
        supportsItemDelete: Bool
    ) async -> VisionBudgetDecision {
        let spec = budgetController.spec(for: tier)
        statsValue.framesSentTotal += 1
        switch tier {
        case .highSniper: statsValue.highSniperFramesSent += 1
        case .lowRadar: statsValue.lowRadarFramesSent += 1
        }
        switch trigger {
        case .speechOnset: statsValue.speechOnsetFramesSent += 1
        case .speechStoppedDiff: statsValue.speechStoppedDiffFramesSent += 1
        case .postActionSettled: statsValue.postActionFramesSent += 1
        case .lowRadarTick: break
        case .explicitSniper: statsValue.explicitSniperFramesSent += 1
        }

        let decision = budgetController.recordFrameSent(
            tier: tier,
            imageItemID: imageItemID,
            supportsItemDelete: supportsItemDelete
        )
        statsValue.estimatedVisionTokens = budgetController.estimatedVisionTokens

        telemetry.logEvent("vision_frame_sent", fields: [
            "trigger": trigger.rawValue,
            "tier": tier.rawValue,
            "detail": spec.detail.rawValue,
            "bytes": frame.jpegData.count,
            "width": frame.geometry.imageWidth,
            "height": frame.geometry.imageHeight,
            "changed_ratio": (changedRatio * 1000.0).rounded() / 1000.0,
            "est_tokens": spec.estimatedTokens,
            "cumulative_tokens": budgetController.estimatedVisionTokens,
            "is_roi": isROI
        ])

        await handleBudgetDecision(decision)
        return decision
    }

    /// Synchronizes session activity flags across `PriorityTransportQueue` and `VisionBudgetController`,
    /// triggering idle session compaction as soon as a budget-exceeded `gpt-live` session becomes idle.
    @discardableResult
    public func updateSessionActivity(
        isMidSpeech: Bool? = nil,
        responseInFlight: Bool? = nil,
        toolExecutionInFlight: Bool? = nil,
        supportsItemDelete: Bool
    ) async -> VisionBudgetDecision {
        await transportQueue.setSessionBusy(
            responseInFlight: responseInFlight,
            toolExecutionInFlight: toolExecutionInFlight
        )
        let decision = budgetController.updateActivity(
            isMidSpeech: isMidSpeech,
            responseInFlight: responseInFlight,
            toolExecutionInFlight: toolExecutionInFlight,
            supportsItemDelete: supportsItemDelete
        )
        await handleBudgetDecision(decision)
        return decision
    }

    private func handleBudgetDecision(_ decision: VisionBudgetDecision) async {
        switch decision {
        case .pruneItems(let evicted):
            statsValue.itemsPruned += evicted.count
        case .compactionRecommended(let snapshot):
            statsValue.compactionsTriggered += 1
            telemetry.logEvent("vision_compaction_triggered", fields: [
                "high_frames": snapshot.highFrames,
                "low_frames": snapshot.lowFrames,
                "est_tokens": snapshot.estimatedVisionTokens,
                "budget_tokens": snapshot.maxEstimatedVisionTokens,
                "max_high_frames": snapshot.maxHighFramesBeforeCompaction
            ])
            if let handler = onCompactionRecommended {
                await handler(snapshot)
            }
        case .ok, .compactionDeferredBusy:
            break
        }
    }

    /// Resets budget counters and L1 text deduplication after a session compaction / reconnect.
    public func resetAfterCompaction() {
        budgetController.resetAfterCompaction()
        contextSummary.reset()
        lastSentFingerprint = nil
        lastSeenRadarFingerprint = nil
        speechOnsetFingerprint = nil
        speechOnsetFrame = nil
        speechOnsetFrameSent = false
        statsValue.estimatedVisionTokens = 0
    }

    // MARK: - Background Cooperative Radar Loop

    /// Starts the lightweight background loop (500ms tick for L1 text radar; L2 low-res radar is
    /// rate-limited internally to `>= visionRadarMinIntervalMs` and `changedRatio >= 0.15`).
    public func startBackgroundRadar(
        transport: RealtimeTransport,
        pollIntervalMs: Int = 500,
        isVoiceListeningProvider: @escaping @Sendable () async -> Bool,
        isMutedProvider: @escaping @Sendable () async -> Bool
    ) {
        stopBackgroundRadar()
        guard config.visionTieredEnabled else { return }
        let sleepNs = UInt64(max(100, pollIntervalMs)) * 1_000_000

        radarLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: sleepNs)
                guard !Task.isCancelled, let self else { break }
                let listening = await isVoiceListeningProvider()
                let muted = await isMutedProvider()
                guard listening, !muted else { continue }
                _ = await self.evaluateLowRadarTick(
                    transport: transport,
                    isVoiceListening: listening,
                    isMuted: muted
                )
            }
        }
    }

    public func stopBackgroundRadar() {
        radarLoopTask?.cancel()
        radarLoopTask = nil
    }
}
