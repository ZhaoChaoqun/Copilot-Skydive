import AppKit
import Carbon
import SwiftUI

// MARK: - Pure Layout Calculator (CoreText / NSLayoutManager)

/// Exact computed geometry for the auto-growing multi-line composer input.
public struct GrowingComposerLayout: Equatable, Sendable {
    /// Total capsule/container width clamped to `minWidth...maxWidth` (`308...384pt` default).
    public let width: CGFloat
    /// Total capsule/container height (`singleLineHeight` on line 1, expanding smoothly up to `maxLines`).
    public let height: CGFloat
    /// Total wrapped/explicit line count (`>= 1`).
    public let lineCount: Int
    /// Visible lines rendered before vertical scrolling kicks in (`1...maxLines`).
    public let visibleLineCount: Int
    /// Uncapped natural text layout height inside the text container.
    public let contentHeight: CGFloat
    /// Single-line typographic height derived from `NSLayoutManager.defaultLineHeight(for:)`.
    public let lineHeight: CGFloat
    /// `true` once `lineCount > maxLines`, activating smooth internal vertical scrolling.
    public let isScrollable: Bool
    /// `true` when content spans more than one visual line (`lineCount > 1`).
    public let isMultiline: Bool

    public init(
        width: CGFloat,
        height: CGFloat,
        lineCount: Int,
        visibleLineCount: Int,
        contentHeight: CGFloat,
        lineHeight: CGFloat,
        isScrollable: Bool,
        isMultiline: Bool
    ) {
        self.width = width
        self.height = height
        self.lineCount = lineCount
        self.visibleLineCount = visibleLineCount
        self.contentHeight = contentHeight
        self.lineHeight = lineHeight
        self.isScrollable = isScrollable
        self.isMultiline = isMultiline
    }
}

/// Pure, testable layout measurement engine using AppKit `NSAttributedString` + `NSLayoutManager` +
/// `NSTextContainer` (CoreText glyph advances) so narrow Latin, wide Latin, CJK, emoji, wrapped text,
/// and explicit `Shift+Return` newlines all measure with pixel-accurate fidelity.
public enum GrowingComposerMetrics {
    public static let defaultMinWidth: CGFloat = 308
    public static let defaultMaxWidth: CGFloat = 384
    public static let defaultSingleLineHeight: CGFloat = 44
    public static let defaultMaxLines: Int = 4
    /// Horizontal chrome allowance outside the text column (leading padding + trailing button + spacing).
    public static let defaultChromeHorizontalInset: CGFloat = 68
    /// Breathing margin so the trailing insertion caret never triggers premature line wrapping.
    public static let defaultCaretBreathingMargin: CGFloat = 6

    public static func defaultFont() -> NSFont {
        NSFont.systemFont(ofSize: 13.5, weight: .regular)
    }

    /// Computes exact capsule width, height, line count, and scroll state from real glyph layout metrics.
    public static func computeLayout(
        text: String,
        font: NSFont = defaultFont(),
        minWidth: CGFloat = defaultMinWidth,
        maxWidth: CGFloat = defaultMaxWidth,
        singleLineHeight: CGFloat = defaultSingleLineHeight,
        maxLines: Int = defaultMaxLines,
        chromeHorizontalInset: CGFloat = defaultChromeHorizontalInset
    ) -> GrowingComposerLayout {
        let clampedMinWidth = max(40, minWidth)
        let clampedMaxWidth = max(clampedMinWidth, maxWidth)
        let clampedSingleLineHeight = max(24, singleLineHeight)
        let clampedMaxLines = max(1, maxLines)
        let clampedChrome = max(0, min(chromeHorizontalInset, max(0, clampedMinWidth - 24)))

        let layoutManager = NSLayoutManager()
        let lineHeight = max(12, ceil(layoutManager.defaultLineHeight(for: font)))

        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        if normalized.isEmpty {
            return GrowingComposerLayout(
                width: clampedMinWidth,
                height: clampedSingleLineHeight,
                lineCount: 1,
                visibleLineCount: 1,
                contentHeight: lineHeight,
                lineHeight: lineHeight,
                isScrollable: false,
                isMultiline: false
            )
        }

        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        let longestUnwrappedLineWidth: CGFloat
        if normalized.contains("\n") {
            longestUnwrappedLineWidth = normalized
                .split(separator: "\n", omittingEmptySubsequences: false)
                .reduce(CGFloat(0)) { currentMax, segment in
                    guard !segment.isEmpty else { return currentMax }
                    let measured = NSAttributedString(string: String(segment), attributes: attributes).size().width
                    return max(currentMax, measured)
                }
        } else {
            longestUnwrappedLineWidth = NSAttributedString(string: normalized, attributes: attributes).size().width
        }

        let neededWidth = ceil(longestUnwrappedLineWidth + defaultCaretBreathingMargin + clampedChrome)
        let resolvedWidth = min(clampedMaxWidth, max(clampedMinWidth, neededWidth))
        let textContainerWidth = max(24, resolvedWidth - clampedChrome)

        let textStorage = NSTextStorage(string: normalized, attributes: attributes)
        let textContainer = NSTextContainer(
            size: NSSize(width: textContainerWidth, height: CGFloat.greatestFiniteMagnitude)
        )
        textContainer.lineFragmentPadding = 0
        textContainer.lineBreakMode = .byWordWrapping
        textContainer.maximumNumberOfLines = 0

        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: textContainer)

        var lineCount = 0
        let glyphRange = layoutManager.glyphRange(for: textContainer)
        if glyphRange.length > 0 {
            layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { _, _, _, _, _ in
                lineCount += 1
            }
        }
        if layoutManager.extraLineFragmentRect.height > 0 {
            lineCount += 1
        }
        lineCount = max(1, lineCount)

        let usedHeight = ceil(layoutManager.usedRect(for: textContainer).height)
        let contentHeight = max(usedHeight, CGFloat(lineCount) * lineHeight)

        let visibleLines = min(lineCount, clampedMaxLines)
        let resolvedHeight: CGFloat
        if visibleLines <= 1 {
            resolvedHeight = clampedSingleLineHeight
        } else {
            resolvedHeight = ceil(clampedSingleLineHeight + CGFloat(visibleLines - 1) * lineHeight)
        }

        return GrowingComposerLayout(
            width: resolvedWidth,
            height: resolvedHeight,
            lineCount: lineCount,
            visibleLineCount: visibleLines,
            contentHeight: contentHeight,
            lineHeight: lineHeight,
            isScrollable: lineCount > clampedMaxLines,
            isMultiline: lineCount > 1
        )
    }
}

// MARK: - Pure Keyboard & IME Composition Policy

/// Deterministic key-handling decision for `GrowingComposerTextView`.
public enum GrowingComposerKeyAction: Equatable, Sendable {
    /// Forward key event directly to AppKit / active IME (`hasMarkedText == true`).
    case passThroughToIME
    /// Commit and submit the current draft (`Return` without modifiers while not composing IME).
    case submit
    /// Insert an explicit newline (`Shift+Return`, `Option+Return`, or `Control+Return`).
    case insertNewline
    /// Invoke escape handler (`Escape` while not composing IME), preserving draft unless caller clears it.
    case escape
    /// Normal editing keystroke handled by `NSTextView`.
    case passThrough
}

/// Pure, unit-testable keyboard & CJK/Japanese IME guard rules.
public enum GrowingComposerKeyPolicy {
    public static let returnKeyCode: UInt16 = UInt16(kVK_Return)
    public static let keypadEnterKeyCode: UInt16 = UInt16(kVK_ANSI_KeypadEnter)
    public static let escapeKeyCode: UInt16 = UInt16(kVK_Escape)

    /// Evaluates how a key event should be dispatched given current modifier flags and IME marked-text state.
    public static func decide(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        hasMarkedText: Bool
    ) -> GrowingComposerKeyAction {
        let relevantModifiers = modifiers.intersection([.shift, .option, .control, .command])

        if hasMarkedText {
            if keyCode == returnKeyCode || keyCode == keypadEnterKeyCode || keyCode == escapeKeyCode {
                return .passThroughToIME
            }
            return .passThrough
        }

        switch keyCode {
        case returnKeyCode, keypadEnterKeyCode:
            if relevantModifiers.contains(.shift) || relevantModifiers.contains(.option) || relevantModifiers.contains(.control) {
                return .insertNewline
            }
            if relevantModifiers.isEmpty {
                return .submit
            }
            return .passThrough

        case escapeKeyCode:
            if relevantModifiers.isEmpty {
                return .escape
            }
            return .passThrough

        default:
            return .passThrough
        }
    }
}

// MARK: - AppKit GrowingClipView & NSTextView Subclass

/// Custom `NSClipView` matching original Skydive's `LauncherTextEditor.GrowingClipView` ergonomics:
/// keeps short 1..maxLines drafts pinned cleanly without vertical rubber-banding, and unlocks smooth
/// vertical scrolling once content exceeds `maxLines`.
public final class GrowingComposerClipView: NSClipView {
    public var allowsVerticalScrolling: Bool = false

    public override var isFlipped: Bool { true }

    public override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var constrained = super.constrainBoundsRect(proposedBounds)
        if !allowsVerticalScrolling {
            constrained.origin.y = 0
        }
        return constrained
    }
}

/// AppKit `NSTextView` subclass providing IME-safe `Return` submission, `Shift+Return`/`Option+Return`
/// multiline newlines, draft-preserving `Escape`, and baseline-aligned native placeholder rendering.
public final class GrowingComposerTextView: NSTextView {
    public var placeholderText: String = "" {
        didSet {
            if placeholderText != oldValue {
                needsDisplay = true
            }
        }
    }

    public var placeholderColor: NSColor = NSColor.placeholderTextColor {
        didSet {
            if placeholderColor != oldValue {
                needsDisplay = true
            }
        }
    }

    public var keepFocusAfterSubmit: Bool = false
    public var onSubmitRequested: ((String) -> Void)?
    public var onEscapeRequested: (() -> Void)?
    public var onReleaseFocusRequested: (() -> Void)?
    internal var onMarkedTextChanged: (() -> Void)?
    internal var onUnmarkText: (() -> Void)?

    /// Guards against IMEs that clear `markedText` synchronously inside `interpretKeyEvents(_:)`
    /// and subsequently fire `doCommandBy(#selector(insertNewline:))` on the same `Return` keystroke.
    internal private(set) var isHandlingIMEMarkedKeyDown: Bool = false
    internal private(set) var pendingFocusOnWindowAttach: Bool = false

    public override var acceptsFirstResponder: Bool { true }

    internal func requestFocus() {
        guard let window else {
            pendingFocusOnWindowAttach = true
            return
        }
        pendingFocusOnWindowAttach = false
        if window.firstResponder !== self {
            if !window.makeFirstResponder(self) {
                DispatchQueue.main.async { [weak self] in
                    guard let self, let window = self.window else { return }
                    if window.firstResponder !== self {
                        window.makeFirstResponder(self)
                    }
                }
            }
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, pendingFocusOnWindowAttach else { return }
        requestFocus()
    }

    public override func keyDown(with event: NSEvent) {
        let hadMarkedTextBeforeKeyDown = hasMarkedText()
        let action = GrowingComposerKeyPolicy.decide(
            keyCode: event.keyCode,
            modifiers: event.modifierFlags,
            hasMarkedText: hadMarkedTextBeforeKeyDown
        )

        switch action {
        case .passThroughToIME:
            isHandlingIMEMarkedKeyDown = true
            defer {
                isHandlingIMEMarkedKeyDown = false
                needsDisplay = true
            }
            super.keyDown(with: event)

        case .submit:
            triggerSubmitIfNonEmpty()

        case .insertNewline:
            insertNewlineIgnoringFieldEditor(nil)

        case .escape:
            onEscapeRequested?()

        case .passThrough:
            super.keyDown(with: event)
            needsDisplay = true
        }
    }

    public override func cancelOperation(_ sender: Any?) {
        guard !hasMarkedText(), !isHandlingIMEMarkedKeyDown else {
            super.cancelOperation(sender)
            return
        }
        onEscapeRequested?()
    }

    public override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        needsDisplay = true
        onMarkedTextChanged?()
    }

    public override func unmarkText() {
        let hadMarkedText = hasMarkedText()
        super.unmarkText()
        needsDisplay = true
        if hadMarkedText {
            onUnmarkText?()
        }
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        guard string.isEmpty, !hasMarkedText(), !placeholderText.isEmpty else { return }
        let drawFont = font ?? GrowingComposerMetrics.defaultFont()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: drawFont,
            .foregroundColor: placeholderColor
        ]
        let origin = textContainerOrigin
        let padding = textContainer?.lineFragmentPadding ?? 0
        let drawPoint = NSPoint(x: origin.x + padding, y: origin.y)
        (placeholderText as NSString).draw(at: drawPoint, withAttributes: attributes)
    }

    /// Commits non-empty draft text, respecting `keepFocusAfterSubmit` for focus retention vs restoration.
    @discardableResult
    internal func triggerSubmitIfNonEmpty() -> Bool {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        onSubmitRequested?(trimmed)

        if keepFocusAfterSubmit {
            requestFocus()
        } else {
            pendingFocusOnWindowAttach = false
            if let window, window.firstResponder === self {
                window.makeFirstResponder(nil)
            }
            onReleaseFocusRequested?()
        }
        return true
    }
}

// MARK: - SwiftUI NSViewRepresentable Wrapper

/// Multi-line, IME-safe auto-growing composer text editor backed by AppKit `NSTextView` + `NSScrollView`
/// (`GrowingComposerClipView`). Grows horizontally from `minWidth` (`308pt`) to `maxWidth` (`384pt`) on
/// line 1 (`44pt`), then grows vertically up to `maxLines` (`4`) before switching to smooth internal scroll.
public struct GrowingComposerEditor: NSViewRepresentable {
    @Binding public var text: String
    public var placeholder: String
    public var font: NSFont
    public var minWidth: CGFloat
    public var maxWidth: CGFloat
    public var singleLineHeight: CGFloat
    public var maxLines: Int
    public var chromeHorizontalInset: CGFloat
    public var keepFocusAfterSubmit: Bool
    public var focusRequestToken: UInt64
    public var onSubmit: (String) -> Void
    public var onEscape: () -> Void
    public var onReleaseFocus: (() -> Void)?
    public var onLayoutChange: ((GrowingComposerLayout) -> Void)?

    public init(
        text: Binding<String>,
        placeholder: String = "Control computer",
        font: NSFont = GrowingComposerMetrics.defaultFont(),
        minWidth: CGFloat = GrowingComposerMetrics.defaultMinWidth,
        maxWidth: CGFloat = GrowingComposerMetrics.defaultMaxWidth,
        singleLineHeight: CGFloat = GrowingComposerMetrics.defaultSingleLineHeight,
        maxLines: Int = GrowingComposerMetrics.defaultMaxLines,
        chromeHorizontalInset: CGFloat = GrowingComposerMetrics.defaultChromeHorizontalInset,
        keepFocusAfterSubmit: Bool = false,
        focusRequestToken: UInt64 = 0,
        onSubmit: @escaping (String) -> Void,
        onEscape: @escaping () -> Void = {},
        onReleaseFocus: (() -> Void)? = nil,
        onLayoutChange: ((GrowingComposerLayout) -> Void)? = nil
    ) {
        self._text = text
        self.placeholder = placeholder
        self.font = font
        self.minWidth = minWidth
        self.maxWidth = maxWidth
        self.singleLineHeight = singleLineHeight
        self.maxLines = maxLines
        self.chromeHorizontalInset = chromeHorizontalInset
        self.keepFocusAfterSubmit = keepFocusAfterSubmit
        self.focusRequestToken = focusRequestToken
        self.onSubmit = onSubmit
        self.onEscape = onEscape
        self.onReleaseFocus = onReleaseFocus
        self.onLayoutChange = onLayoutChange
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        let clipView = GrowingComposerClipView()
        clipView.drawsBackground = false
        scrollView.contentView = clipView

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay

        let textView = GrowingComposerTextView(frame: NSRect(x: 0, y: 0, width: max(40, minWidth - chromeHorizontalInset), height: singleLineHeight))
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: singleLineHeight)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.font = font
        textView.string = text
        textView.placeholderText = placeholder
        textView.keepFocusAfterSubmit = keepFocusAfterSubmit

        if let textContainer = textView.textContainer {
            textContainer.widthTracksTextView = true
            textContainer.heightTracksTextView = false
            textContainer.lineFragmentPadding = 0
            textContainer.lineBreakMode = .byWordWrapping
            textContainer.containerSize = NSSize(
                width: max(40, minWidth - chromeHorizontalInset),
                height: CGFloat.greatestFiniteMagnitude
            )
        }

        scrollView.documentView = textView

        context.coordinator.scrollView = scrollView
        context.coordinator.clipView = clipView
        context.coordinator.textView = textView
        context.coordinator.lastSyncedBindingText = text
        context.coordinator.bindCallbacks(on: textView)
        context.coordinator.applyAppearance(colorScheme: context.environment.colorScheme, to: textView)
        context.coordinator.recomputeLayout(for: text, notifyParent: true, deferNotification: true)
        context.coordinator.applyPendingFocusIfNeeded(token: focusRequestToken)

        return scrollView
    }

    public func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }

        textView.font = font
        textView.placeholderText = placeholder
        textView.keepFocusAfterSubmit = keepFocusAfterSubmit
        context.coordinator.bindCallbacks(on: textView)
        context.coordinator.applyAppearance(colorScheme: context.environment.colorScheme, to: textView)
        context.coordinator.syncFromExternalBinding(text, textView: textView)
        context.coordinator.recomputeLayout(for: textView.string, notifyParent: true, deferNotification: true)
        context.coordinator.applyPendingFocusIfNeeded(token: focusRequestToken)
    }

    public func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: NSScrollView,
        context: Context
    ) -> CGSize? {
        _ = nsView
        return context.coordinator.preferredSize(for: proposal)
    }

    // MARK: - Coordinator

    @MainActor
    public final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: GrowingComposerEditor
        weak var scrollView: NSScrollView?
        weak var clipView: GrowingComposerClipView?
        weak var textView: GrowingComposerTextView?
        internal var lastHandledFocusToken: UInt64 = 0
        internal var lastSyncedBindingText: String
        private var lastReportedLayout: GrowingComposerLayout?
        private var isApplyingExternalTextUpdate: Bool = false

        init(parent: GrowingComposerEditor) {
            self.parent = parent
            self.lastHandledFocusToken = 0
            self.lastSyncedBindingText = parent.text
        }

        func bindCallbacks(on textView: GrowingComposerTextView) {
            textView.onSubmitRequested = { [weak self] submitted in
                self?.parent.onSubmit(submitted)
            }
            textView.onEscapeRequested = { [weak self] in
                self?.parent.onEscape()
            }
            textView.onReleaseFocusRequested = { [weak self] in
                self?.parent.onReleaseFocus?()
            }
            textView.onMarkedTextChanged = { [weak self, weak textView] in
                guard let self, let textView else { return }
                self.handleMarkedTextChanged(textView)
            }
            textView.onUnmarkText = { [weak self, weak textView] in
                guard let self, let textView else { return }
                self.handleUnmarkText(textView)
            }
        }

        internal func applyPendingFocusIfNeeded(token: UInt64) {
            guard token != lastHandledFocusToken else { return }
            lastHandledFocusToken = token
            guard token > 0, let textView else { return }
            textView.requestFocus()
        }

        internal func syncFromExternalBinding(_ externalText: String, textView: GrowingComposerTextView) {
            let isExternalBindingChange = (externalText != lastSyncedBindingText)
            if isExternalBindingChange {
                isApplyingExternalTextUpdate = true
                defer { isApplyingExternalTextUpdate = false }
                if textView.hasMarkedText() {
                    textView.inputContext?.discardMarkedText()
                    textView.unmarkText()
                }
                if textView.string != externalText {
                    let previousSelection = textView.selectedRange()
                    textView.string = externalText
                    let utf16Length = (externalText as NSString).length
                    let safeLocation = min(previousSelection.location, utf16Length)
                    textView.setSelectedRange(NSRange(location: safeLocation, length: 0))
                    textView.needsDisplay = true
                }
                lastSyncedBindingText = externalText
                return
            }

            // Do not disturb active IME composition when the external binding did not change.
            if !textView.hasMarkedText(), textView.string != externalText {
                isApplyingExternalTextUpdate = true
                defer { isApplyingExternalTextUpdate = false }
                let previousSelection = textView.selectedRange()
                textView.string = externalText
                let utf16Length = (externalText as NSString).length
                let safeLocation = min(previousSelection.location, utf16Length)
                textView.setSelectedRange(NSRange(location: safeLocation, length: 0))
                textView.needsDisplay = true
                lastSyncedBindingText = externalText
            }
        }

        internal func preferredSize(for proposal: ProposedViewSize) -> CGSize {
            let liveText = textView?.string ?? parent.text
            let baseLayout = GrowingComposerMetrics.computeLayout(
                text: liveText,
                font: parent.font,
                minWidth: parent.minWidth,
                maxWidth: parent.maxWidth,
                singleLineHeight: parent.singleLineHeight,
                maxLines: parent.maxLines,
                chromeHorizontalInset: parent.chromeHorizontalInset
            )
            let preferredTextWidth = max(40, baseLayout.width - parent.chromeHorizontalInset)

            if let proposedWidth = proposal.width, proposedWidth.isFinite, proposedWidth > 0 {
                let effectiveTextWidth = max(40, proposedWidth)
                if effectiveTextWidth + 0.5 < preferredTextWidth {
                    let constrainedLayout = GrowingComposerMetrics.computeLayout(
                        text: liveText,
                        font: parent.font,
                        minWidth: effectiveTextWidth,
                        maxWidth: effectiveTextWidth,
                        singleLineHeight: parent.singleLineHeight,
                        maxLines: parent.maxLines,
                        chromeHorizontalInset: 0
                    )
                    return CGSize(width: proposedWidth, height: constrainedLayout.height)
                }
                return CGSize(width: proposedWidth, height: baseLayout.height)
            }

            return CGSize(width: preferredTextWidth, height: baseLayout.height)
        }

        internal func handleMarkedTextChanged(_ textView: GrowingComposerTextView) {
            guard !isApplyingExternalTextUpdate else { return }
            recomputeLayout(for: textView.string, notifyParent: true)
            scrollView?.invalidateIntrinsicContentSize()
        }

        internal func handleUnmarkText(_ textView: GrowingComposerTextView) {
            guard !isApplyingExternalTextUpdate else { return }
            guard !textView.hasMarkedText() else { return }
            let committedText = textView.string
            if committedText != lastSyncedBindingText || parent.text != committedText {
                lastSyncedBindingText = committedText
                if parent.text != committedText {
                    parent.text = committedText
                }
            }
            recomputeLayout(for: committedText, notifyParent: true)
            scrollView?.invalidateIntrinsicContentSize()
        }

        func applyAppearance(colorScheme: ColorScheme, to textView: GrowingComposerTextView) {
            let isDark = (colorScheme == .dark)
            textView.textColor = isDark
                ? NSColor.white.withAlphaComponent(0.95)
                : NSColor(calibratedRed: 0.06, green: 0.08, blue: 0.13, alpha: 0.94)
            textView.insertionPointColor = isDark
                ? NSColor(calibratedRed: 0.30, green: 0.74, blue: 1.00, alpha: 1.0)
                : NSColor(calibratedRed: 0.04, green: 0.44, blue: 0.96, alpha: 1.0)
            textView.placeholderColor = isDark
                ? NSColor.white.withAlphaComponent(0.52)
                : NSColor(calibratedRed: 0.35, green: 0.37, blue: 0.42, alpha: 0.84)
        }

        func recomputeLayout(
            for currentText: String,
            notifyParent: Bool,
            deferNotification: Bool = false
        ) {
            let layout = GrowingComposerMetrics.computeLayout(
                text: currentText,
                font: parent.font,
                minWidth: parent.minWidth,
                maxWidth: parent.maxWidth,
                singleLineHeight: parent.singleLineHeight,
                maxLines: parent.maxLines,
                chromeHorizontalInset: parent.chromeHorizontalInset
            )

            if let textView {
                let verticalInset = max(4, floor((parent.singleLineHeight - layout.lineHeight) / 2.0))
                if abs(textView.textContainerInset.height - verticalInset) > 0.5 {
                    textView.textContainerInset = NSSize(width: 0, height: verticalInset)
                }
                textView.minSize = NSSize(width: 0, height: layout.height)
            }

            if let clipView {
                clipView.allowsVerticalScrolling = layout.isScrollable
                if !layout.isScrollable && clipView.bounds.origin.y != 0 {
                    clipView.scroll(to: .zero)
                    scrollView?.reflectScrolledClipView(clipView)
                }
            }

            if let scrollView, scrollView.hasVerticalScroller != layout.isScrollable {
                scrollView.hasVerticalScroller = layout.isScrollable
            }

            if notifyParent, layout != lastReportedLayout {
                lastReportedLayout = layout
                if deferNotification {
                    DispatchQueue.main.async { [weak self] in
                        self?.parent.onLayoutChange?(layout)
                    }
                } else {
                    parent.onLayoutChange?(layout)
                }
            }
        }

        public func textDidChange(_ notification: Notification) {
            guard !isApplyingExternalTextUpdate else { return }
            guard let textView = notification.object as? GrowingComposerTextView else { return }
            let updatedText = textView.string
            textView.needsDisplay = true

            if !textView.hasMarkedText() {
                lastSyncedBindingText = updatedText
                if parent.text != updatedText {
                    parent.text = updatedText
                }
            }
            recomputeLayout(for: updatedText, notifyParent: true)
            scrollView?.invalidateIntrinsicContentSize()
            textView.scrollRangeToVisible(textView.selectedRange())
        }

        public func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard let composerView = textView as? GrowingComposerTextView else { return false }

            // Belt-and-suspenders IME guard if an input method dispatches selector commands directly.
            if composerView.hasMarkedText() || composerView.isHandlingIMEMarkedKeyDown {
                return false
            }

            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                let modifiers = (NSApp.currentEvent?.modifierFlags ?? [])
                    .intersection([.shift, .option, .control, .command])
                if modifiers.contains(.shift) || modifiers.contains(.option) || modifiers.contains(.control) {
                    composerView.insertNewlineIgnoringFieldEditor(nil)
                    return true
                }
                composerView.triggerSubmitIfNonEmpty()
                return true
            }

            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onEscape()
                return true
            }

            return false
        }
    }
}
