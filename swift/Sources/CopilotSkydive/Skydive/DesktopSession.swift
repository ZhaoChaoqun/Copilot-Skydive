import AppKit
import Combine
import CoreGraphics
import Foundation
import ImageIO

/// Captures the exact application identity & prewarmed frame at the moment speech starts
/// (`speechStarted`), preventing target context drift if the user moves their mouse while speaking.
public struct SpeechOnsetSnapshot: Sendable {
    public let onsetAppPID: pid_t
    public let onsetAppName: String
    public let onsetBundleID: String
    public let capturedAt: CFAbsoluteTime
    public let prewarmedFrame: CapturedFrame?

    public init(
        onsetAppPID: pid_t,
        onsetAppName: String,
        onsetBundleID: String,
        capturedAt: CFAbsoluteTime = CFAbsoluteTimeGetCurrent(),
        prewarmedFrame: CapturedFrame? = nil
    ) {
        self.onsetAppPID = onsetAppPID
        self.onsetAppName = onsetAppName
        self.onsetBundleID = onsetBundleID
        self.capturedAt = capturedAt
        self.prewarmedFrame = prewarmedFrame
    }

    public var appIdentity: AppIdentity {
        AppIdentity(name: onsetAppName, bundleID: onsetBundleID, pid: onsetAppPID)
    }

    public func withPrewarmedFrame(_ frame: CapturedFrame?) -> SpeechOnsetSnapshot {
        SpeechOnsetSnapshot(
            onsetAppPID: onsetAppPID,
            onsetAppName: onsetAppName,
            onsetBundleID: onsetBundleID,
            capturedAt: capturedAt,
            prewarmedFrame: frame
        )
    }
}

/// Structured record of a single executed Skydive command for Telemetry & Eval tracing.
public struct ToolExecutionRecord: Codable, Equatable, Sendable {
    public let index: Int
    public let name: String
    public let argumentsJSON: String
    public let ok: Bool
    public let durationMs: Double
    public let screenChanged: Bool?
    public let noEffect: Bool
    public let appSwitchedUnexpectedly: Bool
    public let frontmostApp: String?
    public let error: String?

    enum CodingKeys: String, CodingKey {
        case index
        case name
        case argumentsJSON = "arguments_json"
        case ok
        case durationMs = "duration_ms"
        case screenChanged = "screen_changed"
        case noEffect = "no_effect"
        case appSwitchedUnexpectedly = "app_switched_unexpectedly"
        case frontmostApp = "frontmost_app"
        case error
    }

    public init(
        index: Int,
        name: String,
        argumentsJSON: String = "{}",
        ok: Bool = true,
        durationMs: Double = 0,
        screenChanged: Bool? = nil,
        noEffect: Bool = false,
        appSwitchedUnexpectedly: Bool = false,
        frontmostApp: String? = nil,
        error: String? = nil
    ) {
        self.index = index
        self.name = name
        self.argumentsJSON = argumentsJSON
        self.ok = ok
        self.durationMs = durationMs
        self.screenChanged = screenChanged
        self.noEffect = noEffect
        self.appSwitchedUnexpectedly = appSwitchedUnexpectedly
        self.frontmostApp = frontmostApp
        self.error = error
    }
}

/// Top-level Skydive desktop session orchestrator (`DesktopSession`), aligned 1:1 with original ChatGPT Skydive.
/// Connects:
/// - `RealtimeTransport` (`ResponsesVoiceDirectTransport` / `ResponsesClient`)
/// - `AudioCaptureEngine` (24kHz mono PCM16 voice capture + RMS orb feedback)
/// - `DesktopCommandSyntax.ReplyStreamParser` (32 canonical `SkydiveAppEvent.Command.Kind` primitives + natural prose + `apply_patch`)
/// - `SkydiveSystemPrompt` (Tier 1 session prompt, Tier 2 per-turn Monotonic/Frame/RTT/Held/AX header, Tier 3 `"Use ..."` hints)
/// - `CommandExecutor` (`DesktopInput` + strict `release`-first guards + 34 Symbolic HotKeys + 600pt pointer calibration)
/// - `DesktopDrawingOverlay`, `DesktopCanvasWindows`, `InkLayer` (synced to `AppState` live HUD)
/// - `AccessibilityTreePresentation` (`inspect` diff + Tier 2 focused summary)
/// - `SkydiveAppSession` (`confirm`/`confirm.cancel` countdown review + `task.activate`/`dismiss`/`finish` queue)
/// - `ApplyPatchProcessor` + `VFSMemoryStore`
@MainActor
public final class DesktopSession {
    public nonisolated static let fastPostActionSettleNs: UInt64 = 100_000_000
    public nonisolated static let uiTriggerTransitionSettleNs: UInt64 = 80_000_000
    public nonisolated static let keyboardPacingSettleNs: UInt64 = 30_000_000
    public nonisolated static let windowTransitionSettleNs: UInt64 = 280_000_000
    /// Default maximum number of LLM turns per user request (`SKYDIVE_MAX_CONTINUATION_TURNS`; `0` disables the cap).
    public nonisolated static let defaultMaxContinuationTurns: Int = 60
    /// Default safety cap on atomic commands executed within a single LLM response batch (`SKYDIVE_MAX_COMMANDS_PER_BATCH`).
    public nonisolated static let defaultMaxCommandsPerBatch: Int = 100
    /// Default maximum screenshots sent per continuation turn (`SKYDIVE_MAX_BATCH_SCREENSHOTS`).
    /// Single final-frame capture keeps vision tokens low and prevents premature KV Prompt Cache churn.
    public nonisolated static let defaultMaxBatchScreenshots: Int = 1
    /// Legacy alias retained for existing tests referencing `defaultMaxToolSteps`.
    public nonisolated static let defaultMaxToolSteps: Int = 40
    public nonisolated static let maxBatchScreenshots: Int = 5

    /// Pure desktop overlay / local metadata commands that do not mutate external macOS apps
    /// and therefore do not force a follow-up screenshot continuation turn on their own.
    public nonisolated static let overlayAndLocalOnlyCommands: Set<SkydiveAppEvent.Command.Kind> = [
        .angle,
        .box, .rect, .fill, .line, .circle, .arc, .polyline, .platter, .label, .annotationsClear,
        .canvas, .ink,
        .confirmCancel,
        .stop, .hangup,
        .taskActivate, .taskDismiss, .taskFinish
    ]

    /// Commands that mutate or observe external desktop state and therefore require a fresh post-action screenshot & Tier 2 feedback turn.
    public nonisolated static let observationRequiringCommands: Set<SkydiveAppEvent.Command.Kind> =
        Set(SkydiveAppEvent.Command.Kind.allCases).subtracting(overlayAndLocalOnlyCommands)

    /// Direct external OS input commands that mutate macOS focus, pointer, or window state.
    public nonisolated static let externalOSActionCommands: Set<SkydiveAppEvent.Command.Kind> = [
        .move, .click, .scroll, .press, .hold, .release, .text, .hotkey
    ]

    /// Follow-up keyboard/text commands that must not fire into the foreground app if Spotlight failed to open.
    public nonisolated static let spotlightGuardedFollowUpCommands: Set<SkydiveAppEvent.Command.Kind> = [
        .text, .press, .hold
    ]

    public nonisolated static let spotlightVerificationTimeoutNs: UInt64 = 350_000_000
    public nonisolated static let spotlightVerificationPollIntervalNs: UInt64 = 25_000_000
    public nonisolated static let spotlightVerificationFailureDiagnostic =
        "Spotlight overlay did not appear; aborted trailing text/key commands to avoid typing into the foreground app."

    /// Returns `true` when a `CGWindowListCopyWindowInfo` dictionary represents a visible Spotlight search overlay.
    public nonisolated static func isSpotlightWindowEntry(
        _ windowInfo: [String: Any],
        spotlightPIDs: Set<pid_t> = []
    ) -> Bool {
        if !spotlightPIDs.isEmpty {
            guard let ownerPID = (windowInfo[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  spotlightPIDs.contains(ownerPID) else {
                return false
            }
        } else {
            guard let owner = windowInfo[kCGWindowOwnerName as String] as? String,
                  owner == "Spotlight" || owner == "聚焦" else {
                return false
            }
        }
        if let alpha = (windowInfo[kCGWindowAlpha as String] as? NSNumber)?.doubleValue,
           alpha <= 0.01 {
            return false
        }
        if let layer = (windowInfo[kCGWindowLayer as String] as? NSNumber)?.intValue,
           layer < 0 {
            return false
        }
        guard let boundsDict = windowInfo[kCGWindowBounds as String] as? [String: Any],
              let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
            return false
        }
        // Spotlight search bar is ~680×56pt+; filter out tiny status-bar / helper windows.
        return bounds.width >= 200 && bounds.height >= 40
    }

    /// Queries the live macOS WindowServer for an on-screen Spotlight search overlay window.
    public nonisolated static func isSpotlightOverlayVisibleLive() -> Bool {
        let spotlightPIDs = Set(
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Spotlight")
                .map(\.processIdentifier)
        )
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        return windowList.contains { isSpotlightWindowEntry($0, spotlightPIDs: spotlightPIDs) }
    }

    private nonisolated static func compactExternalActionDescription(for command: SkydiveAppEvent.Command) -> String {
        switch command.kind {
        case .hotkey:
            if let name = command.hotkeyName, !name.isEmpty {
                return "hotkey \(name)"
            }
            return "hotkey"
        case .press:
            if let key = command.keyToken, !key.isEmpty {
                return "press \(key)"
            }
            return "press"
        case .click:
            let btn = (command.button ?? .left).rawValue
            if let count = command.clickCount, count > 1 {
                return "click \(btn) \(count)"
            }
            return "click \(btn)"
        case .text:
            if let txt = command.text, !txt.isEmpty {
                let clipped = txt.count > 24 ? String(txt.prefix(24)) + "…" : txt
                return "text \(clipped)"
            }
            return "text"
        case .move:
            if let pt = command.point {
                return "move \(Int(pt.x.rounded())),\(Int(pt.y.rounded()))"
            }
            return "move"
        case .scroll:
            return "scroll \(command.scrollDY ?? 0),\(command.scrollDX ?? 0)"
        case .hold:
            if let key = command.keyToken, !key.isEmpty {
                return "hold \(key)"
            }
            if let btn = command.button {
                return "hold \(btn.rawValue)"
            }
            return "hold"
        case .release:
            return "release"
        default:
            return command.kind.rawValue
        }
    }

    public struct BatchScreenshot: Sendable, Equatable {
        public let stepIndex: Int
        public let rawLine: String
        public let commandKind: SkydiveAppEvent.Command.Kind
        public let jpegData: Data
        public let caption: String?
        public let pruneMarker: String?
        public let screenChanged: Bool

        public init(
            stepIndex: Int,
            rawLine: String,
            commandKind: SkydiveAppEvent.Command.Kind,
            jpegData: Data,
            caption: String? = nil,
            pruneMarker: String? = nil,
            screenChanged: Bool
        ) {
            self.stepIndex = stepIndex
            self.rawLine = rawLine
            self.commandKind = commandKind
            self.jpegData = jpegData
            self.caption = caption
            self.pruneMarker = pruneMarker
            self.screenChanged = screenChanged
        }
    }

    /// Returns `true` when `current` is an intermediate step whose post-action screenshot would be
    /// redundant or stale:
    /// 1. `move` immediately followed by `click` or `hold` in the same batch;
    /// 2. any observation-requiring UI action immediately followed by `sleep` or `wait` (since a fresh
    ///    post-sleep/post-wait frame will be captured after the wait settles).
    public nonisolated static func shouldSkipIntermediateCapture(
        current: SkydiveAppEvent.Command,
        next: SkydiveAppEvent.Command?
    ) -> Bool {
        guard let next else { return false }
        if current.kind == .move && (next.kind == .click || next.kind == .hold) {
            return true
        }
        if (next.kind == .sleep || next.kind == .wait),
           observationRequiringCommands.contains(current.kind),
           current.kind != .sleep && current.kind != .wait && current.kind != .inspect && current.kind != .canvasList {
            return true
        }
        return false
    }

    /// Lightweight pure-sleep transition pacing between consecutive commands within the same open-loop batch,
    /// completely decoupled from screen capture:
    /// - Explicit `sleep`/`wait` or pointer chaining (`move -> click/hold`, `hold -> move`, `move -> release`): `0 ms`.
    /// - Consecutive rapid unmodified `press` commands (`up`/`down`/`left`/`right`/letters/digits/space, no modifiers
    ///   held, excluding UI-boundary keys `return`/`tab`/`escape`): `0 ms` here because `DesktopInput.executePress`
    ///   already applies a single clean ~25 ms/key cadence (preventing double-sleeping).
    /// - UI triggers (`click` / `hotkey`) followed by another action: `80 ms` so Spotlight, menus, and text inputs
    ///   finish acquiring focus before keystrokes arrive.
    /// - Other consecutive keyboard commands (modified hotkeys `cmd+...`/`ctrl+...`, `return`/`tab`/`escape`,
    ///   `press <-> text`, `text <-> text`): `30 ms` to preserve safe pacing.
    public nonisolated static func interCommandSettleNs(
        previous: SkydiveAppEvent.Command,
        next: SkydiveAppEvent.Command,
        activeModifierFlags: CGEventFlags = []
    ) -> UInt64 {
        if next.kind == .sleep || next.kind == .wait {
            return 0
        }
        if previous.kind == .move && (next.kind == .click || next.kind == .hold || next.kind == .release) {
            return 0
        }
        if previous.kind == .hold && next.kind == .move {
            return 0
        }
        if previous.kind == .click || previous.kind == .hotkey {
            return uiTriggerTransitionSettleNs
        }
        if DesktopInput.isRapidUnmodifiedPress(previous, activeModifierFlags: activeModifierFlags)
            && DesktopInput.isRapidUnmodifiedPress(next, activeModifierFlags: activeModifierFlags) {
            return 0
        }
        if (previous.kind == .press || previous.kind == .text)
            && (next.kind == .press || next.kind == .text) {
            return keyboardPacingSettleNs
        }
        return 0
    }

    /// Returns `true` ONLY when every observation-requiring command executed in the batch is a
    /// rapid unmodified `press` command (excluding modified shortcuts like `cmd+t`/`cmd+tab`,
    /// UI-boundary keys `return`/`tab`/`escape`, `text`, pointer, hotkey, and wait commands),
    /// qualifying for SCStream 32×20 motion-stabilized early capture instead of a blind 100ms wait.
    public nonisolated static func isRapidKeyboardContinuation(
        executedCommands: [SkydiveAppEvent.Command],
        activeModifierFlags: CGEventFlags = []
    ) -> Bool {
        let observed = executedCommands.filter { observationRequiringCommands.contains($0.kind) }
        guard !observed.isEmpty else { return false }
        return observed.allSatisfy {
            DesktopInput.isRapidUnmodifiedPress($0, activeModifierFlags: activeModifierFlags)
        }
    }

    /// 100% generic, app-agnostic early-exit detector for long `sleep` waits (`>= 500ms`).
    /// Uses only two universal OS/visual signals — frontmost application PID transitions and
    /// 32x20 grayscale luma thumbnail MAD from the live 15 fps `SCStream` buffer — with zero
    /// per-app special cases:
    /// - Static / standard apps: exits as soon as a foreground PID switch or macro visual jump
    ///   (`baselineMAD >= 8.0`) is followed by 2 consecutive quiet frames (`interFrameMAD <= 2.2`).
    /// - Continuous-motion apps (live camera preview, video players, animations): once an OS
    ///   foreground app switch or macro visual jump has occurred and inter-frame deltas remain in
    ///   a bounded steady-motion band (not a full-window layout flash) for 3–4 consecutive polls
    ///   after a brief grace period, exits early instead of blocking for the full sleep duration.
    public struct EarlyExitWaitDetector: Sendable {
        public static let activationThresholdMs: Double = 500.0
        public static let pollIntervalMs: Double = 100.0
        public static let minFloorMs: Double = 200.0
        public static let macroJumpThreshold: Double = 8.0
        public static let settleThreshold: Double = 2.2
        public static let steadyMotionCeiling: Double = 18.0
        public static let noSwitchSteadyMotionCeiling: Double = 14.0

        private let baselinePID: pid_t?
        private let baselineThumb: [UInt8]?
        private var previousThumb: [UInt8]?
        private var appSwitchElapsedMs: Double?
        private var macroJumpElapsedMs: Double?
        private var consecutiveQuietFrames: Int = 0
        private var consecutiveSteadyFrames: Int = 0

        public init(baselinePID: pid_t?, baselineThumb: [UInt8]?) {
            self.baselinePID = baselinePID
            self.baselineThumb = baselineThumb
            self.previousThumb = baselineThumb
        }

        public mutating func observe(
            elapsedMs: Double,
            currentPID: pid_t?,
            currentThumb: [UInt8]?
        ) -> Bool {
            if let basePID = baselinePID, let curPID = currentPID, curPID != basePID, appSwitchElapsedMs == nil {
                appSwitchElapsedMs = elapsedMs
            }

            var interFrameMAD: Double? = nil
            if let cur = currentThumb {
                if let base = baselineThumb, macroJumpElapsedMs == nil {
                    let baseMAD = ScreenCaptureManager.thumbnailMAD(cur, base)
                    if baseMAD >= Self.macroJumpThreshold {
                        macroJumpElapsedMs = elapsedMs
                    }
                }
                if let prev = previousThumb {
                    let delta = ScreenCaptureManager.thumbnailMAD(cur, prev)
                    interFrameMAD = delta
                    if delta <= Self.settleThreshold {
                        consecutiveQuietFrames += 1
                    } else {
                        consecutiveQuietFrames = 0
                    }
                    if delta <= Self.steadyMotionCeiling {
                        consecutiveSteadyFrames += 1
                    } else {
                        consecutiveSteadyFrames = 0
                    }
                }
                previousThumb = cur
            }

            guard elapsedMs >= Self.minFloorMs else { return false }

            let hasMacroEvent = (appSwitchElapsedMs != nil || macroJumpElapsedMs != nil)
            guard hasMacroEvent else { return false }

            // Path 1: Static / standard UI settled after transition (2 consecutive quiet frames).
            if consecutiveQuietFrames >= 2 {
                return true
            }

            // Path 2: Foreground app switched + live/continuous-motion surface (e.g. camera, video, animation)
            // where pixels keep changing smoothly after the new window is up.
            if let switchAt = appSwitchElapsedMs {
                let sinceSwitch = elapsedMs - switchAt
                if sinceSwitch >= 400.0 && (macroJumpElapsedMs != nil || sinceSwitch >= 600.0) {
                    if currentThumb == nil || consecutiveSteadyFrames >= 3 {
                        return true
                    }
                }
            }

            // Path 3: Same-app macro visual jump (e.g. in-app video/modal/tab transition) followed by
            // sustained bounded motion for >= 400ms.
            if let jumpAt = macroJumpElapsedMs,
               elapsedMs - jumpAt >= 400.0,
               let delta = interFrameMAD,
               delta <= Self.noSwitchSteadyMotionCeiling,
               consecutiveSteadyFrames >= 4 {
                return true
            }

            return false
        }
    }

    public nonisolated static func selectBatchScreenshots(
        _ captured: [BatchScreenshot],
        maxCount: Int = maxBatchScreenshots
    ) -> [ScreenImageAttachment] {
        guard !captured.isEmpty else { return [] }
        let lastIndex = captured.count - 1
        var selected: [BatchScreenshot] = []
        selected.reserveCapacity(captured.count)
        for (idx, item) in captured.enumerated() where !item.jpegData.isEmpty {
            if item.screenChanged || item.commandKind == .inspect || idx == lastIndex {
                selected.append(item)
            }
        }
        guard !selected.isEmpty else { return [] }

        let cap = max(1, maxCount)
        if selected.count > cap {
            if cap == 1 {
                selected = [selected[selected.count - 1]]
            } else {
                var sampled: [BatchScreenshot] = []
                sampled.reserveCapacity(cap)
                var lastPicked = -1
                for slot in 0..<cap {
                    var idx = Int((Double(slot) * Double(selected.count - 1) / Double(cap - 1)).rounded())
                    if slot == cap - 1 {
                        idx = selected.count - 1
                    } else if idx <= lastPicked {
                        idx = min(selected.count - 1, lastPicked + 1)
                    }
                    sampled.append(selected[idx])
                    lastPicked = idx
                }
                selected = sampled
            }
        }

        if selected.count == 1 {
            let only = selected[0]
            return [ScreenImageAttachment(jpegData: only.jpegData, caption: only.caption, pruneMarker: only.pruneMarker)]
        }

        return selected.enumerated().map { idx, item in
            let isFinal = (idx == selected.count - 1)
            let data = isFinal
                ? item.jpegData
                : downscaleIntermediateBatchJPEG(item.jpegData, maxDimension: 768)
            let stepLabel = "[Step \(item.stepIndex) screenshot after: \(item.rawLine)]"
            let caption: String
            if let existing = item.caption?.trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
                caption = "\(stepLabel) \(existing)"
            } else {
                caption = stepLabel
            }
            return ScreenImageAttachment(jpegData: data, caption: caption, pruneMarker: item.pruneMarker)
        }
    }

    private nonisolated static func downscaleIntermediateBatchJPEG(_ data: Data, maxDimension: Int) -> Data {
        guard data.count > 24_000,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return data
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return data
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else {
            return data
        }
        CGImageDestinationAddImage(dest, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.60] as CFDictionary)
        guard CGImageDestinationFinalize(dest), out.length > 0, out.length < data.count else {
            return data
        }
        return out as Data
    }

    // MARK: - Subsystems & Public Surface

    public let state: AppState
    public private(set) var telemetry: TelemetryLogger
    public let vfsMemory: VFSMemoryStore
    public let actionGate: ActionGate
    public let audio: AudioCaptureEngine

    public let appSession: SkydiveAppSession
    public let drawingOverlay: DesktopDrawingOverlay
    public let canvasWindows: DesktopCanvasWindows
    public let inkLayer: InkLayer
    public let accessibilityPresentation: AccessibilityTreePresentation
    public let commandExecutor: CommandExecutor
    public let pointerHover: LocalPointerPassthrough
    public let multiDisplayCoordinator: MultiDisplayCoordinator
    public let thumbnailSource: DisplayThumbnailSource

    public var onToolExecuted: ((ToolExecutionRecord) -> Void)?
    public var onTurnCompleted: ((_ reply: String, _ error: String?) -> Void)?
    /// Optional hook allowing tests to inject deterministic multi-display topologies.
    /// When `nil`, live captures query `DisplayDescriptor.currentOnlineDisplays()`, while synthetic
    /// `env.captureFrame` overrides preserve their exact injected bytes unless this hook is set.
    public var onlineDisplaysProvider: (() -> [DisplayDescriptor])?
    /// Optional hook allowing tests to inject the physical cursor's current display ID
    /// deterministically before frame capture. When `nil`, live captures query
    /// `ScreenCaptureManager.shared.activeDisplayBounds().displayID` (skipped for synthetic test overrides).
    public var physicalCursorDisplayProvider: (() -> CGDirectDisplayID)?
    /// Optional test hook overriding `VirtualInput.currentCursor()` in live OS event mode
    /// so relative-move cursor precedence can be verified deterministically without moving the real cursor.
    internal var liveCursorProvider: (() -> CGPoint)?
    /// Optional test hook intercepting the final `commandExecutor.execute(_:)` dispatch so tests
    /// exercising `postEvents == true` validation never emit real OS mouse/keyboard events.
    internal var executeCommandOverrideForTesting: ((SkydiveAppEvent.Command) async throws -> DesktopInput.CompletedCommand)?

    private struct DisplayTopologyEntry: Equatable {
        let displayID: CGDirectDisplayID
        let bounds: CGRect
    }

    private let config: EnvConfig
    private let auth: AuthProvider
    private let realtime: RealtimeTransport
    private let env: DesktopEnvironment
    /// Maximum LLM turns per user request (`0` = unlimited).
    private let maxContinuationTurns: Int
    /// Safety cap on atomic commands executed within a single LLM response batch.
    private let maxCommandsPerBatch: Int
    /// Maximum screenshots attached per continuation turn (`1` = single final frame at batch end).
    private let batchScreenshotLimit: Int

    public private(set) var speechOnsetSnapshot: SpeechOnsetSnapshot?
    public private(set) var turnDefaultTargetApp: AppIdentity?
    public private(set) var lastCapturedGeometry: DisplayGeometry?
    public private(set) var lastFullScreenGeometry: DisplayGeometry?
    public private(set) var lastMultiDisplayLayout: MultiDisplayLayout?
    public private(set) var lastPointerScreenPoint: CGPoint?
    public private(set) var lastOutboundAnnotatedJPEG: Data?
    /// Thread-safe turn-epoch coordinator allowing off-MainActor sleeps (`performAdaptiveSleep`,
    /// inter-command settle sleeps, post-action settle sleeps) to observe `turnEpoch` and wake
    /// immediately whenever the epoch advances.
    private final class TurnEpochCoordinator: @unchecked Sendable {
        private let lock = NSLock()
        private var _epoch: UInt64 = 0
        private var nextWaiterID: UInt64 = 0
        private var waiters: [UInt64: @Sendable () -> Void] = [:]

        var currentEpoch: UInt64 {
            lock.withLock { _epoch }
        }

        @discardableResult
        func advance() -> UInt64 {
            let (newEpoch, callbacks): (UInt64, [@Sendable () -> Void]) = lock.withLock {
                _epoch &+= 1
                let cbs = Array(waiters.values)
                waiters.removeAll()
                return (_epoch, cbs)
            }
            for cancel in callbacks {
                cancel()
            }
            return newEpoch
        }

        func registerCancelHandler(
            expectedEpoch: UInt64,
            onCancel: @escaping @Sendable () -> Void
        ) -> UInt64? {
            lock.withLock {
                guard _epoch == expectedEpoch else { return nil }
                nextWaiterID &+= 1
                let id = nextWaiterID
                waiters[id] = onCancel
                return id
            }
        }

        func unregisterCancelHandler(_ id: UInt64) {
            lock.withLock {
                _ = waiters.removeValue(forKey: id)
            }
        }
    }

    private var latestFrame: CapturedFrame?
    private var latestBackdropImage: CGImage?
    private var resolvedInkTextContrastByID: [UUID: (color: String?, backgroundColor: String?)] = [:]
    private var inkTextAttachedPIDByID: [UUID: pid_t] = [:]
    internal private(set) var prewarmedFrame: CapturedFrame?
    internal private(set) var lastExternalActionAt: CFAbsoluteTime = 0
    private var activeTurnExecutedExternalAction = false
    private var activeTurnExternalActionDescriptions: [String] = []
    internal private(set) var lastInterruptedActionSummary: String?
    private var currentTurnInputSource: String?
    private var pendingDisplayNotices: [String] = []
    private var lastObservedDisplayTopology: [DisplayTopologyEntry]?
    private var cursorSpeedCancellable: AnyCancellable?
    private var screenParametersCancellable: AnyCancellable?

    private var activeTurnTask: Task<Void, Never>?
    private var activeTurnTaskID: UInt64 = 0
    internal private(set) var speechOnsetTask: Task<CapturedFrame?, Never>?
    private var commandRunnerTask: Task<Void, Never>?
    private var commandRunnerTaskID: UInt64 = 0
    private var finalizeResponseTask: Task<Void, Never>?
    private var finalizeResponseTaskID: UInt64 = 0
    private var pendingCommands: [(rawLine: String, command: SkydiveAppEvent.Command)] = []

    private nonisolated let epochCoordinator = TurnEpochCoordinator()
    private var turnEpoch: UInt64 { epochCoordinator.currentEpoch }
    private var responseInFlight = false
    private var activeTurnAwaitingCompletion = false
    private var hasActiveTurn = false
    private final class VoiceForwardingGate: @unchecked Sendable {
        private let lock = NSLock()
        private var enabled = false
        private var generation: UInt64 = 0

        @discardableResult
        func disableAndAdvance() -> UInt64 {
            lock.withLock {
                enabled = false
                generation &+= 1
                return generation
            }
        }

        @discardableResult
        func beginStart() -> UInt64 {
            lock.withLock {
                enabled = false
                generation &+= 1
                return generation
            }
        }

        @discardableResult
        func enableIfMatching(_ expectedGeneration: UInt64) -> Bool {
            lock.withLock {
                guard generation == expectedGeneration else { return false }
                enabled = true
                return true
            }
        }

        func activeGenerationIfEnabled() -> UInt64? {
            lock.withLock {
                enabled ? generation : nil
            }
        }

        func isCurrent(_ expectedGeneration: UInt64) -> Bool {
            lock.withLock {
                generation == expectedGeneration
            }
        }

        func isEnabled(for expectedGeneration: UInt64) -> Bool {
            lock.withLock {
                enabled && generation == expectedGeneration
            }
        }

        var currentGeneration: UInt64 {
            lock.withLock { generation }
        }
    }

    private var isVoiceLiveActive = false
    private let voiceForwardingGate = VoiceForwardingGate()
    internal var voiceSessionGeneration: UInt64 { voiceForwardingGate.currentGeneration }
    private var stopVoiceTranscriptionTask: Task<Void, Never>?
    private var stepCount = 0
    private var completedModelTurns = 0
    private var turnCommandIndex = 0
    private var transcriptBuffer = ""
    private var latestAssistantReply = ""
    private var turnPromptSentAt: CFAbsoluteTime?
    private var lastRoundTripSeconds: Double?
    private var lastFrameMonotonicSeconds: Double = ProcessInfo.processInfo.systemUptime
    private var loggedSessionStart = false
    private var lastSyncedPictureWidth: Int?
    private var lastSyncedPictureHeight: Int?
    private var lastSyncedPointsPerPixel: Double?
    private var lastSyncedSystemPromptChars: Int = SkydiveSystemPrompt.buildSessionPrompt().count
    private nonisolated let dockPolicyLock = NSLock()
    private nonisolated(unsafe) var allowSystemChromeClicksForTurn = false

    private struct ReplyTurnState {
        var parser = DesktopCommandSyntax.ReplyStreamParser()
        var proseLines: [String] = []
        var visualReplyTexts: [String] = []
        var confirmedSummaries: [String] = []
        var errorDiagnostics: [String] = []
        var executedCommands: [SkydiveAppEvent.Command.Kind] = []
        var executedCommandEntries: [SkydiveAppEvent.Command] = []
        var batchExecutedCount: Int = 0
        var batchScreenshots: [BatchScreenshot] = []
        var lastExecutedCommand: SkydiveAppEvent.Command? = nil
        var lastExecutedCommandAt: CFAbsoluteTime? = nil
        var hadPointerCommandInBatch = false
        var abortedBatchOnError = false
        var awaitingSpotlightVerification = false
        var rapidPressBurstWatchdog = RapidPressBurstWatchdog()
        var consecutiveRapidPressCount: Int = 0
        var rapidPressRunInitialPID: pid_t = 0
        var rapidPressRunInitialReading: RapidPressBurstWatchdog.ThumbnailReading? = nil
        var batchBaselineThumb: [UInt8]? = nil
        var dismissedAnnotationInTurn = false
        var stoppedByControlCommand = false
        var hungUpByControlCommand = false
        var patchBufferLines: [String] = []
        var insidePatchBlock = false
        var patchSummaries: [String] = []
        var receivedTextDelta = false
        var loggedFirstToken = false
        var loggedFirstCommandDispatch = false
        var rawAssistantText = ""

        mutating func reset() {
            let bounds = parser.pictureBounds
            parser = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: bounds)
            proseLines.removeAll()
            visualReplyTexts.removeAll()
            confirmedSummaries.removeAll()
            errorDiagnostics.removeAll()
            executedCommands.removeAll()
            executedCommandEntries.removeAll()
            batchExecutedCount = 0
            batchScreenshots.removeAll()
            lastExecutedCommand = nil
            lastExecutedCommandAt = nil
            hadPointerCommandInBatch = false
            abortedBatchOnError = false
            awaitingSpotlightVerification = false
            rapidPressBurstWatchdog.reset()
            consecutiveRapidPressCount = 0
            rapidPressRunInitialPID = 0
            rapidPressRunInitialReading = nil
            batchBaselineThumb = nil
            dismissedAnnotationInTurn = false
            stoppedByControlCommand = false
            hungUpByControlCommand = false
            patchBufferLines.removeAll()
            insidePatchBlock = false
            patchSummaries.removeAll()
            receivedTextDelta = false
            loggedFirstToken = false
            loggedFirstCommandDispatch = false
            rawAssistantText = ""
        }
    }

    private final class AudioMeterDispatchGate: @unchecked Sendable {
        private let lock = NSLock()
        private var hasDispatched = false
        private var lastRMS: Float = 0.0
        private var lastPeak: Float = 0.0

        func filter(rms rawRMS: Float, peak rawPeak: Float) -> (rms: Float, peak: Float)? {
            lock.lock()
            defer { lock.unlock() }
            if !hasDispatched {
                let qRMS = AudioMeterModel.quantize(rawRMS)
                let qPeak = AudioMeterModel.quantize(rawPeak)
                hasDispatched = true
                lastRMS = qRMS
                lastPeak = qPeak
                return (qRMS, qPeak)
            }
            let decision = AudioMeterModel.evaluateUpdate(
                previousRMS: lastRMS,
                previousPeak: lastPeak,
                rawRMS: rawRMS,
                rawPeak: rawPeak
            )
            guard decision.shouldPublish else {
                return nil
            }
            lastRMS = decision.nextRMS
            lastPeak = decision.nextPeak
            return (decision.nextRMS, decision.nextPeak)
        }

        func reset() {
            lock.lock()
            defer { lock.unlock() }
            hasDispatched = false
            lastRMS = 0.0
            lastPeak = 0.0
        }
    }

    private var replyState = ReplyTurnState()
    private let audioMeterDispatchGate = AudioMeterDispatchGate()

    public var pendingCommandCount: Int { pendingCommands.count }
    public var isCommandRunnerActive: Bool { commandRunnerTask != nil }

    public static func makeDefaultTransport(
        config: EnvConfig,
        auth: AuthProvider,
        telemetry: TelemetryLogger? = nil
    ) -> RealtimeTransport {
        ResponsesVoiceDirectTransport(
            config: config,
            auth: auth,
            telemetry: telemetry ?? .shared
        )
    }

    public init(
        state: AppState,
        config: EnvConfig = .shared,
        realtime: RealtimeTransport? = nil,
        audio: AudioCaptureEngine? = nil,
        telemetry: TelemetryLogger = .shared,
        vfsMemory: VFSMemoryStore? = nil,
        actionGate: ActionGate = .shared,
        environment: DesktopEnvironment = .live,
        maxToolSteps: Int? = nil,
        maxContinuationTurns: Int? = nil,
        maxCommandsPerBatch: Int? = nil,
        maxBatchScreenshots: Int? = nil,
        executorSettings: DesktopInput.Settings = DesktopInput.Settings()
    ) {
        self.state = state
        self.config = config
        let resolvedMaxTurns = maxContinuationTurns ?? maxToolSteps ?? config.maxContinuationTurns
        self.maxContinuationTurns = max(0, resolvedMaxTurns)
        self.maxCommandsPerBatch = max(1, maxCommandsPerBatch ?? config.maxCommandsPerBatch)
        self.batchScreenshotLimit = min(5, max(1, maxBatchScreenshots ?? config.maxBatchScreenshots))
        let auth = AuthProvider(config: config)
        self.auth = auth
        self.realtime = realtime ?? Self.makeDefaultTransport(config: config, auth: auth, telemetry: telemetry)
        self.telemetry = telemetry
        self.actionGate = actionGate
        if let providedVFS = vfsMemory {
            self.vfsMemory = providedVFS
        } else if NSClassFromString("XCTestCase") != nil {
            let tmpDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("skydive-vfs-test-\(UUID().uuidString)", isDirectory: true)
            self.vfsMemory = VFSMemoryStore(rootDirectory: tmpDir)
        } else {
            self.vfsMemory = VFSMemoryStore()
        }
        self.env = environment
        self.audio = audio ?? AudioCaptureEngine()

        self.appSession = SkydiveAppSession()
        self.drawingOverlay = DesktopDrawingOverlay()
        self.canvasWindows = DesktopCanvasWindows()
        self.inkLayer = InkLayer()
        self.accessibilityPresentation = AccessibilityTreePresentation()
        self.pointerHover = LocalPointerPassthrough()
        self.multiDisplayCoordinator = MultiDisplayCoordinator(
            initialDisplayID: CGMainDisplayID(),
            singleDisplayLocked: state.singleDisplayMode,
            lockedDisplayID: state.selectedDisplayID,
            followsDisplays: state.followsDisplays
        )
        self.thumbnailSource = DisplayThumbnailSource()

        var settings = executorSettings
        settings.cursorSpeedPreset = state.cursorSpeedPreset
        if NSClassFromString("XCTestCase") != nil {
            settings.postEvents = false
        }
        let defaultBounds = CGDisplayBounds(CGMainDisplayID())
        let resolvedBounds = defaultBounds.width > 0 ? defaultBounds : CGRect(x: 0, y: 0, width: 1512, height: 982)
        let defaultSpace = DisplayCoordinateSpace(
            frameWidth: Double(max(1, resolvedBounds.width)),
            frameHeight: Double(max(1, resolvedBounds.height)),
            screenBounds: resolvedBounds
        )
        self.commandExecutor = CommandExecutor(
            target: .localMac,
            settings: settings,
            coordinateSpace: defaultSpace,
            physicalMonitor: .shared
        )

        self.state.backendLabel = "Responses Direct (\(config.responsesModel))"
        self.state.voiceHotkeyLabel = config.voiceHotkeyDisplayLabel
        if self.state.phase == .idle {
            self.state.statusText = "就绪 · \(config.voiceHotkeyDisplayLabel) 唤醒"
        }

        self.cursorSpeedCancellable = state.$cursorSpeedPreset
            .dropFirst()
            .sink { [weak self] preset in
                self?.commandExecutor.settings.cursorSpeedPreset = preset
            }

        let thumbSource = self.thumbnailSource
        self.screenParametersCancellable = NotificationCenter.default
            .publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in
                thumbSource.invalidateAll()
                Task { @MainActor [weak self] in
                    self?.lastObservedDisplayTopology = nil
                }
            }

        self.state.onFloatingLabelDismissed = { [weak self] labelID in
            guard let self else { return }
            if labelID.lowercased().hasPrefix("ink_text_") {
                _ = self.inkLayer.removeText(matchingSyncID: labelID)
            } else {
                _ = self.drawingOverlay.removeDrawing(id: labelID)
            }
        }

        self.state.onShapeGroupDismissed = { [weak self] shapeIDs in
            self?.handleShapeGroupDismissed(shapeIDs)
        }

        self.state.onGlassPlatterDismissed = { [weak self] platterID, removedLabelIDs in
            guard let self else { return }
            _ = self.drawingOverlay.removeDrawing(id: platterID)
            for labelID in removedLabelIDs {
                if labelID.lowercased().hasPrefix("ink_text_") {
                    _ = self.inkLayer.removeText(matchingSyncID: labelID)
                } else {
                    _ = self.drawingOverlay.removeDrawing(id: labelID)
                }
            }
        }

        self.state.onGlassPlatterMoved = { [weak self] platterID, newScreenRect, movedLabels in
            guard let self else { return }
            let space = self.commandExecutor.coordinateSpace
            let scaleX = CGFloat(max(1e-6, space.scaleX))
            let scaleY = CGFloat(max(1e-6, space.scaleY))
            let picOrigin = CoordinateResolver.cgPointToFramePixel(newScreenRect.origin, in: space)
            let picRect = CGRect(
                x: picOrigin.x,
                y: picOrigin.y,
                width: newScreenRect.width / scaleX,
                height: newScreenRect.height / scaleY
            )
            _ = self.drawingOverlay.updatePlatterRect(id: platterID, rect: picRect)

            let picW = CGFloat(max(1.0, space.frameWidth))
            let picH = CGFloat(max(1.0, space.frameHeight))
            for moved in movedLabels {
                let picPoint = CGPoint(
                    x: CGFloat(moved.x) * picW,
                    y: CGFloat(moved.y) * picH
                )
                if moved.id.lowercased().hasPrefix("ink_text_") {
                    _ = self.inkLayer.updateTextAnchor(matchingSyncID: moved.id, anchor: picPoint)
                } else {
                    _ = self.drawingOverlay.updateLabelOrigin(id: moved.id, origin: picPoint)
                }
            }
        }

        wireExecutorDelegates()
        wireAudioCallbacks()
    }

    private func wireAudioCallbacks() {
        let gate = self.audioMeterDispatchGate
        self.audio.onAudioLevel = { [weak state] rms, peak in
            guard let filtered = gate.filter(rms: rms, peak: peak) else {
                return
            }
            Task { @MainActor in
                state?.audioMeter.update(rms: filtered.rms, peak: filtered.peak)
            }
        }
        let forwardingGate = self.voiceForwardingGate
        self.audio.onPCMChunk = { [weak self] data in
            guard let self, let generation = forwardingGate.activeGenerationIfEnabled() else {
                return
            }
            let transport = self.realtime
            Task {
                guard forwardingGate.isEnabled(for: generation) else { return }
                await transport.appendAudioPCM16(data)
            }
        }
    }

    private func wireExecutorDelegates() {
        var delegates = CommandExecutor.Delegates()

        delegates.onCursorMoved = { [weak self] point in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lastPointerScreenPoint = point
                self.state.agentCursorVisible = true
                self.state.agentCursorTarget = point
                self.pointerHover.updatePosition(point, overlay: self.drawingOverlay)
            }
        }

        delegates.onCursorClicked = { [weak self] point in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lastPointerScreenPoint = point
                self.state.agentCursorVisible = true
                self.state.agentCursorTarget = point
                self.state.triggerClickRipple(at: point)
            }
        }

        delegates.onCursorAngleChanged = { [weak self] degrees in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.state.agentCursorVisible = true
                self.state.agentCursorAngleDegrees = degrees
                self.pointerHover.updateAngle(degrees)
            }
        }

        delegates.onLeftClickDismissAnnotation = { [weak self] point in
            guard let self else { return false }
            let picPoint = CoordinateResolver.cgPointToFramePixel(point, in: self.commandExecutor.coordinateSpace)
            let activeCanvases = self.canvasWindows.listCanvases()
            if let dismissedInkText = self.inkLayer.dismissTextAt(
                point: picPoint,
                excluding: { entry in
                    activeCanvases.contains { $0.frame.contains(entry.anchor) }
                }
            ) {
                Task { @MainActor [weak self] in
                    self?.resolvedInkTextContrastByID.removeValue(forKey: dismissedInkText.id)
                    self?.inkTextAttachedPIDByID.removeValue(forKey: dismissedInkText.id)
                    self?.syncInkLayerToAppState()
                }
                return true
            }
            let dismissed = self.drawingOverlay.dismissAnnotationAt(point: picPoint, target: .desktop)
            if dismissed {
                Task { @MainActor [weak self] in
                    self?.syncDrawingOverlayToAppState()
                }
            }
            return dismissed
        }

        delegates.onDrawingCommand = { [weak self] command in
            guard let self else { return "Overlay unavailable." }
            let target: DesktopDrawingOverlay.Target = {
                if let cid = command.placement?.canvasID, !cid.isEmpty {
                    return .canvas(cid.lowercased())
                }
                return .desktop
            }()
            let summary = try self.drawingOverlay.apply(command: command, target: target)
            let clearedDesktopInk = (command.kind == .annotationsClear && target == .desktop)
            if clearedDesktopInk {
                self.inkLayer.reset()
                Task { @MainActor [weak self] in
                    self?.state.requestNarrationInterrupt(.clearCommand)
                }
            }
            Task { @MainActor [weak self] in
                if clearedDesktopInk {
                    self?.resolvedInkTextContrastByID.removeAll()
                    self?.inkTextAttachedPIDByID.removeAll()
                }
                self?.syncDrawingOverlayToAppState()
            }
            return summary
        }

        delegates.onCanvasCommand = { [weak self] command in
            guard let self else { return "Canvas manager unavailable." }
            let summary = try self.canvasWindows.handle(command: command)
            Task { @MainActor [weak self] in
                self?.syncCanvasWindowsToAppState()
            }
            return summary
        }

        delegates.onInkCommand = { [weak self] ink in
            guard let self else { return "Ink layer unavailable." }
            let canvasFrames = self.canvasWindows.listCanvases().map(\.frame)
            let summary = try self.inkLayer.execute(ink, canvasFrames: canvasFrames)
            Task { @MainActor [weak self] in
                self?.syncInkLayerToAppState()
            }
            return summary
        }

        delegates.onInspect = { [weak self] in
            guard let self else { return "Inspect unavailable." }
            guard let snapshot = UIElementTreeTransaction().captureFrontmostLive() else {
                return "Accessibility inspection unavailable (permission not granted or no active external app)."
            }
            let rendered = self.accessibilityPresentation.present(snapshot: snapshot)
            self.appSession.recordInspection(
                SkydiveAppSession.Inspection(
                    timestampMonotonic: ProcessInfo.processInfo.systemUptime,
                    summary: rendered,
                    snapshot: snapshot
                )
            )
            return rendered
        }

        delegates.onConfirm = { [weak self] durationMs, point in
            guard let self else { return "Confirm unavailable." }
            let review = try self.appSession.startConfirmReview(durationMs: durationMs, screenPoint: point)
            Task { @MainActor [weak self] in
                self?.state.statusText = "等待确认 (\(Int(durationMs))ms)…"
                self?.state.agentCursorVisible = true
                self?.state.agentCursorTarget = point
            }
            return "Started review countdown (\(Int(review.durationMs))ms) at (\(Int(point.x)),\(Int(point.y)))."
        }

        delegates.onConfirmCancel = { [weak self] in
            guard let self else { return "No pending review." }
            let msg = self.appSession.cancelPendingReview()
            Task { @MainActor [weak self] in
                self?.state.statusText = "已取消确认"
            }
            return msg
        }

        delegates.onTaskCommand = { [weak self] command in
            guard let self else { throw DesktopControlError.noTaskSessionAvailable }
            return try self.appSession.handleTaskCommand(command)
        }

        delegates.onSessionControl = { [weak self] command in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if command.kind == .stop {
                    self.replyState.stoppedByControlCommand = true
                } else if command.kind == .hangup {
                    self.replyState.hungUpByControlCommand = true
                    self.stopVoiceSession()
                }
            }
            return command.kind == .stop ? "Stopped." : "Hung up."
        }

        delegates.checkSafetyPolicy = { [weak self] command, screenPoint in
            guard let self else { return nil }
            if let dockCheck = self.env.dockCheck, command.kind == .click, let pt = screenPoint, dockCheck(pt) {
                return "Target coordinate falls inside the macOS system Dock."
            }
            let allowDock: Bool = self.dockPolicyLock.withLock { self.allowSystemChromeClicksForTurn }
            return SkydiveActions.evaluateSafetyPolicy(
                for: command,
                screenPoint: screenPoint,
                blockDockClicks: self.env.dockCheck == nil && !allowDock
            )
        }

        if let sleepOverride = env.postActionSleep {
            delegates.sleepAsync = sleepOverride
            delegates.pressPacingSleepAsync = sleepOverride
        } else {
            let coordinator = self.epochCoordinator
            delegates.sleepAsync = { nanoseconds in
                let expectedEpoch = coordinator.currentEpoch
                await Self.performAdaptiveSleep(
                    nanoseconds: nanoseconds,
                    expectedEpoch: expectedEpoch,
                    coordinator: coordinator
                )
            }
            delegates.pressPacingSleepAsync = nil
        }

        commandExecutor.delegates = delegates
    }

    @discardableResult
    private func bumpTurnEpoch() -> UInt64 {
        epochCoordinator.advance()
    }

    /// Epoch-aware sleep primitive backed by `Task.sleep`: wakes immediately (< 5ms) when either
    /// the enclosing Swift `Task` is cancelled OR `coordinator` advances past `expectedEpoch`.
    /// Returns `true` if the full duration elapsed without cancellation/epoch change, `false` otherwise.
    private nonisolated static func sleepCheckingEpoch(
        nanoseconds: UInt64,
        expectedEpoch: UInt64,
        coordinator: TurnEpochCoordinator
    ) async -> Bool {
        guard nanoseconds > 0 else {
            return !Task.isCancelled && coordinator.currentEpoch == expectedEpoch
        }
        guard !Task.isCancelled, coordinator.currentEpoch == expectedEpoch else {
            return false
        }

        let sleepTask = Task {
            try await Task.sleep(nanoseconds: nanoseconds)
        }
        guard let token = coordinator.registerCancelHandler(expectedEpoch: expectedEpoch, onCancel: {
            sleepTask.cancel()
        }) else {
            sleepTask.cancel()
            return false
        }

        return await withTaskCancellationHandler {
            defer { coordinator.unregisterCancelHandler(token) }
            do {
                try await sleepTask.value
                return !Task.isCancelled && coordinator.currentEpoch == expectedEpoch
            } catch {
                return false
            }
        } onCancel: {
            sleepTask.cancel()
            coordinator.unregisterCancelHandler(token)
        }
    }

    /// Adaptive app-agnostic sleep used by `CommandExecutor` for `sleep` / `wait` commands:
    /// - Sleeps verbatim for micro-waits (`< 500ms`) so quick animations/focus settle completely.
    /// - For longer waits (`>= 500ms`), polls `EarlyExitWaitDetector` every 100ms using only
    ///   frontmost PID + live `SCStream` 32x20 luma thumbnails so finished transitions return early
    ///   while never exceeding the requested sleep budget.
    /// - Observes both `Task.isCancelled` and `turnEpoch` via `TurnEpochCoordinator` so any
    ///   interrupt or new turn wakes the sleep immediately without leaking across turns.
    private nonisolated static func performAdaptiveSleep(
        nanoseconds: UInt64,
        expectedEpoch: UInt64,
        coordinator: TurnEpochCoordinator
    ) async {
        let isAborted: () -> Bool = {
            Task.isCancelled || coordinator.currentEpoch != expectedEpoch
        }
        guard !isAborted() else { return }

        let requestedMs = Double(nanoseconds) / 1_000_000.0
        guard requestedMs >= EarlyExitWaitDetector.activationThresholdMs else {
            if nanoseconds > 0 {
                _ = await sleepCheckingEpoch(
                    nanoseconds: nanoseconds,
                    expectedEpoch: expectedEpoch,
                    coordinator: coordinator
                )
            }
            return
        }

        let start = CFAbsoluteTimeGetCurrent()
        let basePID = await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        guard !isAborted() else { return }
        let baseThumb = ScreenCaptureManager.shared.latestStreamThumbnail()
        var detector = EarlyExitWaitDetector(baselinePID: basePID, baselineThumb: baseThumb)
        let pollNs = UInt64(EarlyExitWaitDetector.pollIntervalMs * 1_000_000.0)

        while !isAborted() {
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            let remainingMs = requestedMs - elapsedMs
            if remainingMs <= 1.0 {
                break
            }
            let stepNs = min(pollNs, UInt64(remainingMs * 1_000_000.0))
            let completedStep = await sleepCheckingEpoch(
                nanoseconds: stepNs,
                expectedEpoch: expectedEpoch,
                coordinator: coordinator
            )
            guard completedStep, !isAborted() else { break }

            let nowElapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            if nowElapsedMs >= requestedMs {
                break
            }
            let curPID = await MainActor.run {
                NSWorkspace.shared.frontmostApplication?.processIdentifier
            }
            guard !isAborted() else { break }
            let curThumb = ScreenCaptureManager.shared.latestStreamThumbnail()
            if detector.observe(elapsedMs: nowElapsedMs, currentPID: curPID, currentThumb: curThumb) {
                break
            }
        }
    }

    // MARK: - Public Lifecycle & Interaction API

    public func toggleListening() {
        if state.isVoiceActive {
            stopVoiceSession()
        } else {
            startVoiceSession()
        }
    }

    public func toggleMute() {
        guard state.isVoiceActive else { return }
        state.isMuted.toggle()
        audio.setMuted(state.isMuted)
        state.phase = state.isMuted ? .muted : .listening
        state.statusText = state.isMuted ? "已静音" : "正在聆听…"
    }

    public func startVoiceSession() {
        guard !state.isVoiceActive else { return }
        let generation = voiceForwardingGate.beginStart()
        state.lastError = nil
        state.isTextComposing = false
        state.onReleaseFocus?()
        state.isExpanded = true
        state.phase = .listening
        state.isVoiceActive = true
        state.isVoiceDormant = false
        state.isMuted = false
        audioMeterDispatchGate.reset()
        state.statusText = "正在连接语音…"

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.stopVoiceTranscriptionTask?.value
            guard self.voiceForwardingGate.isCurrent(generation) else { return }

            let micOK: Bool
            if let override = self.env.micPermission {
                micOK = await override()
            } else {
                micOK = await SkydivePermissions.requestMicrophoneIfNeeded()
            }
            guard self.voiceForwardingGate.isCurrent(generation) else { return }
            guard micOK else {
                _ = self.voiceForwardingGate.disableAndAdvance()
                self.state.isVoiceActive = false
                self.state.phase = .idle
                self.state.lastError = "麦克风权限未授予"
                return
            }

            do {
                await self.wireRealtimeEvents()
                guard self.voiceForwardingGate.isCurrent(generation) else { return }
                try await self.realtime.connect()
                guard self.voiceForwardingGate.enableIfMatching(generation) else { return }
                if let startOverride = self.env.audioStart {
                    try startOverride()
                } else {
                    try self.audio.start()
                }
                guard self.voiceForwardingGate.isCurrent(generation) else {
                    self.audio.stop()
                    return
                }
                self.isVoiceLiveActive = true
                self.state.phase = .listening
                self.state.statusText = "正在聆听…"
                self.telemetry.logEvent("voice_session_started", fields: [:])
            } catch {
                guard self.voiceForwardingGate.isCurrent(generation) else { return }
                _ = self.voiceForwardingGate.disableAndAdvance()
                self.isVoiceLiveActive = false
                self.state.isVoiceActive = false
                self.state.phase = .idle
                self.state.lastError = error.localizedDescription
                self.telemetry.logEvent("voice_session_error", fields: ["error": error.localizedDescription])
            }
        }
    }

    public func stopVoiceSession() {
        _ = voiceForwardingGate.disableAndAdvance()
        audio.stop()
        audioMeterDispatchGate.reset()
        state.audioMeter.reset()
        isVoiceLiveActive = false
        state.isVoiceActive = false
        state.isVoiceDormant = false
        state.isMuted = false
        let previousStopTask = stopVoiceTranscriptionTask
        let transport = realtime
        stopVoiceTranscriptionTask = Task {
            await previousStopTask?.value
            await transport.stopVoiceTranscription()
        }
        clearDesktopInkTexts()
        if !hasActiveTurn {
            state.phase = .idle
            state.statusText = "就绪 · \(config.voiceHotkeyDisplayLabel) 唤醒"
        }
        telemetry.logEvent("voice_session_stopped", fields: [:])
    }

    public func prewarmAuth() async {
        await auth.prewarm()
    }

    public func interrupt() {
        let wasActive = hasActiveTurn
        _ = handleInterruptedExternalActionsIfNeeded()
        bumpTurnEpoch()
        activeTurnTask?.cancel()
        activeTurnTask = nil
        commandRunnerTask?.cancel()
        commandRunnerTask = nil
        finalizeResponseTask?.cancel()
        finalizeResponseTask = nil
        pendingCommands.removeAll()
        _ = commandExecutor.releaseAllHeldInputs()
        _ = appSession.cancelPendingReview()
        PhysicalInputMonitor.shared.reset()
        responseInFlight = false
        hasActiveTurn = false

        let transport = realtime
        Task { await transport.cancelResponse() }

        state.agentCursorVisible = false
        state.agentCursorAngleDegrees = 0.0
        state.isStreamingAnswer = false
        state.requestNarrationInterrupt(.escapeInterrupt)
        state.phase = state.isVoiceActive ? (state.isMuted ? .muted : .listening) : .idle
        state.statusText = "已中断"

        if wasActive {
            telemetry.finishTurn(status: "interrupted", interrupted: true)
        }

        if activeTurnAwaitingCompletion {
            activeTurnAwaitingCompletion = false
            onTurnCompleted?(latestAssistantReply, "Interrupted")
        }
    }

    public func submitTextPrompt(_ rawText: String) {
        submitPrompt(rawText, source: "text", speechOnset: nil)
    }

    private func submitPrompt(
        _ rawText: String,
        source: String,
        speechOnset: SpeechOnsetSnapshot?
    ) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        state.onReleaseFocus?()
        let invalidatedPrewarmedFrame = interruptActiveTurnSilently()
        let epoch = bumpTurnEpoch()

        state.lastError = nil
        state.streamingAnswer = ""
        state.isStreamingAnswer = false
        state.streamingAnswerIsProse = false
        state.currentTurnHasFormalVisualAnswer = false
        state.requestNarrationInterrupt(source == "voice" ? .newVoiceTurn : .newTask)
        clearDesktopInkTexts()
        state.liveTranscript = trimmed
        state.phase = .thinking
        state.statusText = "正在观察屏幕…"
        hasActiveTurn = true
        activeTurnAwaitingCompletion = true
        stepCount = 0
        completedModelTurns = 0
        turnCommandIndex = 0
        latestAssistantReply = ""
        replyState.reset()
        PhysicalInputMonitor.shared.reset()
        let allowDock = ActionGate.targetsSystemChrome(trimmed)
        dockPolicyLock.withLock { allowSystemChromeClicksForTurn = allowDock }

        let targetApp: AppIdentity
        if let onset = speechOnset {
            targetApp = AppIdentity(name: onset.onsetAppName, bundleID: onset.onsetBundleID, pid: onset.onsetAppPID)
        } else {
            targetApp = currentFrontmostIdentity()
        }
        turnDefaultTargetApp = targetApp

        telemetry.newTurn(source: source, prompt: trimmed, frontmostApp: targetApp.name)
        telemetry.logUserInput(source: source, text: trimmed, isFinal: true)

        activeTurnTaskID &+= 1
        let taskID = activeTurnTaskID
        currentTurnInputSource = source
        let prewarmed = invalidatedPrewarmedFrame
            ? nil
            : (speechOnset?.prewarmedFrame ?? (source == "voice" ? prewarmedFrame : nil))
        activeTurnTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runUserTurn(
                promptText: trimmed,
                source: source,
                epoch: epoch,
                taskID: taskID,
                prewarmedFrame: prewarmed
            )
        }
    }

    public func setTelemetry(_ logger: TelemetryLogger) {
        self.telemetry = logger
    }

    public func resetForNextEvalCase() async {
        interrupt()
        state.resetCanvasAndTransientUI()
        state.agentCursorAngleDegrees = 0.0
        state.streamingAnswer = ""
        state.liveTranscript = ""
        state.lastError = nil
        lastPointerScreenPoint = nil
        drawingOverlay.clearAll()
        inkLayer.reset()
        accessibilityPresentation.reset()
        for c in canvasWindows.listCanvases() {
            _ = try? canvasWindows.handle(
                command: SkydiveAppEvent.Command(
                    kind: .canvas,
                    placement: SkydiveAppEvent.Placement(canvasID: c.id),
                    canvasOperation: .close
                )
            )
        }
        latestFrame = nil
        latestBackdropImage = nil
        resolvedInkTextContrastByID.removeAll()
        inkTextAttachedPIDByID.removeAll()
        prewarmedFrame = nil
        lastExternalActionAt = 0
        activeTurnExecutedExternalAction = false
        activeTurnExternalActionDescriptions.removeAll()
        lastInterruptedActionSummary = nil
        currentTurnInputSource = nil
        lastCapturedGeometry = nil
        lastFullScreenGeometry = nil
        if let direct = realtime as? ResponsesVoiceDirectTransport {
            await direct.responsesClient.resetConversation()
        } else if let responses = realtime as? ResponsesClient {
            await responses.resetConversation()
        }
        await realtime.disconnect()
    }

    public func shutdown() {
        interrupt()
        stopVoiceSession()
        let transport = realtime
        Task { await transport.disconnect() }
    }

    // MARK: - Testing Hooks

    public func wireRealtimeEventsForTesting() async {
        await wireRealtimeEvents()
    }

    public func dispatchEventForTesting(_ event: RealtimeEvent) {
        handleRealtimeEvent(event)
    }

    /// Synchronously executes a single canonical `SkydiveAppEvent.Command` (convenience for tests & diagnostics).
    @discardableResult
    public func executeCommandForTesting(_ command: SkydiveAppEvent.Command) async throws -> DesktopInput.CompletedCommand {
        try await commandExecutor.execute(command)
    }

    @discardableResult
    internal func executeSingleCommandForTesting(_ command: SkydiveAppEvent.Command) async throws -> DesktopInput.CompletedCommand {
        try await executeSingleCommand(command)
    }

    @discardableResult
    internal func captureLatestFrameForTesting(
        forceFresh: Bool = true,
        includeMultiDisplayStrip: Bool = true
    ) async -> CapturedFrame? {
        let frame = await captureLatestFrame(
            forceFresh: forceFresh,
            includeMultiDisplayStrip: includeMultiDisplayStrip
        )
        if let frame {
            updateCoordinateSpace(from: frame)
        }
        return frame
    }

    /// Injects or clears the latest captured frame (and its backdrop image) for deterministic unit tests.
    public func setLatestFrameForTesting(_ frame: CapturedFrame?) {
        setLatestFrame(frame)
    }

    /// Builds a compact description of currently visible annotations & canvases.
    public func buildVisibleOverlayContext() -> String {
        let drawings = drawingOverlay.allDrawings(for: .desktop)
        let canvases = canvasWindows.listCanvases()
        if drawings.isEmpty && canvases.isEmpty {
            return "No active desktop annotations or canvases."
        }
        var lines: [String] = []
        if !drawings.isEmpty {
            lines.append("Desktop annotations (\(drawings.count)): " + drawings.map { "\($0.id):\($0.kind.rawValue)" }.joined(separator: ", "))
        }
        if !canvases.isEmpty {
            lines.append("Active canvases (\(canvases.count)): " + canvases.map(\.id).joined(separator: ", "))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Turn Execution Pipeline

    private func invalidatePrewarmedFrames() {
        prewarmedFrame = nil
        speechOnsetTask?.cancel()
        speechOnsetTask = nil
        if let snap = speechOnsetSnapshot {
            speechOnsetSnapshot = snap.withPrewarmedFrame(nil)
        }
    }

    private func recordExternalOSActionExecuted() {
        lastExternalActionAt = max(lastExternalActionAt, CFAbsoluteTimeGetCurrent())
        invalidatePrewarmedFrames()
    }

    @discardableResult
    private func handleInterruptedExternalActionsIfNeeded() -> Bool {
        guard activeTurnExecutedExternalAction else {
            activeTurnExternalActionDescriptions.removeAll()
            return false
        }
        invalidatePrewarmedFrames()
        let recent = activeTurnExternalActionDescriptions.suffix(5)
        if !recent.isEmpty {
            lastInterruptedActionSummary = recent.joined(separator: ", ")
        }
        activeTurnExecutedExternalAction = false
        activeTurnExternalActionDescriptions.removeAll()
        return true
    }

    private func consumeInterruptedActionSummary() -> String? {
        let summary = lastInterruptedActionSummary
        lastInterruptedActionSummary = nil
        return summary
    }

    @discardableResult
    private func interruptActiveTurnSilently() -> Bool {
        let wasActive = hasActiveTurn
        let invalidatedPrewarmedFrame = handleInterruptedExternalActionsIfNeeded()
        activeTurnTask?.cancel()
        activeTurnTask = nil
        commandRunnerTask?.cancel()
        commandRunnerTask = nil
        finalizeResponseTask?.cancel()
        finalizeResponseTask = nil
        pendingCommands.removeAll()
        _ = commandExecutor.releaseAllHeldInputs()
        responseInFlight = false
        hasActiveTurn = false
        if wasActive {
            telemetry.finishTurn(status: "interrupted", interrupted: true)
        }
        return invalidatedPrewarmedFrame
    }

    private func wireRealtimeEvents() async {
        await realtime.setEventHandler { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleRealtimeEvent(event)
            }
        }
        await realtime.setDormancyHandler { [weak self] dormant in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let effectiveDormant = dormant && self.state.isVoiceActive
                if self.state.isVoiceDormant != effectiveDormant {
                    self.state.isVoiceDormant = effectiveDormant
                }
            }
        }
    }

    private func runUserTurn(
        promptText: String,
        source: String,
        epoch: UInt64,
        taskID: UInt64,
        prewarmedFrame: CapturedFrame? = nil
    ) async {
        defer {
            if activeTurnTaskID == taskID {
                activeTurnTask = nil
            }
        }
        guard !Task.isCancelled, epoch == turnEpoch else { return }

        do {
            await wireRealtimeEvents()
            if await !realtime.connected() {
                try await realtime.connect()
            }
            guard !Task.isCancelled, epoch == turnEpoch else { return }

            let frame: CapturedFrame?
            if let prewarmedFrame, prewarmedFrame.capturedAt >= lastExternalActionAt {
                setLatestFrame(prewarmedFrame)
                frame = prewarmedFrame
            } else {
                if prewarmedFrame != nil {
                    self.prewarmedFrame = nil
                    if let snap = self.speechOnsetSnapshot {
                        self.speechOnsetSnapshot = snap.withPrewarmedFrame(nil)
                    }
                }
                frame = await captureLatestFrame(forceFresh: true)
            }
            guard !Task.isCancelled, epoch == turnEpoch else { return }

            var inputScreenshotName: String? = nil
            if let frame {
                updateCoordinateSpace(from: frame)
                await syncTransportPictureGeometryIfNeeded(from: frame)
                lastFrameMonotonicSeconds = ProcessInfo.processInfo.systemUptime
                appSession.recordPicture(
                    SkydiveAppSession.Picture(
                        width: frame.geometry.imageWidth,
                        height: frame.geometry.imageHeight,
                        displayPointsPerPixel: frame.geometry.screenWidth / Double(max(1, frame.geometry.imageWidth)),
                        capturedAtMonotonic: lastFrameMonotonicSeconds
                    )
                )
                inputScreenshotName = telemetry.saveScreenshot(
                    frame.jpegData,
                    step: 0,
                    action: "input"
                )?.lastPathComponent
            }

            let tier2Header = buildTier2TurnHeader(
                confirmedCommands: [],
                errorDiagnostics: [],
                inputSource: source,
                interruptedActionsSummary: consumeInterruptedActionSummary()
            )
            let combinedUserMessage = """
            \(tier2Header)

            User request:
            \(promptText)
            """

            var wsFields: [String: Any] = ["chars": combinedUserMessage.count]
            if let g = frame?.geometry {
                wsFields["picture_w"] = g.imageWidth
                wsFields["picture_h"] = g.imageHeight
            }
            if let shot = inputScreenshotName {
                wsFields["screenshot"] = shot
            }
            telemetry.logWSEvent(direction: "out", eventType: "turn.input", fields: wsFields)

            turnPromptSentAt = CFAbsoluteTimeGetCurrent()
            responseInFlight = true
            state.phase = .thinking
            state.statusText = "思考中…"

            try await realtime.sendUserText(
                combinedUserMessage,
                attachedJPEG: frame?.jpegData,
                triggerResponse: true
            )
        } catch {
            guard epoch == turnEpoch else { return }
            failActiveTurn(error.localizedDescription)
        }
    }

    // MARK: - Realtime Event Stream Handling

    private func handleRealtimeEvent(_ event: RealtimeEvent) {
        switch event {
        case .connected(let backend):
            state.backendLabel = backend
            if !loggedSessionStart {
                loggedSessionStart = true
                telemetry.logSessionStart(
                    backend: backend,
                    model: config.responsesModel,
                    voiceHotkey: config.voiceHotkeyDisplayLabel
                )
            }
            telemetry.logWSEvent(direction: "in", eventType: "connected", fields: ["backend": backend])

        case .disconnected(let reason):
            telemetry.logWSEvent(direction: "in", eventType: "disconnected", fields: ["reason": reason])
            if state.isVoiceActive || isVoiceLiveActive {
                _ = voiceForwardingGate.disableAndAdvance()
                audio.stop()
                isVoiceLiveActive = false
                state.isVoiceActive = false
                state.isMuted = false
            }
            if hasActiveTurn {
                failActiveTurn("Disconnected: \(reason)")
            } else {
                state.phase = .idle
                state.statusText = "就绪 · \(config.voiceHotkeyDisplayLabel) 唤醒"
            }

        case .speechStarted:
            guard !hasActiveTurn else { return }
            state.requestNarrationInterrupt(.newVoiceTurn)
            state.phase = .listening
            state.statusText = "正在聆听…"
            let front = currentFrontmostIdentity()
            speechOnsetSnapshot = SpeechOnsetSnapshot(
                onsetAppPID: front.pid,
                onsetAppName: front.name,
                onsetBundleID: front.bundleID
            )
            let onsetCaptureStartedAt = CFAbsoluteTimeGetCurrent()
            speechOnsetTask?.cancel()
            speechOnsetTask = Task { @MainActor [weak self] in
                guard let self else { return nil }
                let frame = await self.captureLatestFrame(forceFresh: true)
                guard !Task.isCancelled, onsetCaptureStartedAt >= self.lastExternalActionAt else { return nil }
                self.prewarmedFrame = frame
                if let snap = self.speechOnsetSnapshot {
                    self.speechOnsetSnapshot = snap.withPrewarmedFrame(frame)
                }
                return frame
            }

        case .speechStopped:
            if !hasActiveTurn {
                state.statusText = "转写中…"
            }

        case .userTranscript(let text, let isFinal, let utteranceMetrics):
            if isFinal {
                let finalPrompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !finalPrompt.isEmpty {
                    if hasActiveTurn {
                        let bargeInGuard = ActiveTurnBargeInGuard(
                            minUtterancePeakRMS: config.vadMinUtterancePeakRMS,
                            activeTurnMinPeakRMS: config.vadActiveTurnMinPeakRMS
                        )
                        let decision = bargeInGuard.evaluate(
                            transcript: finalPrompt,
                            utteranceMetrics: utteranceMetrics
                        )
                        if case .ignore(let reason) = decision {
                            var fields: [String: Any] = [
                                "reason": reason,
                                "text_preview": String(finalPrompt.prefix(80)),
                            ]
                            if let metrics = utteranceMetrics {
                                fields["peak_rms"] = (metrics.peakRMS * 10000.0).rounded() / 10000.0
                                fields["mean_rms"] = (metrics.meanRMS * 10000.0).rounded() / 10000.0
                                fields["duration_ms"] = (metrics.speechDurationMs * 10.0).rounded() / 10.0
                            }
                            telemetry.logEvent("voice.barge_in_ignored", fields: fields)
                            return
                        }
                    }
                    transcriptBuffer = text
                    state.liveTranscript = text
                    let onset = speechOnsetSnapshot
                    submitPrompt(finalPrompt, source: "voice", speechOnset: onset)
                } else {
                    telemetry.logEvent(
                        "transcription.empty_completed",
                        fields: [
                            "raw_length": text.count,
                            "had_active_turn": hasActiveTurn,
                        ]
                    )
                    speechOnsetTask?.cancel()
                    speechOnsetTask = nil
                    speechOnsetSnapshot = nil
                    prewarmedFrame = nil
                    transcriptBuffer = ""
                    if !hasActiveTurn {
                        state.liveTranscript = ""
                        state.phase = state.isVoiceActive ? (state.isMuted ? .muted : .listening) : .idle
                        state.statusText = state.isVoiceActive
                            ? (state.isMuted ? "已静音" : "正在聆听…")
                            : "就绪 · \(config.voiceHotkeyDisplayLabel) 唤醒"
                    }
                }
            } else {
                guard !hasActiveTurn else { return }
                transcriptBuffer = text
                state.liveTranscript = text
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && prewarmedFrame == nil && speechOnsetTask == nil {
                    let onsetCaptureStartedAt = CFAbsoluteTimeGetCurrent()
                    speechOnsetTask = Task { @MainActor [weak self] in
                        guard let self else { return nil }
                        let frame = await self.captureLatestFrame(forceFresh: true)
                        guard !Task.isCancelled, onsetCaptureStartedAt >= self.lastExternalActionAt else { return nil }
                        self.prewarmedFrame = frame
                        return frame
                    }
                }
            }

        case .responseCreated:
            responseInFlight = true
            replyState.reset()
            if let sentAt = turnPromptSentAt {
                lastRoundTripSeconds = max(0, CFAbsoluteTimeGetCurrent() - sentAt)
            }
            telemetry.logWSEvent(direction: "in", eventType: "response.created")
            state.phase = .responding
            state.statusText = "响应中…"

        case .assistantTextDelta(let delta):
            guard !delta.isEmpty else { return }
            if !replyState.loggedFirstToken {
                replyState.loggedFirstToken = true
                telemetry.logAssistantFirstToken(delta)
                if let sentAt = turnPromptSentAt {
                    let firstTokenMs = max(0, (CFAbsoluteTimeGetCurrent() - sentAt) * 1000.0)
                    telemetry.logProtocolTiming(
                        stage: "first_token",
                        commandProtocol: "skydive_32",
                        latencyMs: firstTokenMs,
                        schemaPromptChars: lastSyncedSystemPromptChars
                    )
                }
            }
            replyState.receivedTextDelta = true
            replyState.rawAssistantText.append(delta)
            consumeAssistantDelta(delta)

        case .assistantTextDone(let fullText):
            if !replyState.receivedTextDelta && !fullText.isEmpty {
                if !replyState.loggedFirstToken {
                    replyState.loggedFirstToken = true
                    telemetry.logAssistantFirstToken(fullText)
                }
                replyState.receivedTextDelta = true
                replyState.rawAssistantText = fullText
                consumeAssistantDelta(fullText)
            }

        case .responseDone:
            telemetry.logWSEvent(direction: "in", eventType: "response.done")
            finalizeCurrentResponse()

        case .error(let message):
            telemetry.logWSEvent(direction: "in", eventType: "error", fields: ["message": message])
            failActiveTurn(message)
        }
    }

    private func consumeAssistantDelta(_ delta: String) {
        guard !delta.isEmpty else { return }
        let items = replyState.parser.feed(delta)
        handleParsedStreamItems(items)
    }

    private func handleParsedStreamItems(_ items: [DesktopCommandSyntax.StreamItem]) {
        for item in items {
            switch item {
            case .proseLine(let line):
                handleProseOrPatchLine(line)

            case .patchBlock(let block):
                applyVFSPatchBlock(block)

            case .command(let cmd):
                let rawLine = cmd.rawLine ?? cmd.kind.rawValue
                enqueueParsedCommand(cmd, rawLine: rawLine)

            case .error(let rawLine, let err):
                let hint = SkydiveSystemPrompt.errorUsageHint(for: err)
                let diag = "Rejected line '\(rawLine)': \(hint)"
                replyState.errorDiagnostics.append(diag)
                telemetry.logWireParseError(rawLine: rawLine, error: hint)
                telemetry.logEvent("command_parse_error", fields: ["raw": rawLine, "error": hint])
            }
        }
    }

    private func handleProseOrPatchLine(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed == "*** Begin Patch" {
            replyState.insidePatchBlock = true
            replyState.patchBufferLines = [line]
            return
        }
        if replyState.insidePatchBlock {
            replyState.patchBufferLines.append(line)
            if trimmed == "*** End Patch" {
                let block = replyState.patchBufferLines.joined(separator: "\n")
                replyState.insidePatchBlock = false
                replyState.patchBufferLines.removeAll()
                applyVFSPatchBlock(block)
            }
            return
        }

        // Brief natural-language progress narration streams into the auto-fading bottom narration capsule
        // via `AppState.streamingAnswer` / `isStreamingAnswer` (while final visual answers still use `ink text1` or `platter`+`label`).
        // Publish the latest trimmed line in-place so multiple brief progress lines in one turn replace
        // the single-line narration capsule cleanly instead of stacking into a multi-line banner.
        let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLine.isEmpty {
            replyState.proseLines.append(line)
            latestAssistantReply = replyState.proseLines.joined(separator: "\n")
            publishProseNarrationWithBackdropContrast(trimmedLine, isStreaming: true)
        }
    }

    private func publishProseNarrationWithBackdropContrast(_ text: String, isStreaming: Bool) {
        let usesLightPill = BackdropContrastResolver.resolveNarrationUsesLightPill(
            backdropImage: latestBackdropImage
        )
        state.publishProseNarration(text, isStreaming: isStreaming, usesLightPill: usesLightPill)
    }

    private func applyVFSPatchBlock(_ patchText: String) {
        let store = vfsMemory
        let epoch = turnEpoch
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let summary = try await ApplyPatchProcessor.apply(patchText, to: store)
                guard epoch == self.turnEpoch else { return }
                self.replyState.patchSummaries.append(summary.description)
                self.replyState.confirmedSummaries.append(summary.description)
                self.telemetry.logEvent("vfs_patch_applied", fields: ["summary": summary.description])
            } catch {
                guard epoch == self.turnEpoch else { return }
                let msg = error.localizedDescription
                self.replyState.errorDiagnostics.append("apply_patch error: \(msg)")
                self.telemetry.logEvent("vfs_patch_error", fields: ["error": msg])
            }
        }
    }

    private func enqueueParsedCommand(_ command: SkydiveAppEvent.Command, rawLine: String) {
        // Fail-fast: ignore trailing streamed commands from the same response once an earlier command errored.
        if replyState.abortedBatchOnError {
            return
        }
        pendingCommands.append((rawLine: rawLine, command: command))
        if commandRunnerTask == nil {
            let epoch = turnEpoch
            commandRunnerTaskID &+= 1
            let runnerID = commandRunnerTaskID
            commandRunnerTask = Task { @MainActor [weak self] in
                await self?.drainPendingCommands(epoch: epoch, runnerID: runnerID)
            }
        }
    }

    private func drainPendingCommands(epoch: UInt64, runnerID: UInt64) async {
        defer {
            if commandRunnerTaskID == runnerID {
                commandRunnerTask = nil
            }
        }

        while !pendingCommands.isEmpty {
            guard !Task.isCancelled, epoch == turnEpoch else { return }
            let next = pendingCommands.removeFirst()

            if replyState.batchExecutedCount >= maxCommandsPerBatch {
                let skippedCount = pendingCommands.count + 1
                replyState.abortedBatchOnError = true
                replyState.errorDiagnostics.append(
                    "Reached per-batch command limit (\(maxCommandsPerBatch)); skipped \(skippedCount) remaining command(s)."
                )
                pendingCommands.removeAll()
                return
            }

            let cmd = next.command
            let rawLine = next.rawLine

            // Decoupled lightweight inter-command transition pacing (zero screenshot overhead).
            if let prevCmd = replyState.lastExecutedCommand {
                let requiredNs = Self.interCommandSettleNs(
                    previous: prevCmd,
                    next: cmd,
                    activeModifierFlags: commandExecutor.state.activeModifierFlags
                )
                if requiredNs > 0 {
                    let elapsedNs: UInt64
                    if let prevAt = replyState.lastExecutedCommandAt {
                        let deltaSec = max(0, CFAbsoluteTimeGetCurrent() - prevAt)
                        elapsedNs = UInt64(min(Double(UInt64.max), deltaSec * 1_000_000_000.0))
                    } else {
                        elapsedNs = 0
                    }
                    if elapsedNs < requiredNs {
                        let remainingNs = requiredNs - elapsedNs
                        if let customSleep = env.postActionSleep {
                            await customSleep(remainingNs)
                        } else {
                            _ = await Self.sleepCheckingEpoch(
                                nanoseconds: remainingNs,
                                expectedEpoch: epoch,
                                coordinator: epochCoordinator
                            )
                        }
                        guard !Task.isCancelled, epoch == turnEpoch else { return }
                    }
                }
            }

            // Deterministic Spotlight focus verification: before firing trailing keyboard/text commands
            // after `hotkey spotlight` in the same batch, confirm Spotlight's search overlay actually
            // appeared so keystrokes never leak into the foreground app (e.g. terminal).
            if replyState.awaitingSpotlightVerification,
               Self.spotlightGuardedFollowUpCommands.contains(cmd.kind),
               shouldVerifySpotlightFocus() {
                let spotlightVisible = await verifySpotlightOverlayVisible(epoch: epoch)
                guard !Task.isCancelled, epoch == turnEpoch else { return }
                replyState.awaitingSpotlightVerification = false
                if !spotlightVisible {
                    let skippedCount = pendingCommands.count + 1
                    replyState.abortedBatchOnError = true
                    replyState.errorDiagnostics.append(Self.spotlightVerificationFailureDiagnostic)
                    telemetry.logEvent(
                        "spotlight.focus_verification_failed",
                        fields: [
                            "aborted_command": cmd.kind.rawValue,
                            "skipped_commands": skippedCount,
                        ]
                    )
                    pendingCommands.removeAll()
                    return
                }
            } else if replyState.awaitingSpotlightVerification,
                      [.click, .confirm, .stop, .hangup].contains(cmd.kind)
                        || (cmd.kind == .hotkey && cmd.hotkeyName.flatMap(SymbolicHotKey.parse) != .spotlight) {
                replyState.awaitingSpotlightVerification = false
            }

            // Guarded speculative micro-batch watchdog for rapid consecutive unmodified `press` bursts (>= 3 steps).
            let activeModFlags = commandExecutor.state.activeModifierFlags
            let isRapidPressStep = DesktopInput.isRapidUnmodifiedPress(cmd, activeModifierFlags: activeModFlags)
            let frontBefore = currentFrontmostIdentity()
            if isRapidPressStep {
                if replyState.consecutiveRapidPressCount == 0 {
                    replyState.rapidPressRunInitialPID = frontBefore.pid
                    // Capture initial baseline reading on step 1 for live SCStream (zero side effect on
                    // injected test sequences for < 3-step batches).
                    replyState.rapidPressRunInitialReading = (env.streamThumbnail == nil)
                        ? currentWatchdogThumbnailReading()
                        : nil
                }
                let queuedAhead = RapidPressBurstWatchdog.countLeadingRapidUnmodifiedPresses(
                    in: pendingCommands.map(\.command),
                    activeModifierFlags: activeModFlags
                )
                let projectedBurstLength = replyState.consecutiveRapidPressCount + 1 + queuedAhead
                if replyState.rapidPressBurstWatchdog.isActive {
                    if let preAbort = replyState.rapidPressBurstWatchdog.checkPreStepAbort(
                        currentPID: frontBefore.pid,
                        queuedPressCountIncludingCurrent: 1 + queuedAhead
                    ) {
                        abortRapidPressBurst(preAbort, includesCurrentUnfiredCommand: true)
                        return
                    }
                } else if projectedBurstLength >= RapidPressBurstWatchdog.minimumBurstLength {
                    let initialPID = replyState.rapidPressRunInitialPID != 0
                        ? replyState.rapidPressRunInitialPID
                        : frontBefore.pid
                    replyState.rapidPressBurstWatchdog.beginIfNeeded(
                        initialPID: initialPID,
                        initialReading: replyState.rapidPressRunInitialReading ?? currentWatchdogThumbnailReading(),
                        priorExecutedSteps: replyState.consecutiveRapidPressCount
                    )
                    if replyState.consecutiveRapidPressCount > 0,
                       initialPID > 0,
                       frontBefore.pid > 0,
                       frontBefore.pid != initialPID {
                        let decision = RapidPressBurstWatchdog.AbortDecision(
                            reason: .foregroundAppChanged,
                            abortedCount: 1 + queuedAhead,
                            executedInBurst: replyState.consecutiveRapidPressCount,
                            diagnostic: RapidPressBurstWatchdog.diagnosticMessage(
                                reason: .foregroundAppChanged,
                                abortedCount: 1 + queuedAhead
                            )
                        )
                        abortRapidPressBurst(decision, includesCurrentUnfiredCommand: true)
                        return
                    }
                }
            } else {
                replyState.rapidPressBurstWatchdog.reset()
                replyState.consecutiveRapidPressCount = 0
                replyState.rapidPressRunInitialPID = 0
                replyState.rapidPressRunInitialReading = nil
            }

            // Refresh pre-command live SCStream baseline before each rapid unmodified `press` so
            // motion-stabilized early capture compares against the immediately preceding step rather
            // than a stale step-1 baseline from earlier in a multi-key burst.
            if isRapidPressStep,
               env.streamThumbnail == nil,
               env.captureFrame == nil,
               env.captureFrameWithWidth == nil,
               env.postActionSleep == nil {
                replyState.batchBaselineThumb = ScreenCaptureManager.shared.latestStreamThumbnail(
                    for: currentTargetDisplayIDForStream()
                )
            }

            stepCount += 1
            replyState.batchExecutedCount += 1
            turnCommandIndex += 1
            let currentIndex = turnCommandIndex
            let startTime = CFAbsoluteTimeGetCurrent()

            state.phase = .working
            state.statusText = "执行 \(cmd.kind.rawValue)…"
            replyState.executedCommands.append(cmd.kind)
            replyState.executedCommandEntries.append(cmd)
            if !replyState.loggedFirstCommandDispatch {
                replyState.loggedFirstCommandDispatch = true
                if let sentAt = turnPromptSentAt {
                    let dispatchMs = max(0, (CFAbsoluteTimeGetCurrent() - sentAt) * 1000.0)
                    telemetry.logProtocolTiming(
                        stage: "first_command_dispatch",
                        commandProtocol: "skydive_32",
                        latencyMs: dispatchMs,
                        schemaPromptChars: lastSyncedSystemPromptChars,
                        tool: cmd.kind.rawValue
                    )
                }
            }

            let argsJSON = encodeCommandSummaryJSON(cmd)
            let isExternalOSAction = Self.externalOSActionCommands.contains(cmd.kind)
            var recordedExternalActionIndex: Int? = nil

            do {
                if Self.observationRequiringCommands.contains(cmd.kind) && cmd.kind != .confirm && cmd.kind != .confirmCancel {
                    try appSession.ensureNoPendingReview()
                }
                if isExternalOSAction {
                    activeTurnExecutedExternalAction = true
                    activeTurnExternalActionDescriptions.append(Self.compactExternalActionDescription(for: cmd))
                    recordedExternalActionIndex = activeTurnExternalActionDescriptions.count - 1
                }
                let completed = try await executeSingleCommand(cmd)
                guard !Task.isCancelled, epoch == turnEpoch else { return }
                if cmd.kind == .hotkey && cmd.hotkeyName.flatMap(SymbolicHotKey.parse) == .spotlight {
                    replyState.awaitingSpotlightVerification = true
                }
                let durationMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
                replyState.lastExecutedCommand = cmd
                replyState.lastExecutedCommandAt = CFAbsoluteTimeGetCurrent()
                if [.move, .click, .hold].contains(cmd.kind) {
                    replyState.hadPointerCommandInBatch = true
                }
                if completed.dismissedAnnotation {
                    replyState.dismissedAnnotationInTurn = true
                }
                replyState.confirmedSummaries.append("\(cmd.kind.rawValue): \(completed.summary)")

                // Track formal visual on-screen replies (`platter`, `label`, and `ink text1`) for turn completion,
                // narration auto-dismiss dwell selection, conversation notes, EvalRunner, and telemetry.
                let isFormalVisualAnswer = (cmd.kind == .label)
                    || (cmd.kind == .platter)
                    || (cmd.kind == .ink && cmd.ink?.tool == .text1)
                if isFormalVisualAnswer {
                    state.currentTurnHasFormalVisualAnswer = true
                }
                let visualText: String? = {
                    if cmd.kind == .label {
                        return cmd.text?.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    if cmd.kind == .ink, cmd.ink?.tool == .text1 {
                        return cmd.ink?.text?.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    return nil
                }()
                if let visualText, !visualText.isEmpty {
                    replyState.visualReplyTexts.append(visualText)
                    if replyState.proseLines.isEmpty {
                        let merged = replyState.visualReplyTexts.joined(separator: "\n")
                        latestAssistantReply = merged
                        state.streamingAnswerIsProse = false
                        state.streamingAnswer = merged
                    }
                }

                var screenChanged: Bool? = nil
                var postScreenshotName: String? = nil
                // Default (`batchScreenshotLimit == 1`) defers capture strictly to `sendContinuationTurn`
                // after `responseDone`, eliminating SSE streaming races and redundant mid-batch frames.
                // Multi-frame debug mode (`SKYDIVE_MAX_BATCH_SCREENSHOTS > 1`) retains per-step captures.
                if batchScreenshotLimit > 1 {
                    let nextPendingCommand = pendingCommands.first?.command
                    let skipIntermediateCapture = Self.shouldSkipIntermediateCapture(current: cmd, next: nextPendingCommand)
                    let isBatchEndWait = (cmd.kind == .sleep || cmd.kind == .wait) && nextPendingCommand == nil
                    let shouldCapturePostFrame =
                        isBatchEndWait ||
                        (Self.observationRequiringCommands.contains(cmd.kind)
                            && cmd.kind != .sleep && cmd.kind != .wait && cmd.kind != .inspect && cmd.kind != .canvasList
                            && !skipIntermediateCapture)
                    if shouldCapturePostFrame {
                        if !isBatchEndWait {
                            let settleNs = Self.fastPostActionSettleNs
                            if let customSleep = env.postActionSleep {
                                await customSleep(settleNs)
                            } else {
                                _ = await Self.sleepCheckingEpoch(
                                    nanoseconds: settleNs,
                                    expectedEpoch: epoch,
                                    coordinator: epochCoordinator
                                )
                            }
                            guard !Task.isCancelled, epoch == turnEpoch else { return }
                        }
                        let postFrame = await captureLatestFrame(forceFresh: true)
                        guard !Task.isCancelled, epoch == turnEpoch else { return }
                        if let postFrame {
                            updateCoordinateSpace(from: postFrame)
                            lastFrameMonotonicSeconds = ProcessInfo.processInfo.systemUptime
                            let changed: Bool
                            if let lumaOverride = env.lumaChanged {
                                changed = await lumaOverride()
                            } else {
                                changed = true
                            }
                            guard !Task.isCancelled, epoch == turnEpoch else { return }
                            screenChanged = changed
                            var outboundJPEG = postFrame.jpegData
                            if config.pointerMarkerEnabled,
                               let ptrScreen = lastPointerScreenPoint,
                               [.move, .click, .hold].contains(cmd.kind) {
                                let imgPt = postFrame.geometry.toImage(
                                    screenX: Double(ptrScreen.x),
                                    screenY: Double(ptrScreen.y)
                                )
                                if let annotated = PointerMarkerAnnotator.annotate(
                                    cgImage: postFrame.cgImage,
                                    imagePoint: imgPt
                                ) {
                                    outboundJPEG = annotated
                                    lastOutboundAnnotatedJPEG = annotated
                                }
                            }
                            postScreenshotName = telemetry.saveScreenshot(
                                outboundJPEG,
                                step: stepCount,
                                action: cmd.kind.rawValue
                            )?.lastPathComponent
                            replyState.batchScreenshots.append(
                                BatchScreenshot(
                                    stepIndex: stepCount,
                                    rawLine: rawLine,
                                    commandKind: cmd.kind,
                                    jpegData: outboundJPEG,
                                    screenChanged: changed
                                )
                            )
                        }
                    }
                }

                let frontAfter = currentFrontmostIdentity()
                let record = ToolExecutionRecord(
                    index: currentIndex,
                    name: cmd.kind.rawValue,
                    argumentsJSON: argsJSON,
                    ok: true,
                    durationMs: durationMs,
                    screenChanged: screenChanged,
                    noEffect: screenChanged == false,
                    appSwitchedUnexpectedly: false,
                    frontmostApp: frontAfter.name,
                    error: nil
                )
                onToolExecuted?(record)
                let loggedScreenPoint: CGPoint? = [.move, .click, .hold, .confirm].contains(cmd.kind)
                    ? lastPointerScreenPoint
                    : nil
                telemetry.logToolCall(
                    step: stepCount,
                    tool: cmd.kind.rawValue,
                    ok: true,
                    durationMs: durationMs,
                    frontmostApp: frontAfter.name,
                    screenChanged: screenChanged,
                    screenshot: postScreenshotName,
                    rawLine: rawLine,
                    argsJSON: argsJSON,
                    screenPoint: loggedScreenPoint
                )

                if cmd.kind == .stop || cmd.kind == .hangup {
                    pendingCommands.removeAll()
                    return
                }

                // Post-step micro-batch watchdog check (Tier 1 PID change + Tier 2 2-consecutive-no-ops).
                if isRapidPressStep {
                    replyState.consecutiveRapidPressCount += 1
                    if replyState.rapidPressBurstWatchdog.isActive {
                        let remainingRapidPress = RapidPressBurstWatchdog.countLeadingRapidUnmodifiedPresses(
                            in: pendingCommands.map(\.command),
                            activeModifierFlags: commandExecutor.state.activeModifierFlags
                        )
                        if let abortDecision = replyState.rapidPressBurstWatchdog.recordExecutedStep(
                            currentPID: frontAfter.pid,
                            reading: currentWatchdogThumbnailReading(),
                            stepStartedAt: startTime,
                            remainingQueuedPressCount: remainingRapidPress
                        ) {
                            abortRapidPressBurst(abortDecision)
                            return
                        }
                    }
                }
            } catch {
                guard !Task.isCancelled, epoch == turnEpoch else { return }
                if let idx = recordedExternalActionIndex, idx < activeTurnExternalActionDescriptions.count {
                    activeTurnExternalActionDescriptions.remove(at: idx)
                    if activeTurnExternalActionDescriptions.isEmpty {
                        activeTurnExecutedExternalAction = false
                    }
                }
                let durationMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
                let hint: String
                if let controlError = error as? DesktopControlError {
                    hint = SkydiveSystemPrompt.errorUsageHint(for: controlError)
                } else {
                    hint = error.localizedDescription
                }
                replyState.errorDiagnostics.append("\(cmd.kind.rawValue): \(hint)")

                let frontAfter = currentFrontmostIdentity()
                let record = ToolExecutionRecord(
                    index: currentIndex,
                    name: cmd.kind.rawValue,
                    argumentsJSON: argsJSON,
                    ok: false,
                    durationMs: durationMs,
                    screenChanged: nil,
                    noEffect: false,
                    appSwitchedUnexpectedly: false,
                    frontmostApp: frontAfter.name,
                    error: hint
                )
                onToolExecuted?(record)
                let loggedScreenPoint: CGPoint? = [.move, .click, .hold, .confirm].contains(cmd.kind)
                    ? lastPointerScreenPoint
                    : nil
                telemetry.logToolCall(
                    step: stepCount,
                    tool: cmd.kind.rawValue,
                    ok: false,
                    durationMs: durationMs,
                    frontmostApp: frontAfter.name,
                    screenChanged: nil,
                    screenshot: nil,
                    error: hint,
                    rawLine: rawLine,
                    argsJSON: argsJSON,
                    screenPoint: loggedScreenPoint
                )
                _ = frontBefore
                // Fail-fast: abort remaining queued commands in this open-loop batch so subsequent
                // keystrokes/clicks don't run blindly against an unexpected/failed UI state.
                replyState.abortedBatchOnError = true
                if !pendingCommands.isEmpty {
                    let skippedCount = pendingCommands.count
                    replyState.errorDiagnostics.append(
                        "Aborted \(skippedCount) remaining queued command(s) after \(cmd.kind.rawValue) error."
                    )
                    pendingCommands.removeAll()
                }
                return
            }
        }
    }

    private func currentTargetDisplayIDForStream() -> CGDirectDisplayID? {
        if state.singleDisplayMode, let selected = state.selectedDisplayID, selected != 0 {
            return selected
        }
        let fence = multiDisplayCoordinator.snapshot()
        if fence.holdingDisplaySwitchFrames, let pending = fence.pendingDisplayID, pending != 0 {
            return pending
        }
        if let lastID = lastCapturedGeometry?.displayID, lastID != 0 {
            return lastID
        }
        return fence.activeDisplayID != 0 ? fence.activeDisplayID : nil
    }

    private func currentWatchdogThumbnailReading() -> RapidPressBurstWatchdog.ThumbnailReading? {
        if let injected = env.streamThumbnail {
            guard let thumb = injected() else { return nil }
            return RapidPressBurstWatchdog.ThumbnailReading(thumbnail: thumb, sequence: nil)
        }
        let hasMockOverrides = env.captureFrame != nil
            || env.captureFrameWithWidth != nil
            || env.postActionSleep != nil
            || env.pressKeysAction != nil
        guard !hasMockOverrides else { return nil }
        guard let sample = ScreenCaptureManager.shared.latestStreamThumbnailSample(
            for: currentTargetDisplayIDForStream()
        ) else {
            return nil
        }
        return RapidPressBurstWatchdog.ThumbnailReading(
            thumbnail: sample.thumbnail,
            sequence: sample.sequence,
            timestamp: sample.timestamp
        )
    }

    private func abortRapidPressBurst(
        _ decision: RapidPressBurstWatchdog.AbortDecision,
        includesCurrentUnfiredCommand: Bool = false
    ) {
        let droppedPending = pendingCommands.count + (includesCurrentUnfiredCommand ? 1 : 0)
        let effectiveAbortedCount = max(decision.abortedCount, droppedPending)
        let diagnostic = RapidPressBurstWatchdog.diagnosticMessage(
            reason: decision.reason,
            abortedCount: effectiveAbortedCount
        )
        replyState.abortedBatchOnError = true
        replyState.errorDiagnostics.append(diagnostic)
        telemetry.logEvent(
            "rapid_press_burst.aborted",
            fields: [
                "reason": decision.reason.rawValue,
                "aborted_steps": effectiveAbortedCount,
                "executed_steps": decision.executedInBurst,
            ]
        )
        pendingCommands.removeAll()
    }

    private func performPostActionSettleBeforeContinuation(epoch: UInt64) async {
        let isRapidKeyboard = Self.isRapidKeyboardContinuation(
            executedCommands: replyState.executedCommandEntries,
            activeModifierFlags: commandExecutor.state.activeModifierFlags
        )
        if isRapidKeyboard {
            let hasTestOverrideWithoutStreamHook = (env.streamThumbnail == nil) && (
                env.captureFrame != nil
                || env.captureFrameWithWidth != nil
                || env.postActionSleep != nil
            )
            if !hasTestOverrideWithoutStreamHook {
                let coordinator = self.epochCoordinator
                let sleepFn: @Sendable (UInt64) async -> Bool
                if let customSleep = env.postActionSleep {
                    sleepFn = { ns in
                        await customSleep(ns)
                        return !Task.isCancelled && coordinator.currentEpoch == epoch
                    }
                } else {
                    sleepFn = { ns in
                        await Self.sleepCheckingEpoch(
                            nanoseconds: ns,
                            expectedEpoch: epoch,
                            coordinator: coordinator
                        )
                    }
                }

                let outcome: ScreenCaptureManager.MotionStabilizationOutcome
                if let injectedThumb = env.streamThumbnail {
                    outcome = await ScreenCaptureManager.waitForMotionStabilization(
                        baselineThumb: nil,
                        sampleThumbnail: injectedThumb,
                        nowMs: nil,
                        isCancelled: {
                            Task.isCancelled || coordinator.currentEpoch != epoch
                        },
                        sleepNs: sleepFn
                    )
                } else {
                    outcome = await ScreenCaptureManager.shared.waitForMotionStabilization(
                        targetDisplayID: currentTargetDisplayIDForStream(),
                        baselineThumb: replyState.batchBaselineThumb,
                        isCancelled: {
                            Task.isCancelled || coordinator.currentEpoch != epoch
                        },
                        sleepNs: sleepFn
                    )
                }

                if outcome.reason != .unavailable {
                    telemetry.logEvent(
                        "capture.motion_stabilized_settle",
                        fields: [
                            "reason": outcome.reason.rawValue,
                            "elapsed_ms": Int(outcome.elapsedMs.rounded()),
                            "polls": outcome.polls,
                            "saw_motion": outcome.sawMotion,
                        ]
                    )
                    return
                }
            }
        }

        let settleNs = Self.fastPostActionSettleNs
        if let customSleep = env.postActionSleep {
            await customSleep(settleNs)
        } else {
            _ = await Self.sleepCheckingEpoch(
                nanoseconds: settleNs,
                expectedEpoch: epoch,
                coordinator: epochCoordinator
            )
        }
    }

    private func shouldVerifySpotlightFocus() -> Bool {
        if env.isSpotlightVisible != nil {
            return true
        }
        return commandExecutor.settings.postEvents
            && env.symbolicShortcut == nil
            && env.postActionSleep == nil
            && env.testTool == nil
            && executeCommandOverrideForTesting == nil
    }

    private func verifySpotlightOverlayVisible(epoch: UInt64) async -> Bool {
        let checkVisible: @Sendable () -> Bool = env.isSpotlightVisible ?? {
            Self.isSpotlightOverlayVisibleLive()
        }
        let pollIntervalNs = Self.spotlightVerificationPollIntervalNs
        let maxIntervals = max(1, Int(Self.spotlightVerificationTimeoutNs / pollIntervalNs))
        for attempt in 0...maxIntervals {
            guard !Task.isCancelled, epoch == turnEpoch else { return false }
            if checkVisible() {
                return true
            }
            if attempt < maxIntervals {
                if let customSleep = env.postActionSleep {
                    await customSleep(pollIntervalNs)
                } else {
                    let completed = await Self.sleepCheckingEpoch(
                        nanoseconds: pollIntervalNs,
                        expectedEpoch: epoch,
                        coordinator: epochCoordinator
                    )
                    if !completed {
                        return false
                    }
                }
            }
        }
        return false
    }

    private func executeSingleCommand(_ command: SkydiveAppEvent.Command) async throws -> DesktopInput.CompletedCommand {
        if let interruptReason = env.interruptCheck?() {
            throw DesktopControlError.userInputConflict(interruptReason)
        }
        let isExternalOSAction = Self.externalOSActionCommands.contains(command.kind)
        if isExternalOSAction {
            recordExternalOSActionExecuted()
        }
        let result = try await performSingleCommandExecution(command)
        if isExternalOSAction {
            recordExternalOSActionExecuted()
        }
        return result
    }

    private func performSingleCommandExecution(_ command: SkydiveAppEvent.Command) async throws -> DesktopInput.CompletedCommand {
        // Check injected test overrides on `DesktopEnvironment` first when present
        if let testTool = env.testTool {
            var hookArgs: [String: Any] = ["kind": command.kind.rawValue]
            if let raw = command.rawLine { hookArgs["rawLine"] = raw }
            if let id = command.placement?.id { hookArgs["id"] = id }
            if let text = command.text { hookArgs["text"] = text }
            if let key = command.keyToken { hookArgs["key"] = key }
            if let pt = command.point {
                hookArgs["x"] = pt.x
                hookArgs["y"] = pt.y
            }
            if let result = await testTool(command.kind.rawValue, hookArgs) {
                let ok = (result["ok"] as? Bool) ?? true
                let summary: String
                if let explicit = result["summary"] as? String {
                    summary = explicit
                } else if let executed = result["executed"] as? String {
                    summary = "Executed \(executed)."
                } else {
                    summary = "Executed \(command.kind.rawValue)."
                }
                if !ok {
                    throw DesktopControlError.invalidCommandArgument(summary)
                }
                return DesktopInput.CompletedCommand(command: command, summary: summary)
            }
        }

        let fenceBeforeAutoCapture = multiDisplayCoordinator.snapshot()
        if (command.kind == .move || command.kind == .click),
           lastCapturedGeometry == nil,
           !fenceBeforeAutoCapture.holdingDisplaySwitchFrames,
           let frame = await captureLatestFrame(forceFresh: false) {
            updateCoordinateSpace(from: frame)
        }

        // Validate frame generation & display-switch fence before pointer/display-targeted commands.
        let pointerDisplayCommands: Set<SkydiveAppEvent.Command.Kind> = [.move, .click, .hold, .scroll, .confirm]
        if pointerDisplayCommands.contains(command.kind) {
            let fence = multiDisplayCoordinator.snapshot()
            let isMultiDisplay = (lastMultiDisplayLayout?.isMultiDisplay == true)
            if isMultiDisplay || fence.holdingDisplaySwitchFrames {
                let hasCurrentPicture = (latestFrame != nil || lastCapturedGeometry != nil)
                let frameGen: UInt64? = latestFrame.flatMap { $0.frameGeneration != 0 ? $0.frameGeneration : nil }
                do {
                    try multiDisplayCoordinator.validateCommand(
                        frameGeneration: frameGen,
                        hasCurrentPicture: hasCurrentPicture
                    )
                } catch let err as StaleDisplayInputError {
                    throw mapStaleDisplayInputError(err)
                }
            }
        }

        // Guard relative moves against peeking and out-of-display destinations.
        var effectiveCommand = command
        if effectiveCommand.kind == .move,
           let pt = effectiveCommand.point,
           pt.relativeX || pt.relativeY {
            if multiDisplayCoordinator.snapshot().isPeekingDisplay {
                throw mapStaleDisplayInputError(.pointerOutsideActiveDisplay)
            }
            let onlineDisplayBounds: [CGRect] = {
                if let layout = lastMultiDisplayLayout, layout.isMultiDisplay, !layout.thumbnails.isEmpty {
                    return layout.thumbnails.map(\.desktopBounds)
                }
                if let customProvider = onlineDisplaysProvider {
                    let bounds = customProvider().map(\.bounds)
                    if !bounds.isEmpty { return bounds }
                }
                if !(env.captureFrame != nil || env.captureFrameWithWidth != nil) {
                    let bounds = DisplayDescriptor.currentOnlineDisplays().map(\.bounds)
                    if !bounds.isEmpty { return bounds }
                }
                return []
            }()
            if !onlineDisplayBounds.isEmpty {
                let space = lastCapturedGeometry.map(DisplayCoordinateSpace.init(geometry:)) ?? commandExecutor.coordinateSpace
                let activeBounds = space.screenBounds.standardized
                let currentCursor: CGPoint = {
                    if commandExecutor.settings.postEvents,
                       env.moveAction == nil,
                       env.moveActionWithSpeed == nil {
                        return liveCursorProvider?() ?? VirtualInput.currentCursor()
                    }
                    return lastPointerScreenPoint ?? commandExecutor.state.cursorPosition
                }()
                let spec = pt.toCoordinateSpec()
                let rawX: Double
                switch spec.x {
                case .pixel(let px):
                    rawX = Double(activeBounds.origin.x) + px * space.scaleX
                case .normalized(let nx):
                    rawX = Double(activeBounds.origin.x) + nx * Double(activeBounds.width)
                case .relative(let dx):
                    rawX = Double(currentCursor.x) + dx * space.scaleX
                }
                let rawY: Double
                switch spec.y {
                case .pixel(let py):
                    rawY = Double(activeBounds.origin.y) + py * space.scaleY
                case .normalized(let ny):
                    rawY = Double(activeBounds.origin.y) + ny * Double(activeBounds.height)
                case .relative(let dy):
                    rawY = Double(currentCursor.y) + dy * space.scaleY
                }
                let targetPoint = CGPoint(x: rawX, y: rawY)
                do {
                    try multiDisplayCoordinator.validateRelativeMove(
                        currentCursorPoint: currentCursor,
                        activeDisplayBounds: activeBounds,
                        targetPoint: targetPoint,
                        onlineDisplayBounds: onlineDisplayBounds
                    )
                } catch let err as StaleDisplayInputError {
                    throw mapStaleDisplayInputError(err)
                }
            }
        }

        // Multi-display Peek / Commit pointer routing (thumbnail strip vs focused main view).
        if let layout = lastMultiDisplayLayout, layout.isMultiDisplay {
            let hasHeld = hasAnyHeldInputs()
            if effectiveCommand.kind == .move,
               let pt = effectiveCommand.point,
               let compositePoint = resolveCompositePicturePoint(pt, layout: layout) {
                let hit = layout.hitTest(compositePoint: compositePoint)
                let decision = multiDisplayCoordinator.routeMove(
                    compositePoint: compositePoint,
                    hitRegion: hit,
                    hasHeldInputs: hasHeld
                )
                switch decision {
                case .moveThumbnailPointer(let displayID, _):
                    state.isPeekingDisplay = multiDisplayCoordinator.snapshot().isPeekingDisplay
                    return DesktopInput.CompletedCommand(
                        command: effectiveCommand,
                        summary: "Hovered display \(displayID) thumbnail without moving real cursor."
                    )
                case .moveRealCursor(_, let localPoint, let committedSwitch, let releaseHeld, let notice):
                    if releaseHeld {
                        _ = try? await commandExecutor.execute(SkydiveAppEvent.Command(kind: .release))
                    }
                    if let notice, !notice.isEmpty {
                        pendingDisplayNotices.append(notice)
                    }
                    if committedSwitch {
                        state.isPeekingDisplay = false
                    }
                    effectiveCommand = effectiveCommand.withPoint(
                        SkydiveAppEvent.Point(
                            x: Double(localPoint.x),
                            y: Double(localPoint.y),
                            relativeX: false,
                            relativeY: false
                        )
                    )
                case .reject(let err):
                    throw mapStaleDisplayInputError(err)
                }
            } else if effectiveCommand.kind == .click {
                let clickDecision = multiDisplayCoordinator.routeClick(hasHeldInputs: hasHeld)
                switch clickDecision {
                case .peekDisplay(let targetDisplayID, _, let releaseHeld, let notice):
                    if releaseHeld {
                        _ = try? await commandExecutor.execute(SkydiveAppEvent.Command(kind: .release))
                    }
                    if let notice, !notice.isEmpty {
                        pendingDisplayNotices.append(notice)
                    }
                    state.isPeekingDisplay = true
                    return DesktopInput.CompletedCommand(
                        command: effectiveCommand,
                        summary: notice ?? "Peeking display \(targetDisplayID) without moving the real cursor."
                    )
                case .clickRealCursor:
                    break
                case .reject(let err):
                    throw mapStaleDisplayInputError(err)
                }
            }
        }

        if effectiveCommand.kind == .move, (env.moveActionWithSpeed != nil || env.moveAction != nil) {
            let space = lastCapturedGeometry.map(DisplayCoordinateSpace.init(geometry:)) ?? commandExecutor.coordinateSpace
            let screenPt: CGPoint
            if let pt = effectiveCommand.point {
                screenPt = CoordinateResolver.resolve(
                    pt.toCoordinateSpec(),
                    in: space,
                    currentCursor: lastPointerScreenPoint
                )
            } else {
                screenPt = lastPointerScreenPoint ?? .zero
            }
            lastPointerScreenPoint = screenPt
            state.agentCursorVisible = true
            state.agentCursorTarget = screenPt
            let explicitSpeed: Double? = {
                if case .pointsPerSecond(let v) = effectiveCommand.moveSpeed { return v }
                return nil
            }()
            if let hook = env.moveActionWithSpeed {
                await hook(screenPt, explicitSpeed)
            } else if let hook = env.moveAction {
                await hook(screenPt)
            }
            return DesktopInput.CompletedCommand(command: effectiveCommand, summary: "Moved pointer to (\(Int(screenPt.x)),\(Int(screenPt.y))).")
        }

        if effectiveCommand.kind == .click, let clickHook = env.clickAction {
            let space = lastCapturedGeometry.map(DisplayCoordinateSpace.init(geometry:)) ?? commandExecutor.coordinateSpace
            let screenPt: CGPoint
            if let pt = effectiveCommand.point {
                screenPt = CoordinateResolver.resolve(
                    pt.toCoordinateSpec(),
                    in: space,
                    currentCursor: lastPointerScreenPoint
                )
            } else {
                screenPt = lastPointerScreenPoint ?? .zero
            }
            if let block = commandExecutor.delegates.checkSafetyPolicy?(effectiveCommand, screenPt) {
                throw DesktopControlError.invalidCommandArgument(block)
            }
            lastPointerScreenPoint = screenPt
            state.agentCursorVisible = true
            state.agentCursorTarget = screenPt
            let btn = (effectiveCommand.button ?? .left).rawValue
            let count = effectiveCommand.clickCount ?? 1
            await clickHook(screenPt, btn, count, [])
            return DesktopInput.CompletedCommand(command: effectiveCommand, summary: "Clicked \(btn) at (\(Int(screenPt.x)),\(Int(screenPt.y))).")
        }

        if effectiveCommand.kind == .text, let textHook = env.textAction, let txt = effectiveCommand.text {
            let res = await textHook(txt)
            if !res.ok {
                throw DesktopControlError.invalidCommandArgument(res.error ?? "Text entry failed.")
            }
            return DesktopInput.CompletedCommand(command: effectiveCommand, summary: "Typed \(txt.count) characters.")
        }

        if effectiveCommand.kind == .press, let pressHook = env.pressKeysAction, let token = effectiveCommand.keyToken {
            let ok = await pressHook(token, 1)
            if !ok {
                throw DesktopControlError.invalidCommandArgument("Key press failed for '\(token)'.")
            }
            return DesktopInput.CompletedCommand(command: effectiveCommand, summary: "Pressed \(token).")
        }

        if effectiveCommand.kind == .scroll, let scrollHook = env.scrollAction {
            let dy = effectiveCommand.scrollDY ?? 0
            let dx = effectiveCommand.scrollDX ?? 0
            await scrollHook(lastPointerScreenPoint, dx, dy)
            return DesktopInput.CompletedCommand(command: effectiveCommand, summary: "Scrolled dy=\(dy), dx=\(dx).")
        }

        if effectiveCommand.kind == .hotkey, let shortcutHook = env.symbolicShortcut, let name = effectiveCommand.hotkeyName {
            let res = await shortcutHook(name)
            if !res.ok {
                throw DesktopControlError.executionFailed(res.detail)
            }
            return DesktopInput.CompletedCommand(command: effectiveCommand, summary: res.detail)
        }

        if let executeOverride = executeCommandOverrideForTesting {
            return try await executeOverride(effectiveCommand)
        }
        return try await commandExecutor.execute(effectiveCommand)
    }

    private func finalizeCurrentResponse() {
        let trailing = replyState.parser.finish()
        handleParsedStreamItems(trailing)
        if state.isStreamingAnswer {
            state.isStreamingAnswer = false
        }

        let rawOutput = replyState.rawAssistantText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rawOutput.isEmpty {
            telemetry.logAssistantRawWire(rawOutput)
        }
        let proseReply = replyState.proseLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !proseReply.isEmpty {
            telemetry.logAssistantReply(proseReply)
        } else if !rawOutput.isEmpty {
            telemetry.logAssistantReply(rawOutput)
        }

        let epoch = turnEpoch
        finalizeResponseTask?.cancel()
        finalizeResponseTaskID &+= 1
        let finalizeID = finalizeResponseTaskID
        finalizeResponseTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.finalizeResponseTaskID == finalizeID {
                    self.finalizeResponseTask = nil
                }
            }
            if let runner = self.commandRunnerTask {
                await runner.value
            }
            guard !Task.isCancelled, epoch == self.turnEpoch else { return }

            self.responseInFlight = false
            self.completedModelTurns += 1
            let needsContinuation = self.shouldContinueAfterResponse()
            let withinTurnLimit = (self.maxContinuationTurns == 0) || (self.completedModelTurns < self.maxContinuationTurns)
            if needsContinuation && withinTurnLimit {
                await self.sendContinuationTurn(epoch: epoch)
            } else if needsContinuation {
                let notice = "已连续执行 \(self.completedModelTurns) 轮并暂停，如需继续请说“继续”。"
                self.telemetry.logEvent(
                    "turn.continuation_limit_reached",
                    fields: [
                        "completed_turns": self.completedModelTurns,
                        "max_turns": self.maxContinuationTurns,
                        "atomic_steps": self.stepCount,
                    ]
                )
                let existing = self.latestAssistantReply.trimmingCharacters(in: .whitespacesAndNewlines)
                let combined = existing.isEmpty ? notice : "\(existing)\n\n\(notice)"
                self.latestAssistantReply = combined
                self.publishProseNarrationWithBackdropContrast(combined, isStreaming: false)
                self.completeActiveTurn(statusOverride: "已连续执行 \(self.completedModelTurns) 轮并暂停")
            } else {
                self.completeActiveTurn()
            }
        }
    }

    private func shouldContinueAfterResponse() -> Bool {
        if replyState.stoppedByControlCommand || replyState.hungUpByControlCommand {
            return false
        }
        if !replyState.errorDiagnostics.isEmpty {
            return true
        }
        if replyState.executedCommands.contains(where: { Self.observationRequiringCommands.contains($0) }) {
            return true
        }
        if !replyState.visualReplyTexts.isEmpty {
            return false
        }
        if !replyState.executedCommands.isEmpty
            && replyState.proseLines.isEmpty
            && !replyState.executedCommands.contains(.taskFinish) {
            return true
        }
        return false
    }

    /// Periodic refresh cadence (in completed model turns) for re-attaching the multi-display
    /// thumbnail strip during rapid single-display continuations.
    public nonisolated static let continuationMultiDisplayStripRefreshInterval: Int = 6

    /// Determines whether a continuation turn should compose the bottom multi-display thumbnail strip.
    /// Returns `true` during display switches, peeking, pending display notices, or periodic refresh
    /// turns; returns `false` on ordinary rapid single-display continuations to save vision tokens.
    public nonisolated static func shouldIncludeMultiDisplayStripOnContinuation(
        completedModelTurns: Int,
        isPeekingDisplay: Bool,
        holdingDisplaySwitchFrames: Bool,
        hasPendingDisplayNotice: Bool,
        refreshInterval: Int = DesktopSession.continuationMultiDisplayStripRefreshInterval
    ) -> Bool {
        if isPeekingDisplay || holdingDisplaySwitchFrames || hasPendingDisplayNotice {
            return true
        }
        guard refreshInterval > 0 else { return false }
        return completedModelTurns > 0 && (completedModelTurns % refreshInterval == 0)
    }

    private func sendContinuationTurn(epoch: UInt64) async {
        guard !Task.isCancelled, epoch == turnEpoch else { return }

        var attachments = Self.selectBatchScreenshots(
            replyState.batchScreenshots,
            maxCount: batchScreenshotLimit
        )
        let lastExecuted = replyState.executedCommands.last
        let needsPostWaitFreshFrame = (lastExecuted == .sleep || lastExecuted == .wait)
            && replyState.batchScreenshots.last?.commandKind != lastExecuted
        if attachments.isEmpty || needsPostWaitFreshFrame {
            let needsPostActionSettle =
                !replyState.abortedBatchOnError
                && replyState.executedCommands.contains(where: { Self.observationRequiringCommands.contains($0) })
                && lastExecuted != .sleep
                && lastExecuted != .wait
                && lastExecuted != .inspect
                && lastExecuted != .canvasList
            if needsPostActionSettle {
                await performPostActionSettleBeforeContinuation(epoch: epoch)
                guard !Task.isCancelled, epoch == turnEpoch else { return }
            }

            let fence = multiDisplayCoordinator.snapshot()
            let includeStrip = Self.shouldIncludeMultiDisplayStripOnContinuation(
                completedModelTurns: completedModelTurns,
                isPeekingDisplay: fence.isPeekingDisplay,
                holdingDisplaySwitchFrames: fence.holdingDisplaySwitchFrames,
                hasPendingDisplayNotice: !pendingDisplayNotices.isEmpty
            )
            let frame = await captureLatestFrame(forceFresh: true, includeMultiDisplayStrip: includeStrip)
            guard !Task.isCancelled, epoch == turnEpoch else { return }
            if let frame {
                updateCoordinateSpace(from: frame)
                await syncTransportPictureGeometryIfNeeded(from: frame)
                lastFrameMonotonicSeconds = ProcessInfo.processInfo.systemUptime
                var outboundJPEG = frame.jpegData
                if config.pointerMarkerEnabled,
                   replyState.hadPointerCommandInBatch,
                   let ptrScreen = lastPointerScreenPoint {
                    let imgPt = frame.geometry.toImage(
                        screenX: Double(ptrScreen.x),
                        screenY: Double(ptrScreen.y)
                    )
                    if let annotated = PointerMarkerAnnotator.annotate(
                        cgImage: frame.cgImage,
                        imagePoint: imgPt
                    ) {
                        outboundJPEG = annotated
                        lastOutboundAnnotatedJPEG = annotated
                    }
                }
                let actionLabel = lastExecuted?.rawValue ?? "continuation"
                _ = telemetry.saveScreenshot(outboundJPEG, step: stepCount, action: actionLabel)
                attachments = [ScreenImageAttachment(jpegData: outboundJPEG)]
            }
        }

        let header = buildTier2TurnHeader(
            confirmedCommands: replyState.confirmedSummaries,
            errorDiagnostics: replyState.errorDiagnostics,
            inputSource: currentTurnInputSource
        )

        replyState.reset()
        turnPromptSentAt = CFAbsoluteTimeGetCurrent()
        responseInFlight = true
        state.phase = .thinking
        state.statusText = "继续执行…"

        do {
            try await realtime.sendUserText(
                header,
                attachedImages: attachments,
                triggerResponse: true
            )
        } catch {
            guard epoch == turnEpoch else { return }
            failActiveTurn(error.localizedDescription)
        }
    }

    private func completeActiveTurn(statusOverride: String? = nil) {
        hasActiveTurn = false
        responseInFlight = false
        activeTurnExecutedExternalAction = false
        activeTurnExternalActionDescriptions.removeAll()
        state.isStreamingAnswer = false
        state.agentCursorVisible = false
        state.phase = state.isVoiceActive ? (state.isMuted ? .muted : .listening) : .idle
        if let statusOverride {
            state.statusText = statusOverride
        } else {
            state.statusText = state.isVoiceActive
                ? (state.isMuted ? "已静音" : "正在聆听…")
                : "就绪 · \(config.voiceHotkeyDisplayLabel) 唤醒"
        }

        let userPrompt = state.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let reply = latestAssistantReply.trimmingCharacters(in: .whitespacesAndNewlines)
        if !userPrompt.isEmpty && !reply.isEmpty {
            state.appendNote(user: userPrompt, assistant: reply)
        }

        telemetry.finishTurn(status: "completed", interrupted: false)

        if activeTurnAwaitingCompletion {
            activeTurnAwaitingCompletion = false
            onTurnCompleted?(reply, nil)
        }
    }

    private func failActiveTurn(_ message: String) {
        hasActiveTurn = false
        responseInFlight = false
        activeTurnExecutedExternalAction = false
        activeTurnExternalActionDescriptions.removeAll()
        state.isStreamingAnswer = false
        _ = commandExecutor.releaseAllHeldInputs()
        state.agentCursorVisible = false
        state.lastError = message
        state.phase = state.isVoiceActive ? (state.isMuted ? .muted : .listening) : .idle
        state.statusText = "出现错误"

        telemetry.logError(message, context: "turn")
        telemetry.finishTurn(status: "error", interrupted: false, error: message)

        if activeTurnAwaitingCompletion {
            activeTurnAwaitingCompletion = false
            onTurnCompleted?(latestAssistantReply, message)
        }
    }

    // MARK: - Tier 2 Dynamic Frame Header Builder

    private func buildTier2TurnHeader(
        confirmedCommands: [String],
        errorDiagnostics: [String],
        inputSource: String? = nil,
        interruptedActionsSummary: String? = nil
    ) -> String {
        let now = Date()
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let timeFormatter = DateFormatter()
        timeFormatter.locale = Locale(identifier: "en_US_POSIX")
        timeFormatter.dateFormat = "HH:mm:ss"

        let inputState = commandExecutor.state
        // On initial user turn (`confirmedCommands.isEmpty`), prefer `turnDefaultTargetApp` so voice turns
        // preserve the speech-onset app even if the user switched focus while speaking.
        let front = (confirmedCommands.isEmpty ? turnDefaultTargetApp : nil) ?? currentFrontmostIdentity()
        let focusedSummary: String? = {
            if let snap = appSession.latestInspection()?.snapshot,
               let summary = AccessibilityTreePresentation.focusedSummary(from: snap) {
                return summary
            }
            return "\(front.name) (\(front.bundleID))"
        }()

        let reviewSummary: String? = appSession.currentPendingReview.map { rev in
            String(format: "confirm pending at (%d,%d), %.0fms", Int(rev.screenPoint.x), Int(rev.screenPoint.y), rev.durationMs)
        }

        let geometry = lastCapturedGeometry
        let pictureW = lastMultiDisplayLayout?.compositeWidth ?? geometry?.imageWidth
        let pictureH = lastMultiDisplayLayout?.compositeHeight ?? geometry?.imageHeight
        let pointsPerPixel: Double? = geometry.map { $0.screenWidth / Double(max(1, $0.imageWidth)) }
        let composerPictureRect: CGRect? = geometry.flatMap { geom in
            state.composerScreenRectCG.flatMap { geom.projectToImageRect($0) }
        }
        let multiDisplaySummary: String? = {
            guard let layout = lastMultiDisplayLayout, layout.isMultiDisplay else { return nil }
            let summary = layout.thumbnailBoundsSummaryLine()
            return summary.isEmpty ? nil : summary
        }()
        let displayChangeNotice = consumeDisplayChangeNotice()

        let turnState = SkydiveSystemPrompt.TurnState(
            dateString: dateFormatter.string(from: now),
            timeString: timeFormatter.string(from: now),
            monotonicSeconds: ProcessInfo.processInfo.systemUptime,
            frameTimestampSeconds: lastFrameMonotonicSeconds,
            roundTripSeconds: lastRoundTripSeconds,
            heldModifiers: inputState.heldModifierNames,
            heldKeys: inputState.heldRegularKeyNames,
            heldMouseButtons: inputState.heldMouseButtonNames,
            confirmedCommands: confirmedCommands,
            focusedContextSummary: focusedSummary,
            activeTaskSummary: appSession.taskSummaryLine(),
            displayChangeNotice: displayChangeNotice,
            pendingReviewSummary: reviewSummary,
            dismissedAnnotationNotice: replyState.dismissedAnnotationInTurn,
            pictureWidth: pictureW,
            pictureHeight: pictureH,
            displayPointsPerPixel: pointsPerPixel,
            composerPictureRect: composerPictureRect,
            multiDisplaySummary: multiDisplaySummary,
            inputSource: inputSource,
            interruptedActionsSummary: interruptedActionsSummary
        )

        var header = SkydiveSystemPrompt.buildTurnHeader(turnState)
        if !errorDiagnostics.isEmpty {
            header += "\nCommand errors:\n" + errorDiagnostics.map { "- \($0)" }.joined(separator: "\n")
        }
        return header
    }

    // MARK: - Frame Capture & Coordinate Space

    private func captureLatestFrame(
        forceFresh: Bool,
        includeMultiDisplayStrip: Bool = true
    ) async -> CapturedFrame? {
        multiDisplayCoordinator.singleDisplayLocked = state.singleDisplayMode
        multiDisplayCoordinator.lockedDisplayID = state.selectedDisplayID
        multiDisplayCoordinator.followsDisplays = state.followsDisplays

        let hasTestCaptureOverride = (env.captureFrame != nil || env.captureFrameWithWidth != nil)
        let onlineDisplays: [DisplayDescriptor]
        if let customProvider = onlineDisplaysProvider {
            onlineDisplays = customProvider()
        } else if hasTestCaptureOverride {
            // Preserve synthetic test frames' exact JPEG bytes regardless of the host Mac's physical displays.
            onlineDisplays = []
        } else {
            onlineDisplays = DisplayDescriptor.currentOnlineDisplays()
        }

        var topologyChangedOrRecovered = false
        if !onlineDisplays.isEmpty {
            let currentTopology = onlineDisplays.map {
                DisplayTopologyEntry(displayID: $0.displayID, bounds: $0.bounds)
            }
            var topologyChanged = false
            if let previousTopology = lastObservedDisplayTopology, previousTopology != currentTopology {
                topologyChanged = true
            }
            lastObservedDisplayTopology = currentTopology

            let outcome = multiDisplayCoordinator.reconcileOnlineDisplays(
                onlineDisplays,
                hasHeldInputs: hasAnyHeldInputs()
            )
            if topologyChanged || outcome.didRecover {
                topologyChangedOrRecovered = true
                thumbnailSource.invalidateAll()
            }
            if outcome.shouldReleaseHeldInputs {
                _ = try? await commandExecutor.execute(SkydiveAppEvent.Command(kind: .release))
            }
            if let notice = outcome.notice, !notice.isEmpty {
                pendingDisplayNotices.append(notice)
            }
        }

        // Check physical cursor display crossing BEFORE snapshotting the fence and capturing `rawFrame`
        // so the capture immediately targets the newly entered display instead of returning a stale frame.
        let physicalCursorDisplayID: CGDirectDisplayID? = {
            if let provider = physicalCursorDisplayProvider {
                return provider()
            }
            if !hasTestCaptureOverride {
                return ScreenCaptureManager.shared.activeDisplayBounds().displayID
            }
            return nil
        }()
        var physicalCursorCrossed = false
        if let physicalDisplayID = physicalCursorDisplayID, physicalDisplayID != 0 {
            if let crossing = multiDisplayCoordinator.handlePhysicalCursorCrossedDisplay(
                to: physicalDisplayID,
                hasHeldInputs: hasAnyHeldInputs()
            ) {
                physicalCursorCrossed = true
                if crossing.shouldReleaseHeldInputs {
                    _ = try? await commandExecutor.execute(SkydiveAppEvent.Command(kind: .release))
                }
                if let notice = crossing.notice, !notice.isEmpty {
                    pendingDisplayNotices.append(notice)
                }
            }
        }

        let fenceBefore = multiDisplayCoordinator.snapshot()
        let targetDisplayID: CGDirectDisplayID? = {
            if state.singleDisplayMode {
                return state.selectedDisplayID ?? fenceBefore.activeDisplayID
            }
            if fenceBefore.holdingDisplaySwitchFrames {
                return fenceBefore.pendingDisplayID ?? fenceBefore.activeDisplayID
            }
            if fenceBefore.isPeekingDisplay {
                return fenceBefore.activeDisplayID
            }
            return nil
        }()

        let forceStripBeforeCapture = topologyChangedOrRecovered
            || physicalCursorCrossed
            || fenceBefore.isPeekingDisplay
            || fenceBefore.holdingDisplaySwitchFrames
            || !pendingDisplayNotices.isEmpty
        let willComposeMultiDisplayStrip = onlineDisplays.count > 1
            && !state.singleDisplayMode
            && (includeMultiDisplayStrip || forceStripBeforeCapture)

        let captureWidth = config.captureMaxWidth
        let rawFrame: CapturedFrame?
        if let override = env.captureFrame {
            rawFrame = await override(forceFresh)
        } else if let overrideW = env.captureFrameWithWidth {
            rawFrame = await overrideW(forceFresh, captureWidth)
        } else {
            rawFrame = try? await ScreenCaptureManager.shared.captureFrame(
                fresh: forceFresh,
                maxWidth: captureWidth,
                targetDisplayID: targetDisplayID,
                encodeJPEG: !willComposeMultiDisplayStrip
            )
        }

        guard let frame = rawFrame else {
            setLatestFrame(nil)
            return nil
        }

        let capturedDisplayID = frame.geometry.displayID
        let switchedCapturedDisplay = capturedDisplayID != 0 && (
            (lastCapturedGeometry != nil && lastCapturedGeometry?.displayID != capturedDisplayID)
                || (drawingOverlay.activeDisplayID != 0 && drawingOverlay.activeDisplayID != capturedDisplayID)
        )
        if capturedDisplayID != 0 {
            _ = multiDisplayCoordinator.acceptFrame(displayID: capturedDisplayID)
            let fenceAfter = multiDisplayCoordinator.snapshot()
            state.activeCapturedDisplayID = capturedDisplayID
            state.isPeekingDisplay = fenceAfter.isPeekingDisplay

            let displayChanged = (drawingOverlay.activeDisplayID != capturedDisplayID)
                || (inkLayer.activeDisplayID != capturedDisplayID)
            drawingOverlay.setActiveDisplay(capturedDisplayID)
            inkLayer.setActiveDisplay(capturedDisplayID)
            if displayChanged {
                syncDrawingOverlayToAppState()
            }
        }

        // Compose multi-display thumbnail strip only when >= 2 online displays, not locked to a single display,
        // and strip inclusion is requested or triggered by a display transition / peek / notice.
        let fenceAfter = multiDisplayCoordinator.snapshot()
        let shouldComposeStrip = onlineDisplays.count > 1
            && !state.singleDisplayMode
            && (includeMultiDisplayStrip || forceStripBeforeCapture || fenceAfter.isPeekingDisplay || switchedCapturedDisplay)
        if shouldComposeStrip {
            let layout = MultiDisplayLayout.compute(
                displays: onlineDisplays,
                focusedDisplayID: capturedDisplayID != 0 ? capturedDisplayID : fenceAfter.activeDisplayID,
                cursorDisplayID: fenceAfter.cursorDisplayID,
                mainImageWidth: frame.geometry.imageWidth,
                mainImageHeight: frame.geometry.imageHeight,
                singleDisplayLocked: state.singleDisplayMode
            )

            var thumbs = thumbnailSource.cachedThumbnails(for: onlineDisplays.map(\.displayID))
            if capturedDisplayID != 0 {
                thumbs[capturedDisplayID] = frame.cgImage
            }

            let source = thumbnailSource
            let displaysToRefresh = onlineDisplays
            let excludeID = capturedDisplayID != 0 ? capturedDisplayID : fenceAfter.activeDisplayID
            Task.detached(priority: .utility) {
                await source.refreshIfNeeded(displays: displaysToRefresh, excluding: excludeID)
            }

            if let composed = MultiDisplayComposition.compose(
                mainImage: frame.cgImage,
                layout: layout,
                thumbnails: thumbs
            ) {
                lastMultiDisplayLayout = layout
                let primaryBackdrop = frame.backdropCGImage ?? frame.cgImage
                let compositeFrame = CapturedFrame(
                    cgImage: composed.cgImage,
                    jpegData: composed.jpegData,
                    geometry: frame.geometry,
                    thumbnail: frame.thumbnail,
                    capturedAt: frame.capturedAt,
                    frameGeneration: fenceAfter.displayGeneration,
                    activeWindowID: frame.activeWindowID,
                    activeAppPID: frame.activeAppPID,
                    windowFrame: frame.windowFrame,
                    backdropCGImage: primaryBackdrop
                )
                setLatestFrame(compositeFrame, backdropImage: primaryBackdrop)
                return compositeFrame
            }
        }
        lastMultiDisplayLayout = nil

        // If raw JPEG encoding was skipped in anticipation of composition that failed, encode once as fallback.
        if frame.jpegData.isEmpty {
            do {
                let fallbackJPEG = try ScreenCaptureManager.shared.encodeJPEG(
                    frame.cgImage,
                    quality: CaptureQualityMode.standard.jpegQuality
                )
                let encodedFrame = CapturedFrame(
                    cgImage: frame.cgImage,
                    jpegData: fallbackJPEG,
                    geometry: frame.geometry,
                    thumbnail: frame.thumbnail,
                    capturedAt: frame.capturedAt,
                    frameGeneration: frame.frameGeneration,
                    activeWindowID: frame.activeWindowID,
                    activeAppPID: frame.activeAppPID,
                    windowFrame: frame.windowFrame,
                    backdropCGImage: frame.backdropCGImage
                )
                setLatestFrame(encodedFrame)
                return encodedFrame
            } catch {
                telemetry.logError(error.localizedDescription, context: "DesktopSession.captureLatestFrame.fallbackJPEG")
                setLatestFrame(nil)
                return nil
            }
        }

        setLatestFrame(frame)
        return frame
    }

    private func mapStaleDisplayInputError(_ error: StaleDisplayInputError) -> DesktopControlError {
        switch error {
        case .noCurrentDisplayPicture:
            return .invalidCommandArgument(error.errorDescription)
        case .pointerChangedDisplays:
            return .pointerChangedDisplays
        case .pointerOutsideActiveDisplay:
            return .pointerOutsideActiveDisplay
        case .moveOutsideAnyDisplay:
            return .mouseMoveMustEndWithinDisplay
        case .selectedDisplayUnavailable:
            return .selectedDisplayUnavailable
        }
    }

    private func hasAnyHeldInputs() -> Bool {
        let s = commandExecutor.state
        return !s.heldModifierNames.isEmpty
            || !s.heldRegularKeyNames.isEmpty
            || !s.heldMouseButtonNames.isEmpty
    }

    private func resolveCompositePicturePoint(
        _ point: SkydiveAppEvent.Point,
        layout: MultiDisplayLayout
    ) -> CGPoint? {
        guard !point.relativeX && !point.relativeY else { return nil }
        let x: Double
        if point.x >= 0.0 && point.x <= 1.0 && layout.compositeWidth > 1 && point.x != floor(point.x) {
            x = point.x * Double(layout.compositeWidth)
        } else {
            x = point.x
        }
        let y: Double
        if point.y >= 0.0 && point.y <= 1.0 && layout.compositeHeight > 1 && point.y != floor(point.y) {
            y = point.y * Double(layout.compositeHeight)
        } else {
            y = point.y
        }
        return CGPoint(x: x, y: y)
    }

    private func consumeDisplayChangeNotice() -> String? {
        var notices = pendingDisplayNotices
        pendingDisplayNotices.removeAll()
        if let recovery = multiDisplayCoordinator.consumePendingRecoveryNotice(), !recovery.isEmpty {
            notices.append(recovery)
        }
        guard !notices.isEmpty else { return nil }
        return notices.joined(separator: " ")
    }

    private func setLatestFrame(_ frame: CapturedFrame?, backdropImage: CGImage? = nil) {
        latestFrame = frame
        latestBackdropImage = backdropImage ?? frame?.backdropCGImage ?? frame?.cgImage
        lastCapturedGeometry = frame?.geometry
        lastFullScreenGeometry = frame?.geometry
    }

    private func updateCoordinateSpace(from frame: CapturedFrame) {
        let g = frame.geometry
        let space = DisplayCoordinateSpace(geometry: g)
        let pictureSize = CGSize(width: space.frameWidth, height: space.frameHeight)
        commandExecutor.updateCoordinateSpace(space)
        let parserW = Double(lastMultiDisplayLayout?.compositeWidth ?? Int(space.frameWidth))
        let parserH = Double(lastMultiDisplayLayout?.compositeHeight ?? Int(space.frameHeight))
        replyState.parser.pictureBounds = DesktopCommandSyntax.PictureBounds(
            width: parserW,
            height: parserH
        )
        drawingOverlay.pictureSize = pictureSize
        inkLayer.pictureSize = pictureSize
    }

    private func syncTransportPictureGeometryIfNeeded(from frame: CapturedFrame) async {
        let g = frame.geometry
        let w = max(1, g.imageWidth)
        let h = max(1, g.imageHeight)
        let ppp = (g.screenWidth / Double(w) * 100.0).rounded() / 100.0
        if lastSyncedPictureWidth == w,
           lastSyncedPictureHeight == h,
           let prevPPP = lastSyncedPointsPerPixel,
           abs(prevPPP - ppp) < 0.01 {
            return
        }
        lastSyncedPictureWidth = w
        lastSyncedPictureHeight = h
        lastSyncedPointsPerPixel = ppp

        let preset = state.cursorSpeedPreset
        if let direct = realtime as? ResponsesVoiceDirectTransport {
            lastSyncedSystemPromptChars = await direct.syncPictureGeometry(
                pictureWidth: w,
                pictureHeight: h,
                displayPointsPerPixel: ppp,
                cursorSpeedPreset: preset
            )
        } else if let responses = realtime as? ResponsesClient {
            let updated = SkydiveSystemPrompt.buildSessionPrompt(
                config: SkydiveSystemPrompt.SessionConfiguration(
                    cursorSpeedPreset: preset,
                    displayPointsPerPixel: ppp,
                    pictureWidth: w,
                    pictureHeight: h
                )
            )
            await responses.setInstructions(updated)
            lastSyncedSystemPromptChars = updated.count
        }
    }

    private func picturePointToScreen(_ point: CGPoint, in space: DisplayCoordinateSpace) -> CGPoint {
        CoordinateResolver.resolve(
            CoordinateSpec(x: .pixel(Double(point.x)), y: .pixel(Double(point.y))),
            in: space
        )
    }

    private func currentFrontmostIdentity() -> AppIdentity {
        if let provider = env.frontmostAppProvider {
            return provider()
        }
        if let tuple = env.frontmostApp?() {
            return AppIdentity(name: tuple.name, bundleID: tuple.bundleID, pid: tuple.pid)
        }
        return SecureInputFocus.frontmostExternalApp()
    }

    // MARK: - Sync Canonical Overlay / Canvas / Ink Models -> AppState HUD

    private func handleShapeGroupDismissed(_ shapeIDs: Set<String>) {
        guard !shapeIDs.isEmpty else { return }
        var removedFromCanonical = false
        for rawID in shapeIDs {
            let normalized = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !normalized.isEmpty else { continue }
            if normalized.hasPrefix("ink_") && !normalized.hasPrefix("ink_text_") {
                if inkLayer.removeStroke(matchingSyncID: normalized) {
                    removedFromCanonical = true
                    continue
                }
            }
            if drawingOverlay.removeDrawing(id: normalized) {
                removedFromCanonical = true
            } else if inkLayer.removeStroke(matchingSyncID: normalized) {
                removedFromCanonical = true
            }
        }
        if removedFromCanonical {
            syncDrawingOverlayToAppState()
        }
    }

    internal func syncDrawingOverlayToAppStateForTesting() {
        syncDrawingOverlayToAppState()
    }

    private func syncDrawingOverlayToAppState() {
        let space = commandExecutor.coordinateSpace
        let picW = CGFloat(max(1, space.frameWidth))
        let picH = CGFloat(max(1, space.frameHeight))
        let scaleX = CGFloat(space.scaleX)
        let scaleY = CGFloat(space.scaleY)
        let allByTarget = drawingOverlay.allTargetsAndDrawings()
        let canvasesByID = Dictionary(
            uniqueKeysWithValues: canvasWindows.listCanvases().map { ($0.id.lowercased(), $0) }
        )

        state.clearShapesOnly()
        state.clearFloatingLabels()
        state.clearGlassPlatters()

        let activeDisplayID = drawingOverlay.activeDisplayID

        for (target, drawings) in allByTarget {
            let canvasID: String?
            let targetDisplayID: CGDirectDisplayID?
            switch target {
            case .desktop:
                canvasID = nil
                targetDisplayID = activeDisplayID
            case .display(let id):
                // Only project drawings belonging to the currently active display onto the live HUD;
                // drawings on other displays remain preserved inside `drawingOverlay` until switched back.
                guard id == activeDisplayID else { continue }
                canvasID = nil
                targetDisplayID = id
            case .canvas(let id):
                canvasID = id
                targetDisplayID = nil
            }

            for d in drawings {
                switch d.kind {
                case .box, .rect, .fill:
                    if let r = d.rect {
                        let screenRect = CGRect(
                            origin: picturePointToScreen(r.origin, in: space),
                            size: CGSize(
                                width: r.width * scaleX,
                                height: r.height * scaleY
                            )
                        )
                        let effectiveFillOpacity: CGFloat = d.kind == .fill
                            ? 0.85
                            : (d.fillColor != nil ? 0.45 : 0.0)
                        state.addShape(DrawnShape(
                            kind: .rect,
                            color: DrawnShapeColor.parse(d.strokeColor ?? d.fillColor),
                            fillColor: d.fillColor.map { DrawnShapeColor.parse($0) },
                            hasStroke: d.kind != .fill || d.strokeColor != nil,
                            lineWidth: d.lineWidth,
                            fillOpacity: effectiveFillOpacity,
                            rect: screenRect,
                            shapeID: d.id,
                            canvasID: canvasID,
                            displayID: targetDisplayID
                        ))
                    }

                case .line:
                    let start = d.startPoint ?? d.points.first
                    let end = d.endPoint ?? (d.points.count >= 2 ? d.points[1] : nil)
                    if let start, let end {
                        state.addShape(DrawnShape(
                            kind: .line,
                            color: DrawnShapeColor.parse(d.strokeColor),
                            lineWidth: d.lineWidth,
                            startPoint: picturePointToScreen(start, in: space),
                            endPoint: picturePointToScreen(end, in: space),
                            shapeID: d.id,
                            canvasID: canvasID,
                            displayID: targetDisplayID
                        ))
                    }

                case .circle:
                    if let c = d.center, let r = d.radius {
                        let hasFill = d.fillColor != nil
                        state.addShape(DrawnShape(
                            kind: .circle,
                            color: DrawnShapeColor.parse(d.strokeColor ?? d.fillColor),
                            fillColor: d.fillColor.map { DrawnShapeColor.parse($0) },
                            hasStroke: d.strokeColor != nil || !hasFill,
                            lineWidth: d.lineWidth,
                            fillOpacity: hasFill ? 0.55 : 0.0,
                            center: picturePointToScreen(c, in: space),
                            radius: r * scaleX,
                            shapeID: d.id,
                            canvasID: canvasID,
                            displayID: targetDisplayID
                        ))
                    }

                case .arc:
                    if let c = d.center, let r = d.radius {
                        state.addShape(DrawnShape(
                            kind: .arc,
                            color: DrawnShapeColor.parse(d.strokeColor),
                            lineWidth: d.lineWidth,
                            center: picturePointToScreen(c, in: space),
                            radius: r * scaleX,
                            startAngle: d.startAngle,
                            endAngle: d.endAngle,
                            shapeID: d.id,
                            canvasID: canvasID,
                            displayID: targetDisplayID
                        ))
                    }

                case .polyline:
                    if d.points.count >= 2 {
                        state.addShape(DrawnShape(
                            kind: .polyline,
                            color: DrawnShapeColor.parse(d.strokeColor),
                            lineWidth: d.lineWidth,
                            points: d.points.map { picturePointToScreen($0, in: space) },
                            shapeID: d.id,
                            canvasID: canvasID,
                            displayID: targetDisplayID
                        ))
                    }

                case .platter:
                    if let r = d.rect {
                        let screenRect = CGRect(
                            origin: picturePointToScreen(r.origin, in: space),
                            size: CGSize(
                                width: r.width * scaleX,
                                height: r.height * scaleY
                            )
                        )
                        let tintSource = d.tintColor ?? d.fillColor
                        state.upsertGlassPlatter(
                            id: d.id,
                            screenRect: screenRect,
                            tint: tintSource.map { DrawnShapeColor.parse($0) },
                            cornerRadius: d.cornerRadius,
                            canvasID: canvasID,
                            displayID: targetDisplayID
                        )
                    }

                case .label:
                    if let p = d.rect?.origin ?? d.points.first, let txt = d.text {
                        let ptScale = Self.pictureToPointScale(in: space)
                        let normX: Double
                        let normY: Double
                        if let cid = canvasID?.lowercased(),
                           let cf = canvasesByID[cid]?.frame,
                           cf.width > 0, cf.height > 0 {
                            normX = min(1.0, max(0.0, Double((p.x - cf.minX) / cf.width)))
                            normY = min(1.0, max(0.0, Double((p.y - cf.minY) / cf.height)))
                        } else {
                            normX = min(1.0, max(0.0, Double(p.x / picW)))
                            normY = min(1.0, max(0.0, Double(p.y / picH)))
                        }
                        let resolvedSize: String? = d.textStyle.map { ts in
                            let pts = ts.hasExplicitPixelSize ? (ts.fontSize * ptScale) : ts.fontSize
                            return String(Int(pts.rounded()))
                        }
                        state.upsertFloatingLabel(
                            id: d.id,
                            text: txt,
                            x: normX,
                            y: normY,
                            color: d.textStyle?.colorName ?? d.strokeColor,
                            size: resolvedSize,
                            style: d.textStyle?.styleName,
                            fontName: d.textStyle?.fontName,
                            emphasized: d.textStyle?.emphasized,
                            backing: .off,
                            anchorTopLeft: true,
                            canvasID: canvasID,
                            displayID: targetDisplayID
                        )
                    }
                }
            }
        }

        // Re-sync active ink strokes/texts/background so drawing refreshes never wipe ink content.
        syncInkLayerToAppState()
    }

    private func syncCanvasWindowsToAppState() {
        let space = commandExecutor.coordinateSpace
        let scaleX = CGFloat(space.scaleX)
        let scaleY = CGFloat(space.scaleY)
        let active = canvasWindows.listCanvases()
        let activeIDs = Set(active.map(\.id))
        for existing in state.floatingCanvases where !activeIDs.contains(existing.id) {
            _ = state.closeFloatingCanvas(id: existing.id)
        }
        for c in active {
            let screenRect = CGRect(
                origin: picturePointToScreen(c.frame.origin, in: space),
                size: CGSize(
                    width: c.frame.width * scaleX,
                    height: c.frame.height * scaleY
                )
            )
            state.openFloatingCanvas(id: c.id, title: c.title, screenRect: screenRect)
        }
    }

    private static func pictureToPointScale(in space: DisplayCoordinateSpace) -> CGFloat {
        let raw = CGFloat((space.scaleX + space.scaleY) * 0.5)
        return (raw.isFinite && raw > 0.1) ? raw : 1.0
    }

    private func resolveDesktopAttachmentPID() -> pid_t? {
        if env.frontmostAppProvider != nil || env.frontmostApp != nil {
            let identity = currentFrontmostIdentity()
            guard identity.pid > 0,
                  !ExternalAppTracker.shared.isSelfApp(
                      pid: identity.pid,
                      bundleID: identity.bundleID,
                      name: identity.name
                  ) else {
                return nil
            }
            return identity.pid
        }
        if let active = state.activeExternalAppPID, active > 0,
           !ExternalAppTracker.shared.isSelfApp(pid: active) {
            return active
        }
        let front = currentFrontmostIdentity()
        guard front.pid > 0,
              !ExternalAppTracker.shared.isSelfApp(
                  pid: front.pid,
                  bundleID: front.bundleID,
                  name: front.name
              ) else {
            return nil
        }
        return front.pid
    }

    /// Clears stale desktop-scoped `ink text1` entries across all displays while preserving
    /// non-text ink strokes and `ink text1` entries anchored inside open floating canvases.
    private func clearDesktopInkTexts() {
        let activeCanvases = canvasWindows.listCanvases()
        let removed = inkLayer.clearTexts(allDisplays: true) { entry in
            activeCanvases.contains { $0.frame.contains(entry.anchor) }
        }
        guard !removed.isEmpty else { return }
        for entry in removed {
            resolvedInkTextContrastByID.removeValue(forKey: entry.id)
            inkTextAttachedPIDByID.removeValue(forKey: entry.id)
        }
        syncInkLayerToAppState()
    }

    private func syncInkLayerToAppState() {
        let space = commandExecutor.coordinateSpace
        let ptScale = Self.pictureToPointScale(in: space)
        let picW = CGFloat(max(1, space.frameWidth))
        let picH = CGFloat(max(1, space.frameHeight))
        let activeCanvases = canvasWindows.listCanvases()
        let focusedCanvas = canvasWindows.activeCanvas() ?? activeCanvases.last

        // 1. Sync `ink bg` state (controls per-label automatic fit-content pill backgrounds on `ink text1`;
        //    never renders a fullscreen or full-canvas blackout backdrop).
        state.inkBackgroundOn = inkLayer.background.isOn
        state.inkBackgroundColor = inkLayer.background.color.map { DrawnShapeColor.parse($0) }
        state.inkBackgroundCanvasID = inkLayer.background.isOn ? focusedCanvas?.id : nil

        // Helper: resolve which open canvas (if any) contains a picture-space point or bounds.
        func canvasContaining(rect: CGRect) -> DesktopCanvasWindows.Canvas? {
            if let focused = focusedCanvas, focused.frame.intersects(rect) {
                return focused
            }
            return activeCanvases.last { $0.frame.intersects(rect) }
        }
        func canvasContaining(point: CGPoint) -> DesktopCanvasWindows.Canvas? {
            if let focused = focusedCanvas, focused.frame.contains(point) {
                return focused
            }
            return activeCanvases.last { $0.frame.contains(point) }
        }

        // 2. Sync ink strokes (remove erased/cut/reset strokes, upsert active ones).
        let liveStrokeIDs = Set(
            inkLayer.strokes
                .filter { $0.points.count >= 2 }
                .map { "ink_\($0.id.uuidString.prefix(8).lowercased())" }
        )
        state.drawnShapes.removeAll { shape in
            guard let sid = shape.shapeID, sid.hasPrefix("ink_") else { return false }
            return !liveStrokeIDs.contains(sid)
        }
        for stroke in inkLayer.strokes where stroke.points.count >= 2 {
            let idKey = "ink_\(stroke.id.uuidString.prefix(8).lowercased())"
            let targetCanvas = canvasContaining(rect: stroke.boundingRect)
            if !state.drawnShapes.contains(where: { $0.shapeID == idKey }) {
                state.addShape(DrawnShape(
                    kind: .pen,
                    color: DrawnShapeColor.parse(stroke.color),
                    lineWidth: stroke.lineWidth,
                    points: stroke.points.map { picturePointToScreen($0, in: space) },
                    shapeID: idKey,
                    canvasID: targetCanvas?.id
                ))
            }
        }

        // 3. Sync `ink text1` entries as FloatingLabels with automatic fit-content pill backing.
        let liveTexts = inkLayer.texts
        let liveTextIDs = Set(
            liveTexts.map { "ink_text_\($0.id.uuidString.prefix(8).lowercased())" }
        )
        let liveTextUUIDs = Set(liveTexts.map(\.id))
        if !resolvedInkTextContrastByID.isEmpty {
            resolvedInkTextContrastByID = resolvedInkTextContrastByID.filter { liveTextUUIDs.contains($0.key) }
        }
        if !inkTextAttachedPIDByID.isEmpty {
            inkTextAttachedPIDByID = inkTextAttachedPIDByID.filter { liveTextUUIDs.contains($0.key) }
        }
        state.floatingLabels.removeAll { label in
            label.id.hasPrefix("ink_text_") && !liveTextIDs.contains(label.id)
        }
        let activeDisplayID = inkLayer.activeDisplayID
        for entry in liveTexts {
            let idKey = "ink_text_\(entry.id.uuidString.prefix(8).lowercased())"
            let targetCanvas = canvasContaining(point: entry.anchor)
            let normX: Double
            let normY: Double
            if let cf = targetCanvas?.frame, cf.width > 0, cf.height > 0 {
                normX = min(1.0, max(0.0, Double((entry.anchor.x - cf.minX) / cf.width)))
                normY = min(1.0, max(0.0, Double((entry.anchor.y - cf.minY) / cf.height)))
            } else {
                normX = min(1.0, max(0.0, Double(entry.anchor.x / picW)))
                normY = min(1.0, max(0.0, Double(entry.anchor.y / picH)))
            }
            let resolvedContrast: (color: String?, backgroundColor: String?)
            if let cached = resolvedInkTextContrastByID[entry.id] {
                resolvedContrast = cached
            } else {
                let computed = BackdropContrastResolver.resolvePillContrast(
                    entryColor: entry.color,
                    entryBackgroundColor: entry.backgroundColor,
                    backgroundEnabled: entry.backgroundEnabled,
                    explicitBackground: entry.explicitBackground,
                    targetCanvasPresent: targetCanvas != nil,
                    backdropImage: latestBackdropImage,
                    normalizedAnchor: CGPoint(x: normX, y: normY)
                )
                if latestBackdropImage != nil || !entry.backgroundEnabled || entry.explicitBackground || targetCanvas != nil {
                    resolvedInkTextContrastByID[entry.id] = computed
                }
                resolvedContrast = computed
            }
            let resolvedAttachedPID: pid_t?
            if targetCanvas != nil {
                resolvedAttachedPID = nil
            } else if let cachedPID = inkTextAttachedPIDByID[entry.id] {
                resolvedAttachedPID = cachedPID
            } else {
                let pid = resolveDesktopAttachmentPID()
                if let pid {
                    inkTextAttachedPIDByID[entry.id] = pid
                }
                resolvedAttachedPID = pid
            }
            state.upsertFloatingLabel(
                id: idKey,
                text: entry.text,
                x: normX,
                y: normY,
                color: resolvedContrast.color,
                size: entry.fontSize.map { String(Int(($0 * ptScale).rounded())) },
                style: nil,
                fontName: nil,
                emphasized: nil,
                backing: entry.backgroundEnabled ? .dark : .off,
                backgroundColor: resolvedContrast.backgroundColor,
                anchorTopLeft: true,
                canvasID: targetCanvas?.id,
                attachedAppPID: resolvedAttachedPID,
                displayID: (targetCanvas == nil && activeDisplayID != 0) ? activeDisplayID : nil
            )
        }
    }

    private func encodeCommandSummaryJSON(_ cmd: SkydiveAppEvent.Command) -> String {
        guard let data = try? JSONEncoder().encode(cmd),
              let str = String(data: data, encoding: .utf8) else {
            return "{\"kind\":\"\(cmd.kind.rawValue)\"}"
        }
        return str
    }
}
