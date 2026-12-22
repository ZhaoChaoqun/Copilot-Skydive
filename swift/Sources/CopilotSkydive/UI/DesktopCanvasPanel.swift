import AppKit
import Combine
import SwiftUI

/// Click-through full-screen transparent panel used for luminous desktop ink highlights & click ripples.
private final class InkOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Interactive non-activating floating panel used for Answer Platter and Pinned Cards so buttons work on first click
/// without stealing keyboard focus from underlying apps or the Composer panel.
private final class InteractiveOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Observable screen frame holder so full-screen InkOverlayView accurately maps CoreGraphics coordinates after display changes.
@MainActor
public final class CanvasGeometryModel: ObservableObject {
    @Published public var panelFrame: CGRect
    @Published public var primaryScreenHeight: CGFloat

    public init(panelFrame: CGRect, primaryScreenHeight: CGFloat) {
        self.panelFrame = panelFrame
        self.primaryScreenHeight = primaryScreenHeight
    }

    public func update(panelFrame: CGRect, primaryScreenHeight: CGFloat) {
        if self.panelFrame != panelFrame {
            self.panelFrame = panelFrame
        }
        if abs(self.primaryScreenHeight - primaryScreenHeight) > 0.5 {
            self.primaryScreenHeight = primaryScreenHeight
        }
    }

    /// Maps a CoreGraphics global top-left point to SwiftUI top-left coordinates inside `panelFrame`.
    public func localPoint(fromCG point: CGPoint) -> CGPoint {
        let localX = point.x - panelFrame.minX
        let localY = (panelFrame.maxY - primaryScreenHeight) + point.y
        return CGPoint(x: localX, y: localY)
    }

    /// Maps a CoreGraphics global top-left rect to SwiftUI top-left coordinates inside `panelFrame`.
    public func localRect(fromCG rect: CGRect) -> CGRect {
        let origin = localPoint(fromCG: rect.origin)
        return CGRect(origin: origin, size: rect.size)
    }
}

/// Pure layout, sizing, and auto-hide policy helpers for `AnswerPlatterPanel`.
public enum AnswerPlatterLayout {
    public static let minWidth: CGFloat = 76
    public static let maxWidth: CGFloat = 520
    public static let minHeight: CGFloat = 36
    public static let maxHeight: CGFloat = 420
    /// Vertical distance above `visibleFrame.minY` (Dock top edge) for the bottom subtitle anchor.
    public static let bottomSubtitleInset: CGFloat = 96

    public static let minAutoDismissSeconds: TimeInterval = 4.0
    public static let maxAutoDismissSeconds: TimeInterval = 14.0
    public static let autoDismissSecondsPerChar: TimeInterval = 0.065

    public struct MeasuredSize: Equatable, Sendable {
        public let width: CGFloat
        public let height: CGFloat
        public let isSingleLine: Bool
        public let needsScroll: Bool
        public let cornerRadius: CGFloat

        public init(
            width: CGFloat,
            height: CGFloat,
            isSingleLine: Bool,
            needsScroll: Bool,
            cornerRadius: CGFloat
        ) {
            self.width = width
            self.height = height
            self.isSingleLine = isSingleLine
            self.needsScroll = needsScroll
            self.cornerRadius = cornerRadius
        }
    }

    public static func horizontalPadding(fontSize: CGFloat) -> CGFloat {
        fontSize >= 28 ? 22 : 16
    }

    public static func verticalPadding(fontSize: CGFloat) -> CGFloat {
        fontSize >= 28 ? 13 : 9
    }

    public static func cornerRadius(forHeight height: CGFloat, fontSize: CGFloat, isSingleLine: Bool) -> CGFloat {
        if isSingleLine {
            return min(height * 0.5, fontSize >= 28 ? 26 : 22)
        }
        return fontSize >= 28 ? 20 : 16
    }

    /// Graceful auto-dismiss hold time in seconds once answer streaming finishes:
    /// `min(14.0, max(4.0, 0.065 * Double(text.count)))`.
    public static func autoDismissHoldDuration(for text: String) -> TimeInterval {
        let count = text.trimmingCharacters(in: .whitespacesAndNewlines).count
        return min(maxAutoDismissSeconds, max(minAutoDismissSeconds, autoDismissSecondsPerChar * Double(count)))
    }

    /// Determines whether activating another macOS application should gracefully auto-hide the answer platter.
    public static func shouldAutoHideOnAppActivation(
        activatedPID: pid_t,
        activatedBundleID: String?,
        activatedName: String?,
        anchorExternalPID: pid_t?,
        isPlatterVisible: Bool,
        isStreamingAnswer: Bool,
        isHoveringPlatter: Bool,
        isDemoMode: Bool,
        selfTracker: ExternalAppTracker = .shared
    ) -> Bool {
        guard isPlatterVisible, !isDemoMode, !isStreamingAnswer, !isHoveringPlatter else {
            return false
        }
        guard activatedPID > 0,
              !selfTracker.isSelfApp(pid: activatedPID, bundleID: activatedBundleID, name: activatedName) else {
            return false
        }
        guard let anchorPID = anchorExternalPID, anchorPID > 0 else {
            return false
        }
        return activatedPID != anchorPID
    }

    /// Measures tight `fit-content` capsule dimensions for `text`, keeping short replies compact
    /// (e.g. `"Done."` ~85–110pt) while wrapping long text up to `maxWidth` (`520pt`) and enabling
    /// scrolling only past `maxHeight` (`420pt`).
    public static func measureSize(
        text: String,
        fontSize: CGFloat = AnswerStyleResolver.defaultFontSize,
        bold: Bool = false,
        isStreaming: Bool = false,
        maxWidth: CGFloat = AnswerPlatterLayout.maxWidth,
        maxHeight: CGFloat = AnswerPlatterLayout.maxHeight
    ) -> MeasuredSize {
        let weight: NSFont.Weight = (bold || fontSize >= 24) ? .semibold : .medium
        let baseFont = NSFont.systemFont(ofSize: fontSize, weight: weight)
        let font: NSFont = {
            if let roundedDesc = baseFont.fontDescriptor.withDesign(.rounded),
               let rounded = NSFont(descriptor: roundedDesc, size: fontSize) {
                return rounded
            }
            return baseFont
        }()

        let padH = horizontalPadding(fontSize: fontSize)
        let padV = verticalPadding(fontSize: fontSize)
        let maxTextWidth = max(40, maxWidth - padH * 2)

        let plainText: String = {
            let options = AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
            let stripped: String
            if let attr = try? AttributedString(markdown: text, options: options) {
                stripped = String(attr.characters)
            } else {
                stripped = text
            }
            return isStreaming ? "\(stripped) ●" : stripped
        }()

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = max(3.5, fontSize * 0.22)
        paragraph.lineBreakMode = .byWordWrapping

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .paragraphStyle: paragraph
        ]
        let nsText = plainText as NSString
        let unbounded = nsText.boundingRect(
            with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attrs
        )

        let fitsSingleLine = !plainText.contains("\n") && ceil(unbounded.width) <= maxTextWidth
        // Generous CJK-safe buffer: SwiftUI renders Chinese with PingFang SC whose advance widths and
        // line heights slightly exceed NSFont.systemFont(design: .rounded) boundingRect estimates.
        let widthBuffer: CGFloat = 24
        let heightBuffer: CGFloat = 6

        let contentWidth: CGFloat
        let naturalHeight: CGFloat
        let isSingleLine: Bool

        if fitsSingleLine {
            let rawWidth = ceil(unbounded.width) + padH * 2 + widthBuffer
            contentWidth = min(maxWidth, max(minWidth, rawWidth))
            let lineHeight = max(ceil(unbounded.height), ceil(font.ascender - font.descender + font.leading))
            naturalHeight = lineHeight + padV * 2 + heightBuffer
            isSingleLine = true
        } else {
            let constrained = nsText.boundingRect(
                with: CGSize(width: max(40, maxTextWidth - 8), height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attrs
            )
            let rawWidth = ceil(constrained.width) + padH * 2 + widthBuffer
            contentWidth = min(maxWidth, max(minWidth, rawWidth))
            naturalHeight = ceil(constrained.height) + padV * 2 + heightBuffer
            isSingleLine = !plainText.contains("\n") && naturalHeight <= (fontSize * 1.95 + padV * 2 + heightBuffer)
        }

        let needsScroll = naturalHeight > maxHeight
        let clampedHeight = min(maxHeight, max(minHeight, naturalHeight))
        let radius = cornerRadius(forHeight: clampedHeight, fontSize: fontSize, isSingleLine: isSingleLine)
        return MeasuredSize(
            width: contentWidth,
            height: clampedHeight,
            isSingleLine: isSingleLine,
            needsScroll: needsScroll,
            cornerRadius: radius
        )
    }

    /// Computes the AppKit `NSPanel` frame for `AnswerPlatterPanel`, anchored by default in the bottom
    /// subtitle zone (`bottomSubtitleInset` above `visibleFrame.minY`, horizontally centered, growing upward),
    /// at a model-specified `customCenterAnchorAppKit` (`say ... at=x,y` / `text1`), or preserving a
    /// user-dragged bottom-center anchor — always clamped cleanly inside `visibleFrame`.
    public static func computePanelFrame(
        contentSize: CGSize,
        visibleFrame: CGRect,
        padX: CGFloat = 26,
        padTop: CGFloat = 14,
        padBottom: CGFloat = 32,
        bottomInset: CGFloat = AnswerPlatterLayout.bottomSubtitleInset,
        customBottomCenterAnchor: CGPoint? = nil,
        customCenterAnchorAppKit: CGPoint? = nil
    ) -> CGRect {
        let clampedW = min(max(contentSize.width, minWidth), maxWidth)
        let clampedH = min(max(contentSize.height, minHeight), maxHeight)
        let panelWidth = ceil(clampedW) + padX * 2
        let panelHeight = ceil(clampedH) + padTop + padBottom

        let rawX: CGFloat
        let rawY: CGFloat
        if let dragAnchor = customBottomCenterAnchor {
            rawX = round(dragAnchor.x - panelWidth * 0.5)
            rawY = round(dragAnchor.y - padBottom)
        } else if let centerAnchor = customCenterAnchorAppKit {
            rawX = round(centerAnchor.x - panelWidth * 0.5)
            rawY = round(centerAnchor.y - (clampedH * 0.5 + padBottom))
        } else {
            let anchorX = visibleFrame.midX
            let anchorCapsuleBottomY = visibleFrame.minY + bottomInset
            rawX = round(anchorX - panelWidth * 0.5)
            rawY = round(anchorCapsuleBottomY - padBottom)
        }

        let minX = visibleFrame.minX - padX + 8
        let maxX = max(minX, visibleFrame.maxX + padX - 8 - panelWidth)
        let minY = visibleFrame.minY - padBottom + 8
        let maxY = max(minY, visibleFrame.maxY + padTop - 12 - panelHeight)

        return CGRect(
            x: min(max(rawX, minX), maxX),
            y: min(max(rawY, minY), maxY),
            width: panelWidth,
            height: panelHeight
        )
    }
}

// MARK: - InkTracking Per-Group Hover Close Hit-Tester (Pure & Unit-Testable)

public enum InkCloseTarget: Equatable, Sendable {
    case shapeGroup(key: String, shapeIDs: [UUID], bounds: CGRect)
    case label(id: String, bounds: CGRect)

    public var bounds: CGRect {
        switch self {
        case .shapeGroup(_, _, let b), .label(_, let b): return b
        }
    }

    public var tooltip: String {
        switch self {
        case .shapeGroup: return "擦除此图形"
        case .label: return "关闭此标签"
        }
    }
}

public enum InkCloseHitTester {
    public static let closeButtonSize: CGFloat = 24
    public static let hoverSlop: CGFloat = 16

    public static func clusterKey(for shape: DrawnShape) -> String {
        if let g = shape.group?.trimmingCharacters(in: .whitespacesAndNewlines), !g.isEmpty {
            return "group:\(g.lowercased())"
        }
        if let sid = shape.shapeID?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            return "id:\(sid.lowercased())"
        }
        return "uuid:\(shape.id.uuidString.lowercased())"
    }

    public static func estimatedLabelBounds(
        for label: FloatingLabel,
        displayBounds: CGRect
    ) -> CGRect {
        let cx = displayBounds.minX + CGFloat(label.x) * displayBounds.width
        let cy = displayBounds.minY + CGFloat(label.y) * displayBounds.height
        let charCount = max(2, label.text.count)
        let estW = min(max(72.0, CGFloat(charCount) * label.fontSize * 0.68 + 28.0), 420.0)
        let estH = max(28.0, label.fontSize * 1.65 + 12.0)
        let clampedX = min(max(displayBounds.minX + 52, cx), max(displayBounds.minX + 52, displayBounds.maxX - 52))
        let clampedY = min(max(displayBounds.minY + 44, cy), max(displayBounds.minY + 44, displayBounds.maxY - 26))
        return CGRect(x: clampedX - estW * 0.5, y: clampedY - estH * 0.5, width: estW, height: estH)
    }

    public static func closeButtonCenterCG(for bounds: CGRect, displayBounds: CGRect) -> CGPoint {
        let half = closeButtonSize * 0.5
        let rawX = bounds.maxX + 6
        let rawY = bounds.minY - 6
        let minX = displayBounds.minX + half + 6
        let maxX = max(minX, displayBounds.maxX - half - 6)
        let minY = displayBounds.minY + half + 30
        let maxY = max(minY, displayBounds.maxY - half - 6)
        return CGPoint(
            x: min(max(rawX, minX), maxX),
            y: min(max(rawY, minY), maxY)
        )
    }

    public static func hitTest(
        cursorCGPoint: CGPoint,
        shapes: [DrawnShape],
        labels: [FloatingLabel],
        displayBounds: CGRect
    ) -> InkCloseTarget? {
        // 1. Prefer top-most floating labels
        for label in labels.reversed() {
            let bounds = estimatedLabelBounds(for: label, displayBounds: displayBounds)
            let closeCenter = closeButtonCenterCG(for: bounds, displayBounds: displayBounds)
            let closeRect = CGRect(
                x: closeCenter.x - closeButtonSize * 0.75,
                y: closeCenter.y - closeButtonSize * 0.75,
                width: closeButtonSize * 1.5,
                height: closeButtonSize * 1.5
            )
            if bounds.insetBy(dx: -hoverSlop, dy: -hoverSlop).contains(cursorCGPoint) || closeRect.contains(cursorCGPoint) {
                return .label(id: label.id, bounds: bounds)
            }
        }

        // 2. Cluster shapes by group / shapeID / single UUID (preserving z-order, most recent group wins)
        var order: [String] = []
        var groupedIDs: [String: [UUID]] = [:]
        var groupedBounds: [String: CGRect] = [:]
        for shape in shapes {
            let key = clusterKey(for: shape)
            if groupedIDs[key] == nil {
                order.append(key)
                groupedIDs[key] = [shape.id]
                groupedBounds[key] = shape.screenBounds
            } else {
                groupedIDs[key]?.append(shape.id)
                if let prev = groupedBounds[key] {
                    groupedBounds[key] = prev.union(shape.screenBounds)
                }
            }
        }

        for key in order.reversed() {
            guard let ids = groupedIDs[key], let bounds = groupedBounds[key] else { continue }
            let closeCenter = closeButtonCenterCG(for: bounds, displayBounds: displayBounds)
            let closeRect = CGRect(
                x: closeCenter.x - closeButtonSize * 0.75,
                y: closeCenter.y - closeButtonSize * 0.75,
                width: closeButtonSize * 1.5,
                height: closeButtonSize * 1.5
            )
            if bounds.insetBy(dx: -hoverSlop, dy: -hoverSlop).contains(cursorCGPoint) || closeRect.contains(cursorCGPoint) {
                return .shapeGroup(key: key, shapeIDs: ids, bounds: bounds)
            }
        }
        return nil
    }
}

@MainActor
private final class InkCloseHoverModel: ObservableObject {
    @Published var target: InkCloseTarget? = nil
    @Published var isHoveringButton: Bool = false
}

/// Coordinates the full native Desktop Canvas overlay system:
/// 1. Full-screen 100% click-through `InkOverlayPanel` (vector annotations, freehand `.pen` ink, labels, ripples)
/// 2. Lightweight interactive 24×24pt `InkClosePanel` (hover-revealed per-group/per-label `×` eraser)
/// 3. Interactive draggable `GlassPlatter` Liquid Glass backing containers
/// 4. Standalone translucent Liquid Glass whiteboard windows (`FloatingCanvasWindow`)
/// 5. Compact interactive `AnswerPlatterPanel` (`text1`-style dot-reveal streaming caption pill with free `at=x,y`)
/// 6. Compact interactive `PinnedCardsPanel` (right-side floating summary cards)
@MainActor
public final class DesktopCanvasPanelController {
    private let state: AppState
    private let geometry: CanvasGeometryModel

    private let inkOverlayPanel: InkOverlayPanel
    private let inkClosePanel: InteractiveOverlayPanel
    private let inkCloseModel = InkCloseHoverModel()
    private let answerPlatterPanel: InteractiveOverlayPanel
    private let pinnedCardsPanel: InteractiveOverlayPanel

    private var platterPanels: [String: InteractiveOverlayPanel] = [:]
    private var platterMoveObservers: [String: NSObjectProtocol] = [:]
    private var canvasPanels: [String: (panel: InteractiveOverlayPanel, geometry: CanvasGeometryModel)] = [:]
    private var canvasMoveObservers: [String: NSObjectProtocol] = [:]

    private var cancellables = Set<AnyCancellable>()
    private var isShown: Bool = false
    private var measuredAnswerContentSize: CGSize = CGSize(width: 96, height: 38)
    private var measuredCardsContentHeight: CGFloat = 280

    private var isHoveringAnswerPlatter: Bool = false
    private var userDraggedAnswerAnchor: CGPoint? = nil
    private var programmaticAnswerMoveDepth: Int = 0
    private var anchorExternalAppPID: pid_t? = nil
    private var autoDismissTask: Task<Void, Never>? = nil
    private var autoDismissRemainingSeconds: TimeInterval? = nil
    private var autoDismissDeadline: CFAbsoluteTime? = nil
    private var autoDismissToken: UInt64 = 0
    private var lastScheduledAnswerSignature: String = ""
    private var workspaceActivationObserver: NSObjectProtocol? = nil
    private var answerPanelMoveObserver: NSObjectProtocol? = nil

    private var globalMouseMonitor: Any? = nil
    private var localMouseMonitor: Any? = nil
    private var inkCloseHideTask: Task<Void, Never>? = nil

    internal enum Metrics {
        static let padX: CGFloat = 26
        static let padTop: CGFloat = 14
        static let padBottom: CGFloat = 32

        static let answerMinWidth: CGFloat = AnswerPlatterLayout.minWidth
        static let answerWidth: CGFloat = AnswerPlatterLayout.maxWidth
        static let answerMinHeight: CGFloat = AnswerPlatterLayout.minHeight
        static let answerMaxHeight: CGFloat = AnswerPlatterLayout.maxHeight
        static let answerBottomInset: CGFloat = AnswerPlatterLayout.bottomSubtitleInset

        static let cardsWidth: CGFloat = 304
        static let cardsRightMargin: CGFloat = 20
        static let cardsTopInset: CGFloat = 76
        static let cardsMinHeight: CGFloat = 110
    }

    private static var canvasLevel: NSWindow.Level {
        NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
    }

    public init(state: AppState) {
        self.state = state

        let screenFrame = ActiveDisplayResolver.currentActiveScreen()?.frame
            ?? CGRect(x: 0, y: 0, width: 1512, height: 982)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screenFrame.height
        let geometry = CanvasGeometryModel(panelFrame: screenFrame, primaryScreenHeight: primaryHeight)
        self.geometry = geometry

        // 1. Full-screen click-through InkOverlayPanel
        let inkPanel = InkOverlayPanel(
            contentRect: screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        Self.configureBasePanel(inkPanel, ignoresMouseEvents: true, movableByBackground: false)
        let inkHost = NSHostingView(rootView: InkOverlayCanvasView(state: state, geometry: geometry))
        Self.attach(hostingView: inkHost, to: inkPanel)
        self.inkOverlayPanel = inkPanel

        // 1b. Lightweight 24×24pt interactive InkClosePanel (hover-revealed per-group/label close button)
        let closePanel = InteractiveOverlayPanel(
            contentRect: NSRect(x: 0, y: 0, width: InkCloseHitTester.closeButtonSize, height: InkCloseHitTester.closeButtonSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        Self.configureBasePanel(closePanel, ignoresMouseEvents: false, movableByBackground: false)
        closePanel.level = NSWindow.Level(rawValue: Self.canvasLevel.rawValue + 1)
        self.inkClosePanel = closePanel

        // 2. Interactive AnswerPlatterPanel (starts compact fit-content instead of full-width bar)
        let initialAnswerSize = CGSize(
            width: 96 + Metrics.padX * 2,
            height: 38 + Metrics.padTop + Metrics.padBottom
        )
        let answerPanel = InteractiveOverlayPanel(
            contentRect: NSRect(origin: .zero, size: initialAnswerSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        Self.configureBasePanel(answerPanel, ignoresMouseEvents: false, movableByBackground: true)
        self.answerPlatterPanel = answerPanel

        // 3. Interactive PinnedCardsPanel
        let initialCardsSize = CGSize(
            width: Metrics.cardsWidth + Metrics.padX * 2,
            height: 280 + Metrics.padTop + Metrics.padBottom
        )
        let cardsPanel = InteractiveOverlayPanel(
            contentRect: NSRect(origin: .zero, size: initialCardsSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        Self.configureBasePanel(cardsPanel, ignoresMouseEvents: false, movableByBackground: false)
        self.pinnedCardsPanel = cardsPanel

        // Attach interactive SwiftUI hosting views after `self` is initialized so callbacks can reference `self` weakly.
        let answerHost = NSHostingView(
            rootView: AnswerPlatterRootView(
                state: state,
                minPlatterWidth: Metrics.answerMinWidth,
                maxPlatterWidth: Metrics.answerWidth,
                maxBodyHeight: Metrics.answerMaxHeight,
                padX: Metrics.padX,
                padTop: Metrics.padTop,
                padBottom: Metrics.padBottom,
                onSizeMeasured: { [weak self] measuredSize in
                    Task { @MainActor [weak self] in
                        self?.handleAnswerSizeChange(measuredSize)
                    }
                },
                onHoverChanged: { [weak self] hovering in
                    Task { @MainActor [weak self] in
                        self?.handleAnswerHoverChange(hovering)
                    }
                }
            )
        )
        Self.attach(hostingView: answerHost, to: answerPanel)

        let cardsHost = NSHostingView(
            rootView: PinnedCardsRootView(
                state: state,
                cardWidth: Metrics.cardsWidth,
                padX: Metrics.padX,
                padTop: Metrics.padTop,
                padBottom: Metrics.padBottom
            ) { [weak self] measuredHeight in
                Task { @MainActor [weak self] in
                    self?.handleCardsHeightChange(measuredHeight)
                }
            }
        )
        Self.attach(hostingView: cardsHost, to: cardsPanel)

        let closeHost = NSHostingView(
            rootView: InkCloseButtonView(
                model: inkCloseModel,
                onHoverButton: { [weak self] hovering in
                    Task { @MainActor [weak self] in
                        self?.handleInkCloseButtonHover(hovering)
                    }
                },
                onDismiss: { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.performInkCloseDismiss()
                    }
                }
            )
        )
        Self.attach(hostingView: closeHost, to: inkClosePanel)

        if state.activeExternalAppPID == nil {
            state.activeExternalAppPID = resolveCurrentExternalAppPID()
        }

        bindState()
        installObservers()
        updateAllFrames(animated: false)
    }

    deinit {
        autoDismissTask?.cancel()
        inkCloseHideTask?.cancel()
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = localMouseMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let token = workspaceActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        if let token = answerPanelMoveObserver {
            NotificationCenter.default.removeObserver(token)
        }
        for token in platterMoveObservers.values {
            NotificationCenter.default.removeObserver(token)
        }
        for token in canvasMoveObservers.values {
            NotificationCenter.default.removeObserver(token)
        }
    }

    public func show() {
        isShown = true
        updateScreenGeometry()
        if state.activeExternalAppPID == nil {
            state.activeExternalAppPID = resolveCurrentExternalAppPID()
        }
        applyOverlaySharingType(to: inkOverlayPanel)
        applyOverlaySharingType(to: inkClosePanel)
        applyOverlaySharingType(to: answerPlatterPanel)
        applyOverlaySharingType(to: pinnedCardsPanel)

        inkOverlayPanel.orderFrontRegardless()
        syncGlassPlatterPanels()
        syncFloatingCanvasPanels()
        syncAnswerPanelVisibility(animated: false)
        syncCardsPanelVisibility(animated: false)
        syncInkCloseMonitor()
    }

    public func hide() {
        isShown = false
        cancelAutoDismissTimer(resetRemaining: true)
        anchorExternalAppPID = nil
        userDraggedAnswerAnchor = nil
        lastScheduledAnswerSignature = ""
        isHoveringAnswerPlatter = false
        stopInkCloseMonitor()
        hideInkClosePanelImmediately()
        inkOverlayPanel.orderOut(nil)
        answerPlatterPanel.orderOut(nil)
        answerPlatterPanel.alphaValue = 1.0
        pinnedCardsPanel.orderOut(nil)
        for panel in platterPanels.values {
            panel.orderOut(nil)
        }
        for entry in canvasPanels.values {
            entry.panel.orderOut(nil)
        }
    }

    // MARK: - Panel Setup Helpers

    private static func configureBasePanel(
        _ panel: NSPanel,
        ignoresMouseEvents: Bool,
        movableByBackground: Bool
    ) {
        // Leave appearance nil so AppKit & NSGlassEffectView follow system Light/Dark Mode automatically.
        panel.appearance = nil
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = canvasLevel
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.ignoresMouseEvents = ignoresMouseEvents
        panel.isMovableByWindowBackground = movableByBackground
        panel.acceptsMouseMovedEvents = !ignoresMouseEvents
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        applyOverlaySharingType(to: panel)
    }

    private static func attach<V: View>(hostingView: NSHostingView<V>, to panel: NSPanel) {
        hostingView.sizingOptions = []
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.frame = NSRect(origin: .zero, size: panel.frame.size)
        hostingView.autoresizingMask = [.width, .height]
        panel.contentView = hostingView
    }

    // MARK: - Reactive State Binding & Observers

    private func bindState() {
        Publishers.MergeMany(
            state.$showAnswerPlatter.map { _ in () }.eraseToAnyPublisher(),
            state.$streamingAnswer.map { _ in () }.eraseToAnyPublisher(),
            state.$isStreamingAnswer.map { _ in () }.eraseToAnyPublisher(),
            state.$answerFontSize.map { _ in () }.eraseToAnyPublisher(),
            state.$answerTextColor.map { _ in () }.eraseToAnyPublisher(),
            state.$answerBold.map { _ in () }.eraseToAnyPublisher(),
            state.$answerCustomAnchor.map { _ in () }.eraseToAnyPublisher(),
            state.$answerBackingStyle.map { _ in () }.eraseToAnyPublisher(),
            state.$isExpanded.map { _ in () }.eraseToAnyPublisher(),
            state.$isTextComposing.map { _ in () }.eraseToAnyPublisher(),
            state.$phase.map { _ in () }.eraseToAnyPublisher()
        )
        .sink { [weak self] in
            Task { @MainActor [weak self] in
                self?.syncAnswerPanelVisibility(animated: true)
            }
        }
        .store(in: &cancellables)

        Publishers.MergeMany(
            state.$glassPlatters.map { _ in () }.eraseToAnyPublisher(),
            state.$activeExternalAppPID.map { _ in () }.eraseToAnyPublisher()
        )
        .sink { [weak self] in
            Task { @MainActor [weak self] in
                self?.syncGlassPlatterPanels()
                self?.syncInkCloseMonitor()
            }
        }
        .store(in: &cancellables)

        Publishers.Merge(
            state.$drawnShapes.map { _ in () }.eraseToAnyPublisher(),
            state.$floatingLabels.map { _ in () }.eraseToAnyPublisher()
        )
        .sink { [weak self] in
            Task { @MainActor [weak self] in
                self?.syncInkCloseMonitor()
            }
        }
        .store(in: &cancellables)

        state.$floatingCanvases
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncFloatingCanvasPanels()
                }
            }
            .store(in: &cancellables)

        state.$pinnedCards
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncCardsPanelVisibility(animated: true)
                }
            }
            .store(in: &cancellables)

        Publishers.Merge(
            state.$highlights.map { !$0.isEmpty }.eraseToAnyPublisher(),
            state.$clickRipples.map { !$0.isEmpty }.eraseToAnyPublisher()
        )
        .filter { $0 }
        .sink { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateScreenGeometry()
            }
        }
        .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.userDraggedAnswerAnchor = nil
                    self?.updateAllFrames(animated: false)
                }
            }
            .store(in: &cancellables)
    }

    private func installObservers() {
        workspaceActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            let bundleID = app.bundleIdentifier
            let name = app.localizedName
            Task { @MainActor [weak self] in
                self?.handleExternalAppActivation(pid: pid, bundleID: bundleID, name: name)
            }
        }

        answerPanelMoveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: answerPlatterPanel,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.programmaticAnswerMoveDepth == 0,
                      self.answerPlatterPanel.isVisible,
                      (NSEvent.pressedMouseButtons & 1) != 0 else {
                    return
                }
                let frame = self.answerPlatterPanel.frame
                self.userDraggedAnswerAnchor = CGPoint(x: frame.midX, y: frame.minY + Metrics.padBottom)
            }
        }
    }

    // MARK: - Layout & Visibility Synchronization

    private func activeScreen() -> NSScreen? {
        ActiveDisplayResolver.currentActiveScreen()
    }

    public func alignToActiveScreen(animated: Bool = false) {
        updateAllFrames(animated: animated)
    }

    private func updateScreenGeometry() {
        let screenFrame = activeScreen()?.frame ?? CGRect(x: 0, y: 0, width: 1512, height: 982)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screenFrame.height
        geometry.update(panelFrame: screenFrame, primaryScreenHeight: primaryHeight)
        if inkOverlayPanel.frame != screenFrame {
            inkOverlayPanel.setFrame(screenFrame, display: true)
        }
    }

    private func updateAllFrames(animated: Bool) {
        updateScreenGeometry()
        layoutAnswerPanel(animated: animated)
        layoutCardsPanel(animated: animated)
    }

    private func shouldShowAnswerPlatter() -> Bool {
        isShown && state.showAnswerPlatter && !state.streamingAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func shouldShowPinnedCards() -> Bool {
        isShown && !state.pinnedCards.isEmpty
    }

    private func resolveCurrentExternalAppPID() -> pid_t? {
        if let front = NSWorkspace.shared.frontmostApplication,
           !ExternalAppTracker.shared.isSelfApp(
               pid: front.processIdentifier,
               bundleID: front.bundleIdentifier,
               name: front.localizedName
           ) {
            return front.processIdentifier
        }
        if let lastExternal = ExternalAppTracker.shared.lastExternalApp(), lastExternal.pid > 0 {
            return lastExternal.pid
        }
        return nil
    }

    private func syncAnswerPanelVisibility(animated: Bool) {
        if shouldShowAnswerPlatter() {
            updateScreenGeometry()
            let preMeasured = AnswerPlatterLayout.measureSize(
                text: state.streamingAnswer,
                fontSize: state.answerFontSize,
                bold: state.answerBold,
                isStreaming: state.isStreamingAnswer
            )
            let previousSize = measuredAnswerContentSize
            let nextSize = CGSize(width: preMeasured.width, height: preMeasured.height)
            measuredAnswerContentSize = nextSize

            let wasVisible = answerPlatterPanel.isVisible
            // Avoid animated NSPanel frame lag while streaming or growing so the dark pill never clips
            // newly wrapped multi-line CJK text.
            let isGrowing = nextSize.width > previousSize.width + 1 || nextSize.height > previousSize.height + 1
            let shouldAnimateFrame = animated && wasVisible && !state.isStreamingAnswer && !isGrowing
            layoutAnswerPanel(animated: shouldAnimateFrame)
            if !wasVisible {
                autoDismissToken &+= 1
                answerPlatterPanel.alphaValue = 1.0
                anchorExternalAppPID = resolveCurrentExternalAppPID()
                applyOverlaySharingType(to: answerPlatterPanel)
                answerPlatterPanel.orderFrontRegardless()
            }
            reconcileAnswerAutoHide()
        } else {
            cancelAutoDismissTimer(resetRemaining: true)
            anchorExternalAppPID = nil
            userDraggedAnswerAnchor = nil
            lastScheduledAnswerSignature = ""
            isHoveringAnswerPlatter = false
            if answerPlatterPanel.isVisible {
                answerPlatterPanel.orderOut(nil)
                answerPlatterPanel.alphaValue = 1.0
            }
        }
    }

    private func syncCardsPanelVisibility(animated: Bool) {
        if shouldShowPinnedCards() {
            updateScreenGeometry()
            layoutCardsPanel(animated: animated && pinnedCardsPanel.isVisible)
            if !pinnedCardsPanel.isVisible {
                applyOverlaySharingType(to: pinnedCardsPanel)
                pinnedCardsPanel.orderFrontRegardless()
            }
        } else if pinnedCardsPanel.isVisible {
            pinnedCardsPanel.orderOut(nil)
        }
    }

    private func handleAnswerSizeChange(_ size: CGSize) {
        let clampedW = min(max(size.width, Metrics.answerMinWidth), Metrics.answerWidth)
        let clampedH = min(max(size.height, Metrics.answerMinHeight), Metrics.answerMaxHeight)
        guard abs(clampedW - measuredAnswerContentSize.width) > 1.5
                || abs(clampedH - measuredAnswerContentSize.height) > 1.5 else {
            return
        }
        let isGrowing = clampedW > measuredAnswerContentSize.width + 1 || clampedH > measuredAnswerContentSize.height + 1
        measuredAnswerContentSize = CGSize(width: clampedW, height: clampedH)
        if shouldShowAnswerPlatter() {
            layoutAnswerPanel(animated: answerPlatterPanel.isVisible && !state.isStreamingAnswer && !isGrowing)
        }
    }

    private func handleAnswerHoverChange(_ hovering: Bool) {
        guard hovering != isHoveringAnswerPlatter else { return }
        isHoveringAnswerPlatter = hovering
        if hovering {
            if let deadline = autoDismissDeadline {
                autoDismissRemainingSeconds = max(0.5, deadline - CFAbsoluteTimeGetCurrent())
            }
            cancelAutoDismissTimer(resetRemaining: false)
            if answerPlatterPanel.isVisible && answerPlatterPanel.alphaValue < 0.99 {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.14
                    answerPlatterPanel.animator().alphaValue = 1.0
                }
            }
        } else {
            reconcileAnswerAutoHide()
        }
    }

    private func handleExternalAppActivation(pid: pid_t, bundleID: String?, name: String?) {
        // 1. Update `windowAtAttachment` active external PID for all attached shapes/labels/platters.
        if pid > 0 && !ExternalAppTracker.shared.isSelfApp(pid: pid, bundleID: bundleID, name: name) {
            if state.activeExternalAppPID != pid {
                state.activeExternalAppPID = pid
            }
            hideInkClosePanelImmediately()
        }

        // 2. Gracefully auto-hide finished Answer Platter when switching to another app.
        guard shouldShowAnswerPlatter() else { return }
        if state.isStreamingAnswer {
            if !ExternalAppTracker.shared.isSelfApp(pid: pid, bundleID: bundleID, name: name) {
                anchorExternalAppPID = pid
            }
            return
        }
        if anchorExternalAppPID == nil,
           !ExternalAppTracker.shared.isSelfApp(pid: pid, bundleID: bundleID, name: name) {
            anchorExternalAppPID = pid
            return
        }
        if AnswerPlatterLayout.shouldAutoHideOnAppActivation(
            activatedPID: pid,
            activatedBundleID: bundleID,
            activatedName: name,
            anchorExternalPID: anchorExternalAppPID,
            isPlatterVisible: answerPlatterPanel.isVisible,
            isStreamingAnswer: state.isStreamingAnswer,
            isHoveringPlatter: isHoveringAnswerPlatter,
            isDemoMode: state.isDemoMode
        ) {
            performGracefulFadeOutAndDismiss()
        }
    }

    private func reconcileAnswerAutoHide() {
        guard shouldShowAnswerPlatter(), !state.isDemoMode else {
            cancelAutoDismissTimer(resetRemaining: true)
            return
        }
        let signature = state.streamingAnswer
        if state.isStreamingAnswer {
            cancelAutoDismissTimer(resetRemaining: true)
            lastScheduledAnswerSignature = signature
            if let externalPID = resolveCurrentExternalAppPID() {
                anchorExternalAppPID = externalPID
            }
            if answerPlatterPanel.alphaValue < 0.99 {
                answerPlatterPanel.alphaValue = 1.0
            }
            return
        }

        if signature != lastScheduledAnswerSignature {
            cancelAutoDismissTimer(resetRemaining: true)
            lastScheduledAnswerSignature = signature
            if anchorExternalAppPID == nil {
                anchorExternalAppPID = resolveCurrentExternalAppPID()
            }
            if answerPlatterPanel.alphaValue < 0.99 {
                answerPlatterPanel.alphaValue = 1.0
            }
            autoDismissRemainingSeconds = AnswerPlatterLayout.autoDismissHoldDuration(for: signature)
        }

        guard !isHoveringAnswerPlatter else {
            cancelAutoDismissTimer(resetRemaining: false)
            return
        }

        if autoDismissTask == nil {
            let delay = max(0.5, autoDismissRemainingSeconds ?? AnswerPlatterLayout.autoDismissHoldDuration(for: signature))
            scheduleAutoDismissTimer(after: delay)
        }
    }

    private func scheduleAutoDismissTimer(after seconds: TimeInterval) {
        autoDismissTask?.cancel()
        autoDismissToken &+= 1
        let token = autoDismissToken
        autoDismissRemainingSeconds = seconds
        autoDismissDeadline = CFAbsoluteTimeGetCurrent() + seconds
        let nanoseconds = UInt64(max(0.1, seconds) * 1_000_000_000)

        autoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard let self, !Task.isCancelled, self.autoDismissToken == token else { return }
            self.autoDismissTask = nil
            self.autoDismissDeadline = nil
            self.autoDismissRemainingSeconds = nil
            guard self.shouldShowAnswerPlatter(),
                  !self.state.isDemoMode,
                  !self.state.isStreamingAnswer,
                  !self.isHoveringAnswerPlatter else {
                return
            }
            self.performGracefulFadeOutAndDismiss()
        }
    }

    private func cancelAutoDismissTimer(resetRemaining: Bool) {
        autoDismissToken &+= 1
        autoDismissTask?.cancel()
        autoDismissTask = nil
        autoDismissDeadline = nil
        if resetRemaining {
            autoDismissRemainingSeconds = nil
        }
    }

    private func performGracefulFadeOutAndDismiss() {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        autoDismissDeadline = nil
        autoDismissRemainingSeconds = nil
        autoDismissToken &+= 1
        let token = autoDismissToken

        guard answerPlatterPanel.isVisible else {
            state.dismissAnswerPlatter()
            return
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.28
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            answerPlatterPanel.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.autoDismissToken == token,
                      !self.isHoveringAnswerPlatter,
                      !self.state.isStreamingAnswer,
                      !self.state.isDemoMode else {
                    self.answerPlatterPanel.alphaValue = 1.0
                    return
                }
                self.answerPlatterPanel.orderOut(nil)
                self.answerPlatterPanel.alphaValue = 1.0
                self.anchorExternalAppPID = nil
                self.userDraggedAnswerAnchor = nil
                self.lastScheduledAnswerSignature = ""
                self.state.dismissAnswerPlatter()
            }
        })
    }

    private func handleCardsHeightChange(_ height: CGFloat) {
        let visible = activeScreen()?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1512, height: 940)
        let maxHeight = max(240, visible.height - Metrics.cardsTopInset - 36)
        let clamped = min(max(height, Metrics.cardsMinHeight), maxHeight)
        guard abs(clamped - measuredCardsContentHeight) > 1.5 else { return }
        measuredCardsContentHeight = clamped
        if shouldShowPinnedCards() {
            layoutCardsPanel(animated: pinnedCardsPanel.isVisible)
        }
    }

    private func layoutAnswerPanel(animated: Bool) {
        let visible = activeScreen()?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1512, height: 940)
        let customCenterAppKit: CGPoint? = state.answerCustomAnchor.map { cgPointToAppKit($0) }
        let targetFrame = AnswerPlatterLayout.computePanelFrame(
            contentSize: measuredAnswerContentSize,
            visibleFrame: visible,
            padX: Metrics.padX,
            padTop: Metrics.padTop,
            padBottom: Metrics.padBottom,
            bottomInset: Metrics.answerBottomInset,
            customBottomCenterAnchor: userDraggedAnswerAnchor,
            customCenterAnchorAppKit: customCenterAppKit
        )

        programmaticAnswerMoveDepth += 1
        applyFrame(targetFrame, to: answerPlatterPanel, animated: animated) { [weak self] in
            self?.programmaticAnswerMoveDepth = max(0, (self?.programmaticAnswerMoveDepth ?? 1) - 1)
        }
    }

    // MARK: - InkTracking Hover Close Panel (`InkClosePanel`)

    private func syncInkCloseMonitor() {
        let hasTargets = isShown && (!state.visibleDesktopShapes.isEmpty || !state.visibleDesktopLabels.isEmpty)
        if hasTargets {
            startInkCloseMonitorIfNeeded()
        } else {
            stopInkCloseMonitor()
            hideInkClosePanelImmediately()
        }
    }

    private func startInkCloseMonitorIfNeeded() {
        guard globalMouseMonitor == nil, localMouseMonitor == nil else { return }
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evaluateInkCloseHoverAtCurrentCursor()
            }
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.evaluateInkCloseHoverAtCurrentCursor()
            }
            return event
        }
    }

    private func stopInkCloseMonitor() {
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
        }
        if let monitor = localMouseMonitor {
            NSEvent.removeMonitor(monitor)
            localMouseMonitor = nil
        }
    }

    private func evaluateInkCloseHoverAtCurrentCursor() {
        guard isShown else { return }
        let shapes = state.visibleDesktopShapes
        let labels = state.visibleDesktopLabels
        guard !shapes.isEmpty || !labels.isEmpty else {
            hideInkClosePanelImmediately()
            return
        }
        if inkCloseModel.isHoveringButton {
            inkCloseHideTask?.cancel()
            return
        }

        let appKitMouse = NSEvent.mouseLocation
        let primaryHeight = NSScreen.screens.first?.frame.height ?? (NSScreen.main?.frame.height ?? 900)
        let cursorCG = CGPoint(x: appKitMouse.x, y: primaryHeight - appKitMouse.y)

        let screenBoundsCG = CGRect(
            x: geometry.panelFrame.minX,
            y: primaryHeight - geometry.panelFrame.maxY,
            width: geometry.panelFrame.width,
            height: geometry.panelFrame.height
        )

        if let hit = InkCloseHitTester.hitTest(
            cursorCGPoint: cursorCG,
            shapes: shapes,
            labels: labels,
            displayBounds: screenBoundsCG
        ) {
            inkCloseHideTask?.cancel()
            inkCloseHideTask = nil
            inkCloseModel.target = hit
            let centerCG = InkCloseHitTester.closeButtonCenterCG(for: hit.bounds, displayBounds: screenBoundsCG)
            let centerAppKit = CGPoint(x: centerCG.x, y: primaryHeight - centerCG.y)
            let sz = InkCloseHitTester.closeButtonSize
            let frame = NSRect(x: round(centerAppKit.x - sz * 0.5), y: round(centerAppKit.y - sz * 0.5), width: sz, height: sz)
            inkClosePanel.setFrame(frame, display: true)
            if !inkClosePanel.isVisible {
                inkClosePanel.alphaValue = 0.0
                applyOverlaySharingType(to: inkClosePanel)
                inkClosePanel.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.14
                    inkClosePanel.animator().alphaValue = 1.0
                }
            } else if inkClosePanel.alphaValue < 0.99 {
                inkClosePanel.alphaValue = 1.0
            }
        } else if inkClosePanel.isVisible && inkCloseHideTask == nil {
            scheduleInkCloseHide()
        }
    }

    private func handleInkCloseButtonHover(_ hovering: Bool) {
        inkCloseModel.isHoveringButton = hovering
        if hovering {
            inkCloseHideTask?.cancel()
            inkCloseHideTask = nil
        } else {
            scheduleInkCloseHide()
        }
    }

    private func scheduleInkCloseHide() {
        inkCloseHideTask?.cancel()
        inkCloseHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard let self, !Task.isCancelled, !self.inkCloseModel.isHoveringButton else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.14
                self.inkClosePanel.animator().alphaValue = 0.0
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, !self.inkCloseModel.isHoveringButton else { return }
                    self.inkClosePanel.orderOut(nil)
                    self.inkClosePanel.alphaValue = 1.0
                    self.inkCloseModel.target = nil
                }
            })
        }
    }

    private func hideInkClosePanelImmediately() {
        inkCloseHideTask?.cancel()
        inkCloseHideTask = nil
        inkCloseModel.isHoveringButton = false
        inkCloseModel.target = nil
        if inkClosePanel.isVisible {
            inkClosePanel.orderOut(nil)
            inkClosePanel.alphaValue = 1.0
        }
    }

    private func performInkCloseDismiss() {
        guard let target = inkCloseModel.target else { return }
        switch target {
        case .shapeGroup(_, let ids, _):
            state.removeShapes(ids: Set(ids))
        case .label(let id, _):
            _ = state.removeFloatingLabel(id: id)
        }
        hideInkClosePanelImmediately()
    }

    // MARK: - Draggable Liquid Glass Backing Platters (`platter`)

    private func cgRectToAppKit(_ cgRect: CGRect) -> NSRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? (NSScreen.main?.frame.height ?? 900)
        return NSRect(
            x: cgRect.minX,
            y: primaryHeight - cgRect.maxY,
            width: cgRect.width,
            height: cgRect.height
        )
    }

    private func appKitRectToCG(_ appKitRect: NSRect) -> CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? (NSScreen.main?.frame.height ?? 900)
        return CGRect(
            x: appKitRect.minX,
            y: primaryHeight - appKitRect.maxY,
            width: appKitRect.width,
            height: appKitRect.height
        )
    }

    private func syncGlassPlatterPanels() {
        guard isShown else {
            for panel in platterPanels.values { panel.orderOut(nil) }
            return
        }
        let visible = state.visibleDesktopPlatters
        let visibleIDs = Set(visible.map(\.id))

        for (id, panel) in platterPanels where !visibleIDs.contains(id) {
            panel.orderOut(nil)
            if let obs = platterMoveObservers.removeValue(forKey: id) {
                NotificationCenter.default.removeObserver(obs)
            }
            platterPanels.removeValue(forKey: id)
        }

        for platter in visible {
            let targetFrame = cgRectToAppKit(platter.screenRect)
            if let existing = platterPanels[platter.id] {
                if abs(existing.frame.width - targetFrame.width) > 1.0
                    || abs(existing.frame.height - targetFrame.height) > 1.0
                    || abs(existing.frame.minX - targetFrame.minX) > 1.0
                    || abs(existing.frame.minY - targetFrame.minY) > 1.0 {
                    existing.setFrame(targetFrame, display: true)
                }
                if !existing.isVisible {
                    applyOverlaySharingType(to: existing)
                    existing.orderFrontRegardless()
                }
            } else {
                let panel = InteractiveOverlayPanel(
                    contentRect: targetFrame,
                    styleMask: [.borderless, .nonactivatingPanel],
                    backing: .buffered,
                    defer: false
                )
                Self.configureBasePanel(panel, ignoresMouseEvents: false, movableByBackground: true)
                panel.level = NSWindow.Level(rawValue: Self.canvasLevel.rawValue - 1)
                let platterID = platter.id
                let host = NSHostingView(
                    rootView: GlassPlatterPanelView(
                        state: state,
                        platterID: platterID,
                        onClose: { [weak self] in
                            _ = self?.state.removeGlassPlatter(id: platterID)
                        }
                    )
                )
                Self.attach(hostingView: host, to: panel)
                platterPanels[platterID] = panel
                platterMoveObservers[platterID] = NotificationCenter.default.addObserver(
                    forName: NSWindow.didMoveNotification,
                    object: panel,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self,
                              let movedPanel = self.platterPanels[platterID],
                              (NSEvent.pressedMouseButtons & 1) != 0 else { return }
                        let newCG = self.appKitRectToCG(movedPanel.frame)
                        self.state.moveGlassPlatter(id: platterID, toScreenOrigin: newCG.origin)
                    }
                }
                applyOverlaySharingType(to: panel)
                panel.orderFrontRegardless()
            }
        }
    }

    // MARK: - Standalone Floating Whiteboard Canvases (`canvas` / `canvas.list`)

    private func syncFloatingCanvasPanels() {
        guard isShown else {
            for entry in canvasPanels.values { entry.panel.orderOut(nil) }
            return
        }
        let boards = state.floatingCanvases
        let activeIDs = Set(boards.map(\.id))

        for (id, entry) in canvasPanels where !activeIDs.contains(id) {
            entry.panel.orderOut(nil)
            if let obs = canvasMoveObservers.removeValue(forKey: id) {
                NotificationCenter.default.removeObserver(obs)
            }
            canvasPanels.removeValue(forKey: id)
        }

        let primaryHeight = NSScreen.screens.first?.frame.height ?? (NSScreen.main?.frame.height ?? 900)
        for board in boards {
            let targetFrame = cgRectToAppKit(board.screenRect)
            if let existing = canvasPanels[board.id] {
                if abs(existing.panel.frame.width - targetFrame.width) > 1.0
                    || abs(existing.panel.frame.height - targetFrame.height) > 1.0
                    || abs(existing.panel.frame.minX - targetFrame.minX) > 1.0
                    || abs(existing.panel.frame.minY - targetFrame.minY) > 1.0 {
                    existing.panel.setFrame(targetFrame, display: true)
                    existing.geometry.update(panelFrame: targetFrame, primaryScreenHeight: primaryHeight)
                }
                if !existing.panel.isVisible {
                    applyOverlaySharingType(to: existing.panel)
                    existing.panel.orderFrontRegardless()
                }
            } else {
                let panel = InteractiveOverlayPanel(
                    contentRect: targetFrame,
                    styleMask: [.borderless, .nonactivatingPanel],
                    backing: .buffered,
                    defer: false
                )
                Self.configureBasePanel(panel, ignoresMouseEvents: false, movableByBackground: true)
                panel.level = Self.canvasLevel
                let localGeo = CanvasGeometryModel(panelFrame: targetFrame, primaryScreenHeight: primaryHeight)
                let boardID = board.id
                let host = NSHostingView(
                    rootView: FloatingCanvasWindowView(
                        state: state,
                        canvasID: boardID,
                        geometry: localGeo,
                        onClear: { [weak self] in
                            guard let self else { return }
                            let ids = Set(self.state.shapes(forCanvas: boardID).map(\.id))
                            self.state.removeShapes(ids: ids)
                            self.state.clearFloatingLabels(canvasID: boardID)
                            self.state.clearGlassPlatters(canvasID: boardID)
                        },
                        onClose: { [weak self] in
                            _ = self?.state.closeFloatingCanvas(id: boardID)
                        }
                    )
                )
                Self.attach(hostingView: host, to: panel)
                canvasPanels[boardID] = (panel, localGeo)
                canvasMoveObservers[boardID] = NotificationCenter.default.addObserver(
                    forName: NSWindow.didMoveNotification,
                    object: panel,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self,
                              let entry = self.canvasPanels[boardID],
                              (NSEvent.pressedMouseButtons & 1) != 0 else { return }
                        let ph = NSScreen.screens.first?.frame.height ?? (NSScreen.main?.frame.height ?? 900)
                        entry.geometry.update(panelFrame: entry.panel.frame, primaryScreenHeight: ph)
                        self.state.moveFloatingCanvas(id: boardID, toScreenRect: self.appKitRectToCG(entry.panel.frame))
                    }
                }
                applyOverlaySharingType(to: panel)
                panel.orderFrontRegardless()
            }
        }
    }

    private func layoutCardsPanel(animated: Bool) {
        let visible = activeScreen()?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1512, height: 940)
        let maxContentHeight = max(240, visible.height - Metrics.cardsTopInset - 36)
        let contentHeight = min(max(measuredCardsContentHeight, Metrics.cardsMinHeight), maxContentHeight)

        let panelWidth = Metrics.cardsWidth + Metrics.padX * 2
        let panelHeight = contentHeight + Metrics.padTop + Metrics.padBottom

        let originX = round(visible.maxX - Metrics.cardsRightMargin + Metrics.padX - panelWidth)
        let originY = round(visible.maxY - Metrics.cardsTopInset + Metrics.padTop - panelHeight)
        let targetFrame = NSRect(x: originX, y: max(visible.minY + 12, originY), width: panelWidth, height: panelHeight)

        applyFrame(targetFrame, to: pinnedCardsPanel, animated: animated)
    }

    private func applyFrame(
        _ targetFrame: NSRect,
        to panel: NSPanel,
        animated: Bool,
        onComplete: (() -> Void)? = nil
    ) {
        let current = panel.frame
        if abs(current.origin.x - targetFrame.origin.x) < 0.5 &&
            abs(current.origin.y - targetFrame.origin.y) < 0.5 &&
            abs(current.width - targetFrame.width) < 0.5 &&
            abs(current.height - targetFrame.height) < 0.5 {
            onComplete?()
            return
        }
        if animated && panel.isVisible {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(targetFrame, display: true)
            }, completionHandler: {
                Task { @MainActor in
                    onComplete?()
                }
            })
        } else {
            panel.setFrame(targetFrame, display: true)
            onComplete?()
        }
    }
}

// MARK: - 1. Full-Screen Click-Through Ink Overlay View

private struct InkOverlayCanvasView: View {
    @ObservedObject var state: AppState
    @ObservedObject var geometry: CanvasGeometryModel

    @State private var shapeGroupScale: CGFloat = 1.0
    @State private var shapeGroupOffset: CGSize = .zero
    @State private var shapeGroupAnchor: UnitPoint = .center
    @State private var visibleMarquee: ShapeTransformMarquee? = nil
    @State private var marqueeOpacity: Double = 0.0

    var body: some View {
        let canvasSize = geometry.panelFrame.size
        let desktopShapes = state.visibleDesktopShapes
        let desktopLabels = state.visibleDesktopLabels
        ZStack(alignment: .topLeading) {
            if state.inkBackgroundOn && state.inkBackgroundCanvasID == nil {
                (state.inkBackgroundColor?.swiftUIColor ?? Color(red: 0.06, green: 0.07, blue: 0.09))
                    .opacity(0.88)
                    .ignoresSafeArea()
            } else {
                Color.clear
            }

            // Drawn ink shapes group + transient dashed marching-ants marquee during `scale_shapes` / `move_shapes` / `paste_shapes`
            ZStack(alignment: .topLeading) {
                ForEach(desktopShapes) { shape in
                    let isTargeted = visibleMarquee.map { $0.targetShapeIDs?.contains(shape.id) ?? true } ?? false
                    DrawnShapeOverlayView(
                        shape: shape,
                        geometry: geometry,
                        canvasBounds: CGRect(origin: .zero, size: canvasSize)
                    )
                    .scaleEffect(isTargeted ? shapeGroupScale : 1.0, anchor: shapeGroupAnchor)
                    .offset(isTargeted ? shapeGroupOffset : .zero)
                }

                if let marquee = visibleMarquee {
                    let localRect = geometry.localRect(fromCG: marquee.newBounds)
                    ShapeSelectionMarqueeView(localRect: localRect)
                        .opacity(marqueeOpacity)
                        .scaleEffect(shapeGroupScale, anchor: shapeGroupAnchor)
                        .offset(shapeGroupOffset)
                }
            }
            .frame(width: canvasSize.width, height: canvasSize.height, alignment: .topLeading)
            .animation(.easeInOut(duration: 0.16), value: state.activeExternalAppPID)
            .onChange(of: state.activeShapeMarquee) { _, newValue in
                handleMarqueeChange(newValue, canvasSize: canvasSize)
            }

            ForEach(state.highlights) { highlight in
                let localRect = geometry.localRect(fromCG: highlight.screenRect)
                HighlightCalloutView(
                    highlight: highlight,
                    localRect: localRect,
                    canvasBounds: CGRect(origin: .zero, size: canvasSize)
                )
            }

            ForEach(state.clickRipples) { ripple in
                let localPt = geometry.localPoint(fromCG: ripple.screenPoint)
                ClickRippleView()
                    .position(x: localPt.x, y: localPt.y)
            }

            ForEach(desktopLabels) { label in
                FloatingLabelBadgeView(label: label, canvasSize: canvasSize)
            }
            .animation(.easeInOut(duration: 0.16), value: state.activeExternalAppPID)
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private func handleMarqueeChange(_ marquee: ShapeTransformMarquee?, canvasSize: CGSize) {
        if let marquee {
            let oldLocal = geometry.localRect(fromCG: marquee.oldBounds)
            let newLocal = geometry.localRect(fromCG: marquee.newBounds)
            let safeW = max(1.0, canvasSize.width)
            let safeH = max(1.0, canvasSize.height)
            let anchor = UnitPoint(x: newLocal.midX / safeW, y: newLocal.midY / safeH)
            let startScale = marquee.factor > 0.01 ? (1.0 / marquee.factor) : 1.0
            let startOffset = CGSize(width: oldLocal.midX - newLocal.midX, height: oldLocal.midY - newLocal.midY)

            var snap = Transaction()
            snap.disablesAnimations = true
            withTransaction(snap) {
                visibleMarquee = marquee
                shapeGroupAnchor = anchor
                shapeGroupScale = startScale
                shapeGroupOffset = startOffset
                marqueeOpacity = 0.0
            }

            DispatchQueue.main.async {
                withAnimation(.easeOut(duration: 0.14)) {
                    marqueeOpacity = 1.0
                }
                withAnimation(.spring(response: 0.36, dampingFraction: 0.78)) {
                    shapeGroupScale = 1.0
                    shapeGroupOffset = .zero
                }
            }
        } else {
            withAnimation(.easeOut(duration: 0.24)) {
                marqueeOpacity = 0.0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) {
                if state.activeShapeMarquee == nil {
                    visibleMarquee = nil
                }
            }
        }
    }
}

/// Original ChatGPT Skydive floating label renderer:
/// - Default `bg=off`: borderless crisp SF Pro typography with subtle dual-layer contrast shadow
///   (matches original Photo Booth `Ryan 0` / `Luke 0` aesthetic over both bright and dark windows)
/// - Optional `bg=glass` (translucent Liquid Glass pill) and `bg=dark` (high-contrast dark pill)
/// - Supports all 11 Apple typography styles (`LabelFontStyle`), `emphasized`, and inline `[[sf:<name>]]` symbols.
private struct FloatingLabelBadgeView: View {
    @Environment(\.colorScheme) private var colorScheme
    let label: FloatingLabel
    let canvasSize: CGSize
    var clampToDesktopInsets: Bool = true

    private var usesLightBacking: Bool {
        AnswerStyleResolver.backingTone(for: label.color) == .lightHighContrast
    }

    private var resolvedFontWeight: Font.Weight {
        if let style = label.fontStyle {
            return style.fontWeight(emphasized: label.emphasized)
        }
        return label.emphasized ? .bold : .semibold
    }

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let textColor = AnswerStyleResolver.resolveSwiftUIColor(label.color, palette: palette)
        let isBlackText = (label.color?.lowercased() == "black")

        let rawX = CGFloat(label.x) * canvasSize.width
        let rawY = CGFloat(label.y) * canvasSize.height
        let clampedX: CGFloat = {
            if label.anchorTopLeft {
                return clampToDesktopInsets
                    ? min(max(12, rawX), max(12, canvasSize.width - 48))
                    : min(max(8, rawX), max(8, canvasSize.width - 36))
            }
            return clampToDesktopInsets
                ? min(max(44, rawX), max(44, canvasSize.width - 44))
                : min(max(24, rawX), max(24, canvasSize.width - 24))
        }()
        let clampedY: CGFloat = {
            if label.anchorTopLeft {
                return clampToDesktopInsets
                    ? min(max(12, rawY), max(12, canvasSize.height - 28))
                    : min(max(8, rawY), max(8, canvasSize.height - 24))
            }
            return clampToDesktopInsets
                ? min(max(42, rawY), max(42, canvasSize.height - 24))
                : min(max(20, rawY), max(20, canvasSize.height - 20))
        }()

        let resolvedFont: Font = {
            if let customName = label.fontName, !customName.isEmpty {
                return .custom(customName, size: label.fontSize).weight(resolvedFontWeight)
            }
            return .system(size: label.fontSize, weight: resolvedFontWeight, design: .default)
        }()

        let richText = SFSymbolRichText.renderText(label.text)
            .font(resolvedFont)
            .foregroundStyle(textColor)
            .lineLimit(3)
            .multilineTextAlignment(label.anchorTopLeft ? .leading : .center)

        let badge = Group {
            switch label.backing {
            case .off:
                richText
                    .shadow(
                        color: isBlackText ? Color.white.opacity(0.85) : Color.black.opacity(0.68),
                        radius: 1.4,
                        x: 0,
                        y: 0.8
                    )
                    .shadow(
                        color: isBlackText ? Color.white.opacity(0.45) : Color.black.opacity(0.42),
                        radius: 5.5,
                        x: 0,
                        y: 2.0
                    )

            case .glass:
                richText
                    .padding(.horizontal, label.fontSize >= 28 ? 16 : 12)
                    .padding(.vertical, label.fontSize >= 28 ? 7 : 5)
                    .skydiveLiquidGlass(
                        cornerRadius: label.fontSize >= 28 ? 18 : 14,
                        tint: nil,
                        clearStyle: true,
                        interactive: false
                    )

            case .dark:
                let backing = usesLightBacking
                    ? Color.white.opacity(0.94)
                    : Color(red: 0.06, green: 0.07, blue: 0.09).opacity(0.92)
                let border = usesLightBacking
                    ? Color.black.opacity(0.14)
                    : Color.white.opacity(0.16)
                richText
                    .padding(.horizontal, label.fontSize >= 28 ? 18 : 13)
                    .padding(.vertical, label.fontSize >= 28 ? 8 : 6)
                    .background(
                        Capsule(style: .continuous)
                            .fill(backing)
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(border, lineWidth: 0.85)
                    )
                    .shadow(color: Color.black.opacity(0.32), radius: 10, x: 0, y: 4)
            }
        }
        .fixedSize()

        Group {
            if label.anchorTopLeft {
                badge.offset(x: clampedX, y: clampedY)
            } else {
                badge.position(x: clampedX, y: clampedY)
            }
        }
        .animation(.spring(response: 0.26, dampingFraction: 0.82), value: label.fontSize)
        .animation(.spring(response: 0.26, dampingFraction: 0.82), value: label.color)
        .animation(.spring(response: 0.22, dampingFraction: 0.84), value: label.text)
    }
}

/// Animated marching-ants dashed selection marquee with corner handles shown briefly (~0.45s)
/// during `scale_shapes`, `move_shapes`, and `paste_shapes`.
private struct ShapeSelectionMarqueeView: View {
    let localRect: CGRect

    var body: some View {
        let padded = localRect.insetBy(dx: -12, dy: -12)
        let w = max(28, padded.width)
        let h = max(28, padded.height)
        let accent = Color(red: 0.22, green: 0.84, blue: 1.0)

        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
            let phase = -CGFloat(timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.0)) * 22.0
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(accent.opacity(0.05))

                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(
                        accent.opacity(0.90),
                        style: StrokeStyle(lineWidth: 1.6, lineCap: .round, dash: [6, 5], dashPhase: phase)
                    )
                    .shadow(color: accent.opacity(0.45), radius: 5)

                ForEach(0..<4, id: \.self) { idx in
                    let isRight = (idx == 1 || idx == 3)
                    let isBottom = (idx == 2 || idx == 3)
                    Circle()
                        .fill(Color.white)
                        .overlay(Circle().stroke(accent, lineWidth: 1.5))
                        .frame(width: 7.5, height: 7.5)
                        .shadow(color: Color.black.opacity(0.28), radius: 2)
                        .position(x: isRight ? w : 0, y: isBottom ? h : 0)
                }
            }
            .frame(width: w, height: h)
            .position(x: padded.minX + w * 0.5, y: padded.minY + h * 0.5)
        }
    }
}

private struct DrawnShapeOverlayView: View {
    let shape: DrawnShape
    @ObservedObject var geometry: CanvasGeometryModel
    let canvasBounds: CGRect

    @State private var strokeProgress: CGFloat = 0.0
    @State private var fillProgress: Double = 0.0
    @State private var labelOpacity: Double = 0.0

    private static let strokeDuration: Double = 0.22
    private static let fillDuration: Double = 0.15

    private var strokeColor: Color {
        shape.color.swiftUIColor
    }

    private var effectiveFillColor: Color {
        (shape.fillColor ?? shape.color).swiftUIColor
    }

    private var roundStroke: StrokeStyle {
        StrokeStyle(lineWidth: shape.lineWidth, lineCap: .round, lineJoin: .round)
    }

    private var localBounds: CGRect {
        geometry.localRect(fromCG: shape.screenBounds)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            shapeBody

            if !shape.label.isEmpty {
                let bounds = localBounds
                let labelX = max(12, min(bounds.minX, canvasBounds.width - 180))
                let placeAbove = bounds.minY >= 38
                let labelY = placeAbove ? (bounds.minY - 34) : min(canvasBounds.height - 36, bounds.maxY + 10)

                HStack(spacing: 6) {
                    Circle()
                        .fill(strokeColor)
                        .frame(width: 7, height: 7)
                        .shadow(color: strokeColor.opacity(0.85), radius: 4)

                    Text(shape.label)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.96))
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .liquidGlassPlatter(
                    cornerRadius: 11,
                    tint: NSColor(
                        calibratedRed: shape.color.red,
                        green: shape.color.green,
                        blue: shape.color.blue,
                        alpha: 0.28
                    ),
                    interactive: false
                )
                .offset(x: labelX, y: max(10, labelY))
                .opacity(labelOpacity)
            }
        }
        .frame(width: canvasBounds.width, height: canvasBounds.height, alignment: .topLeading)
        .onAppear {
            let delay = shape.animationDelay
            let dur = shape.kind == .pen ? 0.26 : Self.strokeDuration
            withAnimation(.easeOut(duration: dur).delay(delay)) {
                strokeProgress = 1.0
            }
            withAnimation(.easeOut(duration: Self.fillDuration).delay(delay + dur * 0.78)) {
                fillProgress = 1.0
                labelOpacity = 1.0
            }
        }
    }

    @ViewBuilder
    private var shapeBody: some View {
        switch shape.kind {
        case .circle:
            let center = geometry.localPoint(fromCG: shape.center ?? CGPoint(x: shape.rect?.midX ?? 0, y: shape.rect?.midY ?? 0))
            let radius = max(8, shape.radius ?? ((shape.rect?.width ?? 120) / 2.0))
            let diameter = radius * 2.0
            ZStack {
                if shape.fillOpacity > 0.001 {
                    Circle()
                        .fill(effectiveFillColor.opacity(shape.fillOpacity * fillProgress))
                }
                if shape.hasStroke {
                    Circle()
                        .trim(from: 0, to: strokeProgress)
                        .stroke(strokeColor, style: roundStroke)
                        .rotationEffect(.degrees(-90))
                        .shadow(color: strokeColor.opacity(0.45), radius: 5)
                }
            }
            .frame(width: diameter, height: diameter)
            .position(x: center.x, y: center.y)

        case .arc:
            let center = geometry.localPoint(fromCG: shape.center ?? CGPoint(x: shape.rect?.midX ?? 0, y: shape.rect?.midY ?? 0))
            let radius = max(8, shape.radius ?? ((shape.rect?.width ?? 120) / 2.0))
            ArcVectorShape(
                center: center,
                radius: radius,
                startAngleDegrees: shape.startAngle ?? 0.0,
                endAngleDegrees: shape.endAngle ?? 180.0
            )
            .trim(from: 0, to: strokeProgress)
            .stroke(strokeColor, style: roundStroke)
            .shadow(color: strokeColor.opacity(0.42), radius: 4)

        case .rect:
            let localRect = localBounds
            let w = max(12, localRect.width)
            let h = max(12, localRect.height)
            ZStack {
                if shape.fillOpacity > 0.001 {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(effectiveFillColor.opacity(shape.fillOpacity * fillProgress))
                }
                if shape.hasStroke {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .trim(from: 0, to: strokeProgress)
                        .stroke(strokeColor, style: roundStroke)
                        .shadow(color: strokeColor.opacity(0.45), radius: 5)
                }
            }
            .frame(width: w, height: h)
            .position(x: localRect.minX + w / 2.0, y: localRect.minY + h / 2.0)

        case .line:
            let start = geometry.localPoint(fromCG: shape.startPoint ?? localBounds.origin)
            let end = geometry.localPoint(fromCG: shape.endPoint ?? CGPoint(x: localBounds.maxX, y: localBounds.maxY))
            LineVectorShape(start: start, end: end)
                .trim(from: 0, to: strokeProgress)
                .stroke(strokeColor, style: roundStroke)
                .shadow(color: strokeColor.opacity(0.42), radius: 4)

        case .arrow:
            let start = geometry.localPoint(fromCG: shape.startPoint ?? localBounds.origin)
            let end = geometry.localPoint(fromCG: shape.endPoint ?? CGPoint(x: localBounds.maxX, y: localBounds.maxY))
            ArrowVectorShape(start: start, end: end, headLength: max(16, shape.lineWidth * 4.0))
                .trim(from: 0, to: strokeProgress)
                .stroke(strokeColor, style: roundStroke)
                .shadow(color: strokeColor.opacity(0.45), radius: 5)

        case .polyline:
            let localPoints = (shape.points ?? []).map { geometry.localPoint(fromCG: $0) }
            if localPoints.count >= 2 {
                let vectorShape = PolylineVectorShape(
                    points: localPoints,
                    closed: shape.closed,
                    smooth: shape.smooth
                )
                ZStack {
                    if shape.closed && shape.fillOpacity > 0.001 {
                        vectorShape
                            .fill(effectiveFillColor.opacity(shape.fillOpacity * fillProgress))
                    }
                    if shape.hasStroke {
                        vectorShape
                            .trim(from: 0, to: strokeProgress)
                            .stroke(strokeColor, style: roundStroke)
                            .shadow(color: strokeColor.opacity(0.40), radius: 4)
                    }
                }
            }

        case .pen:
            // True hand-drawn marker ink: Catmull-Rom spline passing through every point,
            // round cap/join, rich flat pigment with subtle natural contact shadow (NO neon glow or double outline).
            let localPoints = (shape.points ?? []).map { geometry.localPoint(fromCG: $0) }
            if localPoints.count >= 2 {
                let inkShape = CatmullRomVectorShape(points: localPoints, closed: shape.closed)
                ZStack {
                    if shape.fillOpacity > 0.001 && (shape.closed || shape.fillColor != nil) {
                        inkShape
                            .fill(effectiveFillColor.opacity(shape.fillOpacity * fillProgress))
                    }
                    inkShape
                        .trim(from: 0, to: strokeProgress)
                        .stroke(strokeColor, style: roundStroke)
                        .shadow(color: Color.black.opacity(0.18), radius: 1.5, x: 0, y: 0.8)
                }
            }
        }
    }
}

/// `Shape` conformers so SwiftUI `.trim(from: 0, to:)` animates stroke-by-stroke cleanly at 120fps.
private struct LineVectorShape: Shape {
    let start: CGPoint
    let end: CGPoint

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: start)
        path.addLine(to: end)
        return path
    }
}

private struct ArcVectorShape: Shape {
    let center: CGPoint
    let radius: CGFloat
    let startAngleDegrees: Double
    let endAngleDegrees: Double

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addArc(
            center: center,
            radius: radius,
            startAngle: .degrees(startAngleDegrees),
            endAngle: .degrees(endAngleDegrees),
            clockwise: endAngleDegrees < startAngleDegrees
        )
        return path
    }
}

private struct PolylineVectorShape: Shape {
    let points: [CGPoint]
    let closed: Bool
    let smooth: Bool

    func path(in rect: CGRect) -> Path {
        InkPathBuilder.polylinePath(points: points, closed: closed, smooth: smooth)
    }
}

private struct CatmullRomVectorShape: Shape {
    let points: [CGPoint]
    let closed: Bool

    func path(in rect: CGRect) -> Path {
        InkPathBuilder.catmullRomPath(points: points, closed: closed)
    }
}

/// Builds smooth (Catmull-Rom cubic / quadratic midpoint Bézier) or straight SwiftUI `Path`s.
public enum InkPathBuilder {
    /// Interpolating Catmull-Rom spline converted to cubic Bézier segments so freehand `.pen`
    /// strokes pass smoothly through every control point with authentic marker feel.
    public static func catmullRomPath(points: [CGPoint], closed: Bool = false) -> Path {
        guard points.count >= 2 else { return Path() }
        if points.count == 2 {
            return Path { p in
                p.move(to: points[0])
                p.addLine(to: points[1])
            }
        }
        return Path { path in
            let n = points.count
            path.move(to: points[0])
            let segCount = closed ? n : (n - 1)
            for i in 0..<segCount {
                let p0 = closed ? points[(i - 1 + n) % n] : points[max(0, i - 1)]
                let p1 = points[i]
                let p2 = closed ? points[(i + 1) % n] : points[min(n - 1, i + 1)]
                let p3 = closed ? points[(i + 2) % n] : points[min(n - 1, i + 2)]

                let c1 = CGPoint(
                    x: p1.x + (p2.x - p0.x) / 6.0,
                    y: p1.y + (p2.y - p0.y) / 6.0
                )
                let c2 = CGPoint(
                    x: p2.x - (p3.x - p1.x) / 6.0,
                    y: p2.y - (p3.y - p1.y) / 6.0
                )
                path.addCurve(to: p2, control1: c1, control2: c2)
            }
            if closed {
                path.closeSubpath()
            }
        }
    }

    public static func polylinePath(points: [CGPoint], closed: Bool, smooth: Bool) -> Path {
        guard points.count >= 2 else { return Path() }
        return Path { path in
            if smooth && points.count >= 3 {
                if closed {
                    let n = points.count
                    let startMid = CGPoint(
                        x: (points[n - 1].x + points[0].x) * 0.5,
                        y: (points[n - 1].y + points[0].y) * 0.5
                    )
                    path.move(to: startMid)
                    for i in 0..<n {
                        let next = points[(i + 1) % n]
                        let mid = CGPoint(
                            x: (points[i].x + next.x) * 0.5,
                            y: (points[i].y + next.y) * 0.5
                        )
                        path.addQuadCurve(to: mid, control: points[i])
                    }
                    path.closeSubpath()
                } else {
                    path.move(to: points[0])
                    for i in 1..<(points.count - 1) {
                        let mid = CGPoint(
                            x: (points[i].x + points[i + 1].x) * 0.5,
                            y: (points[i].y + points[i + 1].y) * 0.5
                        )
                        path.addQuadCurve(to: mid, control: points[i])
                    }
                    path.addLine(to: points[points.count - 1])
                }
            } else {
                path.move(to: points[0])
                for pt in points.dropFirst() {
                    path.addLine(to: pt)
                }
                if closed {
                    path.closeSubpath()
                }
            }
        }
    }
}

private struct ArrowVectorShape: Shape {
    let start: CGPoint
    let end: CGPoint
    let headLength: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: start)
        path.addLine(to: end)

        let angle = atan2(end.y - start.y, end.x - start.x)
        let wingAngle: CGFloat = .pi / 6.2
        let p1 = CGPoint(
            x: end.x - headLength * cos(angle - wingAngle),
            y: end.y - headLength * sin(angle - wingAngle)
        )
        let p2 = CGPoint(
            x: end.x - headLength * cos(angle + wingAngle),
            y: end.y - headLength * sin(angle + wingAngle)
        )
        path.move(to: end)
        path.addLine(to: p1)
        path.move(to: end)
        path.addLine(to: p2)
        return path
    }
}

private struct HighlightCalloutView: View {
    @Environment(\.colorScheme) private var colorScheme
    let highlight: ScreenHighlight
    let localRect: CGRect
    let canvasBounds: CGRect

    @State private var pulse = false
    @State private var appeared = false

    private let cornerRadius: CGFloat = 14

    private var strokeGradient: LinearGradient {
        LinearGradient(
            colors: [
                Color(red: 0.08, green: 0.78, blue: 1.0),
                Color(red: 0.24, green: 0.50, blue: 1.0),
                Color(red: 0.58, green: 0.36, blue: 1.0)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let clampedX = max(8, min(localRect.origin.x, canvasBounds.width - max(localRect.width, 40) - 8))
        let clampedY = max(8, min(localRect.origin.y, canvasBounds.height - max(localRect.height, 40) - 8))
        let placeCaptionAbove = clampedY >= 38

        ZStack(alignment: .topLeading) {
            // Luminous highlight callout frame (vivid over both light & dark desktop windows)
            ZStack {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.08, green: 0.74, blue: 1.0).opacity(pulse ? 0.14 : 0.08),
                                Color(red: 0.38, green: 0.42, blue: 1.0).opacity(pulse ? 0.11 : 0.06)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )

                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(strokeGradient, lineWidth: 2.2)
                    .shadow(color: Color(red: 0.06, green: 0.58, blue: 0.96).opacity(pulse ? 0.58 : 0.32), radius: 9)

                CornerBracketsShape(cornerRadius: cornerRadius, armLength: min(18, min(localRect.width, localRect.height) * 0.24))
                    .stroke(
                        Color(red: 0.16, green: 0.84, blue: 1.0),
                        style: StrokeStyle(lineWidth: 3.0, lineCap: .round, lineJoin: .round)
                    )
                    .shadow(color: Color(red: 0.06, green: 0.62, blue: 1.0).opacity(0.75), radius: 5)
            }
            .frame(width: max(localRect.width, 24), height: max(localRect.height, 24))
            .position(
                x: clampedX + max(localRect.width, 24) / 2.0,
                y: clampedY + max(localRect.height, 24) / 2.0
            )
            .scaleEffect(appeared ? 1.0 : 0.94)
            .opacity(appeared ? 1.0 : 0.0)

            // Top-left adaptive Liquid Glass caption pill
            if !highlight.caption.isEmpty {
                HStack(spacing: 6) {
                    Circle()
                        .fill(palette.accentCyan)
                        .frame(width: 6, height: 6)
                        .shadow(color: palette.accentCyan.opacity(0.65), radius: 3)

                    Text(highlight.caption)
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .liquidGlassPlatter(
                    cornerRadius: 11,
                    tint: NSColor.systemCyan.withAlphaComponent(0.10),
                    interactive: false
                )
                .offset(
                    x: clampedX,
                    y: placeCaptionAbove ? (clampedY - 32) : (clampedY + 8)
                )
                .opacity(appeared ? 1.0 : 0.0)
            }
        }
        .onAppear {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.80)) {
                appeared = true
            }
            withAnimation(.easeInOut(duration: 1.5).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
    }
}

/// Draws four luminous rounded corner brackets around a highlight callout frame.
private struct CornerBracketsShape: Shape {
    var cornerRadius: CGFloat
    var armLength: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let r = min(cornerRadius, min(rect.width, rect.height) / 2.0)
        let arm = max(armLength, r + 4)

        // Top-left
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + arm))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        path.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + arm, y: rect.minY))

        // Top-right
        path.move(to: CGPoint(x: rect.maxX - arm, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + r), control: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + arm))

        // Bottom-right
        path.move(to: CGPoint(x: rect.maxX, y: rect.maxY - arm))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - arm, y: rect.maxY))

        // Bottom-left
        path.move(to: CGPoint(x: rect.minX + arm, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - r), control: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - arm))

        return path
    }
}

/// Concentric expanding luminous glass ripple rings triggered on agent clicks.
private struct ClickRippleView: View {
    @State private var expanded = false

    var body: some View {
        ZStack {
            // Outer trailing halo ring
            Circle()
                .stroke(
                    LinearGradient(
                        colors: [
                            Color(red: 0.08, green: 0.78, blue: 1.0),
                            Color(red: 0.38, green: 0.44, blue: 1.0)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: expanded ? 1.2 : 3.0
                )
                .frame(width: 28, height: 28)
                .scaleEffect(expanded ? 2.8 : 0.35)
                .opacity(expanded ? 0.0 : 0.92)

            // Secondary azure-cyan wave ring (visible over both light and dark windows)
            Circle()
                .stroke(Color(red: 0.14, green: 0.66, blue: 1.0).opacity(0.90), lineWidth: expanded ? 0.9 : 2.2)
                .frame(width: 22, height: 22)
                .scaleEffect(expanded ? 2.1 : 0.25)
                .opacity(expanded ? 0.0 : 0.88)

            // Inner luminous core flash
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color.white.opacity(0.95),
                            Color(red: 0.12, green: 0.76, blue: 1.0).opacity(0.65),
                            Color.clear
                        ],
                        center: .center,
                        startRadius: 0,
                        endRadius: 14
                    )
                )
                .frame(width: 24, height: 24)
                .scaleEffect(expanded ? 1.35 : 0.4)
                .opacity(expanded ? 0.0 : 0.95)
        }
        .shadow(color: Color(red: 0.08, green: 0.64, blue: 1.0).opacity(0.62), radius: 8)
        .onAppear {
            withAnimation(.easeOut(duration: 0.85)) {
                expanded = true
            }
        }
    }
}

// MARK: - 2. Restylable Tight Fit-Content High-Contrast Answer Pill View

private struct AnswerPlatterRootView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var state: AppState
    let minPlatterWidth: CGFloat
    let maxPlatterWidth: CGFloat
    let maxBodyHeight: CGFloat
    let padX: CGFloat
    let padTop: CGFloat
    let padBottom: CGFloat
    let onSizeMeasured: (CGSize) -> Void
    let onHoverChanged: (Bool) -> Void

    @State private var isHoveringPlatter = false
    @State private var copiedRecently = false
    @State private var isHoveringCopy = false
    @State private var isHoveringClose = false
    @State private var intrinsicSize: CGSize = CGSize(width: 96, height: 38)
    @State private var measuredForSignature: String = ""
    @State private var streamingDotPulse = false
    @State private var dotRevealExpanded = true

    private var usesLightBacking: Bool {
        AnswerStyleResolver.backingTone(for: state.answerTextColor) == .lightHighContrast
    }

    private var backingFill: Color {
        usesLightBacking
            ? Color.white.opacity(0.94)
            : Color(red: 0.06, green: 0.07, blue: 0.09).opacity(0.92)
    }

    private var backingBorder: Color {
        usesLightBacking
            ? Color.black.opacity(0.12)
            : Color.white.opacity(0.14)
    }

    private var hoverButtonForeground: Color {
        usesLightBacking ? Color.black.opacity(0.80) : Color.white.opacity(0.88)
    }

    private var hoverButtonFill: Color {
        usesLightBacking ? Color.black.opacity(0.08) : Color.white.opacity(0.14)
    }

    private var hoverButtonHoverFill: Color {
        usesLightBacking ? Color.black.opacity(0.16) : Color.white.opacity(0.24)
    }

    private var fontWeight: Font.Weight {
        (state.answerBold || state.answerFontSize >= 24) ? .semibold : .medium
    }

    private var horizontalPadding: CGFloat {
        AnswerPlatterLayout.horizontalPadding(fontSize: state.answerFontSize)
    }

    private var verticalPadding: CGFloat {
        AnswerPlatterLayout.verticalPadding(fontSize: state.answerFontSize)
    }

    private func styledAnswerText(palette: GlassPalette) -> some View {
        let resolvedColor = AnswerStyleResolver.resolveSwiftUIColor(state.answerTextColor, palette: palette)
        let dotColor = state.isStreamingAnswer
            ? palette.accentCyan.opacity(streamingDotPulse ? 0.95 : 0.32)
            : Color.clear
        let displayText: Text = state.isStreamingAnswer
            ? (markdownText(state.streamingAnswer) + Text(" ●").foregroundColor(dotColor))
            : markdownText(state.streamingAnswer)
        return displayText
            .font(.system(size: state.answerFontSize, weight: fontWeight, design: .rounded))
            .foregroundStyle(resolvedColor)
            .lineSpacing(max(3.5, state.answerFontSize * 0.22))
            .multilineTextAlignment(.leading)
            .textSelection(.enabled)
            .onChange(of: state.isStreamingAnswer) { _, streaming in
                if streaming {
                    streamingDotPulse = false
                    withAnimation(.easeInOut(duration: 0.65).repeatForever(autoreverses: true)) {
                        streamingDotPulse = true
                    }
                } else {
                    withAnimation(.easeOut(duration: 0.16)) {
                        streamingDotPulse = false
                    }
                }
            }
            .onAppear {
                if state.isStreamingAnswer {
                    withAnimation(.easeInOut(duration: 0.65).repeatForever(autoreverses: true)) {
                        streamingDotPulse = true
                    }
                }
            }
    }

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let springAnim = Animation.spring(response: 0.32, dampingFraction: 0.82)
        let currentSignature = "\(state.streamingAnswer)|\(state.answerFontSize)|\(state.answerBold)|\(state.isStreamingAnswer)"
        let layoutSpec = AnswerPlatterLayout.measureSize(
            text: state.streamingAnswer,
            fontSize: state.answerFontSize,
            bold: state.answerBold,
            isStreaming: state.isStreamingAnswer,
            maxWidth: maxPlatterWidth,
            maxHeight: maxBodyHeight
        )
        let effectiveIntrinsicHeight = (measuredForSignature == currentSignature && intrinsicSize.height > 1)
            ? intrinsicSize.height
            : layoutSpec.height
        let needsScroll = layoutSpec.needsScroll || effectiveIntrinsicHeight > maxBodyHeight
        let effectiveSingleLine = layoutSpec.isSingleLine && !needsScroll && effectiveIntrinsicHeight <= (state.answerFontSize * 1.95 + verticalPadding * 2)
        let cornerRadius = AnswerPlatterLayout.cornerRadius(
            forHeight: min(effectiveIntrinsicHeight, maxBodyHeight),
            fontSize: state.answerFontSize,
            isSingleLine: effectiveSingleLine
        )

        ZStack(alignment: .bottom) {
            // Intrinsic unbounded fit-content measurement (both width and height, independent of current NSPanel frame)
            styledAnswerText(palette: palette)
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, verticalPadding)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minWidth: minPlatterWidth, maxWidth: maxPlatterWidth)
                .hidden()
                .allowsHitTesting(false)
                .background(
                    GeometryReader { geo in
                        Color.clear
                            .preference(key: PlatterSizePreferenceKey.self, value: geo.size)
                    }
                )

            Group {
                if needsScroll {
                    ScrollView(.vertical, showsIndicators: true) {
                        styledAnswerText(palette: palette)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, horizontalPadding)
                            .padding(.vertical, verticalPadding)
                    }
                    .frame(width: maxPlatterWidth, height: maxBodyHeight)
                } else {
                    styledAnswerText(palette: palette)
                        .padding(.horizontal, horizontalPadding)
                        .padding(.vertical, verticalPadding)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minWidth: minPlatterWidth, maxWidth: maxPlatterWidth)
                }
            }
            .background {
                switch state.answerBackingStyle {
                case .dark:
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(backingFill)
                        .overlay(
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .strokeBorder(backingBorder, lineWidth: 0.85)
                        )
                        .shadow(color: Color.black.opacity(0.28), radius: 14, x: 0, y: 6)
                case .glass:
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Color.clear)
                        .skydiveLiquidGlass(
                            cornerRadius: cornerRadius,
                            tint: nil,
                            clearStyle: false,
                            interactive: true
                        )
                case .off:
                    Color.clear
                }
            }
            .shadow(
                color: state.answerBackingStyle == .off ? Color.black.opacity(0.60) : Color.clear,
                radius: state.answerBackingStyle == .off ? 4 : 0,
                x: 0,
                y: state.answerBackingStyle == .off ? 1.5 : 0
            )
            .overlay(alignment: .leading) {
                if !dotRevealExpanded {
                    Circle()
                        .fill(palette.accentCyan)
                        .frame(width: 11, height: 11)
                        .padding(.leading, 8)
                        .transition(.opacity)
                }
            }
            .scaleEffect(x: dotRevealExpanded ? 1.0 : 0.18, y: dotRevealExpanded ? 1.0 : 0.56, anchor: .leading)
            .opacity(dotRevealExpanded ? 1.0 : 0.72)
            .overlay(alignment: .topTrailing) {
                HStack(spacing: 4) {
                    Button {
                        copyAnswerToPasteboard()
                    } label: {
                        Image(systemName: copiedRecently ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(copiedRecently ? palette.accentGreen : hoverButtonForeground)
                            .frame(width: 22, height: 22)
                            .background(
                                Circle()
                                    .fill(isHoveringCopy ? hoverButtonHoverFill : hoverButtonFill)
                            )
                            .overlay(Circle().strokeBorder(backingBorder, lineWidth: 0.7))
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        withAnimation(.easeOut(duration: 0.14)) {
                            isHoveringCopy = hovering
                        }
                    }
                    .help("复制回答内容")

                    Button {
                        withAnimation(.easeOut(duration: 0.18)) {
                            state.dismissAnswerPlatter()
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(hoverButtonForeground)
                            .frame(width: 22, height: 22)
                            .background(
                                Circle()
                                    .fill(isHoveringClose ? hoverButtonHoverFill : hoverButtonFill)
                            )
                            .overlay(Circle().strokeBorder(backingBorder, lineWidth: 0.7))
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        withAnimation(.easeOut(duration: 0.14)) {
                            isHoveringClose = hovering
                        }
                    }
                    .help("关闭回答卡片")
                }
                .padding(.top, 6)
                .padding(.trailing, 6)
                .opacity(isHoveringPlatter || copiedRecently ? 1 : 0)
                .allowsHitTesting(isHoveringPlatter || copiedRecently)
                .animation(.easeOut(duration: 0.16), value: isHoveringPlatter)
            }
            .animation(springAnim, value: state.answerFontSize)
            .animation(springAnim, value: state.answerTextColor)
            .animation(springAnim, value: state.answerBold)
            .onHover { hovering in
                isHoveringPlatter = hovering
                onHoverChanged(hovering)
            }
            .onAppear {
                triggerDotToPillReveal()
            }
            .onChange(of: state.answerRevealToken) { _, _ in
                triggerDotToPillReveal()
            }
        }
        .onPreferenceChange(PlatterSizePreferenceKey.self) { size in
            if size.width > 1 && size.height > 1 {
                intrinsicSize = size
                measuredForSignature = currentSignature
                let reportedWidth = min(max(size.width, minPlatterWidth), maxPlatterWidth)
                let reportedHeight = min(size.height, maxBodyHeight)
                onSizeMeasured(CGSize(width: reportedWidth, height: reportedHeight))
            }
        }
        .padding(.leading, padX)
        .padding(.trailing, padX)
        .padding(.top, padTop)
        .padding(.bottom, padBottom)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }

    private func triggerDotToPillReveal() {
        var snap = Transaction()
        snap.disablesAnimations = true
        withTransaction(snap) {
            dotRevealExpanded = false
        }
        DispatchQueue.main.async {
            withAnimation(.spring(response: 0.24, dampingFraction: 0.80)) {
                dotRevealExpanded = true
            }
        }
    }

    private func copyAnswerToPasteboard() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(state.streamingAnswer, forType: .string)
        withAnimation(.easeOut(duration: 0.16)) {
            copiedRecently = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation(.easeOut(duration: 0.2)) {
                copiedRecently = false
            }
        }
    }
}

// MARK: - 3. Interactive Pinned Cards Column View

private struct PinnedCardsRootView: View {
    @ObservedObject var state: AppState
    let cardWidth: CGFloat
    let padX: CGFloat
    let padTop: CGFloat
    let padBottom: CGFloat
    let onHeightMeasured: (CGFloat) -> Void

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .trailing, spacing: 11) {
                ForEach(state.pinnedCards) { card in
                    PinnedCardView(card: card) {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                            state.removeCard(id: card.id)
                        }
                    }
                    .frame(width: cardWidth)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }

                if state.pinnedCards.count >= 2 {
                    ClearAllCardsChip {
                        withAnimation(.easeOut(duration: 0.22)) {
                            state.clearCards()
                        }
                    }
                    .transition(.opacity)
                }
            }
            .background(
                GeometryReader { geo in
                    Color.clear
                        .preference(key: CardsHeightPreferenceKey.self, value: geo.size.height)
                }
            )
            .padding(.leading, padX)
            .padding(.trailing, padX)
            .padding(.top, padTop)
            .padding(.bottom, padBottom)
        }
        .onPreferenceChange(CardsHeightPreferenceKey.self) { height in
            if height > 1 {
                onHeightMeasured(height)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .animation(.spring(response: 0.30, dampingFraction: 0.84), value: state.pinnedCards)
    }
}

private struct PinnedCardView: View {
    @Environment(\.colorScheme) private var colorScheme
    let card: PinnedCard
    let onClose: () -> Void

    @State private var isHoveringClose = false

    private func badgeStyle(palette: GlassPalette) -> (color: Color, icon: String) {
        switch card.badge.uppercased() {
        case "SCHEDULE":
            return (palette.accentBlue, "calendar")
        case "ACTION":
            return (palette.accentAmber, "bolt.fill")
        case "INSIGHT":
            return (palette.accentViolet, "sparkles")
        default:
            return (palette.accentGreen, "pin.fill")
        }
    }

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let style = badgeStyle(palette: palette)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: style.icon)
                        .font(.system(size: 9.5, weight: .bold))
                    Text(card.badge.uppercased())
                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                        .tracking(0.5)
                }
                .foregroundStyle(style.color)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(
                    Capsule()
                        .fill(style.color.opacity(palette.isDark ? 0.16 : 0.12))
                        .overlay(
                            Capsule()
                                .strokeBorder(style.color.opacity(palette.isDark ? 0.32 : 0.28), lineWidth: 0.7)
                        )
                )

                Spacer()

                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(isHoveringClose ? palette.primaryText : palette.iconMuted)
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    withAnimation(.easeOut(duration: 0.14)) {
                        isHoveringClose = hovering
                    }
                }
                .help("移除此卡片")
            }

            Text(card.title)
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .foregroundStyle(palette.primaryText)
                .lineLimit(2)

            markdownText(card.body)
                .font(.system(size: 12.5, weight: .regular))
                .foregroundStyle(palette.secondaryText)
                .lineSpacing(3.5)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .liquidGlassPlatter(cornerRadius: 18, tint: nil, interactive: true)
    }
}

private struct ClearAllCardsChip: View {
    @Environment(\.colorScheme) private var colorScheme
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        let palette = GlassPalette(colorScheme)

        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                Text("清除全部")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
            }
            .foregroundStyle(isHovering ? palette.primaryText : palette.secondaryText)
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(
                Capsule()
                    .fill(isHovering ? palette.chipHoverFill : Color.clear)
            )
            .contentShape(Capsule())
            .liquidGlassPlatter(
                cornerRadius: 14,
                tint: nil,
                clearStyle: true,
                interactive: true
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.14)) {
                isHovering = hovering
            }
        }
    }
}

// MARK: - Shared Helpers

private struct PlatterSizePreferenceKey: PreferenceKey {
    static let defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next.width > 0 && next.height > 0 { value = next }
    }
}

private struct CardsHeightPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private func markdownText(_ raw: String) -> Text {
    let options = AttributedString.MarkdownParsingOptions(
        interpretedSyntax: .inlineOnlyPreservingWhitespace
    )
    if let attributed = try? AttributedString(markdown: raw, options: options) {
        return Text(attributed)
    }
    return Text(raw)
}

// MARK: - 4. InkClosePanel Hover-Reveal Close Button

private struct InkCloseButtonView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: InkCloseHoverModel
    let onHoverButton: (Bool) -> Void
    let onDismiss: () -> Void

    @State private var hovering = false

    var body: some View {
        let palette = GlassPalette(colorScheme)
        Button(action: onDismiss) {
            ZStack {
                Circle()
                    .fill(
                        palette.isDark
                            ? Color(white: 0.16, opacity: hovering ? 0.96 : 0.84)
                            : Color(white: 0.96, opacity: hovering ? 0.98 : 0.90)
                    )
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(hovering ? palette.primaryText : palette.secondaryText)
            }
            .frame(width: InkCloseHitTester.closeButtonSize, height: InkCloseHitTester.closeButtonSize)
            .overlay(
                Circle()
                    .strokeBorder(palette.isDark ? Color.white.opacity(0.22) : Color.black.opacity(0.14), lineWidth: 0.8)
            )
            .shadow(color: Color.black.opacity(0.24), radius: 5, x: 0, y: 2)
            .scaleEffect(hovering ? 1.08 : 1.0)
        }
        .buttonStyle(.plain)
        .onHover { h in
            withAnimation(.easeOut(duration: 0.12)) { hovering = h }
            onHoverButton(h)
        }
        .help(model.target?.tooltip ?? "擦除此图形")
    }
}

// MARK: - 5. Draggable Liquid Glass Backing Container (`platter`)

private struct GlassPlatterPanelView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var state: AppState
    let platterID: String
    let onClose: () -> Void

    @State private var hoveringPlatter = false
    @State private var hoveringClose = false

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let platter = state.glassPlatters.first(where: { $0.id == platterID })
        let radius = platter?.cornerRadius ?? 22.0
        let nsTint: NSColor? = platter?.tint.map { t in
            let luma = 0.2126 * t.red + 0.7152 * t.green + 0.0722 * t.blue
            let alpha = luma < 0.25
                ? max(0.55, min(0.84, t.alpha * 0.76))
                : max(0.18, min(0.55, t.alpha * 0.34))
            return NSColor(calibratedRed: t.red, green: t.green, blue: t.blue, alpha: alpha)
        }
        let darkVeilColor: Color? = platter?.tint.flatMap { t in
            let luma = 0.2126 * t.red + 0.7152 * t.green + 0.0722 * t.blue
            guard luma < 0.25 else { return nil }
            return Color(red: t.red, green: t.green, blue: t.blue).opacity(0.76)
        }

        ZStack(alignment: .topTrailing) {
            ZStack {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .skydiveLiquidGlass(
                        cornerRadius: radius,
                        tint: nsTint,
                        clearStyle: false,
                        interactive: true
                    )
                if let darkVeilColor {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(darkVeilColor)
                        .overlay(
                            RoundedRectangle(cornerRadius: radius, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.85)
                        )
                        .allowsHitTesting(false)
                }
            }

            Button(action: onClose) {
                ZStack {
                    Circle()
                        .fill(
                            palette.isDark
                                ? Color(white: 0.18, opacity: hoveringClose ? 0.96 : 0.82)
                                : Color(white: 0.96, opacity: hoveringClose ? 0.98 : 0.90)
                        )
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(hoveringClose ? palette.primaryText : palette.iconMuted)
                }
                .frame(width: 20, height: 20)
                .overlay(
                    Circle()
                        .strokeBorder(palette.isDark ? Color.white.opacity(0.20) : Color.black.opacity(0.12), lineWidth: 0.7)
                )
                .scaleEffect(hoveringClose ? 1.08 : 1.0)
            }
            .buttonStyle(.plain)
            .padding(.top, 8)
            .padding(.trailing, 8)
            .opacity(hoveringPlatter || hoveringClose ? 1.0 : 0.0)
            .allowsHitTesting(hoveringPlatter || hoveringClose)
            .animation(.easeOut(duration: 0.14), value: hoveringPlatter)
            .onHover { h in
                withAnimation(.easeOut(duration: 0.12)) { hoveringClose = h }
            }
            .help("关闭毛玻璃底板")
        }
        .onHover { hoveringPlatter = $0 }
    }
}

// MARK: - 6. Standalone Translucent Liquid Glass Floating Whiteboard (`canvas`)

private struct FloatingCanvasWindowView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var state: AppState
    let canvasID: String
    @ObservedObject var geometry: CanvasGeometryModel
    let onClear: () -> Void
    let onClose: () -> Void

    @State private var hoveringClear = false
    @State private var hoveringClose = false

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let board = state.floatingCanvases.first(where: { $0.id == canvasID })
        let title = board?.title ?? canvasID
        let shapes = state.shapes(forCanvas: canvasID)
        let labels = state.labels(forCanvas: canvasID)
        let size = geometry.panelFrame.size
        let hasInkBG = state.inkBackgroundOn
            && state.inkBackgroundCanvasID?.lowercased() == canvasID.lowercased()
        let inkBGColor = state.inkBackgroundColor ?? DrawnShapeColor(name: "black", red: 0.06, green: 0.07, blue: 0.09)
        let inkBGIsDark = hasInkBG && (0.2126 * inkBGColor.red + 0.7152 * inkBGColor.green + 0.0722 * inkBGColor.blue) < 0.40

        ZStack(alignment: .topLeading) {
            ZStack {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .skydiveLiquidGlass(
                        cornerRadius: 20,
                        tint: nil,
                        clearStyle: true,
                        interactive: true
                    )
                if hasInkBG {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(inkBGColor.swiftUIColor.opacity(0.92))
                        .overlay(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .strokeBorder(Color.white.opacity(inkBGIsDark ? 0.14 : 0.20), lineWidth: 0.85)
                        )
                        .allowsHitTesting(false)
                }
            }

            // Isolated board drawings & labels
            ZStack(alignment: .topLeading) {
                ForEach(shapes) { shape in
                    DrawnShapeOverlayView(
                        shape: shape,
                        geometry: geometry,
                        canvasBounds: CGRect(origin: .zero, size: size)
                    )
                }
                ForEach(labels) { label in
                    FloatingLabelBadgeView(
                        label: label,
                        canvasSize: size,
                        clampToDesktopInsets: false
                    )
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .clipped()
            .allowsHitTesting(false)

            // Top title bar with drag handle, clear button, and close button
            HStack(spacing: 8) {
                Image(systemName: "scribble.variable")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accentBlue)
                Text(title)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(inkBGIsDark ? Color.white.opacity(0.92) : palette.primaryText)
                    .lineLimit(1)
                Spacer()
                if !shapes.isEmpty || !labels.isEmpty {
                    Button(action: onClear) {
                        Image(systemName: "trash")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(hoveringClear ? palette.primaryText : palette.iconMuted)
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(hoveringClear ? palette.controlHoverFill : palette.controlFill))
                    }
                    .buttonStyle(.plain)
                    .onHover { hoveringClear = $0 }
                    .help("清空白板内容")
                }
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(hoveringClose ? palette.primaryText : palette.iconMuted)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(hoveringClose ? palette.controlHoverFill : palette.controlFill))
                }
                .buttonStyle(.plain)
                .onHover { hoveringClose = $0 }
                .help("关闭白板窗口")
            }
            .padding(.horizontal, 12)
            .padding(.top, 9)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
