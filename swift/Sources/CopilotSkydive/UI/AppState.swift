import AppKit
import Combine
import CoreGraphics
import Foundation
import SwiftUI

public enum AppLifecycle {
    /// Regular activation policy so Copilot Skydive appears in the macOS Dock (matching native ChatGPT Skydive),
    /// while non-activating floating panels + `ExternalAppTracker` keep focus on the user's active external app.
    public static let activationPolicy: NSApplication.ActivationPolicy = .regular

    @MainActor
    public static func handleDockReopen(state: AppState, composerPanel: ComposerPanelController) {
        if !composerPanel.isPanelVisible {
            composerPanel.show()
        } else if !state.isExpanded {
            state.isExpanded = true
            composerPanel.show()
        } else {
            composerPanel.show()
        }
    }
}

public enum AgentPhase: String, Sendable {
    case idle
    case listening
    case composing
    case thinking
    case working
    case responding
    case muted
}

public struct ConversationNote: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let userPrompt: String
    public let assistantReply: String

    public init(id: UUID = UUID(), timestamp: Date = Date(), userPrompt: String, assistantReply: String) {
        self.id = id
        self.timestamp = timestamp
        self.userPrompt = userPrompt
        self.assistantReply = assistantReply
    }
}

/// Central observable UI & session state shared by all native panels in a single process.
@MainActor
public final class AppState: ObservableObject {
    @Published public var phase: AgentPhase = .idle
    @Published public var isExpanded: Bool = true
    @Published public var isTextComposing: Bool = false
    @Published public var isVoiceActive: Bool = false
    @Published public var isVoiceDormant: Bool = false
    @Published public var isMuted: Bool = false
    @Published public var isDemoMode: Bool = false

    @Published public var voiceHotkeyLabel: String = EnvConfig.shared.voiceHotkeyDisplayLabel
    public var statusText: String = "就绪 · \(EnvConfig.shared.voiceHotkeyDisplayLabel) 唤醒"
    public var backendLabel: String = "Voice Live"
    @Published public var composerText: String = ""
    public var liveTranscript: String = ""
    @Published public var streamingAnswer: String = ""
    @Published public var isStreamingAnswer: Bool = false
    /// True when the current `streamingAnswer` came from natural-language prose narration
    /// (as opposed to visual-only `ink text1` / `label` mirroring for evals & notes).
    @Published public var streamingAnswerIsProse: Bool = false
    /// Monotonic revision bumped whenever a new prose narration chunk arrives so identical
    /// strings in subsequent steps still re-trigger display while already-dismissed text never replays.
    @Published public var streamingAnswerRevision: UInt64 = 0
    /// True when the bottom narration capsule sits over a dark backdrop (`luma < 0.35`) and should
    /// render a pure white `#FFFFFF` pill with black text & black inner dot; `false` renders a pure
    /// black `#000000` pill with white text & white inner dot (matching `ink text1` contrast 1:1).
    @Published public var narrationUsesLightPill: Bool = false
    /// True when the current turn emitted a formal visual answer (`ink text1` or `platter` + `label`).
    @Published public var currentTurnHasFormalVisualAnswer: Bool = false
    /// Monotonic active-interrupt trigger for the bottom narration capsule (67ms wipe exit).
    @Published public var narrationInterruptEvent: (nonce: UInt64, reason: NarrationInterruptReason)? = nil
    @Published public var lastError: String? = nil

    private var narrationInterruptCounter: UInt64 = 0

    public func publishProseNarration(
        _ text: String,
        isStreaming: Bool,
        usesLightPill: Bool? = nil
    ) {
        if let usesLightPill {
            narrationUsesLightPill = usesLightPill
        }
        streamingAnswerIsProse = true
        streamingAnswer = text
        isStreamingAnswer = isStreaming
        streamingAnswerRevision &+= 1
    }

    public func requestNarrationInterrupt(_ reason: NarrationInterruptReason) {
        narrationInterruptCounter &+= 1
        narrationInterruptEvent = (nonce: narrationInterruptCounter, reason: reason)
    }

    /// Live visible screen rect of the floating Composer HUD in CoreGraphics top-left display
    /// coordinates (transparent shadow padding stripped; `nil` when hidden). Kept non-`@Published`
    /// so dragging/animating the HUD never triggers redundant SwiftUI invalidations.
    public var composerScreenRectCG: CGRect? = nil

    /// Dedicated lightweight audio meter observable (observed only by the orb & composing audio dots)
    /// so 60Hz mic level updates never fire top-level `AppState.objectWillChange`.
    public let audioMeter = AudioMeterModel()

    /// Dedicated lightweight leaf observable for immediate `<200ms` live transcript & turn
    /// acknowledgement telemetry/state, kept internal while the under-blossom UI renders the
    /// minimalist `BlossomStatusPillModel`.
    public let transcriptFeedback = TranscriptHUDModel()

    /// Dedicated lightweight leaf observable for the minimalist status + always-visible Stop pill
    /// anchored beneath the 6-petal Blossom (`Listening` / `Muted` / concise real task phrase).
    public let blossomStatus = BlossomStatusPillModel()

    /// Dedicated lightweight leaf observable for 30Hz live face-tracking screen-point offsets
    /// (`anchorID -> CGSize`), isolating 30fps SwiftUI `.offset` updates from top-level `AppState`.
    public let faceTrackingModel = FaceTrackingOffsetModel()

    /// Live 30Hz face-tracking offsets (`anchorID -> screen-point CGSize`) backed by the leaf
    /// `faceTrackingModel` observable so 30fps updates emit zero top-level `AppState.objectWillChange`.
    public var faceTrackingOffsets: [String: CGSize] {
        get { faceTrackingModel.offsets }
        set { _ = faceTrackingModel.setOffsets(newValue) }
    }

    /// Backward-compatible accessors forwarding to `audioMeter` without invalidating top-level `AppState`.
    public var audioRMS: Float {
        get { audioMeter.audioRMS }
        set { audioMeter.setRMS(newValue) }
    }

    public var audioPeak: Float {
        get { audioMeter.audioPeak }
        set { audioMeter.setPeak(newValue) }
    }

    // Desktop Canvas overlays & window-attachment lifecycle (`windowAtAttachment`)
    @Published public var highlights: [ScreenHighlight] = []
    @Published public var clickRipples: [ClickRipple] = []
    @Published public var drawnShapes: [DrawnShape] = [] {
        didSet { overlayChanged(.ink) }
    }
    @Published public var floatingLabels: [FloatingLabel] = [] {
        didSet { overlayChanged(.ink) }
    }
    @Published public var glassPlatters: [GlassPlatter] = [] {
        didSet { overlayChanged(.platters) }
    }
    @Published public var floatingCanvases: [FloatingCanvasWindow] = [] {
        didSet { overlayChanged(.canvases) }
    }
    public var inkBackgroundOn: Bool = false
    public var inkBackgroundColor: DrawnShapeColor? = nil
    /// Target floating canvas ID when `ink bg on [COLOR]` was invoked while a canvas is active (`nil` = desktop overlay);
    /// tracks per-label `ink text1` pill state (never renders a fullscreen or full-canvas blackout backdrop).
    public var inkBackgroundCanvasID: String? = nil
    /// PID of the currently active external macOS application (drives `windowAtAttachment` auto-hide/restore).
    @Published public var activeExternalAppPID: pid_t? = nil {
        didSet {
            if oldValue != activeExternalAppPID { overlayChanged(.activeApp) }
        }
    }

    // @Published emits before assignment. Window registration must see committed values
    // synchronously, but never a projector's temporary clear-before-refill state.
    enum OverlayChange { case ink, platters, canvases, activeApp }
    let overlayDidChange = PassthroughSubject<Set<OverlayChange>, Never>()
    private var deferredOverlayChanges: Set<OverlayChange>?

    private func overlayChanged(_ change: OverlayChange) {
        if deferredOverlayChanges != nil {
            deferredOverlayChanges?.insert(change)
        } else {
            overlayDidChange.send([change])
        }
    }

    func withOverlayUpdates(_ update: () -> Void) {
        guard deferredOverlayChanges == nil else { return update() }
        deferredOverlayChanges = []
        update()
        let changes = deferredOverlayChanges ?? []
        deferredOverlayChanges = nil
        if !changes.isEmpty { overlayDidChange.send(changes) }
    }

    private var shapeExpiryTasks: [UUID: Task<Void, Never>] = [:]
    private var shapeStaggerScheduler = ShapeStaggerScheduler()
    private var autoLabelSeq: Int = 0
    private var autoPlatterSeq: Int = 0
    private var autoCanvasSeq: Int = 0

    // Multi-display preferences & active capture display state
    public static let followsDisplaysDefaultsKey = "skydive.followsDisplays"
    public static let singleDisplayDefaultsKey = "skydive.singleDisplay"
    public static let selectedDisplayIDDefaultsKey = "skydive.selectedDisplayID"
    public static let keepFocusAfterSubmitDefaultsKey = "skydive.keepFocusAfterSubmit"
    public static let voiceInteractionModeDefaultsKey = "skydive.voiceInteractionMode"

    private let userDefaults: UserDefaults

    @Published public var followsDisplays: Bool {
        didSet {
            userDefaults.set(followsDisplays, forKey: Self.followsDisplaysDefaultsKey)
        }
    }
    @Published public var singleDisplayMode: Bool {
        didSet {
            userDefaults.set(singleDisplayMode, forKey: Self.singleDisplayDefaultsKey)
        }
    }
    @Published public var selectedDisplayID: CGDirectDisplayID? {
        didSet {
            if let id = selectedDisplayID, id != 0 {
                userDefaults.set(NSNumber(value: id), forKey: Self.selectedDisplayIDDefaultsKey)
            } else {
                userDefaults.removeObject(forKey: Self.selectedDisplayIDDefaultsKey)
            }
        }
    }
    @Published public var isPeekingDisplay: Bool = false
    @Published public var activeCapturedDisplayID: CGDirectDisplayID = 0

    /// Composer preference: when `false` (default), submitting text releases focus cleanly back to the
    /// previously active external macOS app; when `true`, the multi-line composer stays focused.
    @Published public var keepFocusAfterSubmit: Bool {
        didSet {
            userDefaults.set(keepFocusAfterSubmit, forKey: Self.keepFocusAfterSubmitDefaultsKey)
        }
    }

    /// Tactile voice lifecycle cue audio preference (`语音提示音`), synced with `VoiceCueSoundPlayer`.
    @Published public var voiceCueSoundsEnabled: Bool {
        didSet {
            userDefaults.set(voiceCueSoundsEnabled, forKey: VoiceCueSoundPlayer.userDefaultsKey)
            if let callback = onVoiceCueSoundsEnabledChanged {
                callback(voiceCueSoundsEnabled)
            } else if userDefaults === UserDefaults.standard {
                VoiceCueSoundPlayer.shared.setEnabled(voiceCueSoundsEnabled)
            }
        }
    }

    /// Voice interaction mode (`个人模式 / 会议助手 / 按键说话`), observed by MenuBarController and DesktopSession.
    @Published public var voiceInteractionMode: VoiceInteractionMode {
        didSet {
            if oldValue != voiceInteractionMode {
                onVoiceInteractionModeChanged?(voiceInteractionMode)
            }
        }
    }

    // Independent Agent Cursor overlay
    @Published public var agentCursorVisible: Bool = false
    @Published public var agentCursorTarget: CGPoint = CGPoint(x: 640, y: 400)
    @Published public var agentCursorAngleDegrees: Double = 0.0
    @Published public var agentCursorClickPulse: UInt64 = 0
    /// Pre-takeover user hardware cursor coordinate (CoreGraphics global coordinates), captured before
    /// the first agent pointer command of a turn. Kept non-`@Published` to avoid SwiftUI fanout.
    public var savedUserCursorPoint: CGPoint? = nil
    /// Flag set immediately before setting `agentCursorVisible = false` when dismissal was triggered
    /// by physical user takeover so hardware cursor restores at the user's current physical position
    /// without warping back to `savedUserCursorPoint`. Kept non-`@Published`.
    public var agentCursorDismissPhysicalTakeover: Bool = false
    @Published public var cursorSpeedPreset: CursorSpeedPreset = CursorSpeedPreset.loadSaved()
    @Published public var clickEffectStyle: ClickEffectStyle = ClickEffectStyle.loadSaved()

    // Notes, Long-Term Memory & Permissions
    @Published public var notes: [ConversationNote] = []
    @Published public var memoryEntries: [String] = []
    @Published public var preferenceEntries: [String] = []
    @Published public var permissions: PermissionStatus = Permissions.current()

    // Action callbacks wired by AppController
    public var onToggleVoice: (() -> Void)?
    public var onToggleMute: (() -> Void)?
    public var onInterrupt: (() -> Void)?
    public var onStopAll: (() -> Void)?
    public var onSubmitText: ((String) -> Void)?
    public var onSubmittedInk: ((SubmittedInkSnapshot) -> Void)?
    public var onVoiceCueSoundsEnabledChanged: ((Bool) -> Void)?
    public var onVoiceInteractionModeChanged: ((VoiceInteractionMode) -> Void)?
    public var onPushToTalkStateChanged: ((Bool) -> Void)?
    public var onClearSpeakerProfiles: (() -> Void)?
    public var onFocusText: (() -> Void)?
    public var onReleaseFocus: (() -> Void)?
    public var isComposerHoldingKeyboardFocus: (() -> Bool)?
    public var onDismissOverlay: (() -> Void)?
    public var onClearDesktopAnnotations: (() -> Void)?
    public var onDoubleEscape: (() -> Void)?
    /// Synchronous thread-safe key interceptor active ONLY while a Confirm Review HUD is awaiting
    /// resolution (`Esc` cancel, `Tab` Soft Review continue, `⌘↩` Hard Approval approve).
    public let reviewKeyInterceptor = ConfirmReviewKeyInterceptorBox()
    public var onFloatingLabelDismissed: ((String) -> Void)?
    public var onFloatingLabelDismissedOnDisplay: ((String, CGDirectDisplayID) -> Void)?
    public var onShapeGroupDismissed: ((Set<String>) -> Void)?
    public var onShapeGroupDismissedOnDisplay: ((Set<String>, CGDirectDisplayID) -> Void)?
    public var onGlassPlatterDismissed: ((String) -> Void)?
    public var onGlassPlatterDismissedOnDisplay: ((String, CGDirectDisplayID) -> Void)?
    public var onGlassPlatterMoved: ((_ platterID: String, _ newScreenRect: CGRect, _ movedLabels: [(id: String, x: Double, y: Double)]) -> Void)?
    public var onGlassPlatterMovedOnDisplay: ((_ platterID: String, _ displayID: CGDirectDisplayID, _ newScreenRect: CGRect, _ movedLabels: [(id: String, x: Double, y: Double)]) -> Void)?
    public var onFloatingCanvasCleared: ((String) -> Void)?
    public var onFloatingCanvasClosed: ((String) -> Void)?
    public var onFloatingCanvasMoved: ((_ canvasID: String, _ newScreenRect: CGRect) -> Void)?
    public var onMemoryStoreMutated: ((_ notices: [String]) -> Void)?
    public var onMemoryCleared: (() -> Void)?
    public var onOpenNotes: (() -> Void)?
    public var onOpenPermissions: (() -> Void)?
    public var onResetOnboarding: (() -> Void)?
    public var onResetOnboardingAndTCC: (() -> Void)?
    public var onAccessibilityPermissionGranted: (() -> Void)?
    public var onQuit: (() -> Void)?

    public init(
        cursorSpeedPreset: CursorSpeedPreset? = nil,
        clickEffectStyle: ClickEffectStyle? = nil,
        userDefaults: UserDefaults = .standard
    ) {
        self.userDefaults = userDefaults
        let savedFollows = userDefaults.object(forKey: Self.followsDisplaysDefaultsKey) as? Bool ?? true
        let savedSingle = userDefaults.object(forKey: Self.singleDisplayDefaultsKey) as? Bool ?? false
        let savedKeepFocus = userDefaults.object(forKey: Self.keepFocusAfterSubmitDefaultsKey) as? Bool ?? false
        let savedVoiceCues = VoiceCueSoundPlayer.resolveInitialEnabled(userDefaults: userDefaults)
        let savedVoiceMode: VoiceInteractionMode = {
            if let raw = userDefaults.string(forKey: Self.voiceInteractionModeDefaultsKey),
               !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return VoiceInteractionMode.parse(raw)
            }
            return EnvConfig.shared.voiceInteractionMode
        }()
        let savedSelectedID: CGDirectDisplayID? = {
            guard let num = userDefaults.object(forKey: Self.selectedDisplayIDDefaultsKey) as? NSNumber else {
                return nil
            }
            let raw = num.uint32Value
            return raw != 0 ? CGDirectDisplayID(raw) : nil
        }()
        self._followsDisplays = Published(initialValue: savedFollows)
        self._singleDisplayMode = Published(initialValue: savedSingle)
        self._selectedDisplayID = Published(initialValue: savedSelectedID)
        self._keepFocusAfterSubmit = Published(initialValue: savedKeepFocus)
        self._voiceCueSoundsEnabled = Published(initialValue: savedVoiceCues)
        self._voiceInteractionMode = Published(initialValue: savedVoiceMode)
        self._clickEffectStyle = Published(initialValue: clickEffectStyle ?? ClickEffectStyle.loadSaved(defaults: userDefaults))
        if let cursorSpeedPreset {
            self.cursorSpeedPreset = cursorSpeedPreset
        }
    }

    public func setVoiceInteractionMode(_ mode: VoiceInteractionMode, persist: Bool = true) {
        voiceInteractionMode = mode
        if persist {
            userDefaults.set(mode.rawValue, forKey: Self.voiceInteractionModeDefaultsKey)
        }
    }

    public func setCursorSpeedPreset(_ preset: CursorSpeedPreset, persist: Bool = true) {
        cursorSpeedPreset = preset
        if persist {
            preset.save()
        }
    }

    public func setClickEffectStyle(_ style: ClickEffectStyle, persist: Bool = true) {
        clickEffectStyle = style
        if persist {
            style.save(defaults: userDefaults)
        }
    }

    public func refreshPermissions() {
        permissions = Permissions.current()
    }

    public func addHighlight(screenRect: CGRect, caption: String) {
        let hl = ScreenHighlight(screenRect: screenRect, caption: caption)
        if highlights.count >= 6 {
            highlights.removeFirst()
        }
        highlights.append(hl)
    }

    public func clearHighlights() {
        highlights.removeAll()
    }

    public static let maxConcurrentClickRipples = 4

    public func triggerClickRipple(
        at point: CGPoint,
        targetWindowRect: CGRect? = nil,
        isDarkBackdrop: Bool = false,
        style overrideStyle: ClickEffectStyle? = nil
    ) {
        agentCursorClickPulse &+= 1
        let effectiveStyle = overrideStyle ?? clickEffectStyle
        guard effectiveStyle != .off else { return }

        let duration = effectiveStyle.defaultDuration
        let ripple = ClickRipple(
            screenPoint: point,
            targetWindowRect: targetWindowRect,
            isDarkBackdrop: isDarkBackdrop,
            style: effectiveStyle,
            duration: duration
        )
        var updated = clickRipples
        if updated.count >= Self.maxConcurrentClickRipples {
            updated.removeFirst(updated.count - Self.maxConcurrentClickRipples + 1)
        }
        updated.append(ripple)
        clickRipples = updated
        let rippleID = ripple.id
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.08) { [weak self] in
            guard let self, self.clickRipples.contains(where: { $0.id == rippleID }) else { return }
            self.clickRipples.removeAll { $0.id == rippleID }
        }
    }

    public static let maxDrawnShapes = 512

    /// Pure visibility predicate for `windowAtAttachment`: overlays bound to `attachedAppPID`
    /// stay visible only while that external app is active (unbound overlays remain visible everywhere).
    public nonisolated static func isAttachmentVisible(
        attachedAppPID: pid_t?,
        activeExternalAppPID: pid_t?
    ) -> Bool {
        guard let attached = attachedAppPID, attached > 0 else { return true }
        guard let active = activeExternalAppPID, active > 0 else { return true }
        return attached == active
    }

    public nonisolated static func isDisplayVisible(
        itemDisplayID: CGDirectDisplayID?,
        activeDisplayID: CGDirectDisplayID
    ) -> Bool {
        guard let active = normalizedDisplayID(activeDisplayID),
              let item = normalizedDisplayID(itemDisplayID) else {
            return true
        }
        return item == active
    }

    public var visibleDesktopShapes: [DrawnShape] {
        visibleDesktopShapes(forDisplay: activeCapturedDisplayID)
    }

    public var visibleDesktopLabels: [FloatingLabel] {
        visibleDesktopLabels(forDisplay: activeCapturedDisplayID)
    }

    public var visibleDesktopPlatters: [GlassPlatter] {
        visibleDesktopPlatters(forDisplay: activeCapturedDisplayID)
    }

    public func visibleDesktopShapes(forDisplay displayID: CGDirectDisplayID) -> [DrawnShape] {
        drawnShapes.filter {
            $0.canvasID == nil
                && Self.isDisplayVisible(itemDisplayID: $0.displayID, activeDisplayID: displayID)
                && Self.isAttachmentVisible(attachedAppPID: $0.attachedAppPID, activeExternalAppPID: activeExternalAppPID)
        }
    }

    public func visibleDesktopLabels(forDisplay displayID: CGDirectDisplayID) -> [FloatingLabel] {
        floatingLabels.filter {
            $0.canvasID == nil
                && Self.isDisplayVisible(itemDisplayID: $0.displayID, activeDisplayID: displayID)
                && Self.isAttachmentVisible(attachedAppPID: $0.attachedAppPID, activeExternalAppPID: activeExternalAppPID)
        }
    }

    public func visibleDesktopPlatters(forDisplay displayID: CGDirectDisplayID) -> [GlassPlatter] {
        glassPlatters.filter {
            $0.canvasID == nil
                && Self.isDisplayVisible(itemDisplayID: $0.displayID, activeDisplayID: displayID)
                && Self.isAttachmentVisible(attachedAppPID: $0.attachedAppPID, activeExternalAppPID: activeExternalAppPID)
        }
    }

    public var hasDesktopAnnotations: Bool {
        !highlights.isEmpty
            || drawnShapes.contains { $0.canvasID == nil }
            || floatingLabels.contains { $0.canvasID == nil }
            || glassPlatters.contains { $0.canvasID == nil }
    }

    public func shapes(forCanvas canvasID: String) -> [DrawnShape] {
        let key = canvasID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return drawnShapes.filter { $0.canvasID?.lowercased() == key }
    }

    public func labels(forCanvas canvasID: String) -> [FloatingLabel] {
        let key = canvasID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return floatingLabels.filter { $0.canvasID?.lowercased() == key }
    }

    public func platters(forCanvas canvasID: String) -> [GlassPlatter] {
        let key = canvasID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return glassPlatters.filter { $0.canvasID?.lowercased() == key }
    }

    public func shapes(forDisplay displayID: CGDirectDisplayID) -> [DrawnShape] {
        let target = normalizedDisplayID(displayID)
        return drawnShapes.filter { $0.canvasID == nil && normalizedDisplayID($0.displayID) == target }
    }

    public func labels(forDisplay displayID: CGDirectDisplayID) -> [FloatingLabel] {
        let target = normalizedDisplayID(displayID)
        return floatingLabels.filter { $0.canvasID == nil && normalizedDisplayID($0.displayID) == target }
    }

    public func platters(forDisplay displayID: CGDirectDisplayID) -> [GlassPlatter] {
        let target = normalizedDisplayID(displayID)
        return glassPlatters.filter { $0.canvasID == nil && normalizedDisplayID($0.displayID) == target }
    }

    private enum OverlayCapacityBucket: Hashable {
        case desktop(CGDirectDisplayID?)
        case canvas(String)
    }

    private nonisolated static func capacityBucket(
        canvasID: String?,
        displayID: CGDirectDisplayID?
    ) -> OverlayCapacityBucket {
        if let cid = canvasID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !cid.isEmpty {
            return .canvas(cid)
        }
        return .desktop(normalizedDisplayID(displayID))
    }

    /// Deduplicates `desired` by semantic key (keeping each key's latest occurrence in canonical z-order)
    /// and caps capacity independently per display / canvas bucket so an inactive display never starves
    /// or evicts items on the active display.
    private nonisolated static func deduplicatedAndCappedPerBucket<Item, Key: Hashable>(
        _ desired: [Item],
        maxPerBucket: Int,
        key: (Item) -> Key,
        bucket: (Item) -> OverlayCapacityBucket
    ) -> [Item] {
        var seenKeys = Set<Key>()
        seenKeys.reserveCapacity(desired.count)
        var countByBucket: [OverlayCapacityBucket: Int] = [:]
        var keptReversed: [Item] = []
        keptReversed.reserveCapacity(desired.count)
        for item in desired.reversed() {
            guard seenKeys.insert(key(item)).inserted else { continue }
            let b = bucket(item)
            let count = countByBucket[b, default: 0]
            guard count < maxPerBucket else { continue }
            countByBucket[b] = count + 1
            keptReversed.append(item)
        }
        return Array(keptReversed.reversed())
    }

    public func addShape(_ shape: DrawnShape) {
        // In-place update when an explicit `shapeID` already exists on the same canvas and display.
        if let sid = shape.shapeID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !sid.isEmpty,
           let existingIdx = drawnShapes.firstIndex(where: { $0.semanticKey == shape.semanticKey }) {
            let existing = drawnShapes[existingIdx]
            let merged = shape.group == nil && existing.group != nil
                ? shape.updatingInPlace(from: existing)
                : shape
            if existing.hasSameVisualContent(as: merged) {
                return
            }
            let updated = shape.updatingInPlace(from: existing)
            drawnShapes[existingIdx] = updated
            if existing.durationSeconds != updated.durationSeconds {
                shapeExpiryTasks[existing.id]?.cancel()
                shapeExpiryTasks.removeValue(forKey: existing.id)
                scheduleShapeExpiryIfNeeded(for: updated)
            }
            return
        }

        if drawnShapes.count >= Self.maxDrawnShapes {
            let removed = drawnShapes.removeFirst()
            shapeExpiryTasks[removed.id]?.cancel()
            shapeExpiryTasks.removeValue(forKey: removed.id)
        }
        let effectiveDelay = shape.animationDelay > 0
            ? shape.animationDelay
            : shapeStaggerScheduler.nextDelay(now: ProcessInfo.processInfo.systemUptime)
        let staged = shape.withAnimationDelay(effectiveDelay)
        drawnShapes.append(staged)
        scheduleShapeExpiryIfNeeded(for: staged)
    }

    private func scheduleShapeExpiryIfNeeded(for shape: DrawnShape) {
        guard let duration = shape.durationSeconds, duration > 0 else { return }
        let shapeUUID = shape.id
        let ns = UInt64(duration * 1_000_000_000)
        shapeExpiryTasks[shapeUUID] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: ns)
            guard !Task.isCancelled else { return }
            self?.removeShape(id: shapeUUID)
        }
    }

    /// Incrementally reconciles `drawnShapes` against `desired` keyed by `DrawnShapeSemanticKey`
    /// (`shapeID` + `canvasID` + `displayID`). Unchanged shapes retain their exact `UUID`,
    /// `animationDelay`, and `createdAt` so SwiftUI never tears down views or replays entrance
    /// animations; same-ID edits reuse `UUID` while adopting `desired`'s canonical z-order;
    /// capacity capping is deterministic and strictly idempotent.
    public func reconcileShapes(_ desired: [DrawnShape]) {
        let effectiveSlice = Self.deduplicatedAndCappedPerBucket(
            desired,
            maxPerBucket: Self.maxDrawnShapes,
            key: \.semanticKey,
            bucket: { Self.capacityBucket(canvasID: $0.canvasID, displayID: $0.displayID) }
        )

        var existingByKey: [DrawnShapeSemanticKey: DrawnShape] = [:]
        existingByKey.reserveCapacity(drawnShapes.count)
        for existing in drawnShapes {
            existingByKey[existing.semanticKey] = existing
        }

        let now = ProcessInfo.processInfo.systemUptime
        var nextShapes: [DrawnShape] = []
        nextShapes.reserveCapacity(effectiveSlice.count)
        var rescheduleExpiry: [DrawnShape] = []

        for rawCandidate in effectiveSlice {
            if let existing = existingByKey[rawCandidate.semanticKey] {
                let candidateWithGroup: DrawnShape = (rawCandidate.group == nil && existing.group != nil)
                    ? rawCandidate.updatingInPlace(from: existing)
                    : rawCandidate
                if existing.hasSameVisualContent(as: candidateWithGroup) {
                    nextShapes.append(existing)
                } else {
                    let updated = rawCandidate.updatingInPlace(from: existing)
                    nextShapes.append(updated)
                    if existing.durationSeconds != updated.durationSeconds {
                        rescheduleExpiry.append(updated)
                    }
                }
            } else {
                let effectiveDelay = rawCandidate.animationDelay > 0
                    ? rawCandidate.animationDelay
                    : shapeStaggerScheduler.nextDelay(now: now)
                let staged = rawCandidate.withAnimationDelay(effectiveDelay)
                nextShapes.append(staged)
                if let duration = staged.durationSeconds, duration > 0 {
                    rescheduleExpiry.append(staged)
                }
            }
        }

        let survivingIDs = Set(nextShapes.map(\.id))
        for existing in drawnShapes where !survivingIDs.contains(existing.id) {
            shapeExpiryTasks[existing.id]?.cancel()
            shapeExpiryTasks.removeValue(forKey: existing.id)
        }
        for shape in rescheduleExpiry where survivingIDs.contains(shape.id) {
            shapeExpiryTasks[shape.id]?.cancel()
            shapeExpiryTasks.removeValue(forKey: shape.id)
            scheduleShapeExpiryIfNeeded(for: shape)
        }

        if nextShapes != drawnShapes {
            drawnShapes = nextShapes
        }
        if drawnShapes.isEmpty {
            shapeStaggerScheduler.reset()
        }
    }

    public func removeShapes(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for id in ids {
            shapeExpiryTasks[id]?.cancel()
            shapeExpiryTasks.removeValue(forKey: id)
        }
        drawnShapes.removeAll { ids.contains($0.id) }
        if drawnShapes.isEmpty {
            shapeStaggerScheduler.reset()
        }
    }

    /// B9: Upserts a live-streaming polyline shape by stable `id` so tokens grow the stroke smoothly in place.
    public func upsertStreamingShape(id: UUID, shape: DrawnShape) {
        let anchored = shape.withID(id, animationDelay: 0.0)
        if let idx = drawnShapes.firstIndex(where: { $0.id == id }) {
            drawnShapes[idx] = anchored
        } else {
            if drawnShapes.count >= Self.maxDrawnShapes {
                let removed = drawnShapes.removeFirst()
                shapeExpiryTasks[removed.id]?.cancel()
                shapeExpiryTasks.removeValue(forKey: removed.id)
            }
            drawnShapes.append(anchored)
        }
        if let duration = anchored.durationSeconds, duration > 0 {
            shapeExpiryTasks[id]?.cancel()
            let ns = UInt64(duration * 1_000_000_000)
            shapeExpiryTasks[id] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: ns)
                guard !Task.isCancelled else { return }
                self?.removeShape(id: id)
            }
        }
    }

    public func removeShape(id: UUID) {
        shapeExpiryTasks[id]?.cancel()
        shapeExpiryTasks.removeValue(forKey: id)
        drawnShapes.removeAll { $0.id == id }
    }

    @discardableResult
    public func undoLastShape() -> DrawnShape? {
        guard let last = drawnShapes.popLast() else { return nil }
        shapeExpiryTasks[last.id]?.cancel()
        shapeExpiryTasks.removeValue(forKey: last.id)
        return last
    }

    nonisolated public static let defaultLabelReferenceSize = CGSize(width: 1280, height: 720)

    nonisolated public static func resolveLabelReferenceSize(_ referenceSize: CGSize?) -> CGSize {
        if let ref = referenceSize, ref.width.isFinite, ref.height.isFinite, ref.width > 0, ref.height > 0 {
            return ref
        }
        let mainBounds = CGDisplayBounds(CGMainDisplayID())
        if mainBounds.width > 0, mainBounds.height > 0 {
            return mainBounds.size
        }
        return defaultLabelReferenceSize
    }

    /// Normalizes floating label `(x, y)` coordinates, automatically converting pixel coordinates
    /// (`x > 1.0` or `y > 1.0`) by dividing by `referenceSize` (defaulting to active/main screen size
    /// or `1280×720`) before clamping into `[0.02, 0.98]` × `[0.02, 0.96]`.
    /// Values already in `[0.0, 1.0]` are preserved verbatim (clamped to the safe inset range).
    nonisolated public static func normalizeLabelCoordinate(
        x: Double,
        y: Double,
        referenceSize: CGSize? = nil
    ) -> (x: Double, y: Double) {
        let resolvedX: Double
        let resolvedY: Double
        if x > 1.0 || y > 1.0 {
            let ref = resolveLabelReferenceSize(referenceSize)
            resolvedX = x / Double(ref.width)
            resolvedY = y / Double(ref.height)
        } else {
            resolvedX = x
            resolvedY = y
        }
        let clampedX = min(0.98, max(0.02, resolvedX.isFinite ? resolvedX : 0.5))
        let clampedY = min(0.96, max(0.02, resolvedY.isFinite ? resolvedY : 0.25))
        return (clampedX, clampedY)
    }

    public static let maxFloatingLabels = 48

    /// Pure factory building a normalized `FloatingLabel` matching `upsertFloatingLabel` semantics
    /// for unidirectional incremental overlay reconciliation.
    nonisolated public static func makeProjectedFloatingLabel(
        id rawID: String,
        text: String?,
        x: Double,
        y: Double,
        color: String? = nil,
        size: String? = nil,
        style: String? = nil,
        fontName: String? = nil,
        emphasized: Bool = false,
        backing: LabelBackingStyle = .off,
        backgroundColor: String? = nil,
        anchorTopLeft: Bool = false,
        canvasID: String? = nil,
        attachedAppPID: pid_t? = nil,
        referenceSize: CGSize? = nil,
        displayID: CGDirectDisplayID? = nil,
        isStreaming: Bool = false,
        source: FloatingLabelSource = .drawing,
        persistentName: String? = nil,
        trackFace: Bool = false,
        faceAnchorID: String? = nil
    ) -> FloatingLabel? {
        let normalizedID = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedID.isEmpty else { return nil }

        let trimmedText = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedText: String
        if isStreaming {
            resolvedText = trimmedText
        } else {
            resolvedText = trimmedText.isEmpty ? normalizedID : trimmedText
            guard !resolvedText.isEmpty else { return nil }
        }

        let pair = normalizeLabelCoordinate(x: x, y: y, referenceSize: referenceSize)
        let parsedColor: (recognized: Bool, canonical: String?) = color.map {
            AnswerStyleResolver.normalizeColor($0)
        } ?? (false, nil)
        let parsedStyle = LabelFontStyle.parse(style)
        let parsedSize: CGFloat? = {
            if let s = size, let numeric = AnswerStyleResolver.parseFontSize(s) {
                return CGFloat(min(Double(FloatingLabel.maxFontSize), max(Double(FloatingLabel.minFontSize), Double(numeric))))
            }
            if let s = size, let styleFromSize = LabelFontStyle.parse(s) {
                return styleFromSize.defaultPointSize
            }
            if let parsedStyle {
                return parsedStyle.defaultPointSize
            }
            return nil
        }()
        let trimmedCanvas = canvasID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedCanvas = (trimmedCanvas?.isEmpty == false) ? trimmedCanvas : nil
        let resolvedBG: String? = {
            if backing == .off { return nil }
            let trimmed = backgroundColor?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (trimmed?.isEmpty == false) ? trimmed : nil
        }()

        return FloatingLabel(
            id: normalizedID,
            text: resolvedText,
            x: pair.x,
            y: pair.y,
            color: parsedColor.recognized ? parsedColor.canonical : nil,
            fontSize: parsedSize ?? parsedStyle?.defaultPointSize ?? FloatingLabel.defaultFontSize,
            fontStyle: parsedStyle,
            fontName: fontName,
            emphasized: emphasized,
            backing: backing,
            backgroundColor: resolvedBG,
            anchorTopLeft: anchorTopLeft,
            canvasID: resolvedCanvas,
            attachedAppPID: attachedAppPID,
            displayID: displayID,
            isStreaming: isStreaming,
            source: source,
            persistentName: persistentName,
            trackFace: trackFace,
            faceAnchorID: faceAnchorID
        )
    }

    /// Incrementally reconciles `floatingLabels` against `desired` keyed by `FloatingLabelSemanticKey`
    /// (`source` + `id` + `canvasID` + `displayID`), preserving canonical z-order, keeping same-ID
    /// cross-source / cross-canvas / cross-display labels isolated, and enforcing per-bucket capacity.
    public func reconcileFloatingLabels(_ desired: [FloatingLabel]) {
        let effectiveSlice = Self.deduplicatedAndCappedPerBucket(
            desired,
            maxPerBucket: Self.maxFloatingLabels,
            key: \.semanticKey,
            bucket: { Self.capacityBucket(canvasID: $0.canvasID, displayID: $0.displayID) }
        )

        var existingByKey: [FloatingLabelSemanticKey: FloatingLabel] = [:]
        existingByKey.reserveCapacity(floatingLabels.count)
        for existing in floatingLabels {
            existingByKey[existing.semanticKey] = existing
        }

        let nextLabels: [FloatingLabel] = effectiveSlice.map { candidate in
            if let existing = existingByKey[candidate.semanticKey], existing == candidate {
                return existing
            }
            return candidate
        }

        if nextLabels != floatingLabels {
            floatingLabels = nextLabels
        }
    }

    @discardableResult
    public func upsertFloatingLabel(
        id rawID: String? = nil,
        text: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        color: String? = nil,
        size: String? = nil,
        style: String? = nil,
        fontName: String? = nil,
        emphasized: Bool? = nil,
        backing: LabelBackingStyle? = nil,
        backgroundColor: String? = nil,
        anchorTopLeft: Bool? = nil,
        canvasID: String? = nil,
        attachedAppPID: pid_t? = nil,
        referenceSize: CGSize? = nil,
        displayID: CGDirectDisplayID? = nil,
        isStreaming: Bool? = nil
    ) -> FloatingLabel? {
        let trimmedRawID = rawID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let normalizedID: String
        if !trimmedRawID.isEmpty {
            normalizedID = trimmedRawID
        } else {
            autoLabelSeq += 1
            normalizedID = "lbl_\(autoLabelSeq)"
        }

        let effectiveRefSize: CGSize = {
            if let ref = referenceSize, ref.width.isFinite, ref.height.isFinite, ref.width > 0, ref.height > 0 {
                return ref
            }
            if let activeSize = ActiveDisplayResolver.currentActiveScreen()?.frame.size,
               activeSize.width > 0, activeSize.height > 0 {
                return activeSize
            }
            return Self.resolveLabelReferenceSize(nil)
        }()

        let normalizedX: Double?
        let normalizedY: Double?
        if let rawX = x, let rawY = y {
            let pair = Self.normalizeLabelCoordinate(x: rawX, y: rawY, referenceSize: effectiveRefSize)
            normalizedX = pair.x
            normalizedY = pair.y
        } else if let rawX = x {
            let rx = rawX > 1.0 ? (rawX / Double(effectiveRefSize.width)) : rawX
            normalizedX = min(0.98, max(0.02, rx.isFinite ? rx : 0.5))
            normalizedY = nil
        } else if let rawY = y {
            let ry = rawY > 1.0 ? (rawY / Double(effectiveRefSize.height)) : rawY
            normalizedX = nil
            normalizedY = min(0.96, max(0.02, ry.isFinite ? ry : 0.25))
        } else {
            normalizedX = nil
            normalizedY = nil
        }

        let parsedColor: (recognized: Bool, canonical: String?) = color.map {
            AnswerStyleResolver.normalizeColor($0)
        } ?? (false, nil)
        let parsedStyle = LabelFontStyle.parse(style)
        let parsedSize: CGFloat? = {
            if let s = size, let numeric = AnswerStyleResolver.parseFontSize(s) {
                return CGFloat(min(Double(FloatingLabel.maxFontSize), max(Double(FloatingLabel.minFontSize), Double(numeric))))
            }
            if let s = size, let styleFromSize = LabelFontStyle.parse(s) {
                return styleFromSize.defaultPointSize
            }
            if let parsedStyle {
                return parsedStyle.defaultPointSize
            }
            return nil
        }()
        let trimmedCanvas = canvasID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedCanvas = (trimmedCanvas?.isEmpty == false) ? trimmedCanvas : nil

        if let idx = floatingLabels.firstIndex(where: { $0.id == normalizedID }) {
            var existing = floatingLabels[idx]
            if let isStreaming {
                existing.isStreaming = isStreaming
            }
            if let text {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty || existing.isStreaming {
                    existing.text = trimmed
                }
            }
            if let normalizedX { existing.x = normalizedX }
            if let normalizedY { existing.y = normalizedY }
            if parsedColor.recognized { existing.color = parsedColor.canonical }
            if let parsedStyle { existing.fontStyle = parsedStyle }
            if let parsedSize { existing.fontSize = parsedSize }
            if let fontName {
                let trimmedFont = fontName.trimmingCharacters(in: .whitespacesAndNewlines)
                existing.fontName = trimmedFont.isEmpty ? nil : trimmedFont
            }
            if let emphasized { existing.emphasized = emphasized }
            if let backing { existing.backing = backing }
            if let backgroundColor {
                let trimmedBG = backgroundColor.trimmingCharacters(in: .whitespacesAndNewlines)
                existing.backgroundColor = trimmedBG.isEmpty ? nil : trimmedBG
            } else if backing == .off {
                existing.backgroundColor = nil
            }
            if let anchorTopLeft { existing.anchorTopLeft = anchorTopLeft }
            if let resolvedCanvas { existing.canvasID = resolvedCanvas }
            if let attachedAppPID, attachedAppPID > 0 { existing.attachedAppPID = attachedAppPID }
            if let displayID, displayID != 0 { existing.displayID = displayID }
            floatingLabels[idx] = existing
            return existing
        }

        let trimmedText = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedIsStreaming = isStreaming ?? false
        let resolvedText: String
        if resolvedIsStreaming {
            // Live streaming `ink text1` starts on colon `:` before the first glyph arrives;
            // keep empty string so the pill plays its entrance animation instead of flashing raw IDs.
            resolvedText = trimmedText
        } else {
            resolvedText = trimmedText.isEmpty ? trimmedRawID : trimmedText
            guard !resolvedText.isEmpty else { return nil }
        }

        if floatingLabels.count >= Self.maxFloatingLabels {
            floatingLabels.removeFirst()
        }
        let created = FloatingLabel(
            id: normalizedID,
            text: resolvedText,
            x: normalizedX ?? 0.5,
            y: normalizedY ?? 0.25,
            color: parsedColor.recognized ? parsedColor.canonical : nil,
            fontSize: parsedSize ?? parsedStyle?.defaultPointSize ?? FloatingLabel.defaultFontSize,
            fontStyle: parsedStyle,
            fontName: fontName,
            emphasized: emphasized ?? false,
            backing: backing ?? .off,
            backgroundColor: backgroundColor,
            anchorTopLeft: anchorTopLeft ?? false,
            canvasID: resolvedCanvas,
            attachedAppPID: attachedAppPID,
            displayID: displayID,
            isStreaming: resolvedIsStreaming
        )
        floatingLabels.append(created)
        return created
    }

    @discardableResult
    public func removeFloatingLabel(
        id rawID: String,
        desktopOnly: Bool = false,
        displayID: CGDirectDisplayID = 0
    ) -> Bool {
        let normalizedID = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedID.isEmpty else { return false }
        let before = floatingLabels.count
        floatingLabels.removeAll { label in
            guard label.id == normalizedID else { return false }
            if desktopOnly && label.canvasID != nil { return false }
            if displayID != 0, let labelDisplay = label.displayID, labelDisplay != displayID {
                return false
            }
            return true
        }
        return floatingLabels.count != before
    }

    public func clearFloatingLabels(canvasID: String? = nil) {
        if let canvas = canvasID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !canvas.isEmpty {
            floatingLabels.removeAll { $0.canvasID?.lowercased() == canvas }
        } else {
            floatingLabels.removeAll()
        }
    }

    // MARK: - Liquid Glass Backing Platters (`platter`)

    public static let maxGlassPlatters = 16

    /// Incrementally reconciles `glassPlatters` against `desired` keyed by `GlassPlatterSemanticKey`
    /// (`id` + `canvasID` + `displayID`), enforcing per-bucket capacity while preserving untouched platters.
    public func reconcileGlassPlatters(_ desired: [GlassPlatter]) {
        let effectiveSlice = Self.deduplicatedAndCappedPerBucket(
            desired,
            maxPerBucket: Self.maxGlassPlatters,
            key: \.semanticKey,
            bucket: { Self.capacityBucket(canvasID: $0.canvasID, displayID: $0.displayID) }
        )

        var existingByKey: [GlassPlatterSemanticKey: GlassPlatter] = [:]
        existingByKey.reserveCapacity(glassPlatters.count)
        for existing in glassPlatters {
            existingByKey[existing.semanticKey] = existing
        }
        let nextPlatters: [GlassPlatter] = effectiveSlice.map { candidate in
            if let existing = existingByKey[candidate.semanticKey], existing == candidate {
                return existing
            }
            return candidate
        }

        if nextPlatters != glassPlatters {
            glassPlatters = nextPlatters
        }
    }

    @discardableResult
    public func upsertGlassPlatter(
        id rawID: String? = nil,
        screenRect: CGRect,
        tint: DrawnShapeColor? = nil,
        cornerRadius: CGFloat = 22.0,
        canvasID: String? = nil,
        attachedAppPID: pid_t? = nil,
        displayID: CGDirectDisplayID? = nil
    ) -> GlassPlatter {
        let trimmedRawID = rawID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let normalizedID: String
        if !trimmedRawID.isEmpty {
            normalizedID = trimmedRawID
        } else {
            autoPlatterSeq += 1
            normalizedID = "platter_\(autoPlatterSeq)"
        }
        let platter = GlassPlatter(
            id: normalizedID,
            screenRect: screenRect,
            tint: tint,
            cornerRadius: cornerRadius,
            canvasID: canvasID,
            attachedAppPID: attachedAppPID,
            displayID: displayID
        )
        if let idx = glassPlatters.firstIndex(where: { $0.semanticKey == platter.semanticKey }) {
            glassPlatters[idx] = platter
        } else {
            if glassPlatters.count >= Self.maxGlassPlatters {
                glassPlatters.removeFirst()
            }
            glassPlatters.append(platter)
        }
        return platter
    }

    public func moveGlassPlatter(
        id rawID: String,
        toScreenOrigin origin: CGPoint,
        desktopBounds: CGRect? = nil,
        displayID: CGDirectDisplayID = 0
    ) {
        let normalizedID = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let effectiveDisplayID = displayID != 0 ? displayID : activeCapturedDisplayID
        let idx: Int?
        if let targetDisplay = normalizedDisplayID(effectiveDisplayID) {
            idx = glassPlatters.firstIndex(where: {
                $0.id == normalizedID
                    && $0.canvasID == nil
                    && normalizedDisplayID($0.displayID) == targetDisplay
            }) ?? glassPlatters.firstIndex(where: {
                $0.id == normalizedID
                    && $0.canvasID == nil
                    && Self.isDisplayVisible(itemDisplayID: $0.displayID, activeDisplayID: targetDisplay)
            })
        } else {
            idx = glassPlatters.firstIndex(where: { $0.id == normalizedID && $0.canvasID == nil })
                ?? glassPlatters.firstIndex(where: { $0.id == normalizedID })
        }
        guard let idx else { return }
        let oldRect = glassPlatters[idx].screenRect
        var updated = glassPlatters[idx]
        updated.screenRect.origin = origin
        glassPlatters[idx] = updated

        let platterDisplayID = normalizedDisplayID(updated.displayID) ?? normalizedDisplayID(effectiveDisplayID)
        var movedLabels: [(id: String, x: Double, y: Double)] = []
        if updated.canvasID == nil,
           let bounds = desktopBounds,
           bounds.width > 1, bounds.height > 1 {
            let dxNorm = Double((origin.x - oldRect.origin.x) / bounds.width)
            let dyNorm = Double((origin.y - oldRect.origin.y) / bounds.height)
            let hitRect = oldRect.insetBy(dx: -4, dy: -4)
            for i in floatingLabels.indices where floatingLabels[i].canvasID == nil {
                if let pd = platterDisplayID,
                   let ld = normalizedDisplayID(floatingLabels[i].displayID),
                   pd != ld {
                    continue
                }
                let lx = bounds.minX + CGFloat(floatingLabels[i].x) * bounds.width
                let ly = bounds.minY + CGFloat(floatingLabels[i].y) * bounds.height
                if hitRect.contains(CGPoint(x: lx, y: ly)) {
                    floatingLabels[i].x = min(1.0, max(0.0, floatingLabels[i].x + dxNorm))
                    floatingLabels[i].y = min(1.0, max(0.0, floatingLabels[i].y + dyNorm))
                    movedLabels.append((id: floatingLabels[i].id, x: floatingLabels[i].x, y: floatingLabels[i].y))
                }
            }
        }
        if updated.canvasID == nil {
            if let scoped = onGlassPlatterMovedOnDisplay {
                scoped(normalizedID, platterDisplayID ?? 0, updated.screenRect, movedLabels)
            } else {
                onGlassPlatterMoved?(normalizedID, updated.screenRect, movedLabels)
            }
        }
    }

    @discardableResult
    public func removeGlassPlatter(
        id rawID: String,
        desktopBounds: CGRect? = nil,
        displayID: CGDirectDisplayID = 0
    ) -> Bool {
        let normalizedID = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedID.isEmpty else { return false }
        let targetDisplayID = displayID != 0 ? displayID : activeCapturedDisplayID
        let matchesTarget: (GlassPlatter) -> Bool = { platter in
            guard platter.id == normalizedID else { return false }
            if platter.canvasID != nil { return displayID == 0 }
            return Self.isDisplayVisible(itemDisplayID: platter.displayID, activeDisplayID: targetDisplayID)
        }
        let hasScopedMatch = glassPlatters.contains(where: matchesTarget)
        let shouldRemove: (GlassPlatter) -> Bool = (displayID != 0 || hasScopedMatch)
            ? matchesTarget
            : { $0.id == normalizedID }

        let removedDesktopPlatters = glassPlatters.filter { shouldRemove($0) && $0.canvasID == nil }
        let survivingDesktopPlatters = glassPlatters.filter { !shouldRemove($0) && $0.canvasID == nil }
        let before = glassPlatters.count
        glassPlatters.removeAll(where: shouldRemove)
        let didRemove = (glassPlatters.count != before)
        guard didRemove else { return false }

        // When canonical DesktopSession owns projection, delegate platter + contained-label
        // ownership exclusively to canonical storage so UI never contradicts canonical rules.
        if displayID != 0, let onGlassPlatterDismissedOnDisplay {
            onGlassPlatterDismissedOnDisplay(normalizedID, displayID)
            return true
        }
        if let onGlassPlatterDismissed {
            onGlassPlatterDismissed(normalizedID)
            return true
        }

        // Standalone AppState-only fallback (no DesktopSession attached).
        if !removedDesktopPlatters.isEmpty,
           let bounds = desktopBounds,
           bounds.width > 1, bounds.height > 1 {
            floatingLabels.removeAll { label in
                guard label.canvasID == nil else { return false }
                let anchor = CGPoint(
                    x: bounds.minX + CGFloat(label.x) * bounds.width,
                    y: bounds.minY + CGFloat(label.y) * bounds.height
                )
                let labelBounds = InkCloseHitTester.estimatedLabelBounds(for: label, displayBounds: bounds)
                let center = CGPoint(x: labelBounds.midX, y: labelBounds.midY)
                let matchingRemoved = removedDesktopPlatters.filter { platter in
                    guard let ld = label.displayID, let pd = platter.displayID else { return true }
                    return ld == pd
                }
                let enclosedByRemoved = matchingRemoved.contains {
                    let expanded = $0.screenRect.insetBy(dx: -4, dy: -4)
                    return expanded.contains(anchor) || expanded.contains(center)
                }
                guard enclosedByRemoved else { return false }
                let matchingSurviving = survivingDesktopPlatters.filter { platter in
                    guard let ld = label.displayID, let pd = platter.displayID else { return true }
                    return ld == pd
                }
                let enclosedByOther = matchingSurviving.contains {
                    let expanded = $0.screenRect.insetBy(dx: -4, dy: -4)
                    return expanded.contains(anchor) || expanded.contains(center)
                }
                return !enclosedByOther
            }
        }
        return true
    }

    public func clearGlassPlatters(canvasID: String? = nil) {
        if let canvas = canvasID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !canvas.isEmpty {
            glassPlatters.removeAll { $0.canvasID?.lowercased() == canvas }
        } else {
            glassPlatters.removeAll()
        }
    }

    // MARK: - Standalone Floating Whiteboard Canvases (`canvas` / `canvas.list`)

    public static let maxFloatingCanvases = 6

    @discardableResult
    public func openFloatingCanvas(
        id rawID: String? = nil,
        title: String? = nil,
        screenRect: CGRect? = nil
    ) -> FloatingCanvasWindow {
        let trimmedRawID = rawID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let normalizedID: String
        if !trimmedRawID.isEmpty {
            normalizedID = trimmedRawID
        } else {
            autoCanvasSeq += 1
            normalizedID = "canvas_\(autoCanvasSeq)"
        }

        let resolvedRect: CGRect = screenRect ?? {
            let bounds = CGDisplayBounds(CGMainDisplayID())
            let w: CGFloat = min(560, max(360, bounds.width * 0.40))
            let h: CGFloat = min(400, max(280, bounds.height * 0.46))
            let offset = CGFloat(floatingCanvases.count % 4) * 28.0
            return CGRect(
                x: bounds.midX - w * 0.5 + offset,
                y: bounds.midY - h * 0.5 + offset,
                width: w,
                height: h
            )
        }()
        let resolvedTitle = (title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? title!.trimmingCharacters(in: .whitespacesAndNewlines)
            : normalizedID

        if let idx = floatingCanvases.firstIndex(where: { $0.id == normalizedID }) {
            var existing = floatingCanvases[idx]
            if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                existing.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let screenRect {
                existing.screenRect = screenRect
            }
            floatingCanvases[idx] = existing
            return existing
        }

        if floatingCanvases.count >= Self.maxFloatingCanvases {
            let evicted = floatingCanvases.removeFirst()
            clearCanvasContents(canvasID: evicted.id)
        }
        let created = FloatingCanvasWindow(id: normalizedID, title: resolvedTitle, screenRect: resolvedRect)
        floatingCanvases.append(created)
        return created
    }

    public func moveFloatingCanvas(id rawID: String, toScreenRect rect: CGRect) {
        let normalizedID = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let idx = floatingCanvases.firstIndex(where: { $0.id == normalizedID }) else { return }
        var updated = floatingCanvases[idx]
        updated.screenRect = rect
        floatingCanvases[idx] = updated
        onFloatingCanvasMoved?(normalizedID, rect)
    }

    public func clearFloatingCanvasContents(id rawID: String) {
        let normalizedID = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedID.isEmpty else { return }
        clearCanvasContents(canvasID: normalizedID)
        onFloatingCanvasCleared?(normalizedID)
    }

    private func clearCanvasContents(canvasID: String) {
        let key = canvasID.lowercased()
        let idsToRemove = Set(drawnShapes.filter { $0.canvasID?.lowercased() == key }.map(\.id))
        removeShapes(ids: idsToRemove)
        clearFloatingLabels(canvasID: key)
        clearGlassPlatters(canvasID: key)
    }

    @discardableResult
    public func closeAllFloatingCanvases(notifyCanonical: Bool = true) -> Int {
        let boards = floatingCanvases
        let count = boards.count
        for board in boards {
            clearCanvasContents(canvasID: board.id)
        }
        floatingCanvases.removeAll()
        if notifyCanonical {
            for board in boards {
                onFloatingCanvasClosed?(board.id)
            }
        }
        return count
    }

    @discardableResult
    public func closeFloatingCanvas(id rawID: String? = nil, notifyCanonical: Bool = true) -> Int {
        guard let rawID else {
            return closeAllFloatingCanvases(notifyCanonical: notifyCanonical)
        }
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty,
              let idx = floatingCanvases.firstIndex(where: { $0.id == trimmed }) else {
            return 0
        }
        let removed = floatingCanvases.remove(at: idx)
        clearCanvasContents(canvasID: removed.id)
        if notifyCanonical {
            onFloatingCanvasClosed?(removed.id)
        }
        return 1
    }

    /// Precisely clears shapes matching `identifier` (`group`, `shapeID`, or UUID); clears all when `identifier == nil`.
    /// Returns the number of shapes removed.
    @discardableResult
    public func clearShapes(matching identifier: String?) -> Int {
        guard let raw = identifier?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            let count = drawnShapes.count
            clearShapes()
            return count
        }
        var removedCount = 0
        var remaining: [DrawnShape] = []
        remaining.reserveCapacity(drawnShapes.count)
        for shape in drawnShapes {
            if shape.matchesIdentifier(raw) {
                shapeExpiryTasks[shape.id]?.cancel()
                shapeExpiryTasks.removeValue(forKey: shape.id)
                removedCount += 1
            } else {
                remaining.append(shape)
            }
        }
        if removedCount > 0 {
            drawnShapes = remaining
            if drawnShapes.isEmpty {
                shapeStaggerScheduler.reset()
            }
        }
        return removedCount
    }

    /// Clears only drawn canvas shapes without touching floating labels.
    public func clearShapesOnly() {
        for task in shapeExpiryTasks.values {
            task.cancel()
        }
        shapeExpiryTasks.removeAll()
        shapeStaggerScheduler.reset()
        drawnShapes.removeAll()
    }

    public func clearShapes() {
        clearShapesOnly()
        clearFloatingLabels()
        clearGlassPlatters()
        faceTrackingModel.clear()
        inkBackgroundOn = false
        inkBackgroundColor = nil
        inkBackgroundCanvasID = nil
    }

    /// Clears only desktop-scoped overlays (shapes, labels, platters, highlights) while preserving
    /// open standalone floating Canvas windows and their contents (`canvasID != nil`).
    public func clearDesktopAnnotationsUIOnly() {
        withOverlayUpdates {
            clearHighlights()
            let desktopShapeIDs = Set(drawnShapes.filter { $0.canvasID == nil }.map(\.id))
            removeShapes(ids: desktopShapeIDs)
            floatingLabels.removeAll { $0.canvasID == nil }
            glassPlatters.removeAll { $0.canvasID == nil }
            faceTrackingModel.clear()
            if inkBackgroundCanvasID == nil {
                inkBackgroundOn = false
                inkBackgroundColor = nil
            }
        }
    }

    /// Clears all desktop annotations via canonical `DesktopSession.clearDesktopAnnotationsByUser()`
    /// when wired, or falls back to desktop-only UI clearing in standalone UI/demo contexts.
    public func requestClearDesktopAnnotations() {
        if let onClearDesktopAnnotations {
            onClearDesktopAnnotations()
        } else {
            clearDesktopAnnotationsUIOnly()
        }
    }

    /// Resets transient canvas overlays, drawn shapes, labels, platters, canvases, and answer state between automated eval cases.
    public func resetCanvasAndTransientUI() {
        clearShapes()
        clearFloatingLabels()
        clearGlassPlatters()
        _ = closeAllFloatingCanvases(notifyCanonical: false)
        clearHighlights()
        clickRipples.removeAll()
        isPeekingDisplay = false
        agentCursorDismissPhysicalTakeover = false
        agentCursorVisible = false
        savedUserCursorPoint = nil
        streamingAnswer = ""
        isStreamingAnswer = false
        streamingAnswerIsProse = false
        narrationUsesLightPill = false
        currentTurnHasFormalVisualAnswer = false
        requestNarrationInterrupt(.clearCommand)
        liveTranscript = ""
        transcriptFeedback.clear()
        blossomStatus.clearTaskTitle()
        composerText = ""
        lastError = nil
        isTextComposing = false
        phase = .idle
        statusText = "就绪 · \(voiceHotkeyLabel) 唤醒"
    }

    public func appendNote(user: String, assistant: String) {
        let entry = ConversationNote(userPrompt: user, assistantReply: assistant)
        notes.insert(entry, at: 0)
        if notes.count > 80 {
            notes.removeLast(notes.count - 80)
        }
    }

    /// Populates realistic showcase state for `--demo-ui` visual verification.
    public func applyDemoState(variant: String = "full") {
        isDemoMode = true
        let screen = NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1512, height: 982)
        switch variant {
        case "listening":
            phase = .listening
            isExpanded = true
            isTextComposing = false
            isVoiceActive = true
            audioRMS = 0.52
            audioPeak = 0.78
            statusText = "正在聆听…"
            blossomStatus.clearTaskTitle()
            liveTranscript = "帮我总结今天下午的日程安排并标注重要会议"
        case "composing":
            phase = .composing
            isExpanded = true
            isTextComposing = true
            isVoiceActive = false
            composerText = "帮我检查当前页面有哪些待办事项？"
            statusText = "键入指令 · Enter 发送"
        case "orb":
            phase = .idle
            isExpanded = false
            isTextComposing = false
            isVoiceActive = false
            audioRMS = 0.14
            statusText = "就绪"
        default: // "full" showcase
            phase = .working
            isExpanded = true
            isTextComposing = false
            audioRMS = 0.42
            audioPeak = 0.65
            statusText = "点击 日历 · 下午日程"
            blossomStatus.setTaskTitle("扫描今日日历与待办")
            let demoReply = "已为你扫描今日日历与待办事项：\n1. 14:00 架构评审会（需提前 10 分钟打开设计文档）\n2. 16:30 Copilot Skydive 原生版验收"
            streamingAnswer = demoReply
            let platterRect = CGRect(
                x: screen.midX - 240,
                y: screen.height * 0.66,
                width: 480,
                height: 112
            )
            upsertGlassPlatter(
                id: "demo_reply_bg",
                screenRect: platterRect,
                tint: DrawnShapeColor.parse("black"),
                cornerRadius: 18
            )
            upsertFloatingLabel(
                id: "demo_reply_text",
                text: demoReply,
                x: Double((platterRect.minX + 16) / max(1, screen.width)),
                y: Double((platterRect.minY + 14) / max(1, screen.height)),
                color: "white",
                style: "body",
                backing: .off,
                anchorTopLeft: true
            )
            highlights = [
                ScreenHighlight(
                    screenRect: CGRect(x: screen.width * 0.14, y: screen.height * 0.28, width: 290, height: 110),
                    caption: "关键会议入口 · 14:00 架构评审"
                )
            ]
            agentCursorVisible = true
            agentCursorTarget = CGPoint(x: screen.width * 0.14 + 145, y: screen.height * 0.28 + 55)
            triggerClickRipple(at: agentCursorTarget)
        }
    }
}
