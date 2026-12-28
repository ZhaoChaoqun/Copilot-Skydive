import AppKit
import Carbon
import CoreGraphics
import Foundation
import SwiftUI

/// Non-activating click-through panel hosting the 52pt hollow Liquid Glass countdown ring.
/// Never steals focus or occludes target text.
public final class ConfirmTargetRingPanel: NSPanel {
    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }
}

/// Non-activating interactive panel hosting the Liquid Glass confirmation action pill.
/// Clicking Approve/Cancel NEVER activates Copilot Skydive or steals focus/caret from target apps.
public final class ConfirmActionPillPanel: NSPanel {
    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }
}

/// Pure, unit-testable layout metrics and display/Dock clamping helpers for the dual-layer Confirm HUD.
public enum ConfirmReviewHUDLayout {
    public static let ringDiameter: CGFloat = 52.0
    public static let ringStrokeWidth: CGFloat = 3.0
    public static let ringPanelPadding: CGFloat = 10.0
    public static let ringPanelSize: CGFloat = ringDiameter + ringPanelPadding * 2.0 // 72pt

    public static let pillMinWidth: CGFloat = 240.0
    public static let pillMaxWidth: CGFloat = 460.0
    public static let pillHeight: CGFloat = 46.0
    public static let pillPanelPadX: CGFloat = 12.0
    public static let pillPanelPadY: CGFloat = 12.0
    public static let pillGapFromRing: CGFloat = 12.0
    public static let screenEdgeInset: CGFloat = 10.0

    /// Returns the AppKit frame for the hollow 52pt ring panel centered strictly on `centerAppKit`.
    public static func ringPanelFrame(centeredAtAppKit centerAppKit: CGPoint) -> CGRect {
        let half = ringPanelSize * 0.5
        return CGRect(
            x: round(centerAppKit.x - half),
            y: round(centerAppKit.y - half),
            width: ringPanelSize,
            height: ringPanelSize
        )
    }

    /// Computes the AppKit frame for `ConfirmActionPillPanel` anchored near `anchorAppKitPoint`
    /// (preferred above the ring; flips below when near the top menu bar), strictly clamped inside
    /// `visibleFrame` so the pill never overlaps the macOS Dock or overflows display bounds.
    public static func pillPanelFrame(
        anchorAppKitPoint: CGPoint,
        pillSize: CGSize,
        visibleFrame: CGRect
    ) -> CGRect {
        let clampedW = min(max(pillMinWidth, pillSize.width), min(pillMaxWidth, max(pillMinWidth, visibleFrame.width - screenEdgeInset * 2.0)))
        let clampedH = max(pillHeight, pillSize.height)
        let panelW = ceil(clampedW + pillPanelPadX * 2.0)
        let panelH = ceil(clampedH + pillPanelPadY * 2.0)

        let minX = visibleFrame.minX + screenEdgeInset
        let maxX = max(minX, visibleFrame.maxX - panelW - screenEdgeInset)
        let idealX = round(anchorAppKitPoint.x - panelW * 0.5)
        let originX = min(max(idealX, minX), maxX)

        let ringHalf = ringDiameter * 0.5
        let aboveY = round(anchorAppKitPoint.y + ringHalf + pillGapFromRing - pillPanelPadY)
        let belowY = round(anchorAppKitPoint.y - ringHalf - pillGapFromRing - panelH + pillPanelPadY)

        let minY = visibleFrame.minY + screenEdgeInset
        let maxY = max(minY, visibleFrame.maxY - panelH - screenEdgeInset)

        let chosenY: CGFloat
        if aboveY <= maxY {
            chosenY = max(aboveY, minY)
        } else if belowY >= minY {
            chosenY = min(belowY, maxY)
        } else {
            chosenY = min(max(aboveY, minY), maxY)
        }

        return CGRect(x: originX, y: chosenY, width: panelW, height: panelH)
    }

    /// Returns the visible pill rect inside `panelFrame` (excluding transparent shadow padding)
    /// converted to AppKit coordinates.
    public static func visiblePillRectAppKit(forPanelFrame panelFrame: CGRect) -> CGRect {
        let inset = panelFrame.insetBy(dx: pillPanelPadX, dy: pillPanelPadY)
        return inset.isNull || inset.isEmpty ? panelFrame : inset
    }
}

// MARK: - Temporary Review Key Capture Policy (Zero Double-Escape Conflict)

public enum ConfirmReviewKeyAction: Equatable, Sendable {
    case passThrough
    case swallowOnly
    case cancel(reviewID: UUID, mode: SkydiveAppSession.ActionReviewMode)
    case approve(reviewID: UUID, mode: SkydiveAppSession.ActionReviewMode, source: String)
}

/// Pure, allocation-free matcher for temporary keyboard shortcuts while a Confirm Review HUD is active:
/// - `Esc` (unmodified) -> cancels BOTH Soft Review and Hard Approval (swallowed; never leaks or fires Double-Escape)
/// - `Tab` (unmodified) -> continues ONLY Soft Review (`.softPacing`); ignored for `.hardApproval`
/// - `⌘↩` (`Command+Return` / `Command+KeypadEnter`) -> approves ONLY Hard Approval (`.hardApproval`); ignored for `.softPacing`
/// - Plain `Return` / synthetic events -> ALWAYS `.passThrough` (NEVER approves!)
public enum ConfirmReviewKeyPolicy {
    public static let escapeKeyCode: CGKeyCode = 53
    public static let tabKeyCode: CGKeyCode = 48
    public static let returnKeyCode: CGKeyCode = 36
    public static let keypadEnterKeyCode: CGKeyCode = 76
    private static let relevantModifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskShift, .maskControl]

    public static func evaluate(
        activeReviewID: UUID?,
        activeMode: SkydiveAppSession.ActionReviewMode?,
        keyCode: CGKeyCode,
        flags: CGEventFlags,
        isAutoRepeat: Bool,
        isSynthetic: Bool
    ) -> ConfirmReviewKeyAction {
        guard !isSynthetic, let reviewID = activeReviewID, let mode = activeMode else {
            return .passThrough
        }
        let mods = flags.intersection(relevantModifiers)

        // Esc (no modifiers): cancel active review immediately.
        if keyCode == escapeKeyCode && mods.isEmpty {
            return isAutoRepeat ? .swallowOnly : .cancel(reviewID: reviewID, mode: mode)
        }

        // Tab (no modifiers): Soft Review early continue ONLY.
        if keyCode == tabKeyCode && mods.isEmpty && mode == .softPacing {
            return isAutoRepeat ? .swallowOnly : .approve(reviewID: reviewID, mode: .softPacing, source: "hotkey_tab")
        }

        // Cmd+Return / Cmd+KeypadEnter: Hard Approval explicit approve ONLY.
        if (keyCode == returnKeyCode || keyCode == keypadEnterKeyCode)
            && mods == .maskCommand
            && mode == .hardApproval {
            return isAutoRepeat ? .swallowOnly : .approve(reviewID: reviewID, mode: .hardApproval, source: "hotkey_cmd_return")
        }

        // Plain Return and all other keys pass through — NEVER count as approval.
        return .passThrough
    }
}

/// Thread-safe lock-protected box so `CGEventTap` can evaluate active review keys synchronously
/// on the tap thread with zero actor hop and zero interference when no review is active.
/// Once an approval/cancel keyDown (`⌘↩`, `Esc`, `Tab`) is consumed, auto-repeat keyDowns for
/// that `keyCode` continue to be swallowed until its matching `keyUp` (or a short safety timeout)
/// so held keys never leak through to the foreground application.
public final class ConfirmReviewKeyInterceptorBox: @unchecked Sendable {
    public static let defaultAutoRepeatSafetyTimeoutSeconds: CFAbsoluteTime = 1.5

    private let lock = NSLock()
    private var activeTarget: (id: UUID, mode: SkydiveAppSession.ActionReviewMode)?
    private var onAction: (@Sendable (ConfirmReviewKeyAction) -> Void)?
    private var onConsumedEscape: (@Sendable () -> Void)?
    private var swallowedUntilKeyUp: [CGKeyCode: CFAbsoluteTime] = [:]
    private let safetyTimeoutSeconds: CFAbsoluteTime

    public init(safetyTimeoutSeconds: CFAbsoluteTime = ConfirmReviewKeyInterceptorBox.defaultAutoRepeatSafetyTimeoutSeconds) {
        self.safetyTimeoutSeconds = max(0.05, safetyTimeoutSeconds)
    }

    public func setOnConsumedEscape(_ callback: (@Sendable () -> Void)?) {
        lock.withLock { onConsumedEscape = callback }
    }

    public func setActiveReview(
        id: UUID?,
        mode: SkydiveAppSession.ActionReviewMode?,
        onAction: (@Sendable (ConfirmReviewKeyAction) -> Void)? = nil
    ) {
        lock.withLock {
            if let id, let mode {
                activeTarget = (id, mode)
                if let onAction { self.onAction = onAction }
            } else {
                activeTarget = nil
            }
        }
    }

    public func clear() {
        lock.withLock {
            activeTarget = nil
        }
    }

    /// Synchronous keyDown interceptor suitable for `GlobalHotKeyManager.setKeyDownInterceptor`.
    /// Returns `true` when the key event was consumed by the active review HUD (or is an
    /// auto-repeat tail of a just-consumed review shortcut awaiting `keyUp`).
    public func handleKeyDown(
        keyCode: CGKeyCode,
        flags: CGEventFlags,
        isAutoRepeat: Bool,
        isSynthetic: Bool,
        now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) -> Bool {
        guard !isSynthetic else { return false }

        let (swallowedRepeat, target, callback, escapeHook) = lock.withLock {
            () -> (Bool, (id: UUID, mode: SkydiveAppSession.ActionReviewMode)?, (@Sendable (ConfirmReviewKeyAction) -> Void)?, (@Sendable () -> Void)?) in
            swallowedUntilKeyUp = swallowedUntilKeyUp.filter { $0.value >= now }
            if isAutoRepeat, let expiry = swallowedUntilKeyUp[keyCode], now <= expiry {
                // Refresh the lost-keyUp safety deadline on every swallowed auto-repeat so sustained
                // holds (>1.5s) never leak to the foreground app, while silence >1.5s still recovers.
                swallowedUntilKeyUp[keyCode] = now + safetyTimeoutSeconds
                return (true, nil, nil, nil)
            }
            if !isAutoRepeat {
                swallowedUntilKeyUp.removeValue(forKey: keyCode)
            }
            return (false, activeTarget, onAction, onConsumedEscape)
        }
        if swallowedRepeat {
            return true
        }

        let action = ConfirmReviewKeyPolicy.evaluate(
            activeReviewID: target?.id,
            activeMode: target?.mode,
            keyCode: keyCode,
            flags: flags,
            isAutoRepeat: isAutoRepeat,
            isSynthetic: isSynthetic
        )
        switch action {
        case .passThrough:
            return false
        case .swallowOnly:
            return true
        case .cancel, .approve:
            // Clear active target synchronously AND latch keyCode until matching keyUp (or safety timeout)
            // so held ⌘↩ / Esc / Tab auto-repeats NEVER leak into the foreground app!
            lock.withLock {
                if activeTarget?.id == target?.id {
                    activeTarget = nil
                }
                swallowedUntilKeyUp[keyCode] = now + safetyTimeoutSeconds
            }
            if keyCode == ConfirmReviewKeyPolicy.escapeKeyCode {
                escapeHook?()
            }
            if let callback {
                DispatchQueue.main.async {
                    callback(action)
                }
            }
            return true
        }
    }

    /// Releases the auto-repeat swallow latch when the user releases the consumed key.
    /// Returns `true` when this `keyUp` matched a previously swallowed review shortcut.
    @discardableResult
    public func handleKeyUp(
        keyCode: CGKeyCode,
        isSynthetic: Bool = false,
        now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) -> Bool {
        guard !isSynthetic else { return false }
        return lock.withLock {
            swallowedUntilKeyUp = swallowedUntilKeyUp.filter { $0.value >= now }
            return swallowedUntilKeyUp.removeValue(forKey: keyCode) != nil
        }
    }
}

// MARK: - Dedicated Leaf Observable (Zero `AppState.objectWillChange` Fanout)

@MainActor
final class ConfirmReviewHUDModel: ObservableObject {
    @Published var review: SkydiveAppSession.PendingConfirmReview?
    @Published var remainingFraction: Double = 1.0
    @Published var remainingSecondsLabel: String = ""

    var onApprove: ((UUID, String) -> Void)?
    var onCancel: ((UUID, String) -> Void)?

    func updateCountdown(nowMonotonic: Double) {
        guard let review else {
            remainingFraction = 0.0
            remainingSecondsLabel = ""
            return
        }
        let totalSeconds = max(0.001, review.durationMs / 1000.0)
        let remaining = max(0.0, review.deadlineMonotonic - nowMonotonic)
        remainingFraction = min(1.0, max(0.0, remaining / totalSeconds))
        remainingSecondsLabel = String(format: "%.1fs", remaining)
    }
}

// MARK: - SwiftUI Liquid Glass Views

/// 52pt hollow countdown ring anchored at target `(X,Y)` with 0pt center occlusion.
private struct ConfirmTargetRingView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: ConfirmReviewHUDModel

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let isHard = (model.review?.mode == .hardApproval)
        let accent = isHard ? palette.accentCoral : palette.accentAmber

        ZStack {
            // Translucent outer track — strictly stroked, zero center fill so target text stays 100% readable.
            Circle()
                .stroke(
                    accent.opacity(palette.isDark ? 0.24 : 0.28),
                    lineWidth: ConfirmReviewHUDLayout.ringStrokeWidth
                )
                .frame(
                    width: ConfirmReviewHUDLayout.ringDiameter,
                    height: ConfirmReviewHUDLayout.ringDiameter
                )

            // Crisp countdown progress arc (3pt amber/coral stroke, 0pt center occlusion).
            Circle()
                .trim(from: 0.0, to: CGFloat(max(0.0, min(1.0, model.remainingFraction))))
                .stroke(
                    accent,
                    style: StrokeStyle(
                        lineWidth: ConfirmReviewHUDLayout.ringStrokeWidth,
                        lineCap: .round
                    )
                )
                .rotationEffect(.degrees(-90))
                .frame(
                    width: ConfirmReviewHUDLayout.ringDiameter,
                    height: ConfirmReviewHUDLayout.ringDiameter
                )
                .shadow(color: accent.opacity(0.45), radius: 4, x: 0, y: 0)
        }
        .frame(
            width: ConfirmReviewHUDLayout.ringPanelSize,
            height: ConfirmReviewHUDLayout.ringPanelSize
        )
        .background(Color.clear)
    }
}

/// Non-activating Liquid Glass approval/review pill anchored cleanly near `(X,Y)`.
private struct ConfirmActionPillView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: ConfirmReviewHUDModel

    var body: some View {
        let palette = GlassPalette(colorScheme)
        if let review = model.review {
            let isHard = (review.mode == .hardApproval)
            let accent = isHard ? palette.accentCoral : palette.accentAmber
            let summaryText = resolvedSummaryText(for: review)

            HStack(spacing: 10) {
                Circle()
                    .fill(accent)
                    .frame(width: 8, height: 8)
                    .shadow(color: accent.opacity(0.55), radius: 3)

                Text(summaryText)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(palette.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let ax = resolvedDistinctAXBadge(for: review, summary: summaryText) {
                    Text(ax)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(palette.secondaryText)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule().fill(palette.controlFill)
                        )
                }

                if !model.remainingSecondsLabel.isEmpty {
                    Text(model.remainingSecondsLabel)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(palette.secondaryText)
                        .fixedSize()
                }

                Spacer(minLength: 4)

                // Cancel button (both Soft Review & Hard Approval)
                Button(action: {
                    model.onCancel?(review.id, "hud_cancel")
                }) {
                    Text("取消 Esc")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(palette.primaryText)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(
                            Capsule()
                                .fill(palette.controlFill)
                                .overlay(
                                    Capsule().strokeBorder(palette.controlBorder, lineWidth: 0.75)
                                )
                        )
                }
                .buttonStyle(ComposerPressButtonStyle())
                .fixedSize()

                // Primary action button (mode-specific semantics!)
                if isHard {
                    let approveTitle = review.isPaymentOrHighTrustBoundary
                        ? "在业务应用中批准 ⌘↩"
                        : "确认执行 ⌘↩"
                    Button(action: {
                        model.onApprove?(review.id, "hud_approve")
                    }) {
                        Text(approveTitle)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.white)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                Capsule()
                                    .fill(accent)
                            )
                    }
                    .buttonStyle(ComposerPressButtonStyle())
                    .fixedSize()
                } else {
                    Button(action: {
                        model.onApprove?(review.id, "hud_continue")
                    }) {
                        Text("继续 Tab")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(palette.isDark ? Color.black.opacity(0.90) : Color.white)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                Capsule()
                                    .fill(accent)
                            )
                    }
                    .buttonStyle(ComposerPressButtonStyle())
                    .fixedSize()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minWidth: ConfirmReviewHUDLayout.pillMinWidth, maxWidth: ConfirmReviewHUDLayout.pillMaxWidth)
            .skydiveLiquidGlass(
                cornerRadius: 18,
                tint: nil,
                clearStyle: false,
                interactive: true,
                focusRing: false,
                includeShadow: true,
                lightweightNativeVeil: true
            )
            .padding(.horizontal, ConfirmReviewHUDLayout.pillPanelPadX)
            .padding(.vertical, ConfirmReviewHUDLayout.pillPanelPadY)
        } else {
            Color.clear
                .frame(width: 1, height: 1)
        }
    }

    private func resolvedSummaryText(for review: SkydiveAppSession.PendingConfirmReview) -> String {
        let trimmed = review.actionSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return review.mode == .hardApproval ? "确认执行高风险操作" : "准备操作 · Tab 继续 / Esc 取消"
    }

    private func resolvedDistinctAXBadge(
        for review: SkydiveAppSession.PendingConfirmReview,
        summary: String
    ) -> String? {
        guard let raw = review.axLabelBestEffort?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              !summary.contains(raw) else {
            return nil
        }
        return String(raw.prefix(24))
    }
}

// MARK: - Dual-Layer Non-Activating Liquid Glass HUD Controller

/// Manages the dual-layer non-activating Liquid Glass Confirm HUD:
/// 1. `ConfirmTargetRingPanel`: click-through (`ignoresMouseEvents = true`) 52pt hollow countdown ring at `(X,Y)`.
/// 2. `ConfirmActionPillPanel`: non-activating interactive pill (`canBecomeKey = false`), clamped inside
///    display `visibleFrame` (Dock-safe) and dynamically registered/unregistered in `SkydiveOwnWindowRegistry`
///    so clicking Approve/Cancel never triggers physical takeover in `AgentCursorView` / `PhysicalInputMonitor`.
@MainActor
public final class ConfirmReviewHUDController {
    private let config: EnvConfig
    private let ownWindowRegistry: SkydiveOwnWindowRegistry
    private let model = ConfirmReviewHUDModel()
    private var ringPanel: ConfirmTargetRingPanel?
    private var pillPanel: ConfirmActionPillPanel?
    private var pillHost: NSHostingView<ConfirmActionPillView>?
    private var countdownTimer: Timer?
    private var pillWillCloseObserver: NSObjectProtocol?
    private var pillFrameChangeObserver: NSObjectProtocol?
    private var _isVisible: Bool = false
    private var _registeredPillRectCG: CGRect?

    public var isVisible: Bool { _isVisible }
    public var ringPanelForTesting: ConfirmTargetRingPanel { ensurePanels().ring }
    public var pillPanelForTesting: ConfirmActionPillPanel { ensurePanels().pill }
    public var activeReviewForTesting: SkydiveAppSession.PendingConfirmReview? { model.review }
    public var registeredPillRectCGForTesting: CGRect? { _registeredPillRectCG }

    public init(
        config: EnvConfig = .shared,
        ownWindowRegistry: SkydiveOwnWindowRegistry = .shared
    ) {
        self.config = config
        self.ownWindowRegistry = ownWindowRegistry
    }

    @discardableResult
    private func ensurePanels() -> (ring: ConfirmTargetRingPanel, pill: ConfirmActionPillPanel, host: NSHostingView<ConfirmActionPillView>) {
        if let ring = ringPanel, let pill = pillPanel, let host = pillHost {
            return (ring, pill, host)
        }

        let ring = ConfirmTargetRingPanel(
            contentRect: CGRect(x: 0, y: 0, width: ConfirmReviewHUDLayout.ringPanelSize, height: ConfirmReviewHUDLayout.ringPanelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        Self.configurePanel(
            ring,
            level: resolveOverlayWindowLevel(NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)),
            ignoresMouseEvents: true,
            config: config
        )
        let ringHost = NSHostingView(rootView: ConfirmTargetRingView(model: model))
        ringHost.wantsLayer = true
        ringHost.layer?.backgroundColor = NSColor.clear.cgColor
        ring.contentView = ringHost
        self.ringPanel = ring

        let pill = ConfirmActionPillPanel(
            contentRect: CGRect(x: 0, y: 0, width: 320, height: 70),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        Self.configurePanel(
            pill,
            level: resolveOverlayWindowLevel(NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 3)),
            ignoresMouseEvents: false,
            config: config
        )
        let pillHosting = NSHostingView(rootView: ConfirmActionPillView(model: model))
        pillHosting.wantsLayer = true
        pillHosting.layer?.backgroundColor = NSColor.clear.cgColor
        pill.contentView = pillHosting
        self.pillPanel = pill
        self.pillHost = pillHosting

        let ownerID = ObjectIdentifier(self)
        let registry = ownWindowRegistry
        pillWillCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: pill,
            queue: .main
        ) { _ in
            registry.unregisterAll(for: ownerID)
        }
        pillFrameChangeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification,
            object: pill,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncOwnWindowRegistration()
            }
        }
        return (ring, pill, pillHosting)
    }

    deinit {
        if let obs = pillWillCloseObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let obs = pillFrameChangeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        ownWindowRegistry.unregisterAll(for: ObjectIdentifier(self))
        countdownTimer?.invalidate()
        let ringRef = ringPanel
        let pillRef = pillPanel
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                ringRef?.orderOut(nil)
                pillRef?.orderOut(nil)
            }
        } else {
            DispatchQueue.main.async {
                ringRef?.orderOut(nil)
                pillRef?.orderOut(nil)
            }
        }
    }

    /// Displays the dual-layer Liquid Glass Confirm HUD anchored at `review.screenPoint` (CG global coordinates).
    public func present(
        review: SkydiveAppSession.PendingConfirmReview,
        nowMonotonic: Double = ProcessInfo.processInfo.systemUptime,
        onApprove: @escaping (UUID, String) -> Void,
        onCancel: @escaping (UUID, String) -> Void
    ) {
        let panels = ensurePanels()
        model.onApprove = onApprove
        model.onCancel = onCancel
        model.review = review
        model.updateCountdown(nowMonotonic: nowMonotonic)

        positionPanels(for: review.screenPoint)
        orderOverlayPanelFront(panels.ring)
        orderOverlayPanelFront(panels.pill)
        _isVisible = true
        syncOwnWindowRegistration()
        schedulePostLayoutResync(reviewID: review.id, screenPoint: review.screenPoint)
        startCountdownTimer()
    }

    /// Enriches the visible HUD pill with a best-effort ≤15ms AX label when the same review is still active.
    public func updateAXLabel(_ label: String, for reviewID: UUID) {
        guard var current = model.review, current.id == reviewID else { return }
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, current.axLabelBestEffort != trimmed else { return }
        current.axLabelBestEffort = trimmed
        model.review = current
        if _isVisible {
            positionPanels(for: current.screenPoint)
            syncOwnWindowRegistration()
            schedulePostLayoutResync(reviewID: reviewID, screenPoint: current.screenPoint)
        }
    }

    /// Hides both panels, stops the countdown timer, and unregisters `ConfirmActionPillPanel`
    /// immediately from `SkydiveOwnWindowRegistry`.
    public func dismiss() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        _isVisible = false
        _registeredPillRectCG = nil
        model.review = nil
        model.onApprove = nil
        model.onCancel = nil
        ownWindowRegistry.unregisterAll(for: ObjectIdentifier(self))
        ringPanel?.orderOut(nil)
        pillPanel?.orderOut(nil)
    }

    /// Triggers the HUD Approve/Continue button callback directly in unit tests without stealing focus.
    @discardableResult
    public func triggerApproveButtonForTesting() -> Bool {
        guard _isVisible, let review = model.review else { return false }
        let source = (review.mode == .hardApproval) ? "hud_approve" : "hud_continue"
        model.onApprove?(review.id, source)
        return true
    }

    /// Triggers the HUD Cancel button callback directly in unit tests without stealing focus.
    @discardableResult
    public func triggerCancelButtonForTesting() -> Bool {
        guard _isVisible, let review = model.review else { return false }
        model.onCancel?(review.id, "hud_cancel")
        return true
    }

    private func positionPanels(for cgPoint: CGPoint) {
        let panels = ensurePanels()
        let appKitCenter = cgPointToAppKit(cgPoint)
        let ringFrame = ConfirmReviewHUDLayout.ringPanelFrame(centeredAtAppKit: appKitCenter)
        panels.ring.setFrame(ringFrame, display: true)

        let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(appKitCenter) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visibleFrame = targetScreen?.visibleFrame ?? CGRect(x: 0, y: 40, width: 1440, height: 860)

        panels.host.invalidateIntrinsicContentSize()
        panels.host.layoutSubtreeIfNeeded()
        let fitting = panels.host.fittingSize
        let intrinsic = panels.host.intrinsicContentSize
        let measuredW = max(fitting.width, intrinsic.width.isFinite ? intrinsic.width : 0)
        let measuredH = max(fitting.height, intrinsic.height.isFinite ? intrinsic.height : 0)
        let pillContentSize = CGSize(
            width: max(ConfirmReviewHUDLayout.pillMinWidth, measuredW - ConfirmReviewHUDLayout.pillPanelPadX * 2.0),
            height: max(ConfirmReviewHUDLayout.pillHeight, measuredH - ConfirmReviewHUDLayout.pillPanelPadY * 2.0)
        )
        let pillFrame = ConfirmReviewHUDLayout.pillPanelFrame(
            anchorAppKitPoint: appKitCenter,
            pillSize: pillContentSize,
            visibleFrame: visibleFrame
        )
        panels.pill.setFrame(pillFrame, display: true)
    }

    private func schedulePostLayoutResync(reviewID: UUID, screenPoint: CGPoint) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self._isVisible, self.model.review?.id == reviewID else { return }
            self.positionPanels(for: screenPoint)
            self.syncOwnWindowRegistration()
        }
    }

    private func syncOwnWindowRegistration() {
        guard _isVisible, let pill = pillPanel, pill.windowNumber > 0 else {
            _registeredPillRectCG = nil
            ownWindowRegistry.unregisterAll(for: ObjectIdentifier(self))
            return
        }
        let visibleAppKit = ConfirmReviewHUDLayout.visiblePillRectAppKit(forPanelFrame: pill.frame)
        let visibleCG = appKitRectToCG(visibleAppKit)
        _registeredPillRectCG = visibleCG
        ownWindowRegistry.setWindows(
            [.init(windowNumber: pill.windowNumber, screenRectCG: visibleCG)],
            for: ObjectIdentifier(self)
        )
    }

    private func startCountdownTimer() {
        countdownTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self._isVisible else {
                    self?.countdownTimer?.invalidate()
                    self?.countdownTimer = nil
                    return
                }
                self.model.updateCountdown(nowMonotonic: ProcessInfo.processInfo.systemUptime)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        countdownTimer = timer
    }

    private static func configurePanel(
        _ panel: NSPanel,
        level: NSWindow.Level,
        ignoresMouseEvents: Bool,
        config: EnvConfig
    ) {
        panel.appearance = nil
        panel.level = level
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.ignoresMouseEvents = ignoresMouseEvents
        panel.acceptsMouseMovedEvents = !ignoresMouseEvents
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        applyOverlaySharingType(to: panel, config: config)
    }
}
