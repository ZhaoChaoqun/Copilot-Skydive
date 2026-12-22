import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Protocol abstracting macOS `AXUIElement` nodes so `AccessibilitySupport` can be unit-tested deterministically.
public protocol UIElementProtocol: Sendable {
    var role: String? { get }
    var subrole: String? { get }
    var title: String? { get }
    var descriptionText: String? { get }
    var valueText: String? { get }
    var identifier: String? { get }
    var selectedText: String? { get }
    var isEnabled: Bool { get }
    var isFocused: Bool { get }
    var frame: CGRect? { get }
    var actions: [String] { get }
    var children: [any UIElementProtocol] { get }
}

/// Focused editable text element snapshot (for Tier 2 user context & `inspect`).
public struct EditableTextObject: Equatable, Sendable {
    public let role: String
    public let title: String?
    public let value: String?
    public let selectedText: String?
    public let selectionRange: NSRange?
    public let frame: CGRect?

    public init(
        role: String,
        title: String? = nil,
        value: String? = nil,
        selectedText: String? = nil,
        selectionRange: NSRange? = nil,
        frame: CGRect? = nil
    ) {
        self.role = role
        self.title = title
        self.value = value
        self.selectedText = selectedText
        self.selectionRange = selectionRange
        self.frame = frame
    }
}

/// Accessibility trust probe aligned with original Skydive (`AccessibilityTrust`).
public enum AccessibilityTrust {
    public static func isTrusted(prompt: Bool = false) -> Bool {
        if !prompt {
            return AXIsProcessTrusted()
        }
        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }
}

/// Concrete wrapper around a live `AXUIElement` reading attributes defensively with timeout caps.
public final class LiveAXUIElement: UIElementProtocol, @unchecked Sendable {
    public let element: AXUIElement
    private let maxChildren: Int

    public init(_ element: AXUIElement, maxChildren: Int = 48) {
        self.element = element
        self.maxChildren = maxChildren
    }

    public var role: String? { copyString(kAXRoleAttribute) }
    public var subrole: String? { copyString(kAXSubroleAttribute) }
    public var title: String? { copyString(kAXTitleAttribute) }
    public var descriptionText: String? { copyString(kAXDescriptionAttribute) }
    public var identifier: String? { copyString(kAXIdentifierAttribute) }
    public var selectedText: String? { copyString(kAXSelectedTextAttribute) }

    public var valueText: String? {
        var raw: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &raw)
        guard err == .success, let value = raw else { return nil }
        if let str = value as? String { return str }
        if let num = value as? NSNumber { return num.stringValue }
        return nil
    }

    public var isEnabled: Bool {
        copyBool(kAXEnabledAttribute) ?? true
    }

    public var isFocused: Bool {
        copyBool(kAXFocusedAttribute) ?? false
    }

    public var frame: CGRect? {
        guard let pos = copyPoint(kAXPositionAttribute),
              let size = copySize(kAXSizeAttribute),
              size.width > 0 || size.height > 0 else {
            return nil
        }
        return CGRect(origin: pos, size: size)
    }

    public var actions: [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success,
              let list = names as? [String] else {
            return []
        }
        return list
    }

    public var children: [any UIElementProtocol] {
        var raw: CFArray?
        guard AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, maxChildren, &raw) == .success,
              let list = raw as? [AXUIElement] else {
            return []
        }
        return list.map { LiveAXUIElement($0, maxChildren: maxChildren) }
    }

    private func copyString(_ attr: String) -> String? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &raw) == .success else { return nil }
        return raw as? String
    }

    private func copyBool(_ attr: String) -> Bool? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &raw) == .success else { return nil }
        return (raw as? NSNumber)?.boolValue
    }

    private func copyPoint(_ attr: String) -> CGPoint? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &raw) == .success,
              let ref = raw, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero
        return AXValueGetValue(ref as! AXValue, .cgPoint, &pt) ? pt : nil
    }

    private func copySize(_ attr: String) -> CGSize? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &raw) == .success,
              let ref = raw, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        var sz = CGSize.zero
        return AXValueGetValue(ref as! AXValue, .cgSize, &sz) ? sz : nil
    }
}

/// Deterministic mock element for headless unit testing of `UIElementTreeTransaction` & `AccessibilityTreePresentation`.
public struct MockUIElement: UIElementProtocol, Sendable {
    public var role: String?
    public var subrole: String?
    public var title: String?
    public var descriptionText: String?
    public var valueText: String?
    public var identifier: String?
    public var selectedText: String?
    public var isEnabled: Bool
    public var isFocused: Bool
    public var frame: CGRect?
    public var actions: [String]
    public var children: [any UIElementProtocol]

    public init(
        role: String? = "AXGroup",
        subrole: String? = nil,
        title: String? = nil,
        descriptionText: String? = nil,
        valueText: String? = nil,
        identifier: String? = nil,
        selectedText: String? = nil,
        isEnabled: Bool = true,
        isFocused: Bool = false,
        frame: CGRect? = nil,
        actions: [String] = [],
        children: [any UIElementProtocol] = []
    ) {
        self.role = role
        self.subrole = subrole
        self.title = title
        self.descriptionText = descriptionText
        self.valueText = valueText
        self.identifier = identifier
        self.selectedText = selectedText
        self.isEnabled = isEnabled
        self.isFocused = isFocused
        self.frame = frame
        self.actions = actions
        self.children = children
    }
}

/// Bounded single-transaction snapshot collector for the frontmost external macOS application (`UIElementTreeTransaction`).
public struct UIElementTreeTransaction: Sendable {
    public struct Budget: Equatable, Sendable {
        public var maxDepth: Int
        public var maxNodes: Int
        public var messagingTimeoutSeconds: Float

        public init(maxDepth: Int = 8, maxNodes: Int = 250, messagingTimeoutSeconds: Float = 0.25) {
            self.maxDepth = maxDepth
            self.maxNodes = maxNodes
            self.messagingTimeoutSeconds = messagingTimeoutSeconds
        }
    }

    public struct Snapshot: Equatable, Sendable {
        public let appName: String
        public let bundleID: String
        public let pid: pid_t
        public let windowTitle: String?
        public let focusedElement: EditableTextObject?
        public let rootNode: AccessibilityNode?
        public let nodeCount: Int
        public let truncated: Bool

        public init(
            appName: String,
            bundleID: String,
            pid: pid_t,
            windowTitle: String? = nil,
            focusedElement: EditableTextObject? = nil,
            rootNode: AccessibilityNode? = nil,
            nodeCount: Int = 0,
            truncated: Bool = false
        ) {
            self.appName = appName
            self.bundleID = bundleID
            self.pid = pid
            self.windowTitle = windowTitle
            self.focusedElement = focusedElement
            self.rootNode = rootNode
            self.nodeCount = nodeCount
            self.truncated = truncated
        }
    }

    public let budget: Budget

    public init(budget: Budget = Budget()) {
        self.budget = budget
    }

    /// Captures a bounded snapshot from an arbitrary `UIElementProtocol` root (deterministic / testable).
    public func capture(
        root: any UIElementProtocol,
        appName: String,
        bundleID: String = "",
        pid: pid_t = 0,
        windowTitle: String? = nil,
        focusedElement: EditableTextObject? = nil
    ) -> Snapshot {
        var count = 0
        var truncated = false
        var detectedFocused = focusedElement

        func walk(_ el: any UIElementProtocol, depth: Int) -> AccessibilityNode? {
            if count >= budget.maxNodes {
                truncated = true
                return nil
            }
            count += 1
            let nodeID = "n\(count)"
            let roleStr = el.role ?? "AXUnknown"
            let roleKind = AccessibilityRoleKind.classify(role: roleStr, subrole: el.subrole)

            if detectedFocused == nil && el.isFocused {
                detectedFocused = EditableTextObject(
                    role: roleStr,
                    title: el.title ?? el.descriptionText,
                    value: el.valueText,
                    selectedText: el.selectedText,
                    frame: el.frame
                )
            }

            var childNodes: [AccessibilityNode] = []
            if depth < budget.maxDepth {
                for child in el.children {
                    if count >= budget.maxNodes {
                        truncated = true
                        break
                    }
                    if let built = walk(child, depth: depth + 1) {
                        childNodes.append(built)
                    }
                }
            } else if !el.children.isEmpty {
                truncated = true
            }

            let val: AccessibilityPresentationValue? = el.valueText.flatMap { txt in
                let trimmed = txt.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : AccessibilityPresentationValue.text(String(trimmed.prefix(160)))
            }
            let presActions = el.actions.compactMap { AccessibilityPresentationAction(rawAXAction: $0) }

            return AccessibilityNode(
                id: nodeID,
                role: roleStr,
                roleKind: roleKind,
                title: cleanLabel(el.title),
                descriptionText: cleanLabel(el.descriptionText),
                identifier: cleanLabel(el.identifier),
                value: val,
                selectedText: cleanLabel(el.selectedText),
                isEnabled: el.isEnabled,
                isFocused: el.isFocused,
                frame: el.frame,
                actions: presActions,
                children: childNodes
            )
        }

        let builtRoot = walk(root, depth: 0)
        return Snapshot(
            appName: appName,
            bundleID: bundleID,
            pid: pid,
            windowTitle: windowTitle ?? cleanLabel(root.title),
            focusedElement: detectedFocused,
            rootNode: builtRoot,
            nodeCount: count,
            truncated: truncated
        )
    }

    /// Captures a live snapshot of the frontmost external macOS application using Accessibility APIs.
    public func captureFrontmostLive() -> Snapshot? {
        guard AccessibilityTrust.isTrusted(prompt: false) else { return nil }
        let app = SecureInputFocus.frontmostExternalApp()
        guard app.pid > 0 else { return nil }

        let appElement = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(appElement, budget.messagingTimeoutSeconds)

        var focusedWinRef: CFTypeRef?
        let winErr = AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedWinRef)
        let rootAX: AXUIElement
        if winErr == .success, let ref = focusedWinRef, CFGetTypeID(ref) == AXUIElementGetTypeID() {
            rootAX = ref as! AXUIElement
        } else {
            rootAX = appElement
        }

        var focusedElRef: CFTypeRef?
        var focusedObj: EditableTextObject?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedElRef) == .success,
           let ref = focusedElRef, CFGetTypeID(ref) == AXUIElementGetTypeID() {
            let el = LiveAXUIElement(ref as! AXUIElement, maxChildren: 0)
            focusedObj = EditableTextObject(
                role: el.role ?? "AXUnknown",
                title: el.title ?? el.descriptionText,
                value: el.valueText.map { String($0.prefix(240)) },
                selectedText: el.selectedText.map { String($0.prefix(240)) },
                frame: el.frame
            )
        }

        let liveRoot = LiveAXUIElement(rootAX)
        return capture(
            root: liveRoot,
            appName: app.name,
            bundleID: app.bundleID,
            pid: app.pid,
            windowTitle: liveRoot.title,
            focusedElement: focusedObj
        )
    }

    private func cleanLabel(_ s: String?) -> String? {
        guard let s else { return nil }
        let cleaned = s.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : String(cleaned.prefix(160))
    }
}
