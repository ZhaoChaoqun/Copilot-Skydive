import CoreGraphics
import CoreVideo
import Foundation
import Vision

/// Normalized top-left anchor above a Vision-detected face bounding box.
public struct DetectedFaceAnchor: Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let boundingBox: CGRect

    public init(x: Double, y: Double, boundingBox: CGRect) {
        self.x = x
        self.y = y
        self.boundingBox = boundingBox
    }
}

/// Pure, deterministic coordinate conversion, greedy multi-face matching, exponential smoothing,
/// and brief-occlusion hold logic for `label ... track=face`.
public enum FaceLabelMatcher {
    public static let initialSnapGate: Double = 0.45
    public static let trackingMotionGate: Double = 0.28
    public static let smoothingAlpha: Double = 0.40

    /// Converts an Apple Vision normalized face bounding box (`bottom-left` origin) into
    /// top-left normalized screen coordinates positioned cleanly above the person's head.
    public static func anchor(fromVisionBoundingBox box: CGRect) -> DetectedFaceAnchor {
        let faceMidX = min(0.98, max(0.02, Double(box.midX)))
        let rawHeadTopY = 1.0 - Double(box.maxY) - max(0.035, Double(box.height) * 0.18)
        let headTopY = min(0.94, max(0.045, rawHeadTopY))
        return DetectedFaceAnchor(x: faceMidX, y: headTopY, boundingBox: box)
    }

    /// Greedily matches each face-tracking label to the nearest unassigned detected face within its motion gate,
    /// snapping on first lock (`0.45` gate) and applying exponential smoothing (`alpha = 0.40`) thereafter (`0.28` gate).
    /// Labels with no matching face in the current frame are omitted so they hold their last position without flickering.
    public static func matchAndSmooth(
        labels: [FloatingLabel],
        detectedFaces: [DetectedFaceAnchor],
        alpha: Double = FaceLabelMatcher.smoothingAlpha
    ) -> [String: (x: Double, y: Double)] {
        let trackable = labels.filter(\.trackFace)
        guard !trackable.isEmpty, !detectedFaces.isEmpty else { return [:] }

        struct Candidate {
            let labelIndex: Int
            let faceIndex: Int
            let distance: Double
        }

        var candidates: [Candidate] = []
        candidates.reserveCapacity(trackable.count * detectedFaces.count)

        for (li, label) in trackable.enumerated() {
            let gate = label.hasLockedFace ? trackingMotionGate : initialSnapGate
            for (fi, face) in detectedFaces.enumerated() {
                let dx = face.x - label.x
                let dy = face.y - label.y
                let dist = hypot(dx, dy)
                if dist <= gate {
                    candidates.append(Candidate(labelIndex: li, faceIndex: fi, distance: dist))
                }
            }
        }

        candidates.sort { $0.distance < $1.distance }

        var matchedLabels = Set<Int>()
        var matchedFaces = Set<Int>()
        var updates: [String: (x: Double, y: Double)] = [:]
        let clampedAlpha = min(1.0, max(0.05, alpha))

        for c in candidates {
            guard !matchedLabels.contains(c.labelIndex), !matchedFaces.contains(c.faceIndex) else {
                continue
            }
            matchedLabels.insert(c.labelIndex)
            matchedFaces.insert(c.faceIndex)

            let label = trackable[c.labelIndex]
            let face = detectedFaces[c.faceIndex]
            let nextX: Double
            let nextY: Double
            if label.hasLockedFace {
                nextX = label.x + clampedAlpha * (face.x - label.x)
                nextY = label.y + clampedAlpha * (face.y - label.y)
            } else {
                nextX = face.x
                nextY = face.y
            }
            updates[label.id] = (
                x: min(0.98, max(0.02, nextX)),
                y: min(0.94, max(0.045, nextY))
            )
        }

        return updates
    }
}

/// Real-time 30fps Apple Vision face tracker hooking into `ScreenCaptureManager`'s existing `SCStream`.
/// Completely idle (0% CPU/GPU) whenever no `FloatingLabel` has `trackFace == true`.
public final class FaceLabelTracker: @unchecked Sendable {
    private let visionQueue = DispatchQueue(label: "com.copilot.skydive.vision.face-tracker", qos: .userInteractive)
    private let lock = NSLock()
    private var isRunning = false
    private var isProcessingFrame = false
    private weak var appState: AppState?

    public init() {}

    /// Starts or stops 30fps live Vision face tracking based on whether any label needs `track=face`.
    public func setActive(_ active: Bool, state: AppState) {
        let shouldChange: Bool = lock.withLock {
            self.appState = state
            guard self.isRunning != active else { return false }
            self.isRunning = active
            if !active { self.isProcessingFrame = false }
            return true
        }
        guard shouldChange, !TelemetryLogger.isRunningUnderXCTest else { return }

        if active {
            ScreenCaptureManager.shared.setLiveFrameTracking(enabled: true, fps: 30) { [weak self] pb in
                self?.processIncomingPixelBuffer(pb)
            }
        } else {
            ScreenCaptureManager.shared.setLiveFrameTracking(enabled: false)
        }
    }

    public func stop() {
        let wasRunning: Bool = lock.withLock {
            let prev = self.isRunning
            self.isRunning = false
            self.isProcessingFrame = false
            return prev
        }
        if wasRunning && !TelemetryLogger.isRunningUnderXCTest {
            ScreenCaptureManager.shared.setLiveFrameTracking(enabled: false)
        }
    }

    private func processIncomingPixelBuffer(_ pixelBuffer: CVPixelBuffer) {
        let acquired: Bool = lock.withLock {
            guard isRunning, !isProcessingFrame else { return false }
            isProcessingFrame = true
            return true
        }
        guard acquired else { return }

        visionQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.lock.withLock { self.isProcessingFrame = false }
            }

            let request = VNDetectFaceRectanglesRequest()
            let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
            do {
                try handler.perform([request])
            } catch {
                return
            }

            let observations = request.results ?? []
            guard !observations.isEmpty else { return }
            let anchors = observations.map { FaceLabelMatcher.anchor(fromVisionBoundingBox: $0.boundingBox) }

            let stateRef: AppState? = self.lock.withLock { self.isRunning ? self.appState : nil }
            guard let state = stateRef else { return }

            Task { @MainActor in
                let updates = FaceLabelMatcher.matchAndSmooth(
                    labels: state.floatingLabels,
                    detectedFaces: anchors
                )
                if !updates.isEmpty {
                    state.applyFaceTrackedPositions(updates)
                }
            }
        }
    }
}
