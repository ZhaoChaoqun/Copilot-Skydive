import AppKit
import Foundation
import QuartzCore
import SwiftUI

// MARK: - AppKit NSDraggingSource App Badge (NO SwiftUI .onDrag)

/// AppKit `NSView` + `NSDraggingSource` badge that synchronously writes `Bundle.main.bundleURL`
/// (`public.file-url`) into an `NSDraggingSession` once dragged more than 4pt, using the real
/// app icon thumbnail and triggering an accelerated permission re-check on drop/drag end.
public final class DraggableAppBadgeNSView: NSView, NSDraggingSource {
    public static let dragThresholdPoints: CGFloat = 4.0

    public var bundleURL: URL
    public var appName: String
    public var onDragEnded: (() -> Void)?

    private var mouseDownPoint: NSPoint?
    private var didBeginDragging = false
    private let iconImageView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let gripImageView = NSImageView()

    public init(
        bundleURL: URL = Bundle.main.bundleURL,
        appName: String = "Copilot Skydive",
        onDragEnded: (() -> Void)? = nil
    ) {
        self.bundleURL = bundleURL
        self.appName = appName
        self.onDragEnded = onDragEnded
        super.init(frame: NSRect(x: 0, y: 0, width: 220, height: 48))
        setupSubviews()
    }

    required init?(coder: NSCoder) {
        self.bundleURL = Bundle.main.bundleURL
        self.appName = "Copilot Skydive"
        super.init(coder: coder)
        setupSubviews()
    }

    public func update(bundleURL: URL, appName: String, onDragEnded: (() -> Void)?) {
        self.bundleURL = bundleURL
        self.appName = appName
        self.onDragEnded = onDragEnded
        titleLabel.stringValue = appName
        iconImageView.image = resolvedAppIcon()
    }

    private func setupSubviews() {
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.45).cgColor

        iconImageView.translatesAutoresizingMaskIntoConstraints = false
        iconImageView.imageScaling = .scaleProportionallyUpOrDown
        iconImageView.image = resolvedAppIcon()

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.stringValue = appName
        titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail

        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.stringValue = "按住并拖入上方系统设置列表"
        subtitleLabel.font = .systemFont(ofSize: 10.5, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail

        gripImageView.translatesAutoresizingMaskIntoConstraints = false
        gripImageView.image = NSImage(
            systemSymbolName: "hand.draw",
            accessibilityDescription: "拖动应用"
        )
        gripImageView.contentTintColor = .secondaryLabelColor

        let textStack = NSStackView(views: [titleLabel, subtitleLabel])
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1

        addSubview(iconImageView)
        addSubview(textStack)
        addSubview(gripImageView)

        NSLayoutConstraint.activate([
            iconImageView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            iconImageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconImageView.widthAnchor.constraint(equalToConstant: 30),
            iconImageView.heightAnchor.constraint(equalToConstant: 30),

            textStack.leadingAnchor.constraint(equalTo: iconImageView.trailingAnchor, constant: 9),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: gripImageView.leadingAnchor, constant: -8),

            gripImageView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            gripImageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            gripImageView.widthAnchor.constraint(equalToConstant: 16),
            gripImageView.heightAnchor.constraint(equalToConstant: 16)
        ])
    }

    public override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    public override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        didBeginDragging = false
    }

    public override func mouseDragged(with event: NSEvent) {
        guard !didBeginDragging, let start = mouseDownPoint else { return }
        let current = convert(event.locationInWindow, from: nil)
        let distance = hypot(current.x - start.x, current.y - start.y)
        guard distance > Self.dragThresholdPoints else { return }

        didBeginDragging = true
        let draggingItem = makeDraggingItem(centeredAt: current)
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    public override func mouseUp(with event: NSEvent) {
        mouseDownPoint = nil
        didBeginDragging = false
    }

    internal func makeDraggingItem(centeredAt point: NSPoint) -> NSDraggingItem {
        let item = NSDraggingItem(pasteboardWriter: bundleURL as NSURL)
        let icon = resolvedAppIcon(size: NSSize(width: 48, height: 48))
        let frame = NSRect(x: point.x - 24, y: point.y - 24, width: 48, height: 48)
        item.setDraggingFrame(frame, contents: icon)
        return item
    }

    private func resolvedAppIcon(size: NSSize = NSSize(width: 32, height: 32)) -> NSImage {
        let base: NSImage
        if FileManager.default.fileExists(atPath: bundleURL.path) {
            base = NSWorkspace.shared.icon(forFile: bundleURL.path)
        } else if let appIcon = NSApp?.applicationIconImage {
            base = appIcon
        } else {
            base = NSImage(systemSymbolName: "app.fill", accessibilityDescription: appName) ?? NSImage()
        }
        let copy = base.copy() as? NSImage ?? base
        copy.size = size
        return copy
    }

    // MARK: NSDraggingSource

    public func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        switch context {
        case .outsideApplication:
            return [.copy, .link, .generic]
        case .withinApplication:
            return []
        @unknown default:
            return []
        }
    }

    public func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        mouseDownPoint = nil
        didBeginDragging = false
        onDragEnded?()
    }
}

/// SwiftUI wrapper around `DraggableAppBadgeNSView` (`NSDraggingSource` — never SwiftUI `.onDrag`).
public struct DraggableAppBadgeView: NSViewRepresentable {
    public var bundleURL: URL
    public var appName: String
    public var onDragEnded: (() -> Void)?

    public init(
        bundleURL: URL = Bundle.main.bundleURL,
        appName: String = "Copilot Skydive",
        onDragEnded: (() -> Void)? = nil
    ) {
        self.bundleURL = bundleURL
        self.appName = appName
        self.onDragEnded = onDragEnded
    }

    public func makeNSView(context: Context) -> DraggableAppBadgeNSView {
        DraggableAppBadgeNSView(
            bundleURL: bundleURL,
            appName: appName,
            onDragEnded: onDragEnded
        )
    }

    public func updateNSView(_ nsView: DraggableAppBadgeNSView, context: Context) {
        nsView.update(bundleURL: bundleURL, appName: appName, onDragEnded: onDragEnded)
    }
}

// MARK: - Non-Activating Docked Guide Panel & Pointer Arrow Window

/// Borderless `.nonactivatingPanel` companion floating below/beside System Settings.
public final class PermissionGuidePanel: NSPanel {
    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }

    public init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        level = resolveOverlayWindowLevel(.floating)
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        applyOverlaySharingType(to: self)
    }
}

/// Lightweight 100% click-through pointer chevron docked between `PermissionGuidePanel` and System Settings.
public final class PermissionGuideArrowWindow: NSPanel {
    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }

    private let arrowHostingView: NSHostingView<PermissionGuideArrowView>

    public init() {
        let initialView = PermissionGuideArrowView(edge: .below)
        self.arrowHostingView = NSHostingView(rootView: initialView)
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 28, height: 16),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        level = resolveOverlayWindowLevel(.floating)
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        applyOverlaySharingType(to: self)
        arrowHostingView.sizingOptions = []
        arrowHostingView.autoresizingMask = [.width, .height]
        contentView = arrowHostingView
    }

    public func updateEdge(_ edge: SystemSettingsAccessCoordinator.GuideDockEdge) {
        arrowHostingView.rootView = PermissionGuideArrowView(edge: edge)
    }
}

private struct PermissionGuideArrowView: View {
    @Environment(\.colorScheme) private var colorScheme
    let edge: SystemSettingsAccessCoordinator.GuideDockEdge

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let symbolName: String = {
            switch edge {
            case .below: return "chevron.up"
            case .right: return "chevron.left"
            case .left: return "chevron.right"
            case .above: return "chevron.down"
            }
        }()
        Image(systemName: symbolName)
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(palette.accentBlue)
            .shadow(color: Color.black.opacity(0.25), radius: 3, y: 1)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Guide Panel Controller

@MainActor
public final class PermissionGuidePanelController {
    private static let fadeDuration: TimeInterval = 0.18

    private var panel: PermissionGuidePanel?
    private var arrowWindow: PermissionGuideArrowWindow?
    private var hostingView: NSHostingView<PermissionGuideCardView>?
    private var isVisible = false

    private var currentPermission: PermissionKind = .screenRecording
    private var currentEra: MacOSPermissionEra = .current
    private var onReturnToSetup: (() -> Void)?
    private var onOpenSettingsAgain: (() -> Void)?
    private var onDragEnded: (() -> Void)?
    private var onClose: (() -> Void)?

    internal var panelForTesting: PermissionGuidePanel { ensurePanels().panel }
    internal var arrowWindowForTesting: PermissionGuideArrowWindow { ensurePanels().arrow }

    public init() {}

    deinit {
        SkydiveOwnWindowRegistry.shared.unregisterAll(for: ObjectIdentifier(self))
        let panelRef = panel
        let arrowRef = arrowWindow
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                panelRef?.orderOut(nil)
                arrowRef?.orderOut(nil)
            }
        }
    }

    public func panelSize(for era: MacOSPermissionEra) -> CGSize {
        if era.supportsDirectAppDrop && currentPermission != .microphone {
            return CGSize(width: 440, height: 152)
        }
        return CGSize(width: 430, height: 112)
    }

    public func configure(
        permission: PermissionKind,
        era: MacOSPermissionEra,
        onReturnToSetup: @escaping () -> Void,
        onOpenSettingsAgain: @escaping () -> Void,
        onDragEnded: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.currentPermission = permission
        self.currentEra = era
        self.onReturnToSetup = onReturnToSetup
        self.onOpenSettingsAgain = onOpenSettingsAgain
        self.onDragEnded = onDragEnded
        self.onClose = onClose
        refreshRootView()
    }

    public func present(
        at placement: SystemSettingsAccessCoordinator.GuideDockPlacement,
        animated: Bool = true
    ) {
        let (panel, arrow) = ensurePanels()
        panel.setFrame(placement.panelFrameAppKit, display: true)
        arrow.updateEdge(placement.edge)
        arrow.setFrame(placement.arrowFrameAppKit, display: true)

        if !isVisible {
            isVisible = true
            if animated && !isRunningUnderXCTest {
                panel.alphaValue = 0
                arrow.alphaValue = 0
                orderOverlayPanelFront(panel)
                orderOverlayPanelFront(arrow)
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = Self.fadeDuration
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().alphaValue = 1
                    arrow.animator().alphaValue = 1
                }
            } else {
                panel.alphaValue = 1
                arrow.alphaValue = 1
                orderOverlayPanelFront(panel)
                orderOverlayPanelFront(arrow)
            }
        }

        registerOwnWindows(panel: panel, arrow: arrow)
    }

    public func hide(animated: Bool = true) {
        guard let panel, let arrow = arrowWindow else { return }
        guard isVisible || panel.isVisible || arrow.isVisible else { return }
        isVisible = false
        SkydiveOwnWindowRegistry.shared.unregisterAll(for: ObjectIdentifier(self))

        if animated && !isRunningUnderXCTest {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = Self.fadeDuration
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                panel.animator().alphaValue = 0
                arrow.animator().alphaValue = 0
            }, completionHandler: { [weak self, weak panel, weak arrow] in
                Task { @MainActor in
                    guard let self, !self.isVisible else { return }
                    panel?.orderOut(nil)
                    arrow?.orderOut(nil)
                }
            })
        } else {
            panel.alphaValue = 0
            arrow.alphaValue = 0
            panel.orderOut(nil)
            arrow.orderOut(nil)
        }
    }

    private func ensurePanels() -> (panel: PermissionGuidePanel, arrow: PermissionGuideArrowWindow) {
        if let panel, let arrowWindow {
            return (panel, arrowWindow)
        }
        let size = panelSize(for: currentEra)
        let newPanel = PermissionGuidePanel(contentRect: NSRect(origin: .zero, size: size))
        newPanel.appearance = nil
        let hosting = NSHostingView(rootView: makeCardView())
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        newPanel.contentView = hosting

        let newArrow = PermissionGuideArrowWindow()
        newArrow.appearance = nil

        self.panel = newPanel
        self.arrowWindow = newArrow
        self.hostingView = hosting
        return (newPanel, newArrow)
    }

    private func refreshRootView() {
        hostingView?.rootView = makeCardView()
    }

    private func makeCardView() -> PermissionGuideCardView {
        PermissionGuideCardView(
            permission: currentPermission,
            era: currentEra,
            onReturnToSetup: { [weak self] in self?.onReturnToSetup?() },
            onOpenSettingsAgain: { [weak self] in self?.onOpenSettingsAgain?() },
            onDragEnded: { [weak self] in self?.onDragEnded?() },
            onClose: { [weak self] in self?.onClose?() }
        )
    }

    private func registerOwnWindows(panel: PermissionGuidePanel, arrow: PermissionGuideArrowWindow) {
        SkydiveOwnWindowRegistry.shared.setWindows(
            [
                .init(
                    windowNumber: panel.windowNumber,
                    screenRectCG: panel.isVisible ? appKitRectToCG(panel.frame) : nil
                ),
                .init(
                    windowNumber: arrow.windowNumber,
                    screenRectCG: arrow.isVisible ? appKitRectToCG(arrow.frame) : nil
                )
            ],
            for: ObjectIdentifier(self)
        )
    }
}

private struct PermissionGuideCardView: View {
    @Environment(\.colorScheme) private var colorScheme
    let permission: PermissionKind
    let era: MacOSPermissionEra
    let onReturnToSetup: () -> Void
    let onOpenSettingsAgain: () -> Void
    let onDragEnded: () -> Void
    let onClose: () -> Void

    var body: some View {
        let palette = GlassPalette(colorScheme)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: iconName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.accentBlue)
                Text("开启「\(permission.displayName)」权限")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(palette.primaryText)
                Spacer()
                Button("返回设置", action: onReturnToSetup)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(palette.iconMuted)
                }
                .buttonStyle(.plain)
                .help("关闭指引")
            }

            Text(era.settingsGuidance(for: permission))
                .font(.system(size: 12))
                .foregroundStyle(palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            if era.supportsDirectAppDrop && permission != .microphone {
                HStack(spacing: 10) {
                    DraggableAppBadgeView(
                        bundleURL: Bundle.main.bundleURL,
                        appName: "Copilot Skydive",
                        onDragEnded: onDragEnded
                    )
                    .frame(height: 44)
                }
            } else if !era.supportsDirectAppDrop && permission != .microphone {
                HStack {
                    Text("macOS 27.3+ 请在 Recently Requested 或权限列表中直接勾选，无需拖拽。")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.tertiaryText)
                    Spacer()
                    Button("重新打开面板", action: onOpenSettingsAgain)
                        .buttonStyle(.link)
                        .font(.system(size: 11.5, weight: .medium))
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .skydiveLiquidGlass(cornerRadius: 16, includeShadow: false, lightweightNativeVeil: true)
        .padding(4)
    }

    private var iconName: String {
        switch permission {
        case .screenRecording: return "rectangle.dashed.badge.record"
        case .accessibility: return "hand.point.up.left.fill"
        case .microphone: return "mic.fill"
        }
    }
}
