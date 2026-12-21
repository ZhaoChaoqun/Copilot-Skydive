import AppKit
import Foundation
import SwiftUI

/// Minimal in-memory history sheet backing `main.swift`'s `NotesWindowController`.
@MainActor
public final class NotesWindowController {
    private let state: AppState
    private var window: NSWindow?
    private var hostingView: NSHostingView<NotesWindowView>?

    internal var hostingViewSizingOptions: NSHostingSizingOptions? { hostingView?.sizingOptions }
    internal var windowAppearanceName: NSAppearance.Name? { window?.appearance?.name }

    public init(state: AppState) { self.state = state }

    internal func ensureWindow() -> NSWindow {
        if let existing = window { return existing }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.appearance = nil
        win.title = "历史记录"
        win.level = .floating
        win.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: NotesWindowView(state: state))
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        win.contentView = hosting
        win.center()
        hostingView = hosting
        window = win
        return win
    }

    public func show() {
        let win = ensureWindow()
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    public func close() { window?.close() }
}

private struct NotesWindowView: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("历史记录 (\(state.notes.count))").font(.headline)
                Spacer()
                Button("清空") { state.notes.removeAll() }.disabled(state.notes.isEmpty)
            }
            .padding(12)
            Divider()
            if state.notes.isEmpty {
                Spacer()
                Text("暂无记录").foregroundStyle(.secondary)
                Spacer()
            } else {
                List(state.notes) { note in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(note.userPrompt).font(.subheadline.weight(.semibold))
                        Text(note.assistantReply).font(.callout).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .frame(minWidth: 380, minHeight: 300)
    }
}

/// Minimal permissions status & System Settings jump sheet.
@MainActor
public final class PermissionsWindowController {
    private let state: AppState
    private var window: NSWindow?
    private var hostingView: NSHostingView<PermissionsWindowView>?

    internal var hostingViewSizingOptions: NSHostingSizingOptions? { hostingView?.sizingOptions }
    internal var windowAppearanceName: NSAppearance.Name? { window?.appearance?.name }

    public init(state: AppState) { self.state = state }

    internal func ensureWindow() -> NSWindow {
        if let existing = window { return existing }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.appearance = nil
        win.title = "系统权限检查"
        win.level = .floating
        win.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: PermissionsWindowView(state: state))
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        win.contentView = hosting
        win.center()
        hostingView = hosting
        window = win
        return win
    }

    public func show() {
        state.refreshPermissions()
        let win = ensureWindow()
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    public func close() { window?.close() }
}

private struct PermissionsWindowView: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            permissionRow("屏幕录制", granted: state.permissions.screenRecording) {
                Permissions.openPrivacyPane("screen")
            }
            permissionRow("辅助功能", granted: state.permissions.accessibility) {
                Permissions.openPrivacyPane("accessibility")
            }
            permissionRow("麦克风", granted: state.permissions.microphone) {
                Permissions.openPrivacyPane("microphone")
            }
            Spacer()
            HStack {
                Spacer()
                Button("刷新状态") { state.refreshPermissions() }
            }
        }
        .padding(16)
        .frame(width: 420, height: 220)
    }

    private func permissionRow(_ title: String, granted: Bool, openSettings: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(granted ? .green : .orange)
            Text(title).font(.body.weight(.medium))
            Spacer()
            if !granted {
                Button("打开系统设置", action: openSettings)
            } else {
                Text("已授权").foregroundStyle(.secondary)
            }
        }
    }
}
