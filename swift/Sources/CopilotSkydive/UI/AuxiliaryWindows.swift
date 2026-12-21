import AppKit
import Foundation
import SwiftUI

// MARK: - Notes Window Controller

/// Floating Liquid Glass window displaying recent conversation notes and summaries.
public final class NotesWindowController {
    private let state: AppState
    private var window: NSWindow?
    private var hostingView: NSHostingView<NotesWindowView>?

    @MainActor
    internal var hostingViewSizingOptions: NSHostingSizingOptions? { hostingView?.sizingOptions }

    @MainActor
    public init(state: AppState) {
        self.state = state
    }

    @MainActor
    internal func ensureWindow() -> NSWindow {
        if let existing = window {
            return existing
        }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 560),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.appearance = NSAppearance(named: .darkAqua)
        win.title = "历史笔记与摘要"
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.isMovableByWindowBackground = true
        win.isOpaque = false
        win.backgroundColor = .clear
        win.level = .floating
        win.isReleasedWhenClosed = false
        win.minSize = NSSize(width: 420, height: 380)
        let hosting = NSHostingView(rootView: NotesWindowView(state: state))
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        win.contentView = hosting
        win.center()
        self.hostingView = hosting
        self.window = win
        return win
    }

    @MainActor
    public func show() {
        let win = ensureWindow()
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    @MainActor
    public func close() {
        window?.close()
    }
}

private struct NotesWindowView: View {
    @ObservedObject var state: AppState
    @State private var copiedNoteID: UUID? = nil

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "MM-dd HH:mm:ss"
        return df
    }()

    var body: some View {
        ZStack {
            LiquidGlassBackground(cornerRadius: 16, clearStyle: false, interactive: true)
                .ignoresSafeArea()

            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.11, green: 0.13, blue: 0.19).opacity(0.66),
                            Color(red: 0.08, green: 0.10, blue: 0.15).opacity(0.74)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .ignoresSafeArea()

            VStack(spacing: 0) {
                headerBar
                Divider()
                    .overlay(Color.white.opacity(0.16))

                if state.notes.isEmpty {
                    emptyState
                } else {
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            ForEach(state.notes) { note in
                                noteCard(note)
                            }
                        }
                        .padding(16)
                    }
                }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.9)
                .ignoresSafeArea()
        )
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
        .frame(minWidth: 420, minHeight: 380)
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "note.text")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.82))
            Text("历史笔记与摘要")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.96))
            Text("\(state.notes.count)")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.white.opacity(0.14)))
                .foregroundStyle(Color.white.opacity(0.82))

            Spacer()

            Button {
                state.notes.removeAll()
            } label: {
                Label("清空全部", systemImage: "trash")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(state.notes.isEmpty)
        }
        .padding(.leading, 76)
        .padding(.trailing, 16)
        .padding(.top, 12)
        .padding(.bottom, 12)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "sparkles")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(Color.white.opacity(0.70))
            Text("暂无历史笔记")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.95))
            Text("通过 ⌥Space 语音对话或 ⌥K 键入指令后，\n问答记录与摘要将自动归档在此处。")
                .font(.system(size: 12.5))
                .foregroundStyle(Color.white.opacity(0.72))
                .multilineTextAlignment(.center)
                .lineSpacing(3)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private func noteCard(_ note: ConversationNote) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(Self.timeFormatter.string(from: note.timestamp))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.68))
                Spacer()
                Button {
                    copyNote(note)
                } label: {
                    let isCopied = (copiedNoteID == note.id)
                    Label(isCopied ? "已复制" : "复制", systemImage: isCopied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            if !note.userPrompt.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "person.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.72))
                        .padding(.top, 2)
                    Text(note.userPrompt)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.96))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !note.assistantReply.isEmpty {
                Divider()
                    .overlay(Color.white.opacity(0.14))
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(red: 0.42, green: 0.78, blue: 1.0))
                        .padding(.top, 2)
                    Text(note.assistantReply)
                        .font(.system(size: 13))
                        .foregroundStyle(Color.white.opacity(0.90))
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.white.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.85)
        )
    }

    private func copyNote(_ note: ConversationNote) {
        let formatted: String
        if note.userPrompt.isEmpty {
            formatted = note.assistantReply
        } else if note.assistantReply.isEmpty {
            formatted = note.userPrompt
        } else {
            formatted = "Q: \(note.userPrompt)\n\nA: \(note.assistantReply)"
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(formatted, forType: .string)

        copiedNoteID = note.id
        let targetID = note.id
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if copiedNoteID == targetID {
                copiedNoteID = nil
            }
        }
    }
}

// MARK: - Permissions Window Controller

/// Native onboarding & live permission status window for Microphone, Screen Recording, and Accessibility.
public final class PermissionsWindowController: NSObject, NSWindowDelegate {
    private let state: AppState
    private var window: NSWindow?
    private var hostingView: NSHostingView<PermissionsWindowView>?
    private var refreshTimer: Timer?

    @MainActor
    internal var hostingViewSizingOptions: NSHostingSizingOptions? { hostingView?.sizingOptions }

    @MainActor
    public init(state: AppState) {
        self.state = state
        super.init()
    }

    deinit {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    @MainActor
    internal func ensureWindow() -> NSWindow {
        if let existing = window {
            return existing
        }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 380),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.appearance = NSAppearance(named: .darkAqua)
        win.title = "系统权限检查"
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.isMovableByWindowBackground = true
        win.isOpaque = false
        win.backgroundColor = .clear
        win.level = .floating
        win.isReleasedWhenClosed = false
        win.delegate = self
        let hosting = NSHostingView(rootView: PermissionsWindowView(state: state))
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        win.contentView = hosting
        win.center()
        self.hostingView = hosting
        self.window = win
        return win
    }

    @MainActor
    public func show() {
        state.refreshPermissions()
        let win = ensureWindow()
        startRefreshTimer()
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    @MainActor
    public func close() {
        stopRefreshTimer()
        window?.close()
    }

    @MainActor
    public func windowWillClose(_ notification: Notification) {
        stopRefreshTimer()
    }

    @MainActor
    private func startRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.state.refreshPermissions()
            }
        }
    }

    @MainActor
    private func stopRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }
}

private struct PermissionsWindowView: View {
    @ObservedObject var state: AppState

    var body: some View {
        ZStack {
            LiquidGlassBackground(cornerRadius: 16, clearStyle: false, interactive: true)
                .ignoresSafeArea()

            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.11, green: 0.13, blue: 0.19).opacity(0.66),
                            Color(red: 0.08, green: 0.10, blue: 0.15).opacity(0.74)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 16) {
                headerSection

                VStack(spacing: 10) {
                    permissionRow(
                        icon: "mic.fill",
                        title: "麦克风",
                        subtitle: "用于实时语音唤醒与全双工语音对话",
                        granted: state.permissions.microphone,
                        actionTitle: "请求授权",
                        action: {
                            Task { @MainActor in
                                let ok = await Permissions.requestMicrophoneIfNeeded()
                                state.refreshPermissions()
                                if !ok {
                                    Permissions.openPrivacyPane("microphone")
                                }
                            }
                        }
                    )

                    permissionRow(
                        icon: "display",
                        title: "屏幕录制",
                        subtitle: "用于 ScreenCaptureKit 屏幕感知与 Vision 文字识别",
                        granted: state.permissions.screenRecording,
                        actionTitle: "前往设置",
                        action: {
                            Permissions.promptScreenRecording()
                            Permissions.openPrivacyPane("screen")
                        }
                    )

                    permissionRow(
                        icon: "hand.tap.fill",
                        title: "辅助功能",
                        subtitle: "用于读取窗口控件树并执行点击、键入等桌面操控",
                        granted: state.permissions.accessibility,
                        actionTitle: "前往设置",
                        action: {
                            Permissions.promptAccessibility()
                            Permissions.openPrivacyPane("accessibility")
                        }
                    )
                }

                Spacer(minLength: 4)

                footerBar
            }
            .padding(.top, 36)
            .padding(.horizontal, 20)
            .padding(.bottom, 18)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.9)
                .ignoresSafeArea()
        )
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
        .frame(width: 480, height: 380)
    }

    private var headerSection: some View {
        HStack(spacing: 12) {
            Image(systemName: state.permissions.allGranted ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(state.permissions.allGranted ? Color.green : Color.orange)

            VStack(alignment: .leading, spacing: 3) {
                Text("系统权限检查")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.96))
                Text("授予以下 macOS 隐私权限后，状态会自动刷新为绿色。")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.white.opacity(0.74))
            }
        }
    }

    private func permissionRow(
        icon: String,
        title: String,
        subtitle: String,
        granted: Bool,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.white.opacity(0.11))
                    .frame(width: 36, height: 36)
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.92))
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.96))
                    statusBadge(granted: granted)
                }
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.white.opacity(0.72))
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if granted {
                Text("已就绪")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color(red: 0.42, green: 0.94, blue: 0.58))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.green.opacity(0.18)))
            } else {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Color.white.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(
                    granted ? Color.green.opacity(0.36) : Color.orange.opacity(0.36),
                    lineWidth: 0.9
                )
        )
    }

    private func statusBadge(granted: Bool) -> some View {
        HStack(spacing: 3) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 11))
            Text(granted ? "已授权" : "未授权")
                .font(.system(size: 10.5, weight: .semibold))
        }
        .foregroundStyle(granted ? Color(red: 0.42, green: 0.94, blue: 0.58) : Color.orange)
    }

    private var footerBar: some View {
        HStack {
            HStack(spacing: 6) {
                Circle()
                    .fill(state.permissions.allGranted ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(state.permissions.allGranted ? "所有核心权限均已就绪" : "正在实时监测权限变更…")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.white.opacity(0.76))
            }
            Spacer()
            Button {
                state.refreshPermissions()
            } label: {
                Label("刷新状态", systemImage: "arrow.clockwise")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }
}
