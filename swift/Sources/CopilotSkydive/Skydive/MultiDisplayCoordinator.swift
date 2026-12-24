import CoreGraphics
import Foundation

// MARK: - Stale Display Input Errors

/// Errors raised when a pointer or desktop command references a stale, missing, or out-of-bounds display state.
public enum StaleDisplayInputError: Error, LocalizedError, Equatable, Sendable {
    case noCurrentDisplayPicture
    case pointerChangedDisplays
    case pointerOutsideActiveDisplay
    case moveOutsideAnyDisplay
    case selectedDisplayUnavailable

    public var errorDescription: String? {
        switch self {
        case .noCurrentDisplayPicture:
            return "Skipped command without a current display picture."
        case .pointerChangedDisplays:
            return "The pointer changed displays. Wait for a fresh picture."
        case .pointerOutsideActiveDisplay:
            return "The pointer is outside the active display. Use an absolute move on the main view first."
        case .moveOutsideAnyDisplay:
            return "Mouse move must end within a display."
        case .selectedDisplayUnavailable:
            return "The selected display is no longer available."
        }
    }
}

// MARK: - Thumbnail Pointer

/// Tracks virtual hover state inside a multi-display thumbnail strip without moving the real OS cursor.
public struct ThumbnailPointer: Equatable, Sendable {
    public var lastCompositePoint: CGPoint?
    public var hoveredDisplayID: CGDirectDisplayID?
    public var dragPeekSourceDisplayID: CGDirectDisplayID?

    public var isActive: Bool {
        hoveredDisplayID != nil
    }

    public init(
        lastCompositePoint: CGPoint? = nil,
        hoveredDisplayID: CGDirectDisplayID? = nil,
        dragPeekSourceDisplayID: CGDirectDisplayID? = nil
    ) {
        self.lastCompositePoint = lastCompositePoint
        self.hoveredDisplayID = hoveredDisplayID
        self.dragPeekSourceDisplayID = dragPeekSourceDisplayID
    }

    public mutating func clear() {
        lastCompositePoint = nil
        hoveredDisplayID = nil
        dragPeekSourceDisplayID = nil
    }
}

// MARK: - Display Frame Fence

/// Generation-fenced state machine gating frame acceptance and command validity across display switches.
public struct DisplayFrameFence: Equatable, Sendable {
    public enum FrameAcceptance: Equatable, Sendable {
        case accepted
        case droppedRetiringFrame
        case droppedWhileHoldingSwitch
        case staleGeneration
    }

    public private(set) var displayGeneration: UInt64
    public private(set) var activeDisplayID: CGDirectDisplayID
    public private(set) var cursorDisplayID: CGDirectDisplayID
    public private(set) var pendingDisplayID: CGDirectDisplayID?
    public private(set) var retiringDisplayID: CGDirectDisplayID?
    public private(set) var holdingDisplaySwitchFrames: Bool
    public private(set) var isPeekingDisplay: Bool
    public private(set) var committedDisplaySwitch: Bool

    public init(initialDisplayID: CGDirectDisplayID) {
        self.displayGeneration = 1
        self.activeDisplayID = initialDisplayID
        self.cursorDisplayID = initialDisplayID
        self.pendingDisplayID = nil
        self.retiringDisplayID = nil
        self.holdingDisplaySwitchFrames = false
        self.isPeekingDisplay = false
        self.committedDisplaySwitch = false
    }

    @discardableResult
    public mutating func beginSwitch(to newDisplayID: CGDirectDisplayID, isPeek: Bool) -> UInt64 {
        if newDisplayID == activeDisplayID && !holdingDisplaySwitchFrames {
            if !isPeek {
                let wasPeekingOrCursorMismatch = isPeekingDisplay || cursorDisplayID != newDisplayID
                cursorDisplayID = newDisplayID
                isPeekingDisplay = false
                if wasPeekingOrCursorMismatch {
                    committedDisplaySwitch = true
                }
            } else {
                isPeekingDisplay = (newDisplayID != cursorDisplayID)
            }
            return displayGeneration
        }

        retiringDisplayID = activeDisplayID
        pendingDisplayID = newDisplayID
        holdingDisplaySwitchFrames = true
        isPeekingDisplay = isPeek
        if !isPeek {
            cursorDisplayID = newDisplayID
        }
        committedDisplaySwitch = !isPeek
        displayGeneration += 1
        return displayGeneration
    }

    public mutating func acceptIncomingFrame(
        displayID: CGDirectDisplayID,
        frameGeneration: UInt64? = nil
    ) -> FrameAcceptance {
        if let fg = frameGeneration, fg < displayGeneration {
            return .staleGeneration
        }

        if holdingDisplaySwitchFrames {
            if displayID == pendingDisplayID {
                holdingDisplaySwitchFrames = false
                activeDisplayID = displayID
                pendingDisplayID = nil
                retiringDisplayID = nil
                return .accepted
            }
            if displayID == retiringDisplayID {
                return .droppedRetiringFrame
            }
            return .droppedWhileHoldingSwitch
        }

        activeDisplayID = displayID
        return .accepted
    }

    public func validateCommand(frameGeneration: UInt64?, hasCurrentPicture: Bool) throws {
        guard hasCurrentPicture else {
            throw StaleDisplayInputError.noCurrentDisplayPicture
        }
        if holdingDisplaySwitchFrames {
            throw StaleDisplayInputError.pointerChangedDisplays
        }
        if let fg = frameGeneration, fg != displayGeneration {
            throw StaleDisplayInputError.pointerChangedDisplays
        }
    }

    internal mutating func updateCursorDisplayID(_ newDisplayID: CGDirectDisplayID) {
        cursorDisplayID = newDisplayID
        if newDisplayID == activeDisplayID && !holdingDisplaySwitchFrames {
            isPeekingDisplay = false
            committedDisplaySwitch = true
        }
    }
}

// MARK: - Held Display Crossing

/// Describes a display boundary crossing and any required held-input release and recovery prompts.
public struct HeldDisplayCrossing: Equatable, Sendable {
    public let fromDisplayID: CGDirectDisplayID
    public let toDisplayID: CGDirectDisplayID
    public let didLeaveDisplay: Bool
    public let shouldReleaseHeldInputs: Bool
    public let notice: String?

    public static let releasedHeldInputNotice = "Released held input while waiting for a new display frame."
    public static let postSwitchRecoveryPrompt = "Continue the unfinished tasks silently using the new picture. The display changed, and earlier actions may already have taken effect. Verify their effects before repeating an action and use only current coordinates."

    public init(
        fromDisplayID: CGDirectDisplayID,
        toDisplayID: CGDirectDisplayID,
        didLeaveDisplay: Bool,
        shouldReleaseHeldInputs: Bool,
        notice: String?
    ) {
        self.fromDisplayID = fromDisplayID
        self.toDisplayID = toDisplayID
        self.didLeaveDisplay = didLeaveDisplay
        self.shouldReleaseHeldInputs = shouldReleaseHeldInputs
        self.notice = notice
    }
}

// MARK: - Multi-Display Coordinator

/// Thread-safe coordinator managing multi-display frame fencing, thumbnail peeking, cursor commitment,
/// held-input crossing safety, and hot-plug display disconnect recovery.
public final class MultiDisplayCoordinator: @unchecked Sendable {
    public enum PointerMoveDecision: Equatable, Sendable {
        case moveRealCursor(
            displayID: CGDirectDisplayID,
            localPicturePoint: CGPoint,
            committedDisplaySwitch: Bool,
            releaseHeldInputs: Bool,
            notice: String?
        )
        case moveThumbnailPointer(
            displayID: CGDirectDisplayID,
            compositePoint: CGPoint
        )
        case reject(StaleDisplayInputError)
    }

    public enum PointerClickDecision: Equatable, Sendable {
        case peekDisplay(
            displayID: CGDirectDisplayID,
            newGeneration: UInt64,
            releaseHeldInputs: Bool,
            notice: String?
        )
        case clickRealCursor(displayID: CGDirectDisplayID)
        case reject(StaleDisplayInputError)
    }

    public struct HotPlugRecoveryOutcome: Equatable, Sendable {
        public let didRecover: Bool
        public let newActiveDisplayID: CGDirectDisplayID
        public let shouldReleaseHeldInputs: Bool
        public let notice: String?

        public init(
            didRecover: Bool,
            newActiveDisplayID: CGDirectDisplayID,
            shouldReleaseHeldInputs: Bool,
            notice: String?
        ) {
            self.didRecover = didRecover
            self.newActiveDisplayID = newActiveDisplayID
            self.shouldReleaseHeldInputs = shouldReleaseHeldInputs
            self.notice = notice
        }
    }

    /// Minimal hit-target representation decoupled from layout geometry details.
    public enum MoveHitTarget: Equatable, Sendable {
        case mainView(displayID: CGDirectDisplayID, localPicturePoint: CGPoint)
        case thumbnail(displayID: CGDirectDisplayID)
        case gap
    }

    /// Minimal online display descriptor for hot-plug reconciliation.
    public struct OnlineDisplaySummary: Equatable, Sendable {
        public let displayID: CGDirectDisplayID
        public let isMain: Bool

        public init(displayID: CGDirectDisplayID, isMain: Bool) {
            self.displayID = displayID
            self.isMain = isMain
        }
    }

    private let lock = NSLock()
    private var fence: DisplayFrameFence
    private var _thumbnailPointer: ThumbnailPointer
    private var _singleDisplayLocked: Bool
    private var _lockedDisplayID: CGDirectDisplayID?
    private var _followsDisplays: Bool
    private var _pendingRecoveryNotice: String?

    public init(
        initialDisplayID: CGDirectDisplayID,
        singleDisplayLocked: Bool = false,
        lockedDisplayID: CGDirectDisplayID? = nil,
        followsDisplays: Bool = true
    ) {
        self.fence = DisplayFrameFence(initialDisplayID: initialDisplayID)
        self._thumbnailPointer = ThumbnailPointer()
        self._singleDisplayLocked = singleDisplayLocked
        self._lockedDisplayID = singleDisplayLocked ? (lockedDisplayID ?? initialDisplayID) : lockedDisplayID
        self._followsDisplays = followsDisplays
        self._pendingRecoveryNotice = nil
    }

    public var thumbnailPointer: ThumbnailPointer {
        lock.withLock { _thumbnailPointer }
    }

    public var singleDisplayLocked: Bool {
        get { lock.withLock { _singleDisplayLocked } }
        set { lock.withLock { _singleDisplayLocked = newValue } }
    }

    public var lockedDisplayID: CGDirectDisplayID? {
        get { lock.withLock { _lockedDisplayID } }
        set { lock.withLock { _lockedDisplayID = newValue } }
    }

    public var followsDisplays: Bool {
        get { lock.withLock { _followsDisplays } }
        set { lock.withLock { _followsDisplays = newValue } }
    }

    public var pendingRecoveryNotice: String? {
        lock.withLock { _pendingRecoveryNotice }
    }

    // MARK: - Pointer Routing

    public func routeMove(
        compositePoint: CGPoint,
        hitRegion: MultiDisplayLayout.HitRegion,
        hasHeldInputs: Bool
    ) -> PointerMoveDecision {
        let target: MoveHitTarget
        switch hitRegion {
        case .mainView(let displayID, let localPicturePoint):
            target = .mainView(displayID: displayID, localPicturePoint: localPicturePoint)
        case .thumbnail(let slot):
            target = .thumbnail(displayID: slot.displayID)
        case .gap:
            target = .gap
        }
        return routeMove(compositePoint: compositePoint, target: target, hasHeldInputs: hasHeldInputs)
    }

    public func routeMove(
        compositePoint: CGPoint,
        target: MoveHitTarget,
        hasHeldInputs: Bool
    ) -> PointerMoveDecision {
        lock.withLock {
            switch target {
            case .thumbnail(let displayID):
                _thumbnailPointer.lastCompositePoint = compositePoint
                _thumbnailPointer.hoveredDisplayID = displayID
                if hasHeldInputs {
                    _thumbnailPointer.dragPeekSourceDisplayID = fence.activeDisplayID
                } else {
                    _thumbnailPointer.dragPeekSourceDisplayID = nil
                }
                return .moveThumbnailPointer(displayID: displayID, compositePoint: compositePoint)

            case .mainView(let displayID, let localPoint):
                _thumbnailPointer.clear()
                let switched = fence.isPeekingDisplay || displayID != fence.cursorDisplayID
                if switched {
                    fence.beginSwitch(to: displayID, isPeek: false)
                    _pendingRecoveryNotice = HeldDisplayCrossing.postSwitchRecoveryPrompt
                }
                let releaseHeldInputs = hasHeldInputs && switched
                let notice = releaseHeldInputs ? HeldDisplayCrossing.releasedHeldInputNotice : nil
                return .moveRealCursor(
                    displayID: displayID,
                    localPicturePoint: localPoint,
                    committedDisplaySwitch: switched,
                    releaseHeldInputs: releaseHeldInputs,
                    notice: notice
                )

            case .gap:
                return .reject(.moveOutsideAnyDisplay)
            }
        }
    }

    public func routeClick(hasHeldInputs: Bool) -> PointerClickDecision {
        lock.withLock {
            if let targetID = _thumbnailPointer.hoveredDisplayID {
                _thumbnailPointer.clear()
                let newGeneration = fence.beginSwitch(to: targetID, isPeek: true)
                let release = hasHeldInputs
                _pendingRecoveryNotice = HeldDisplayCrossing.postSwitchRecoveryPrompt
                return .peekDisplay(
                    displayID: targetID,
                    newGeneration: newGeneration,
                    releaseHeldInputs: release,
                    notice: release ? HeldDisplayCrossing.releasedHeldInputNotice : nil
                )
            }
            return .clickRealCursor(displayID: fence.cursorDisplayID)
        }
    }

    // MARK: - Physical Cursor Crossing & Relative Move Validation

    public func handlePhysicalCursorCrossedDisplay(
        to newDisplayID: CGDirectDisplayID,
        hasHeldInputs: Bool
    ) -> HeldDisplayCrossing? {
        lock.withLock {
            guard !_singleDisplayLocked, newDisplayID != fence.cursorDisplayID else {
                return nil
            }
            let oldDisplayID = fence.cursorDisplayID
            if !fence.isPeekingDisplay && _followsDisplays {
                fence.beginSwitch(to: newDisplayID, isPeek: false)
            } else {
                fence.updateCursorDisplayID(newDisplayID)
            }
            _pendingRecoveryNotice = HeldDisplayCrossing.postSwitchRecoveryPrompt
            return HeldDisplayCrossing(
                fromDisplayID: oldDisplayID,
                toDisplayID: newDisplayID,
                didLeaveDisplay: true,
                shouldReleaseHeldInputs: hasHeldInputs,
                notice: hasHeldInputs ? HeldDisplayCrossing.releasedHeldInputNotice : nil
            )
        }
    }

    public func validateRelativeMove(
        currentCursorPoint: CGPoint,
        activeDisplayBounds: CGRect,
        targetPoint: CGPoint,
        onlineDisplayBounds: [CGRect]
    ) throws {
        guard activeDisplayBounds.contains(currentCursorPoint) else {
            throw StaleDisplayInputError.pointerOutsideActiveDisplay
        }
        guard onlineDisplayBounds.contains(where: { $0.contains(targetPoint) }) else {
            throw StaleDisplayInputError.moveOutsideAnyDisplay
        }
    }

    // MARK: - Frame Fence & Recovery Notices

    @discardableResult
    public func acceptFrame(
        displayID: CGDirectDisplayID,
        frameGeneration: UInt64? = nil
    ) -> DisplayFrameFence.FrameAcceptance {
        lock.withLock {
            fence.acceptIncomingFrame(displayID: displayID, frameGeneration: frameGeneration)
        }
    }

    public func validateCommand(frameGeneration: UInt64?, hasCurrentPicture: Bool) throws {
        try lock.withLock {
            try fence.validateCommand(frameGeneration: frameGeneration, hasCurrentPicture: hasCurrentPicture)
        }
    }

    public func consumePendingRecoveryNotice() -> String? {
        lock.withLock {
            defer { _pendingRecoveryNotice = nil }
            return _pendingRecoveryNotice
        }
    }

    public func peekPendingRecoveryNotice() -> String? {
        lock.withLock { _pendingRecoveryNotice }
    }

    // MARK: - Hot-Plug Display Reconciliation

    public func reconcileOnlineDisplays(
        _ displays: [DisplayDescriptor],
        hasHeldInputs: Bool
    ) -> HotPlugRecoveryOutcome {
        let summaries = displays.map {
            OnlineDisplaySummary(displayID: $0.displayID, isMain: $0.isMain)
        }
        return reconcileOnlineDisplaySummaries(summaries, hasHeldInputs: hasHeldInputs)
    }

    public func reconcileOnlineDisplaySummaries(
        _ displays: [OnlineDisplaySummary],
        hasHeldInputs: Bool
    ) -> HotPlugRecoveryOutcome {
        lock.withLock {
            let onlineIDs = Set(displays.map(\.displayID))
            let activeMissing = !onlineIDs.contains(fence.activeDisplayID)
            let pendingMissing = fence.pendingDisplayID.map { !onlineIDs.contains($0) } ?? false
            let lockedMissing = _lockedDisplayID.map { !onlineIDs.contains($0) } ?? false

            if let hoveredID = _thumbnailPointer.hoveredDisplayID, !onlineIDs.contains(hoveredID) {
                _thumbnailPointer.clear()
            }

            guard activeMissing || pendingMissing || lockedMissing else {
                return HotPlugRecoveryOutcome(
                    didRecover: false,
                    newActiveDisplayID: fence.activeDisplayID,
                    shouldReleaseHeldInputs: false,
                    notice: nil
                )
            }

            guard let fallback = displays.first(where: \.isMain) ?? displays.first else {
                return HotPlugRecoveryOutcome(
                    didRecover: false,
                    newActiveDisplayID: fence.activeDisplayID,
                    shouldReleaseHeldInputs: hasHeldInputs,
                    notice: StaleDisplayInputError.selectedDisplayUnavailable.errorDescription
                )
            }

            _thumbnailPointer.clear()
            if lockedMissing {
                _lockedDisplayID = fallback.displayID
            }
            fence.beginSwitch(to: fallback.displayID, isPeek: false)
            _pendingRecoveryNotice = HeldDisplayCrossing.postSwitchRecoveryPrompt

            return HotPlugRecoveryOutcome(
                didRecover: true,
                newActiveDisplayID: fallback.displayID,
                shouldReleaseHeldInputs: hasHeldInputs,
                notice: StaleDisplayInputError.selectedDisplayUnavailable.errorDescription
            )
        }
    }

    public func snapshot() -> DisplayFrameFence {
        lock.withLock { fence }
    }
}
