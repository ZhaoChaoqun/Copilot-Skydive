import AppKit
import Foundation

/// Controls overlay panel mouse passthrough state so non-interactive overlays never block real macOS apps (`PointerPassthrough`).
@MainActor
public final class PointerPassthrough {
    private weak var panel: NSPanel?

    public init(panel: NSPanel? = nil) {
        self.panel = panel
    }

    public func attach(panel: NSPanel) {
        self.panel = panel
        panel.ignoresMouseEvents = true
    }

    public func setPassthroughEnabled(_ enabled: Bool) {
        panel?.ignoresMouseEvents = enabled
    }

    public var isPassthroughEnabled: Bool {
        panel?.ignoresMouseEvents ?? true
    }
}
