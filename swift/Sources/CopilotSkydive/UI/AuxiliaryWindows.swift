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
    internal var windowAppearanceName: NSAppearance.Name? { window?.appearance?.name }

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
        // Leave appearance nil so AppKit & NSGlassEffectView follow system Light/Dark Mode automatically.
        win.appearance = nil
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
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var state: AppState
    @State private var copiedNoteID: UUID? = nil

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "MM-dd HH:mm:ss"
        return df
    }()

    var body: some View {
        let palette = GlassPalette(colorScheme)

        ZStack {
            LiquidGlassBackground(cornerRadius: 16, tintColor: nil, clearStyle: false, interactive: true)
                .ignoresSafeArea()

            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: palette.subtleVeilColors,
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .ignoresSafeArea()

            VStack(spacing: 0) {
                headerBar(palette: palette)
                Divider()
                    .overlay(palette.hairline)

                if state.notes.isEmpty {
                    emptyState(palette: palette)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            ForEach(state.notes) { note in
                                noteCard(note, palette: palette)
                            }
                        }
                        .padding(16)
                    }
                }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            palette.rimTopLeading,
                            palette.rimMid,
                            Color.clear,
                            palette.rimBottomTrailing
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1.0
                )
                .ignoresSafeArea()
        )
        .frame(minWidth: 420, minHeight: 380)
    }

    private func headerBar(palette: GlassPalette) -> some View {
        HStack(spacing: 10) {
            BrandMarkView(phase: .idle, audioLevel: 0, size: 24, showPhaseRing: false)
            Text("历史笔记与摘要")
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .foregroundStyle(palette.primaryText)
            Text("\(state.notes.count)")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(
                    Capsule()
                        .fill(palette.controlFill)
                        .overlay(
                            Capsule()
                                .strokeBorder(palette.controlBorder, lineWidth: 0.65)
                        )
                )
                .foregroundStyle(palette.secondaryText)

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

    private func emptyState(palette: GlassPalette) -> some View {
        VStack(spacing: 12) {
            Spacer()
            BrandMarkView(phase: .idle, audioLevel: 0, size: 40, showPhaseRing: false)
                .opacity(0.9)
            Text("暂无历史笔记")
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .foregroundStyle(palette.primaryText)
            Text("通过 \(state.voiceHotkeyLabel) 语音对话或 ⌥K 键入指令后，\n问答记录与摘要将自动归档在此处。")
                .font(.system(size: 12.5))
                .foregroundStyle(palette.secondaryText)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private func noteCard(_ note: ConversationNote, palette: GlassPalette) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(Self.timeFormatter.string(from: note.timestamp))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.tertiaryText)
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
                        .foregroundStyle(palette.iconMuted)
                        .padding(.top, 2)
                    Text(note.userPrompt)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.primaryText)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !note.assistantReply.isEmpty {
                Divider()
                    .overlay(palette.hairline)
                HStack(alignment: .top, spacing: 8) {
                    BrandMarkView(phase: .idle, audioLevel: 0, size: 15, showPhaseRing: false)
                        .padding(.top, 1)
                    Text(note.assistantReply)
                        .font(.system(size: 13))
                        .foregroundStyle(palette.primaryText)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.rowSurfaceFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.controlBorder, lineWidth: 0.85)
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
    internal var windowAppearanceName: NSAppearance.Name? { window?.appearance?.name }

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
        // Leave appearance nil so AppKit & NSGlassEffectView follow system Light/Dark Mode automatically.
        win.appearance = nil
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
        let appState = self.state
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak appState] _ in
            Task { @MainActor [weak appState] in
                appState?.refreshPermissions()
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
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var state: AppState

    var body: some View {
        let palette = GlassPalette(colorScheme)

        ZStack {
            LiquidGlassBackground(cornerRadius: 16, tintColor: nil, clearStyle: false, interactive: true)
                .ignoresSafeArea()

            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: palette.subtleVeilColors,
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 16) {
                headerSection(palette: palette)

                VStack(spacing: 10) {
                    permissionRow(
                        icon: "mic.fill",
                        title: "麦克风",
                        subtitle: "用于实时语音唤醒与全双工语音对话",
                        granted: state.permissions.microphone,
                        actionTitle: "请求授权",
                        palette: palette,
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
                        palette: palette,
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
                        palette: palette,
                        action: {
                            Permissions.promptAccessibility()
                            Permissions.openPrivacyPane("accessibility")
                        }
                    )
                }

                Spacer(minLength: 4)

                footerBar(palette: palette)
            }
            .padding(.top, 36)
            .padding(.horizontal, 20)
            .padding(.bottom, 18)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            palette.rimTopLeading,
                            palette.rimMid,
                            Color.clear,
                            palette.rimBottomTrailing
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1.0
                )
                .ignoresSafeArea()
        )
        .frame(width: 480, height: 380)
    }

    private func headerSection(palette: GlassPalette) -> some View {
        HStack(spacing: 12) {
            BrandMarkView(phase: .idle, audioLevel: 0, size: 24, showPhaseRing: false)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("系统权限检查")
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .foregroundStyle(palette.primaryText)
                    Image(systemName: state.permissions.allGranted ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(state.permissions.allGranted ? palette.accentGreen : palette.accentAmber)
                }
                Text("授予以下 macOS 隐私权限后，状态会自动刷新为绿色。")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.secondaryText)
            }
        }
    }

    private func permissionRow(
        icon: String,
        title: String,
        subtitle: String,
        granted: Bool,
        actionTitle: String,
        palette: GlassPalette,
        action: @escaping () -> Void
    ) -> some View {
        let statusColor = granted ? palette.accentGreen : palette.accentAmber

        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.controlFill)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(palette.controlBorder, lineWidth: 0.7)
                    )
                    .frame(width: 36, height: 36)
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(palette.iconPrimary)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(palette.primaryText)
                    statusBadge(granted: granted, palette: palette)
                }
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.secondaryText)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if granted {
                Text("已就绪")
                    .font(.system(size: 11.5, weight: .medium, design: .rounded))
                    .foregroundStyle(palette.accentGreen)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(palette.accentGreen.opacity(palette.isDark ? 0.18 : 0.14))
                    )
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
                .fill(palette.rowSurfaceFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(
                    statusColor.opacity(palette.isDark ? 0.36 : 0.40),
                    lineWidth: 0.9
                )
        )
    }

    private func statusBadge(granted: Bool, palette: GlassPalette) -> some View {
        HStack(spacing: 3) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 11))
            Text(granted ? "已授权" : "未授权")
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
        }
        .foregroundStyle(granted ? palette.accentGreen : palette.accentAmber)
    }

    private func footerBar(palette: GlassPalette) -> some View {
        HStack {
            HStack(spacing: 6) {
                Circle()
                    .fill(state.permissions.allGranted ? palette.accentGreen : palette.accentAmber)
                    .frame(width: 7, height: 7)
                Text(state.permissions.allGranted ? "所有核心权限均已就绪" : "正在实时监测权限变更…")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.secondaryText)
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
