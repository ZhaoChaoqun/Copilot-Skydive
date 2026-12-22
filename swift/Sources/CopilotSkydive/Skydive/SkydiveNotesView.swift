import Foundation
import SwiftUI

/// SwiftUI view for inspecting & editing Skydive VFS notes (`notes.md`, `memory.md`, `preferences.md`)
/// backed by `VFSMemoryStore` + `ApplyPatchProcessor` (`SkydiveNotesView`).
public struct SkydiveNotesView: View {
    private let store: VFSMemoryStore
    @State private var selectedFile: String = "notes.md"
    @State private var content: String = ""
    @State private var statusMessage: String = ""

    private let availableFiles = ["notes.md", "memory.md", "preferences.md"]

    public init(store: VFSMemoryStore = VFSMemoryStore()) {
        self.store = store
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("VFS File", selection: $selectedFile) {
                    ForEach(availableFiles, id: \.self) { file in
                        Text(file).tag(file)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: selectedFile) { _, _ in reload() }

                Button("Reload") { reload() }
                Button("Save") { save() }
            }

            TextEditor(text: $content)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 220)

            if !statusMessage.isEmpty {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .onAppear { reload() }
    }

    private func reload() {
        let file = selectedFile
        let store = self.store
        Task {
            let loaded = (try? await store.read(path: file)) ?? ""
            await MainActor.run {
                content = loaded
                statusMessage = "Loaded \(file) (\(loaded.count) chars)"
            }
        }
    }

    private func save() {
        let file = selectedFile
        let text = content
        let store = self.store
        Task {
            do {
                try await store.write(path: file, content: text)
                await MainActor.run {
                    statusMessage = "Saved \(file)"
                }
            } catch {
                await MainActor.run {
                    statusMessage = "Save failed: \(error.localizedDescription)"
                }
            }
        }
    }
}
