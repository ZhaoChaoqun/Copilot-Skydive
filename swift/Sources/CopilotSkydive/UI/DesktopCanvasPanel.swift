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

/// Coordinates the 3-subpanel Desktop Canvas architecture:
/// 1. Full-screen 100% click-through `InkOverlayPanel` (screen highlights + click ripples)
/// 2. Compact interactive `AnswerPlatterPanel` (top-center streaming Markdown answer below Composer)
/// 3. Compact interactive `PinnedCardsPanel` (right-side floating triage/summary cards)
@MainActor
public final class DesktopCanvasPanelController {
    private let state: AppState
    private let geometry: CanvasGeometryModel

    private let inkOverlayPanel: InkOverlayPanel
    private let answerPlatterPanel: InteractiveOverlayPanel
    private let pinnedCardsPanel: InteractiveOverlayPanel

    private var cancellables = Set<AnyCancellable>()
    private var isShown: Bool = false
    private var measuredAnswerContentHeight: CGFloat = 220
    private var measuredCardsContentHeight: CGFloat = 280

    private enum Metrics {
        static let padX: CGFloat = 26
        static let padTop: CGFloat = 14
        static let padBottom: CGFloat = 32

        static let answerWidth: CGFloat = 504
        static let answerMinHeight: CGFloat = 112
        static let answerMaxHeight: CGFloat = 390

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

        // 2. Interactive AnswerPlatterPanel
        let initialAnswerSize = CGSize(
            width: Metrics.answerWidth + Metrics.padX * 2,
            height: 220 + Metrics.padTop + Metrics.padBottom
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

        // Attach interactive SwiftUI hosting views after `self` is initialized so measurement callbacks can reference `self` weakly.
        let answerHost = NSHostingView(
            rootView: AnswerPlatterRootView(
                state: state,
                platterWidth: Metrics.answerWidth,
                maxBodyHeight: Metrics.answerMaxHeight - 96,
                padX: Metrics.padX,
                padTop: Metrics.padTop,
                padBottom: Metrics.padBottom
            ) { [weak self] measuredHeight in
                Task { @MainActor [weak self] in
                    self?.handleAnswerHeightChange(measuredHeight)
                }
            }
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

        bindState()
        updateAllFrames(animated: false)
    }

    public func show() {
        isShown = true
        updateScreenGeometry()
        applyOverlaySharingType(to: inkOverlayPanel)
        applyOverlaySharingType(to: answerPlatterPanel)
        applyOverlaySharingType(to: pinnedCardsPanel)

        inkOverlayPanel.orderFrontRegardless()
        syncAnswerPanelVisibility(animated: false)
        syncCardsPanelVisibility(animated: false)
    }

    public func hide() {
        isShown = false
        inkOverlayPanel.orderOut(nil)
        answerPlatterPanel.orderOut(nil)
        pinnedCardsPanel.orderOut(nil)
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

    // MARK: - Reactive State Binding

    private func bindState() {
        Publishers.MergeMany(
            state.$showAnswerPlatter.map { _ in () }.eraseToAnyPublisher(),
            state.$streamingAnswer.map { _ in () }.eraseToAnyPublisher(),
            state.$lastUserPrompt.map { _ in () }.eraseToAnyPublisher(),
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
                    self?.updateAllFrames(animated: false)
                }
            }
            .store(in: &cancellables)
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

    private func syncAnswerPanelVisibility(animated: Bool) {
        if shouldShowAnswerPlatter() {
            updateScreenGeometry()
            layoutAnswerPanel(animated: animated && answerPlatterPanel.isVisible)
            if !answerPlatterPanel.isVisible {
                applyOverlaySharingType(to: answerPlatterPanel)
                answerPlatterPanel.orderFrontRegardless()
            }
        } else if answerPlatterPanel.isVisible {
            answerPlatterPanel.orderOut(nil)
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

    private func handleAnswerHeightChange(_ height: CGFloat) {
        let clamped = min(max(height, Metrics.answerMinHeight), Metrics.answerMaxHeight)
        guard abs(clamped - measuredAnswerContentHeight) > 1.5 else { return }
        measuredAnswerContentHeight = clamped
        if shouldShowAnswerPlatter() {
            layoutAnswerPanel(animated: answerPlatterPanel.isVisible)
        }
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

    private func answerTopOffsetBelowMenuBar() -> CGFloat {
        if !state.isExpanded {
            return 104
        }
        if state.isTextComposing {
            let workingExtra: CGFloat = (state.phase == .working || state.phase == .thinking) ? 42 : 0
            return 146 + workingExtra
        }
        return 132
    }

    private func layoutAnswerPanel(animated: Bool) {
        let visible = activeScreen()?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1512, height: 940)
        let panelWidth = Metrics.answerWidth + Metrics.padX * 2
        let panelHeight = min(max(measuredAnswerContentHeight, Metrics.answerMinHeight), Metrics.answerMaxHeight)
            + Metrics.padTop + Metrics.padBottom

        let originX = round(visible.midX - panelWidth / 2.0)
        let topOffset = answerTopOffsetBelowMenuBar()
        let originY = round(visible.maxY - topOffset + Metrics.padTop - panelHeight)
        let targetFrame = NSRect(x: originX, y: max(visible.minY + 12, originY), width: panelWidth, height: panelHeight)

        applyFrame(targetFrame, to: answerPlatterPanel, animated: animated)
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

    private func applyFrame(_ targetFrame: NSRect, to panel: NSPanel, animated: Bool) {
        let current = panel.frame
        if abs(current.origin.x - targetFrame.origin.x) < 0.5 &&
            abs(current.origin.y - targetFrame.origin.y) < 0.5 &&
            abs(current.width - targetFrame.width) < 0.5 &&
            abs(current.height - targetFrame.height) < 0.5 {
            return
        }
        if animated && panel.isVisible {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(targetFrame, display: true)
            }
        } else {
            panel.setFrame(targetFrame, display: true)
        }
    }
}

// MARK: - 1. Full-Screen Click-Through Ink Overlay View

private struct InkOverlayCanvasView: View {
    @ObservedObject var state: AppState
    @ObservedObject var geometry: CanvasGeometryModel

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear

            ForEach(state.drawnShapes) { shape in
                DrawnShapeOverlayView(
                    shape: shape,
                    geometry: geometry,
                    canvasBounds: CGRect(origin: .zero, size: geometry.panelFrame.size)
                )
            }

            ForEach(state.highlights) { highlight in
                let localRect = geometry.localRect(fromCG: highlight.screenRect)
                HighlightCalloutView(
                    highlight: highlight,
                    localRect: localRect,
                    canvasBounds: CGRect(origin: .zero, size: geometry.panelFrame.size)
                )
            }

            ForEach(state.clickRipples) { ripple in
                let localPt = geometry.localPoint(fromCG: ripple.screenPoint)
                ClickRippleView()
                    .position(x: localPt.x, y: localPt.y)
            }
        }
        .frame(width: geometry.panelFrame.width, height: geometry.panelFrame.height)
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

private struct DrawnShapeOverlayView: View {
    let shape: DrawnShape
    @ObservedObject var geometry: CanvasGeometryModel
    let canvasBounds: CGRect

    @State private var appeared = false

    private var strokeColor: Color {
        shape.color.swiftUIColor
    }

    private var localBounds: CGRect {
        if let rect = shape.rect {
            return geometry.localRect(fromCG: rect)
        }
        if let c = shape.center, let r = shape.radius {
            let localCenter = geometry.localPoint(fromCG: c)
            return CGRect(x: localCenter.x - r, y: localCenter.y - r, width: r * 2, height: r * 2)
        }
        return .zero
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            shapeBody
                .opacity(appeared ? 1.0 : 0.0)
                .scaleEffect(appeared ? 1.0 : 0.96)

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
                .opacity(appeared ? 1.0 : 0.0)
            }
        }
        .frame(width: canvasBounds.width, height: canvasBounds.height, alignment: .topLeading)
        .onAppear {
            withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                appeared = true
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
                        .fill(strokeColor.opacity(shape.fillOpacity))
                }
                Circle()
                    .strokeBorder(strokeColor, lineWidth: shape.lineWidth)
                    .shadow(color: strokeColor.opacity(0.75), radius: 10)
                Circle()
                    .strokeBorder(Color.white.opacity(0.32), lineWidth: max(0.8, shape.lineWidth * 0.22))
                    .padding(shape.lineWidth * 0.45)
            }
            .frame(width: diameter, height: diameter)
            .position(x: center.x, y: center.y)

        case .rect:
            let localRect = localBounds
            let w = max(12, localRect.width)
            let h = max(12, localRect.height)
            ZStack {
                if shape.fillOpacity > 0.001 {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(strokeColor.opacity(shape.fillOpacity))
                }
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(strokeColor, lineWidth: shape.lineWidth)
                    .shadow(color: strokeColor.opacity(0.75), radius: 10)
            }
            .frame(width: w, height: h)
            .position(x: localRect.minX + w / 2.0, y: localRect.minY + h / 2.0)

        case .line:
            let start = geometry.localPoint(fromCG: shape.startPoint ?? localBounds.origin)
            let end = geometry.localPoint(fromCG: shape.endPoint ?? CGPoint(x: localBounds.maxX, y: localBounds.maxY))
            Path { path in
                path.move(to: start)
                path.addLine(to: end)
            }
            .stroke(
                strokeColor,
                style: StrokeStyle(lineWidth: shape.lineWidth, lineCap: .round, lineJoin: .round)
            )
            .shadow(color: strokeColor.opacity(0.75), radius: 8)

        case .arrow:
            let start = geometry.localPoint(fromCG: shape.startPoint ?? localBounds.origin)
            let end = geometry.localPoint(fromCG: shape.endPoint ?? CGPoint(x: localBounds.maxX, y: localBounds.maxY))
            ArrowVectorShape(start: start, end: end, headLength: max(16, shape.lineWidth * 4.0))
                .stroke(
                    strokeColor,
                    style: StrokeStyle(lineWidth: shape.lineWidth, lineCap: .round, lineJoin: .round)
                )
                .shadow(color: strokeColor.opacity(0.80), radius: 9)

        case .polyline:
            let localPoints = (shape.points ?? []).map { geometry.localPoint(fromCG: $0) }
            if localPoints.count >= 2 {
                let polylinePath = InkPathBuilder.polylinePath(
                    points: localPoints,
                    closed: shape.closed,
                    smooth: shape.smooth
                )
                ZStack {
                    if shape.closed && shape.fillOpacity > 0.001 {
                        polylinePath.fill(strokeColor.opacity(shape.fillOpacity))
                    }
                    polylinePath
                        .stroke(
                            strokeColor,
                            style: StrokeStyle(lineWidth: shape.lineWidth, lineCap: .round, lineJoin: .round)
                        )
                        .shadow(color: strokeColor.opacity(0.75), radius: 8)
                }
            }
        }
    }
}

/// Builds smooth (quadratic midpoint Bézier) or straight SwiftUI `Path`s for `DrawnShapeKind.polyline`.
public enum InkPathBuilder {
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
        path.move(to: p1)
        path.addLine(to: end)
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

// MARK: - 2. Interactive Answer Platter View

private struct AnswerPlatterRootView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var state: AppState
    let platterWidth: CGFloat
    let maxBodyHeight: CGFloat
    let padX: CGFloat
    let padTop: CGFloat
    let padBottom: CGFloat
    let onHeightMeasured: (CGFloat) -> Void

    @State private var copiedRecently = false
    @State private var isHoveringCopy = false
    @State private var isHoveringClose = false

    private func statusDotColor(palette: GlassPalette) -> Color {
        switch state.phase {
        case .working, .thinking:
            return palette.accentViolet
        case .responding:
            return palette.accentGreen
        case .listening:
            return palette.accentCyan
        default:
            return palette.accentBlue
        }
    }

    private var isStreamingPhase: Bool {
        state.phase == .working || state.phase == .thinking || state.phase == .responding
    }

    var body: some View {
        let palette = GlassPalette(colorScheme)
        let dotColor = statusDotColor(palette: palette)

        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: 8) {
                BrandMarkView(
                    phase: state.phase,
                    audioLevel: state.audioRMS,
                    size: 22,
                    showPhaseRing: false
                )

                Text("Copilot Skydive")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(palette.primaryText)

                if isStreamingPhase {
                    Text(state.phase == .responding ? "生成中" : "处理中")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(dotColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            Capsule()
                                .fill(dotColor.opacity(palette.isDark ? 0.16 : 0.13))
                        )
                }

                Spacer()

                // Copy button
                Button {
                    copyAnswerToPasteboard()
                } label: {
                    Image(systemName: copiedRecently ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(copiedRecently ? palette.accentGreen : palette.iconPrimary)
                        .frame(width: 26, height: 26)
                        .background(
                            Circle()
                                .fill(isHoveringCopy ? palette.controlHoverFill : palette.controlFill)
                        )
                        .overlay(Circle().strokeBorder(palette.controlBorder, lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    withAnimation(.easeOut(duration: 0.14)) {
                        isHoveringCopy = hovering
                    }
                }
                .help("复制回答内容")

                // Close button
                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        state.dismissAnswerPlatter()
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(palette.iconPrimary)
                        .frame(width: 26, height: 26)
                        .background(
                            Circle()
                                .fill(isHoveringClose ? palette.controlHoverFill : palette.controlFill)
                        )
                        .overlay(Circle().strokeBorder(palette.controlBorder, lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    withAnimation(.easeOut(duration: 0.14)) {
                        isHoveringClose = hovering
                    }
                }
                .help("关闭回答卡片")
            }
            .padding(.horizontal, 16)
            .padding(.top, 13)
            .padding(.bottom, 10)

            // User prompt echo
            if !state.lastUserPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "person.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.iconMuted)
                        .padding(.top, 2)

                    Text(state.lastUserPrompt)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(palette.rowSurfaceFill)
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(palette.controlBorder, lineWidth: 0.65)
                        )
                )
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }

            Divider()
                .overlay(palette.hairline)
                .padding(.horizontal, 14)

            // Scrollable Markdown / Attributed body
            ScrollView(.vertical, showsIndicators: true) {
                markdownText(state.streamingAnswer)
                    .font(.system(size: 13.5, weight: .regular))
                    .foregroundStyle(palette.primaryText)
                    .lineSpacing(4.5)
                    .multilineTextAlignment(.leading)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 13)
            }
            .frame(maxHeight: maxBodyHeight)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: platterWidth)
        .liquidGlassPlatter(cornerRadius: 22, tint: nil, interactive: true)
        .background(
            GeometryReader { geo in
                Color.clear
                    .preference(key: PlatterHeightPreferenceKey.self, value: geo.size.height)
            }
        )
        .onPreferenceChange(PlatterHeightPreferenceKey.self) { height in
            if height > 1 {
                onHeightMeasured(height)
            }
        }
        .padding(.leading, padX)
        .padding(.trailing, padX)
        .padding(.top, padTop)
        .padding(.bottom, padBottom)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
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

private struct PlatterHeightPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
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
