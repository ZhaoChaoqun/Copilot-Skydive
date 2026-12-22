import AppKit
import CoreGraphics
import Foundation
import SwiftUI

/// Typography & inline `[[sf:...]]` SF Symbol layer for `label` commands (`DrawingLabelLayer`).
public enum DrawingLabelLayer {
    public struct StyleSpec: Equatable, Sendable {
        public let name: String
        public let points: CGFloat
        public let lineHeight: CGFloat
        public let defaultWeight: Font.Weight

        public init(name: String, points: CGFloat, lineHeight: CGFloat, defaultWeight: Font.Weight) {
            self.name = name
            self.points = points
            self.lineHeight = lineHeight
            self.defaultWeight = defaultWeight
        }
    }

    /// All 11 Apple Dynamic Type styles aligned 1:1 with original ChatGPT Skydive.
    public static let styles: [String: StyleSpec] = [
        "largetitle": StyleSpec(name: "largetitle", points: 26, lineHeight: 32, defaultWeight: .bold),
        "title1": StyleSpec(name: "title1", points: 22, lineHeight: 26, defaultWeight: .bold),
        "title2": StyleSpec(name: "title2", points: 17, lineHeight: 22, defaultWeight: .semibold),
        "title3": StyleSpec(name: "title3", points: 15, lineHeight: 20, defaultWeight: .semibold),
        "headline": StyleSpec(name: "headline", points: 13, lineHeight: 16, defaultWeight: .semibold),
        "body": StyleSpec(name: "body", points: 13, lineHeight: 16, defaultWeight: .regular),
        "callout": StyleSpec(name: "callout", points: 12, lineHeight: 15, defaultWeight: .regular),
        "subheadline": StyleSpec(name: "subheadline", points: 11, lineHeight: 14, defaultWeight: .regular),
        "footnote": StyleSpec(name: "footnote", points: 10, lineHeight: 13, defaultWeight: .regular),
        "caption1": StyleSpec(name: "caption1", points: 10, lineHeight: 13, defaultWeight: .regular),
        "caption2": StyleSpec(name: "caption2", points: 10, lineHeight: 13, defaultWeight: .regular),
    ]

    public enum Segment: Equatable, Sendable {
        case text(String)
        case sfSymbol(String)
    }

    /// Resolves a style name (`largetitle..caption2`) case-insensitively.
    public static func spec(for styleName: String) -> StyleSpec? {
        styles[styleName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }

    /// Validates whether `fontName` exists on the host macOS system (family or PostScript name).
    public static func isInstalledFont(_ fontName: String) -> Bool {
        let trimmed = fontName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if NSFont(name: trimmed, size: 13) != nil { return true }
        let lower = trimmed.lowercased()
        let families = NSFontManager.shared.availableFontFamilies
        return families.contains { $0.lowercased() == lower }
    }

    /// Parses inline `[[sf:symbol.name]]` markers into alternating text and SF Symbol segments.
    public static func parseInlineSegments(_ raw: String) -> [Segment] {
        var result: [Segment] = []
        var cursor = raw.startIndex
        while let open = raw[cursor...].range(of: "[[sf:") {
            if open.lowerBound > cursor {
                result.append(.text(String(raw[cursor..<open.lowerBound])))
            }
            guard let close = raw[open.upperBound...].range(of: "]]") else {
                result.append(.text(String(raw[open.lowerBound...])))
                return result
            }
            let symbol = raw[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            if !symbol.isEmpty {
                result.append(.sfSymbol(symbol))
            }
            cursor = close.upperBound
        }
        if cursor < raw.endIndex {
            result.append(.text(String(raw[cursor...])))
        }
        return result
    }

    /// Renders a `DrawingLabelLayer` SwiftUI `Text` with inline SF Symbols.
    public static func renderText(_ raw: String) -> Text {
        let segments = parseInlineSegments(raw)
        var combined = Text("")
        for seg in segments {
            switch seg {
            case .text(let s):
                combined = combined + Text(s)
            case .sfSymbol(let name):
                if NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil {
                    combined = combined + Text(Image(systemName: name))
                } else {
                    combined = combined + Text("[\(name)]")
                }
            }
        }
        return combined
    }
}
