import CoreGraphics
import Foundation

public enum AccessibilityRoleKind: String, Codable, Equatable, Sendable {
    case window
    case button
    case textInput
    case staticText
    case link
    case menu
    case menuItem
    case list
    case tab
    case checkbox
    case slider
    case image
    case group
    case other

    public static func classify(role: String, subrole: String? = nil) -> AccessibilityRoleKind {
        switch role {
        case "AXWindow", "AXSheet", "AXDialog": return .window
        case "AXButton", "AXPopUpButton", "AXMenuButton": return .button
        case "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField": return .textInput
        case "AXStaticText": return .staticText
        case "AXLink": return .link
        case "AXMenu", "AXMenuBar": return .menu
        case "AXMenuItem", "AXMenuBarItem": return .menuItem
        case "AXList", "AXOutline", "AXTable", "AXRow": return .list
        case "AXTabGroup", "AXRadioButton":
            return subrole == "AXTabButton" ? .tab : .checkbox
        case "AXCheckBox", "AXSwitch": return .checkbox
        case "AXSlider", "AXIncrementor": return .slider
        case "AXImage": return .image
        case "AXGroup", "AXScrollArea", "AXSplitGroup", "AXToolbar", "AXWebArea": return .group
        default: return .other
        }
    }
}

public enum AccessibilityPresentationAction: String, Codable, Equatable, Sendable {
    case press = "AXPress"
    case confirm = "AXConfirm"
    case cancel = "AXCancel"
    case showMenu = "AXShowMenu"
    case pick = "AXPick"
    case increment = "AXIncrement"
    case decrement = "AXDecrement"

    public init?(rawAXAction: String) {
        self.init(rawValue: rawAXAction)
    }
}

public enum AccessibilityPresentationValue: Equatable, Sendable {
    case text(String)
    case bool(Bool)
    case number(Double)

    public var rendered: String {
        switch self {
        case .text(let s): return "\"\(s)\""
        case .bool(let b): return b ? "true" : "false"
        case .number(let n): return String(format: "%.2f", n)
        }
    }
}

public struct AccessibilityNode: Equatable, Sendable {
    public let id: String
    public let role: String
    public let roleKind: AccessibilityRoleKind
    public let title: String?
    public let descriptionText: String?
    public let identifier: String?
    public let value: AccessibilityPresentationValue?
    public let selectedText: String?
    public let isEnabled: Bool
    public let isFocused: Bool
    public let frame: CGRect?
    public let actions: [AccessibilityPresentationAction]
    public let children: [AccessibilityNode]

    public init(
        id: String,
        role: String,
        roleKind: AccessibilityRoleKind,
        title: String? = nil,
        descriptionText: String? = nil,
        identifier: String? = nil,
        value: AccessibilityPresentationValue? = nil,
        selectedText: String? = nil,
        isEnabled: Bool = true,
        isFocused: Bool = false,
        frame: CGRect? = nil,
        actions: [AccessibilityPresentationAction] = [],
        children: [AccessibilityNode] = []
    ) {
        self.id = id
        self.role = role
        self.roleKind = roleKind
        self.title = title
        self.descriptionText = descriptionText
        self.identifier = identifier
        self.value = value
        self.selectedText = selectedText
        self.isEnabled = isEnabled
        self.isFocused = isFocused
        self.frame = frame
        self.actions = actions
        self.children = children
    }

    public var displayLabel: String? {
        title ?? descriptionText ?? identifier
    }

    /// Stable structural signature for diffing across snapshots.
    public var structuralSignature: String {
        let label = displayLabel ?? ""
        let val = value?.rendered ?? ""
        let focused = isFocused ? "*" : ""
        let framePart: String
        if let f = frame {
            framePart = "@\(Int(f.origin.x)),\(Int(f.origin.y)),\(Int(f.width))x\(Int(f.height))"
        } else {
            framePart = ""
        }
        return "\(role)\(focused)|\(label)|\(val)\(framePart)"
    }
}

public struct LMReadableElement: Equatable, Sendable {
    public let role: String
    public let label: String
    public let value: String?
    public let frame: CGRect?
    public let isFocused: Bool

    public init(role: String, label: String, value: String? = nil, frame: CGRect? = nil, isFocused: Bool = false) {
        self.role = role
        self.label = label
        self.value = value
        self.frame = frame
        self.isFocused = isFocused
    }
}

public struct VirtualCursor: Equatable, Sendable {
    public var focusedNodeID: String?
    public var frame: CGRect?

    public init(focusedNodeID: String? = nil, frame: CGRect? = nil) {
        self.focusedNodeID = focusedNodeID
        self.frame = frame
    }
}

public struct AccessibilityDifferenceLineBudgetExceeded: Error, Equatable, LocalizedError, Sendable {
    public let actualLines: Int
    public let budget: Int

    public init(actualLines: Int, budget: Int) {
        self.actualLines = actualLines
        self.budget = budget
    }

    public var errorDescription: String? {
        "Accessibility diff exceeded line budget (\(actualLines) > \(budget))."
    }
}

/// Renders macOS AX trees into compact LM-readable text and computes budgeted diffs across turns
/// (`AccessibilityTreePresentation`), powering both `inspect` and Tier 2 focused context.
public final class AccessibilityTreePresentation: @unchecked Sendable {
    private let lock = NSLock()
    private var previousSnapshot: UIElementTreeTransaction.Snapshot?
    private var previousRenderedLines: [String] = []
    public let defaultLineBudget: Int

    public init(defaultLineBudget: Int = 120) {
        self.defaultLineBudget = max(10, defaultLineBudget)
    }

    public func reset() {
        lock.withLock {
            previousSnapshot = nil
            previousRenderedLines = []
        }
    }

    /// Formats a snapshot as indented LM-readable lines (filtering empty structural noise).
    public static func renderLines(from snapshot: UIElementTreeTransaction.Snapshot, maxLines: Int = 200) -> [String] {
        var lines: [String] = []
        var header = "App: \(snapshot.appName)"
        if let win = snapshot.windowTitle, !win.isEmpty {
            header += " — Window: \"\(win)\""
        }
        lines.append(header)

        if let focused = snapshot.focusedElement {
            var focusLine = "Focused: \(focused.role)"
            if let t = focused.title, !t.isEmpty { focusLine += " \"\(t)\"" }
            if let v = focused.value, !v.isEmpty { focusLine += " value=\"\(v)\"" }
            if let sel = focused.selectedText, !sel.isEmpty { focusLine += " selected=\"\(sel)\"" }
            lines.append(focusLine)
        }

        guard let root = snapshot.rootNode else { return lines }

        func emit(_ node: AccessibilityNode, indent: Int) {
            guard lines.count < maxLines else { return }
            let informative = node.displayLabel != nil
                || node.value != nil
                || node.isFocused
                || !node.actions.isEmpty
                || node.roleKind == .window
                || node.roleKind == .button
                || node.roleKind == .textInput
                || node.roleKind == .link

            if informative {
                let pad = String(repeating: "  ", count: min(indent, 8))
                var parts: [String] = [node.role]
                if node.isFocused { parts.append("[focused]") }
                if !node.isEnabled { parts.append("[disabled]") }
                if let lbl = node.displayLabel { parts.append("\"\(lbl)\"") }
                if let val = node.value { parts.append("val=\(val.rendered)") }
                if let f = node.frame {
                    parts.append("(\(Int(f.origin.x)),\(Int(f.origin.y)),\(Int(f.width))x\(Int(f.height)))")
                }
                lines.append("\(pad)- \(parts.joined(separator: " "))")
            }

            let nextIndent = informative ? indent + 1 : indent
            for child in node.children {
                if lines.count >= maxLines { break }
                emit(child, indent: nextIndent)
            }
        }

        emit(root, indent: 0)
        if snapshot.truncated || lines.count >= maxLines {
            lines.append("... (truncated, nodes=\(snapshot.nodeCount))")
        }
        return lines
    }

    /// Computes a line diff between two rendered snapshots; throws `AccessibilityDifferenceLineBudgetExceeded` if over budget.
    public static func diffLines(
        previous: [String],
        current: [String],
        lineBudget: Int
    ) throws -> [String] {
        let prevSet = Set(previous)
        let currSet = Set(current)

        var diff: [String] = []
        for line in previous where !currSet.contains(line) {
            diff.append("- \(line)")
        }
        for line in current where !prevSet.contains(line) {
            diff.append("+ \(line)")
        }

        if diff.count > lineBudget {
            throw AccessibilityDifferenceLineBudgetExceeded(actualLines: diff.count, budget: lineBudget)
        }
        return diff
    }

    /// Presents the latest snapshot for `inspect`: returns full tree on first call or app switch,
    /// and a budgeted diff (falling back to compact summary when over budget) on subsequent calls.
    public func present(snapshot: UIElementTreeTransaction.Snapshot, lineBudget: Int? = nil) -> String {
        let budget = lineBudget ?? defaultLineBudget
        let rendered = Self.renderLines(from: snapshot, maxLines: budget)

        let (prevSnap, prevLines) = lock.withLock { () -> (UIElementTreeTransaction.Snapshot?, [String]) in
            let p = previousSnapshot
            let l = previousRenderedLines
            previousSnapshot = snapshot
            previousRenderedLines = rendered
            return (p, l)
        }

        guard let prevSnap, prevSnap.pid == snapshot.pid, !prevLines.isEmpty else {
            return rendered.joined(separator: "\n")
        }

        do {
            let diff = try Self.diffLines(previous: prevLines, current: rendered, lineBudget: budget)
            if diff.isEmpty {
                return "Accessibility tree unchanged (\(snapshot.appName))."
            }
            return (["Accessibility diff (\(snapshot.appName)):"] + diff).joined(separator: "\n")
        } catch let err as AccessibilityDifferenceLineBudgetExceeded {
            let head = rendered.prefix(max(12, budget / 2))
            return ([
                "Accessibility diff exceeded budget (\(err.actualLines) > \(err.budget)); showing compact snapshot:"
            ] + head).joined(separator: "\n")
        } catch {
            return rendered.joined(separator: "\n")
        }
    }

    /// Produces a compact single-line summary for Tier 2 per-turn context header.
    public static func focusedSummary(from snapshot: UIElementTreeTransaction.Snapshot?) -> String? {
        guard let snap = snapshot else { return nil }
        var parts: [String] = ["\(snap.appName)"]
        if let win = snap.windowTitle, !win.isEmpty {
            parts.append("window=\"\(win)\"")
        }
        if let f = snap.focusedElement {
            var desc = "focused=\(f.role)"
            if let t = f.title, !t.isEmpty { desc += "(\"\(t)\")" }
            if let sel = f.selectedText, !sel.isEmpty { desc += " selection=\"\(sel.prefix(80))\"" }
            parts.append(desc)
        }
        return parts.joined(separator: " | ")
    }

    /// Extracts flat LM-readable interactive elements from a snapshot.
    public static func readableElements(from snapshot: UIElementTreeTransaction.Snapshot, limit: Int = 80) -> [LMReadableElement] {
        guard let root = snapshot.rootNode else { return [] }
        var out: [LMReadableElement] = []
        func visit(_ node: AccessibilityNode) {
            guard out.count < limit else { return }
            if let lbl = node.displayLabel {
                out.append(LMReadableElement(
                    role: node.role,
                    label: lbl,
                    value: node.value?.rendered,
                    frame: node.frame,
                    isFocused: node.isFocused
                ))
            }
            for child in node.children {
                visit(child)
            }
        }
        visit(root)
        return out
    }
}
