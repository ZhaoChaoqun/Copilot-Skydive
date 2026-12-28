import Combine
import CoreGraphics
import CoreVideo
import Foundation
import Vision

/// Dedicated lightweight leaf observable for 30Hz live face-tracking screen-point offsets
/// (`anchorID -> CGSize`), isolating 30fps SwiftUI `.offset` updates from top-level `AppState`
/// so unrelated panels (`Composer`, `NarrationCapsule`, `MenuBar`, etc.) never receive
/// 30Hz `AppState.objectWillChange` fanout.
@MainActor
public final class FaceTrackingOffsetModel: ObservableObject {
    public private(set) var offsets: [String: CGSize] = [:]
    public private(set) var publishCount: UInt64 = 0

    public init() {}

    public func offset(for anchorID: String) -> CGSize {
        offsets[anchorID] ?? .zero
    }

    @discardableResult
    public func setOffsets(_ next: [String: CGSize]) -> Bool {
        guard next != offsets else { return false }
        objectWillChange.send()
        offsets = next
        publishCount &+= 1
        return true
    }

    public func clear() {
        _ = setOffsets([:])
    }
}

/// Normalized face observation derived from an Apple Vision `VNFaceObservation` (`bottom-left` origin)
/// converted into top-left normalized display coordinates `[0, 1] x [0, 1]`.
public struct DetectedFaceObservation: Equatable, Sendable {
    /// Raw Apple Vision normalized bounding box (`bottom-left` origin).
    public let visionBoundingBox: CGRect
    /// Face center in top-left normalized coordinates `[0, 1] x [0, 1]`.
    public let center: CGPoint
    /// Head-top anchor above the face in top-left normalized coordinates `[0, 1] x [0, 1]`.
    public let headTop: CGPoint
    /// Positive normalized bounding-box area (`width * height`).
    public let area: Double

    public init(visionBoundingBox box: CGRect) {
        self.visionBoundingBox = box
        let cx = min(FaceAnchorMatcher.maxNormX, max(FaceAnchorMatcher.minNormX, Double(box.midX)))
        let cy = min(FaceAnchorMatcher.maxNormX, max(FaceAnchorMatcher.minNormY, 1.0 - Double(box.midY)))
        let rawHeadY = 1.0 - Double(box.maxY) - max(0.035, Double(box.height) * 0.18)
        let headY = min(FaceAnchorMatcher.maxNormY, max(FaceAnchorMatcher.minNormY, rawHeadY))
        self.center = CGPoint(x: cx, y: cy)
        self.headTop = CGPoint(x: cx, y: headY)
        self.area = max(1e-5, Double(max(0, box.width) * max(0, box.height)))
    }
}

/// Canonical description of one visible desktop overlay item opted into `track=face`.
public struct FaceTrackedAnchorDescriptor: Equatable, Sendable {
    public enum TargetKind: Equatable, Hashable, Sendable {
        case inkText(UUID)
        case drawingLabel(String)
        case drawingShape(String)
        case inkStroke(String)
    }

    /// Composite unique identity key preventing cross-display or cross-kind `anchorID` collisions.
    public struct AnchorKey: Equatable, Hashable, Sendable {
        public let displayID: CGDirectDisplayID
        public let ownerPID: pid_t?
        public let kind: TargetKind
        public let anchorID: String

        public init(
            displayID: CGDirectDisplayID,
            ownerPID: pid_t?,
            kind: TargetKind,
            anchorID: String
        ) {
            self.displayID = displayID
            self.ownerPID = (ownerPID ?? 0) > 0 ? ownerPID : nil
            self.kind = kind
            self.anchorID = anchorID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
    }

    public let anchorID: String
    public let displayID: CGDirectDisplayID
    public let ownerPID: pid_t?
    /// Canonical base anchor in normalized `[0, 1]` top-left coordinates on `displayID`.
    public let baseNormPoint: CGPoint
    /// Optional normalized `[0, 1] x [0, 1]` bounding rect on `displayID` (for vector/ink shapes)
    /// so published SwiftUI offsets clamp cleanly inside display bounds without offscreen clipping.
    public let normBounds: CGRect?
    public let kind: TargetKind

    public var anchorKey: AnchorKey {
        AnchorKey(displayID: displayID, ownerPID: ownerPID, kind: kind, anchorID: anchorID)
    }

    public init(
        anchorID: String,
        displayID: CGDirectDisplayID,
        ownerPID: pid_t? = nil,
        baseNormPoint: CGPoint,
        normBounds: CGRect? = nil,
        kind: TargetKind
    ) {
        self.anchorID = anchorID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.displayID = displayID
        self.ownerPID = (ownerPID ?? 0) > 0 ? ownerPID : nil
        self.baseNormPoint = CGPoint(
            x: min(FaceAnchorMatcher.maxNormX, max(FaceAnchorMatcher.minNormX, Double(baseNormPoint.x))),
            y: min(FaceAnchorMatcher.maxNormY, max(FaceAnchorMatcher.minNormY, Double(baseNormPoint.y)))
        )
        if let rect = normBounds,
           rect.origin.x.isFinite, rect.origin.y.isFinite,
           rect.width.isFinite, rect.height.isFinite,
           rect.width >= 0, rect.height >= 0 {
            self.normBounds = rect
        } else {
            self.normBounds = nil
        }
        self.kind = kind
    }
}

/// Per-anchor stateful filter for multi-face tracking with velocity prediction,
/// EMA smoothing, deadband hysteresis, and occlusion hold.
public struct FaceAnchorTrackState: Equatable, Sendable {
    public let anchorID: String
    public var displayID: CGDirectDisplayID
    public var ownerPID: pid_t?
    public var baseNormPoint: CGPoint
    public var normBounds: CGRect?
    public var kind: FaceTrackedAnchorDescriptor.TargetKind
    public var lockedFaceCenter: CGPoint?
    public var lockedFaceArea: Double?
    /// `true` once this anchor has bound its head-relative `anchorOffsetFromFace` at least once,
    /// preserved across extended-occlusion lock releases so returning faces smoothly reacquire.
    public var hasLockedOnce: Bool
    /// First-order normalized velocity `(dx/dt, dy/dt)` in normalized screen units per second.
    public var velocity: CGVector
    /// Preserved normalized offset `(base - lockedFaceCenter)` captured on initial lock so both
    /// above-head name pills and head-anchored drawings keep their exact placement relative to the face.
    public var anchorOffsetFromFace: CGVector
    /// Internal EMA-smoothed screen-point offset relative to `baseNormPoint`.
    public var smoothedOffset: CGSize
    /// Deadband-filtered screen-point offset published to SwiftUI `.offset`.
    public var publishedOffset: CGSize
    /// Normalized counterpart of `publishedOffset` so unlocked reacquisition matches from current visible position.
    public var publishedNormOffset: CGVector
    public var lastMatchedAt: TimeInterval?
    public var lastUpdatedAt: TimeInterval?
    public var unfoundSince: TimeInterval?

    public var anchorKey: FaceTrackedAnchorDescriptor.AnchorKey {
        FaceTrackedAnchorDescriptor.AnchorKey(
            displayID: displayID,
            ownerPID: ownerPID,
            kind: kind,
            anchorID: anchorID
        )
    }

    public init(descriptor: FaceTrackedAnchorDescriptor) {
        self.anchorID = descriptor.anchorID
        self.displayID = descriptor.displayID
        self.ownerPID = descriptor.ownerPID
        self.baseNormPoint = descriptor.baseNormPoint
        self.normBounds = descriptor.normBounds
        self.kind = descriptor.kind
        self.lockedFaceCenter = nil
        self.lockedFaceArea = nil
        self.hasLockedOnce = false
        self.velocity = .zero
        self.anchorOffsetFromFace = .zero
        self.smoothedOffset = .zero
        self.publishedOffset = .zero
        self.publishedNormOffset = .zero
        self.lastMatchedAt = nil
        self.lastUpdatedAt = nil
        self.unfoundSince = nil
    }
}

/// Pure, deterministic optimal multi-face assignment, velocity prediction, EMA smoothing (`alpha = 0.38`),
/// `1.5pt` deadband, brief-occlusion hold (`< 1.5s`), extended-occlusion lock release (`>= 2.5s`),
/// and `4fps` unfound probe backoff (`>= 3.0s`).
public enum FaceAnchorMatcher {
    public static let minNormX: Double = 0.02
    public static let maxNormX: Double = 0.98
    public static let minNormY: Double = 0.02
    public static let maxNormY: Double = 0.96
    public static let areaLogWeight: Double = 0.35
    public static let matchGate: Double = 0.22
    public static let initialLockGate: Double = 0.42
    public static let smoothingAlpha: Double = 0.38
    public static let velocitySmoothingAlpha: Double = 0.55
    public static let maxVelocityNormPerSec: Double = 4.0
    public static let deadbandPoints: CGFloat = 1.5
    public static let occlusionHoldSeconds: TimeInterval = 1.5
    /// Releases stale face lock after extended absence so a returning face at a shifted position
    /// can reacquire cleanly through `initialLockGate` (`0.42`).
    public static let lockReleaseOcclusionSeconds: TimeInterval = 2.5
    public static let probeBackoffSeconds: TimeInterval = 3.0
    public static let probeFrameRate: Double = 4.0
    public static let probeMinIntervalSeconds: TimeInterval = 1.0 / probeFrameRate
    public static let exactAssignmentLimit: Int = 6
    public static let maxPredictionHorizonSeconds: TimeInterval = 0.25

    /// Converts an Apple Vision bottom-left normalized face bounding box into top-left normalized coordinates.
    public static func observation(fromVisionBoundingBox box: CGRect) -> DetectedFaceObservation {
        DetectedFaceObservation(visionBoundingBox: box)
    }

    /// Computes predicted normalized face center using bounded first-order velocity prediction.
    public static func predictedFaceCenter(
        for state: FaceAnchorTrackState,
        at now: TimeInterval
    ) -> CGPoint? {
        guard let prev = state.lockedFaceCenter else { return nil }
        let rawDt = state.lastMatchedAt.map { now - $0 } ?? 0.0
        let dt = min(maxPredictionHorizonSeconds, max(0.0, rawDt))
        return CGPoint(
            x: min(0.99, max(0.01, prev.x + state.velocity.dx * dt)),
            y: min(0.99, max(0.01, prev.y + state.velocity.dy * dt))
        )
    }

    /// Computes assignment cost between a tracked anchor and a detected face, returning `nil` if gated out.
    /// Locked anchors use `dist(predCenter, faceCenter) + 0.35 * |log(area / prevArea)|` with gate `0.22`.
    /// Unlocked anchors match on initial lock against the nearest head-top or face center within `initialLockGate`.
    public static func assignmentCost(
        anchor: FaceAnchorTrackState,
        face: DetectedFaceObservation,
        at now: TimeInterval
    ) -> Double? {
        if let predCenter = predictedFaceCenter(for: anchor, at: now),
           let prevArea = anchor.lockedFaceArea {
            let dist = hypot(Double(face.center.x - predCenter.x), Double(face.center.y - predCenter.y))
            let areaTerm = areaLogWeight * abs(log(max(1e-5, face.area) / max(1e-5, prevArea)))
            let cost = dist + areaTerm
            return cost <= matchGate ? cost : nil
        }

        let visibleAnchorX = min(maxNormX, max(minNormX, Double(anchor.baseNormPoint.x + anchor.publishedNormOffset.dx)))
        let visibleAnchorY = min(maxNormY, max(minNormY, Double(anchor.baseNormPoint.y + anchor.publishedNormOffset.dy)))
        let distToHead = hypot(Double(face.headTop.x) - visibleAnchorX, Double(face.headTop.y) - visibleAnchorY)
        let distToCenter = hypot(Double(face.center.x) - visibleAnchorX, Double(face.center.y) - visibleAnchorY)
        let dist = min(distToHead, distToCenter)
        return dist <= initialLockGate ? dist : nil
    }

    /// Exact minimum-total-cost injective assignment for `N <= 6` anchors (maximizing matched count,
    /// then minimizing total cost), with sorted greedy fallback for `N > 6`.
    public static func optimalAssign(
        anchors: [FaceAnchorTrackState],
        faces: [DetectedFaceObservation],
        at now: TimeInterval
    ) -> [Int: Int] {
        let n = anchors.count
        let m = faces.count
        guard n > 0, m > 0 else { return [:] }

        var candidatesByAnchor: [[(faceIndex: Int, cost: Double)]] = Array(repeating: [], count: n)
        for a in 0..<n {
            var list: [(faceIndex: Int, cost: Double)] = []
            list.reserveCapacity(m)
            for f in 0..<m {
                if let cost = assignmentCost(anchor: anchors[a], face: faces[f], at: now) {
                    list.append((f, cost))
                }
            }
            list.sort { $0.cost < $1.cost }
            if n <= exactAssignmentLimit && list.count > 8 {
                list = Array(list.prefix(8))
            }
            candidatesByAnchor[a] = list
        }

        if n <= exactAssignmentLimit {
            var bestMatchCount = -1
            var bestTotalCost = Double.greatestFiniteMagnitude
            var bestAssignment: [Int?] = Array(repeating: nil, count: n)
            var currentAssignment: [Int?] = Array(repeating: nil, count: n)
            var usedFace = Array(repeating: false, count: m)

            func backtrack(_ idx: Int, matchedCount: Int, totalCost: Double) {
                let remaining = n - idx
                if matchedCount + remaining < bestMatchCount {
                    return
                }
                if matchedCount + remaining == bestMatchCount && totalCost >= bestTotalCost {
                    return
                }
                if idx == n {
                    if matchedCount > bestMatchCount
                        || (matchedCount == bestMatchCount && totalCost < bestTotalCost - 1e-12) {
                        bestMatchCount = matchedCount
                        bestTotalCost = totalCost
                        bestAssignment = currentAssignment
                    }
                    return
                }

                // Try matching anchor `idx` to each valid unused face first (tighter lower bounds early).
                for candidate in candidatesByAnchor[idx] where !usedFace[candidate.faceIndex] {
                    usedFace[candidate.faceIndex] = true
                    currentAssignment[idx] = candidate.faceIndex
                    backtrack(idx + 1, matchedCount: matchedCount + 1, totalCost: totalCost + candidate.cost)
                    currentAssignment[idx] = nil
                    usedFace[candidate.faceIndex] = false
                }
                // Also allow leaving anchor `idx` unmatched so another anchor isn't forced into a worse permutation.
                backtrack(idx + 1, matchedCount: matchedCount, totalCost: totalCost)
            }

            backtrack(0, matchedCount: 0, totalCost: 0.0)

            var result: [Int: Int] = [:]
            result.reserveCapacity(max(0, bestMatchCount))
            for (a, f) in bestAssignment.enumerated() {
                if let f { result[a] = f }
            }
            return result
        }

        // Greedy fallback for N > 6.
        var flat: [(anchorIndex: Int, faceIndex: Int, cost: Double)] = []
        for a in 0..<n {
            for c in candidatesByAnchor[a] {
                flat.append((a, c.faceIndex, c.cost))
            }
        }
        flat.sort { $0.cost < $1.cost }
        var matchedAnchors = Set<Int>()
        var matchedFaces = Set<Int>()
        var result: [Int: Int] = [:]
        for item in flat {
            guard !matchedAnchors.contains(item.anchorIndex), !matchedFaces.contains(item.faceIndex) else {
                continue
            }
            matchedAnchors.insert(item.anchorIndex)
            matchedFaces.insert(item.faceIndex)
            result[item.anchorIndex] = item.faceIndex
        }
        return result
    }

    /// Advances tracking states strictly for anchors belonging to `streamDisplayID`, returning
    /// the updated screen-point offsets dictionary (`anchorID -> CGSize`) across all anchors.
    /// Anchors belonging to other displays are never touched.
    @discardableResult
    public static func step(
        states: inout [FaceAnchorTrackState],
        faces: [DetectedFaceObservation],
        streamDisplayID: CGDirectDisplayID,
        geometry: DisplayGeometry,
        at now: TimeInterval
    ) -> [String: CGSize] {
        guard geometry.screenWidth > 0, geometry.screenHeight > 0 else {
            return Dictionary(uniqueKeysWithValues: states.map { ($0.anchorID, $0.publishedOffset) })
        }

        // Strictly isolate to anchors whose displayID matches `streamDisplayID`.
        let eligibleIndices: [Int] = states.indices.filter { idx in
            let anchorDisplay = states[idx].displayID
            if streamDisplayID != 0 && anchorDisplay != 0 {
                return anchorDisplay == streamDisplayID
            }
            return true
        }
        let eligibleStates = eligibleIndices.map { states[$0] }
        let assignments = optimalAssign(anchors: eligibleStates, faces: faces, at: now)

        for (localIdx, stateIdx) in eligibleIndices.enumerated() {
            var st = states[stateIdx]
            if let faceIdx = assignments[localIdx] {
                let face = faces[faceIdx]
                if let prevCenter = st.lockedFaceCenter {
                    let dt = st.lastMatchedAt.map { now - $0 } ?? 0.0
                    if dt >= 0.004 && dt <= 0.5 {
                        let rawVx = (face.center.x - prevCenter.x) / dt
                        let rawVy = (face.center.y - prevCenter.y) / dt
                        let clampedVx = min(maxVelocityNormPerSec, max(-maxVelocityNormPerSec, Double(rawVx)))
                        let clampedVy = min(maxVelocityNormPerSec, max(-maxVelocityNormPerSec, Double(rawVy)))
                        st.velocity = CGVector(
                            dx: st.velocity.dx + velocitySmoothingAlpha * (clampedVx - Double(st.velocity.dx)),
                            dy: st.velocity.dy + velocitySmoothingAlpha * (clampedVy - Double(st.velocity.dy))
                        )
                    } else {
                        st.velocity = .zero
                    }

                    st.lockedFaceCenter = face.center
                    st.lockedFaceArea = face.area
                    st.lastMatchedAt = now
                    st.lastUpdatedAt = now
                    st.unfoundSince = nil

                    applyFaceTrackingTranslation(
                        state: &st,
                        faceCenter: face.center,
                        geometry: geometry
                    )
                } else if st.hasLockedOnce {
                    // Reacquired after extended-occlusion lock release: keep prior head-relative offset
                    // and smoothly EMA-glide onto the returning face's new position.
                    st.lockedFaceCenter = face.center
                    st.lockedFaceArea = face.area
                    st.velocity = .zero
                    st.lastMatchedAt = now
                    st.lastUpdatedAt = now
                    st.unfoundSince = nil

                    applyFaceTrackingTranslation(
                        state: &st,
                        faceCenter: face.center,
                        geometry: geometry
                    )
                } else {
                    // Initial lock: bind relative offset from face center to current placement (zero snap jump).
                    st.anchorOffsetFromFace = CGVector(
                        dx: st.baseNormPoint.x - face.center.x,
                        dy: st.baseNormPoint.y - face.center.y
                    )
                    st.hasLockedOnce = true
                    st.lockedFaceCenter = face.center
                    st.lockedFaceArea = face.area
                    st.velocity = .zero
                    st.lastMatchedAt = now
                    st.lastUpdatedAt = now
                    st.unfoundSince = nil
                }
            } else {
                // Brief occlusion (< 1.5s): hold last published offset cleanly and damp velocity.
                // Extended occlusion (>= 2.5s): release stale lock while still holding visual position
                // so a returning face at a shifted position can reacquire via `initialLockGate` (0.42).
                let unfoundStart = st.unfoundSince ?? now
                st.unfoundSince = unfoundStart
                let unfoundElapsed = max(0.0, now - unfoundStart)
                if unfoundElapsed >= lockReleaseOcclusionSeconds {
                    st.lockedFaceCenter = nil
                    st.lockedFaceArea = nil
                    st.velocity = .zero
                } else if unfoundElapsed >= occlusionHoldSeconds {
                    st.velocity = .zero
                } else {
                    st.velocity = CGVector(dx: st.velocity.dx * 0.5, dy: st.velocity.dy * 0.5)
                }
                st.lastUpdatedAt = now
            }
            states[stateIdx] = st
        }

        return buildPublishedOffsets(from: states, preferredDisplayID: streamDisplayID)
    }

    private static func applyFaceTrackingTranslation(
        state st: inout FaceAnchorTrackState,
        faceCenter: CGPoint,
        geometry: DisplayGeometry
    ) {
        let rawTargetNormX = Double(faceCenter.x + st.anchorOffsetFromFace.dx)
        let rawTargetNormY = Double(faceCenter.y + st.anchorOffsetFromFace.dy)
        let targetNormX = min(maxNormX, max(minNormX, rawTargetNormX))
        let targetNormY = min(maxNormY, max(minNormY, rawTargetNormY))

        var rawDx = (targetNormX - Double(st.baseNormPoint.x)) * geometry.screenWidth
        var rawDy = (targetNormY - Double(st.baseNormPoint.y)) * geometry.screenHeight

        // Clamp shape translations inside `[0, screenWidth] x [0, screenHeight]` so right-/edge-flush
        // boxes never render offscreen or accumulate unclamped residual offset against canonical clamping.
        if let normBounds = st.normBounds {
            let minDx = -Double(normBounds.minX) * geometry.screenWidth
            let maxDx = max(0.0, Double(1.0 - normBounds.maxX) * geometry.screenWidth)
            let minDy = -Double(normBounds.minY) * geometry.screenHeight
            let maxDy = max(0.0, Double(1.0 - normBounds.maxY) * geometry.screenHeight)
            rawDx = min(max(minDx, rawDx), maxDx)
            rawDy = min(max(minDy, rawDy), maxDy)
        }

        let nextSmoothedX = Double(st.smoothedOffset.width) + smoothingAlpha * (rawDx - Double(st.smoothedOffset.width))
        let nextSmoothedY = Double(st.smoothedOffset.height) + smoothingAlpha * (rawDy - Double(st.smoothedOffset.height))
        st.smoothedOffset = CGSize(width: nextSmoothedX, height: nextSmoothedY)

        let deltaFromPublished = hypot(
            st.smoothedOffset.width - st.publishedOffset.width,
            st.smoothedOffset.height - st.publishedOffset.height
        )
        if deltaFromPublished >= deadbandPoints {
            st.publishedOffset = st.smoothedOffset
            st.publishedNormOffset = CGVector(
                dx: Double(st.publishedOffset.width) / max(1.0, geometry.screenWidth),
                dy: Double(st.publishedOffset.height) / max(1.0, geometry.screenHeight)
            )
        }
    }

    /// Safely aggregates published offsets without crashing when multiple displays share an `anchorID`,
    /// preferring `preferredDisplayID` when provided.
    public static func buildPublishedOffsets(
        from states: [FaceAnchorTrackState],
        preferredDisplayID: CGDirectDisplayID = 0
    ) -> [String: CGSize] {
        var out: [String: CGSize] = [:]
        out.reserveCapacity(states.count)
        for st in states {
            if out[st.anchorID] == nil || (preferredDisplayID != 0 && st.displayID == preferredDisplayID) {
                out[st.anchorID] = st.publishedOffset
            }
        }
        return out
    }

    /// Returns `true` when every anchor on `displayID` has been unfound for at least `probeBackoffSeconds` (`3.0s`),
    /// signaling `FaceAnchorTracker` to throttle Vision inference down to `4fps`.
    public static func shouldUseProbeBackoff(
        states: [FaceAnchorTrackState],
        displayID: CGDirectDisplayID,
        at now: TimeInterval
    ) -> Bool {
        let relevant = states.filter { st in
            if displayID != 0 && st.displayID != 0 {
                return st.displayID == displayID
            }
            return true
        }
        guard !relevant.isEmpty else { return false }
        return relevant.allSatisfy { st in
            guard let since = st.unfoundSince else { return false }
            return (now - since) >= probeBackoffSeconds
        }
    }
}

/// Opt-in 30fps Apple Vision face tracker reusing `ScreenCaptureManager`'s existing `SCStream`.
/// Guarantees strict 0-FPS / 0-CPU dormancy when no visible `track=face` anchors exist (or host app hidden / stopped),
/// single-flight drop-stale-frame inference, multi-display coordinate isolation, `4fps` unfound probe backoff,
/// and injectable Vision detector closure for 100% deterministic CI unit tests.
public final class FaceAnchorTracker: @unchecked Sendable {
    public typealias FaceDetector = @Sendable (CVPixelBuffer) -> [DetectedFaceObservation]
    public typealias StreamControl = @Sendable (
        _ enabled: Bool,
        _ fps: Int,
        _ targetDisplayID: CGDirectDisplayID?,
        _ onFrame: (@Sendable (CVPixelBuffer, CGDirectDisplayID, CFAbsoluteTime) -> Void)?
    ) -> Void

    public static let activeFrameRate: Int = 30
    public static let canonicalSyncIntervalSeconds: TimeInterval = 0.5

    private let visionQueue = DispatchQueue(label: "com.copilot.skydive.vision.face-anchor-tracker", qos: .userInteractive)
    private let lock = NSLock()
    private let faceDetector: FaceDetector
    private let streamControl: StreamControl
    private let nowProvider: @Sendable () -> TimeInterval

    private struct InFlightVisionToken: Equatable, Sendable {
        let id: UUID
        let epoch: UInt64
    }

    private var isActive = false
    private var activeTargetDisplayID: CGDirectDisplayID = 0
    private var trackingEpoch: UInt64 = 0
    private var activeVisionToken: InFlightVisionToken? = nil
    /// Tracks whether a Vision detector closure is physically executing or queued on `visionQueue`,
    /// kept strictly separate from logical `activeVisionToken` so rapid stop/restart/reconcile
    /// never stacks stale Vision runs on `visionQueue`.
    private var physicalVisionInFlight: Bool = false
    private var lastVisionRunAt: TimeInterval = 0
    private var lastCanonicalSyncAt: TimeInterval = 0
    private var inProbeBackoff = false
    private var states: [FaceAnchorTrackState] = []
    private var geometriesByDisplay: [CGDirectDisplayID: DisplayGeometry] = [:]
    private var fallbackGeometry: DisplayGeometry?
    private var _processedVisionFrameCount: Int = 0
    private var _droppedStaleFrameCount: Int = 0
    private var _onOffsetsUpdated: (@MainActor ([String: CGSize], Bool) -> Void)?

    /// MainActor callback invoked on 30Hz hot-path updates (`offsets`, `shouldSyncCanonical`).
    /// Never calls full `syncDrawingOverlayToAppState()` at 30Hz; canonical sync is requested lazily (~2Hz).
    public var onOffsetsUpdated: (@MainActor ([String: CGSize], Bool) -> Void)? {
        get { lock.withLock { _onOffsetsUpdated } }
        set { lock.withLock { _onOffsetsUpdated = newValue } }
    }

    public init(
        faceDetector: FaceDetector? = nil,
        streamControl: StreamControl? = nil,
        nowProvider: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.faceDetector = faceDetector ?? { Self.detectFacesWithVision($0) }
        self.streamControl = streamControl ?? { enabled, fps, targetDisplayID, onFrame in
            guard !TelemetryLogger.isRunningUnderXCTest else { return }
            ScreenCaptureManager.shared.setLiveFrameTracking(
                enabled: enabled,
                fps: fps,
                targetDisplayID: targetDisplayID,
                onFrame: onFrame
            )
        }
        self.nowProvider = nowProvider
    }

    public var isTrackingActive: Bool {
        lock.withLock { isActive }
    }

    public var isInProbeBackoffMode: Bool {
        lock.withLock { inProbeBackoff }
    }

    public var activeAnchorCount: Int {
        lock.withLock { states.count }
    }

    public var targetStreamFPS: Int {
        lock.withLock { isActive ? Self.activeFrameRate : 0 }
    }

    public var processedVisionFrameCount: Int {
        lock.withLock { _processedVisionFrameCount }
    }

    public var droppedStaleFrameCount: Int {
        lock.withLock { _droppedStaleFrameCount }
    }

    public func currentOffsets() -> [String: CGSize] {
        lock.withLock {
            FaceAnchorMatcher.buildPublishedOffsets(from: states, preferredDisplayID: activeTargetDisplayID)
        }
    }

    public func currentTrackStates() -> [FaceAnchorTrackState] {
        lock.withLock { states }
    }

    public func updateDisplayGeometry(_ geometry: DisplayGeometry) {
        lock.withLock {
            if geometry.displayID != 0 {
                geometriesByDisplay[geometry.displayID] = geometry
            }
            fallbackGeometry = geometry
        }
    }

    /// Reconciles active visible tracked anchors against canonical overlay state.
    /// Automatically engages 30fps tracking when `>= 1` visible anchor exists and immediately drops to
    /// 0-FPS dormancy (detaching stream callback and restoring 15fps) when `descriptors` is empty.
    public func reconcileAnchors(
        _ descriptors: [FaceTrackedAnchorDescriptor],
        geometry: DisplayGeometry?
    ) {
        let now = nowProvider()
        enum StreamTransition {
            case none
            case enable(CGDirectDisplayID)
            case disable
        }

        let (transition, nextOffsets, epochSnapshot): (StreamTransition, [String: CGSize], UInt64) = lock.withLock {
            if let geometry {
                if geometry.displayID != 0 {
                    geometriesByDisplay[geometry.displayID] = geometry
                }
                fallbackGeometry = geometry
            }

            // Key by composite `(displayID, ownerPID, kind, anchorID)` and deduplicate gracefully (latest wins)
            // so duplicate anchorIDs across displays or callers can never crash `Dictionary(uniqueKeysWithValues:)`.
            let previousKeys = Set(states.map(\.anchorKey))
            let existingByKey = Dictionary(
                states.map { ($0.anchorKey, $0) },
                uniquingKeysWith: { _, latest in latest }
            )

            var dedupedDescriptorsReversed: [FaceTrackedAnchorDescriptor] = []
            var seenDescriptorKeys = Set<FaceTrackedAnchorDescriptor.AnchorKey>()
            dedupedDescriptorsReversed.reserveCapacity(descriptors.count)
            for desc in descriptors.reversed() {
                if seenDescriptorKeys.insert(desc.anchorKey).inserted {
                    dedupedDescriptorsReversed.append(desc)
                }
            }
            let dedupedDescriptors = Array(dedupedDescriptorsReversed.reversed())

            var nextStates: [FaceAnchorTrackState] = []
            nextStates.reserveCapacity(dedupedDescriptors.count)

            for desc in dedupedDescriptors {
                if var existing = existingByKey[desc.anchorKey] {
                    let baseJump = hypot(
                        existing.baseNormPoint.x - desc.baseNormPoint.x,
                        existing.baseNormPoint.y - desc.baseNormPoint.y
                    )
                    if baseJump > 0.12 {
                        nextStates.append(FaceAnchorTrackState(descriptor: desc))
                    } else if baseJump > 0.005 {
                        // Explicit modest reposition by the model: preserve face lock while updating relative offset.
                        if let locked = existing.lockedFaceCenter {
                            existing.anchorOffsetFromFace = CGVector(
                                dx: desc.baseNormPoint.x - locked.x,
                                dy: desc.baseNormPoint.y - locked.y
                            )
                        }
                        existing.baseNormPoint = desc.baseNormPoint
                        existing.normBounds = desc.normBounds
                        existing.smoothedOffset = .zero
                        existing.publishedOffset = .zero
                        existing.publishedNormOffset = .zero
                        existing.kind = desc.kind
                        nextStates.append(existing)
                    } else {
                        existing.normBounds = desc.normBounds
                        existing.kind = desc.kind
                        nextStates.append(existing)
                    }
                } else {
                    nextStates.append(FaceAnchorTrackState(descriptor: desc))
                }
            }
            states = nextStates
            let nextKeys = Set(nextStates.map(\.anchorKey))
            if nextKeys != previousKeys {
                trackingEpoch &+= 1
                activeVisionToken = nil
            }

            if nextStates.isEmpty {
                let wasActive = isActive
                isActive = false
                activeTargetDisplayID = 0
                activeVisionToken = nil
                inProbeBackoff = false
                lastVisionRunAt = 0
                trackingEpoch &+= 1
                return (wasActive ? .disable : .none, [:], trackingEpoch)
            }

            let desiredDisplayID = nextStates.first?.displayID ?? (geometry?.displayID ?? 0)
            let nextOffsets = FaceAnchorMatcher.buildPublishedOffsets(
                from: nextStates,
                preferredDisplayID: desiredDisplayID
            )
            if !isActive || activeTargetDisplayID != desiredDisplayID {
                isActive = true
                activeTargetDisplayID = desiredDisplayID
                activeVisionToken = nil
                inProbeBackoff = false
                if lastCanonicalSyncAt == 0 {
                    lastCanonicalSyncAt = now
                }
                trackingEpoch &+= 1
                return (.enable(desiredDisplayID), nextOffsets, trackingEpoch)
            }

            return (.none, nextOffsets, trackingEpoch)
        }

        switch transition {
        case .enable(let displayID):
            streamControl(true, Self.activeFrameRate, displayID != 0 ? displayID : nil) { [weak self] pb, streamDisplayID, ts in
                self?.processIncomingPixelBuffer(pb, displayID: streamDisplayID, at: ts)
            }
        case .disable:
            streamControl(false, ScreenCaptureManager.defaultStreamFrameRate, nil, nil)
            if let callback = onOffsetsUpdated {
                Task { @MainActor [weak self] in
                    guard let self, self.lock.withLock({ self.trackingEpoch == epochSnapshot }) else { return }
                    callback([:], false)
                }
            }
            return
        case .none:
            break
        }

        if let callback = onOffsetsUpdated {
            let capturedOffsets = nextOffsets
            Task { @MainActor [weak self] in
                guard let self, self.lock.withLock({ self.trackingEpoch == epochSnapshot }) else { return }
                callback(capturedOffsets, false)
            }
        }
    }

    /// Atomically rebases one anchor after lazy canonical coordinate sync so `baseNormPoint` reflects
    /// the new canonical coordinates and `smoothedOffset` / `publishedOffset` subtract the applied delta with zero seam.
    @discardableResult
    public func rebaseAnchor(
        anchorID rawID: String,
        anchorKey: FaceTrackedAnchorDescriptor.AnchorKey? = nil,
        appliedNormDelta: CGPoint,
        appliedScreenDelta: CGSize,
        at now: TimeInterval? = nil
    ) -> [String: CGSize] {
        let normalizedID = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let timestamp = now ?? nowProvider()
        return lock.withLock {
            let targetIndex: Int?
            if let anchorKey {
                targetIndex = states.firstIndex(where: { $0.anchorKey == anchorKey })
            } else {
                targetIndex = states.firstIndex(where: {
                    $0.anchorID == normalizedID
                        && (activeTargetDisplayID == 0 || $0.displayID == 0 || $0.displayID == activeTargetDisplayID)
                }) ?? states.firstIndex(where: { $0.anchorID == normalizedID })
            }
            if let idx = targetIndex {
                states[idx].baseNormPoint = CGPoint(
                    x: min(FaceAnchorMatcher.maxNormX, max(FaceAnchorMatcher.minNormX, Double(states[idx].baseNormPoint.x + appliedNormDelta.x))),
                    y: min(FaceAnchorMatcher.maxNormY, max(FaceAnchorMatcher.minNormY, Double(states[idx].baseNormPoint.y + appliedNormDelta.y)))
                )
                if let rect = states[idx].normBounds {
                    states[idx].normBounds = rect.offsetBy(dx: appliedNormDelta.x, dy: appliedNormDelta.y)
                }
                states[idx].smoothedOffset = CGSize(
                    width: states[idx].smoothedOffset.width - appliedScreenDelta.width,
                    height: states[idx].smoothedOffset.height - appliedScreenDelta.height
                )
                states[idx].publishedOffset = CGSize(
                    width: states[idx].publishedOffset.width - appliedScreenDelta.width,
                    height: states[idx].publishedOffset.height - appliedScreenDelta.height
                )
                states[idx].publishedNormOffset = CGVector(
                    dx: states[idx].publishedNormOffset.dx - appliedNormDelta.x,
                    dy: states[idx].publishedNormOffset.dy - appliedNormDelta.y
                )
                if hypot(states[idx].publishedOffset.width, states[idx].publishedOffset.height) < 0.05 {
                    states[idx].publishedOffset = .zero
                    states[idx].publishedNormOffset = .zero
                }
            }
            lastCanonicalSyncAt = timestamp
            return FaceAnchorMatcher.buildPublishedOffsets(from: states, preferredDisplayID: activeTargetDisplayID)
        }
    }

    public func markCanonicalSynced(at now: TimeInterval? = nil) {
        let timestamp = now ?? nowProvider()
        lock.withLock {
            lastCanonicalSyncAt = timestamp
        }
    }

    /// Stops tracking immediately, detaches the stream callback, restores 15fps, and clears all anchor state.
    public func stop() {
        let (wasActive, epochSnapshot): (Bool, UInt64) = lock.withLock {
            let prev = isActive
            isActive = false
            activeTargetDisplayID = 0
            activeVisionToken = nil
            inProbeBackoff = false
            lastVisionRunAt = 0
            lastCanonicalSyncAt = 0
            trackingEpoch &+= 1
            states.removeAll()
            return (prev, trackingEpoch)
        }
        if wasActive {
            streamControl(false, ScreenCaptureManager.defaultStreamFrameRate, nil, nil)
        }
        if let callback = onOffsetsUpdated {
            Task { @MainActor [weak self] in
                guard let self, self.lock.withLock({ self.trackingEpoch == epochSnapshot }) else { return }
                callback([:], false)
            }
        }
    }

    private func applyDetectedFacesLocked(
        _ observations: [DetectedFaceObservation],
        displayID: CGDirectDisplayID,
        geometry: DisplayGeometry?,
        at timestamp: TimeInterval
    ) -> (offsets: [String: CGSize], shouldSyncCanonical: Bool)? {
        guard isActive, !states.isEmpty else {
            return nil
        }
        let resolvedGeometry: DisplayGeometry? = geometry
            ?? (displayID != 0 ? geometriesByDisplay[displayID] : nil)
            ?? fallbackGeometry
        guard let resolvedGeometry else {
            return (
                FaceAnchorMatcher.buildPublishedOffsets(from: states, preferredDisplayID: displayID),
                false
            )
        }
        if displayID != 0, let geometry {
            geometriesByDisplay[displayID] = geometry
        }

        let updatedOffsets = FaceAnchorMatcher.step(
            states: &states,
            faces: observations,
            streamDisplayID: displayID,
            geometry: resolvedGeometry,
            at: timestamp
        )
        inProbeBackoff = FaceAnchorMatcher.shouldUseProbeBackoff(
            states: states,
            displayID: displayID,
            at: timestamp
        )
        let hasPendingOffset = updatedOffsets.values.contains {
            hypot($0.width, $0.height) >= FaceAnchorMatcher.deadbandPoints
        }
        let dueForCanonical = hasPendingOffset && (timestamp - lastCanonicalSyncAt) >= Self.canonicalSyncIntervalSeconds
        if dueForCanonical {
            lastCanonicalSyncAt = timestamp
        }
        return (updatedOffsets, dueForCanonical)
    }

    /// Synchronous, 100% deterministic face-update entry point (used directly by unit tests).
    @discardableResult
    public func processDetectedFaces(
        _ observations: [DetectedFaceObservation],
        displayID: CGDirectDisplayID,
        geometry: DisplayGeometry? = nil,
        at now: TimeInterval? = nil
    ) -> [String: CGSize] {
        let timestamp = now ?? nowProvider()
        let outcome: (offsets: [String: CGSize], shouldSyncCanonical: Bool, epoch: UInt64, callback: (@MainActor ([String: CGSize], Bool) -> Void)?)? = lock.withLock {
            guard let applied = applyDetectedFacesLocked(
                observations,
                displayID: displayID,
                geometry: geometry,
                at: timestamp
            ) else {
                return nil
            }
            return (applied.offsets, applied.shouldSyncCanonical, trackingEpoch, _onOffsetsUpdated)
        }

        guard let outcome else { return [:] }
        if let callback = outcome.callback {
            Task { @MainActor [weak self] in
                guard let self, self.lock.withLock({ self.trackingEpoch == outcome.epoch }) else { return }
                callback(outcome.offsets, outcome.shouldSyncCanonical)
            }
        }
        return outcome.offsets
    }

    /// Single-flight drop-stale-frame live `CVPixelBuffer` entry point invoked by `ScreenCaptureManager`.
    /// Tracks both logical `activeVisionToken` (epoch-bound) and physical `physicalVisionInFlight`
    /// execution, re-verifies token validity BEFORE invoking Vision on `visionQueue`, and verifies,
    /// clears, and applies results atomically inside one lock critical section.
    public func processIncomingPixelBuffer(
        _ pixelBuffer: CVPixelBuffer,
        displayID: CGDirectDisplayID,
        at now: TimeInterval? = nil
    ) {
        let timestamp = now ?? nowProvider()
        let token: InFlightVisionToken? = lock.withLock {
            guard isActive, !states.isEmpty else { return nil }
            if inProbeBackoff && lastVisionRunAt > 0 && (timestamp - lastVisionRunAt) < FaceAnchorMatcher.probeMinIntervalSeconds {
                return nil
            }
            guard !physicalVisionInFlight, activeVisionToken == nil else {
                _droppedStaleFrameCount += 1
                return nil
            }
            let created = InFlightVisionToken(id: UUID(), epoch: trackingEpoch)
            physicalVisionInFlight = true
            activeVisionToken = created
            lastVisionRunAt = timestamp
            return created
        }
        guard let token else { return }

        let detector = self.faceDetector
        visionQueue.async { [weak self] in
            guard let self else { return }
            // Re-verify token validity BEFORE invoking Vision so rapid stop/reconcile skips stale ANE/CPU work.
            let shouldInvokeDetector: Bool = self.lock.withLock {
                guard self.activeVisionToken == token,
                      self.isActive,
                      self.trackingEpoch == token.epoch,
                      !self.states.isEmpty else {
                    self.physicalVisionInFlight = false
                    return false
                }
                return true
            }
            guard shouldInvokeDetector else { return }

            let faces = detector(pixelBuffer)
            let outcome: (offsets: [String: CGSize], shouldSyncCanonical: Bool, epoch: UInt64, callback: (@MainActor ([String: CGSize], Bool) -> Void)?)? = self.lock.withLock {
                self.physicalVisionInFlight = false
                self._processedVisionFrameCount += 1
                // Atomically verify token identity, release the logical slot, and apply results under the SAME lock.
                guard self.activeVisionToken == token else {
                    return nil
                }
                self.activeVisionToken = nil
                guard self.isActive, self.trackingEpoch == token.epoch, !self.states.isEmpty else {
                    return nil
                }
                guard let applied = self.applyDetectedFacesLocked(
                    faces,
                    displayID: displayID,
                    geometry: nil,
                    at: timestamp
                ) else {
                    return nil
                }
                return (applied.offsets, applied.shouldSyncCanonical, self.trackingEpoch, self._onOffsetsUpdated)
            }
            guard let outcome, let callback = outcome.callback else { return }
            Task { @MainActor [weak self] in
                guard let self, self.lock.withLock({ self.trackingEpoch == outcome.epoch }) else { return }
                callback(outcome.offsets, outcome.shouldSyncCanonical)
            }
        }
    }

    /// Default live Apple Vision face detector (`VNDetectFaceRectanglesRequest`).
    public static func detectFacesWithVision(_ pixelBuffer: CVPixelBuffer) -> [DetectedFaceObservation] {
        let request = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }
        guard let results = request.results, !results.isEmpty else {
            return []
        }
        return results.map { DetectedFaceObservation(visionBoundingBox: $0.boundingBox) }
    }
}
