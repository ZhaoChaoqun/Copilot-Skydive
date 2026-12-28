import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import ImageIO
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

public struct DisplayGeometry: Sendable {
    public let displayID: CGDirectDisplayID
    public let originX: Double
    public let originY: Double
    public let screenWidth: Double
    public let screenHeight: Double
    public let imageWidth: Int
    public let imageHeight: Int
    public let backingScaleFactor: Double

    public init(
        displayID: CGDirectDisplayID,
        originX: Double,
        originY: Double,
        screenWidth: Double,
        screenHeight: Double,
        imageWidth: Int,
        imageHeight: Int,
        backingScaleFactor: Double = 1.0
    ) {
        self.displayID = displayID
        self.originX = originX
        self.originY = originY
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.backingScaleFactor = max(1.0, backingScaleFactor)
    }

    public func toScreen(imgX: Double, imgY: Double) -> CGPoint {
        let sx = originX + (imgX / Double(max(1, imageWidth))) * screenWidth
        let sy = originY + (imgY / Double(max(1, imageHeight))) * screenHeight
        return CGPoint(x: sx, y: sy)
    }

    public func toImage(screenX: Double, screenY: Double) -> CGPoint {
        let ix = ((screenX - originX) / max(1.0, screenWidth)) * Double(imageWidth)
        let iy = ((screenY - originY) / max(1.0, screenHeight)) * Double(imageHeight)
        return CGPoint(x: ix, y: iy)
    }

    /// Projects a global CoreGraphics top-left screen rect onto this display's picture-pixel space.
    /// Returns `nil` when the rect does not intersect this display (e.g., on another monitor).
    public func projectToImageRect(_ cgRect: CGRect) -> CGRect? {
        guard !cgRect.isNull, !cgRect.isEmpty, imageWidth > 0, imageHeight > 0 else { return nil }
        let displayRect = CGRect(x: originX, y: originY, width: screenWidth, height: screenHeight)
        let clipped = cgRect.intersection(displayRect)
        guard !clipped.isNull, clipped.width > 0.5, clipped.height > 0.5 else { return nil }

        let topLeft = toImage(screenX: Double(clipped.minX), screenY: Double(clipped.minY))
        let bottomRight = toImage(screenX: Double(clipped.maxX), screenY: Double(clipped.maxY))
        let maxW = CGFloat(imageWidth)
        let maxH = CGFloat(imageHeight)
        let x1 = min(maxW, max(0, topLeft.x))
        let y1 = min(maxH, max(0, topLeft.y))
        let x2 = min(maxW, max(x1, bottomRight.x))
        let y2 = min(maxH, max(y1, bottomRight.y))
        guard x2 - x1 > 0.5, y2 - y1 > 0.5 else { return nil }
        return CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1)
    }

    public var backingWidth: Double {
        screenWidth * backingScaleFactor
    }

    public var backingHeight: Double {
        screenHeight * backingScaleFactor
    }

    public func toBackingPixels(screenX: Double, screenY: Double) -> CGPoint {
        CGPoint(
            x: (screenX - originX) * backingScaleFactor,
            y: (screenY - originY) * backingScaleFactor
        )
    }

    public func backingToScreen(pixelX: Double, pixelY: Double) -> CGPoint {
        CGPoint(
            x: originX + pixelX / backingScaleFactor,
            y: originY + pixelY / backingScaleFactor
        )
    }

    public var screenRect: CGRect {
        CGRect(x: originX, y: originY, width: screenWidth, height: screenHeight)
    }
}

public enum CaptureQualityMode: Equatable, Sendable {
    case standard
    case highDetail
    case custom(maxWidth: Int, jpegQuality: CGFloat)

    public var maxWidth: Int {
        switch self {
        case .standard: return ScreenCaptureManager.defaultMaxWidth
        case .highDetail: return ScreenCaptureManager.highDetailMaxWidth
        case .custom(let w, _): return max(320, w)
        }
    }

    public var jpegQuality: CGFloat {
        switch self {
        case .standard: return 0.65
        case .highDetail: return 0.82
        case .custom(_, let q): return min(1.0, max(0.3, q))
        }
    }
}

public struct CapturedFrame: @unchecked Sendable {
    public let cgImage: CGImage
    public let jpegData: Data
    public let geometry: DisplayGeometry
    public let thumbnail: [UInt8]
    public let capturedAt: CFAbsoluteTime
    public let capturedAtMonotonic: CFAbsoluteTime
    public let frameGeneration: UInt64
    public let activeWindowID: CGWindowID?
    public let activeAppPID: pid_t?
    public let windowFrame: CGRect?
    public let backdropCGImage: CGImage?

    public init(
        cgImage: CGImage,
        jpegData: Data,
        geometry: DisplayGeometry,
        thumbnail: [UInt8],
        capturedAt: CFAbsoluteTime,
        capturedAtMonotonic: CFAbsoluteTime = ProcessInfo.processInfo.systemUptime,
        frameGeneration: UInt64 = 0,
        activeWindowID: CGWindowID? = nil,
        activeAppPID: pid_t? = nil,
        windowFrame: CGRect? = nil,
        backdropCGImage: CGImage? = nil
    ) {
        self.cgImage = cgImage
        self.jpegData = jpegData
        self.geometry = geometry
        self.thumbnail = thumbnail
        self.capturedAt = capturedAt
        self.capturedAtMonotonic = capturedAtMonotonic
        self.frameGeneration = frameGeneration
        self.activeWindowID = activeWindowID
        self.activeAppPID = activeAppPID
        self.windowFrame = windowFrame
        self.backdropCGImage = backdropCGImage
    }

    public func withContext(
        frameGeneration: UInt64? = nil,
        activeWindowID: CGWindowID? = nil,
        activeAppPID: pid_t? = nil,
        windowFrame: CGRect? = nil
    ) -> CapturedFrame {
        CapturedFrame(
            cgImage: cgImage,
            jpegData: jpegData,
            geometry: geometry,
            thumbnail: thumbnail,
            capturedAt: capturedAt,
            capturedAtMonotonic: capturedAtMonotonic,
            frameGeneration: frameGeneration ?? self.frameGeneration,
            activeWindowID: activeWindowID ?? self.activeWindowID,
            activeAppPID: activeAppPID ?? self.activeAppPID,
            windowFrame: windowFrame ?? self.windowFrame,
            backdropCGImage: backdropCGImage
        )
    }
}

enum DisplayContentFilterCacheError: Error {
    case unstableSnapshot
}

/// Reusable thread-safe cache for per-display `SCContentFilter` entries, automatically invalidated
/// on display changes or a change to the set of capture-visible overlays.
/// Eliminates the 35–90 ms `SCShareableContent` full-desktop XPC scan on every screenshot.
public final class DisplayContentFilterCache<Entry>: @unchecked Sendable {
    private let lock = NSLock()
    private let notificationCenter: NotificationCenter
    private var screenObserver: NSObjectProtocol?
    private let overlays: CaptureVisibleOverlayWindowRegistry
    private var cached: (displayID: CGDirectDisplayID, overlays: CaptureVisibleOverlayWindowRegistry.Snapshot, entry: Entry)?
    private var invalidationEpoch: UInt64 = 0

    public convenience init(notificationCenter: NotificationCenter = .default) {
        self.init(notificationCenter: notificationCenter, overlays: .shared)
    }

    init(notificationCenter: NotificationCenter = .default, overlays: CaptureVisibleOverlayWindowRegistry) {
        self.overlays = overlays
        self.notificationCenter = notificationCenter
        self.screenObserver = notificationCenter.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.invalidate()
        }
    }

    deinit {
        if let observer = screenObserver {
            notificationCenter.removeObserver(observer)
        }
    }

    /// Returns the cached entry only when it matches `displayID` and excludes our own process.
    public func entry(for displayID: CGDirectDisplayID) -> Entry? {
        lock.withLock {
            guard let cached, cached.displayID == displayID, cached.overlays === overlays.snapshot else { return nil }
            return cached.entry
        }
    }

    /// Stores `entry` for `displayID`, replacing any prior display's entry.
    public func store(_ entry: Entry, for displayID: CGDirectDisplayID, excludedSelf: Bool) {
        lock.withLock {
            cached = excludedSelf ? (displayID, overlays.snapshot, entry) : nil
        }
    }

    /// Clears the cached filter so the next capture rebuilds it via `SCShareableContent`.
    public func invalidate() {
        lock.withLock {
            invalidationEpoch &+= 1
            cached = nil
        }
    }

    public var currentCachedDisplayID: CGDirectDisplayID? {
        lock.withLock {
            cached?.overlays === overlays.snapshot ? cached?.displayID : nil
        }
    }

    /// Returns a cached entry for `displayID` when valid, or builds it against the current snapshot.
    public func getOrBuild(
        for displayID: CGDirectDisplayID,
        build: () async throws -> (entry: Entry, excludedSelf: Bool)
    ) async throws -> (entry: Entry, excludedSelf: Bool, fromCache: Bool) {
        try await getOrBuild(for: displayID) { _ in try await build() }
    }

    func getOrBuild(
        for displayID: CGDirectDisplayID,
        build: (CaptureVisibleOverlayWindowRegistry.Snapshot) async throws -> (entry: Entry, excludedSelf: Bool)
    ) async throws -> (entry: Entry, excludedSelf: Bool, fromCache: Bool) {
        let maxAttempts = 5
        for _ in 0..<maxAttempts {
            try Task.checkCancellation()
            let (snapshot, epoch, hit) = lock.withLock {
                let snapshot = overlays.snapshot
                let matches = cached?.displayID == displayID && cached?.overlays === snapshot
                return (snapshot, invalidationEpoch, matches ? cached?.entry : nil)
            }
            if let hit { return (hit, true, true) }
            let built = try await build(snapshot)
            // The window set or display topology may have changed during the XPC scan.
            let valid = lock.withLock {
                guard epoch == invalidationEpoch, snapshot === overlays.snapshot else { return false }
                cached = built.excludedSelf ? (displayID, snapshot, built.entry) : nil
                return true
            }
            if valid { return (built.entry, built.excludedSelf, false) }
        }
        throw DisplayContentFilterCacheError.unstableSnapshot
    }
}

protocol DisplayCaptureStream: AnyObject {
    func stopSampling() async
}

extension SCStream: DisplayCaptureStream {
    func stopSampling() async { try? await stopCapture() }
}

/// High-performance native macOS screen capture powered by `ScreenCaptureKit`.
/// Maintains a 15 fps persistent `SCStream` hot-frame cache (excluding our control windows)
/// and caches `SCContentFilter` per display for near-zero-latency captures, with instant
/// `SCScreenshotManager` fallback and on-demand 1600px high-detail inspection mode.
public final class ScreenCaptureManager: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public static let shared = ScreenCaptureManager(overlays: .shared)

    public static let defaultMaxWidth: Int = 1280
    public static let highDetailMaxWidth: Int = 1600
    public static let defaultStreamFrameRate: Int = 15
    /// Minimum interval between `makeLumaThumbnail` / `thumbnailBuffer.recordFrame` calls while
    /// `SCStream` is boosted above `defaultStreamFrameRate` (e.g. 30fps Vision face tracking),
    /// ensuring `AdaptiveWaitController` and `RapidPressBurstWatchdog` never see >15fps frame counts.
    public static let boostedThumbnailMinInterval: TimeInterval = (1.0 / Double(defaultStreamFrameRate)) - 0.002
    public static let lumaThumbnailWidth: Int = 32
    public static let lumaThumbnailHeight: Int = 20
    public static let lumaThumbnailBlockSize: Int = 4
    private static let thumbnailRingCapacity: Int = 8

    public struct StreamThumbnailSample: Equatable, Sendable {
        public let sequence: UInt64
        public let displayID: CGDirectDisplayID
        public let timestamp: CFAbsoluteTime
        public let thumbnail: [UInt8]

        public init(
            sequence: UInt64,
            displayID: CGDirectDisplayID,
            timestamp: CFAbsoluteTime,
            thumbnail: [UInt8]
        ) {
            self.sequence = sequence
            self.displayID = displayID
            self.timestamp = timestamp
            self.thumbnail = thumbnail
        }
    }

    public struct MotionStabilizationOutcome: Equatable, Sendable {
        public enum Reason: String, Equatable, Sendable {
            case stabilizedEarly = "stabilized_early"
            case capped = "capped"
            case unavailable = "unavailable"
            case cancelled = "cancelled"
        }

        public let reason: Reason
        public let elapsedMs: Double
        public let polls: Int
        public let sawMotion: Bool
        public let lastMaxBlockMAD: Double?

        public init(
            reason: Reason,
            elapsedMs: Double,
            polls: Int,
            sawMotion: Bool,
            lastMaxBlockMAD: Double?
        ) {
            self.reason = reason
            self.elapsedMs = elapsedMs
            self.polls = polls
            self.sawMotion = sawMotion
            self.lastMaxBlockMAD = lastMaxBlockMAD
        }
    }

    /// Thread-safe, unit-testable ring buffer and liveness tracker for live 32×20 `SCStream`
    /// luma thumbnails. Tracks `lastAliveTimestamp` across damage-driven `.idle` callbacks (where
    /// `CMSampleBufferGetImageBuffer == nil`) so a static screen during a 2–3s LLM TTFT remains valid.
    public struct StreamThumbnailBuffer: Sendable {
        public let capacity: Int
        public private(set) var isRunning: Bool = false
        public private(set) var displayID: CGDirectDisplayID = 0
        public private(set) var excludedSelf: Bool = false
        public private(set) var sequence: UInt64 = 0
        public private(set) var lastAliveTimestamp: CFAbsoluteTime = 0
        public private(set) var lastRecordedFrameTimestamp: CFAbsoluteTime = 0
        public private(set) var samples: [StreamThumbnailSample] = []

        public init(capacity: Int = 8) {
            self.capacity = max(1, capacity)
        }

        public mutating func start(
            displayID: CGDirectDisplayID,
            excludedSelf: Bool,
            at now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
        ) {
            isRunning = true
            self.displayID = displayID
            self.excludedSelf = excludedSelf
            lastAliveTimestamp = now
            lastRecordedFrameTimestamp = 0
        }

        public mutating func recordIdleHeartbeat(at now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
            guard isRunning else { return }
            lastAliveTimestamp = max(lastAliveTimestamp, now)
        }

        /// Returns `true` when recording a new thumbnail at `now` obeys `minInterval` (`<= 15fps` throttle).
        public func shouldRecordFrame(
            at now: CFAbsoluteTime,
            minInterval: TimeInterval
        ) -> Bool {
            guard isRunning else { return false }
            guard minInterval > 0, lastRecordedFrameTimestamp > 0 else { return true }
            return (now - lastRecordedFrameTimestamp) >= minInterval
        }

        @discardableResult
        public mutating func recordFrame(
            thumbnail: [UInt8],
            at now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
        ) -> StreamThumbnailSample? {
            guard isRunning else { return nil }
            sequence &+= 1
            lastAliveTimestamp = max(lastAliveTimestamp, now)
            lastRecordedFrameTimestamp = max(lastRecordedFrameTimestamp, now)
            let sample = StreamThumbnailSample(
                sequence: sequence,
                displayID: displayID,
                timestamp: now,
                thumbnail: thumbnail
            )
            samples.append(sample)
            if samples.count > capacity {
                samples.removeFirst(samples.count - capacity)
            }
            return sample
        }

        /// Throttled variant that skips invoking `makeThumbnail` when `minInterval` has not elapsed,
        /// refreshing `lastAliveTimestamp` via `recordIdleHeartbeat` instead.
        @discardableResult
        public mutating func recordFrameIfAllowed(
            at now: CFAbsoluteTime,
            minInterval: TimeInterval,
            makeThumbnail: () -> [UInt8]?
        ) -> StreamThumbnailSample? {
            guard isRunning else { return nil }
            guard shouldRecordFrame(at: now, minInterval: minInterval) else {
                recordIdleHeartbeat(at: now)
                return nil
            }
            if let thumb = makeThumbnail() {
                return recordFrame(thumbnail: thumb, at: now)
            }
            recordIdleHeartbeat(at: now)
            return nil
        }

        public mutating func reset() {
            isRunning = false
            displayID = 0
            excludedSelf = false
            lastAliveTimestamp = 0
            lastRecordedFrameTimestamp = 0
            samples.removeAll()
        }

        public func latestSample(
            for targetDisplayID: CGDirectDisplayID? = nil,
            now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent(),
            maxAgeSeconds: TimeInterval = 2.0
        ) -> StreamThumbnailSample? {
            guard isRunning, excludedSelf else { return nil }
            if let tid = targetDisplayID, tid != 0, displayID != tid {
                return nil
            }
            guard let latest = samples.last else { return nil }
            guard ScreenCaptureManager.isStreamSampleFresh(
                sampleTimestamp: latest.timestamp,
                lastAliveTimestamp: lastAliveTimestamp,
                now: now,
                maxAgeSeconds: maxAgeSeconds
            ) else {
                return nil
            }
            return latest
        }

        public func recentSamples(
            for targetDisplayID: CGDirectDisplayID? = nil,
            now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent(),
            maxAgeSeconds: TimeInterval = 2.0
        ) -> [StreamThumbnailSample] {
            guard isRunning, excludedSelf else { return [] }
            if let tid = targetDisplayID, tid != 0, displayID != tid {
                return []
            }
            if ScreenCaptureManager.isStreamSampleFresh(
                sampleTimestamp: samples.last?.timestamp ?? 0,
                lastAliveTimestamp: lastAliveTimestamp,
                now: now,
                maxAgeSeconds: maxAgeSeconds
            ) {
                return samples
            }
            return []
        }
    }

    /// Returns `true` when either the sample itself or the owning stream's latest liveness heartbeat
    /// (including damage-driven `.idle` callbacks with `imageBuffer == nil`) falls within `maxAgeSeconds`.
    public static func isStreamSampleFresh(
        sampleTimestamp: CFAbsoluteTime,
        lastAliveTimestamp: CFAbsoluteTime,
        now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent(),
        maxAgeSeconds: TimeInterval = 2.0
    ) -> Bool {
        let freshest = max(sampleTimestamp, lastAliveTimestamp)
        guard freshest > 0 else { return false }
        return (now - freshest) < maxAgeSeconds
    }

    /// Pure state machine for SCStream 32×20 motion-stabilized early capture.
    /// Evaluates successive 32×20 luma thumbnails via local `max-block diff` (`4×4` tiles):
    /// - When frame `sequence` is provided (live 15 fps `SCStream`), repeated polls of the exact same
    ///   `sequence` do NOT count as new stable frames; stabilization requires either `requiredStableFrames`
    ///   new distinct sequences below `settleThreshold`, or a full no-damage quiet window (`noDamageQuietMs`,
    ///   default `95ms`) after `sawMotion || elapsedMs >= minFloorMs`.
    /// - When `sequence` is `nil` (unsequenced test double), each poll counts as an independent frame.
    public struct MotionStabilizationDetector: Sendable {
        public static let defaultPollIntervalMs: Double = 16.0
        public static let defaultMinFloorMs: Double = 32.0
        public static let defaultMaxWaitMs: Double = 120.0
        public static let defaultNoDamageQuietMs: Double = 95.0
        public static let defaultMotionThreshold: Double = 4.0
        public static let defaultSettleThreshold: Double = 3.0
        public static let defaultRequiredStableFrames: Int = 2

        public enum StepResult: Equatable, Sendable {
            case keepWaiting
            case stabilizedEarly
            case capped
        }

        public let minFloorMs: Double
        public let maxWaitMs: Double
        public let noDamageQuietMs: Double
        public let motionThreshold: Double
        public let settleThreshold: Double
        public let requiredStableFrames: Int

        private let baselineThumb: [UInt8]
        private var previousThumb: [UInt8]
        private var lastSequence: UInt64?
        private var lastSequenceChangeElapsedMs: Double = 0.0
        public private(set) var sawMotion: Bool = false
        public private(set) var consecutiveStableFrames: Int = 0
        public private(set) var lastMaxBlockMAD: Double = 0.0

        public init(
            baselineThumb: [UInt8],
            initialSequence: UInt64? = nil,
            minFloorMs: Double = defaultMinFloorMs,
            maxWaitMs: Double = defaultMaxWaitMs,
            noDamageQuietMs: Double = defaultNoDamageQuietMs,
            motionThreshold: Double = defaultMotionThreshold,
            settleThreshold: Double = defaultSettleThreshold,
            requiredStableFrames: Int = defaultRequiredStableFrames
        ) {
            self.baselineThumb = baselineThumb
            self.previousThumb = baselineThumb
            self.lastSequence = initialSequence
            self.minFloorMs = max(0.0, minFloorMs)
            self.maxWaitMs = max(1.0, maxWaitMs)
            self.noDamageQuietMs = max(0.0, noDamageQuietMs)
            self.motionThreshold = max(0.0, motionThreshold)
            self.settleThreshold = max(0.0, settleThreshold)
            self.requiredStableFrames = max(1, requiredStableFrames)
        }

        /// Seeds motion when an initial live thumbnail already diverges from a pre-action baseline.
        public mutating func seedInitialObservation(_ currentThumb: [UInt8], sequence: UInt64? = nil) {
            let diff = ScreenCaptureManager.thumbnailMaxBlockMAD(currentThumb, baselineThumb)
            lastMaxBlockMAD = diff
            if diff >= motionThreshold {
                sawMotion = true
            }
            previousThumb = currentThumb
            lastSequence = sequence
            lastSequenceChangeElapsedMs = 0.0
        }

        public mutating func observe(
            elapsedMs: Double,
            currentThumb: [UInt8],
            sequence: UInt64? = nil
        ) -> StepResult {
            // Live 15 fps SCStream mode: ignore repeated polls of the exact same sequence buffer
            // until either a new distinct sequence arrives or a full no-damage quiet window elapses.
            if let seq = sequence, let prevSeq = lastSequence, seq == prevSeq {
                if (sawMotion || elapsedMs >= minFloorMs),
                   (elapsedMs - lastSequenceChangeElapsedMs) >= noDamageQuietMs {
                    lastMaxBlockMAD = 0.0
                    return .stabilizedEarly
                }
                if elapsedMs >= maxWaitMs {
                    return .capped
                }
                return .keepWaiting
            }

            let stepDiff = ScreenCaptureManager.thumbnailMaxBlockMAD(currentThumb, previousThumb)
            let baseDiff = ScreenCaptureManager.thumbnailMaxBlockMAD(currentThumb, baselineThumb)
            lastMaxBlockMAD = stepDiff
            if stepDiff >= motionThreshold || baseDiff >= motionThreshold {
                sawMotion = true
            }
            if stepDiff < settleThreshold {
                consecutiveStableFrames += 1
            } else {
                consecutiveStableFrames = 0
            }
            previousThumb = currentThumb
            if let seq = sequence {
                lastSequence = seq
                lastSequenceChangeElapsedMs = elapsedMs
            }

            if consecutiveStableFrames >= requiredStableFrames && (sawMotion || elapsedMs >= minFloorMs) {
                return .stabilizedEarly
            }
            if elapsedMs >= maxWaitMs {
                return .capped
            }
            return .keepWaiting
        }
    }

    private struct CachedDisplayFilter: @unchecked Sendable {
        let filter: SCContentFilter
        let logicalWidth: Int
        let logicalHeight: Int
        let overlays: CaptureVisibleOverlayWindowRegistry.Snapshot
    }

    private let maxSendWidth: Int = ScreenCaptureManager.defaultMaxWidth
    private let jpegQuality: CGFloat = 0.65
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let streamQueue = DispatchQueue(label: "com.copilot.skydive.sck", qos: .userInteractive)
    private let lock = NSLock()
    private let contentFilterCache: DisplayContentFilterCache<CachedDisplayFilter>
    private let overlays: CaptureVisibleOverlayWindowRegistry
    private var permissionDeniedHandler: (@Sendable (Int) -> Void)?

    public func setPermissionDeniedHandler(_ handler: (@Sendable (Int) -> Void)?) {
        lock.withLock {
            permissionDeniedHandler = handler
        }
    }

    struct StreamConfigSpec: Sendable {
        let width: Int
        let height: Int
        let queueDepth: Int
        let showsCursor: Bool
        let pixelFormat: OSType

        func makeSCStreamConfiguration(fps: Int) -> SCStreamConfiguration {
            let cfg = SCStreamConfiguration()
            cfg.width = width
            cfg.height = height
            cfg.minimumFrameInterval = CMTime(
                value: 1,
                timescale: CMTimeScale(max(ScreenCaptureManager.defaultStreamFrameRate, fps))
            )
            cfg.queueDepth = queueDepth
            cfg.showsCursor = showsCursor
            cfg.pixelFormat = pixelFormat
            return cfg
        }
    }

    struct StartedStream {
        let source: DisplayCaptureStream
        let pixelWidth: Int
        let overlays: CaptureVisibleOverlayWindowRegistry.Snapshot
        let configSpec: StreamConfigSpec?
        let initialFrameRate: Int

        init(
            source: DisplayCaptureStream,
            pixelWidth: Int,
            overlays: CaptureVisibleOverlayWindowRegistry.Snapshot,
            configSpec: StreamConfigSpec? = nil,
            initialFrameRate: Int = ScreenCaptureManager.defaultStreamFrameRate
        ) {
            self.source = source
            self.pixelWidth = pixelWidth
            self.overlays = overlays
            self.configSpec = configSpec
            self.initialFrameRate = initialFrameRate
        }
    }
    typealias StreamStarter = @Sendable (CGDirectDisplayID) async throws -> StartedStream
    private let streamStarter: StreamStarter?
    // A single worker follows the latest request. Only explicit stop revokes demand.
    private var desiredStreamDisplayID: CGDirectDisplayID?
    private var streamEpoch: UInt64 = 0
    private var streamStartTask: Task<Void, Never>?
    private var stream: DisplayCaptureStream?
    private var streamDisplayID: CGDirectDisplayID = 0
    private var streamPixelWidth: Int = 0
    private var streamOverlays: CaptureVisibleOverlayWindowRegistry.Snapshot?
    private var streamConfigSpec: StreamConfigSpec?
    private var desiredFrameRate: Int = ScreenCaptureManager.defaultStreamFrameRate
    private var frameRateUpdateEpoch: UInt64 = 0
    private var frameRateUpdateTask: Task<Void, Never>?
    private var liveFrameListener: (@Sendable (CVPixelBuffer, CGDirectDisplayID, TimeInterval) -> Void)?
    // A stream retains its own filter even when the screenshot cache has been invalidated.
    private var streamFilterIsCurrent: Bool {
        streamOverlays === overlays.snapshot
    }
    private var latestPixelBuffer: CVPixelBuffer?
    private var latestTimestamp: CFAbsoluteTime = 0
    private var latestTimestampMonotonic: CFAbsoluteTime = 0
    private var latestGeometry: DisplayGeometry?
    private var thumbnailBuffer = StreamThumbnailBuffer(capacity: ScreenCaptureManager.thumbnailRingCapacity)

    init(overlays: CaptureVisibleOverlayWindowRegistry, streamStarter: StreamStarter? = nil) {
        self.overlays = overlays
        self.contentFilterCache = DisplayContentFilterCache(overlays: overlays)
        self.streamStarter = streamStarter
        super.init()
    }

    /// Current target frame rate for the persistent `SCStream` (`15` idle default, `30` while live face tracking is active).
    public var currentDesiredFrameRate: Int {
        lock.withLock { desiredFrameRate }
    }

    /// Returns `true` while a live frame callback (e.g. opt-in Vision face tracking) is attached.
    public var hasLiveFrameListener: Bool {
        lock.withLock { liveFrameListener != nil }
    }

    /// Dynamically boosts the existing persistent `SCStream` to `fps` (e.g. 30fps) and forwards live
    /// `CVPixelBuffer` frames with their exact `streamDisplayID` and monotonic timestamp to `onFrame` with zero extra stream;
    /// immediately detaches the callback and restores `15fps` when `enabled == false` (strict 0-FPS idle dormancy).
    /// While boosted above 15fps, downstream `thumbnailBuffer` extraction remains throttled to `<= 15fps`.
    public func setLiveFrameTracking(
        enabled: Bool,
        fps: Int = 30,
        targetDisplayID: CGDirectDisplayID? = nil,
        onFrame: (@Sendable (CVPixelBuffer, CGDirectDisplayID, TimeInterval) -> Void)? = nil
    ) {
        let targetFPS = enabled
            ? max(Self.defaultStreamFrameRate, min(60, fps))
            : Self.defaultStreamFrameRate
        let (hasActiveStream, currentDisplayID, hasCustomStarter) = lock.withLock {
            () -> (Bool, CGDirectDisplayID, Bool) in
            self.desiredFrameRate = targetFPS
            self.liveFrameListener = enabled ? onFrame : nil
            self.frameRateUpdateEpoch &+= 1
            let updateEpoch = self.frameRateUpdateEpoch
            if self.stream is SCStream, self.streamConfigSpec != nil {
                let previousTask = self.frameRateUpdateTask
                self.frameRateUpdateTask = Task { [weak self] in
                    await previousTask?.value
                    guard let self else { return }
                    let pending: (SCStream, SCStreamConfiguration)? = self.lock.withLock {
                        guard self.frameRateUpdateEpoch == updateEpoch,
                              let scStream = self.stream as? SCStream,
                              let spec = self.streamConfigSpec else {
                            return nil
                        }
                        return (scStream, spec.makeSCStreamConfiguration(fps: self.desiredFrameRate))
                    }
                    if let (scStream, cfg) = pending {
                        try? await scStream.updateConfiguration(cfg)
                    }
                }
            }
            return (
                self.stream != nil,
                self.streamDisplayID,
                self.streamStarter != nil
            )
        }

        guard enabled else { return }
        let resolvedDisplayID = (targetDisplayID ?? 0) != 0
            ? targetDisplayID!
            : (currentDisplayID != 0 ? currentDisplayID : activeDisplayBounds().displayID)
        if !hasActiveStream || (currentDisplayID != 0 && currentDisplayID != resolvedDisplayID) {
            if hasCustomStarter || !TelemetryLogger.isRunningUnderXCTest {
                requestStream(for: resolvedDisplayID)
            }
        }
    }

    /// Invalidates the cached `SCContentFilter` (normally triggered automatically on display change).
    public func invalidateContentFilterCache() {
        contentFilterCache.invalidate()
    }

    /// Returns `true` only when an existing persistent `SCStream` matches `targetDisplayID` AND
    /// was created with our own process excluded from capture (`streamExcludedSelf == true`).
    /// Prevents first-frame self-occlusion when warm-up ran before our floating panel existed.
    public static func shouldReuseStream(
        hasStream: Bool,
        streamDisplayID: CGDirectDisplayID,
        targetDisplayID: CGDirectDisplayID,
        streamExcludedSelf: Bool
    ) -> Bool {
        hasStream && streamDisplayID == targetDisplayID && streamExcludedSelf
    }

    /// Computes crisp capture pixel dimensions honoring both logical display size and Retina backing scale,
    /// capping at `targetMaxWidth` without upscaling low-DPI displays.
    public static func computeCapturePixelSize(
        logicalWidth: Int,
        logicalHeight: Int,
        backingScale: Double,
        targetMaxWidth: Int
    ) -> (width: Int, height: Int) {
        let clampedScale = max(1.0, backingScale)
        let physicalW = max(1.0, Double(logicalWidth) * clampedScale)
        let physicalH = max(1.0, Double(logicalHeight) * clampedScale)
        let cappedMaxW = max(320.0, Double(targetMaxWidth))
        let outW = min(cappedMaxW, physicalW)
        let ratio = outW / physicalW
        let outH = max(1.0, round(physicalH * ratio))
        return (max(1, Int(round(outW))), Int(outH))
    }

    /// Resolves the `NSScreen.backingScaleFactor` for a given `CGDirectDisplayID`.
    public static func backingScaleFactor(for displayID: CGDirectDisplayID) -> Double {
        for screen in NSScreen.screens {
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
               CGDirectDisplayID(num.uint32Value) == displayID {
                return max(1.0, Double(screen.backingScaleFactor))
            }
        }
        return max(1.0, Double(NSScreen.main?.backingScaleFactor ?? 1.0))
    }

    // MARK: - Display helpers

    public func activeDisplayBounds() -> (displayID: CGDirectDisplayID, rect: CGRect) {
        let cursor = CGEvent(source: nil)?.location ?? .zero
        var count: UInt32 = 0
        var displayID: CGDirectDisplayID = CGMainDisplayID()
        if CGGetDisplaysWithPoint(cursor, 1, &displayID, &count) != .success || count == 0 {
            displayID = CGMainDisplayID()
        }
        let bounds = CGDisplayBounds(displayID)
        return (displayID, bounds)
    }

    public func warmUp() {
        requestStream(for: activeDisplayBounds().displayID)
    }

    public func stopStream() {
        let (pending, active) = lock.withLock {
            streamEpoch &+= 1
            desiredStreamDisplayID = nil
            let pending = streamStartTask
            streamStartTask = nil
            return (pending, detachStreamLocked())
        }
        pending?.cancel()
        if let active { Task { await active.stopSampling() } }
    }

    private func detachStreamLocked() -> DisplayCaptureStream? {
        let active = stream
        stream = nil
        streamDisplayID = 0
        streamPixelWidth = 0
        streamOverlays = nil
        streamConfigSpec = nil
        frameRateUpdateEpoch &+= 1
        latestPixelBuffer = nil
        latestTimestamp = 0
        latestTimestampMonotonic = 0
        thumbnailBuffer.reset()
        return active
    }

    // MARK: - Capture

    public func captureFrame(
        fresh: Bool = false,
        maxWidth: Int? = nil,
        mode: CaptureQualityMode = .standard,
        jpegQuality: CGFloat? = nil,
        roiScreenRect: CGRect? = nil,
        targetDisplayID: CGDirectDisplayID? = nil,
        encodeJPEG: Bool = true
    ) async throws -> CapturedFrame {
        let displayID: CGDirectDisplayID
        let bounds: CGRect
        if let explicitID = targetDisplayID, explicitID != 0 {
            let explicitBounds = CGDisplayBounds(explicitID)
            if explicitBounds.width > 0 && explicitBounds.height > 0 {
                displayID = explicitID
                bounds = explicitBounds
            } else {
                (displayID, bounds) = activeDisplayBounds()
            }
        } else {
            (displayID, bounds) = activeDisplayBounds()
        }
        let targetW = max(320, maxWidth ?? mode.maxWidth)
        let effectiveQuality: CGFloat = jpegQuality ?? (
            (targetW >= Self.highDetailMaxWidth)
                ? max(mode.jpegQuality, 0.82)
                : mode.jpegQuality
        )
        let backingScale = Self.backingScaleFactor(for: displayID)

        // Fast path: hot SCStream frame (< 0.45s old) ONLY when fresh is not forced,
        // no ROI crop is requested, the stream excluded our own process, and the hot ring
        // resolution is already sufficient for `targetW` (never downscale 1600px requests to 1280px).
        if !fresh && roiScreenRect == nil {
            await requestStream(for: displayID)?.value
            let (pb, ts, tsMono, dispMatch, ringWidth, filterIsCurrent) = lock.withLock {
                (latestPixelBuffer, latestTimestamp, latestTimestampMonotonic, streamDisplayID == displayID, streamPixelWidth, streamFilterIsCurrent)
            }

            let minRequiredWidth = min(targetW, max(1, Int(round(bounds.width * backingScale))))
            if dispMatch, filterIsCurrent, ringWidth >= minRequiredWidth, let pb, (CFAbsoluteTimeGetCurrent() - ts) < 0.45 {
                if let rawCG = makeCGImage(from: pb) {
                    return try buildCapturedFrame(
                        rawImage: rawCG,
                        displayID: displayID,
                        bounds: bounds,
                        backingScale: backingScale,
                        maxWidth: targetW,
                        jpegQuality: effectiveQuality,
                        encodeJPEG: encodeJPEG,
                        capturedAtMonotonic: tsMono > 0 ? tsMono : ProcessInfo.processInfo.systemUptime
                    )
                }
            }
        }

        // Snapshot monotonic time BEFORE starting capture so any user input arriving mid-capture
        // strictly invalidates this frame against `pictureRequiredAfter`.
        let captureStartedMonotonic = ProcessInfo.processInfo.systemUptime
        // On-demand crisp capture via SCScreenshotManager using cached per-display SCContentFilter
        // (avoids 35–90 ms SCShareableContent full-desktop XPC scan on every capture).
        let cgImage = try await captureRawScreenshot(
            displayID: displayID,
            backingScale: backingScale,
            targetWidth: targetW,
            captureNativeResolution: roiScreenRect != nil
        )
        let fullFrame = try buildCapturedFrame(
            rawImage: cgImage,
            displayID: displayID,
            bounds: bounds,
            backingScale: backingScale,
            maxWidth: roiScreenRect != nil ? cgImage.width : targetW,
            jpegQuality: effectiveQuality,
            encodeJPEG: roiScreenRect != nil ? false : encodeJPEG,
            capturedAtMonotonic: captureStartedMonotonic
        )
        if let roi = roiScreenRect {
            return try Self.cropFrame(
                fullFrame,
                roiScreenRect: roi,
                maxWidth: targetW,
                jpegQuality: effectiveQuality,
                encodeJPEG: encodeJPEG
            )
        }
        return fullFrame
    }

    /// Captures a frame and renders the red crosshair directly on the resized `CGImage` before
    /// encoding JPEG ONCE (zero JPEG encode -> decode -> re-encode round-trip).
    /// Returns both the clean `CapturedFrame` (with unmutated `cgImage`) and the annotated JPEG bytes.
    public func captureAnnotatedFrame(
        screenPoint: CGPoint,
        fresh: Bool = true,
        maxWidth: Int? = nil,
        mode: CaptureQualityMode = .standard,
        jpegQuality: CGFloat? = nil
    ) async throws -> (frame: CapturedFrame, annotatedJPEG: Data) {
        let (displayID, bounds) = activeDisplayBounds()
        let targetW = max(320, maxWidth ?? mode.maxWidth)
        let effectiveQuality: CGFloat = jpegQuality ?? max(mode.jpegQuality, 0.78)
        let backingScale = Self.backingScaleFactor(for: displayID)

        if !fresh {
            await requestStream(for: displayID)?.value
            let (pb, ts, tsMono, dispMatch, ringWidth, filterIsCurrent) = lock.withLock {
                (latestPixelBuffer, latestTimestamp, latestTimestampMonotonic, streamDisplayID == displayID, streamPixelWidth, streamFilterIsCurrent)
            }
            let minRequiredWidth = min(targetW, max(1, Int(round(bounds.width * backingScale))))
            if dispMatch, filterIsCurrent, ringWidth >= minRequiredWidth, let pb, (CFAbsoluteTimeGetCurrent() - ts) < 0.45,
               let rawCG = makeCGImage(from: pb) {
                return try buildAnnotatedFrameSinglePass(
                    rawImage: rawCG,
                    displayID: displayID,
                    bounds: bounds,
                    backingScale: backingScale,
                    maxWidth: targetW,
                    jpegQuality: effectiveQuality,
                    screenPoint: screenPoint,
                    capturedAtMonotonic: tsMono > 0 ? tsMono : ProcessInfo.processInfo.systemUptime
                )
            }
        }

        let captureStartedMonotonic = ProcessInfo.processInfo.systemUptime
        let rawCG = try await captureRawScreenshot(
            displayID: displayID,
            backingScale: backingScale,
            targetWidth: targetW,
            captureNativeResolution: false
        )
        return try buildAnnotatedFrameSinglePass(
            rawImage: rawCG,
            displayID: displayID,
            bounds: bounds,
            backingScale: backingScale,
            maxWidth: targetW,
            jpegQuality: effectiveQuality,
            screenPoint: screenPoint,
            capturedAtMonotonic: captureStartedMonotonic
        )
    }

    /// Fused single-encode helper usable both live and in offline tests:
    /// scales `rawImage` (if needed), computes the luma thumbnail, draws the red crosshair directly
    /// onto an outbound copy of the `CGImage`, and encodes JPEG ONCE (leaving `frame.cgImage` unmutated).
    public func buildAnnotatedFrameSinglePass(
        rawImage: CGImage,
        displayID: CGDirectDisplayID,
        bounds: CGRect,
        backingScale: Double = 1.0,
        maxWidth: Int = ScreenCaptureManager.defaultMaxWidth,
        jpegQuality: CGFloat = 0.78,
        screenPoint: CGPoint,
        captureWindowContext: Bool = true,
        capturedAtMonotonic: CFAbsoluteTime = ProcessInfo.processInfo.systemUptime
    ) throws -> (frame: CapturedFrame, annotatedJPEG: Data) {
        let finalImg: CGImage
        if rawImage.width > maxWidth {
            let newH = max(1, Int(round(Double(rawImage.height) * Double(maxWidth) / Double(rawImage.width))))
            finalImg = resizeCGImage(rawImage, width: maxWidth, height: newH) ?? rawImage
        } else {
            finalImg = rawImage
        }

        let thumb = makeLumaThumbnail(finalImg, w: 32, h: 20)
        let geo = DisplayGeometry(
            displayID: displayID,
            originX: bounds.origin.x,
            originY: bounds.origin.y,
            screenWidth: bounds.size.width,
            screenHeight: bounds.size.height,
            imageWidth: finalImg.width,
            imageHeight: finalImg.height,
            backingScaleFactor: backingScale
        )
        let imagePoint = geo.toImage(
            screenX: Double(screenPoint.x),
            screenY: Double(screenPoint.y)
        )
        guard let annotatedJPEG = PointerMarkerAnnotator.annotateAndEncodeSinglePass(
            cgImage: finalImg,
            imagePoint: imagePoint,
            maxWidth: nil,
            jpegQuality: jpegQuality
        ) else {
            throw NSError(domain: "CopilotSkydive.Capture", code: -4, userInfo: [
                NSLocalizedDescriptionKey: "Single-pass crosshair JPEG encoding failed"
            ])
        }

        let winSnap = captureWindowContext ? ActionGate.captureActiveWindowSnapshot() : nil
        let frame = CapturedFrame(
            cgImage: finalImg,
            jpegData: annotatedJPEG,
            geometry: geo,
            thumbnail: thumb,
            capturedAt: CFAbsoluteTimeGetCurrent(),
            capturedAtMonotonic: capturedAtMonotonic,
            frameGeneration: captureWindowContext ? ActionGate.shared.currentGeneration : 0,
            activeWindowID: winSnap?.windowID,
            activeAppPID: winSnap?.pid,
            windowFrame: winSnap?.frame
        )
        return (frame, annotatedJPEG)
    }

    private func resolveContentFilter(for displayID: CGDirectDisplayID) async throws -> (entry: CachedDisplayFilter, fromCache: Bool) {
        let resolved = try await contentFilterCache.getOrBuild(for: displayID) { overlays in
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
                throw NSError(domain: "CopilotSkydive.Capture", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "未找到可截取的显示器"
                ])
            }
            let entry = CachedDisplayFilter(
                filter: try content.captureFilter(for: scDisplay, allowedWindowIDs: overlays.windowIDs),
                logicalWidth: scDisplay.width,
                logicalHeight: scDisplay.height,
                overlays: overlays
            )
            return (entry: entry, excludedSelf: true)
        }
        return (resolved.entry, resolved.fromCache)
    }

    private func makeScreenshotConfig(
        logicalWidth: Int,
        logicalHeight: Int,
        backingScale: Double,
        targetWidth: Int,
        captureNativeResolution: Bool
    ) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        if captureNativeResolution {
            cfg.width = max(1, Int(round(Double(logicalWidth) * backingScale)))
            cfg.height = max(1, Int(round(Double(logicalHeight) * backingScale)))
        } else {
            let pixelSize = Self.computeCapturePixelSize(
                logicalWidth: logicalWidth,
                logicalHeight: logicalHeight,
                backingScale: backingScale,
                targetMaxWidth: targetWidth
            )
            cfg.width = pixelSize.width
            cfg.height = pixelSize.height
        }
        cfg.showsCursor = false
        cfg.scalesToFit = true
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        return cfg
    }

    private func captureRawScreenshot(
        displayID: CGDirectDisplayID,
        backingScale: Double,
        targetWidth: Int,
        captureNativeResolution: Bool
    ) async throws -> CGImage {
        let (cached, fromCache) = try await resolveContentFilter(for: displayID)
        // Even a filter cache hit may need to recover a failed or interrupted sampler.
        requestStream(for: displayID, onlyIfEnabled: true)
        let cfg = makeScreenshotConfig(
            logicalWidth: cached.logicalWidth,
            logicalHeight: cached.logicalHeight,
            backingScale: backingScale,
            targetWidth: targetWidth,
            captureNativeResolution: captureNativeResolution
        )
        do {
            return try await SCScreenshotManager.captureImage(contentFilter: cached.filter, configuration: cfg)
        } catch where fromCache {
            // Cached display filter became stale (e.g. display topology just changed): rebuild once and retry.
            contentFilterCache.invalidate()
            let (rebuilt, _) = try await resolveContentFilter(for: displayID)
            let retryCfg = makeScreenshotConfig(
                logicalWidth: rebuilt.logicalWidth,
                logicalHeight: rebuilt.logicalHeight,
                backingScale: backingScale,
                targetWidth: targetWidth,
                captureNativeResolution: captureNativeResolution
            )
            return try await SCScreenshotManager.captureImage(contentFilter: rebuilt.filter, configuration: retryCfg)
        }
    }

    public func captureHighDetailFrame() async throws -> CapturedFrame {
        try await captureFrame(fresh: true, maxWidth: Self.highDetailMaxWidth, mode: .highDetail)
    }

    /// Crops a `CapturedFrame` to a screen-coordinate ROI rectangle while preserving exact
    /// `DisplayGeometry` screen<->image coordinate mapping and frame context metadata
    /// (usable offline in tests as well as live captures).
    public static func cropFrame(
        _ frame: CapturedFrame,
        roiScreenRect: CGRect,
        maxWidth: Int? = nil,
        jpegQuality: CGFloat = 0.78,
        encodeJPEG: Bool = true
    ) throws -> CapturedFrame {
        let bounds = frame.geometry.screenRect
        let clipped = roiScreenRect.intersection(bounds)
        guard !clipped.isNull, clipped.width >= 1.0, clipped.height >= 1.0 else {
            return try ensureJPEGIfNeeded(frame, encodeJPEG: encodeJPEG, jpegQuality: jpegQuality)
        }

        let rawW = max(1, frame.cgImage.width)
        let rawH = max(1, frame.cgImage.height)

        let rawMinX = Int(floor(((clipped.minX - bounds.minX) / max(1.0, bounds.width)) * Double(rawW)))
        let rawMinY = Int(floor(((clipped.minY - bounds.minY) / max(1.0, bounds.height)) * Double(rawH)))
        let rawMaxX = Int(ceil(((clipped.maxX - bounds.minX) / max(1.0, bounds.width)) * Double(rawW)))
        let rawMaxY = Int(ceil(((clipped.maxY - bounds.minY) / max(1.0, bounds.height)) * Double(rawH)))

        let pxX = max(0, min(rawW - 1, rawMinX))
        let pxY = max(0, min(rawH - 1, rawMinY))
        let pxW = max(1, min(rawW - pxX, rawMaxX - pxX))
        let pxH = max(1, min(rawH - pxY, rawMaxY - pxY))

        let pixelRect = CGRect(x: pxX, y: pxY, width: pxW, height: pxH)
        guard let cropped = frame.cgImage.cropping(to: pixelRect) else {
            return try ensureJPEGIfNeeded(frame, encodeJPEG: encodeJPEG, jpegQuality: jpegQuality)
        }

        // Compute the exact screen bounds corresponding to the integer-clamped pixel crop so
        // `toScreen` / `toImage` round-trips without subpixel drift.
        let actualOriginX = bounds.minX + (Double(pxX) / Double(rawW)) * bounds.width
        let actualOriginY = bounds.minY + (Double(pxY) / Double(rawH)) * bounds.height
        let actualScreenW = (Double(pxW) / Double(rawW)) * bounds.width
        let actualScreenH = (Double(pxH) / Double(rawH)) * bounds.height
        let actualBounds = CGRect(x: actualOriginX, y: actualOriginY, width: actualScreenW, height: actualScreenH)

        let croppedFrame = try ScreenCaptureManager.shared.buildCapturedFrame(
            rawImage: cropped,
            displayID: frame.geometry.displayID,
            bounds: actualBounds,
            backingScale: frame.geometry.backingScaleFactor,
            maxWidth: maxWidth ?? cropped.width,
            jpegQuality: jpegQuality,
            encodeJPEG: encodeJPEG,
            captureWindowContext: false,
            capturedAtMonotonic: frame.capturedAtMonotonic
        )
        return croppedFrame.withContext(
            frameGeneration: frame.frameGeneration,
            activeWindowID: frame.activeWindowID,
            activeAppPID: frame.activeAppPID,
            windowFrame: frame.windowFrame
        )
    }

    private static func ensureJPEGIfNeeded(
        _ frame: CapturedFrame,
        encodeJPEG: Bool,
        jpegQuality: CGFloat
    ) throws -> CapturedFrame {
        guard encodeJPEG, frame.jpegData.isEmpty else { return frame }
        let encoded = try ScreenCaptureManager.shared.encodeJPEG(frame.cgImage, quality: jpegQuality)
        return CapturedFrame(
            cgImage: frame.cgImage,
            jpegData: encoded,
            geometry: frame.geometry,
            thumbnail: frame.thumbnail,
            capturedAt: frame.capturedAt,
            capturedAtMonotonic: frame.capturedAtMonotonic,
            frameGeneration: frame.frameGeneration,
            activeWindowID: frame.activeWindowID,
            activeAppPID: frame.activeAppPID,
            windowFrame: frame.windowFrame,
            backdropCGImage: frame.backdropCGImage
        )
    }

    /// Computes mean absolute difference (0..255) between two 32x20 luma thumbnails.
    public static func thumbnailMAD(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 255.0 }
        var sum = 0
        for i in 0..<a.count {
            sum += abs(Int(a[i]) - Int(b[i]))
        }
        return Double(sum) / Double(a.count)
    }

    /// Computes the maximum per-block Mean Absolute Difference (0..255) across non-overlapping
    /// `blockSize × blockSize` tiles of two grayscale luma thumbnails (default `32×20` divided into
    /// `8×5 = 40` tiles of `4×4` pixels).
    /// Avoids whole-screen averaging diluting a ~25% active region while still averaging 16 pixels
    /// per tile to reject single-pixel jitter.
    public static func thumbnailMaxBlockMAD(
        _ a: [UInt8],
        _ b: [UInt8],
        width: Int = lumaThumbnailWidth,
        height: Int = lumaThumbnailHeight,
        blockSize: Int = lumaThumbnailBlockSize
    ) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 255.0 }
        guard width > 0, height > 0, blockSize > 0, a.count >= width * height else {
            return thumbnailMAD(a, b)
        }
        var maxMAD = 0.0
        var by = 0
        while by < height {
            let yEnd = min(by + blockSize, height)
            var bx = 0
            while bx < width {
                let xEnd = min(bx + blockSize, width)
                var sum = 0
                var count = 0
                var y = by
                while y < yEnd {
                    let rowOffset = y * width
                    var x = bx
                    while x < xEnd {
                        sum += abs(Int(a[rowOffset + x]) - Int(b[rowOffset + x]))
                        count += 1
                        x += 1
                    }
                    y += 1
                }
                if count > 0 {
                    let mad = Double(sum) / Double(count)
                    if mad > maxMAD {
                        maxMAD = mad
                    }
                }
                bx += blockSize
            }
            by += blockSize
        }
        return maxMAD
    }

    /// Returns the latest fresh 32×20 luma thumbnail sample (with ring-buffer sequence & timestamp)
    /// from the live persistent `SCStream`, or `nil` when the stream is unavailable, stale, not
    /// self-excluding, or attached to a different display.
    public func latestStreamThumbnailSample(
        for targetDisplayID: CGDirectDisplayID? = nil,
        maxAgeSeconds: TimeInterval = 2.0
    ) -> StreamThumbnailSample? {
        let now = CFAbsoluteTimeGetCurrent()
        let (sample, fallbackPB, fallbackTS, dispID, seq): (StreamThumbnailSample?, CVPixelBuffer?, CFAbsoluteTime, CGDirectDisplayID, UInt64) = lock.withLock {
            guard stream != nil, streamFilterIsCurrent else {
                return (nil, nil, 0, 0, 0)
            }
            if let tid = targetDisplayID, tid != 0, streamDisplayID != tid {
                return (nil, nil, 0, 0, 0)
            }
            if let latest = thumbnailBuffer.latestSample(for: targetDisplayID, now: now, maxAgeSeconds: maxAgeSeconds) {
                return (latest, nil, 0, streamDisplayID, latest.sequence)
            }
            if let pb = latestPixelBuffer,
               Self.isStreamSampleFresh(
                sampleTimestamp: latestTimestamp,
                lastAliveTimestamp: thumbnailBuffer.lastAliveTimestamp,
                now: now,
                maxAgeSeconds: maxAgeSeconds
               ) {
                return (nil, pb, latestTimestamp, streamDisplayID, thumbnailBuffer.sequence)
            }
            return (nil, nil, 0, 0, 0)
        }
        if let sample {
            return sample
        }
        guard let pb = fallbackPB,
              let thumb = makeLumaThumbnail(from: pb, w: Self.lumaThumbnailWidth, h: Self.lumaThumbnailHeight) else {
            return nil
        }
        return StreamThumbnailSample(
            sequence: seq,
            displayID: dispID,
            timestamp: fallbackTS,
            thumbnail: thumb
        )
    }

    /// Samples a lightweight 32x20 luma thumbnail directly from the live persistent `SCStream`
    /// hot ring buffer without triggering JPEG encoding or a new screenshot capture.
    /// Returns `nil` when no recent stream frame matching `targetDisplayID` is available.
    public func latestStreamThumbnail(
        for targetDisplayID: CGDirectDisplayID? = nil,
        maxAgeSeconds: TimeInterval = 2.0
    ) -> [UInt8]? {
        latestStreamThumbnailSample(for: targetDisplayID, maxAgeSeconds: maxAgeSeconds)?.thumbnail
    }

    /// Returns recent fresh 32×20 luma thumbnail samples from the live `SCStream` ring buffer.
    public func recentStreamThumbnails(
        for targetDisplayID: CGDirectDisplayID? = nil,
        maxAgeSeconds: TimeInterval = 2.0
    ) -> [StreamThumbnailSample] {
        let now = CFAbsoluteTimeGetCurrent()
        return lock.withLock {
            guard stream != nil, streamFilterIsCurrent else { return [] }
            return thumbnailBuffer.recentSamples(for: targetDisplayID, now: now, maxAgeSeconds: maxAgeSeconds)
        }
    }

    /// Sequence-aware pure, headless-safe async waiter driving `MotionStabilizationDetector`:
    /// polls `sampleFrame` at `pollIntervalMs` (~16ms) up to `maxWaitMs` (120ms), returning early
    /// once motion is seen (or `minFloorMs` elapses) and either `requiredStableFrames` new distinct
    /// sequences stabilize below `settleThreshold` or a full no-damage quiet window (`noDamageQuietMs`)
    /// confirms a static screen. Returns `.unavailable` immediately when `sampleFrame` produces `nil`.
    public static func waitForMotionStabilization(
        baselineThumb: [UInt8]? = nil,
        sampleFrame: @Sendable () -> (thumbnail: [UInt8], sequence: UInt64?)?,
        pollIntervalMs: Double = MotionStabilizationDetector.defaultPollIntervalMs,
        minFloorMs: Double = MotionStabilizationDetector.defaultMinFloorMs,
        maxWaitMs: Double = MotionStabilizationDetector.defaultMaxWaitMs,
        noDamageQuietMs: Double = MotionStabilizationDetector.defaultNoDamageQuietMs,
        motionThreshold: Double = MotionStabilizationDetector.defaultMotionThreshold,
        settleThreshold: Double = MotionStabilizationDetector.defaultSettleThreshold,
        requiredStableFrames: Int = MotionStabilizationDetector.defaultRequiredStableFrames,
        nowMs: (@Sendable () -> Double)? = nil,
        isCancelled: @Sendable () -> Bool = { Task.isCancelled },
        sleepNs: @Sendable (UInt64) async -> Bool
    ) async -> MotionStabilizationOutcome {
        guard !isCancelled() else {
            return MotionStabilizationOutcome(reason: .cancelled, elapsedMs: 0, polls: 0, sawMotion: false, lastMaxBlockMAD: nil)
        }
        guard let initialSample = sampleFrame() else {
            return MotionStabilizationOutcome(reason: .unavailable, elapsedMs: 0, polls: 0, sawMotion: false, lastMaxBlockMAD: nil)
        }

        let effectivePollMs = max(1.0, pollIntervalMs)
        let effectiveMaxWaitMs = max(effectivePollMs, maxWaitMs)
        var detector = MotionStabilizationDetector(
            baselineThumb: baselineThumb ?? initialSample.thumbnail,
            initialSequence: initialSample.sequence,
            minFloorMs: minFloorMs,
            maxWaitMs: effectiveMaxWaitMs,
            noDamageQuietMs: noDamageQuietMs,
            motionThreshold: motionThreshold,
            settleThreshold: settleThreshold,
            requiredStableFrames: requiredStableFrames
        )
        if baselineThumb != nil {
            detector.seedInitialObservation(initialSample.thumbnail, sequence: initialSample.sequence)
        }

        let startMonotonicMs = nowMs?()
        var accumulatedMs = 0.0
        var polls = 0

        while !isCancelled() {
            let currentElapsedMs: Double
            if let startM = startMonotonicMs, let clock = nowMs {
                currentElapsedMs = max(accumulatedMs, max(0.0, clock() - startM))
            } else {
                currentElapsedMs = accumulatedMs
            }
            let remainingMs = effectiveMaxWaitMs - currentElapsedMs
            if remainingMs <= 0.5 {
                return MotionStabilizationOutcome(
                    reason: .capped,
                    elapsedMs: min(effectiveMaxWaitMs, currentElapsedMs),
                    polls: polls,
                    sawMotion: detector.sawMotion,
                    lastMaxBlockMAD: polls > 0 ? detector.lastMaxBlockMAD : nil
                )
            }

            let stepMs = min(effectivePollMs, remainingMs)
            let stepNs = UInt64((stepMs * 1_000_000.0).rounded())
            let completed = await sleepNs(stepNs)
            guard completed, !isCancelled() else {
                return MotionStabilizationOutcome(
                    reason: .cancelled,
                    elapsedMs: accumulatedMs,
                    polls: polls,
                    sawMotion: detector.sawMotion,
                    lastMaxBlockMAD: polls > 0 ? detector.lastMaxBlockMAD : nil
                )
            }

            accumulatedMs += stepMs
            polls += 1
            let observedElapsedMs: Double
            if let startM = startMonotonicMs, let clock = nowMs {
                observedElapsedMs = max(accumulatedMs, max(0.0, clock() - startM))
            } else {
                observedElapsedMs = accumulatedMs
            }

            guard let current = sampleFrame() else {
                return MotionStabilizationOutcome(
                    reason: .unavailable,
                    elapsedMs: observedElapsedMs,
                    polls: polls,
                    sawMotion: detector.sawMotion,
                    lastMaxBlockMAD: detector.lastMaxBlockMAD
                )
            }

            switch detector.observe(
                elapsedMs: observedElapsedMs,
                currentThumb: current.thumbnail,
                sequence: current.sequence
            ) {
            case .stabilizedEarly:
                return MotionStabilizationOutcome(
                    reason: .stabilizedEarly,
                    elapsedMs: observedElapsedMs,
                    polls: polls,
                    sawMotion: detector.sawMotion,
                    lastMaxBlockMAD: detector.lastMaxBlockMAD
                )
            case .capped:
                return MotionStabilizationOutcome(
                    reason: .capped,
                    elapsedMs: min(effectiveMaxWaitMs, observedElapsedMs),
                    polls: polls,
                    sawMotion: detector.sawMotion,
                    lastMaxBlockMAD: detector.lastMaxBlockMAD
                )
            case .keepWaiting:
                continue
            }
        }

        return MotionStabilizationOutcome(
            reason: .cancelled,
            elapsedMs: accumulatedMs,
            polls: polls,
            sawMotion: detector.sawMotion,
            lastMaxBlockMAD: polls > 0 ? detector.lastMaxBlockMAD : nil
        )
    }

    /// Convenience unsequenced overload for test doubles injecting raw 32×20 `[UInt8]?` thumbnails.
    public static func waitForMotionStabilization(
        baselineThumb: [UInt8]? = nil,
        sampleThumbnail: @Sendable () -> [UInt8]?,
        pollIntervalMs: Double = MotionStabilizationDetector.defaultPollIntervalMs,
        minFloorMs: Double = MotionStabilizationDetector.defaultMinFloorMs,
        maxWaitMs: Double = MotionStabilizationDetector.defaultMaxWaitMs,
        noDamageQuietMs: Double = MotionStabilizationDetector.defaultNoDamageQuietMs,
        motionThreshold: Double = MotionStabilizationDetector.defaultMotionThreshold,
        settleThreshold: Double = MotionStabilizationDetector.defaultSettleThreshold,
        requiredStableFrames: Int = MotionStabilizationDetector.defaultRequiredStableFrames,
        nowMs: (@Sendable () -> Double)? = nil,
        isCancelled: @Sendable () -> Bool = { Task.isCancelled },
        sleepNs: @Sendable (UInt64) async -> Bool
    ) async -> MotionStabilizationOutcome {
        await waitForMotionStabilization(
            baselineThumb: baselineThumb,
            sampleFrame: {
                guard let thumb = sampleThumbnail() else { return nil }
                return (thumbnail: thumb, sequence: nil)
            },
            pollIntervalMs: pollIntervalMs,
            minFloorMs: minFloorMs,
            maxWaitMs: maxWaitMs,
            noDamageQuietMs: noDamageQuietMs,
            motionThreshold: motionThreshold,
            settleThreshold: settleThreshold,
            requiredStableFrames: requiredStableFrames,
            nowMs: nowMs,
            isCancelled: isCancelled,
            sleepNs: sleepNs
        )
    }

    /// Observes the live persistent `SCStream` 32×20 luma ring buffer for `targetDisplayID` until
    /// local `max-block diff` stabilizes across 2 consecutive distinct frames or a full no-damage
    /// quiet window (capped at 120ms). Uses monotonic `systemUptime` for elapsed tracking.
    /// Returns `.unavailable` immediately when `SCStream` is not running, stale, or on another display.
    public func waitForMotionStabilization(
        targetDisplayID: CGDirectDisplayID? = nil,
        baselineThumb: [UInt8]? = nil,
        maxAgeSeconds: TimeInterval = 2.0,
        isCancelled: @Sendable () -> Bool = { Task.isCancelled },
        sleepNs: @Sendable (UInt64) async -> Bool
    ) async -> MotionStabilizationOutcome {
        await Self.waitForMotionStabilization(
            baselineThumb: baselineThumb,
            sampleFrame: { [weak self] in
                guard let sample = self?.latestStreamThumbnailSample(
                    for: targetDisplayID,
                    maxAgeSeconds: maxAgeSeconds
                ) else {
                    return nil
                }
                return (thumbnail: sample.thumbnail, sequence: sample.sequence)
            },
            nowMs: { ProcessInfo.processInfo.systemUptime * 1000.0 },
            isCancelled: isCancelled,
            sleepNs: sleepNs
        )
    }

    // MARK: - Persistent SCStream

    private func canReuseStreamLocked(for displayID: CGDirectDisplayID) -> Bool {
        Self.shouldReuseStream(
            hasStream: stream != nil,
            streamDisplayID: streamDisplayID,
            targetDisplayID: displayID,
            streamExcludedSelf: streamFilterIsCurrent
        )
    }

    /// Warm-up and hot captures enable sampling. Forced screenshots only refresh existing demand.
    /// Join an in-flight start instead of launching competing stop/start pairs.
    @discardableResult
    func requestStream(for displayID: CGDirectDisplayID, onlyIfEnabled: Bool = false) -> Task<Void, Never>? {
        lock.withLock {
            guard !onlyIfEnabled || desiredStreamDisplayID != nil else { return nil }
            desiredStreamDisplayID = displayID
            if let streamStartTask { return streamStartTask }
            guard !canReuseStreamLocked(for: displayID) else { return nil }
            streamEpoch &+= 1
            let epoch = streamEpoch
            let task = Task { await self.runStreamStart(epoch: epoch) }
            streamStartTask = task
            return task
        }
    }

    private func runStreamStart(epoch: UInt64) async {
        while true {
            // Deciding to exit and retiring this worker must be atomic with requestStream.
            let target = lock.withLock { () -> CGDirectDisplayID? in
                guard streamEpoch == epoch, let id = desiredStreamDisplayID else { return nil }
                if canReuseStreamLocked(for: id) {
                    streamStartTask = nil
                    return nil
                }
                return id
            }
            guard let target else { return }
            let startingSnapshot = overlays.snapshot
            let candidate: StartedStream
            do {
                if let streamStarter {
                    candidate = try await streamStarter(target)
                } else {
                    candidate = try await startStream(for: target)
                }
            } catch {
                // If this start failed after a newer request, service that target now.
                // Do not restart an exhausted filter scan; the next capture can retry.
                let retry = lock.withLock {
                    guard streamEpoch == epoch else { return false }
                    if desiredStreamDisplayID != target ||
                        (startingSnapshot !== overlays.snapshot && !(error is DisplayContentFilterCacheError)) {
                        return true
                    }
                    streamStartTask = nil
                    return false
                }
                if retry { continue }
                return
            }

            // Keep the old stream until its replacement is ready. A superseded start owns
            // only its candidate, never the stream installed by a later epoch.
            let retired: DisplayCaptureStream? = lock.withLock {
                guard streamEpoch == epoch, desiredStreamDisplayID == target,
                      candidate.overlays === overlays.snapshot else { return candidate.source }
                let old = detachStreamLocked()
                stream = candidate.source
                streamDisplayID = target
                streamPixelWidth = candidate.pixelWidth
                streamOverlays = candidate.overlays
                streamConfigSpec = candidate.configSpec
                thumbnailBuffer.start(displayID: target, excludedSelf: true, at: CFAbsoluteTimeGetCurrent())
                let effectiveDesired = max(Self.defaultStreamFrameRate, desiredFrameRate)
                if candidate.source is SCStream, candidate.configSpec != nil,
                   candidate.initialFrameRate != effectiveDesired {
                    frameRateUpdateEpoch &+= 1
                    let updateEpoch = frameRateUpdateEpoch
                    let previousTask = frameRateUpdateTask
                    frameRateUpdateTask = Task { [weak self] in
                        await previousTask?.value
                        guard let self else { return }
                        let pending: (SCStream, SCStreamConfiguration)? = self.lock.withLock {
                            guard self.frameRateUpdateEpoch == updateEpoch,
                                  let scStream = self.stream as? SCStream,
                                  let spec = self.streamConfigSpec else {
                                return nil
                            }
                            return (scStream, spec.makeSCStreamConfiguration(fps: self.desiredFrameRate))
                        }
                        if let (scStream, cfg) = pending {
                            try? await scStream.updateConfiguration(cfg)
                        }
                    }
                }
                return old
            }
            await retired?.stopSampling()
            // Check the live registry again even if no screenshot arrived during startCapture().
        }
    }

    private func startStream(for displayID: CGDirectDisplayID) async throws -> StartedStream {
        let (resolved, _) = try await resolveContentFilter(for: displayID)
        try Task.checkCancellation()
        let backingScale = Self.backingScaleFactor(for: displayID)
        let pixelSize = Self.computeCapturePixelSize(
            logicalWidth: resolved.logicalWidth,
            logicalHeight: resolved.logicalHeight,
            backingScale: backingScale,
            targetMaxWidth: maxSendWidth
        )
        let targetFPS = max(Self.defaultStreamFrameRate, lock.withLock { self.desiredFrameRate })
        let spec = StreamConfigSpec(
            width: pixelSize.width,
            height: pixelSize.height,
            queueDepth: 2,
            showsCursor: false,
            pixelFormat: kCVPixelFormatType_32BGRA
        )
        let cfg = spec.makeSCStreamConfiguration(fps: targetFPS)

        let newStream = SCStream(filter: resolved.filter, configuration: cfg, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: streamQueue)
        try await newStream.startCapture()
        return StartedStream(
            source: newStream,
            pixelWidth: pixelSize.width,
            overlays: resolved.overlays,
            configSpec: spec,
            initialFrameRate: targetFPS
        )
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        let now = CFAbsoluteTimeGetCurrent()
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            // Damage-driven SCStream delivers `.idle` sample buffers with nil imageBuffer while the
            // screen is static (e.g. during 2-3s LLM TTFT). Refresh liveness so cached static frames stay valid.
            lock.withLock {
                guard self.stream === stream else { return }
                thumbnailBuffer.recordIdleHeartbeat(at: now)
            }
            return
        }
        ingestLivePixelBuffer(
            pb,
            fromStream: stream,
            at: now,
            nowMonotonic: ProcessInfo.processInfo.systemUptime
        )
    }

    /// Processes an incoming `CVPixelBuffer` from `SCStream` (or a synthetic test frame),
    /// throttling downstream `makeLumaThumbnail` / `thumbnailBuffer.recordFrame` strictly to `<= 15fps`
    /// while the stream is boosted (e.g. 30fps face tracking), and forwarding full-rate frames with
    /// their monotonic timestamp (`nowMonotonic`) to `liveFrameListener`.
    internal func ingestLivePixelBuffer(
        _ pb: CVPixelBuffer,
        fromStream sourceStream: DisplayCaptureStream? = nil,
        at now: CFAbsoluteTime,
        nowMonotonic: TimeInterval,
        thumbnailExtractor: ((CVPixelBuffer) -> [UInt8]?)? = nil
    ) {
        let (shouldAccept, shouldExtractThumb, dispID, listener): (
            Bool,
            Bool,
            CGDirectDisplayID,
            (@Sendable (CVPixelBuffer, CGDirectDisplayID, TimeInterval) -> Void)?
        ) = lock.withLock {
            if let sourceStream, self.stream !== sourceStream {
                return (false, false, 0, nil)
            }
            let minInterval = self.desiredFrameRate > Self.defaultStreamFrameRate
                ? Self.boostedThumbnailMinInterval
                : 0.0
            let allowThumb = self.thumbnailBuffer.shouldRecordFrame(at: now, minInterval: minInterval)
            return (true, allowThumb, self.streamDisplayID, self.liveFrameListener)
        }
        guard shouldAccept else { return }

        let thumb: [UInt8]? = shouldExtractThumb
            ? (thumbnailExtractor?(pb) ?? makeLumaThumbnail(from: pb, w: Self.lumaThumbnailWidth, h: Self.lumaThumbnailHeight))
            : nil

        let isCurrentStream: Bool = lock.withLock {
            if let sourceStream, self.stream !== sourceStream { return false }
            latestPixelBuffer = pb
            latestTimestamp = now
            latestTimestampMonotonic = nowMonotonic
            if let thumb {
                _ = thumbnailBuffer.recordFrame(thumbnail: thumb, at: now)
            } else {
                thumbnailBuffer.recordIdleHeartbeat(at: now)
            }
            return true
        }
        guard isCurrentStream else { return }

        listener?(pb, dispID, nowMonotonic)
    }

    internal var currentThumbnailSequenceForTesting: UInt64 {
        lock.withLock { thumbnailBuffer.sequence }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        let handler: (@Sendable (Int) -> Void)? = lock.withLock {
            guard self.stream === stream else { return nil }
            _ = detachStreamLocked()
            return permissionDeniedHandler
        }
        let nsError = error as NSError
        if nsError.code == -3801 || nsError.code == SCStreamError.userDeclined.rawValue {
            handler?(nsError.code)
        }
    }

    // MARK: - Image processing

    /// Fast CPU extraction of a 32×20 grayscale luma thumbnail directly from a 32BGRA `CVPixelBuffer`
    /// using 4-tap cell averaging (zero GPU `CIContext` / `CGImage` allocation on every SCStream tick).
    private func makeLumaThumbnail(from pixelBuffer: CVPixelBuffer, w: Int, h: Int) -> [UInt8]? {
        guard w > 0, h > 0 else { return nil }
        if CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA {
            let srcW = CVPixelBufferGetWidth(pixelBuffer)
            let srcH = CVPixelBufferGetHeight(pixelBuffer)
            guard srcW > 0, srcH > 0 else { return nil }
            let lockResult = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
            if lockResult == kCVReturnSuccess {
                defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
                let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
                if bytesPerRow >= srcW * 4, let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                    let buf = base.assumingMemoryBound(to: UInt8.self)
                    var out = [UInt8](repeating: 0, count: w * h)
                    for ty in 0..<h {
                        let y0 = min(srcH - 1, (ty * 4 + 1) * srcH / (h * 4))
                        let y1 = min(srcH - 1, (ty * 4 + 3) * srcH / (h * 4))
                        let row0 = y0 * bytesPerRow
                        let row1 = y1 * bytesPerRow
                        let outRow = ty * w
                        for tx in 0..<w {
                            let x0 = min(srcW - 1, (tx * 4 + 1) * srcW / (w * 4)) * 4
                            let x1 = min(srcW - 1, (tx * 4 + 3) * srcW / (w * 4)) * 4
                            let p00 = row0 + x0
                            let p01 = row0 + x1
                            let p10 = row1 + x0
                            let p11 = row1 + x1
                            let l00 = (29 * Int(buf[p00]) + 150 * Int(buf[p00 + 1]) + 77 * Int(buf[p00 + 2])) >> 8
                            let l01 = (29 * Int(buf[p01]) + 150 * Int(buf[p01 + 1]) + 77 * Int(buf[p01 + 2])) >> 8
                            let l10 = (29 * Int(buf[p10]) + 150 * Int(buf[p10 + 1]) + 77 * Int(buf[p10 + 2])) >> 8
                            let l11 = (29 * Int(buf[p11]) + 150 * Int(buf[p11 + 1]) + 77 * Int(buf[p11 + 2])) >> 8
                            out[outRow + tx] = UInt8((l00 + l01 + l10 + l11) >> 2)
                        }
                    }
                    return out
                }
            }
        }
        guard let cg = makeCGImage(from: pixelBuffer) else { return nil }
        return makeLumaThumbnail(cg, w: w, h: h)
    }

    private func makeCGImage(from pixelBuffer: CVPixelBuffer) -> CGImage? {
        let ci = CIImage(cvPixelBuffer: pixelBuffer)
        return ciContext.createCGImage(ci, from: ci.extent)
    }

    internal func buildCapturedFrame(
        rawImage: CGImage,
        displayID: CGDirectDisplayID,
        bounds: CGRect,
        backingScale: Double = 1.0,
        maxWidth: Int,
        jpegQuality: CGFloat? = nil,
        encodeJPEG: Bool = true,
        captureWindowContext: Bool = true,
        capturedAtMonotonic: CFAbsoluteTime = ProcessInfo.processInfo.systemUptime
    ) throws -> CapturedFrame {
        let finalImg: CGImage
        if rawImage.width > maxWidth {
            let newH = max(1, Int(round(Double(rawImage.height) * Double(maxWidth) / Double(rawImage.width))))
            finalImg = resizeCGImage(rawImage, width: maxWidth, height: newH) ?? rawImage
        } else {
            finalImg = rawImage
        }

        let jpeg: Data = encodeJPEG
            ? try self.encodeJPEG(finalImg, quality: jpegQuality ?? self.jpegQuality)
            : Data()
        let thumb = makeLumaThumbnail(finalImg, w: 32, h: 20)
        let geo = DisplayGeometry(
            displayID: displayID,
            originX: bounds.origin.x,
            originY: bounds.origin.y,
            screenWidth: bounds.size.width,
            screenHeight: bounds.size.height,
            imageWidth: finalImg.width,
            imageHeight: finalImg.height,
            backingScaleFactor: backingScale
        )
        let winSnap = captureWindowContext ? ActionGate.captureActiveWindowSnapshot() : nil
        return CapturedFrame(
            cgImage: finalImg,
            jpegData: jpeg,
            geometry: geo,
            thumbnail: thumb,
            capturedAt: CFAbsoluteTimeGetCurrent(),
            capturedAtMonotonic: capturedAtMonotonic,
            frameGeneration: captureWindowContext ? ActionGate.shared.currentGeneration : 0,
            activeWindowID: winSnap?.windowID,
            activeAppPID: winSnap?.pid,
            windowFrame: winSnap?.frame
        )
    }

    private func resizeCGImage(_ img: CGImage, width: Int, height: Int) -> CGImage? {
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    internal func encodeJPEG(_ img: CGImage, quality: CGFloat) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw NSError(domain: "CopilotSkydive.Capture", code: -2, userInfo: [NSLocalizedDescriptionKey: "JPEG encoder init failed"])
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, img, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "CopilotSkydive.Capture", code: -3, userInfo: [NSLocalizedDescriptionKey: "JPEG finalize failed"])
        }
        return data as Data
    }

    private func makeLumaThumbnail(_ img: CGImage, w: Int, h: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: w * h)
        guard let cs = CGColorSpace(name: CGColorSpace.linearGray) else { return bytes }
        bytes.withUnsafeMutableBytes { ptr in
            if let ctx = CGContext(
                data: ptr.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) {
                ctx.interpolationQuality = .low
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        return bytes
    }
}
