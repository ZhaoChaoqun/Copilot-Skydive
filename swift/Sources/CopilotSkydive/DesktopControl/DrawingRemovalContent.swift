import SwiftUI

/// Animated dismissal container used when annotations are cleared or dismissed (`DrawingRemovalContent`).
public struct DrawingRemovalContent<Content: View>: View {
    public enum Style: Equatable, Sendable {
        /// Standard subtle scale + fade removal (~180ms) for vector drawings and glass platters.
        case scaleFade
        /// Crisp left-to-right wipe sweep (~67ms) matching original ChatGPT Skydive's `ink text1` clear exit.
        case wipeLeftToRight
    }

    public let isRemoving: Bool
    public let style: Style
    private let content: () -> Content

    public init(
        isRemoving: Bool,
        style: Style = .scaleFade,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.isRemoving = isRemoving
        self.style = style
        self.content = content
    }

    public var body: some View {
        switch style {
        case .scaleFade:
            content()
                .scaleEffect(isRemoving ? 0.94 : 1.0)
                .opacity(isRemoving ? 0.0 : 1.0)
                .animation(.easeOut(duration: 0.18), value: isRemoving)
        case .wipeLeftToRight:
            content()
                .mask(LeftToRightWipeMask(progress: isRemoving ? 1.0 : 0.0))
                .animation(.easeInOut(duration: InkTextPillTiming.default.wipeExitDuration), value: isRemoving)
        }
    }
}
