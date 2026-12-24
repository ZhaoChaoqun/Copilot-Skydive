import AppKit
import Foundation
import SwiftUI

/// Tab selection for `NotesWindowController` ("历史记录与记忆").
public enum NotesWindowTab: String, CaseIterable, Hashable, Sendable {
    case memory = "长期记忆"
    case history = "会话历史"
}

/// Transparent history + persistent long-term memory manager backing `main.swift`'s `NotesWindowController`.
@MainActor
public final class NotesWindowController {
    private let state: AppState
    public let vfsMemory: VFSMemoryStore
    private var window: NSWindow?
    private var hostingView: NSHostingView<NotesWindowView>?

    internal var hostingViewSizingOptions: NSHostingSizingOptions? { hostingView?.sizingOptions }
    internal var windowAppearanceName: NSAppearance.Name? { window?.appearance?.name }
    internal var windowTitle: String? { window?.title }
    public var storageDirectoryPath: String { vfsMemory.rootDirectory.path }

    public init(state: AppState, vfsMemory: VFSMemoryStore? = nil) {
        self.state = state
        if let vfsMemory {
            self.vfsMemory = vfsMemory
        } else if NSClassFromString("XCTestCase") != nil {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("skydive-ui-vfs-\(UUID().uuidString)", isDirectory: true)
            self.vfsMemory = VFSMemoryStore(rootDirectory: tmp)
        } else {
            self.vfsMemory = VFSMemoryStore()
        }
    }

    internal func ensureWindow() -> NSWindow {
        if let existing = window { return existing }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 520),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.appearance = nil
        win.title = "历史记录与记忆"
        win.level = .floating
        win.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: NotesWindowView(state: state, controller: self))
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
        Task { @MainActor [weak self] in
            await self?.refreshMemoryFromDisk()
        }
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    public func close() { window?.close() }

    // MARK: - Persistent Memory Operations (Atomic VFS + Live Tier-2 Notification)

    public func refreshMemoryFromDisk() async {
        let memory = await vfsMemory.readEntries(from: .memory)
        let prefs = await vfsMemory.readEntries(from: .preferences)
        if state.memoryEntries != memory {
            state.memoryEntries = memory
        }
        if state.preferenceEntries != prefs {
            state.preferenceEntries = prefs
        }
    }

    public func readRawContent(for file: VFSVirtualFile) async -> String {
        await vfsMemory.read(file)
    }

    @discardableResult
    public func addMemoryEntry(_ rawText: String, to file: VFSVirtualFile) async -> [String] {
        let cleaned = VFSMemoryStore.normalizeBulletEntry(rawText)
        guard !cleaned.isEmpty else { return [] }
        do {
            let added = try await vfsMemory.upsertEntries([cleaned], in: file)
            await refreshMemoryFromDisk()
            if !added.isEmpty {
                let notices = added.map { "+ Added to \(file.filename): \($0)" }
                state.onMemoryStoreMutated?(notices)
            }
            return added
        } catch {
            state.lastError = error.localizedDescription
            return []
        }
    }

    @discardableResult
    public func deleteMemoryEntry(at index: Int, in file: VFSVirtualFile) async -> String? {
        do {
            let removed = try await vfsMemory.deleteEntry(at: index, in: file)
            await refreshMemoryFromDisk()
            if let removed {
                state.onMemoryStoreMutated?(["- Removed from \(file.filename): \(removed)"])
            }
            return removed
        } catch {
            state.lastError = error.localizedDescription
            return nil
        }
    }

    public func saveRawContent(_ content: String, to file: VFSVirtualFile) async {
        let beforeEntries = await vfsMemory.readEntries(from: file)
        do {
            try await vfsMemory.write(file, content: content)
            await refreshMemoryFromDisk()
            let afterEntries = await vfsMemory.readEntries(from: file)
            let notices = Self.diffNotices(file: file, before: beforeEntries, after: afterEntries)
            if !notices.isEmpty {
                state.onMemoryStoreMutated?(notices)
            }
        } catch {
            state.lastError = error.localizedDescription
        }
    }

    public func clearAllMemory() async {
        let hadMemory = !(await vfsMemory.readEntries(from: .memory)).isEmpty
        let hadPrefs = !(await vfsMemory.readEntries(from: .preferences)).isEmpty
        do {
            try await vfsMemory.delete(.memory)
            try await vfsMemory.delete(.preferences)
            await refreshMemoryFromDisk()
            var notices: [String] = []
            if hadMemory { notices.append("Cleared \(VFSVirtualFile.memory.filename)") }
            if hadPrefs { notices.append("Cleared \(VFSVirtualFile.preferences.filename)") }
            if !notices.isEmpty {
                state.onMemoryStoreMutated?(notices)
            }
        } catch {
            state.lastError = error.localizedDescription
        }
    }

    public func revealStorageInFinder() {
        let dir = vfsMemory.rootDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    private static func diffNotices(file: VFSVirtualFile, before: [String], after: [String]) -> [String] {
        if after.isEmpty && !before.isEmpty {
            return ["Cleared \(file.filename)"]
        }
        let beforeKeys = Set(before.map(VFSMemoryStore.normalizedComparisonKey))
        let afterKeys = Set(after.map(VFSMemoryStore.normalizedComparisonKey))
        var notices: [String] = []
        for item in after where !beforeKeys.contains(VFSMemoryStore.normalizedComparisonKey(item)) {
            notices.append("+ Added to \(file.filename): \(item)")
        }
        for item in before where !afterKeys.contains(VFSMemoryStore.normalizedComparisonKey(item)) {
            notices.append("- Removed from \(file.filename): \(item)")
        }
        return notices
    }
}

private struct NotesWindowView: View {
    @ObservedObject var state: AppState
    let controller: NotesWindowController

    @State private var selectedTab: NotesWindowTab = .memory
    @State private var newMemoryInput: String = ""
    @State private var newPreferenceInput: String = ""
    @State private var isEditingMemoryRaw: Bool = false
    @State private var isEditingPreferencesRaw: Bool = false
    @State private var memoryRawDraft: String = ""
    @State private var preferencesRawDraft: String = ""
    @State private var showClearAllConfirm: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("", selection: $selectedTab) {
                    ForEach(NotesWindowTab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 260)

                Spacer()

                if selectedTab == .history {
                    Text("\(state.notes.count) 条")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("清空") { state.notes.removeAll() }
                        .disabled(state.notes.isEmpty)
                } else {
                    Text("\(state.memoryEntries.count + state.preferenceEntries.count) 条记忆")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            switch selectedTab {
            case .memory:
                memoryTabBody
            case .history:
                historyTabBody
            }
        }
        .frame(minWidth: 460, minHeight: 380)
        .task {
            await controller.refreshMemoryFromDisk()
        }
        .confirmationDialog(
            "确定要清空全部长期记忆和偏好设置吗？",
            isPresented: $showClearAllConfirm,
            titleVisibility: .visible
        ) {
            Button("清空全部记忆", role: .destructive) {
                Task {
                    await controller.clearAllMemory()
                    if isEditingMemoryRaw { memoryRawDraft = "" }
                    if isEditingPreferencesRaw { preferencesRawDraft = "" }
                }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private var memoryTabBody: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    memorySectionCard(
                        title: "通用记忆 (memory.md)",
                        placeholder: "添加记忆，例如联系人英文检索名或常用项目路径…",
                        emptyHint: "暂无通用记忆，可手动添加或由会话自动提炼。",
                        entries: state.memoryEntries,
                        inputText: $newMemoryInput,
                        isEditingRaw: $isEditingMemoryRaw,
                        rawDraft: $memoryRawDraft,
                        file: .memory
                    )

                    memorySectionCard(
                        title: "偏好设置 (preferences.md)",
                        placeholder: "添加偏好，例如默认回复语言或工作流习惯…",
                        emptyHint: "暂无偏好设置，可手动添加或在对话中要求记住。",
                        entries: state.preferenceEntries,
                        inputText: $newPreferenceInput,
                        isEditingRaw: $isEditingPreferencesRaw,
                        rawDraft: $preferencesRawDraft,
                        file: .preferences
                    )
                }
                .padding(14)
            }

            Divider()

            HStack(spacing: 8) {
                Text(controller.storageDirectoryPath)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(controller.storageDirectoryPath)

                Spacer()

                Button("刷新") {
                    Task {
                        await controller.refreshMemoryFromDisk()
                        if isEditingMemoryRaw {
                            memoryRawDraft = await controller.readRawContent(for: .memory)
                        }
                        if isEditingPreferencesRaw {
                            preferencesRawDraft = await controller.readRawContent(for: .preferences)
                        }
                    }
                }
                .controlSize(.small)

                Button("在 Finder 中打开") {
                    controller.revealStorageInFinder()
                }
                .controlSize(.small)

                Button("清空全部记忆", role: .destructive) {
                    showClearAllConfirm = true
                }
                .controlSize(.small)
                .disabled(state.memoryEntries.isEmpty && state.preferenceEntries.isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private func memorySectionCard(
        title: String,
        placeholder: String,
        emptyHint: String,
        entries: [String],
        inputText: Binding<String>,
        isEditingRaw: Binding<Bool>,
        rawDraft: Binding<String>,
        file: VFSVirtualFile
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title)
                    .font(.headline)
                Text("(\(entries.count))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(isEditingRaw.wrappedValue ? "返回列表" : "编辑原文") {
                    if isEditingRaw.wrappedValue {
                        isEditingRaw.wrappedValue = false
                    } else {
                        Task {
                            rawDraft.wrappedValue = await controller.readRawContent(for: file)
                            isEditingRaw.wrappedValue = true
                        }
                    }
                }
                .controlSize(.small)
            }

            if isEditingRaw.wrappedValue {
                TextEditor(text: rawDraft)
                    .font(.system(.callout, design: .monospaced))
                    .frame(minHeight: 110, maxHeight: 180)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                    )
                HStack {
                    Spacer()
                    Button("取消") {
                        isEditingRaw.wrappedValue = false
                    }
                    .controlSize(.small)
                    Button("保存") {
                        let draft = rawDraft.wrappedValue
                        Task {
                            await controller.saveRawContent(draft, to: file)
                            isEditingRaw.wrappedValue = false
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            } else {
                if entries.isEmpty {
                    Text(emptyHint)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(entries.enumerated()), id: \.offset) { idx, entry in
                            HStack(alignment: .top, spacing: 8) {
                                Text("•")
                                    .foregroundStyle(.secondary)
                                Text(entry)
                                    .font(.callout)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Button {
                                    Task {
                                        _ = await controller.deleteMemoryEntry(at: idx, in: file)
                                    }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("删除此条记忆")
                            }
                            .padding(.vertical, 2)
                            if idx < entries.count - 1 {
                                Divider()
                            }
                        }
                    }
                }

                HStack(spacing: 8) {
                    TextField(placeholder, text: inputText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            let candidate = inputText.wrappedValue
                            inputText.wrappedValue = ""
                            Task {
                                _ = await controller.addMemoryEntry(candidate, to: file)
                            }
                        }
                    Button("添加") {
                        let candidate = inputText.wrappedValue
                        inputText.wrappedValue = ""
                        Task {
                            _ = await controller.addMemoryEntry(candidate, to: file)
                        }
                    }
                    .disabled(inputText.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.secondary.opacity(0.18), lineWidth: 1)
        )
    }

    private var historyTabBody: some View {
        Group {
            if state.notes.isEmpty {
                VStack {
                    Spacer()
                    Text("暂无记录").foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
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
