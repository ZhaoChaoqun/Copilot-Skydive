import Foundation

// MARK: - L3 Audio-P0 Anti-Head-of-Line-Blocking Transport Queue

/// Priority lanes for outbound WebSocket traffic.
/// Lower rawValue = strictly higher priority.
public enum TransportPriorityLane: Int, Sendable, Comparable {
    /// P0: Real-time 24kHz PCM16 audio frames. Never dropped, never blocked behind radar images.
    case audioPCM = 0
    /// P1: Session control, responses, tool outputs, L1 text hints, and onset/post-action/sniper frames.
    case controlAndSniper = 1
    /// P2: Low-res background radar frames. Single-slot coalescing; dropped under audio backlog or busy state.
    case lowRadar = 2

    public static func < (lhs: TransportPriorityLane, rhs: TransportPriorityLane) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Reason why a P2 low-res radar frame was dropped or deferred to protect real-time audio/interaction.
public enum RadarDropReason: String, Equatable, Sendable {
    case audioBacklog = "audio_backlog_gt_60ms"
    case audioCongested = "audio_send_congested"
    case responseInFlight = "response_in_flight"
    case toolExecutionInFlight = "tool_execution_in_flight"
    case interrupted = "interrupted"
}

/// Outcome of submitting a P2 low-res radar frame to `PriorityTransportQueue`.
public enum LowRadarEnqueueOutcome: Equatable, Sendable {
    case enqueued
    case coalesced
    case dropped(RadarDropReason)
}

/// Observable metrics snapshot of `PriorityTransportQueue`.
public struct PriorityQueueMetrics: Equatable, Sendable {
    public let pendingAudioBytes: Int
    public let estimatedAudioBacklogMs: Double
    public let isAudioCongested: Bool
    public let p0PendingCount: Int
    public let p1PendingCount: Int
    public let hasPendingRadar: Bool
    public let sentAudioCount: Int
    public let sentControlCount: Int
    public let sentRadarCount: Int
    public let coalescedRadarCount: Int
    public let droppedRadarCount: Int
    public let lastDropReason: RadarDropReason?
}

/// Actor sitting in front of WebSocket sends with strict P0 > P1 > P2 scheduling:
/// - **P0 (`audioPCM`)**: FIFO, never dropped, tracks `pendingAudioBytes` and
///   `estimatedAudioBacklogMs = Double(pendingAudioBytes) / 48.0` (24kHz PCM16 mono = 48 bytes/ms).
/// - **P1 (`controlAndSniper`)**: FIFO for `session.update`, `response.create`, `response.cancel`,
///   tool outputs, L1 text hints, and `speechOnset`/`postActionSettled`/`highSniper` frames.
/// - **P2 (`lowRadar`)**: Single-slot coalescing buffer (newer frame overwrites unsent radar).
///   Automatically dropped when `estimatedAudioBacklogMs > maxAudioBacklogMs` (default 60ms),
///   audio send is congested, or a response/tool execution is in flight.
public actor PriorityTransportQueue {
    /// 24kHz * 2 bytes/sample * 1 channel = 48,000 bytes/sec = 48.0 bytes/ms.
    public static let pcm24kBytesPerMs: Double = 48.0

    private struct AudioJob {
        let byteCount: Int
        let work: @Sendable () async -> Void
        let cancel: @Sendable () -> Void
    }

    private struct ControlJob {
        let label: String
        let work: @Sendable () async -> Void
        let cancel: @Sendable () -> Void
    }

    private struct RadarJob {
        let label: String
        let work: @Sendable () async -> Void
        let cancel: @Sendable (RadarDropReason) -> Void
        let superseded: @Sendable () -> Void
    }

    public let maxAudioBacklogMs: Double
    public let congestionSendThresholdMs: Double

    private var p0Queue: [AudioJob] = []
    private var p1Queue: [ControlJob] = []
    private var p2Slot: RadarJob?

    private var queuedAudioBytes: Int = 0
    private var inFlightAudioBytes: Int = 0
    private var isAudioCongested: Bool = false
    private var responseInFlight: Bool = false
    private var toolExecutionInFlight: Bool = false

    private var sentAudioCount: Int = 0
    private var sentControlCount: Int = 0
    private var sentRadarCount: Int = 0
    private var coalescedRadarCount: Int = 0
    private var droppedRadarCount: Int = 0
    private var lastDropReason: RadarDropReason?

    private var isDraining: Bool = false
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    private var onRadarDropped: (@Sendable (RadarDropReason, Double, Int) async -> Void)?

    public init(
        maxAudioBacklogMs: Double = 60.0,
        congestionSendThresholdMs: Double = 60.0,
        onRadarDropped: (@Sendable (RadarDropReason, Double, Int) async -> Void)? = nil
    ) {
        self.maxAudioBacklogMs = max(1.0, maxAudioBacklogMs)
        self.congestionSendThresholdMs = max(5.0, congestionSendThresholdMs)
        self.onRadarDropped = onRadarDropped
    }

    public func setRadarDropHandler(_ handler: (@Sendable (RadarDropReason, Double, Int) async -> Void)?) {
        self.onRadarDropped = handler
    }

    public var pendingAudioBytes: Int {
        queuedAudioBytes + inFlightAudioBytes
    }

    public var estimatedAudioBacklogMs: Double {
        Double(pendingAudioBytes) / Self.pcm24kBytesPerMs
    }

    public func metrics() -> PriorityQueueMetrics {
        PriorityQueueMetrics(
            pendingAudioBytes: pendingAudioBytes,
            estimatedAudioBacklogMs: estimatedAudioBacklogMs,
            isAudioCongested: isAudioCongested,
            p0PendingCount: p0Queue.count,
            p1PendingCount: p1Queue.count,
            hasPendingRadar: p2Slot != nil,
            sentAudioCount: sentAudioCount,
            sentControlCount: sentControlCount,
            sentRadarCount: sentRadarCount,
            coalescedRadarCount: coalescedRadarCount,
            droppedRadarCount: droppedRadarCount,
            lastDropReason: lastDropReason
        )
    }

    /// Updates session busy flags that gate P2 low-res radar transmission.
    public func setSessionBusy(responseInFlight: Bool? = nil, toolExecutionInFlight: Bool? = nil) {
        if let r = responseInFlight {
            self.responseInFlight = r
        }
        if let t = toolExecutionInFlight {
            self.toolExecutionInFlight = t
        }
        if let reason = radarSuppressionReason(), p2Slot != nil {
            dropQueuedRadar(reason: reason)
        }
    }

    /// Explicitly sets or clears audio congestion state (useful for diagnostics and tests).
    public func setAudioCongested(_ congested: Bool) {
        self.isAudioCongested = congested
        if congested, p2Slot != nil {
            dropQueuedRadar(reason: .audioCongested)
        }
    }

    /// Immediately drops any unsent P2 radar frame (e.g. on user barge-in or interrupt).
    public func dropPendingRadar(reason: RadarDropReason = .interrupted) {
        if p2Slot != nil {
            dropQueuedRadar(reason: reason)
        }
    }

    // MARK: - Enqueue P0 / P1 / P2

    /// Enqueues a P0 audio PCM16 chunk. Never dropped and always scheduled ahead of P1 and P2.
    public func enqueueAudioPCM(
        byteCount: Int,
        _ operation: @escaping @Sendable () async -> Void
    ) {
        let safeBytes = max(0, byteCount)
        queuedAudioBytes += safeBytes
        p0Queue.append(AudioJob(byteCount: safeBytes, work: operation, cancel: {}))

        // If audio backlog now exceeds threshold, evict any queued P2 radar frame immediately.
        if estimatedAudioBacklogMs > maxAudioBacklogMs, p2Slot != nil {
            dropQueuedRadar(reason: .audioBacklog)
        }
        startDrainIfNeeded()
    }

    /// Enqueues a P0 audio PCM16 chunk and awaits completion of its own P0 slot.
    /// Guarantees strict P0 priority ahead of P1/P2 while preserving deterministic ordering for awaiting callers.
    public func enqueueAudioPCMAndWait(
        byteCount: Int,
        _ operation: @escaping @Sendable () async -> Void
    ) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let safeBytes = max(0, byteCount)
            queuedAudioBytes += safeBytes
            p0Queue.append(AudioJob(
                byteCount: safeBytes,
                work: {
                    await operation()
                    continuation.resume()
                },
                cancel: {
                    continuation.resume()
                }
            ))

            if estimatedAudioBacklogMs > maxAudioBacklogMs, p2Slot != nil {
                dropQueuedRadar(reason: .audioBacklog)
            }
            startDrainIfNeeded()
        }
    }

    /// Enqueues a P1 control, tool output, L1 text hint, or high-res sniper frame operation
    /// and awaits its completion. Always runs after P0 and ahead of P2.
    public func enqueueControlAndSniper<T: Sendable>(
        label: String = "",
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let job = ControlJob(
                label: label,
                work: {
                    do {
                        let result = try await operation()
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                },
                cancel: {
                    continuation.resume(throwing: CancellationError())
                }
            )
            p1Queue.append(job)
            startDrainIfNeeded()
        }
    }

    /// Fire-and-forget P1 enqueue for non-blocking notifications (e.g. `response.cancel` or L1 hints).
    public func enqueueControlFireAndForget(
        label: String = "",
        _ operation: @escaping @Sendable () async -> Void
    ) {
        p1Queue.append(ControlJob(label: label, work: operation, cancel: {}))
        startDrainIfNeeded()
    }

    /// Enqueues a P2 low-res radar frame into the single-slot coalescing buffer.
    /// Returns `.dropped(reason)` if audio backlog > 60ms, audio is congested, or a turn/tool is active;
    /// returns `.coalesced` if an unsent radar frame was replaced by this newer frame.
    @discardableResult
    public func enqueueLowRadar(
        label: String = "low_radar",
        _ operation: @escaping @Sendable () async -> Void
    ) -> LowRadarEnqueueOutcome {
        if let reason = radarSuppressionReason() {
            recordRadarDrop(reason: reason)
            return .dropped(reason)
        }

        let evicted = p2Slot
        let hadExisting = (evicted != nil)
        p2Slot = RadarJob(label: label, work: operation, cancel: { _ in }, superseded: {})
        evicted?.superseded()
        if hadExisting {
            coalescedRadarCount += 1
            startDrainIfNeeded()
            return .coalesced
        }
        startDrainIfNeeded()
        return .enqueued
    }

    /// Enqueues a P2 low-res radar frame into the single-slot coalescing buffer and awaits its outcome
    /// (sent, superseded by a newer radar frame, or dropped to protect P0 audio / active turn).
    @discardableResult
    public func enqueueLowRadarAndWait(
        label: String = "low_radar",
        _ operation: @escaping @Sendable () async -> Void
    ) async -> LowRadarEnqueueOutcome {
        if let reason = radarSuppressionReason() {
            recordRadarDrop(reason: reason)
            return .dropped(reason)
        }

        return await withCheckedContinuation { (continuation: CheckedContinuation<LowRadarEnqueueOutcome, Never>) in
            let evicted = p2Slot
            let hadExisting = (evicted != nil)
            let outcome: LowRadarEnqueueOutcome = hadExisting ? .coalesced : .enqueued
            p2Slot = RadarJob(
                label: label,
                work: {
                    await operation()
                    continuation.resume(returning: outcome)
                },
                cancel: { reason in
                    continuation.resume(returning: .dropped(reason))
                },
                superseded: {
                    continuation.resume(returning: .coalesced)
                }
            )
            evicted?.superseded()
            if hadExisting {
                coalescedRadarCount += 1
            }
            startDrainIfNeeded()
        }
    }

    /// Cancels all queued (not yet started) P1/P2 items (e.g. on disconnect).
    public func cancelAllPending() {
        if p2Slot != nil {
            dropQueuedRadar(reason: .interrupted)
        }
        let pendingP1 = p1Queue
        p1Queue.removeAll()
        for job in pendingP1 {
            job.cancel()
        }
        let pendingP0 = p0Queue
        p0Queue.removeAll()
        queuedAudioBytes = 0
        for job in pendingP0 {
            job.cancel()
        }
        isAudioCongested = false
    }

    /// Suspends until the drain loop becomes completely idle (no queued or in-flight work).
    public func flush() async {
        if !isDraining && p0Queue.isEmpty && p1Queue.isEmpty && p2Slot == nil {
            return
        }
        await withCheckedContinuation { continuation in
            drainWaiters.append(continuation)
        }
    }

    // MARK: - Strict priority drain loop

    private func radarSuppressionReason() -> RadarDropReason? {
        if estimatedAudioBacklogMs > maxAudioBacklogMs {
            return .audioBacklog
        }
        if isAudioCongested {
            return .audioCongested
        }
        if responseInFlight {
            return .responseInFlight
        }
        if toolExecutionInFlight {
            return .toolExecutionInFlight
        }
        return nil
    }

    private func dropQueuedRadar(reason: RadarDropReason) {
        let evicted = p2Slot
        p2Slot = nil
        recordRadarDrop(reason: reason)
        evicted?.cancel(reason)
    }

    private func recordRadarDrop(reason: RadarDropReason) {
        droppedRadarCount += 1
        lastDropReason = reason
        if let handler = onRadarDropped {
            let backlog = estimatedAudioBacklogMs
            let bytes = pendingAudioBytes
            Task {
                await handler(reason, backlog, bytes)
            }
        }
    }

    private func startDrainIfNeeded() {
        guard !isDraining else { return }
        isDraining = true
        Task { [weak self] in
            await self?.runDrainLoop()
        }
    }

    private func runDrainLoop() async {
        while true {
            // Strict P0 first: audio PCM16 is never delayed behind control or radar items.
            if !p0Queue.isEmpty {
                let job = p0Queue.removeFirst()
                queuedAudioBytes = max(0, queuedAudioBytes - job.byteCount)
                inFlightAudioBytes += job.byteCount
                let t0 = CFAbsoluteTimeGetCurrent()
                await job.work()
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                inFlightAudioBytes = max(0, inFlightAudioBytes - job.byteCount)
                sentAudioCount += 1

                if elapsedMs > congestionSendThresholdMs {
                    isAudioCongested = true
                    if p2Slot != nil {
                        dropQueuedRadar(reason: .audioCongested)
                    }
                } else if pendingAudioBytes == 0 {
                    isAudioCongested = false
                }
                continue
            }

            // Strict P1 second: control, tool outputs, L1 text hints, and high-res sniper frames.
            if !p1Queue.isEmpty {
                let job = p1Queue.removeFirst()
                await job.work()
                sentControlCount += 1
                continue
            }

            // Strict P2 last: single-slot coalesced low-res radar frame, re-gated right before dispatch.
            if let radar = p2Slot {
                if let reason = radarSuppressionReason() {
                    dropQueuedRadar(reason: reason)
                    continue
                }
                p2Slot = nil
                await radar.work()
                sentRadarCount += 1
                continue
            }

            break
        }

        isDraining = false
        let waiters = drainWaiters
        drainWaiters.removeAll()
        for w in waiters {
            w.resume()
        }
    }
}
