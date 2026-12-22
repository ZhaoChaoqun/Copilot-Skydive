import SwiftUI

/// Animated dismissal container used when annotations are cleared or dismissed (`DrawingRemovalContent`).
public struct DrawingRemovalContent<Content: View>: View {
    public let isRemoving: Bool
    private let content: () -> Content

    public init(isRemoving: Bool, @ViewBuilder content: @escaping () -> Content) {
        self.isRemoving = isRemoving
        self.content = content
    }

    public var body: some View {
        content()
            .scaleEffect(isRemoving ? 0.94 : 1.0)
            .opacity(isRemoving ? 0.0 : 1.0)
            .animation(.easeOut(duration: 0.18), value: isRemoving)
    }
}
