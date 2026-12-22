import AppKit
import SwiftUI

/// Frosted Liquid Glass platter backing view aligned with original Skydive (`PlatterGlassView`).
public struct PlatterGlassView: View {
    public let tintColor: Color?
    public let cornerRadius: CGFloat
    public let padding: CGFloat

    public init(tintColor: Color? = nil, cornerRadius: CGFloat = 14.0, padding: CGFloat = 12.0) {
        self.tintColor = tintColor
        self.cornerRadius = max(0, cornerRadius)
        self.padding = max(0, padding)
    }

    public var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(.ultraThinMaterial)
            if let tintColor {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(tintColor.opacity(0.18))
            }
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Color.white.opacity(0.26), lineWidth: 1.0)
        }
        .shadow(color: Color.black.opacity(0.22), radius: 14, x: 0, y: 6)
    }
}
