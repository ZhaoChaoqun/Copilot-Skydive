import CoreGraphics
import Foundation

/// Local pointer hover & passthrough presentation state aligned with original Skydive (`PointerHover`).
public struct LocalPointerPresentation: Equatable, Sendable {
    public var position: CGPoint
    public var angleDegrees: Double
    public var isVisible: Bool
    public var hoveredDrawingID: String?

    public init(
        position: CGPoint = .zero,
        angleDegrees: Double = 0.0,
        isVisible: Bool = false,
        hoveredDrawingID: String? = nil
    ) {
        self.position = position
        self.angleDegrees = angleDegrees
        self.isVisible = isVisible
        self.hoveredDrawingID = hoveredDrawingID
    }
}

/// Coordinates local overlay click-through passthrough when hovering interactive handles (`LocalPointerPassthrough`).
public final class LocalPointerPassthrough: @unchecked Sendable {
    private let lock = NSLock()
    private var presentation: LocalPointerPresentation = LocalPointerPresentation()

    public init() {}

    public func current() -> LocalPointerPresentation {
        lock.withLock { presentation }
    }

    public func updatePosition(_ point: CGPoint, overlay: DesktopDrawingOverlay? = nil) {
        let hitID: String? = overlay?.allDrawings(for: .desktop)
            .reversed()
            .first(where: { $0.boundingRect.insetBy(dx: -8, dy: -8).contains(point) })?
            .id
        lock.withLock {
            presentation.position = point
            presentation.hoveredDrawingID = hitID
        }
    }

    public func updateAngle(_ degrees: Double) {
        lock.withLock {
            presentation.angleDegrees = degrees
        }
    }

    public func setVisible(_ visible: Bool) {
        lock.withLock {
            presentation.isVisible = visible
        }
    }
}
