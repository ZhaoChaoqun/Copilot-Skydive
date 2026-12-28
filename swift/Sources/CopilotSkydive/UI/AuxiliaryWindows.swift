import AppKit
import Foundation
import SwiftUI

/// Tab selection for `NotesWindowController` ("历史记录与记忆").
public enum NotesWindowTab: String, CaseIterable, Hashable, Sendable {
    case memory = "长期记忆"
    case history = "会话历史"
}

@MainActor
private final class WeakNotesControllerBox {
    weak var controller: NotesWindowController?
    init(_ controller: NotesWindowController) {
        self.controller = controller
    }
}

/// Transparent history + persistent long-term memory manager backing `main.swift`'s `NotesWindowController`.
@MainActor
public final class NotesWindowController {
    private let state: AppState
    public let vfsMemory: VFSMemoryStore
    private var window: NSWindow?
    private var hostingView: NSHostingView<NotesWindowView>?
    private var willCloseObserver: NSObjectProtocol?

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
        win.level = resolveOverlayWindowLevel(.floating)
        win.isReleasedWhenClosed = false
        if isRunningUnderXCTest {
            win.isExcludedFromWindowsMenu = true
        }
        let hosting = NSHostingView(
            rootView: NotesWindowView(
                state: state,
                controllerBox: WeakNotesControllerBox(self),
                storageDirectoryPath: storageDirectoryPath
            )
        )
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        win.contentView = hosting
        win.center()
        hostingView = hosting
        window = win
        if let oldObs = willCloseObserver {
            NotificationCenter.default.removeObserver(oldObs)
        }
        let ownerID = ObjectIdentifier(self)
        willCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: win,
            queue: .main
        ) { _ in
            SkydiveOwnWindowRegistry.shared.unregisterAll(for: ownerID)
        }
        SkydiveOwnWindowRegistry.shared.setWindows(
            [.init(windowNumber: win.windowNumber, screenRectCG: win.isVisible ? appKitRectToCG(win.frame) : nil)],
            for: ownerID
        )
        return win
    }

    public func show() {
        let win = ensureWindow()
        Task { @MainActor [weak self] in
            await self?.refreshMemoryFromDisk()
        }
        orderOverlayPanelKeyOrBack(win, activateApp: true)
        SkydiveOwnWindowRegistry.shared.setWindows(
            [.init(windowNumber: win.windowNumber, screenRectCG: win.isVisible ? appKitRectToCG(win.frame) : nil)],
            for: ObjectIdentifier(self)
        )
    }

    public func close() {
        SkydiveOwnWindowRegistry.shared.unregisterAll(for: ObjectIdentifier(self))
        window?.close()
    }

    deinit {
        if let obs = willCloseObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        SkydiveOwnWindowRegistry.shared.unregisterAll(for: ObjectIdentifier(self))
        let winRef = window
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                winRef?.orderOut(nil)
            }
        }
    }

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

    public func readRawContentWithGeneration(for file: VFSVirtualFile) async -> (content: String, generation: UInt64) {
        let snapshot = await vfsMemory.snapshotForConsolidation()
        switch file {
        case .memory:
            return (snapshot.memory, snapshot.generation)
        case .preferences:
            return (snapshot.preferences, snapshot.generation)
        case .notes:
            let content = await vfsMemory.read(.notes)
            let gen = await vfsMemory.currentGeneration()
            return (content, gen)
        }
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

    @discardableResult
    public func deleteMemoryEntry(matching entry: String, in file: VFSVirtualFile) async -> String? {
        do {
            let removed = try await vfsMemory.deleteEntry(matching: entry, in: file)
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

    /// Saves raw Markdown content to `file`. When `expectedGeneration` is supplied and the file's store
    /// generation changed concurrently, aborts without overwriting and returns `false` after refreshing UI state.
    @discardableResult
    public func saveRawContent(
        _ content: String,
        to file: VFSVirtualFile,
        expectedGeneration: UInt64? = nil
    ) async -> Bool {
        do {
            let outcome = try await vfsMemory.transform(file, expectedGeneration: expectedGeneration) { _ in content }
            await refreshMemoryFromDisk()
            guard outcome.applied else {
                return false
            }
            let beforeEntries = VFSMemoryStore.parseEntries(from: outcome.before)
            let afterEntries = VFSMemoryStore.parseEntries(from: outcome.after)
            let notices = Self.diffNotices(file: file, before: beforeEntries, after: afterEntries)
            if !notices.isEmpty {
                state.onMemoryStoreMutated?(notices)
            }
            return true
        } catch {
            state.lastError = error.localizedDescription
            return false
        }
    }

    public func clearAllMemory() async {
        state.onMemoryCleared?()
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
    let controllerBox: WeakNotesControllerBox
    let storageDirectoryPath: String

    @State private var selectedTab: NotesWindowTab = .memory
    @State private var newMemoryInput: String = ""
    @State private var newPreferenceInput: String = ""
    @State private var isEditingMemoryRaw: Bool = false
    @State private var isEditingPreferencesRaw: Bool = false
    @State private var memoryRawDraft: String = ""
    @State private var preferencesRawDraft: String = ""
    @State private var memoryRawBaseGeneration: UInt64? = nil
    @State private var preferencesRawBaseGeneration: UInt64? = nil
    @State private var memoryRawConflictMessage: String? = nil
    @State private var preferencesRawConflictMessage: String? = nil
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
            await controllerBox.controller?.refreshMemoryFromDisk()
        }
        .confirmationDialog(
            "确定要清空全部长期记忆和偏好设置吗？",
            isPresented: $showClearAllConfirm,
            titleVisibility: .visible
        ) {
            Button("清空全部记忆", role: .destructive) {
                Task {
                    await controllerBox.controller?.clearAllMemory()
                    if isEditingMemoryRaw {
                        memoryRawDraft = ""
                        memoryRawBaseGeneration = await controllerBox.controller?.readRawContentWithGeneration(for: .memory).generation
                        memoryRawConflictMessage = nil
                    }
                    if isEditingPreferencesRaw {
                        preferencesRawDraft = ""
                        preferencesRawBaseGeneration = await controllerBox.controller?.readRawContentWithGeneration(for: .preferences).generation
                        preferencesRawConflictMessage = nil
                    }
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
                        rawBaseGeneration: $memoryRawBaseGeneration,
                        rawConflictMessage: $memoryRawConflictMessage,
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
                        rawBaseGeneration: $preferencesRawBaseGeneration,
                        rawConflictMessage: $preferencesRawConflictMessage,
                        file: .preferences
                    )
                }
                .padding(14)
            }

            Divider()

            HStack(spacing: 8) {
                Text(storageDirectoryPath)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(storageDirectoryPath)

                Spacer()

                Button("刷新") {
                    Task {
                        guard let controller = controllerBox.controller else { return }
                        await controller.refreshMemoryFromDisk()
                        if isEditingMemoryRaw {
                            let loaded = await controller.readRawContentWithGeneration(for: .memory)
                            memoryRawDraft = loaded.content
                            memoryRawBaseGeneration = loaded.generation
                            memoryRawConflictMessage = nil
                        }
                        if isEditingPreferencesRaw {
                            let loaded = await controller.readRawContentWithGeneration(for: .preferences)
                            preferencesRawDraft = loaded.content
                            preferencesRawBaseGeneration = loaded.generation
                            preferencesRawConflictMessage = nil
                        }
                    }
                }
                .controlSize(.small)

                Button("在 Finder 中打开") {
                    controllerBox.controller?.revealStorageInFinder()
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
        rawBaseGeneration: Binding<UInt64?>,
        rawConflictMessage: Binding<String?>,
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
                        rawConflictMessage.wrappedValue = nil
                    } else {
                        Task {
                            guard let controller = controllerBox.controller else { return }
                            let loaded = await controller.readRawContentWithGeneration(for: file)
                            rawDraft.wrappedValue = loaded.content
                            rawBaseGeneration.wrappedValue = loaded.generation
                            rawConflictMessage.wrappedValue = nil
                            isEditingRaw.wrappedValue = true
                        }
                    }
                }
                .controlSize(.small)
            }

            if isEditingRaw.wrappedValue {
                if let conflict = rawConflictMessage.wrappedValue {
                    Text(conflict)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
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
                        rawConflictMessage.wrappedValue = nil
                    }
                    .controlSize(.small)
                    Button("保存") {
                        let draft = rawDraft.wrappedValue
                        let expectedGen = rawBaseGeneration.wrappedValue
                        Task {
                            guard let controller = controllerBox.controller else { return }
                            let saved = await controller.saveRawContent(draft, to: file, expectedGeneration: expectedGen)
                            if saved {
                                rawConflictMessage.wrappedValue = nil
                                isEditingRaw.wrappedValue = false
                            } else {
                                let latest = await controller.readRawContentWithGeneration(for: file)
                                rawDraft.wrappedValue = latest.content
                                rawBaseGeneration.wrappedValue = latest.generation
                                rawConflictMessage.wrappedValue = "磁盘内容已在后台更新，已为你刷新最新内容，请确认后再次保存。"
                            }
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
                        ForEach(Array(entries.enumerated()), id: \.element) { idx, entry in
                            HStack(alignment: .top, spacing: 8) {
                                Text("•")
                                    .foregroundStyle(.secondary)
                                Text(entry)
                                    .font(.callout)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Button {
                                    Task {
                                        _ = await controllerBox.controller?.deleteMemoryEntry(matching: entry, in: file)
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
                                _ = await controllerBox.controller?.addMemoryEntry(candidate, to: file)
                            }
                        }
                    Button("添加") {
                        let candidate = inputText.wrappedValue
                        inputText.wrappedValue = ""
                        Task {
                            _ = await controllerBox.controller?.addMemoryEntry(candidate, to: file)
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
    private var willCloseObserver: NSObjectProtocol?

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
        win.level = resolveOverlayWindowLevel(.floating)
        win.isReleasedWhenClosed = false
        if isRunningUnderXCTest {
            win.isExcludedFromWindowsMenu = true
        }
        let hosting = NSHostingView(rootView: PermissionsWindowView(state: state))
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        win.contentView = hosting
        win.center()
        hostingView = hosting
        window = win
        if let oldObs = willCloseObserver {
            NotificationCenter.default.removeObserver(oldObs)
        }
        let ownerID = ObjectIdentifier(self)
        willCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: win,
            queue: .main
        ) { _ in
            SkydiveOwnWindowRegistry.shared.unregisterAll(for: ownerID)
        }
        SkydiveOwnWindowRegistry.shared.setWindows(
            [.init(windowNumber: win.windowNumber, screenRectCG: win.isVisible ? appKitRectToCG(win.frame) : nil)],
            for: ownerID
        )
        return win
    }

    public func show() {
        state.refreshPermissions()
        let win = ensureWindow()
        orderOverlayPanelKeyOrBack(win, activateApp: true)
        SkydiveOwnWindowRegistry.shared.setWindows(
            [.init(windowNumber: win.windowNumber, screenRectCG: win.isVisible ? appKitRectToCG(win.frame) : nil)],
            for: ObjectIdentifier(self)
        )
    }

    public func close() {
        SkydiveOwnWindowRegistry.shared.unregisterAll(for: ObjectIdentifier(self))
        window?.close()
    }

    deinit {
        if let obs = willCloseObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        SkydiveOwnWindowRegistry.shared.unregisterAll(for: ObjectIdentifier(self))
        let winRef = window
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                winRef?.orderOut(nil)
            }
        }
    }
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
