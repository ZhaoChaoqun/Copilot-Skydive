import Carbon
import CoreGraphics
import Foundation

/// Evaluation input passed to `ActionSafetyPolicy.evaluateEarlyPartialIrreversibleCommit`
/// during an unfinalized (`speechConfirmed == false`) early partial voice turn.
public struct ActionSafetyEvaluationContext: Sendable {
    public let command: SkydiveAppEvent.Command
    public let activeModifierFlags: CGEventFlags
    public let frontmostBundleID: String?
    public let frontmostAppName: String?
    public let frontmostPID: pid_t?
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
        self.isSpotlightActive = isSpotlightActive
        self.focusedAXRole = focusedAXRole
        self.focusedAXSubrole = focusedAXSubrole
        self.focusedAXIsEditable = focusedAXIsEditable
        self.focusedAXIdentifierOrLabel = focusedAXIdentifierOrLabel
    }
}

/// Deterministic descriptor explaining why an unconfirmed early partial commit command was deferred
/// until the user finishes speaking (`speechConfirmed == true`).
public struct EarlyPartialCommitBlock: Equatable, Sendable {
    public let ruleID: String
    public let actionSummary: String

    public init(ruleID: String, actionSummary: String) {
        self.ruleID = ruleID
        self.actionSummary = actionSummary
    }
}

/// Stateless action-safety helpers shared by unconfirmed-partial commit deferral and window hit-testing.
public enum ActionSafetyPolicy {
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

    private static let relevantModifiers: CGEventFlags = [
        .maskCommand,
        .maskShift,
        .maskAlternate,
        .maskControl
    ]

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
    ) -> EarlyPartialCommitBlock? {
        if context.command.kind == .confirm {
            return EarlyPartialCommitBlock(
                ruleID: "early_partial_confirm_deferred",
                actionSummary: "确认提交（等待说完）"
            )
        }
        if let hotkeyBlock = matchDeterministicIrreversibleHotkey(context: context) {
            return hotkeyBlock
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
            return EarlyPartialCommitBlock(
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
                return EarlyPartialCommitBlock(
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
            return EarlyPartialCommitBlock(
                ruleID: "early_partial_form_bare_enter",
                actionSummary: "提交输入 (\(appDisplay) ↩)"
            )
        }

        return nil
    }

    private static func matchDeterministicIrreversibleHotkey(
        context: ActionSafetyEvaluationContext
    ) -> EarlyPartialCommitBlock? {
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
            return EarlyPartialCommitBlock(
                ruleID: "mail_send_hotkey",
                actionSummary: "发送邮件 (⌘⇧D)"
            )
        }

        // 2. Outlook send: Option+S
        if normalizedBundle == outlookBundleID
            && keyCode == kVK_ANSI_S
            && flags == .maskAlternate {
            return EarlyPartialCommitBlock(
                ruleID: "outlook_send_hotkey",
                actionSummary: "发送邮件 (⌥S)"
            )
        }

        // 3. Mail / Outlook / Teams / Slack send: Cmd+Return / Cmd+KeypadEnter
        if cmdReturnSendBundleIDs.contains(normalizedBundle)
            && (keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter)
            && flags == .maskCommand {
            return EarlyPartialCommitBlock(
                ruleID: "comms_cmd_return_send",
                actionSummary: "发送消息 (\(appDisplay) ⌘↩)"
            )
        }

        // 4. Finder destructive delete: Cmd+Delete / Cmd+Shift+Delete
        if normalizedBundle == finderBundleID
            && (keyCode == kVK_Delete || keyCode == kVK_ForwardDelete) {
            if flags == [.maskCommand, .maskShift] {
                return EarlyPartialCommitBlock(
                    ruleID: "finder_empty_trash_hotkey",
                    actionSummary: "清空废纸篓 (⌘⇧⌫)"
                )
            }
            if flags == .maskCommand {
                return EarlyPartialCommitBlock(
                    ruleID: "finder_delete_hotkey",
                    actionSummary: "移到废纸篓 (⌘⌫)"
                )
            }
        }

        return nil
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
            let norm = axLabel
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "….:!！。"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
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
