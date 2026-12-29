import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// macOS Dock guard + emergency-stop bridge + security policy checks
/// aligned with original Skydive (`SkydiveActions`), retaining `ActionGate` compatibility.
public enum SkydiveActions {

    /// Destructive keyboard shortcuts blocked by default safety policy.
    public static let blockedShortcutPatterns: Set<String> = [
        "cmd+option+esc",
        "cmd+ctrl+q",
        "ctrl+eject",
        "cmd+option+eject",
        "cmd+option+ctrl+eject"
    ]

    /// Evaluates local safety policy for a `SkydiveAppEvent.Command` before execution.
    /// Returns a human-readable block reason or `nil` when allowed.
    public static func evaluateSafetyPolicy(
        for command: SkydiveAppEvent.Command,
        screenPoint: CGPoint? = nil,
        blockDockClicks: Bool = false,
        dockCheck: ((CGPoint) -> Bool)? = nil,
        frontmostApp: AppIdentity? = nil,
        qaSandboxPolicy: QASandboxPolicy = .shared
    ) -> String? {
        if let qaBlock = qaSandboxPolicy.evaluate(
            command: command,
            frontmostApp: frontmostApp,
            screenPoint: screenPoint
        ) {
            return qaBlock
        }
        if command.kind == .press, let key = command.keyToken {
            let tokens = key
                .lowercased()
                .split(separator: "+")
                .map { raw -> String in
                    let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    switch t {
                    case "command", "cmd", "meta", "super": return "cmd"
                    case "option", "opt", "alt": return "option"
                    case "control", "ctrl": return "ctrl"
                    case "escape", "esc": return "esc"
                    default: return t
                    }
                }
            let normalized = tokens.joined(separator: "+")
            let normalizedSet = Set(tokens)
            let isBlocked = blockedShortcutPatterns.contains(normalized) ||
                blockedShortcutPatterns.contains(where: { pattern in
                    let patternTokens = Set(pattern.split(separator: "+").map(String.init))
                    return patternTokens.count == tokens.count && patternTokens == normalizedSet
                })
            if isBlocked {
                return "Shortcut '\(key)' is blocked by safety policy."
            }
        }
        if blockDockClicks, command.kind == .click, let pt = screenPoint,
           dockCheck?(pt) ?? ActionGate.shouldBlockLiveDockClick(pt) {
            return "Target coordinate falls inside the macOS system Dock."
        }
        return nil
    }
}

/// macOS Dock guard and double-Esc detector.
public final class ActionGate: @unchecked Sendable {
    public static let shared = ActionGate()

    public var escapeDetector: DoubleEscapeDetector { PhysicalInputMonitor.shared.escapeDetector }
    public var currentGeneration: UInt64 { 0 }

    public init() {}

    public func resetEmergencyStop() { PhysicalInputMonitor.shared.reset() }

    public static func captureActiveWindowSnapshot(pid: pid_t? = nil) -> WindowSnapshot? {
        _ = pid
        return nil
    }

    public struct ScreenMetrics: Equatable, Sendable {
        public let frame: CGRect
        public let visibleFrame: CGRect
        public init(frame: CGRect, visibleFrame: CGRect) {
            self.frame = frame
            self.visibleFrame = visibleFrame
        }
    }

    public static func targetsSystemChrome(_ query: String) -> Bool {
        let q = query.lowercased()
        let keywords = [
            "dock", "程序坞", "desktop", "桌面", "menu bar", "menubar", "菜单栏",
            "status bar", "状态栏", "control center", "控制中心", "spotlight",
            "apple menu", "notification center", "通知中心"
        ]
        return keywords.contains { q.contains($0) }
    }

    public static func appKitRectToCG(_ rect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryScreenHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    public static func isPointInSystemDock(
        _ screenPoint: CGPoint,
        screenFrame: CGRect,
        visibleFrame: CGRect,
        primaryScreenHeight: CGFloat? = nil
    ) -> Bool {
        guard screenFrame.width > 0, screenFrame.height > 0 else { return false }
        let refHeight = primaryScreenHeight ?? screenFrame.maxY
        let screenCG = appKitRectToCG(screenFrame, primaryScreenHeight: refHeight)
        let visibleCG = appKitRectToCG(visibleFrame, primaryScreenHeight: refHeight)

        guard screenPoint.x >= screenCG.minX, screenPoint.x <= screenCG.maxX,
              screenPoint.y >= screenCG.minY, screenPoint.y <= screenCG.maxY else {
            return false
        }
        let threshold: CGFloat = 2.0
        if (visibleCG.minY - screenCG.minY) >= threshold && screenPoint.y < visibleCG.minY { return false }
        if (screenCG.maxY - visibleCG.maxY) >= threshold && screenPoint.y >= visibleCG.maxY { return true }
        if (visibleCG.minX - screenCG.minX) >= threshold && screenPoint.x < visibleCG.minX { return true }
        if (screenCG.maxX - visibleCG.maxX) >= threshold && screenPoint.x >= visibleCG.maxX { return true }
        return false
    }

    public static func isPointInSystemDock(_ screenPoint: CGPoint, screens: [ScreenMetrics]) -> Bool {
        guard !screens.isEmpty else { return false }
        let primary = screens.first(where: { $0.frame.origin == .zero }) ?? screens[0]
        let primaryHeight = primary.frame.height
        for s in screens {
            let cg = appKitRectToCG(s.frame, primaryScreenHeight: primaryHeight)
            if screenPoint.x >= cg.minX, screenPoint.x <= cg.maxX,
               screenPoint.y >= cg.minY, screenPoint.y <= cg.maxY {
                return isPointInSystemDock(screenPoint, screenFrame: s.frame, visibleFrame: s.visibleFrame, primaryScreenHeight: primaryHeight)
            }
        }
        return false
    }

    public static func isPointInLiveSystemDock(_ screenPoint: CGPoint) -> Bool {
        let metrics: [ScreenMetrics] = VirtualInput.runOnMainSync {
            NSScreen.screens.map { ScreenMetrics(frame: $0.frame, visibleFrame: $0.visibleFrame) }
        }
        return isPointInSystemDock(screenPoint, screens: metrics)
    }

    /// A revealed auto-hidden Dock may have no reserved strip. Conversely, the strip alone
    /// cannot distinguish application icons from Trash, stacks, spacers or empty space.
    static func shouldBlockDockClick(
        _ point: CGPoint,
        inDockStrip: Bool,
        ownerBundleID: String?,
        hit: (any UIElementProtocol)?
    ) -> Bool {
        guard ownerBundleID == "com.apple.dock" else { return inDockStrip }
        guard let hit, hit.role == kAXDockItemRole, hit.subrole == kAXApplicationDockItemSubrole,
              let frame = hit.frame, frame.contains(point) else { return true }
        return false
    }

    static func shouldBlockLiveDockClick(_ point: CGPoint) -> Bool {
        let inDockStrip = isPointInLiveSystemDock(point)
        func missingHit() -> Bool {
            // AX can time out while an auto-hidden Dock is animating. Window ownership
            // may still prove this is Dock space, but cannot authorize an icon click.
            guard !inDockStrip, let pid = ActionSafetyPolicy.topmostWindowOwnerPID(at: point) else { return inDockStrip }
            return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.dock"
        }
        guard AXIsProcessTrusted() else { return missingHit() }
        // Hit-test the topmost element at the actual click, never a cached list of Dock icons.
        let timeout: Float = 0.025
        let element = SecureInputFocus.withSystemWideAXElement(timeout: timeout) { root -> AXUIElement? in
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &hit) == .success else {
                return nil
            }
            return hit
        }
        var pid: pid_t = 0
        guard let element, AXUIElementGetPid(element, &pid) == .success, pid > 0,
              let owner = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return missingHit() }
        AXUIElementSetMessagingTimeout(element, timeout)
        return shouldBlockDockClick(
            point,
            inDockStrip: inDockStrip,
            ownerBundleID: owner,
            hit: LiveAXUIElement(element)
        )
    }
}
