import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

/// Lightweight snapshot returned by a non-blocking `AXUIElementCopyElementAtPosition` hit-test.
public struct ActionSafetyAXHit: Equatable, Sendable {
    public let role: String?
    public let title: String?
    public let descriptionText: String?

    public init(role: String? = nil, title: String? = nil, descriptionText: String? = nil) {
        self.role = role
        self.title = title
        self.descriptionText = descriptionText
    }
}

/// Evaluation input passed to `ActionSafetyPolicy` right before dispatching a desktop command.
public struct ActionSafetyEvaluationContext: Sendable {
    public let command: SkydiveAppEvent.Command
    public let activeModifierFlags: CGEventFlags
    public let frontmostBundleID: String?
    public let frontmostAppName: String?
    public let frontmostPID: pid_t?
    public let screenPoint: CGPoint?
    public let isSpotlightActive: Bool
    public let focusedAXRole: String?
    public let focusedAXSubrole: String?
    public let focusedAXIsEditable: Bool?
    public let focusedAXIdentifierOrLabel: String?

    public init(
        command: SkydiveAppEvent.Command,
        activeModifierFlags: CGEventFlags = [],
        frontmostBundleID: String? = nil,
        frontmostAppName: String? = nil,
        frontmostPID: pid_t? = nil,
        screenPoint: CGPoint? = nil,
        isSpotlightActive: Bool = false,
        focusedAXRole: String? = nil,
        focusedAXSubrole: String? = nil,
        focusedAXIsEditable: Bool? = nil,
        focusedAXIdentifierOrLabel: String? = nil
    ) {
        self.command = command
        self.activeModifierFlags = activeModifierFlags
        self.frontmostBundleID = frontmostBundleID
        self.frontmostAppName = frontmostAppName
        self.frontmostPID = frontmostPID
        self.screenPoint = screenPoint
        self.isSpotlightActive = isSpotlightActive
        self.focusedAXRole = focusedAXRole
        self.focusedAXSubrole = focusedAXSubrole
        self.focusedAXIsEditable = focusedAXIsEditable
        self.focusedAXIdentifierOrLabel = focusedAXIdentifierOrLabel
    }
}

/// Deterministic specification describing why Enterprise Guardrail upgraded a command to `.hardApproval`.
public struct HardApprovalRequirement: Equatable, Sendable {
    public let ruleID: String
    public let actionSummary: String
    public let axLabelBestEffort: String?
    public let expectedAXRole: String?
    public let isPaymentOrHighTrustBoundary: Bool

    public init(
        ruleID: String,
        actionSummary: String,
        axLabelBestEffort: String? = nil,
        expectedAXRole: String? = nil,
        isPaymentOrHighTrustBoundary: Bool = false
    ) {
        self.ruleID = ruleID
        self.actionSummary = actionSummary
        self.axLabelBestEffort = axLabelBestEffort
        self.expectedAXRole = expectedAXRole
        self.isPaymentOrHighTrustBoundary = isPaymentOrHighTrustBoundary
    }
}

/// Result of evaluating `ActionSafetyPolicy`.
public enum ActionSafetyDecision: Equatable, Sendable {
    case allow
    case requireHardApproval(HardApprovalRequirement)
}

/// Opt-In Enterprise Guardrail policy (`SKYDIVE_ENTERPRISE_GUARDRAIL`, default **OFF**).
///
/// - When disabled (default Standard mode): returns `.allow` immediately for every action (zero friction).
/// - When explicitly enabled: deterministically upgrades **only verified high-confidence irreversible
///   commits** into a local `.hardApproval` `PendingActionReview`:
///   1. Explicit Mail/Outlook send hotkeys (`⌘⇧D` in Mail, `⌥S` in Outlook, `⌘↩` in Mail/Outlook/Teams/Slack);
///   2. Finder destructive delete hotkeys (`⌘⌫`, `⌘⇧⌫`);
///   3. Optional ≤15ms non-blocking best-effort AX check ONLY for left clicks landing directly on an
///      interactive button whose exact AX title matches an allowlisted high-risk verb
///      (`发送`/`删除`/`支付`/`确认付款`/`Send`/`Delete`/`Pay`/`Purchase`/`Submit`).
/// - 100% exempt: unmodified navigation/game arrow keys, desktop/canvas `ink`, scrolling, window
///   navigation, and Spotlight Return.
public final class ActionSafetyPolicy: @unchecked Sendable {
    public static let defaultAXTimeoutMs: Double = 15.0

    public static let mailBundleID = "com.apple.mail"
    public static let outlookBundleID = "com.microsoft.outlook"
    public static let finderBundleID = "com.apple.finder"

    public static let spotlightBundleIDs: Set<String> = [
        "com.apple.spotlight",
        "com.apple.campo"
    ]

    public static let cmdReturnSendBundleIDs: Set<String> = [
        "com.apple.mail",
        "com.microsoft.outlook",
        "com.microsoft.teams",
        "com.microsoft.teams2",
        "com.tinyspeck.slackmacgap"
    ]

    /// Dedicated chat, messaging, and email apps where bare Return/Enter during an unfinalized
    /// early partial turn could send a message or submit an email before `Final` arrives.
    public static let earlyPartialBareEnterCommsBundleIDs: Set<String> = [
        "com.microsoft.teams",
        "com.microsoft.teams2",
        "com.tinyspeck.slackmacgap",
        "com.apple.mobilesms",
        "com.tencent.xinwechat",
        "com.hnc.discord",
        "ru.keepcoder.telegram",
        "org.telegram.desktop",
        "net.whatsapp.whatsapp",
        "com.alibaba.dingtalkmac",
        "com.electron.lark",
        "com.bytedance.feishu",
        "us.zoom.xos",
        "com.apple.mail",
        "com.microsoft.outlook",
        "com.readdle.smartemail-macos",
        "org.mozilla.thunderbird"
    ]

    /// Web browsers whose URL/address bar allows bare Return for navigation while in-page
    /// chat/webmail/form inputs remain guarded during an unfinalized early partial turn.
    public static let browserBundleIDs: Set<String> = [
        "com.apple.safari",
        "com.google.chrome",
        "com.google.chrome.canary",
        "com.google.chrome.beta",
        "com.microsoft.edgemac",
        "com.microsoft.edgemac.beta",
        "com.microsoft.edgemac.dev",
        "org.mozilla.firefox",
        "org.mozilla.firefoxdeveloperedition",
        "company.thebrowser.browser",
        "com.brave.browser",
        "com.operasoftware.opera",
        "com.vivaldi.vivaldi"
    ]

    private static let browserAddressOrSearchHints: [String] = [
        "address", "url", "omnibox", "location", "urlbar", "search",
        "地址", "网址", "搜索"
    ]

    private static let interactiveFormOrChatHints: [String] = [
        "message", "chat", "reply", "comment", "compose", "mail", "email",
        "form", "submit", "send", "pay", "checkout",
        "消息", "聊天", "回复", "评论", "邮件", "表单", "发送", "提交", "支付"
    ]

    private static let webFormEditableRoles: Set<String> = [
        "AXTextArea", "AXTextField", "AXWebArea", "AXGroup"
    ]

    /// Only interactive clickable button roles qualify for AX high-risk verb matching;
    /// generic containers (`AXGroup`, `AXWebArea`, `AXWindow`, `AXStaticText`, etc.) are ignored.
    public static let clickableButtonAXRoles: Set<String> = [
        "AXButton",
        "AXMenuItem",
        "AXPopUpButton"
    ]

    /// Exact allowlisted high-risk button verbs (normalized lowercase).
    public static let highRiskButtonVerbs: Set<String> = [
        "发送",
        "删除",
        "支付",
        "确认付款",
        "send",
        "delete",
        "pay",
        "purchase",
        "submit"
    ]

    public static let paymentHighRiskVerbs: Set<String> = [
        "支付",
        "确认付款",
        "pay",
        "purchase"
    ]

    private static let relevantModifiers: CGEventFlags = [
        .maskCommand,
        .maskShift,
        .maskAlternate,
        .maskControl
    ]

    public static let maxConcurrentAXProbes: Int = 2

    private static let axProbeQueue = DispatchQueue(
        label: "com.copilotskydive.actionSafetyAXProbe",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private static let systemWideTimeoutLock = NSLock()

    private let lock = NSLock()
    private var _isEnterpriseGuardrailEnabled: Bool
    private var inFlightAXProbes: Int = 0
    public let axTimeoutMs: Double
    private let axElementLookup: @Sendable (CGPoint, pid_t?) -> ActionSafetyAXHit?

    public var isEnterpriseGuardrailEnabled: Bool {
        get { lock.withLock { _isEnterpriseGuardrailEnabled } }
        set { lock.withLock { _isEnterpriseGuardrailEnabled = newValue } }
    }

    public init(
        isEnterpriseGuardrailEnabled: Bool = EnvConfig.shared.enterpriseGuardrailEnabled,
        axTimeoutMs: Double = ActionSafetyPolicy.defaultAXTimeoutMs,
        axElementLookup: (@Sendable (CGPoint) -> ActionSafetyAXHit?)? = nil
    ) {
        self._isEnterpriseGuardrailEnabled = isEnterpriseGuardrailEnabled
        self.axTimeoutMs = max(1.0, axTimeoutMs)
        if let customLookup = axElementLookup {
            self.axElementLookup = { point, _ in customLookup(point) }
        } else {
            let timeoutSec = Float(max(0.001, axTimeoutMs / 1000.0))
            self.axElementLookup = { point, pid in
                Self.liveAXHitAtPoint(point, pid: pid, timeoutSeconds: timeoutSec)
            }
        }
    }

    /// Evaluates whether `context` must be upgraded into a local `.hardApproval` confirmation gate.
    /// Non-blocking: optional AX button inspection is strictly capped at `axTimeoutMs` (default 15ms)
    /// and bounded to at most 2 in-flight probes, failing cleanly to `.allow` on timeout/saturation.
    public func evaluate(context: ActionSafetyEvaluationContext) async -> ActionSafetyDecision {
        guard isEnterpriseGuardrailEnabled else { return .allow }

        if let syncDecision = evaluateDeterministicSync(context: context) {
            return syncDecision
        }

        // Only plain left-clicks with an explicit screen coordinate qualify for optional <=15ms AX check.
        guard context.command.kind == .click,
              (context.command.button ?? .left) == .left,
              let point = context.screenPoint else {
            return .allow
        }

        let targetPID = Self.topmostWindowOwnerPID(at: point) ?? context.frontmostPID
        guard let hit = await probeAXHitWithBudget(at: point, pid: targetPID) else {
            return .allow
        }
        return Self.classifyAXButtonHit(hit)
    }

    /// Best-effort non-blocking AX label lookup capped at `axTimeoutMs` (<=15ms) for HUD copy enrichment.
    public func fetchBestEffortAXLabel(at point: CGPoint, pid: pid_t? = nil) async -> String? {
        let targetPID = Self.topmostWindowOwnerPID(at: point) ?? pid
        guard let hit = await probeAXHitWithBudget(at: point, pid: targetPID) else { return nil }
        let candidate = Self.extractCandidateLabel(from: hit)
        return candidate?.isEmpty == false ? candidate : nil
    }

    /// Returns `true` for unmodified `press return/enter` or `text` containing an embedded CR/LF.
    public static func isBareReturnOrEmbeddedReturnCommand(
        _ command: SkydiveAppEvent.Command,
        activeModifierFlags: CGEventFlags = []
    ) -> Bool {
        switch command.kind {
        case .press:
            guard let rawToken = command.keyToken,
                  !rawToken.isEmpty,
                  let chord = try? DesktopText.Layout.parseChord(rawToken),
                  let key = chord.key else {
                return false
            }
            let keyCode = Int(key.keyCode)
            guard keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter else {
                return false
            }
            let flags = chord.modifierFlags
                .union(activeModifierFlags)
                .intersection(relevantModifiers)
            return flags.isEmpty
        case .text:
            return DesktopText.tokenizeTypeText(command.text ?? "").contains(.returnKey)
        default:
            return false
        }
    }

    private static func isExplicitSearchField(_ context: ActionSafetyEvaluationContext) -> Bool {
        context.focusedAXRole == "AXSearchField" || context.focusedAXSubrole == "AXSearchField"
    }

    private static func isBrowserURLOrSearchBar(_ context: ActionSafetyEvaluationContext) -> Bool {
        if isExplicitSearchField(context) || context.focusedAXRole == "AXComboBox" {
            return true
        }
        guard context.focusedAXRole == "AXTextField",
              let label = context.focusedAXIdentifierOrLabel?.lowercased(),
              !label.isEmpty else {
            return false
        }
        return browserAddressOrSearchHints.contains(where: { label.contains($0) })
    }

    /// Deterministic check for high-confidence irreversible commit commands during an unfinalized
    /// early partial turn (Red Line 3): blocks send/delete hotkeys, `confirm`, and bare Return/Enter
    /// (including embedded newline in `text`) on interactive chat/messaging/email/form surfaces before
    /// `Final` arrives, while preserving Spotlight launch and browser URL/search bar Return.
    public static func evaluateEarlyPartialIrreversibleCommit(
        context: ActionSafetyEvaluationContext
    ) -> HardApprovalRequirement? {
        if context.command.kind == .confirm {
            return HardApprovalRequirement(
                ruleID: "early_partial_confirm_deferred",
                actionSummary: "确认提交（等待说完）"
            )
        }
        if let hotkeyReq = matchDeterministicIrreversibleHotkey(context: context) {
            return hotkeyReq
        }
        guard isBareReturnOrEmbeddedReturnCommand(
            context.command,
            activeModifierFlags: context.activeModifierFlags
        ) else {
            return nil
        }

        let normalizedBundle = context.frontmostBundleID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        if context.isSpotlightActive || spotlightBundleIDs.contains(normalizedBundle) {
            return nil
        }

        let appDisplay = (context.frontmostAppName?.isEmpty == false)
            ? context.frontmostAppName!
            : normalizedBundle

        // 1. Dedicated chat / messaging / email apps: block bare Return/Enter unless focused on an explicit AXSearchField.
        if earlyPartialBareEnterCommsBundleIDs.contains(normalizedBundle) {
            if isExplicitSearchField(context) { return nil }
            return HardApprovalRequirement(
                ruleID: "early_partial_comms_bare_enter",
                actionSummary: "发送/提交 (\(appDisplay) ↩)"
            )
        }

        // 2. Web browsers: allow URL/address/search bar Return, but guard in-page web chat/webmail/form inputs.
        if browserBundleIDs.contains(normalizedBundle) {
            if isBrowserURLOrSearchBar(context) { return nil }
            let isInPageEditableSurface = context.focusedAXIsEditable == true
                || context.focusedAXRole.map { webFormEditableRoles.contains($0) } == true
            if isInPageEditableSurface {
                return HardApprovalRequirement(
                    ruleID: "early_partial_web_form_bare_enter",
                    actionSummary: "提交网页表单/消息 (\(appDisplay) ↩)"
                )
            }
            return nil
        }

        // 3. Other apps: block bare Return/Enter when AX focus identifies a chat/message/email/form/payment field.
        if !isExplicitSearchField(context),
           (context.focusedAXIsEditable == true
                || context.focusedAXRole.map { webFormEditableRoles.contains($0) } == true),
           let label = context.focusedAXIdentifierOrLabel?.lowercased(),
           interactiveFormOrChatHints.contains(where: { label.contains($0) }) {
            return HardApprovalRequirement(
                ruleID: "early_partial_form_bare_enter",
                actionSummary: "提交输入 (\(appDisplay) ↩)"
            )
        }

        return nil
    }

    private static func matchDeterministicIrreversibleHotkey(
        context: ActionSafetyEvaluationContext
    ) -> HardApprovalRequirement? {
        let cmd = context.command
        guard cmd.kind == .press else { return nil }
        let normalizedBundle = context.frontmostBundleID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        if context.isSpotlightActive || spotlightBundleIDs.contains(normalizedBundle) {
            return nil
        }
        guard let rawToken = cmd.keyToken,
              !rawToken.isEmpty,
              let chord = try? DesktopText.Layout.parseChord(rawToken),
              let key = chord.key else {
            return nil
        }
        let flags = chord.modifierFlags
            .union(context.activeModifierFlags)
            .intersection(relevantModifiers)

        // Unmodified keys (e.g. arrow keys, letters, Space, plain Return) are 100% exempt.
        guard !flags.isEmpty else { return nil }

        let keyCode = Int(key.keyCode)
        let appDisplay = (context.frontmostAppName?.isEmpty == false)
            ? context.frontmostAppName!
            : normalizedBundle

        // 1. Mail send: Cmd+Shift+D
        if normalizedBundle == mailBundleID
            && keyCode == kVK_ANSI_D
            && flags == [.maskCommand, .maskShift] {
            return HardApprovalRequirement(
                ruleID: "mail_send_hotkey",
                actionSummary: "发送邮件 (⌘⇧D)"
            )
        }

        // 2. Outlook send: Option+S
        if normalizedBundle == outlookBundleID
            && keyCode == kVK_ANSI_S
            && flags == .maskAlternate {
            return HardApprovalRequirement(
                ruleID: "outlook_send_hotkey",
                actionSummary: "发送邮件 (⌥S)"
            )
        }

        // 3. Mail / Outlook / Teams / Slack send: Cmd+Return / Cmd+KeypadEnter
        if cmdReturnSendBundleIDs.contains(normalizedBundle)
            && (keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter)
            && flags == .maskCommand {
            return HardApprovalRequirement(
                ruleID: "comms_cmd_return_send",
                actionSummary: "发送消息 (\(appDisplay) ⌘↩)"
            )
        }

        // 4. Finder destructive delete: Cmd+Delete / Cmd+Shift+Delete
        if normalizedBundle == finderBundleID
            && (keyCode == kVK_Delete || keyCode == kVK_ForwardDelete) {
            if flags == [.maskCommand, .maskShift] {
                return HardApprovalRequirement(
                    ruleID: "finder_empty_trash_hotkey",
                    actionSummary: "清空废纸篓 (⌘⇧⌫)"
                )
            }
            if flags == .maskCommand {
                return HardApprovalRequirement(
                    ruleID: "finder_delete_hotkey",
                    actionSummary: "移到废纸篓 (⌘⌫)"
                )
            }
        }

        return nil
    }

    /// Pure deterministic evaluation for keyboard shortcuts & explicit exemptions.
    /// Returns `.allow` for exempt actions, `.requireHardApproval` for verified hotkey rules,
    /// or `nil` when a left-click should proceed to the optional <=15ms AX button check.
    public func evaluateDeterministicSync(context: ActionSafetyEvaluationContext) -> ActionSafetyDecision? {
        guard isEnterpriseGuardrailEnabled else { return .allow }

        let cmd = context.command
        let normalizedBundle = context.frontmostBundleID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""

        // Spotlight (including macOS 27.3 com.apple.campo) is 100% exempt.
        if context.isSpotlightActive || Self.spotlightBundleIDs.contains(normalizedBundle) {
            return .allow
        }

        switch cmd.kind {
        // 100% exempt: ink/drawing/canvas, navigation/scroll/move/hotkey/text/sleep/review/tasks.
        case .move, .scroll, .angle, .hold, .release, .text, .hotkey,
             .sleep, .confirm, .confirmCancel, .inspect, .stop, .hangup,
             .box, .rect, .fill, .line, .circle, .arc, .polyline, .platter, .label, .annotationsClear,
             .canvas, .canvasList, .ink,
             .taskActivate, .taskDismiss, .taskFinish:
            return .allow

        case .press:
            if let requirement = Self.matchDeterministicIrreversibleHotkey(context: context) {
                return .requireHardApproval(requirement)
            }
            return .allow

        case .click:
            guard (cmd.button ?? .left) == .left, context.screenPoint != nil else {
                return .allow
            }
            // Proceed to optional <=15ms AX button probe.
            return nil
        }
    }

    /// Pure classification of an AX element hit-test result.
    /// Rejects non-button/generic container roles and requires an exact allowlisted high-risk verb.
    public static func classifyAXButtonHit(_ hit: ActionSafetyAXHit) -> ActionSafetyDecision {
        guard let role = hit.role?.trimmingCharacters(in: .whitespacesAndNewlines),
              clickableButtonAXRoles.contains(role) else {
            return .allow
        }
        guard let label = extractCandidateLabel(from: hit), !label.isEmpty else {
            return .allow
        }
        let normalized = normalizeButtonLabel(label)
        guard highRiskButtonVerbs.contains(normalized) else {
            return .allow
        }
        let isPayment = paymentHighRiskVerbs.contains(normalized)
        return .requireHardApproval(HardApprovalRequirement(
            ruleID: "ax_high_risk_button",
            actionSummary: "点击「\(label)」",
            axLabelBestEffort: label,
            expectedAXRole: role,
            isPaymentOrHighTrustBoundary: isPayment
        ))
    }

    /// Re-verifies that a live AX hit right before click dispatch still matches the approved button role & verb.
    public static func axHitMatchesApprovedTarget(
        _ hit: ActionSafetyAXHit?,
        expectedRole: String?,
        expectedLabel: String?
    ) -> Bool {
        guard let hit,
              let role = hit.role?.trimmingCharacters(in: .whitespacesAndNewlines),
              clickableButtonAXRoles.contains(role),
              let liveLabel = extractCandidateLabel(from: hit),
              !liveLabel.isEmpty else {
            return false
        }
        if let expectedRole = expectedRole?.trimmingCharacters(in: .whitespacesAndNewlines),
           !expectedRole.isEmpty,
           role != expectedRole {
            return false
        }
        if let expectedLabel = expectedLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !expectedLabel.isEmpty {
            return normalizeButtonLabel(liveLabel) == normalizeButtonLabel(expectedLabel)
        }
        return highRiskButtonVerbs.contains(normalizeButtonLabel(liveLabel))
    }

    private static func extractCandidateLabel(from hit: ActionSafetyAXHit) -> String? {
        if let title = hit.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        if let desc = hit.descriptionText?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
            return desc
        }
        return nil
    }

    internal static func normalizeButtonLabel(_ raw: String) -> String {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "….:!！。"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.lowercased()
    }

    /// Runs `axElementLookup(point, pid)` off-main with a strict wall-clock deadline (`axTimeoutMs`,
    /// default 15ms) and at most `maxConcurrentAXProbes` (2) in-flight probes. Fast-returns `nil`
    /// if saturated or timed out so hung AX servers never stall execution or starve worker threads.
    public func probeAXHitWithBudget(at point: CGPoint, pid: pid_t? = nil) async -> ActionSafetyAXHit? {
        let acquired = lock.withLock { () -> Bool in
            guard inFlightAXProbes < Self.maxConcurrentAXProbes else { return false }
            inFlightAXProbes += 1
            return true
        }
        guard acquired else { return nil }

        let lookup = axElementLookup
        let timeoutMs = axTimeoutMs
        return await withCheckedContinuation { continuation in
            final class OnceGate: @unchecked Sendable {
                private let lock = NSLock()
                private var resumed = false
                private let continuation: CheckedContinuation<ActionSafetyAXHit?, Never>

                init(_ continuation: CheckedContinuation<ActionSafetyAXHit?, Never>) {
                    self.continuation = continuation
                }

                func resume(_ value: ActionSafetyAXHit?) {
                    let shouldResume = lock.withLock { () -> Bool in
                        guard !resumed else { return false }
                        resumed = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(returning: value)
                    }
                }
            }

            let gate = OnceGate(continuation)
            let timer = DispatchSource.makeTimerSource(queue: Self.axProbeQueue)
            let deadlineNs = Int(max(1.0, timeoutMs).rounded()) * 1_000_000
            timer.schedule(deadline: .now() + .nanoseconds(deadlineNs))
            timer.setEventHandler {
                timer.cancel()
                gate.resume(nil)
            }
            timer.resume()

            Self.axProbeQueue.async { [weak self] in
                defer {
                    self?.lock.withLock {
                        if let self {
                            self.inFlightAXProbes = max(0, self.inFlightAXProbes - 1)
                        }
                    }
                }
                let hit = lookup(point, pid)
                timer.cancel()
                gate.resume(hit)
            }
        }
    }

    /// Resolves the owner PID of the topmost visible non-Skydive interactive window containing `point`
    /// (`layer` in `0...popUpMenuWindow`, covering normal windows, floating/modal panels, and pop-up menus
    /// while excluding desktop layers `< 0` and high system overlays above pop-up menus).
    public static func topmostWindowOwnerPID(
        at point: CGPoint,
        excludingPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> pid_t? {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }
        return topmostWindowOwnerPID(at: point, inWindowList: list, excludingPID: excludingPID)
    }

    internal static func topmostWindowOwnerPID(
        at point: CGPoint,
        inWindowList list: [[String: Any]],
        excludingPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> pid_t? {
        let maxInteractiveLayer = Int(CGWindowLevelForKey(.popUpMenuWindow))
        for info in list {
            guard let ownerPIDNum = info[kCGWindowOwnerPID as String] as? NSNumber else { continue }
            let ownerPID = pid_t(ownerPIDNum.int32Value)
            if ownerPID <= 0 || ownerPID == excludingPID { continue }
            if let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
               !(0...maxInteractiveLayer).contains(layer) {
                continue
            }
            if let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha <= 0.01 { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  !bounds.isNull, !bounds.isEmpty,
                  bounds.contains(point) else {
                continue
            }
            return ownerPID
        }
        return nil
    }

    /// Live macOS `AXUIElementCopyElementAtPosition` probe with strict IPC messaging timeout.
    /// Resolves the topmost visible non-Skydive window owner PID at `point` (falling back to `pid`)
    /// and probes per-PID `AXUIElementCreateApplication(targetPID)` so the global
    /// `AXUIElementCreateSystemWide()` singleton timeout is never mutated; falls back to locked
    /// `systemWide` + `defer { timeout = 0 }` only when no window owner PID resolves.
    internal static func liveAXHitAtPoint(
        _ point: CGPoint,
        pid: pid_t? = nil,
        timeoutSeconds: Float,
        resolveWindowOwnerPIDAtPoint: (CGPoint) -> pid_t? = { ActionSafetyPolicy.topmostWindowOwnerPID(at: $0) },
        isTrusted: () -> Bool = { AXIsProcessTrusted() },
        setMessagingTimeout: (AXUIElement, Float) -> AXError = { AXUIElementSetMessagingTimeout($0, $1) },
        copyElementAtPosition: (AXUIElement, Float, Float) -> AXUIElement? = { root, x, y in
            var elementRef: AXUIElement?
            return AXUIElementCopyElementAtPosition(root, x, y, &elementRef) == .success ? elementRef : nil
        },
        readElementHit: (AXUIElement) -> ActionSafetyAXHit = { element in
            ActionSafetyAXHit(
                role: copyAXString(element, attribute: kAXRoleAttribute),
                title: copyAXString(element, attribute: kAXTitleAttribute),
                descriptionText: copyAXString(element, attribute: kAXDescriptionAttribute)
            )
        }
    ) -> ActionSafetyAXHit? {
        guard isTrusted() else { return nil }
        let targetPID = resolveWindowOwnerPIDAtPoint(point) ?? pid
        let element: AXUIElement?
        if let targetPID, targetPID > 0 {
            let appElement = AXUIElementCreateApplication(targetPID)
            _ = setMessagingTimeout(appElement, timeoutSeconds)
            element = copyElementAtPosition(appElement, Float(point.x), Float(point.y))
        } else {
            element = systemWideTimeoutLock.withLock {
                let systemWide = AXUIElementCreateSystemWide()
                _ = setMessagingTimeout(systemWide, timeoutSeconds)
                defer { _ = setMessagingTimeout(systemWide, 0) }
                return copyElementAtPosition(systemWide, Float(point.x), Float(point.y))
            }
        }
        guard let target = element else { return nil }
        _ = setMessagingTimeout(target, timeoutSeconds)
        return readElementHit(target)
    }

    private static func copyAXString(_ element: AXUIElement, attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }
}

// MARK: - Review Voice Matcher (Final-Only Explicit Approval + Typed Intent, Partial Cancel-Only)

public enum ApprovalIntent: String, Equatable, Sendable {
    case send
    case delete
    case genericConfirm
}

public enum ActionReviewVoiceDecision: Equatable, Sendable {
    case approve(intent: ApprovalIntent)
    case cancel
    case none
}

/// Deterministic voice matcher used ONLY while an action review HUD is awaiting resolution.
///
/// Safety invariants:
/// - **Partial ASR can NEVER approve** (`shouldCancelOnPartial` only checks explicit stop/cancel).
/// - **Final ASR approves ONLY** on explicit approval phrases with **zero negation** anywhere in
///   the utterance (e.g. `"确认先不要发"` -> `.cancel`, NEVER `.approve`).
/// - Typed `ApprovalIntent` (`.send`, `.delete`, `.genericConfirm`) prevents cross-action confusion
///   (`"确认发送"` cannot approve Finder delete; `"确认删除"` cannot approve Mail send; payment/high-trust
///   boundaries reject generic voice approval and require explicit HUD/app authorization).
public enum ActionReviewVoiceMatcher {
    private static let negationFragmentsZH: [String] = [
        "不要", "别", "先不", "不能", "不行", "不是", "不对", "不用",
        "取消", "算了", "暂停", "停", "撤回", "撤销", "拒绝", "不发", "不点", "不删", "不执行", "不确认"
    ]

    private static let negationWordsEN: Set<String> = [
        "no", "not", "dont", "don't", "nope", "never", "cancel", "stop",
        "abort", "wait", "hold", "deny", "reject", "wrong", "nevermind"
    ]

    private static let sendApproveCompactZH: Set<String> = [
        "确认发送", "确认发", "确认发吧", "确认发送吧", "发吧", "发送吧", "发出去吧",
        "同意发送", "好的确认发送", "好确认发送", "可以发吧", "可以发送"
    ]

    private static let deleteApproveCompactZH: Set<String> = [
        "确认删除", "确认删", "删除吧", "删吧", "删了吧", "同意删除", "好的确认删除"
    ]

    private static let genericApproveCompactZH: Set<String> = [
        "确认", "确认执行", "确认提交", "批准", "同意执行", "好的确认"
    ]

    private static let sendApprovePhrasesEN: Set<String> = [
        "confirm send", "confirm and send", "send it",
        "go ahead and send", "go ahead send", "yes send it"
    ]

    private static let deleteApprovePhrasesEN: Set<String> = [
        "confirm delete", "delete it", "yes delete", "yes delete it", "go ahead and delete"
    ]

    private static let genericApprovePhrasesEN: Set<String> = [
        "approve", "approved", "go ahead", "confirm",
        "yes approve", "yes confirm", "yes go ahead"
    ]

    /// Evaluates a **Partial** ASR hypothesis while a review is active.
    /// Partial hypotheses may ONLY cancel/brake — NEVER approve!
    public static func shouldCancelOnPartial(_ text: String) -> Bool {
        let segments = ActiveTurnBargeInGuard.normalizedSegments(from: text)
        guard !segments.isEmpty else { return false }
        if ActiveTurnBargeInGuard.isStandaloneBrake(segments) {
            return true
        }
        return ActiveTurnBargeInGuard.isExplicitCancelOrStopUtterance(text)
    }

    /// Evaluates a **Final** ASR transcript while a review is active.
    /// Returns `.cancel` on any negation/cancel phrase, `.approve(intent:)` ONLY on explicit
    /// approval phrases with zero negation, and `.none` for unrelated speech / spoken corrections.
    public static func evaluateFinalTranscript(_ text: String) -> ActionReviewVoiceDecision {
        let segments = ActiveTurnBargeInGuard.normalizedSegments(from: text)
        guard !segments.isEmpty else { return .none }

        let compact = segments.joined()
        let spaceJoined = segments.joined(separator: " ")

        // 1. Check explicit cancel or ANY negation token FIRST (fail-closed against "确认先不要发"!).
        if containsNegation(compact: compact, segments: segments)
            || ActiveTurnBargeInGuard.isStandaloneBrake(segments)
            || ActiveTurnBargeInGuard.isExplicitCancelOrStopUtterance(text) {
            return .cancel
        }

        // 2. Match typed explicit approval phrases ONLY (no generic filler like "嗯" / "ok").
        if sendApproveCompactZH.contains(compact) || sendApprovePhrasesEN.contains(spaceJoined) {
            return .approve(intent: .send)
        }
        if deleteApproveCompactZH.contains(compact) || deleteApprovePhrasesEN.contains(spaceJoined) {
            return .approve(intent: .delete)
        }
        if genericApproveCompactZH.contains(compact) || genericApprovePhrasesEN.contains(spaceJoined) {
            return .approve(intent: .genericConfirm)
        }
        return .none
    }

    /// Checks whether a spoken `ApprovalIntent` is compatible with the pending review's bound action.
    public static func isIntentCompatible(
        _ intent: ApprovalIntent,
        with review: SkydiveAppSession.PendingConfirmReview
    ) -> Bool {
        // Payment / high-trust boundaries require explicit app/HUD authorization — never voice approval.
        if review.isPaymentOrHighTrustBoundary {
            return false
        }

        let category = actionCategory(for: review)
        switch intent {
        case .send:
            return category == .send || (review.mode == .softPacing && category == .other)
        case .delete:
            return category == .delete
        case .genericConfirm:
            return true
        }
    }

    private enum ReviewActionCategory {
        case send, delete, other
    }

    private static func actionCategory(for review: SkydiveAppSession.PendingConfirmReview) -> ReviewActionCategory {
        if let ruleID = review.ruleID {
            switch ruleID {
            case "mail_send_hotkey", "outlook_send_hotkey", "comms_cmd_return_send":
                return .send
            case "finder_delete_hotkey", "finder_empty_trash_hotkey":
                return .delete
            default:
                break
            }
        }
        if let axLabel = review.axLabelBestEffort {
            let norm = ActionSafetyPolicy.normalizeButtonLabel(axLabel)
            if norm == "发送" || norm == "send" { return .send }
            if norm == "删除" || norm == "delete" { return .delete }
        }
        if let cmd = review.boundCommand, cmd.kind == .press, let token = cmd.keyToken,
           let chord = try? DesktopText.Layout.parseChord(token), let key = chord.key {
            let kc = Int(key.keyCode)
            if kc == kVK_Delete || kc == kVK_ForwardDelete {
                return .delete
            }
            if (kc == kVK_ANSI_D && chord.modifierFlags.contains([.maskCommand, .maskShift]))
                || (kc == kVK_ANSI_S && chord.modifierFlags == .maskAlternate)
                || ((kc == kVK_Return || kc == kVK_ANSI_KeypadEnter) && chord.modifierFlags == .maskCommand) {
                return .send
            }
        }
        return .other
    }

    private static func containsNegation(compact: String, segments: [String]) -> Bool {
        for neg in negationFragmentsZH where compact.contains(neg) {
            return true
        }
        for word in segments where negationWordsEN.contains(word) {
            return true
        }
        return false
    }
}
