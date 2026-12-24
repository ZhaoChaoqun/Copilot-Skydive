import Combine
import Foundation

/// Dedicated lightweight leaf observable for immediate `<200ms` live voice transcript & turn
/// acknowledgement HUD feedback (`TTFAcknowledge`), isolated from top-level `AppState` so rapid
/// partial ASR updates never trigger `AppState.objectWillChange` fanout.
@MainActor
public final class TranscriptHUDModel: ObservableObject {
    public enum Phase: String, Equatable, Sendable {
        case hidden
        case listeningPartial
        case transcribing
        case acknowledged
    }

    public nonisolated static let maxDisplayCharacters = 48

    public private(set) var phase: Phase = .hidden
    public private(set) var text: String = ""
    public private(set) var source: String = "voice"
    public private(set) var revision: UInt64 = 0

    public init() {}

    public var isVisible: Bool {
        phase != .hidden && !text.isEmpty
    }

    /// Collapses newlines and runs of whitespace into a single clean HUD snippet capped at
    /// `maxCharacters` so live updates never cause multi-line expansion or layout jitter.
    public nonisolated static func formatSnippet(
        _ raw: String,
        maxCharacters: Int = maxDisplayCharacters
    ) -> String {
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return "" }
        let limit = max(2, maxCharacters)
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit - 1)) + "…"
    }

    @discardableResult
    public func showListeningPartial(_ rawText: String) -> Bool {
        let snippet = Self.formatSnippet(rawText)
        guard !snippet.isEmpty else {
            if phase == .listeningPartial {
                return clear()
            }
            return false
        }
        guard phase != .listeningPartial || text != snippet || source != "voice" else {
            return false
        }
        objectWillChange.send()
        phase = .listeningPartial
        text = snippet
        source = "voice"
        revision &+= 1
        return true
    }

    @discardableResult
    public func showTranscribing(partialText: String? = nil) -> Bool {
        let formatted = partialText.map { Self.formatSnippet($0) } ?? ""
        let display = formatted.isEmpty ? "转写中…" : formatted
        guard phase != .transcribing || text != display || source != "voice" else {
            return false
        }
        objectWillChange.send()
        phase = .transcribing
        text = display
        source = "voice"
        revision &+= 1
        return true
    }

    @discardableResult
    public func showAcknowledged(_ rawText: String, source: String) -> Bool {
        let snippet = Self.formatSnippet(rawText)
        guard !snippet.isEmpty else { return false }
        objectWillChange.send()
        phase = .acknowledged
        text = snippet
        self.source = source
        revision &+= 1
        return true
    }

    @discardableResult
    public func clearIfAcknowledged() -> Bool {
        guard phase == .acknowledged else { return false }
        return clear()
    }

    @discardableResult
    public func clear() -> Bool {
        guard phase != .hidden || !text.isEmpty else { return false }
        objectWillChange.send()
        phase = .hidden
        text = ""
        revision &+= 1
        return true
    }
}
