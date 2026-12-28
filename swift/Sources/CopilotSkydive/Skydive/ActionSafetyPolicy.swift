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
    public let screenPoint: CGPoint?
    public let isSpotlightActive: Bool

    public init(
        command: SkydiveAppEvent.Command,
        activeModifierFlags: CGEventFlags = [],
        frontmostBundleID: String? = nil,
        frontmostAppName: String? = nil,
        screenPoint: CGPoint? = nil,
        isSpotlightActive: Bool = false
    ) {
        self.command = command
        self.activeModifierFlags = activeModifierFlags
        self.frontmostBundleID = frontmostBundleID
        self.frontmostAppName = frontmostAppName
        self.screenPoint = screenPoint
        self.isSpotlightActive = isSpotlightActive
    }
}

/// Deterministic specification describing why Enterprise Guardrail upgraded a command to `.hardApproval`.
public struct HardApprovalRequirement: Equatable, Sendable {
    public let ruleID: String
    public let actionSummary: String
    public let axLabelBestEffort: String?
    public let isPaymentOrHighTrustBoundary: Bool

    public init(
        ruleID: String,
        actionSummary: String,
        axLabelBestEffort: String? = nil,
        isPaymentOrHighTrustBoundary: Bool = false
    ) {
        self.ruleID = ruleID
        self.actionSummary = actionSummary
        self.axLabelBestEffort = axLabelBestEffort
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

    private static let axProbeQueue = DispatchQueue(
        label: "com.copilotskydive.actionSafetyAXProbe",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private let lock = NSLock()
    private var _isEnterpriseGuardrailEnabled: Bool
    public let axTimeoutMs: Double
    private let axElementLookup: @Sendable (CGPoint) -> ActionSafetyAXHit?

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
        self.axElementLookup = axElementLookup ?? { point in
            Self.liveAXHitAtPoint(point, timeoutSeconds: Float(max(0.001, axTimeoutMs / 1000.0)))
        }
    }

    /// Evaluates whether `context` must be upgraded into a local `.hardApproval` confirmation gate.
    /// Non-blocking: optional AX button inspection is strictly capped at `axTimeoutMs` (default 15ms)
    /// off the main actor, failing cleanly to `.allow` on timeout or generic containers.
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

        guard let hit = await probeAXHitWithBudget(at: point) else {
            return .allow
        }
        return Self.classifyAXButtonHit(hit)
    }

    /// Best-effort non-blocking AX label lookup capped at `axTimeoutMs` (<=15ms) for HUD copy enrichment.
    public func fetchBestEffortAXLabel(at point: CGPoint) async -> String? {
        guard let hit = await probeAXHitWithBudget(at: point) else { return nil }
        let candidate = Self.extractCandidateLabel(from: hit)
        return candidate?.isEmpty == false ? candidate : nil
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
            guard let rawToken = cmd.keyToken,
                  !rawToken.isEmpty,
                  let chord = try? DesktopText.Layout.parseChord(rawToken),
                  let key = chord.key else {
                return .allow
            }
            let flags = chord.modifierFlags
                .union(context.activeModifierFlags)
                .intersection(Self.relevantModifiers)

            // Unmodified keys (e.g. arrow keys, letters, Space, plain Return) are 100% exempt.
            guard !flags.isEmpty else { return .allow }

            let keyCode = Int(key.keyCode)
            let appDisplay = (context.frontmostAppName?.isEmpty == false)
                ? context.frontmostAppName!
                : normalizedBundle

            // 1. Mail send: Cmd+Shift+D
            if normalizedBundle == Self.mailBundleID
                && keyCode == kVK_ANSI_D
                && flags == [.maskCommand, .maskShift] {
                return .requireHardApproval(HardApprovalRequirement(
                    ruleID: "mail_send_hotkey",
                    actionSummary: "发送邮件 (⌘⇧D)"
                ))
            }

            // 2. Outlook send: Option+S
            if normalizedBundle == Self.outlookBundleID
                && keyCode == kVK_ANSI_S
                && flags == .maskAlternate {
                return .requireHardApproval(HardApprovalRequirement(
                    ruleID: "outlook_send_hotkey",
                    actionSummary: "发送邮件 (⌥S)"
                ))
            }

            // 3. Mail / Outlook / Teams / Slack send: Cmd+Return / Cmd+KeypadEnter
            if Self.cmdReturnSendBundleIDs.contains(normalizedBundle)
                && (keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter)
                && flags == .maskCommand {
                return .requireHardApproval(HardApprovalRequirement(
                    ruleID: "comms_cmd_return_send",
                    actionSummary: "发送消息 (\(appDisplay) ⌘↩)"
                ))
            }

            // 4. Finder destructive delete: Cmd+Delete / Cmd+Shift+Delete
            if normalizedBundle == Self.finderBundleID
                && (keyCode == kVK_Delete || keyCode == kVK_ForwardDelete) {
                if flags == [.maskCommand, .maskShift] {
                    return .requireHardApproval(HardApprovalRequirement(
                        ruleID: "finder_empty_trash_hotkey",
                        actionSummary: "清空废纸篓 (⌘⇧⌫)"
                    ))
                }
                if flags == .maskCommand {
                    return .requireHardApproval(HardApprovalRequirement(
                        ruleID: "finder_delete_hotkey",
                        actionSummary: "移到废纸篓 (⌘⌫)"
                    ))
                }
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
            isPaymentOrHighTrustBoundary: isPayment
        ))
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

    private static func normalizeButtonLabel(_ raw: String) -> String {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "….:!！。"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.lowercased()
    }

    /// Runs `axElementLookup(point)` off-main with a strict wall-clock deadline (`axTimeoutMs`, default 15ms).
    /// If the lookup exceeds the budget, returns `nil` immediately without stalling execution.
    public func probeAXHitWithBudget(at point: CGPoint) async -> ActionSafetyAXHit? {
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

            Self.axProbeQueue.async {
                let hit = lookup(point)
                timer.cancel()
                gate.resume(hit)
            }
        }
    }

    /// Live macOS `AXUIElementCopyElementAtPosition` probe with strict IPC messaging timeout.
    private static func liveAXHitAtPoint(_ point: CGPoint, timeoutSeconds: Float) -> ActionSafetyAXHit? {
        guard AXIsProcessTrusted() else { return nil }
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, timeoutSeconds)

        var elementRef: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &elementRef)
        guard err == .success, let element = elementRef else { return nil }

        AXUIElementSetMessagingTimeout(element, timeoutSeconds)
        let role = copyAXString(element, attribute: kAXRoleAttribute)
        let title = copyAXString(element, attribute: kAXTitleAttribute)
        let desc = copyAXString(element, attribute: kAXDescriptionAttribute)
        return ActionSafetyAXHit(role: role, title: title, descriptionText: desc)
    }

    private static func copyAXString(_ element: AXUIElement, attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }
}

// MARK: - Review Voice Matcher (Final-Only Explicit Approval, Partial Cancel-Only)

public enum ActionReviewVoiceDecision: Equatable, Sendable {
    case approve
    case cancel
    case none
}

/// Deterministic voice matcher used ONLY while an action review HUD is awaiting resolution.
///
/// Safety invariants:
/// - **Partial ASR can NEVER approve** (`shouldCancelOnPartial` only checks explicit stop/cancel).
/// - **Final ASR approves ONLY** on explicit approval phrases (`"确认发送"`, `"确认"`, `"发吧"`,
///   `"确认执行"`, `"批准"`, `"approve"`, `"go ahead"`, `"confirm"`, `"confirm send"`, `"send it"`)
///   with **zero negation** anywhere in the utterance (e.g. `"确认先不要发"` -> `.cancel`, NEVER `.approve`).
public enum ActionReviewVoiceMatcher {
    private static let negationFragmentsZH: [String] = [
        "不要", "别", "先不", "不能", "不行", "不是", "不对", "不用",
        "取消", "算了", "暂停", "停", "撤回", "撤销", "拒绝", "不发", "不点", "不删", "不执行", "不确认"
    ]

    private static let negationWordsEN: Set<String> = [
        "no", "not", "dont", "don't", "nope", "never", "cancel", "stop",
        "abort", "wait", "hold", "deny", "reject", "wrong", "nevermind"
    ]

    private static let explicitApproveCompactZH: Set<String> = [
        "确认", "确认发送", "确认发", "确认发吧", "确认发送吧", "确认执行",
        "确认删除", "确认提交", "发吧", "发送吧", "发出去吧", "批准", "同意发送", "同意执行",
        "好的确认", "好的确认发送", "好确认发送", "可以发吧", "可以发送"
    ]

    private static let explicitApprovePhrasesEN: Set<String> = [
        "approve",
        "approved",
        "go ahead",
        "go ahead and send",
        "go ahead send",
        "confirm",
        "confirm send",
        "confirm and send",
        "send it",
        "yes approve",
        "yes confirm",
        "yes go ahead",
        "yes send it"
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
    /// Returns `.cancel` on any negation/cancel phrase, `.approve` ONLY on explicit approval phrases
    /// with zero negation, and `.none` for unrelated speech / spoken corrections (which invalidate the review).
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

        // 2. Match explicit approval phrases ONLY (no generic filler like "嗯" / "ok").
        if explicitApproveCompactZH.contains(compact) {
            return .approve
        }
        if explicitApprovePhrasesEN.contains(spaceJoined) {
            return .approve
        }
        return .none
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
