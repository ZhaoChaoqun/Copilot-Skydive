import AppKit
import CoreGraphics
import Foundation
import SwiftUI

public enum AgentPhase: String, Sendable {
    case idle
    case listening
    case composing
    case thinking
    case working
    case responding
    case muted
}

public struct PinnedCard: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var title: String
    public var body: String
    public var badge: String
    public let createdAt: Date

    public init(id: UUID = UUID(), title: String, body: String, badge: String = "INSIGHT", createdAt: Date = Date()) {
        self.id = id
        self.title = title
        self.body = body
        self.badge = badge
        self.createdAt = createdAt
    }
}

public struct ScreenHighlight: Identifiable, Equatable, Sendable {
    public let id: UUID
    /// Global top-left screen coordinates (CoreGraphics coordinate system).
    public var screenRect: CGRect
    public var caption: String
    public let createdAt: Date

    public init(id: UUID = UUID(), screenRect: CGRect, caption: String = "", createdAt: Date = Date()) {
        self.id = id
        self.screenRect = screenRect
        self.caption = caption
        self.createdAt = createdAt
    }
}

public struct ClickRipple: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var screenPoint: CGPoint
    public let createdAt: Date

    public init(id: UUID = UUID(), screenPoint: CGPoint, createdAt: Date = Date()) {
        self.id = id
        self.screenPoint = screenPoint
        self.createdAt = createdAt
    }
}

public struct ConversationNote: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let userPrompt: String
    public let assistantReply: String

    public init(id: UUID = UUID(), timestamp: Date = Date(), userPrompt: String, assistantReply: String) {
        self.id = id
        self.timestamp = timestamp
        self.userPrompt = userPrompt
        self.assistantReply = assistantReply
    }
}

/// Central observable UI & session state shared by all native panels in a single process.
@MainActor
public final class AppState: ObservableObject {
    @Published public var phase: AgentPhase = .idle
    @Published public var isExpanded: Bool = true
    @Published public var isTextComposing: Bool = false
    @Published public var isVoiceActive: Bool = false
    @Published public var isMuted: Bool = false
    @Published public var isDemoMode: Bool = false

    @Published public var statusText: String = "就绪 · ⌥Space 唤醒"
    @Published public var backendLabel: String = "Voice Live"
    @Published public var composerText: String = ""
    @Published public var liveTranscript: String = ""
    @Published public var lastUserPrompt: String = ""
    @Published public var streamingAnswer: String = ""
    @Published public var showAnswerPlatter: Bool = false
    @Published public var lastError: String? = nil

    // 60Hz Metal shader uniforms driven by AVAudioEngine/vDSP
    @Published public var audioRMS: Float = 0.0
    @Published public var audioPeak: Float = 0.0
    /// Incremented whenever the user submits a prompt or voice turn, triggering the luminous border ink wave.
    @Published public var submitInkTrigger: UInt64 = 0

    // Desktop Canvas overlays
    @Published public var pinnedCards: [PinnedCard] = []
    @Published public var highlights: [ScreenHighlight] = []
    @Published public var clickRipples: [ClickRipple] = []

    // Independent Agent Cursor overlay
    @Published public var agentCursorVisible: Bool = false
    @Published public var agentCursorTarget: CGPoint = CGPoint(x: 640, y: 400)
    @Published public var agentActionLabel: String? = nil

    // Notes & Permissions
    @Published public var notes: [ConversationNote] = []
    @Published public var permissions: PermissionStatus = Permissions.current()

    // Action callbacks wired by AppController
    public var onToggleVoice: (() -> Void)?
    public var onToggleMute: (() -> Void)?
    public var onInterrupt: (() -> Void)?
    public var onSubmitText: ((String) -> Void)?
    public var onFocusText: (() -> Void)?
    public var onReleaseFocus: (() -> Void)?
    public var onDismissOverlay: (() -> Void)?
    public var onOpenNotes: (() -> Void)?
    public var onOpenPermissions: (() -> Void)?
    public var onQuit: (() -> Void)?

    public init() {}

    public func refreshPermissions() {
        permissions = Permissions.current()
    }

    public func pinCard(title: String, body: String, badge: String = "INSIGHT") {
        let card = PinnedCard(title: title, body: body, badge: badge)
        if pinnedCards.count >= 4 {
            pinnedCards.removeFirst()
        }
        pinnedCards.append(card)
    }

    public func removeCard(id: UUID) {
        pinnedCards.removeAll { $0.id == id }
    }

    public func clearCards() {
        pinnedCards.removeAll()
    }

    public func addHighlight(screenRect: CGRect, caption: String) {
        let hl = ScreenHighlight(screenRect: screenRect, caption: caption)
        if highlights.count >= 6 {
            highlights.removeFirst()
        }
        highlights.append(hl)
    }

    public func clearHighlights() {
        highlights.removeAll()
    }

    public func triggerClickRipple(at point: CGPoint) {
        let ripple = ClickRipple(screenPoint: point)
        clickRipples.append(ripple)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            self?.clickRipples.removeAll { $0.id == ripple.id }
        }
    }

    public func appendNote(user: String, assistant: String) {
        let entry = ConversationNote(userPrompt: user, assistantReply: assistant)
        notes.insert(entry, at: 0)
        if notes.count > 80 {
            notes.removeLast(notes.count - 80)
        }
    }

    public func triggerSubmittedInk() {
        submitInkTrigger &+= 1
    }

    /// Hydrates `notes` from persisted `TaskRecord`s (newest first) on startup so history survives app restarts.
    public func hydrateNotes(from tasks: [TaskRecord], limit: Int = 80) {
        let hydrated: [ConversationNote] = tasks
            .filter { !$0.hidden }
            .compactMap { task in
                let prompt = task.request.trimmingCharacters(in: .whitespacesAndNewlines)
                let reply = (task.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !prompt.isEmpty || !reply.isEmpty else { return nil }
                let ts = task.deactivated ?? task.changed
                return ConversationNote(
                    timestamp: Date(timeIntervalSince1970: ts),
                    userPrompt: prompt,
                    assistantReply: reply
                )
            }
            .prefix(max(0, limit))
            .map { $0 }
        if !hydrated.isEmpty {
            notes = hydrated
        }
    }

    public func dismissAnswerPlatter() {
        showAnswerPlatter = false
        streamingAnswer = ""
    }

    /// Populates realistic showcase state for `--demo-ui` visual verification.
    public func applyDemoState(variant: String = "full") {
        isDemoMode = true
        let screen = NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1512, height: 982)
        switch variant {
        case "listening":
            phase = .listening
            isExpanded = true
            isTextComposing = false
            isVoiceActive = true
            audioRMS = 0.52
            audioPeak = 0.78
            statusText = "正在聆听…"
            liveTranscript = "帮我总结今天下午的日程安排并标注重要会议"
            showAnswerPlatter = false
        case "composing":
            phase = .composing
            isExpanded = true
            isTextComposing = true
            isVoiceActive = false
            composerText = "帮我检查当前页面有哪些待办事项？"
            statusText = "键入指令 · Enter 发送"
        case "orb":
            phase = .idle
            isExpanded = false
            isTextComposing = false
            isVoiceActive = false
            audioRMS = 0.14
            statusText = "就绪"
        default: // "full" showcase
            phase = .working
            isExpanded = true
            isTextComposing = false
            audioRMS = 0.42
            audioPeak = 0.65
            statusText = "点击 日历 · 下午日程"
            lastUserPrompt = "帮我整理今天下午的会议并重点标出需要准备材料的那场"
            streamingAnswer = "已为你扫描今日日历与待办事项：\n1. **14:00 架构评审会**（需提前 10 分钟打开设计文档）\n2. **16:30 Copilot Skydive 原生版验收**（重点演示 Liquid Glass + 120fps Metal 着色器）\n已将核心日程固定到右侧卡片，并在屏幕上标注了关键入口。"
            showAnswerPlatter = true
            pinnedCards = [
                PinnedCard(
                    title: "今日关键日程",
                    body: "• 14:00 架构评审会 (Teams)\n• 16:30 原生 Swift 版验收\n• 18:00 合并发布分支",
                    badge: "SCHEDULE"
                ),
                PinnedCard(
                    title: "准备清单",
                    body: "✓ 120fps Metal 液态球着色器\n✓ 原生 Liquid Glass 玻璃胶囊\n→ 实机截图对比验收",
                    badge: "ACTION"
                )
            ]
            highlights = [
                ScreenHighlight(
                    screenRect: CGRect(x: screen.width * 0.14, y: screen.height * 0.28, width: 290, height: 110),
                    caption: "关键会议入口 · 14:00 架构评审"
                )
            ]
            agentCursorVisible = true
            agentCursorTarget = CGPoint(x: screen.width * 0.14 + 145, y: screen.height * 0.28 + 55)
            agentActionLabel = "查看会议详情"
            triggerClickRipple(at: agentCursorTarget)
            triggerSubmittedInk()
        }
    }
}
