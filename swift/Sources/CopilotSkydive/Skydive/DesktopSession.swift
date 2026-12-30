import AppKit
import Combine
import CoreGraphics
import CryptoKit
import Foundation
import os

/// Short-lived static desktop screenshot captured on `voice.speech_started` (0 ms) and warmed
/// through out-of-band visual KV cache warmup (`store: false`). Reused verbatim on `turn.start`
/// (`dispatch_early`, speculative partial ASR, or ASR Final) ONLY when the live screen is
/// confirmed unchanged within TTL on the same display so the exact JPEG bytes / visual tokens
/// hit Azure's prefix cache without ever risking acting on a stale screen.
public struct WarmedSpeechStartFrame: Sendable {
    public static let defaultTTLSeconds: TimeInterval = 8.0
    public static let staticFrameMaxBlockMADThreshold: Double = 2.0
    /// Tolerates 1px menu-bar recording indicator / clock / cursor micro-flicker advancing
    /// `SCStream.sequence` during capture while still rejecting real scrolling or window motion.
    public static let microFlickerMaxGlobalMAD: Double = 1.5
    public static let microFlickerMaxBlockMAD: Double = 4.0

    public nonisolated static func isMicroFlickerStatic(
        _ lhs: [UInt8],
        _ rhs: [UInt8],
        maxGlobalMAD: Double = microFlickerMaxGlobalMAD,
        maxBlockMAD: Double = microFlickerMaxBlockMAD
    ) -> Bool {
        guard !lhs.isEmpty, lhs.count == rhs.count else { return false }
        return ScreenCaptureManager.thumbnailMAD(lhs, rhs) <= maxGlobalMAD
            && ScreenCaptureManager.thumbnailMaxBlockMAD(lhs, rhs) <= maxBlockMAD
    }

    public let jpegData: Data
    public let dataURL: String
    public let pictureSize: CGSize
    public let displayID: CGDirectDisplayID
    public let onsetActiveDisplayID: CGDirectDisplayID?
    public let capturedAt: CFAbsoluteTime
    public let frameHash: String
    public let pixelHash: String?
    public let thumbnail: [UInt8]
    public let geometry: DisplayGeometry
    public let onsetFrontmostPID: pid_t
    public let onsetFrontmostWindowID: CGWindowID?
    public let activeAppPID: pid_t?
    public let activeWindowID: CGWindowID?
    public let windowFrame: CGRect?
    public let streamSequence: UInt64?
    public let frame: CapturedFrame

    public init(
        frame: CapturedFrame,
        onsetActiveDisplayID: CGDirectDisplayID?,
        onsetFrontmostPID: pid_t,
        onsetFrontmostWindowID: CGWindowID?,
        streamSequence: UInt64? = nil,
        capturedAt: CFAbsoluteTime? = nil
    ) {
        self.frame = frame
        self.jpegData = frame.jpegData
        self.dataURL = "data:image/jpeg;base64,\(frame.jpegData.base64EncodedString())"
        self.pictureSize = CGSize(width: frame.geometry.imageWidth, height: frame.geometry.imageHeight)
        self.displayID = frame.geometry.displayID
        self.onsetActiveDisplayID = onsetActiveDisplayID
        self.capturedAt = capturedAt ?? frame.capturedAt
        self.frameHash = Self.sha256Hex(frame.jpegData)
        self.pixelHash = Self.pixelHashHex(for: frame.cgImage)
        self.thumbnail = frame.thumbnail
        self.geometry = frame.geometry
        self.onsetFrontmostPID = onsetFrontmostPID
        self.onsetFrontmostWindowID = onsetFrontmostWindowID
        self.activeAppPID = frame.activeAppPID
        self.activeWindowID = frame.activeWindowID
        self.windowFrame = frame.windowFrame
        self.streamSequence = streamSequence
    }

    public nonisolated static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Computes a deterministic SHA-256 digest over the full-resolution `CGImage` backing pixel
    /// buffer and pixel format layout so even single-pixel UI changes (cursor, focus ring, badge,
    /// typed characters) invalidate reuse immediately while identical re-encoded frames still match.
    public nonisolated static func pixelHashHex(for cgImage: CGImage) -> String? {
        guard let provider = cgImage.dataProvider,
              let cfData = provider.data else {
            return nil
        }
        let bytes = cfData as Data
        guard !bytes.isEmpty else { return nil }
        var hasher = SHA256()
        let header: [UInt64] = [
            UInt64(cgImage.width),
            UInt64(cgImage.height),
            UInt64(cgImage.bytesPerRow),
            UInt64(cgImage.bitsPerPixel),
            UInt64(cgImage.bitsPerComponent),
            UInt64(cgImage.bitmapInfo.rawValue)
        ]
        header.withUnsafeBytes { hasher.update(bufferPointer: $0) }
        hasher.update(data: bytes)
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public func isWithinTTL(
        now: CFAbsoluteTime,
        ttl: TimeInterval = WarmedSpeechStartFrame.defaultTTLSeconds
    ) -> Bool {
        let age = now - capturedAt
        return age >= 0 && age <= ttl
    }

    /// Evaluates whether a freshly captured `CapturedFrame` is pixel-identical to this warmed frame
    /// (same display, geometry, encoded dimensions, app/window metadata, AND exact JPEG SHA-256
    /// match or exact full-resolution `CGImage` pixel SHA-256 match). Never falls back to coarse
    /// thumbnail MAD so small UI changes cannot be masked by stale warmed JPEG bytes.
    public func matchesUnchangedFrame(_ candidate: CapturedFrame) -> Bool {
        guard !jpegData.isEmpty, !candidate.jpegData.isEmpty else { return false }
        guard displayID == candidate.geometry.displayID,
              geometry.screenRect == candidate.geometry.screenRect,
              geometry.backingScaleFactor == candidate.geometry.backingScaleFactor,
              geometry.imageWidth == candidate.geometry.imageWidth,
              geometry.imageHeight == candidate.geometry.imageHeight,
              frame.cgImage.width == candidate.cgImage.width,
              frame.cgImage.height == candidate.cgImage.height,
              activeAppPID == candidate.activeAppPID,
              activeWindowID == candidate.activeWindowID,
              windowFrame == candidate.windowFrame else {
            return false
        }
        if Self.sha256Hex(candidate.jpegData) == frameHash {
            return true
        }
        guard let expectedPixelHash = pixelHash,
              let candidatePixelHash = Self.pixelHashHex(for: candidate.cgImage) else {
            return false
        }
        return candidatePixelHash == expectedPixelHash
    }

    /// Returns a `CapturedFrame` carrying `candidate`'s fresh timestamps/metadata while substituting
    /// this warmed frame's exact `jpegData` bytes so zero re-encode drift occurs on Azure KV cache.
    public func substitutingExactWarmedJPEG(into candidate: CapturedFrame) -> CapturedFrame {
        CapturedFrame(
            cgImage: candidate.cgImage,
            jpegData: jpegData,
            geometry: candidate.geometry,
            thumbnail: candidate.thumbnail,
            capturedAt: candidate.capturedAt,
            capturedAtMonotonic: candidate.capturedAtMonotonic,
            frameGeneration: candidate.frameGeneration,
            activeWindowID: candidate.activeWindowID,
            activeAppPID: candidate.activeAppPID,
            windowFrame: candidate.windowFrame,
            backdropCGImage: candidate.backdropCGImage ?? frame.backdropCGImage
        )
    }
}

/// Captures the exact application identity & prewarmed frame at the moment speech starts
/// (`speechStarted`), preventing target context drift if the user moves their mouse while speaking.
public struct SpeechOnsetSnapshot: Sendable {
    public let onsetAppPID: pid_t
    public let onsetAppName: String
    public let onsetBundleID: String
    public let onsetWindowID: CGWindowID?
    public let onsetDisplayID: CGDirectDisplayID?
    public let capturedAt: CFAbsoluteTime
    public let prewarmedFrame: CapturedFrame?
    public let prewarmedFrameStreamSequence: UInt64?

    public init(
        onsetAppPID: pid_t,
        onsetAppName: String,
        onsetBundleID: String,
        onsetWindowID: CGWindowID? = nil,
        onsetDisplayID: CGDirectDisplayID? = nil,
        capturedAt: CFAbsoluteTime = CFAbsoluteTimeGetCurrent(),
        prewarmedFrame: CapturedFrame? = nil,
        prewarmedFrameStreamSequence: UInt64? = nil
    ) {
        self.onsetAppPID = onsetAppPID
        self.onsetAppName = onsetAppName
        self.onsetBundleID = onsetBundleID
        self.onsetWindowID = onsetWindowID
        self.onsetDisplayID = onsetDisplayID
        self.capturedAt = capturedAt
        self.prewarmedFrame = prewarmedFrame
        self.prewarmedFrameStreamSequence = prewarmedFrameStreamSequence
    }

    public var appIdentity: AppIdentity {
        AppIdentity(name: onsetAppName, bundleID: onsetBundleID, pid: onsetAppPID)
    }

    public func withPrewarmedFrame(
        _ frame: CapturedFrame?,
        streamSequence: UInt64? = nil
    ) -> SpeechOnsetSnapshot {
        SpeechOnsetSnapshot(
            onsetAppPID: onsetAppPID,
            onsetAppName: onsetAppName,
            onsetBundleID: onsetBundleID,
            onsetWindowID: onsetWindowID,
            onsetDisplayID: onsetDisplayID,
            capturedAt: capturedAt,
            prewarmedFrame: frame,
            prewarmedFrameStreamSequence: streamSequence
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
    /// Default maximum number of LLM turns per user request (`SKYDIVE_MAX_CONTINUATION_TURNS`; `0` disables the cap).
    public nonisolated static let defaultMaxContinuationTurns: Int = 150
    /// Default safety cap on atomic commands executed within a single LLM response batch (`SKYDIVE_MAX_COMMANDS_PER_BATCH`).
    public nonisolated static let defaultMaxCommandsPerBatch: Int = 100
    /// Default maximum screenshots sent per continuation turn (`SKYDIVE_MAX_BATCH_SCREENSHOTS`).
    /// Single final-frame capture keeps vision tokens low and prevents premature KV Prompt Cache churn.
    public nonisolated static let defaultMaxBatchScreenshots: Int = 1
    /// Legacy alias retained for existing tests referencing `defaultMaxToolSteps`.
    public nonisolated static let defaultMaxToolSteps: Int = 40
    public nonisolated static let maxBatchScreenshots: Int = 5

    private nonisolated static let visualActionCommands: Set<SkydiveAppEvent.Command.Kind> = [
        .box, .rect, .fill, .line, .circle, .arc, .polyline, .platter, .label, .annotationsClear,
        .canvas, .ink
    ]

    /// Pure desktop overlay / local metadata commands that do not mutate external macOS apps
    /// and therefore do not force a follow-up screenshot continuation turn on their own.
    public nonisolated static let overlayAndLocalOnlyCommands = visualActionCommands.union([
        .angle, .confirmCancel, .stop, .hangup,
        .taskActivate, .taskDismiss, .taskFinish
    ])

    /// Commands that mutate or observe external desktop state and therefore require a fresh post-action screenshot & Tier 2 feedback turn.
    public nonisolated static let observationRequiringCommands: Set<SkydiveAppEvent.Command.Kind> =
        Set(SkydiveAppEvent.Command.Kind.allCases).subtracting(overlayAndLocalOnlyCommands)

    /// Direct external OS input commands that mutate macOS focus, pointer, or window state.
    public nonisolated static let externalOSActionCommands: Set<SkydiveAppEvent.Command.Kind> = [
        .move, .click, .scroll, .press, .hold, .release, .text, .hotkey
    ]

    /// Direct external OS keyboard commands that require Composer focus to be released beforehand
    /// so injected keystrokes never type back into Copilot Skydive's own input box.
    public nonisolated static let externalOSKeyboardCommands: Set<SkydiveAppEvent.Command.Kind> = [
        .text, .press, .hotkey, .hold
    ]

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

    /// Tracks successful mutations across response batches, not previews or queued commands.
    private struct VisualProgress {
        private(set) var count = 0
        private var recent: [String] = []
        private let originalRequest: String
        var paused = false

        init(request: String = "") {
            // Keep the goal as bounded, quoted context, not another executable user request.
            originalRequest = String(request.prefix(160)).debugDescription
        }

        mutating func record(_ command: SkydiveAppEvent.Command) {
            paused = false
            var description = command.kind.rawValue
            if let ink = command.ink {
                description += " \(ink.tool.rawValue) \(ink.gesture.rawValue)"
                if let point = ink.points.last, point.isAbsolute {
                    description += String(format: " at %.0f,%.0f", point.x, point.y)
                }
            } else if let operation = command.canvasOperation {
                description += " \(operation.rawValue)"
            }
            if let canvas = command.placement?.canvasID {
                description += " on \(canvas.prefix(32))"
            }
            if let id = command.placement?.id {
                description += " id \(id.prefix(32))"
            }
            count += 1
            if recent.count == 5 { recent.removeFirst() }
            recent.append(description)
        }

        var summary: String {
            "Original request (already started, do not replay completed steps): \(originalRequest). "
                + "Visual commands applied: \(count) (latest: \(recent.joined(separator: ", ")))."
        }
    }

    // MARK: - Subsystems & Public Surface

    public let state: AppState
    public private(set) var telemetry: TelemetryLogger
    public let vfsMemory: VFSMemoryStore
    public let memoryConsolidator: MemoryConsolidator
    public let actionGate: ActionGate
    public let audio: AudioCaptureEngine
    public let voiceCuePlayer: VoiceCueSoundPlayer

    public let appSession: SkydiveAppSession
    public let actionSafetyPolicy: ActionSafetyPolicy
    public let confirmHUDController: ConfirmReviewHUDController
    public let drawingOverlay: DesktopDrawingOverlay
    public let canvasWindows: DesktopCanvasWindows
    public let inkLayer: InkLayer
    public let faceAnchorTracker: FaceAnchorTracker
    public let accessibilityPresentation: AccessibilityTreePresentation
    public let physicalMonitor: PhysicalInputMonitor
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
    /// Optional test hook supplying deterministic Spotlight WindowServer snapshots (for macOS 27.3
    /// `com.apple.campo` pre-hotkey/post-hotkey Guard 2 verification without disturbing `env.isSpotlightVisible` tests).
    internal var spotlightWindowSnapshotProvider: (@Sendable () -> SpotlightWindowSnapshot?)?
    internal var dismissSpotlightWindowForTesting: ((SpotlightDismissalTarget) -> Bool)?
    /// Tracks a Spotlight window eagerly bound by `hotkey spotlight` within the current turn so
    /// subsequent rounds in the SAME turn (e.g. `press cmd+a` + `text ...` to refine/retry)
    /// preserve `.spotlightHotkey` intent instead of failing with `sensitive_overlay_active`,
    /// while flagging that the next Round-2+ `text` must capture a fresh pre-retype Gate-3 baseline.
    internal struct TurnOpenedSpotlightState: Equatable, Sendable {
        let turnEpoch: UInt64
        let verifiedFocus: SpotlightWindowSnapshot.QueryFocus
        let underlyingAppPID: pid_t?
        /// Editing a focused query does not imply we created the overlay or may dismiss it.
        let dismissalTarget: SpotlightDismissalTarget?
        var requiresHotReuseRefreshOnNextText: Bool
        /// True once non-empty `text <query>` succeeded into this verified Spotlight window in this turn.
        var deliveredQueryText: Bool
        /// Focus generation captured when Spotlight was verified `.queryReady` / received `text`.
        var verifiedFocusGeneration: UInt64

        init(
            turnEpoch: UInt64,
            verifiedFocus: SpotlightWindowSnapshot.QueryFocus,
            underlyingAppPID: pid_t?,
            dismissalTarget: SpotlightDismissalTarget? = nil,
            requiresHotReuseRefreshOnNextText: Bool = false,
            deliveredQueryText: Bool = false,
            verifiedFocusGeneration: UInt64 = ExternalAppTracker.shared.currentFocusGeneration
        ) {
            self.turnEpoch = turnEpoch
            self.verifiedFocus = verifiedFocus
            self.underlyingAppPID = underlyingAppPID
            self.dismissalTarget = dismissalTarget
            self.requiresHotReuseRefreshOnNextText = requiresHotReuseRefreshOnNextText
            self.deliveredQueryText = deliveredQueryText
            self.verifiedFocusGeneration = verifiedFocusGeneration
        }
    }

    /// Optional production-seam test hook overriding only the final live WindowServer/AX Spotlight probe
    /// while still exercising the full production `makeKeyboardTargetGuard()` Gate 2 closure.
    internal var liveSpotlightSnapshotProbeForTesting: (@Sendable () -> SpotlightWindowSnapshot?)?
    /// Optional production-seam test hook capturing `(identifyFocusedQuery, includeResultDigest)` flags
    /// passed by Gate 1 / Gate 2 / Gate 3 live Spotlight probes.
    internal var liveSpotlightLiveQueryForTesting: (@Sendable (_ identifyFocusedQuery: Bool, _ includeResultDigest: Bool) -> SpotlightWindowSnapshot?)?
    /// Optional production-seam `@Sendable` window-ID probe exercised by production Gate 2 wiring.
    internal var liveWindowIDProbeForTesting: (@Sendable (pid_t) -> CGWindowID?)?
    /// Optional production-seam `@Sendable` modal-sheet probe exercised by production Gate 2 wiring.
    internal var liveModalSheetProbeForTesting: (@Sendable (pid_t) -> Bool)?
    /// Optional test hook supplying deterministic 3-state `ForegroundFocusObservation` readings (Issue #74).
    internal var focusObservationProvider: (@Sendable (pid_t?, CGWindowID?) -> ForegroundFocusObservation)?
    /// Optional test hook supplying deterministic `KeyboardTargetGuard.Probes` (Issue #98).
    internal var keyboardTargetGuardProbes: KeyboardTargetGuard.Probes?
    /// Bounded wait window while confirming original PID/window focus after transient passive overlay flicker.
    internal var transientOverlayReverifyTimeoutNs: UInt64 = DesktopSession.defaultTransientOverlayReverifyTimeoutNs
    /// Bounded wait window verifying Spotlight hot-reuse query/result refresh before `press enter`.
    internal var spotlightHotReuseRefreshTimeoutNs: UInt64 = SpotlightInputPolicy.hotReuseRefreshTimeoutNs
    /// Expected keyboard target established by prior intent (turn screenshot, `click`, `hotkey spotlight`,
    /// or focus-establishing shortcut) — never unconditionally self-seeded at `text` time.
    internal var expectedKeyboardTarget: ExpectedKeyboardTarget?
    // A failed focus lease belongs to the user turn, not to one streamed model response.
    internal var keyboardFocusLoss: KeyboardFocusLoss?
    internal var expectedKeyboardModalSheet: Bool?
    /// Spotlight overlay opened by `hotkey spotlight` in the active turn; cleared automatically when
    /// Spotlight closes/swaps, the underlying target app changes, or the turn ends.
    internal var spotlightOpenedByCurrentTurn: TurnOpenedSpotlightState?
    /// Turn-owned Spotlight window retained across a `.spotlightNotQueryReady` lease revocation when
    /// fail-clean did not dismiss it, enabling cross-round self-healing ONLY for submit/selection keys
    /// (`press enter`/`up`/`down`/`tab`) once that exact search panel is freshly verified `.resultReady`
    /// or `.queryReady` with zero focus drift and zero external editable focus.
    internal var revokedSpotlightRecoveryCandidate: TurnOpenedSpotlightState?
    /// Client-side monotonic Spotlight hot-reuse query revision counter.
    internal var spotlightQueryRevisionCounter: UInt64 = 0
    /// Wall-clock provider (kept strictly separate from monotonic fragment/chain TTL clocks).
    internal var nowProvider: () -> CFAbsoluteTime = { CFAbsoluteTimeGetCurrent() }
    /// Monotonic uptime clock (seconds) shared by voice fragment/chain TTL, latency milestones, and speculative cooldowns.
    internal var monotonicNowProvider: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Default timeout (ms) for Enterprise Guardrail Hard Approval gates (overridable in unit tests).
    internal var hardApprovalDurationMs: Double = 15_000.0
    /// Lightweight polling cadence (ns) for target window/app drift detection while Hard Approval HUD is shown.
    internal var reviewTargetDriftPollIntervalNs: UInt64 = 120_000_000

    private struct ApprovedGuardrailDispatchContext {
        let review: SkydiveAppSession.PendingConfirmReview
        let source: String
        let ruleID: String
        let clickPoint: CGPoint?
    }

    private struct ReviewExecutionBlockNotice {
        let reviewID: UUID
        let turnEpoch: UInt64
        let responseGeneration: UInt64?
        let reason: String
    }

    private struct PartialCancelledReviewUtterance: Equatable {
        let uid: String?
        let itemID: String?
    }

    private enum PendingReviewWaitOutcome: Equatable {
        case approved(review: SkydiveAppSession.PendingConfirmReview, source: String)
        case elapsed(review: SkydiveAppSession.PendingConfirmReview)
        case expired(reviewID: UUID)
        case cancelled(reviewID: UUID, source: String)
        case invalidated(reviewID: UUID, reason: String)
    }

    private enum EnterpriseGuardrailOutcome {
        case allow
        case approvedPendingFinalVerify(ApprovedGuardrailDispatchContext)
        case approvedButBlocked(reviewID: UUID, source: String, ruleID: String, reason: String, message: String)
        case blocked(String)
    }

    private var activeReviewDeadlineTask: Task<Void, Never>?
    private var activeReviewDriftMonitorTask: Task<Void, Never>?
    private var activeReviewAXEnrichmentTask: Task<Void, Never>?
    private var activeReviewWorkspaceObserver: NSObjectProtocol?
    private var activeReviewWaiter: (reviewID: UUID, continuation: CheckedContinuation<PendingReviewWaitOutcome, Never>)?
    private var lastReportedReviewOutcomeID: UUID?
    private var lastReviewExecutionBlock: ReviewExecutionBlockNotice?
    private var pendingConfirmDispatchContext: (epoch: UInt64, responseGeneration: UInt64?)?
    private var softReviewClosedGeneration: UInt64?
    private var reviewIDAtSpeechStartByUID: [String: UUID?] = [:]
    private var reviewIDAtSpeechStartOrder: [String] = []
    private var latestSpeechStartReviewID: UUID? = nil
    private var hasLatestSpeechStartReviewBinding: Bool = false
    private var partialCancelledReviewUtterances: [PartialCancelledReviewUtterance] = []

    internal let config: EnvConfig
    private let auth: AuthProvider
    internal let realtime: RealtimeTransport
    internal let env: DesktopEnvironment
    private nonisolated let telemetryStorageLock = NSLock()
    private nonisolated(unsafe) var _telemetryStorage: TelemetryLogger
    private nonisolated func currentTelemetry() -> TelemetryLogger {
        telemetryStorageLock.withLock { _telemetryStorage }
    }
    private nonisolated let cursorEpochLock = NSLock()
    private nonisolated(unsafe) var _cursorDismissEpoch: UInt64 = 0
    private var isExecutingStandaloneCommandForTesting: Bool = false
    private nonisolated func currentCursorDismissEpoch() -> UInt64 {
        cursorEpochLock.withLock { _cursorDismissEpoch }
    }
    private func bumpCursorDismissEpoch() {
        cursorEpochLock.withLock { _cursorDismissEpoch &+= 1 }
    }
    /// Maximum LLM turns per user request (`0` = unlimited).
    private let maxContinuationTurns: Int
    /// Safety cap on atomic commands executed within a single LLM response batch.
    private let maxCommandsPerBatch: Int
    /// Maximum screenshots attached per continuation turn (`1` = single final frame at batch end).
    internal let batchScreenshotLimit: Int

    public private(set) var speechOnsetSnapshot: SpeechOnsetSnapshot?
    public private(set) var turnDefaultTargetApp: AppIdentity?
    public internal(set) var lastCapturedGeometry: DisplayGeometry?
    public internal(set) var lastFullScreenGeometry: DisplayGeometry?
    public internal(set) var lastMultiDisplayLayout: MultiDisplayLayout?
    public private(set) var lastPointerScreenPoint: CGPoint?

    internal var latestFrame: CapturedFrame?
    private var lastSentScreen: (epoch: UInt64, snapshot: SleepScreenSnapshot)?
    internal var latestBackdropImage: CGImage?
    internal var resolvedInkTextContrastByID: [UUID: (color: String?, backgroundColor: String?)] = [:]
    internal var inkTextAttachedPIDByID: [UUID: pid_t] = [:]
    internal struct EphemeralInkTextDismissTimer {
        let token: UInt64
        let dwellSeconds: Double
        let task: Task<Void, Never>
    }
    internal var ephemeralInkTextDismissTimersByID: [UUID: EphemeralInkTextDismissTimer] = [:]
    internal var ephemeralInkTextDismissTokenCounter: UInt64 = 0
    internal var inkTextAutoDismissPolicy: InkTextAutoDismissPolicy = .default
    internal var activeEphemeralInkTextDismissCountForTesting: Int {
        ephemeralInkTextDismissTimersByID.count
    }
    internal func scheduledEphemeralInkTextDwellForTesting(id: UUID) -> Double? {
        ephemeralInkTextDismissTimersByID[id]?.dwellSeconds
    }
    internal private(set) var prewarmedFrame: CapturedFrame?
    private var prewarmedFrameStreamSequence: UInt64?
    internal private(set) var warmedSpeechStartFrame: WarmedSpeechStartFrame?
    internal var inFlightVisualWarmupFrame: WarmedSpeechStartFrame?
    internal private(set) var lastExternalActionAt: CFAbsoluteTime = 0
    // A visual edit survives a response rollback but does not invalidate the external app snapshot.
    private var activeTurnVisualProgress = VisualProgress()
    private var pendingVisualSummary: String?
    // A sent header is provisional until the transport commits its response history.
    private var activeTurnDeliveredVisualSummary: String?
    internal private(set) var lastInterruptedActionSummary: String?
    private var currentTurnInputSource: String?
    internal private(set) var unactedVoiceBuffer = UnactedVoiceFragmentBuffer()
    internal private(set) var steeringInbox = SteeringInbox()
    internal private(set) var executionPermit = ExecutionPermit()
    internal private(set) var effectLedger = EffectLedger()
    private struct PendingPartialBrake {
        let uid: String?
        let itemID: String?
    }

    private struct FocusSnapshot {
        let pid: pid_t
        let windowID: CGWindowID?
        let displayID: CGDirectDisplayID?
    }

    private var voiceHolds: [String: Task<Void, Never>] = [:]
    private var pendingBargeInUtteranceUIDs: Set<String> = []
    /// Active follow-up speech utterance UIDs observed while a turn is running (or promoting)
    /// that have not yet finalized, been discarded, or timed out at a continuation hold.
    private var activeTurnFollowUpSpeechUIDs: Set<String> = []
    private enum ContinuationSpeechHoldWakeReason {
        case signalled
        case timeout
        case cancelled
    }
    private var continuationSpeechHoldWaiter: (id: UUID, continuation: CheckedContinuation<ContinuationSpeechHoldWakeReason, Never>)? = nil
    private var continuationSpeechHoldTimedOutEarlyChainID: String? = nil
    internal var continuationSpeechHoldTimeoutMsForTesting: Double? = nil
    internal var isHoldingContinuationForActiveSpeechForTesting: Bool {
        continuationSpeechHoldWaiter != nil
    }
    private struct PreActionSleepBaseline: Sendable {
        var sample: ScreenCaptureManager.StreamThumbnailSample?
        var pid: pid_t?
        var displayID: CGDirectDisplayID?
    }
    private nonisolated let preActionSleepBaselineLock = OSAllocatedUnfairLock(initialState: PreActionSleepBaseline())
    internal var activeVoiceHoldCountForTesting: Int { voiceHolds.count }
    private var pendingPartialBrakes: [PendingPartialBrake] = []
    private var hasAnonymousPartialBrake = false
    private var holdFocusBaseline: FocusSnapshot?
    private var focusDriftedDuringVoiceHold = false
    private final class PhysicalYieldDispatchState: @unchecked Sendable {
        struct Decision {
            let shouldYield: Bool
            let shouldDismissCursorOnly: Bool
            let capturedEpoch: UInt64
            let didBlockPermit: Bool
        }

        private let lock = NSLock()
        private var hasActiveTurn = false
        private var turnEpoch: UInt64 = 0
        private var isAgentCursorVisible = false
        private var executingScope: DesktopInput.CommandInputScope? = nil
        private var isExecutingSleep = false
        private var queuedScopes: Set<DesktopInput.CommandInputScope> = []
        private var agentHeldScopes: Set<DesktopInput.CommandInputScope> = []
        private var isYieldingToPhysicalInput = false
        private weak var activePermit: ExecutionPermit? = nil

        func update(
            hasActiveTurn: Bool,
            turnEpoch: UInt64,
            isAgentCursorVisible: Bool,
            executingScope: DesktopInput.CommandInputScope?,
            isExecutingSleep: Bool,
            queuedScopes: Set<DesktopInput.CommandInputScope>,
            agentHeldScopes: Set<DesktopInput.CommandInputScope>,
            isYieldingToPhysicalInput: Bool,
            activePermit: ExecutionPermit?
        ) {
            lock.withLock {
                self.hasActiveTurn = hasActiveTurn
                self.turnEpoch = turnEpoch
                self.isAgentCursorVisible = isAgentCursorVisible
                self.executingScope = executingScope
                self.isExecutingSleep = isExecutingSleep
                self.queuedScopes = queuedScopes
                self.agentHeldScopes = agentHeldScopes
                self.isYieldingToPhysicalInput = isYieldingToPhysicalInput
                self.activePermit = activePermit
            }
        }

        /// Synchronously evaluates whether `scope` conflicts with currently executing, queued, or
        /// agent-held inputs (even during SSE idle gaps) and immediately adds `.physicalYield` on
        /// the active `ExecutionPermit` outside this lock when conflicting. Also detects when
        /// `AgentCursor` is visible during LLM thinking so hardware cursor returns immediately.
        func evaluateYield(for scope: PhysicalInputScope) -> Decision {
            let (conflicts, alreadyYielding, cursorOnly, epoch, permit): (Bool, Bool, Bool, UInt64, ExecutionPermit?) = lock.withLock {
                guard hasActiveTurn else {
                    let dismissCursor = isAgentCursorVisible && (scope == .pointer || scope == .click)
                    return (false, false, dismissCursor, turnEpoch, nil)
                }
                var hit = false
                if let exec = executingScope, scope.conflicts(with: exec) {
                    hit = true
                }
                if !hit && scope == .click && isExecutingSleep {
                    hit = true
                }
                if !hit && queuedScopes.contains(where: { scope.conflicts(with: $0) }) {
                    hit = true
                }
                if !hit && agentHeldScopes.contains(where: { scope.conflicts(with: $0) }) {
                    hit = true
                }
                let shouldDismissOnly = !hit && !isYieldingToPhysicalInput && isAgentCursorVisible && (scope == .pointer || scope == .click)
                return (hit, isYieldingToPhysicalInput, shouldDismissOnly, turnEpoch, hit ? activePermit : nil)
            }
            if conflicts, let permit {
                permit.addBlocker(.physicalYield)
                return Decision(shouldYield: true, shouldDismissCursorOnly: false, capturedEpoch: epoch, didBlockPermit: true)
            }
            return Decision(
                shouldYield: conflicts || alreadyYielding,
                shouldDismissCursorOnly: cursorOnly,
                capturedEpoch: epoch,
                didBlockPermit: false
            )
        }
    }

    private let physicalYieldDispatchState = PhysicalYieldDispatchState()
    internal private(set) var pendingPhysicalYieldFence: PhysicalYieldFence? = nil
    internal var yieldingToPhysicalInput: Bool { pendingPhysicalYieldFence != nil }
    private var physicalYieldHardRefusalMetadata: ResponseTerminalMetadata? = nil
    /// Optional test hook overriding sleep inside the physical-yield quiet/fresh-capture loop.
    internal var physicalYieldSleepOverride: (@Sendable (UInt64) async -> Void)? = nil
    private var yieldingResponseGeneration: UInt64?
    internal var yieldingResponseGenerationForTesting: UInt64? { yieldingResponseGeneration }
    private var transportCancellation: Task<Void, Never>?
    internal var yieldingToSteering: Bool { !steeringInbox.pending.isEmpty }
    private var activeTurnRawVoicePrompt: String?
    private var activeTurnStartedAt: CFAbsoluteTime?
    /// Non-nil when the active turn intentionally preserved unrelated prior `unactedVoiceBuffer`
    /// fragments (early-planner partial or `supersedingEarlyTurn` handoff), so normal completion
    /// removes ONLY the utterance IDs owned/consumed by this turn instead of wiping the buffer.
    private var activeTurnScopedUnactedUtteranceIDs: Set<String>? = nil
    internal var pendingDisplayNotices: [String] = []
    internal var pendingMemoryUpdateNotices: [String] = []
    internal var pendingUserClearedAnnotationsNotice: String? = nil

    public static let userClearedDesktopAnnotationsNoticeText =
        "User cleared desktop shapes, labels and ink. Tools reset. Start with absolute coordinates."
    internal var unconsolidatedTrajectories: [MemoryTrajectoryRecord] = []
    private var activeTurnUserPrompt: String = ""
    private var activeTurnFrontmostApps: [String] = []
    private var activeTurnExecutedMemoryCommands: [MemoryExecutedCommand] = []
    private var activeTurnAppliedLongTermMemoryPatch = false
    private var activeTurnAppliedAnyVFSPatch = false
    private var memoryConsolidationTask: Task<Void, Never>?
    private var memoryConsolidationTaskID: UInt64 = 0
    private var consolidationRetryCount: Int = 0
    private nonisolated static let maxConsolidationRetries: Int = 3
    private var pendingVFSPatchTasks: [UUID: Task<Void, Never>] = [:]
    internal var lastObservedDisplayTopology: [DisplayTopologyEntry]?
    private var cursorSpeedCancellable: AnyCancellable?
    private var screenParametersCancellable: AnyCancellable?
    private var faceTrackingAppVisibilityCancellable: AnyCancellable?
    private var screenLockCancellables: Set<AnyCancellable> = []
    private var isScreenLockedByNotification: Bool = false
    private var isConsoleSessionInactive: Bool = false
    internal var frameInvalidationGeneration: UInt64 = 0
    /// Optional deterministic test hook overriding macOS screen-lock detection (`Issue #102`).
    internal var screenLockStateProviderForTesting: (() -> Bool)? = nil
    /// Optional test hook overriding live OS `SecureInputFocus.isScreenLocked()` probe to verify notification self-healing.
    internal var liveScreenLockProbeForTesting: (() -> Bool)? = nil

    private enum VoiceAudioForwardItem: Sendable {
        case pcm(UInt64, Data)
        case clearBuffer
    }
    private var pcmForwardingContinuation: AsyncStream<VoiceAudioForwardItem>.Continuation?
    private var pcmForwardingTask: Task<Void, Never>?
    private var activeTurnTask: Task<Void, Never>?
    private var activeTurnTaskID: UInt64 = 0
    internal private(set) var speechOnsetTask: Task<CapturedFrame?, Never>?
    internal var visualKVWarmupTask: Task<Void, Never>?
    private var commandRunnerTask: Task<Void, Never>?
    private var commandRunnerTaskID: UInt64 = 0
    private var finalizeResponseTask: Task<Void, Never>?
    private var finalizeResponseTaskID: UInt64 = 0
    internal var pendingCommands: [(rawLine: String, command: SkydiveAppEvent.Command, streamingInkTextID: UUID?)] = []

    private nonisolated let finalizingStreamingInkTextLock = NSLock()
    private nonisolated(unsafe) var _finalizingStreamingInkTextID: UUID? = nil

    internal nonisolated func setFinalizingStreamingInkTextID(_ id: UUID?) {
        finalizingStreamingInkTextLock.withLock {
            _finalizingStreamingInkTextID = id
        }
    }

    internal nonisolated func consumeFinalizingStreamingInkTextID() -> UUID? {
        finalizingStreamingInkTextLock.withLock {
            let current = _finalizingStreamingInkTextID
            _finalizingStreamingInkTextID = nil
            return current
        }
    }

    private var activeTurnLatencyOrigin: TimeInterval? = nil
    private var lastSpeechStoppedAt: TimeInterval? = nil
    private var activeTurnLastMilestoneMs: Double = 0.0
    private var activeTurnLoggedTTFAcknowledge = false
    private var activeTurnLoggedTTFMeaningful = false
    private var pendingStreamedProseTTFMeaningfulMs: Double? = nil
    private var activeTurnLoggedTTFAction = false
    public private(set) var lastResponseTerminalMetadata: ResponseTerminalMetadata? = nil
    private var awaitingVoiceUtteranceFinal = false
    private var voiceUtteranceActive = false

    internal nonisolated static let safetyFilteredNoticeZH =
        "这项请求未能通过服务的安全检查，当前步骤已暂停；此前已完成的操作不会重复。"
    internal nonisolated static let incompleteResponseNoticeZH =
        "本次响应未完整结束，当前步骤已暂停；此前已完成的操作不会重复。"

    private nonisolated static let refusalTemplatePrefixes: [String] = [
        "i'm sorry, but i cannot assist with that request.",
        "i'm sorry, but i can't assist with that request.",
        "i'm sorry, i cannot assist with that request.",
        "i'm sorry, i can't assist with that request.",
        "i am sorry, but i cannot assist with that request.",
        "i am sorry, i cannot assist with that request.",
        "sorry, but i cannot assist with that request.",
        "sorry, i cannot assist with that request.",
        "sorry, i can't assist with that request.",
        "i cannot assist with that request.",
        "i can't assist with that request.",
        "i cannot help with that request.",
        "i can't help with that request.",
        "i'm unable to assist with that request.",
        "i am unable to assist with that request.",
    ]

    private nonisolated static let refusalFirstChunkLeadIns: [String] = [
        "i'm sorry",
        "i am sorry",
        "sorry, i can",
        "sorry, but i can",
        "i cannot assist",
        "i can't assist",
        "i cannot help with",
        "i can't help with",
        "i'm unable to assist",
        "i am unable to assist",
    ]

    /// Holds an un-newlined prose chunk out of the Narration Capsule ONLY when it matches a
    /// standardized English safety-refusal prefix, preventing raw refusal text from flashing on
    /// screen while adding 0 ms latency to all normal Chinese/English prose and `ink text1`.
    internal nonisolated static func shouldHoldRefusalProsePreview(
        _ text: String,
        alreadyHolding: Bool
    ) -> Bool {
        let normalized = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .lowercased()
        guard !normalized.isEmpty else { return false }
        if !alreadyHolding {
            return refusalFirstChunkLeadIns.contains { normalized.hasPrefix($0) }
                || refusalTemplatePrefixes.contains { $0.hasPrefix(normalized) || normalized.hasPrefix($0) }
        }
        // Once a second chunk extends the held prefix, keep holding ONLY while the text remains
        // a prefix/match of a known refusal template; any genuine continuation flushes immediately.
        return refusalTemplatePrefixes.contains { template in
            template.hasPrefix(normalized) || normalized.hasPrefix(template)
        }
    }

    private nonisolated static func localizedNonCompletedNotice(for outcome: ResponseOutcome) -> String {
        switch outcome {
        case .filtered, .refused:
            return safetyFilteredNoticeZH
        case .incompleteUnknown, .outputLimit, .failed, .cancelled, .completed:
            return incompleteResponseNoticeZH
        }
    }

    private nonisolated static func nonCompletedErrorDetail(for outcome: ResponseOutcome) -> String {
        if let reason = outcome.reasonDetail, !reason.isEmpty {
            return "\(outcome.telemetryStatus): \(reason)"
        }
        return outcome.telemetryStatus
    }
    public nonisolated static let defaultSpeechStoppedFinalTimeoutSeconds: TimeInterval = 5.0

    /// Aligns `DesktopSession`'s fallback foreground HUD watchdog with `SKYDIVE_ASR_FINAL_TIMEOUT_SECONDS`
    /// so it never fires before (or when disabled alongside) `AzureTranscriptionClient`'s authoritative deadline.
    public nonisolated static func resolveFallbackSpeechStoppedTimeoutSeconds(from config: EnvConfig) -> TimeInterval {
        guard config[AzureTranscriptionConfiguration.commitFinalTimeoutEnvKey] != nil else {
            return defaultSpeechStoppedFinalTimeoutSeconds
        }
        let asrDeadline = AzureTranscriptionConfiguration.resolveCommitFinalTimeoutSeconds(from: config)
        guard asrDeadline > 0 else {
            return 0.0
        }
        return max(defaultSpeechStoppedFinalTimeoutSeconds, asrDeadline + 2.0)
    }

    internal var speechStoppedFinalTimeoutSeconds: TimeInterval = DesktopSession.defaultSpeechStoppedFinalTimeoutSeconds
    private var speechStoppedWatchdogTask: Task<Void, Never>?
    private var speechStoppedWatchdogGeneration: UInt64 = 0
    internal var isSpeechStoppedWatchdogArmedForTesting: Bool { speechStoppedWatchdogTask != nil }
    internal var isAwaitingVoiceFinalForTesting: Bool { awaitingVoiceUtteranceFinal }
    internal var activeVoiceTelemetryUtteranceIDForTesting: String? { activeVoiceTelemetryUtteranceID }
    private var activeUtteranceID: String?
    private var cancelledUtteranceIDs: Set<String> = []
    private var cancelledUtteranceOrder: [String] = []
    private var stoppedOrSupersededUtteranceIDs: Set<String> = []
    private var stoppedOrSupersededUtteranceOrder: [String] = []
    private var preemptedUtteranceIDs: Set<String> = []
    private var preemptedUtteranceOrder: [String] = []
    private var pendingAnonymousCancelledFinalCount = 0
    private var pendingAnonymousPreemptedFinalCount = 0
    private var hasDeferredPreemptedVoiceFragments = false
    internal var hasDeferredPreemptedVoiceFragmentsForTesting: Bool { hasDeferredPreemptedVoiceFragments }
    private var activeVoiceTelemetryUtteranceID: String? = nil
    private var preemptedTelemetryUtteranceIDByItemID: [String: String] = [:]
    private var pendingAnonymousPreemptedTelemetryUtteranceIDs: [String] = []
    private var activeTurnRawVoiceUtteranceID: String? = nil
    internal var activeTurnRound: Int = 0
    private var activeTurnCallID: String? = nil
    private var memoryRevision: UInt64 = 0
    private var activePromotedSpeculativeID: UUID?

    private static let speculativeTriggerSource = "speech_stopped"

    private struct VoiceUtteranceLedger {
        struct Flags: OptionSet {
            let rawValue: UInt8
            static let stopped = Flags(rawValue: 1 << 0)
            static let speculated = Flags(rawValue: 1 << 1)
            static let mismatchCounted = Flags(rawValue: 1 << 2)
            static let resolved = Flags(rawValue: 1 << 3)
        }
        private var flagsByID: [String: Flags] = [:]
        private var order: [String] = []

        func contains(_ id: String, _ flag: Flags) -> Bool { !id.isEmpty && (flagsByID[id]?.contains(flag) == true) }

        @discardableResult
        mutating func insert(_ id: String, _ flag: Flags) -> Bool {
            guard !id.isEmpty else { return true }
            var current = flagsByID[id] ?? []
            if current.contains(flag) { return false }
            let isNew = (flagsByID[id] == nil)
            current.insert(flag)
            flagsByID[id] = current
            if isNew {
                order.append(id)
                if order.count > 64 { flagsByID.removeValue(forKey: order.removeFirst()) }
            }
            return true
        }

        mutating func removeAll() { flagsByID.removeAll(); order.removeAll() }
    }

    private struct PendingSpeculativeTurn {
        enum LaunchState {
            case launching(task: Task<Void, Never>)
            case active(id: UUID)
            case failed(reason: String)
            case skipped
        }

        let token: UUID
        let partialText: String  // Latest segment only; match the ASR Final before composing.
        let fragments: UnactedVoiceFragmentBuffer
        let attempt: SpeculativeAttemptState
        let onsetMatchesCommitContext: Bool
        let turnEpoch: UInt64
        let frontmostPID: pid_t
        let frontmostWindowID: CGWindowID?
        var displayID: CGDirectDisplayID?
        let memoryRevision: UInt64
        let targetApp: AppIdentity
        let speechOnset: SpeechOnsetSnapshot?
        let telemetryUtteranceID: String?
        let launchedAtMonotonic: TimeInterval
        let launchedAtWall: CFAbsoluteTime
        var frame: CapturedFrame?
        var reusedWarmedScreenshot: Bool = false
        var peekedDisplayNoticeCount: Int
        var peekedIncludedDisplayRecovery: Bool
        var peekedMemoryNoticeCount: Int
        var peekedInterruptedActionSummary: String?
        var peekedVisualSummary: String?
        var peekedUserClearedAnnotationsNotice: String?
        var launchState: LaunchState
    }

    private struct SessionPartialClauseTimeline {
        var utteranceID: String
        var speechStartedAt: TimeInterval
        var firstPartialAt: TimeInterval?
        var lastPartialNormalized: String?
        var partialRevisionCount: Int = 0
        var firstActionableClauseAt: TimeInterval?
        var clausePrefixCandidate: String?
        var speechStoppedAt: TimeInterval?
        var hadStablePartial: Bool = false
    }

    public let cloudDecisionSidecar: CloudDecisionSidecarClient
    public let speakerEmbeddingEngine: SpeakerEmbeddingEngine
    public let speakerProfileStore: SpeakerProfileStore
    public let voiceAdmissionPolicy: VoiceAdmissionPolicy
    public let recentAmbientBuffer: RecentAmbientBuffer
    public let dualRailDiarizationClient: DualRailDiarizationClient
    public let activeCallHintDetector: ActiveCallHintDetector
    public let speakerAudioTap: VoiceSpeakerAudioTap
    private struct PendingVoiceAdmissionContext {
        let match: SpeakerMatchResult?
        let mode: VoiceInteractionMode
    }

    private struct EarlyPlannerTurnState {
        let speechChainID: String
        /// Full cumulative chain transcript prefix dispatched through the latest early stage.
        var dispatchedPartialText: String
        let decisionElapsedMs: Double
        var turnEpoch: UInt64
        var evaluationSequence: UInt64
        var stageCount: Int
        var utteranceIDs: [String]
        var committedDeferredEntries: [SpeechChainTracker.DeferredFragment]
        var dispatchedPrefixes: [String]
        /// Cumulative chain transcript prefix settled with >= 1 executed external OS action.
        var cumulativeExecutedPrefix: String?
        var completedActionStageCount: Int = 0
        var lastStageExecutedExternalActions: Bool = false
        var isRunning: Bool
        var completedAtMonotonic: TimeInterval?
        var lastCloudCancelScore: Double?
        var localCorrection = false
        var hardRefusalOutcome: ResponseOutcome? = nil
    }

    // Both early paths converge here *after* Final. This is a one-shot continuation of
    // the current turn, not another speech chain or a replacement user turn.
    private struct AdditiveContinuation {
        let turnEpoch: UInt64
        let dispatchedPartial: String
        let finalText: String
        let utteranceID: String?
        let utteranceIDs: [String]
        let prompt: String  // May include model-only composition markers; never show them in the HUD.
    }
    private var pendingAdditiveContinuation: AdditiveContinuation?

    private struct PendingCloudDecisionDelivery: Sendable {
        let result: CloudDecisionResult
        let cancelGen: UInt64
        let expectedEpoch: UInt64
    }

    private struct PendingCloudDecisionQueueState: Sendable {
        var items: [PendingCloudDecisionDelivery] = []
        var draining: Bool = false
    }

    public nonisolated static let livePartialTier2Header =
        "[Live partial — user is still speaking: start ONLY the clearly stated leading step(s); do NOT guess unfinished details or submit/send/delete/pay/approve until the user finishes.]"

    public nonisolated static func earlyRelayStageTier2Header(
        earlierExecutedPrefix: String,
        stageIndex: Int
    ) -> String {
        let sanitized = earlierExecutedPrefix
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\"", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let bounded = String(sanitized.prefix(200))
        return "[Live partial stage \(stageIndex) — user is still speaking; earlier prefix \"\(bounded)\" already executed: continue ONLY with this incremental step from the fresh screenshot, do NOT repeat earlier steps, and do NOT guess unfinished details or submit/send/delete/pay/approve until the user finishes.]"
    }

    public nonisolated static func earlyTurnCompletedContinuationHeader(earlierPartial: String) -> String {
        let sanitized = earlierPartial
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\"", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let bounded = String(sanitized.prefix(200))
        return "[User finished speaking; earlier partial \"\(bounded)\" already started — continue with only the remaining step(s), do not repeat completed steps]"
    }

    private struct PendingSpeculativeSemanticVerify {
        let token: UUID
        let finalPrompt: String
        let utteranceID: String?
        let chainID: String?
    }

    internal private(set) var speechChainTracker = SpeechChainTracker()
    private var activeEarlyPlannerTurn: EarlyPlannerTurnState? = nil
    private var earlyHandoffVerifyTask: Task<Void, Never>? = nil
    private var earlyHandoffVerifyGeneration: UInt64 = 0
    private var pendingEarlyPartialHeaderNotice: String? = nil
    private var cloudDecisionEvalTask: Task<Void, Never>? = nil
    private var pendingSidecarReleaseTask: Task<Void, Never>? = nil
    private var cloudDecisionCancelGeneration: UInt64 = 0
    private var cloudDecisionEvalDispatchToken: UInt64 = 0
    private nonisolated let pendingCloudDecisionQueueLock = OSAllocatedUnfairLock(initialState: PendingCloudDecisionQueueState())
    private var pendingVoiceAdmissionContext: PendingVoiceAdmissionContext? = nil
    public var isPushToTalkActive: Bool = false
    private var pttActiveAtSpeechStartByUID: [String: Bool] = [:]
    private var pttActiveAtSpeechStartOrder: [String] = []
    internal var speakerMatchOverrideForTesting: ((_ utteranceID: String?, _ transcript: String) -> SpeakerMatchResult?)? = nil
    private var steeringCoalescer = SteeringFragmentCoalescer()
    private var steerCoalesceTimerTask: Task<Void, Never>?
    private var steerCoalesceTimerID: UInt64 = 0
    private var activePartialClauseTimeline: SessionPartialClauseTimeline?
    internal var isSteerCoalesceTimerArmedForTesting: Bool { steerCoalesceTimerTask != nil }
    internal var hasActiveEarlyPlannerTurnForTesting: Bool { activeEarlyPlannerTurn != nil }
    internal var isEarlyPlannerTurnRunningForTesting: Bool { activeEarlyPlannerTurn?.isRunning == true }
    internal var isEarlyHandoffVerificationBlockingForTesting: Bool {
        executionPermit.hasBlocker(.earlyHandoffVerification)
    }
    internal var earlyPlannerStageCountForTesting: Int { activeEarlyPlannerTurn?.stageCount ?? 0 }
    internal var earlyPlannerExecutedPrefixForTesting: String? { activeEarlyPlannerTurn?.cumulativeExecutedPrefix }
    private func isUnfinalizedEarlyPlannerTurn(epoch: UInt64) -> Bool {
        guard let early = activeEarlyPlannerTurn,
              early.turnEpoch == epoch,
              early.isRunning,
              pendingAdditiveContinuation == nil else {
            return false
        }
        return true
    }
    internal func awaitCloudDecisionEvaluationForTesting() async {
        await cloudDecisionEvalTask?.value
        drainEnqueuedCloudDecisionResults()
    }
    internal func awaitEarlyHandoffVerificationForTesting() async {
        await earlyHandoffVerifyTask?.value
    }
    internal func awaitSpeculativeSemanticVerificationForTesting() async {
        await speculativeSemanticVerifyTask?.value
    }
    internal func deliverCloudDecisionForTesting(_ result: CloudDecisionResult) {
        handleCloudDecisionResult(result, expectedEpoch: turnEpoch)
    }

    private var pendingSpeculativeTurn: PendingSpeculativeTurn?
    private var speculativeSemanticVerifyTask: Task<Void, Never>?
    private var speculativeSemanticVerifyGeneration: UInt64 = 0
    private var pendingSpeculativeSemanticVerify: PendingSpeculativeSemanticVerify?
    private var voiceUtteranceLedger = VoiceUtteranceLedger()
    internal private(set) var speculativeMismatchStreak = 0
    internal private(set) var speculativeMismatchCooldownUntil: TimeInterval?
    private var speculativePromotionTask: Task<Void, Never>?
    private var speculativePromotionTaskID: UInt64 = 0
    private var isPromotingSpeculative = false
    private var isReplayingPromotedSpeculative = false
    private var deferredPostPromoteEvents: [(event: RealtimeEvent, responseGeneration: UInt64?)] = []
    internal var activeDisplayIDProviderForTesting: (() -> CGDirectDisplayID)?
    internal var frontmostWindowIDProviderForTesting: ((pid_t) -> CGWindowID?)?
    internal var wallClockNowProvider: () -> CFAbsoluteTime = { CFAbsoluteTimeGetCurrent() }
    internal var liveStreamThumbnailSampleProvider: ((CGDirectDisplayID?) -> ScreenCaptureManager.StreamThumbnailSample?)?
    internal var recentStreamThumbnailsProvider: ((CGDirectDisplayID?) -> [ScreenCaptureManager.StreamThumbnailSample])?

    internal var hasPendingSpeculativeTurnForTesting: Bool {
        pendingSpeculativeTurn != nil
    }

    internal var cancelledUtteranceIDsForTesting: Set<String> {
        cancelledUtteranceIDs
    }

    internal var activeUtteranceIDForTesting: String? {
        activeUtteranceID
    }

    internal var activeResponseGenerationForTesting: UInt64? {
        activeResponseGeneration
    }

    internal var pendingCancelledFinalCountForTesting: Int {
        cancelledUtteranceIDs.count + pendingAnonymousCancelledFinalCount
    }

    internal nonisolated let epochCoordinator = TurnEpochCoordinator()
    internal var turnEpoch: UInt64 { epochCoordinator.currentEpoch }
    private var responseInFlight = false
    private var activeResponseGeneration: UInt64?
    private var activeTurnAwaitingCompletion = false
    private var hasActiveTurn = false {
        didSet {
            if hasActiveTurn != oldValue {
                physicalMonitor.setObservationActive(hasActiveTurn)
            }
            syncPhysicalYieldDispatchState()
        }
    }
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
    internal var stepCount = 0
    private var completedModelTurns = 0
    // One check per transition kind per user turn (at most two), not per streamed response.
    private enum TransitionRecheck: String {
        case spotlight = "spotlight_unresolved"
        case softWait = "trailing_soft_sleep"
    }
    private var checkedTransitions: Set<TransitionRecheck> = []
    /// Per-user-turn 1-shot budget allowing `stop` after parse/command errors to self-heal once.
    private var stopErrorSelfHealUsedInTurn = false
    private var turnCommandIndex = 0
    private var transcriptBuffer = ""
    private var latestAssistantReply = ""
    private var turnPromptSentAt: CFAbsoluteTime?
    private var lastRoundTripSeconds: Double?
    internal var lastFrameMonotonicSeconds: Double = ProcessInfo.processInfo.systemUptime
    /// Monotonic timestamp of the picture actually supplied to the active model response generation.
    /// Kept strictly separate from `lastFrameMonotonicSeconds` so local mid-batch post-action captures
    /// never unlock late commands emitted by an earlier response that hasn't seen that screenshot yet.
    internal var modelObservedPictureTime: Double = 0.0
    private var loggedSessionStart = false
    internal var lastSyncedPictureWidth: Int?
    internal var lastSyncedPictureHeight: Int?
    internal var lastSyncedPointsPerPixel: Double?
    internal var lastSyncedSystemPromptChars: Int

    internal struct ReplyTurnState {
        struct ActiveStreamingInkText: Equatable {
            var id: UUID
            var lastText: String
            var point: SkydiveAppEvent.Point
            var color: String?
            var size: Double?
            var idName: String? = nil
            var trackFace: Bool = false
        }

        var parser = DesktopCommandSyntax.ReplyStreamParser()
        var proseLines: [String] = []
        var visualReplyTexts: [String] = []
        var confirmedSummaries: [String] = []
        var uncertainSummaries: [String] = []
        var errorDiagnostics: [String] = []
        var executedCommands: [SkydiveAppEvent.Command.Kind] = []
        var executedCommandEntries: [SkydiveAppEvent.Command] = []
        /// Count of commands that actually completed cleanly with real effect (excludes blocked,
        /// failed, and pure control `stop`/`hangup` commands).
        var effectiveCompletedCommandCount: Int = 0
        struct BatchScreenshotMetadata {
            let outboundJPEG: Data
            let geometry: DisplayGeometry
            let sleepSnapshot: SleepScreenSnapshot?
        }

        var batchExecutedCount: Int = 0
        var batchScreenshots: [BatchScreenshot] = []
        var batchScreenshotMetadata: [BatchScreenshotMetadata] = []
        var lastExecutedCommand: SkydiveAppEvent.Command? = nil
        var lastExecutedCommandAt: CFAbsoluteTime? = nil
        var lastPointerAction: (kind: SkydiveAppEvent.Command.Kind, screenPoint: CGPoint)? = nil
        var hadPointerCommandInBatch: Bool { lastPointerAction != nil }
        var batchInitialFrontmostPID: pid_t = 0
        var observedForegroundAppSwitch = false
        var abortedBatchOnError = false
        var requiresFreshObservation = false
        var awaitingSpotlightVerification = false
        var preHotkeySpotlightSnapshot: SpotlightWindowSnapshot? = nil
        var coldSpotlightLaunchAt: TimeInterval? = nil
        var spotlightLaunchUnderlyingAppPID: pid_t? = nil
        var activeKeyboardTransaction: KeyboardInputTransaction? = nil
        var spotlightHotReuseState: SpotlightHotReuseState? = nil
        var lastVerifiedSpotlightState: SpotlightOverlayState? = nil
        var lastVerifiedSpotlightQueryFocus: SpotlightWindowSnapshot.QueryFocus? = nil
        var lastVerifiedSpotlightResultReadyWindowID: Int? = nil
        var lastVerifiedSpotlightWindowIDs: Set<Int>? = nil
        var rapidPressBurstWatchdog = RapidPressBurstWatchdog()
        var consecutiveRapidPressCount: Int = 0
        var rapidPressRunInitialPID: pid_t = 0
        var rapidPressRunInitialWindowID: CGWindowID? = nil
        var rapidPressRunInitialReading: RapidPressBurstWatchdog.ThumbnailReading? = nil
        var batchBaselineThumb: [UInt8]? = nil
        var dismissedAnnotationInTurn = false
        var closedBySoftReview = false
        var stoppedByControlCommand = false
        var hungUpByControlCommand = false
        var terminationQueued = false
        var rejectRemainingResponse = false
        var hasTerminatedByControlCommand: Bool {
            stoppedByControlCommand || hungUpByControlCommand
        }
        var isLockedAgainstFurtherStreamItems: Bool {
            hasTerminatedByControlCommand || terminationQueued || rejectRemainingResponse
        }
        var patchBufferLines: [String] = []
        var insidePatchBlock = false
        var patchSummaries: [String] = []
        var receivedTextDelta = false
        var loggedFirstToken = false
        var loggedFirstCommandDispatch = false
        var rawAssistantText = ""
        var activeStreamingInkText: ActiveStreamingInkText? = nil
        var dismissedStreamingText1 = false
        var streamedPartialProse: String? = nil
        var deferredRefusalProse: String? = nil
        var heldRefusalProseLine: String? = nil
        var flushedDeferredRefusalProse = false
        var executingCommandKind: SkydiveAppEvent.Command.Kind? = nil
        var executingCommand: SkydiveAppEvent.Command? = nil

        mutating func reset(continuing: Bool = false, preserveSpotlightVerification: Bool = false) {
            let bounds = parser.pictureBounds
            let savedAwaitingSpotlight = preserveSpotlightVerification ? awaitingSpotlightVerification : false
            let savedPreHotkeySnapshot = preserveSpotlightVerification ? preHotkeySpotlightSnapshot : nil
            let savedLaunchUnderlyingPID = preserveSpotlightVerification ? spotlightLaunchUnderlyingAppPID : nil
            parser = DesktopCommandSyntax.ReplyStreamParser(pictureBounds: bounds)
            proseLines.removeAll()
            visualReplyTexts.removeAll()
            confirmedSummaries.removeAll()
            uncertainSummaries.removeAll()
            errorDiagnostics.removeAll()
            executedCommands.removeAll()
            executedCommandEntries.removeAll()
            effectiveCompletedCommandCount = 0
            batchExecutedCount = 0
            batchScreenshots.removeAll()
            batchScreenshotMetadata.removeAll()
            lastExecutedCommand = nil
            lastExecutedCommandAt = nil
            lastPointerAction = nil
            batchInitialFrontmostPID = 0
            observedForegroundAppSwitch = false
            abortedBatchOnError = false
            requiresFreshObservation = false
            awaitingSpotlightVerification = savedAwaitingSpotlight
            preHotkeySpotlightSnapshot = savedPreHotkeySnapshot
            // A deferred verification can authorize typing, never adopt a new window for dismissal.
            coldSpotlightLaunchAt = nil
            spotlightLaunchUnderlyingAppPID = savedLaunchUnderlyingPID
            // The model may split text and its Return across two responses. Keep
            // the original Gate 3 window, sheet, generation and query evidence.
            if !continuing || activeKeyboardTransaction?.deliveryState != .fullyDelivered {
                activeKeyboardTransaction = nil
                spotlightHotReuseState = nil
            }
            lastVerifiedSpotlightState = nil
            lastVerifiedSpotlightQueryFocus = nil
            lastVerifiedSpotlightResultReadyWindowID = nil
            lastVerifiedSpotlightWindowIDs = nil
            rapidPressBurstWatchdog.reset()
            consecutiveRapidPressCount = 0
            rapidPressRunInitialPID = 0
            rapidPressRunInitialWindowID = nil
            rapidPressRunInitialReading = nil
            batchBaselineThumb = nil
            dismissedAnnotationInTurn = false
            closedBySoftReview = false
            stoppedByControlCommand = false
            hungUpByControlCommand = false
            terminationQueued = false
            rejectRemainingResponse = false
            patchBufferLines.removeAll()
            insidePatchBlock = false
            patchSummaries.removeAll()
            receivedTextDelta = false
            loggedFirstToken = false
            loggedFirstCommandDispatch = false
            rawAssistantText = ""
            activeStreamingInkText = nil
            dismissedStreamingText1 = false
            streamedPartialProse = nil
            deferredRefusalProse = nil
            heldRefusalProseLine = nil
            flushedDeferredRefusalProse = false
            executingCommandKind = nil
            executingCommand = nil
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

    internal var replyState = ReplyTurnState()
    private let audioMeterDispatchGate = AudioMeterDispatchGate()

    public var pendingCommandCount: Int { pendingCommands.count }
    public var isCommandRunnerActive: Bool { commandRunnerTask != nil }

    public static func makeDefaultTransport(
        config: EnvConfig,
        auth: AuthProvider,
        telemetry: TelemetryLogger? = nil,
        vfsMemory: VFSMemoryStore? = nil
    ) -> RealtimeTransport {
        ResponsesVoiceDirectTransport(
            config: config,
            auth: auth,
            telemetry: telemetry ?? .shared,
            vfsMemory: vfsMemory
        )
    }

    public init(
        state: AppState,
        config: EnvConfig = .shared,
        realtime: RealtimeTransport? = nil,
        audio: AudioCaptureEngine? = nil,
        voiceCuePlayer: VoiceCueSoundPlayer? = nil,
        telemetry: TelemetryLogger = .shared,
        vfsMemory: VFSMemoryStore? = nil,
        memoryConsolidator: MemoryConsolidator? = nil,
        actionGate: ActionGate = .shared,
        environment: DesktopEnvironment = .live,
        physicalMonitor: PhysicalInputMonitor? = nil,
        maxToolSteps: Int? = nil,
        maxContinuationTurns: Int? = nil,
        maxCommandsPerBatch: Int? = nil,
        maxBatchScreenshots: Int? = nil,
        executorSettings: DesktopInput.Settings = DesktopInput.Settings(),
        actionSafetyPolicy: ActionSafetyPolicy? = nil,
        confirmHUDController: ConfirmReviewHUDController? = nil,
        cloudDecisionSidecar: CloudDecisionSidecarClient? = nil,
        speakerEmbeddingEngine: SpeakerEmbeddingEngine? = nil,
        speakerProfileStore: SpeakerProfileStore? = nil,
        voiceAdmissionPolicy: VoiceAdmissionPolicy? = nil,
        recentAmbientBuffer: RecentAmbientBuffer? = nil,
        dualRailDiarizationClient: DualRailDiarizationClient? = nil,
        activeCallHintDetector: ActiveCallHintDetector? = nil,
        speakerDeviceBucketProvider: (@Sendable () -> AudioDeviceBucket)? = nil,
        faceAnchorTracker: FaceAnchorTracker? = nil
    ) {
        self.state = state
        self.config = config
        self.lastSyncedSystemPromptChars = SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(replyActionOrder: config.replyActionOrder)
        ).count
        let isRunningTests = (NSClassFromString("XCTestCase") != nil)
        let resolvedSpeakerEngine: SpeakerEmbeddingEngine = {
            if let provided = speakerEmbeddingEngine {
                return provided
            }
            if config.speakerEmbeddingEnabled && !isRunningTests {
                return SpeakerEmbeddingEngine(config: config)
            }
            return SpeakerEmbeddingEngine(backend: UnavailableSpeakerEmbeddingBackend())
        }()
        let resolvedSpeakerStore: SpeakerProfileStore = {
            if let provided = speakerProfileStore {
                return provided
            }
            if isRunningTests {
                let tmpURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("skydive-speaker-profiles-test-\(UUID().uuidString).json", isDirectory: false)
                return SpeakerProfileStore(
                    storageURL: tmpURL,
                    configuration: .from(config: config),
                    loadFromDisk: false
                )
            }
            return SpeakerProfileStore(
                configuration: .from(config: config),
                loadFromDisk: true
            )
        }()
        self.speakerEmbeddingEngine = resolvedSpeakerEngine
        self.speakerProfileStore = resolvedSpeakerStore
        self.voiceAdmissionPolicy = voiceAdmissionPolicy ?? VoiceAdmissionPolicy()
        self.recentAmbientBuffer = recentAmbientBuffer ?? RecentAmbientBuffer()
        self.activeCallHintDetector = activeCallHintDetector ?? ActiveCallHintDetector()
        self.speakerAudioTap = VoiceSpeakerAudioTap(
            engine: resolvedSpeakerEngine,
            profileStore: resolvedSpeakerStore,
            dualRailEnabled: config.dualRailDiarizationEnabled,
            deviceBucketProvider: speakerDeviceBucketProvider ?? {
                isRunningTests ? .unknown : AudioDeviceBucket.currentDefaultInputDeviceBucket()
            }
        )
        self.speechStoppedFinalTimeoutSeconds = Self.resolveFallbackSpeechStoppedTimeoutSeconds(from: config)
        // Warm named-color lookup and the reply parser before the first SSE parse.
        // A cold debug-build init on that path can land between response-id commit and command-runner start.
        _ = SkydiveNamedColors.acceptedNames
        _ = try? DesktopCommandSyntax.parseReplyLine("ink text1 white 24 10,10:warm")
        let resolvedMaxTurns = maxContinuationTurns ?? maxToolSteps ?? config.maxContinuationTurns
        self.maxContinuationTurns = max(0, resolvedMaxTurns)
        self.maxCommandsPerBatch = max(1, maxCommandsPerBatch ?? config.maxCommandsPerBatch)
        self.batchScreenshotLimit = min(5, max(1, maxBatchScreenshots ?? config.maxBatchScreenshots))
        let auth = AuthProvider(config: config)
        self.auth = auth
        self.cloudDecisionSidecar = cloudDecisionSidecar ?? CloudDecisionSidecarClient(
            config: config,
            auth: auth
        )
        self.telemetry = telemetry
        self._telemetryStorage = telemetry
        self.dualRailDiarizationClient = dualRailDiarizationClient ?? DualRailDiarizationClient(
            config: config,
            auth: auth,
            telemetry: telemetry
        )
        self.actionGate = actionGate
        let resolvedVFS: VFSMemoryStore
        if let providedVFS = vfsMemory {
            resolvedVFS = providedVFS
        } else if NSClassFromString("XCTestCase") != nil {
            let tmpDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("skydive-vfs-test-\(UUID().uuidString)", isDirectory: true)
            resolvedVFS = VFSMemoryStore(rootDirectory: tmpDir)
        } else {
            resolvedVFS = VFSMemoryStore()
        }
        self.vfsMemory = resolvedVFS
        let resolvedRealtime = realtime ?? Self.makeDefaultTransport(
            config: config,
            auth: auth,
            telemetry: telemetry,
            vfsMemory: resolvedVFS
        )
        self.realtime = resolvedRealtime
        if let providedConsolidator = memoryConsolidator {
            self.memoryConsolidator = providedConsolidator
        } else {
            let defaultEnabled = (NSClassFromString("XCTestCase") == nil)
                && config.bool("SKYDIVE_MEMORY_CONSOLIDATION", default: true)
            self.memoryConsolidator = MemoryConsolidator(
                store: resolvedVFS,
                config: config,
                auth: auth,
                telemetry: telemetry,
                enabled: defaultEnabled,
                rateLimitGate: resolvedRealtime.rateLimitGate
            )
        }
        self.env = environment
        self.audio = audio ?? AudioCaptureEngine()
        if let providedCuePlayer = voiceCuePlayer {
            self.voiceCuePlayer = providedCuePlayer
        } else if NSClassFromString("XCTestCase") != nil {
            self.voiceCuePlayer = VoiceCueSoundPlayer(
                config: config,
                playbackHandler: { _, _ in false }
            )
        } else {
            self.voiceCuePlayer = .shared
        }

        self.appSession = SkydiveAppSession()
        self.actionSafetyPolicy = actionSafetyPolicy ?? ActionSafetyPolicy(
            isEnterpriseGuardrailEnabled: config.enterpriseGuardrailEnabled
        )
        self.confirmHUDController = confirmHUDController ?? ConfirmReviewHUDController(
            config: config,
            ownWindowRegistry: .shared
        )
        self.drawingOverlay = DesktopDrawingOverlay()
        self.canvasWindows = DesktopCanvasWindows()
        self.inkLayer = InkLayer()
        self.faceAnchorTracker = faceAnchorTracker ?? FaceAnchorTracker()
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
        let resolvedMonitor: PhysicalInputMonitor
        if let providedMonitor = physicalMonitor {
            resolvedMonitor = providedMonitor
        } else {
            let sharedMonitor = PhysicalInputMonitor.shared
            sharedMonitor.updateQuietPeriods(config.physicalInputQuietPeriods)
            resolvedMonitor = sharedMonitor
        }
        self.physicalMonitor = resolvedMonitor
        self.commandExecutor = CommandExecutor(
            target: .localMac,
            settings: settings,
            coordinateSpace: defaultSpace,
            physicalMonitor: resolvedMonitor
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
        let overlayForScreenParams = self.drawingOverlay
        self.screenParametersCancellable = NotificationCenter.default
            .publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in
                thumbSource.invalidateAll()
                overlayForScreenParams.clearCoordinateSpaces()
                Task { @MainActor [weak self] in
                    self?.lastObservedDisplayTopology = nil
                }
            }

        self.faceAnchorTracker.onOffsetsUpdated = { [weak self] offsets, shouldSyncCanonical in
            guard let self else { return }
            self.state.faceTrackingOffsets = offsets
            if shouldSyncCanonical {
                self.flushFaceTrackingCanonicalOffsets()
            }
        }

        self.faceTrackingAppVisibilityCancellable = state.overlayDidChange
            .sink { [weak self] changes in
                guard let self, changes.contains(.activeApp) else { return }
                self.syncFaceTrackingAnchors()
            }

        if !isRunningTests {
            wireScreenLockObservers()
        }

        wireOverlayAppStateCallbacks()
        wireMemoryAppStateCallbacks()
        wireVoiceCueAppStateCallbacks()
        wireSpeakerAppStateCallbacks()
        wireExecutorDelegates()
        wirePhysicalMonitorCallbacks()
        wireAudioCallbacks()
        Task { @MainActor [weak self] in
            await self?.refreshMemoryStateFromStore()
        }
    }

    private func wireScreenLockObservers() {
        DistributedNotificationCenter.default()
            .publisher(for: Notification.Name("com.apple.screenIsLocked"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleScreenLockStateChanged(locked: true)
            }
            .store(in: &screenLockCancellables)

        DistributedNotificationCenter.default()
            .publisher(for: Notification.Name("com.apple.screenIsUnlocked"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleScreenLockStateChanged(locked: false)
            }
            .store(in: &screenLockCancellables)

        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.sessionDidResignActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleConsoleSessionActiveChanged(active: false)
            }
            .store(in: &screenLockCancellables)

        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.sessionDidBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleConsoleSessionActiveChanged(active: true)
            }
            .store(in: &screenLockCancellables)
    }

    internal func isScreenLockedNow() -> Bool {
        if let override = screenLockStateProviderForTesting {
            return override()
        }
        if isConsoleSessionInactive {
            return true
        }
        if let liveProbe = liveScreenLockProbeForTesting {
            let liveLocked = liveProbe()
            if !liveLocked && isScreenLockedByNotification {
                isScreenLockedByNotification = false
                invalidateCachedFramesForScreenLock()
            }
            return liveLocked
        }
        if NSClassFromString("XCTestCase") != nil {
            if isScreenLockedByNotification {
                return true
            }
            if let injected = env.frontmostAppProvider?() {
                return SecureInputFocus.isLockScreenApp(injected)
            }
            if let injected = env.frontmostApp?() {
                return SecureInputFocus.isLockScreenApp(
                    AppIdentity(name: injected.name, bundleID: injected.bundleID, pid: injected.pid)
                )
            }
            return false
        }
        // Production: always consult authoritative CGSession + frontmost app so a dropped
        // `com.apple.screenIsUnlocked` notification across sleep/wake self-heals immediately.
        let liveLocked = SecureInputFocus.isLockScreenApp(currentFrontmostIdentity())
            || SecureInputFocus.isScreenLocked()
        if !liveLocked && isScreenLockedByNotification {
            isScreenLockedByNotification = false
            invalidateCachedFramesForScreenLock()
        }
        return liveLocked
    }

    internal func invalidateCachedFramesForScreenLock() {
        frameInvalidationGeneration &+= 1
        prewarmedFrame = nil
        prewarmedFrameStreamSequence = nil
        latestFrame = nil
        latestBackdropImage = nil
        lastCapturedGeometry = nil
        lastFullScreenGeometry = nil
        lastMultiDisplayLayout = nil
        lastSentScreen = nil
        thumbnailSource.invalidateAll()
        clearDeferredPreemptedVoiceState(clearBuffer: true)
        speechOnsetTask?.cancel()
        speechOnsetTask = nil
        speechOnsetSnapshot = nil
        discardPendingSpeculative(reason: "screen_locked")
        cancelSpeculativePromotionInFlight()
    }

    private func quarantineVoiceUtteranceWhileLocked(
        uid: String?,
        itemID: String? = nil
    ) {
        var uidsToResolve: [String] = []
        if let uid, !uid.isEmpty { uidsToResolve.append(uid) }
        if let active = activeVoiceTelemetryUtteranceID, !active.isEmpty { uidsToResolve.append(active) }
        uidsToResolve.append(contentsOf: pendingBargeInUtteranceUIDs)
        uidsToResolve.append(contentsOf: preemptedTelemetryUtteranceIDByItemID.values)
        uidsToResolve.append(contentsOf: pendingAnonymousPreemptedTelemetryUtteranceIDs)
        for candidate in uidsToResolve where !candidate.isEmpty {
            voiceUtteranceLedger.insert(candidate, .resolved)
            pendingBargeInUtteranceUIDs.remove(candidate)
        }
        for preemptedItemID in preemptedUtteranceIDs where !preemptedItemID.isEmpty {
            recordCancelledUtteranceID(preemptedItemID)
            recordStoppedOrSupersededUtteranceID(preemptedItemID)
        }
        if let itemID, !itemID.isEmpty {
            recordCancelledUtteranceID(itemID)
            recordStoppedOrSupersededUtteranceID(itemID)
        }
        clearAllPartialBrakes(markResolved: true)
        if let cid = speechChainTracker.activeChain?.chainID {
            let sidecar = cloudDecisionSidecar
            Task { await sidecar.endChain(cid) }
            speechChainTracker.endChain(cid)
        }
        cancelCloudDecisionEvaluation()
        resetEarlyPlanner()
    }

    internal func handleScreenLockStateChanged(locked: Bool) {
        let wasLocked = isScreenLockedByNotification
        isScreenLockedByNotification = locked
        if locked {
            quarantineVoiceUtteranceWhileLocked(uid: activeVoiceTelemetryUtteranceID, itemID: activeUtteranceID)
            resetVoiceStateForScreenLock()
            invalidateCachedFramesForScreenLock()
            if hasActiveTurn {
                interruptInternal(playCue: false, physicalTakeover: false, discardSpeechHolds: true)
            }
            if !wasLocked {
                telemetry.logEvent("session.screen_locked", fields: [:])
            }
        } else if wasLocked {
            // Require a fresh post-unlock capture before resuming turns.
            invalidateCachedFramesForScreenLock()
            telemetry.logEvent("session.screen_unlocked", fields: [:])
        }
    }

    internal func handleConsoleSessionActiveChanged(active: Bool) {
        let wasInactive = isConsoleSessionInactive
        isConsoleSessionInactive = !active
        if !active {
            quarantineVoiceUtteranceWhileLocked(uid: activeVoiceTelemetryUtteranceID, itemID: activeUtteranceID)
            resetVoiceStateForScreenLock()
            invalidateCachedFramesForScreenLock()
            if hasActiveTurn {
                interruptInternal(playCue: false, physicalTakeover: false, discardSpeechHolds: true)
            }
            if !wasInactive {
                telemetry.logEvent("session.console_resigned_active", fields: [:])
            }
        } else if wasInactive {
            invalidateCachedFramesForScreenLock()
            telemetry.logEvent("session.console_became_active", fields: [:])
        }
    }

    private func resetVoiceStateForScreenLock() {
        cancelSpeechStoppedWatchdog()
        clearActiveTurnFollowUpSpeech()
        awaitingVoiceUtteranceFinal = false
        voiceUtteranceActive = false
        activeUtteranceID = nil
        activeVoiceTelemetryUtteranceID = nil
        transcriptBuffer = ""
        state.liveTranscript = ""
        state.transcriptFeedback.clear()
    }

    private func blockVoiceTurnIfScreenLocked(
        stage: String,
        utteranceID: String? = nil,
        itemID: String? = nil
    ) -> Bool {
        guard isScreenLockedNow() else { return false }
        quarantineVoiceUtteranceWhileLocked(uid: utteranceID, itemID: itemID)
        resetVoiceStateForScreenLock()
        invalidateCachedFramesForScreenLock()
        var fields: [String: Any] = [
            "stage": stage,
        ]
        if let uid = utteranceID, !uid.isEmpty {
            fields["utterance_id"] = uid
        }
        telemetry.logEvent("voice.turn_blocked_screen_locked", fields: fields)
        return true
    }

    private func logUnactedFragmentEvicted(_ report: UnactedVoiceEvictionReport) {
        telemetry.logEvent("voice.unacted_fragment_evicted", fields: [
            "evicted_count": report.evictedCount,
            "oldest_age_ms": (report.oldestAgeMs * 10.0).rounded() / 10.0,
            "reason": report.reason,
            "remaining_count": unactedVoiceBuffer.count,
        ])
    }

    private func mayExtendUnactedBufferOnPartial(
        _ text: String,
        utteranceID: String?
    ) -> Bool {
        if state.voiceInteractionMode == .pushToTalk {
            let resolvedUID = (utteranceID?.isEmpty == false ? utteranceID : nil) ?? activeVoiceTelemetryUtteranceID
            let onsetHeld = resolvedUID.flatMap { pttActiveAtSpeechStartByUID[$0] } ?? false
            if !onsetHeld && !VoiceAdmissionPolicy.isUrgentBrakePhrase(text) {
                return false
            }
        }
        return true
    }

    private func evaluateRewrittenPartialBrakeAdmission(
        _ text: String,
        utteranceMetrics: SpeechUtteranceMetrics?,
        utteranceID: String?
    ) -> (shouldProceed: Bool, pendingContext: PendingVoiceAdmissionContext?) {
        // The urgent brake already ran on the partial; submitting a replacement command in PTT mode
        // strictly requires PTT held at speech onset (even if the rewrite still starts with a brake prefix).
        if state.voiceInteractionMode == .pushToTalk {
            let onsetHeld = consumeSpeechStartPTTBinding(uid: utteranceID)
            guard onsetHeld else { return (false, nil) }
            recordSpeechStartPTTBinding(uid: utteranceID, active: true)
        }
        return evaluateVoiceAdmissionForFinal(
            text,
            utteranceMetrics: utteranceMetrics,
            utteranceID: utteranceID
        )
    }

    @discardableResult
    private func pruneUnactedVoiceBuffer(now: TimeInterval? = nil) -> UnactedVoiceEvictionReport? {
        let effectiveNow = now ?? monotonicNowProvider()
        let report = unactedVoiceBuffer.pruneExpired(now: effectiveNow)
        if let report, report.evictedCount > 0 {
            logUnactedFragmentEvicted(report)
        }
        if unactedVoiceBuffer.isEmpty {
            hasDeferredPreemptedVoiceFragments = false
        }
        speechChainTracker.pruneExpiredDeferredFragments(at: effectiveNow)
        if activeEarlyPlannerTurn == nil,
           speechChainTracker.activeChain?.earlyPlannerDispatched != true {
            speechChainTracker.reconcileDeferredFragments(
                retainingUtteranceIDs: Set(unactedVoiceBuffer.retainedUtteranceIDs),
                maxCount: unactedVoiceBuffer.count
            )
        }
        return report
    }

    /// Extends both `unactedVoiceBuffer` and `speechChainTracker` inactivity anchors using the same
    /// monotonic timestamp. When an active speech chain tracks explicit utterance IDs, anonymous
    /// (`utteranceID == nil`) or untracked partials never extend `unactedVoiceBuffer` past the tracker.
    private func recordAdmittedPartialSpeechActivity(
        _ text: String,
        utteranceID: String?,
        at now: TimeInterval
    ) {
        guard mayExtendUnactedBufferOnPartial(text, utteranceID: utteranceID) else { return }
        if let activeChain = speechChainTracker.activeChain,
           !activeChain.utteranceIDs.isEmpty,
           !activeChain.containsUtterance(utteranceID) {
            pruneUnactedVoiceBuffer(now: now)
            return
        }
        unactedVoiceBuffer.noteSpeechActivity(at: now)
        speechChainTracker.noteSpeechActivity(utteranceID: utteranceID, at: now)
        pruneUnactedVoiceBuffer(now: now)
    }

    private func wireMemoryAppStateCallbacks() {
        state.onMemoryStoreMutated = { [weak self] notices in
            guard let self else { return }
            self.memoryRevision &+= 1
            self.queueMemoryUpdateNotices(notices)
        }
        state.onMemoryCleared = { [weak self] in
            guard let self else { return }
            self.memoryRevision &+= 1
            self.cancelMemoryConsolidation(clearBufferedTrajectories: true)
            for task in self.pendingVFSPatchTasks.values {
                task.cancel()
            }
            self.pendingVFSPatchTasks.removeAll()
        }
    }

    internal func cancelMemoryConsolidation(clearBufferedTrajectories: Bool) {
        memoryConsolidationTaskID &+= 1
        memoryConsolidationTask?.cancel()
        memoryConsolidationTask = nil
        consolidationRetryCount = 0
        if clearBufferedTrajectories {
            unconsolidatedTrajectories.removeAll()
        }
    }

    /// Queues concise single-line notices for the very next Tier-2 turn header (append-only, 0% Tier-1 cache bust).
    public func queueMemoryUpdateNotices(_ notices: [String]) {
        var addedAny = false
        for raw in notices {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if pendingMemoryUpdateNotices.last != trimmed {
                pendingMemoryUpdateNotices.append(trimmed)
                addedAny = true
            }
        }
        if addedAny {
            memoryRevision &+= 1
        }
        if pendingMemoryUpdateNotices.count > 12 {
            pendingMemoryUpdateNotices.removeFirst(pendingMemoryUpdateNotices.count - 12)
        }
    }

    internal func consumeMemoryUpdateNotices() -> [String] {
        guard !pendingMemoryUpdateNotices.isEmpty else { return [] }
        let notices = pendingMemoryUpdateNotices
        pendingMemoryUpdateNotices.removeAll()
        return notices
    }

    internal func peekMemoryUpdateNotices() -> (notices: [String], count: Int) {
        (pendingMemoryUpdateNotices, pendingMemoryUpdateNotices.count)
    }

    internal func consumePeekedMemoryUpdateNotices(count: Int) {
        guard count > 0 else { return }
        pendingMemoryUpdateNotices.removeFirst(min(count, pendingMemoryUpdateNotices.count))
    }

    public enum DoubleEscapeOutcome: Equatable, Sendable {
        case ignoredComposing
        case interruptedActiveTurn
        case clearedDesktopAnnotations
        case noOp
    }

    internal func hasAnyDesktopAnnotationsOrActiveInkTool() -> Bool {
        if state.hasDesktopAnnotations {
            return true
        }
        if drawingOverlay.hasDesktopDrawings() {
            return true
        }
        let activeCanvasIDs = Set(canvasWindows.listCanvases().map { $0.id.lowercased() })
        return inkLayer.hasDesktopInkOrActiveTools(preservingCanvasIDs: activeCanvasIDs)
    }

    /// 3-tier Double-Escape handler:
    /// - Ignored while inline text composing (`state.isTextComposing`).
    /// - Busy (`hasActiveTurn` / running turn or commands / busy phase): interrupts active turn ONLY
    ///   without clearing desktop annotations so the user can keep reading answer cards or markings.
    /// - Idle: clears all desktop annotations cleanly via `clearDesktopAnnotationsByUser()` while
    ///   preserving open floating Canvas windows and active voice session.
    @discardableResult
    public func handleDoubleEscape() -> DoubleEscapeOutcome {
        guard !state.isTextComposing else { return .ignoredComposing }
        let isBusy = hasActiveTurn
            || commandRunnerTask != nil
            || activeTurnTask != nil
            || finalizeResponseTask != nil
            || responseInFlight
            || pendingSpeculativeTurn != nil
            || isPromotingSpeculative
            || NativeHUDInteraction.isBusyPhase(state.phase)
        if isBusy {
            interrupt(playCue: true, physicalTakeover: true)
            return .interruptedActiveTurn
        }
        guard hasAnyDesktopAnnotationsOrActiveInkTool() else {
            return .noOp
        }
        clearDesktopAnnotationsByUser()
        return .clearedDesktopAnnotations
    }

    /// Canonical user-triggered clear-all for desktop annotations (invoked by Composer right-click
    /// `"清除屏幕标注"`, MenuBar `"清空全部桌面标注"`, idle Double-Escape, and exiting voice sessions).
    /// Clears desktop `drawingOverlay` shapes/labels/platters, desktop `inkLayer` strokes/texts across
    /// all displays, and transient highlights while preserving standalone floating Canvas windows and
    /// their contents; resets active ink tool state and queues a one-shot reset notice for the next turn.
    public func clearDesktopAnnotationsByUser() {
        let activeCanvasIDs = Set(canvasWindows.listCanvases().map { $0.id.lowercased() })
        let hadHighlights = !state.highlights.isEmpty
        let hadDesktopUI = state.hasDesktopAnnotations
        let removedDesktopDrawings = drawingOverlay.clearAllDesktopTargets()
        let inkResult = inkLayer.clearDesktopInkAndResetTools(preservingCanvasIDs: activeCanvasIDs)
        for entry in inkResult.removedTexts {
            resolvedInkTextContrastByID.removeValue(forKey: entry.id)
            inkTextAttachedPIDByID.removeValue(forKey: entry.id)
            cancelEphemeralInkTextDismissTimer(for: entry.id)
            if replyState.activeStreamingInkText?.id == entry.id {
                replyState.activeStreamingInkText = nil
                replyState.dismissedStreamingText1 = true
            }
        }

        let didClearAnything = removedDesktopDrawings
            || inkResult.removedStrokeCount > 0
            || !inkResult.removedTexts.isEmpty
            || inkResult.didResetTool
            || hadHighlights
            || hadDesktopUI

        if didClearAnything {
            pendingVisualSummary = nil
            pendingUserClearedAnnotationsNotice = Self.userClearedDesktopAnnotationsNoticeText
            invalidatePrewarmedFrames()
            discardPendingSpeculative(reason: "user_cleared_annotations")
            state.clearHighlights()
            state.requestNarrationInterrupt(.clearCommand)
        }
        faceAnchorTracker.stop()
        state.faceTrackingOffsets = [:]
        syncDrawingOverlayToAppState()
    }

    internal func consumeUserClearedAnnotationsNotice() -> String? {
        defer { pendingUserClearedAnnotationsNotice = nil }
        return pendingUserClearedAnnotationsNotice
    }

    internal func peekUserClearedAnnotationsNotice() -> String? {
        pendingUserClearedAnnotationsNotice
    }

    internal func consumePeekedUserClearedAnnotationsNotice(matching notice: String?) {
        guard let notice, pendingUserClearedAnnotationsNotice == notice else { return }
        pendingUserClearedAnnotationsNotice = nil
    }

    public func refreshMemoryStateFromStore() async {
        let memory = await vfsMemory.readEntries(from: .memory)
        let prefs = await vfsMemory.readEntries(from: .preferences)
        var changed = false
        if state.memoryEntries != memory {
            state.memoryEntries = memory
            changed = true
        }
        if state.preferenceEntries != prefs {
            state.preferenceEntries = prefs
            changed = true
        }
        if changed {
            memoryRevision &+= 1
        }
    }

    private func wireVoiceCueAppStateCallbacks() {
        let cuePlayer = self.voiceCuePlayer
        state.onVoiceCueSoundsEnabledChanged = { enabled in
            cuePlayer.setEnabled(enabled)
        }
    }

    private func wireSpeakerAppStateCallbacks() {
        state.onVoiceInteractionModeChanged = { [weak self] mode in
            guard let self else { return }
            self.recentAmbientBuffer.clear()
            self.pendingVoiceAdmissionContext = nil
            if mode != .pushToTalk {
                self.isPushToTalkActive = false
            }
            self.clearSpeechStartPTTBindings()
            self.telemetry.logEvent("voice.interaction_mode_changed", fields: [
                "mode": mode.rawValue
            ])
        }
        state.onPushToTalkStateChanged = { [weak self] active in
            self?.setPushToTalkActive(active)
        }
        state.onClearSpeakerProfiles = { [weak self] in
            guard let self else { return }
            self.speakerProfileStore.clearAllProfilesAsync { [weak self] cleared in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.telemetry.logEvent("voice.speaker_profiles_cleared", fields: [
                        "ok": cleared
                    ])
                    if cleared {
                        self.recentAmbientBuffer.clear()
                        self.pendingVoiceAdmissionContext = nil
                        self.speakerAudioTap.reset()
                        if !self.hasActiveTurn {
                            self.state.statusText = "已清除本机声纹"
                        }
                    } else {
                        let failureText = "清除本机声纹失败，请检查文件权限"
                        self.state.lastError = failureText
                        if !self.hasActiveTurn {
                            self.state.statusText = failureText
                        }
                    }
                }
            }
        }
    }

    /// Updates live Push-to-Talk hold state (wired from GlobalHotKeyManager / MenuBarController or explicit toggle).
    public func setPushToTalkActive(_ active: Bool) {
        guard isPushToTalkActive != active else { return }
        isPushToTalkActive = active
        telemetry.logEvent("voice.push_to_talk_state", fields: [
            "active": active
        ])
    }

    private func recordSpeechStartPTTBinding(uid: String?, active: Bool) {
        guard let uid, !uid.isEmpty else { return }
        pttActiveAtSpeechStartByUID[uid] = active
        pttActiveAtSpeechStartOrder.removeAll { $0 == uid }
        pttActiveAtSpeechStartOrder.append(uid)
        while pttActiveAtSpeechStartOrder.count > 16 {
            let evicted = pttActiveAtSpeechStartOrder.removeFirst()
            pttActiveAtSpeechStartByUID.removeValue(forKey: evicted)
        }
    }

    private func consumeSpeechStartPTTBinding(uid: String?) -> Bool {
        guard let uid, !uid.isEmpty else { return false }
        pttActiveAtSpeechStartOrder.removeAll { $0 == uid }
        return pttActiveAtSpeechStartByUID.removeValue(forKey: uid) ?? false
    }

    private func clearSpeechStartPTTBindings() {
        pttActiveAtSpeechStartByUID.removeAll()
        pttActiveAtSpeechStartOrder.removeAll()
    }

    /// Renders the Tier-2 `[Voice admission]` + `[Recent ambient]` header at exact consumption time,
    /// re-pruning expired `> 15s` entries from `RecentAmbientBuffer` so stale ambient context can never leak.
    internal func renderVoiceAdmissionHeader(consume: Bool) -> String? {
        guard let ctx = pendingVoiceAdmissionContext else { return nil }
        if consume { pendingVoiceAdmissionContext = nil }
        let nowMono = monotonicNowProvider()
        let freshAmbient = recentAmbientBuffer.activeEntries(now: nowMono)
        return VoiceAdmissionPolicy.formatTier2Header(
            match: ctx.match,
            recentAmbient: freshAmbient,
            mode: ctx.mode,
            nowMonotonic: nowMono,
            ambientTTLSeconds: recentAmbientBuffer.ttlSeconds
        )
    }

    /// Evaluates Soft-Tag-Only voice admission & addressee rules on a Final voice transcript,
    /// emitting privacy-safe `voice.speaker_shadow` telemetry (zero raw audio, zero non-owner text),
    /// scheduling wake-confirmed silent Owner auto-enrollment fenced by `profileGeneration`,
    /// and optionally firing the selective Dual-Rail `mai-transcribe-2` cloud diarization client.
    ///
    /// - Explicit `.pushToTalk` mode is ALWAYS enforced independently of `speakerAdmissionMode == .shadow`
    ///   using onset-bound PTT state (so late Finals after key release are never falsely dropped, while
    ///   unpressed ambient audio is always rejected unless an urgent brake phrase).
    /// - In `.personal` / `.meetingAssist`, default `SKYDIVE_SPEAKER_ADMISSION_MODE=shadow` NEVER drops
    ///   any utterance and injects ZERO Tier-2 prompt bloat.
    private func evaluateVoiceAdmissionForFinal(
        _ finalPrompt: String,
        utteranceMetrics: SpeechUtteranceMetrics?,
        utteranceID: String?
    ) -> (shouldProceed: Bool, pendingContext: PendingVoiceAdmissionContext?) {
        let admissionMode = config.speakerAdmissionMode
        let interactionMode = state.voiceInteractionMode
        // Strict onset-only PTT binding: unknown/nil UID or unpressed onset defaults to `false`
        // (prevents a late Final from a pre-PTT bystander from passing after the user later presses PTT).
        let effectivePTTActive = consumeSpeechStartPTTBinding(uid: utteranceID)

        // Honor explicit Push-to-Talk privacy mode even when speakerAdmissionMode == .off.
        if admissionMode == .off {
            if interactionMode == .pushToTalk
                && !effectivePTTActive
                && !VoiceAdmissionPolicy.isUrgentBrakePhrase(finalPrompt) {
                return (false, nil)
            }
            return (true, nil)
        }

        let tapEvaluation = speakerAudioTap.latestEvaluation(forUtteranceID: utteranceID)
        let match: SpeakerMatchResult? = speakerMatchOverrideForTesting?(utteranceID, finalPrompt)
            ?? tapEvaluation?.match
        let nowMono = monotonicNowProvider()
        let activeAmbient = recentAmbientBuffer.activeEntries(now: nowMono)

        let decision = voiceAdmissionPolicy.evaluateAddressee(
            transcript: finalPrompt,
            match: match,
            recentAmbient: activeAmbient,
            mode: interactionMode,
            hasActiveTurn: hasActiveTurn,
            nowMonotonic: nowMono,
            isPushToTalkActive: effectivePTTActive,
            includeTier2Header: false
        )

        let effectiveVoicedMs = match?.voicedMs ?? Int((utteranceMetrics?.speechDurationMs ?? 0).rounded())
        let roundedSim = ((Double(match?.similarity ?? 0.0)) * 1000.0).rounded() / 1000.0
        // Privacy contract: strictly numeric/enum telemetry — zero raw PCM audio, zero non-owner transcript.
        var shadowFields: [String: Any] = [
            "speaker": match?.speakerLabel.displayTag ?? "unknown",
            "sim": roundedSim,
            "conf": match?.confidence.rawValue ?? SpeakerMatchConfidence.low.rawValue,
            "voiced_ms": effectiveVoicedMs,
            "device_bucket": match?.deviceBucket.bucketKey ?? AudioDeviceBucket.unknown.bucketKey,
            "proximity": match?.proximity.proximity.rawValue ?? AcousticProximityBand.unknown.rawValue,
            "overlap": match?.overlapDetected ?? false,
            "mode": interactionMode.rawValue,
            "admission_mode": admissionMode.rawValue,
            "decision": decision.telemetryDecisionName
        ]
        if let utteranceID, !utteranceID.isEmpty {
            shadowFields["utterance_id"] = utteranceID
        }
        telemetry.logEvent("voice.speaker_shadow", fields: shadowFields)

        // Silent zero-wizard Owner auto-enrollment requires explicit wake confirmation AND
        // `profileGeneration` fencing so pre-clear queued enrollments can NEVER resurrect deleted profiles.
        if decision.shouldExecute,
           let eval = tapEvaluation,
           let analysis = eval.analysis {
            let isNonOwnerLabel: Bool = {
                if case .other = eval.match.speakerLabel { return true }
                return false
            }()
            let isWakeConfirmed = !isNonOwnerLabel && VoiceAdmissionPolicy.containsWakeWord(finalPrompt)
            if isWakeConfirmed {
                let store = self.speakerProfileStore
                // Use the generation captured at audio capture onset (NOT at Final arrival) so a pre-clear
                // audio evaluation whose Final arrives right after `clearAllProfilesAsync` can never resurrect profiles.
                let enrollGeneration = eval.profileGenerationAtOnset
                let bucket = eval.match.deviceBucket
                let snrDB = eval.match.proximity.snrDB
                DispatchQueue.global(qos: .utility).async {
                    _ = store.recordAutoEnrollmentCandidate(
                        analysis: analysis,
                        deviceBucket: bucket,
                        snrDB: snrDB,
                        isWakeConfirmed: true,
                        expectedGeneration: enrollGeneration
                    )
                }
            }
        }

        // Opt-in selective Dual-Rail cloud diarization (Phase 3) — strictly non-blocking background Task,
        // consuming and releasing retained PCM immediately upon handoff.
        if config.dualRailDiarizationEnabled,
           let pcmData = speakerAudioTap.consumeRetainedPCM(forUtteranceID: utteranceID),
           !pcmData.isEmpty {
            let isUrgentBrake = (decision == .brakeBypass)
            let overlapDetected = match?.overlapDetected ?? false
            if DualRailTriggerPolicy.shouldTrigger(
                enabled: true,
                isDegradedForSession: false,
                mode: interactionMode,
                voicedMs: effectiveVoicedMs,
                localOverlapDetected: overlapDetected,
                isUrgentBrake: isUrgentBrake
            ) {
                let client = self.dualRailDiarizationClient
                Task.detached(priority: .utility) {
                    _ = await client.diarizeIfTriggered(
                        pcmData: pcmData,
                        sampleRate: VoiceSpeakerAudioTap.sampleRate24k,
                        mode: interactionMode,
                        voicedMs: effectiveVoicedMs,
                        localOverlapDetected: overlapDetected,
                        isUrgentBrake: isUrgentBrake
                    )
                }
            }
        }

        // Explicit `.pushToTalk` privacy mode is ALWAYS enforced even when `speakerAdmissionMode == .shadow`.
        if interactionMode == .pushToTalk {
            switch decision {
            case .brakeBypass:
                return (true, nil)
            case .admit:
                let ctx = (admissionMode == .active)
                    ? PendingVoiceAdmissionContext(match: match, mode: interactionMode)
                    : nil
                return (true, ctx)
            case .listenOnly, .ignoreAmbient:
                return (false, nil)
            }
        }

        // Default safety: shadow mode NEVER drops any utterance in personal/meeting modes and adds zero Tier-2 bloat.
        guard admissionMode == .active else {
            return (true, nil)
        }

        switch decision {
        case .brakeBypass:
            return (true, nil)
        case .admit:
            return (true, PendingVoiceAdmissionContext(match: match, mode: interactionMode))
        case .listenOnly(let ambientEntry):
            recentAmbientBuffer.append(ambientEntry, now: nowMono)
            return (false, nil)
        case .ignoreAmbient(let ambientEntry):
            if let ambientEntry {
                recentAmbientBuffer.append(ambientEntry, now: nowMono)
            }
            return (false, nil)
        }
    }

    internal func shouldSuppressVisualMeterForVoiceCue(now: CFAbsoluteTime? = nil) -> Bool {
        voiceCuePlayer.isWithinVisualMeterGuardWindow(now: now)
    }

    private func wireAudioCallbacks() {
        let gate = self.audioMeterDispatchGate
        let cuePlayer = self.voiceCuePlayer
        self.audio.onAudioLevel = { [weak state] rms, peak in
            // During the brief (~90ms) cue chime window, feed (0, 0) instead of early-returning so a
            // previously elevated meter reading (e.g. 0.45 before interrupt) settles to 0 instead of freezing.
            let isVisualGuardActive = cuePlayer.isWithinVisualMeterGuardWindow()
            let effectiveRMS: Float = isVisualGuardActive ? 0.0 : rms
            let effectivePeak: Float = isVisualGuardActive ? 0.0 : peak
            guard let filtered = gate.filter(rms: effectiveRMS, peak: effectivePeak) else {
                return
            }
            Task { @MainActor in
                state?.audioMeter.update(rms: filtered.rms, peak: filtered.peak)
            }
        }
        let forwardingGate = self.voiceForwardingGate
        let transport = self.realtime
        self.pcmForwardingContinuation?.finish()
        self.pcmForwardingTask?.cancel()
        let (pcmStream, pcmContinuation) = AsyncStream<VoiceAudioForwardItem>.makeStream()
        self.pcmForwardingContinuation = pcmContinuation
        self.pcmForwardingTask = Task(priority: .userInitiated) {
            for await item in pcmStream {
                guard !Task.isCancelled else { break }
                switch item {
                case .pcm(let generation, let data):
                    guard forwardingGate.isEnabled(for: generation) else { continue }
                    await transport.appendAudioPCM16(data)
                case .clearBuffer:
                    await transport.clearVoiceAudioBuffer()
                }
            }
        }
        let speakerTap = self.speakerAudioTap
        let speakerAdmissionActiveOrShadow = (self.config.speakerAdmissionMode != .off)
        self.audio.onPCMChunk = { data in
            // Strict FIFO delivery: never spawn unordered per-chunk Tasks that can reorder 40ms frames.
            guard let generation = forwardingGate.activeGenerationIfEnabled() else {
                return
            }
            pcmContinuation.yield(.pcm(generation, data))
            // Parallel non-blocking feed into the speaker embedding serial background queue (never stalls ASR).
            if speakerAdmissionActiveOrShadow {
                speakerTap.appendPCM24kChunk(data)
            }
        }
    }

    private func currentLiveCursorPoint() -> CGPoint {
        if let provider = liveCursorProvider {
            return provider()
        }
        return commandExecutor.settings.postEvents
            ? VirtualInput.currentCursor()
            : commandExecutor.state.cursorPosition
    }

    /// Captures `savedUserCursorPoint` and activates the floating virtual cursor BEFORE the first
    /// hardware pointer warp of a turn executes so `UserCursorAnchorPanel` pins at the user's
    /// pre-takeover coordinates and the system cursor hides with zero two-cursor overlap.
    private func prepareAgentCursorTakeoverIfNeeded(preTakeoverPoint: CGPoint) {
        guard !state.agentCursorVisible else { return }
        state.savedUserCursorPoint = preTakeoverPoint
        state.agentCursorDismissPhysicalTakeover = false
        state.agentCursorTarget = preTakeoverPoint
        state.agentCursorVisible = true
        syncPhysicalYieldDispatchState()
    }

    private func activateAgentCursorIfNeeded(target: CGPoint?) {
        if !state.agentCursorVisible {
            let preTakeover = currentLiveCursorPoint()
            state.savedUserCursorPoint = preTakeover
            state.agentCursorDismissPhysicalTakeover = false
            state.agentCursorTarget = target ?? preTakeover
            state.agentCursorVisible = true
            syncPhysicalYieldDispatchState()
        } else if let target {
            state.agentCursorTarget = target
        }
    }

    private func dismissAgentCursor(physicalTakeover: Bool) {
        bumpCursorDismissEpoch()
        state.agentCursorDismissPhysicalTakeover = physicalTakeover
        state.agentCursorVisible = false
        state.agentCursorAngleDegrees = 0.0
        syncPhysicalYieldDispatchState()
    }

    private func wireExecutorDelegates() {
        var delegates = CommandExecutor.Delegates()

        delegates.onWillStartPointerActivity = { [weak self] preTakeoverPoint in
            guard let self else { return }
            let expectedEpoch = self.currentCursorDismissEpoch()
            await MainActor.run { [weak self] in
                guard let self,
                      self.currentCursorDismissEpoch() == expectedEpoch,
                      (self.hasActiveTurn || self.isExecutingStandaloneCommandForTesting),
                      !Task.isCancelled,
                      !self.physicalMonitor.isInterrupted() else {
                    return
                }
                let resolvedUserPoint = self.liveCursorProvider?() ?? preTakeoverPoint
                self.prepareAgentCursorTakeoverIfNeeded(preTakeoverPoint: resolvedUserPoint)
            }
        }

        delegates.onCursorMoved = { [weak self] point in
            guard let self else { return }
            let expectedEpoch = self.currentCursorDismissEpoch()
            Task { @MainActor [weak self] in
                guard let self,
                      self.currentCursorDismissEpoch() == expectedEpoch,
                      (self.hasActiveTurn || self.isExecutingStandaloneCommandForTesting),
                      !Task.isCancelled,
                      !self.physicalMonitor.isInterrupted() else {
                    return
                }
                self.lastPointerScreenPoint = point
                self.activateAgentCursorIfNeeded(target: point)
                self.pointerHover.updatePosition(point, overlay: self.drawingOverlay)
            }
        }

        delegates.onCursorClicked = { [weak self] point in
            guard let self else { return }
            let expectedEpoch = self.currentCursorDismissEpoch()
            Task { @MainActor [weak self] in
                guard let self,
                      self.currentCursorDismissEpoch() == expectedEpoch,
                      (self.hasActiveTurn || self.isExecutingStandaloneCommandForTesting),
                      !Task.isCancelled,
                      !self.physicalMonitor.isInterrupted() else {
                    return
                }
                self.lastPointerScreenPoint = point
                self.activateAgentCursorIfNeeded(target: point)
                guard self.state.clickEffectStyle != .off else {
                    self.state.triggerClickRipple(at: point)
                    return
                }
                let windowRect = self.resolveClickTargetWindowRect(at: point)
                let isDark = self.resolveClickIsDarkBackdrop(at: point)
                self.state.triggerClickRipple(
                    at: point,
                    targetWindowRect: windowRect,
                    isDarkBackdrop: isDark
                )
            }
        }

        delegates.onCursorAngleChanged = { [weak self] degrees in
            guard let self else { return }
            let expectedEpoch = self.currentCursorDismissEpoch()
            Task { @MainActor [weak self] in
                guard let self,
                      self.currentCursorDismissEpoch() == expectedEpoch,
                      (self.hasActiveTurn || self.isExecutingStandaloneCommandForTesting),
                      !Task.isCancelled,
                      !self.physicalMonitor.isInterrupted() else {
                    return
                }
                self.activateAgentCursorIfNeeded(target: nil)
                self.state.agentCursorAngleDegrees = degrees
                self.pointerHover.updateAngle(degrees)
            }
        }

        delegates.onLeftClickDismissAnnotation = { [weak self] point in
            self?.handleLeftClickDismissAnnotation(at: point) ?? false
        }

        delegates.onDrawingCommand = { [weak self] command in
            guard let self else { return "Overlay unavailable." }
            return try self.handleDrawingCommand(command)
        }

        delegates.onCanvasCommand = { [weak self] command in
            guard let self else { return "Canvas manager unavailable." }
            return try self.handleCanvasCommand(command)
        }

        delegates.onInkCommand = { [weak self] ink in
            guard let self else { return "Ink layer unavailable." }
            return try self.handleInkCommand(ink)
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
            return try await MainActor.run {
                let epoch = self.turnEpoch
                let gen = self.activeResponseGeneration
                if let expected = self.pendingConfirmDispatchContext,
                   expected.epoch != epoch || expected.responseGeneration != gen {
                    return "Confirm skipped (stale turn)."
                }
                guard (self.hasActiveTurn || self.isExecutingStandaloneCommandForTesting),
                      !Task.isCancelled,
                      !self.executionPermit.isRevoked,
                      !self.physicalMonitor.isInterrupted() else {
                    return "Confirm skipped (turn inactive or interrupted)."
                }
                let front = self.currentFrontmostIdentity()
                let winID = self.currentFrontmostWindowID(forPID: front.pid)
                let rev = try self.appSession.startConfirmReview(
                    durationMs: durationMs,
                    screenPoint: point,
                    mode: .softPacing,
                    turnEpoch: epoch,
                    responseGeneration: gen,
                    actionSummary: "操作前审阅 (\(Int(point.x)),\(Int(point.y)))",
                    targetBundleID: front.bundleID,
                    targetWindowID: winID,
                    nowMonotonic: self.monotonicNowProvider()
                )
                self.replyState.closedBySoftReview = true
                self.softReviewClosedGeneration = gen
                self.state.statusText = "等待确认 (\(Int(durationMs))ms)…"
                self.activateAgentCursorIfNeeded(target: point)
                self.activatePendingReviewGate(rev, epoch: epoch)
                return "Started review countdown (\(Int(rev.durationMs))ms) at (\(Int(point.x)),\(Int(point.y)))."
            }
        }

        delegates.onConfirmCancel = { [weak self] in
            guard let self else { return "No pending review." }
            return await MainActor.run {
                self.cancelActiveReviewFromModelCommand()
            }
        }

        delegates.onTaskCommand = { [weak self] command in
            guard let self else { throw DesktopControlError.noTaskSessionAvailable }
            return try self.appSession.handleTaskCommand(command)
        }

        delegates.onSessionControl = { [weak self] command in
            await MainActor.run { [weak self] in
                guard let self else { return }
                let physicalTakeover = self.physicalMonitor.isInterrupted()
                self.dismissAgentCursor(physicalTakeover: physicalTakeover)
                if command.kind == .stop {
                    self.replyState.stoppedByControlCommand = true
                } else if command.kind == .hangup {
                    self.replyState.hungUpByControlCommand = true
                    self.stopVoiceSession()
                }
            }
            return command.kind == .stop ? "Stopped." : "Hung up."
        }

        let safetyFrontmostProvider = env.frontmostAppProvider
        let safetyFrontmostTuple = env.frontmostApp
        if let provider = safetyFrontmostProvider {
            delegates.frontmostBundleID = { provider().bundleID }
        } else if let tuple = safetyFrontmostTuple {
            delegates.frontmostBundleID = { tuple().bundleID }
        }
        delegates.checkSafetyPolicy = { [weak self] command, screenPoint in
            guard let self else { return nil }
            let frontmost: AppIdentity?
            if QASandboxPolicy.shared.isEnabled {
                if let p = safetyFrontmostProvider {
                    frontmost = p()
                } else if let f = safetyFrontmostTuple {
                    let info = f()
                    frontmost = AppIdentity(name: info.name, bundleID: info.bundleID, pid: info.pid)
                } else {
                    frontmost = ExternalAppTracker.shared.resolveLiveTargetApp()
                }
            } else {
                frontmost = nil
            }
            let blockReason = SkydiveActions.evaluateSafetyPolicy(
                for: command,
                screenPoint: screenPoint,
                blockDockClicks: true,
                dockCheck: self.env.dockCheck,
                frontmostApp: frontmost
            )
            if let blockReason, blockReason.hasPrefix("QA_SANDBOX_POLICY") {
                self.currentTelemetry().logEvent("qa.sandbox_blocked", fields: [
                    "command": command.kind.rawValue,
                    "reason": blockReason,
                    "frontmost_app": frontmost?.name ?? "",
                    "bundle_id": frontmost?.bundleID ?? ""
                ])
            }
            return blockReason
        }

        let coordinator = self.epochCoordinator
        let initialTelemetry = self.telemetry
        if let sleepOverride = env.postActionSleep {
            delegates.sleepAsync = sleepOverride
            delegates.pressPacingSleepAsync = sleepOverride
            delegates.sleepWithModeAsync = { [weak self] nanoseconds, hard in
                let expectedEpoch = coordinator.currentEpoch
                let requestedMs = Double(nanoseconds) / 1_000_000.0
                let effectiveHard = hard || requestedMs < EarlyExitWaitDetector.activationThresholdMs
                let start = CFAbsoluteTimeGetCurrent()
                if nanoseconds > 0 {
                    await sleepOverride(nanoseconds)
                }
                let actualMs = max(0.0, (CFAbsoluteTimeGetCurrent() - start) * 1000.0)
                let cancelled = Task.isCancelled || coordinator.currentEpoch != expectedEpoch
                let outcome = SleepExecutionOutcome(
                    requestedMs: requestedMs,
                    actualMs: actualMs,
                    requestedHard: hard,
                    effectiveHard: effectiveHard,
                    earlyExited: false,
                    exitReason: cancelled ? .cancelled : .completed
                )
                let logger = self?.currentTelemetry() ?? initialTelemetry
                logger.logEvent("sleep.executed", fields: outcome.telemetryFields)
                return outcome
            }
        } else {
            let streamThumbOverride = env.streamThumbnail
            let frontmostProviderOverride = env.frontmostAppProvider
            let frontmostOverride = env.frontmostApp
            let sleepBaselineLock = self.preActionSleepBaselineLock
            delegates.sleepAsync = { nanoseconds in
                let expectedEpoch = coordinator.currentEpoch
                _ = await Self.performAdaptiveSleep(
                    nanoseconds: nanoseconds,
                    hard: false,
                    expectedEpoch: expectedEpoch,
                    coordinator: coordinator
                )
            }
            delegates.sleepWithModeAsync = { [weak self] nanoseconds, hard in
                let expectedEpoch = coordinator.currentEpoch
                let requestedMs = Double(nanoseconds) / 1_000_000.0
                let effectiveHard = hard || requestedMs < EarlyExitWaitDetector.activationThresholdMs
                // Consume pre-action baseline once per sleep so a subsequent standalone sleep
                // starts from a clean baseline, and never pass baselines to hard/micro sleeps.
                let consumedBaseline: PreActionSleepBaseline = sleepBaselineLock.withLock { state in
                    let snapshot = state
                    state.sample = nil
                    state.pid = nil
                    return snapshot
                }
                let pidProvider: (@Sendable () async -> pid_t?)?
                if let f = frontmostProviderOverride {
                    pidProvider = { f().pid }
                } else if let f = frontmostOverride {
                    pidProvider = { f().pid }
                } else {
                    pidProvider = nil
                }
                let sampleProvider: (@Sendable () -> ScreenCaptureManager.StreamThumbnailSample?)?
                if !effectiveHard && streamThumbOverride == nil {
                    let targetDisplayID = consumedBaseline.displayID
                    sampleProvider = {
                        ScreenCaptureManager.shared.latestStreamThumbnailSample(for: targetDisplayID)
                    }
                } else {
                    sampleProvider = nil
                }
                let outcome = await Self.performAdaptiveSleep(
                    nanoseconds: nanoseconds,
                    hard: hard,
                    expectedEpoch: expectedEpoch,
                    coordinator: coordinator,
                    frontmostPIDProvider: pidProvider,
                    streamThumbnailProvider: streamThumbOverride,
                    streamSampleProvider: sampleProvider,
                    preActionBaselinePID: (!effectiveHard && streamThumbOverride == nil) ? consumedBaseline.pid : nil,
                    preActionBaselineSample: (!effectiveHard && streamThumbOverride == nil) ? consumedBaseline.sample : nil
                )
                let logger = self?.currentTelemetry() ?? initialTelemetry
                logger.logEvent("sleep.executed", fields: outcome.telemetryFields)
                return outcome
            }
            delegates.pressPacingSleepAsync = nil
        }

        commandExecutor.delegates = delegates
    }

    internal func resolveClickTargetWindowRect(
        at point: CGPoint,
        liveWindowLookup: ((CGPoint) -> ClickEffectWindowResolver.LiveLookupResult)? = nil
    ) -> CGRect? {
        if commandExecutor.settings.postEvents, env.clickAction == nil {
            let lookup = liveWindowLookup ?? ClickEffectWindowResolver.resolveLiveTargetWindow(at:)
            switch lookup(point) {
            case .resolved(let liveRect):
                return liveRect
            case .unavailable:
                break
            }
        }
        if let frameWindow = latestFrame?.windowFrame,
           frameWindow.width >= ClickEffectWindowResolver.minWindowSize.width,
           frameWindow.height >= ClickEffectWindowResolver.minWindowSize.height,
           frameWindow.contains(point) {
            return frameWindow
        }
        return nil
    }

    internal func resolveClickIsDarkBackdrop(at point: CGPoint) -> Bool {
        let space = commandExecutor.coordinateSpace
        if let backdrop = latestBackdropImage,
           space.screenBounds.standardized.contains(point) {
            let picPoint = CoordinateResolver.cgPointToFramePixel(point, in: space)
            let safeW = max(1.0, space.frameWidth)
            let safeH = max(1.0, space.frameHeight)
            let nx = min(1.0, max(0.0, (Double(picPoint.x) / safeW) - 0.04))
            let ny = min(1.0, max(0.0, (Double(picPoint.y) / safeH) - 0.02))
            if let luma = BackdropContrastResolver.sampleRelativeLuminance(
                in: backdrop,
                normalizedAnchor: CGPoint(x: nx, y: ny)
            ) {
                return luma < BackdropContrastResolver.darkBackdropThreshold
            }
        }
        return NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    // MARK: - Public Lifecycle & Interaction API

    public func toggleListening() {
        if state.isVoiceActive {
            stopVoiceSession()
        } else {
            startVoiceSession()
        }
    }

    private func recordCancelledUtteranceID(_ id: String) {
        guard !id.isEmpty else { return }
        if cancelledUtteranceIDs.insert(id).inserted {
            cancelledUtteranceOrder.append(id)
            while cancelledUtteranceOrder.count > 64 {
                let evicted = cancelledUtteranceOrder.removeFirst()
                cancelledUtteranceIDs.remove(evicted)
            }
        }
    }

    private func recordStoppedOrSupersededUtteranceID(_ id: String) {
        guard !id.isEmpty else { return }
        if stoppedOrSupersededUtteranceIDs.insert(id).inserted {
            stoppedOrSupersededUtteranceOrder.append(id)
            while stoppedOrSupersededUtteranceOrder.count > 64 {
                let evicted = stoppedOrSupersededUtteranceOrder.removeFirst()
                stoppedOrSupersededUtteranceIDs.remove(evicted)
            }
        }
    }

    private func recordPreemptedUtteranceID(_ id: String) {
        guard !id.isEmpty else { return }
        if preemptedUtteranceIDs.insert(id).inserted {
            preemptedUtteranceOrder.append(id)
            while preemptedUtteranceOrder.count > 64 {
                let evicted = preemptedUtteranceOrder.removeFirst()
                preemptedUtteranceIDs.remove(evicted)
            }
        }
    }

    private func popPreemptedTelemetryUtteranceID(normalizedItemID: String?) -> String? {
        if let id = normalizedItemID, let mapped = preemptedTelemetryUtteranceIDByItemID.removeValue(forKey: id) {
            return mapped
        }
        if !pendingAnonymousPreemptedTelemetryUtteranceIDs.isEmpty {
            return pendingAnonymousPreemptedTelemetryUtteranceIDs.removeFirst()
        }
        return nil
    }

    private func clearPreemptedUtteranceTracking() {
        preemptedUtteranceIDs.removeAll()
        preemptedUtteranceOrder.removeAll()
        pendingAnonymousPreemptedFinalCount = 0
        preemptedTelemetryUtteranceIDByItemID.removeAll()
        pendingAnonymousPreemptedTelemetryUtteranceIDs.removeAll()
    }

    private func clearDeferredPreemptedVoiceState(clearBuffer: Bool = false) {
        hasDeferredPreemptedVoiceFragments = false
        clearPreemptedUtteranceTracking()
        if clearBuffer {
            unactedVoiceBuffer.clear()
        }
    }

    private func removeDeferredPreemptedVoiceFragments(matchingUtteranceIDs utteranceIDs: Set<String>) {
        clearPreemptedUtteranceTracking()
        _ = unactedVoiceBuffer.removeFragments(matchingUtteranceIDs: utteranceIDs)
        hasDeferredPreemptedVoiceFragments = !unactedVoiceBuffer.isEmpty
    }

    /// Returns `true` when an arriving `.userTranscript(isFinal: true)` belongs to an older committed
    /// utterance A that was superseded by a newer utterance B (`voiceUtteranceActive || awaitingVoiceUtteranceFinal`).
    /// - Identified utterances (`itemID != nil`) match deterministically by ID across both active speech and
    ///   post-stop awaiting windows.
    /// - Anonymous slots (`itemID == nil`, or an older A whose ID wasn't known before B started) only match
    ///   while B is actively speaking (`voiceUtteranceActive == true`) so a missing/dropped anonymous A Final
    ///   can never be confused with B's own Final after B stops.
    private func consumePreemptedOlderUtteranceMatch(normalizedItemID: String?) -> Bool {
        guard voiceUtteranceActive || awaitingVoiceUtteranceFinal else { return false }
        if let id = normalizedItemID {
            if preemptedUtteranceIDs.remove(id) != nil {
                return true
            }
            if let currentID = activeUtteranceID, currentID != id {
                if pendingAnonymousPreemptedFinalCount > 0 {
                    pendingAnonymousPreemptedFinalCount -= 1
                }
                return true
            }
            if voiceUtteranceActive, pendingAnonymousPreemptedFinalCount > 0, activeUtteranceID == nil {
                pendingAnonymousPreemptedFinalCount -= 1
                return true
            }
            return false
        } else if voiceUtteranceActive && pendingAnonymousPreemptedFinalCount > 0 {
            pendingAnonymousPreemptedFinalCount -= 1
            return true
        }
        return false
    }

    /// Safety net: if a newer utterance B ends up empty or times out after earlier fragment(s) A were
    /// deferred into `unactedVoiceBuffer`, flush A immediately so real user speech is never swallowed.
    @discardableResult
    private func flushDeferredVoiceFragmentsIfNeeded(reason: String) -> Bool {
        guard hasDeferredPreemptedVoiceFragments,
              !hasActiveTurn,
              !isPromotingSpeculative,
              state.isVoiceActive,
              !state.isMuted else {
            return false
        }
        let now = monotonicNowProvider()
        pruneUnactedVoiceBuffer(now: now)
        let totalBuffered = unactedVoiceBuffer.count
        let flushedUtteranceIDs = unactedVoiceBuffer.retainedUtteranceIDs
        guard let latestFragment = unactedVoiceBuffer.popLatestFragment(now: now) else {
            hasDeferredPreemptedVoiceFragments = false
            return false
        }
        // Keep `hasDeferredPreemptedVoiceFragments` true if earlier entries remain so `submitPrompt`
        // coalesces them ahead of `latest`; otherwise clear it so a single deferred fragment submits cleanly.
        hasDeferredPreemptedVoiceFragments = !unactedVoiceBuffer.isEmpty
        var flushFields: [String: Any] = [
            "reason": reason,
            "fragment_count": totalBuffered,
        ]
        if !flushedUtteranceIDs.isEmpty {
            flushFields["utterance_ids"] = flushedUtteranceIDs
        }
        telemetry.logEvent("voice.deferred_fragments_flushed", fields: flushFields)
        transcriptBuffer = latestFragment.text
        state.liveTranscript = latestFragment.text
        submitPrompt(
            latestFragment.text,
            source: "voice",
            speechOnset: nil,
            utteranceID: latestFragment.telemetryUtteranceID
        )
        return true
    }

    private func resetCancelledUtteranceTracking() {
        activeUtteranceID = nil
        activeVoiceTelemetryUtteranceID = nil
        cancelledUtteranceIDs.removeAll()
        cancelledUtteranceOrder.removeAll()
        stoppedOrSupersededUtteranceIDs.removeAll()
        stoppedOrSupersededUtteranceOrder.removeAll()
        voiceUtteranceLedger.removeAll()
        pendingPartialBrakes.removeAll()
        hasAnonymousPartialBrake = false
        pendingAnonymousCancelledFinalCount = 0
        clearDeferredPreemptedVoiceState(clearBuffer: false)
    }

    private func cancelSpeechStoppedWatchdog() {
        speechStoppedWatchdogGeneration &+= 1
        speechStoppedWatchdogTask?.cancel()
        speechStoppedWatchdogTask = nil
    }

    private func armSpeechStoppedWatchdog() {
        cancelSpeechStoppedWatchdog()
        guard speechStoppedFinalTimeoutSeconds.isFinite, speechStoppedFinalTimeoutSeconds > 0 else { return }
        let timeoutSeconds = max(0.01, speechStoppedFinalTimeoutSeconds)
        let timeoutNs = UInt64((timeoutSeconds * 1_000_000_000.0).rounded())
        let generation = speechStoppedWatchdogGeneration
        let watchedUID = activeVoiceTelemetryUtteranceID
        speechStoppedWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNs)
            guard let self, !Task.isCancelled else { return }
            guard self.speechStoppedWatchdogGeneration == generation else { return }
            self.speechStoppedWatchdogTask = nil
            guard self.activeVoiceTelemetryUtteranceID == watchedUID else { return }
            self.handleSpeechStoppedWatchdogTimeout()
        }
    }

    private func handleSpeechStoppedWatchdogTimeout() {
        guard awaitingVoiceUtteranceFinal, !isPromotingSpeculative, !voiceUtteranceActive,
              !hasActiveTurn || activeEarlyPlannerTurn != nil else { return }
        let timedOutTelemetryUID = activeVoiceTelemetryUtteranceID
        if let timedOutID = activeUtteranceID, !timedOutID.isEmpty {
            recordCancelledUtteranceID(timedOutID)
        } else if activeEarlyPlannerTurn == nil {
            // A salvaged turn has a tracked UID. Don't charge its timeout to the next anonymous Final.
            pendingAnonymousCancelledFinalCount += 1
        }
        var timeoutFields: [String: Any] = [
            "timeout_seconds": speechStoppedFinalTimeoutSeconds,
        ]
        if let timedOutTelemetryUID, !timedOutTelemetryUID.isEmpty {
            timeoutFields["utterance_id"] = timedOutTelemetryUID
        }
        telemetry.logEvent("voice.speech_stopped_timeout", fields: timeoutFields)
        settleMissingVoiceFinal(speculativeReason: "cancelled", flushReason: "newer_speech_stopped_timeout")
    }

    /// Both ASR's deadline and the fallback watchdog can win. Retire just the Final
    /// wait, not the active planner's response, permit, commands or visible feedback.
    private func settleMissingVoiceFinal(speculativeReason: String, flushReason: String) {
        if let early = activeEarlyPlannerTurn {
            if let uid = activeVoiceTelemetryUtteranceID {
                voiceUtteranceLedger.insert(uid, .resolved)
                pendingBargeInUtteranceUIDs.remove(uid)
            }
            speechChainTracker.endChain(early.speechChainID)
            let sidecar = cloudDecisionSidecar
            Task { await sidecar.endChain(early.speechChainID) }
            resetEarlyPlanner()
            // The early request already included these clauses; remove only its chain's fragments.
            var earlyUIDs = Set(early.utteranceIDs)
            for entry in early.committedDeferredEntries { earlyUIDs.insert(entry.utteranceID) }
            removeDeferredPreemptedVoiceFragments(matchingUtteranceIDs: earlyUIDs)
        }
        awaitingVoiceUtteranceFinal = false
        activeUtteranceID = nil
        activeVoiceTelemetryUtteranceID = nil
        clearActiveTurnFollowUpSpeech()
        transcriptBuffer = ""
        lastSpeechStoppedAt = nil
        guard !hasActiveTurn else { return }
        discardPendingSpeculative(reason: speculativeReason)
        invalidatePrewarmedFrames()
        state.transcriptFeedback.clear()
        state.blossomStatus.clearTaskTitle()
        state.phase = state.isVoiceActive ? (state.isMuted ? .muted : .listening) : .idle
        state.statusText = state.isVoiceActive
            ? (state.isMuted ? "已静音" : "正在聆听…")
            : "就绪 · \(config.voiceHotkeyDisplayLabel) 唤醒"
        _ = flushDeferredVoiceFragmentsIfNeeded(reason: flushReason)
    }

    private func matchesForegroundUtterance(
        telemetryUtteranceID: String?,
        utteranceID: String?,
        itemID: String?
    ) -> Bool {
        let incomingUID = (telemetryUtteranceID?.isEmpty == false) ? telemetryUtteranceID : nil
        let activeUID = (activeVoiceTelemetryUtteranceID?.isEmpty == false) ? activeVoiceTelemetryUtteranceID : nil
        if incomingUID != nil || activeUID != nil {
            guard incomingUID == activeUID else { return false }
        }

        let incomingIDs = [itemID, utteranceID].compactMap { id -> String? in
            guard let id, !id.isEmpty else { return nil }
            return id
        }
        let activeID = (activeUtteranceID?.isEmpty == false) ? activeUtteranceID : nil
        if let activeID {
            guard incomingIDs.contains(activeID) else { return false }
        } else if !incomingIDs.isEmpty && incomingUID == nil {
            return false
        }
        return incomingUID != nil || activeID != nil
    }

    private func handleASRCommitTimedOut(
        utteranceID: String?,
        itemID: String?,
        telemetryUtteranceID: String?
    ) {
        let normalizedUID = (telemetryUtteranceID?.isEmpty == false) ? telemetryUtteranceID : nil
        let candidateIDs = [itemID, utteranceID].compactMap { id -> String? in
            guard let id, !id.isEmpty else { return nil }
            return id
        }
        for id in candidateIDs {
            recordStoppedOrSupersededUtteranceID(id)
            preemptedUtteranceIDs.remove(id)
            preemptedTelemetryUtteranceIDByItemID.removeValue(forKey: id)
        }
        if candidateIDs.isEmpty,
           let uid = normalizedUID,
           let idx = pendingAnonymousPreemptedTelemetryUtteranceIDs.firstIndex(of: uid) {
            pendingAnonymousPreemptedTelemetryUtteranceIDs.remove(at: idx)
            if pendingAnonymousPreemptedFinalCount > 0 {
                pendingAnonymousPreemptedFinalCount -= 1
            }
        }
        if let uid = normalizedUID {
            pendingBargeInUtteranceUIDs.remove(uid)
            voiceUtteranceLedger.insert(uid, .resolved)
            resolveActiveTurnFollowUpSpeech(uid)
        }
        _ = matchPartialBrake(uid: normalizedUID, itemID: itemID, consume: true)
        if let uid = normalizedUID, voiceHolds[uid] != nil {
            // Authoritative per-utterance ASR deadline expired while a commit-risk action may be
            // held for this utterance: fail closed WITHOUT marking unrelated younger holds resolved.
            telemetry.logEvent("voice.commit_barrier_timeout", fields: [
                "utterance_id": uid,
                "reason": "asr_commit_timed_out",
            ])
            failClosedHold(forUtteranceID: uid, reason: "asr_commit_timed_out")
            return
        }

        guard awaitingVoiceUtteranceFinal,
              !hasActiveTurn || activeEarlyPlannerTurn != nil,
              !isPromotingSpeculative,
              !voiceUtteranceActive,
              matchesForegroundUtterance(
                  telemetryUtteranceID: telemetryUtteranceID,
                  utteranceID: utteranceID,
                  itemID: itemID
              ) else {
            return
        }

        cancelSpeechStoppedWatchdog()
        settleMissingVoiceFinal(speculativeReason: "asr_final_timeout", flushReason: "asr_final_timeout")
    }

    private func clearPendingVoiceTranscriptionHUD(cancelAwaitingFinal: Bool) {
        transcriptBuffer = ""
        lastSpeechStoppedAt = nil
        state.transcriptFeedback.clear()
        voiceUtteranceActive = false
        if cancelAwaitingFinal && awaitingVoiceUtteranceFinal {
            cancelSpeechStoppedWatchdog()
            if let utteranceID = activeUtteranceID, !utteranceID.isEmpty {
                recordCancelledUtteranceID(utteranceID)
            } else {
                pendingAnonymousCancelledFinalCount += 1
            }
            activeUtteranceID = nil
            activeVoiceTelemetryUtteranceID = nil
            awaitingVoiceUtteranceFinal = false
            speechOnsetTask?.cancel()
            speechOnsetTask = nil
            speechOnsetSnapshot = nil
            prewarmedFrame = nil
            prewarmedFrameStreamSequence = nil
        }
    }

    public func toggleMute() {
        guard state.isVoiceActive else { return }
        state.isMuted.toggle()
        audio.setMuted(state.isMuted)
        if state.isMuted {
            clearAllPartialBrakes(markResolved: true)
            releaseVoiceHolds(discard: true)
            discardPendingSpeculative(reason: "cancelled")
            cancelSpeculativePromotionInFlight()
            clearDeferredPreemptedVoiceState(clearBuffer: !hasActiveTurn)
            activeVoiceTelemetryUtteranceID = nil
            if let pcmContinuation = pcmForwardingContinuation {
                pcmContinuation.yield(.clearBuffer)
            } else {
                let transport = realtime
                Task {
                    await transport.clearVoiceAudioBuffer()
                }
            }
            if !hasActiveTurn {
                clearPendingVoiceTranscriptionHUD(cancelAwaitingFinal: true)
            }
        }
        if !hasActiveTurn {
            state.phase = state.isMuted ? .muted : .listening
            state.statusText = state.isMuted ? "已静音" : "正在聆听…"
        }
    }

    public func startVoiceSession() {
        guard !state.isVoiceActive else { return }
        let generation = voiceForwardingGate.beginStart()
        cancelSpeechStoppedWatchdog()
        discardPendingSpeculative(reason: "cancelled")
        cancelSpeculativePromotionInFlight()
        awaitingVoiceUtteranceFinal = false
        voiceUtteranceActive = false
        resetCancelledUtteranceTracking()
        state.lastError = nil
        state.isTextComposing = false
        state.onReleaseFocus?()
        state.isExpanded = true
        state.isVoiceActive = true
        state.isVoiceDormant = false
        state.isMuted = false
        audio.setMuted(false)
        audioMeterDispatchGate.reset()
        if !hasActiveTurn {
            state.phase = .listening
            state.statusText = "正在连接语音…"
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.stopVoiceTranscriptionTask?.value
            guard self.voiceForwardingGate.isCurrent(generation) else { return }

            let micOK: Bool
            if let override = self.env.micPermission {
                micOK = await override()
            } else if self.audio.isExternalFixtureInputEnabled {
                micOK = true
            } else {
                micOK = await SkydivePermissions.requestMicrophoneIfNeeded()
            }
            guard self.voiceForwardingGate.isCurrent(generation) else { return }
            guard micOK else {
                _ = self.voiceForwardingGate.disableAndAdvance()
                self.state.isVoiceActive = false
                if !self.hasActiveTurn {
                    self.state.phase = .idle
                }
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
                if !self.hasActiveTurn && self.executionPermit.isRevoked {
                    self.executionPermit = ExecutionPermit()
                }
                if self.config.cloudDecisionMode != .off {
                    let sidecar = self.cloudDecisionSidecar
                    Task { await sidecar.warmUp() }
                }
                if !self.hasActiveTurn {
                    self.state.phase = .listening
                    self.state.statusText = "正在聆听…"
                }
                self.voiceCuePlayer.play(.startListening)
                self.telemetry.logEvent("voice_session_started", fields: [:])
            } catch {
                guard self.voiceForwardingGate.isCurrent(generation) else { return }
                _ = self.voiceForwardingGate.disableAndAdvance()
                self.isVoiceLiveActive = false
                self.state.isVoiceActive = false
                if !self.hasActiveTurn {
                    self.state.phase = .idle
                }
                self.state.lastError = error.localizedDescription
                self.telemetry.logEvent("voice_session_error", fields: ["error": error.localizedDescription])
            }
        }
    }

    public func stopVoiceSession(
        triggerConsolidation: Bool = true,
        playCue: Bool = true,
        clearDesktopAnnotations: Bool = true
    ) {
        clearAllPartialBrakes(markResolved: true)
        releaseVoiceHolds(discard: true)
        let wasVoiceActive = state.isVoiceActive || isVoiceLiveActive
        _ = voiceForwardingGate.disableAndAdvance()
        cancelSpeechStoppedWatchdog()
        audio.setMuted(false)
        audio.stop()
        audioMeterDispatchGate.reset()
        state.audioMeter.reset()
        isVoiceLiveActive = false
        state.isVoiceActive = false
        state.isVoiceDormant = false
        state.isMuted = false
        state.lastError = nil
        if playCue && wasVoiceActive {
            voiceCuePlayer.play(.stopListening)
        }
        discardPendingSpeculative(reason: "cancelled")
        cancelSpeculativePromotionInFlight()
        clearWarmedSpeechStartFrame()
        let previousStopTask = stopVoiceTranscriptionTask
        let transport = realtime
        stopVoiceTranscriptionTask = Task {
            await previousStopTask?.value
            await transport.stopVoiceTranscription()
        }
        if clearDesktopAnnotations {
            clearDesktopAnnotationsByUser()
        }
        clearDeferredPreemptedVoiceState(clearBuffer: true)
        cancelCloudDecisionEvaluation()
        if let cid = speechChainTracker.activeChain?.chainID {
            let sidecar = cloudDecisionSidecar
            Task { await sidecar.endChain(cid) }
        }
        speechChainTracker.reset()
        resetEarlyPlanner()
        recentAmbientBuffer.clear()
        speakerProfileStore.resetSessionClusters()
        speakerAudioTap.reset()
        pendingVoiceAdmissionContext = nil
        isPushToTalkActive = false
        clearSpeechStartPTTBindings()
        activeTurnRawVoicePrompt = nil
        activeTurnStartedAt = nil
        activeTurnScopedUnactedUtteranceIDs = nil
        clearPendingVoiceTranscriptionHUD(cancelAwaitingFinal: !hasActiveTurn)
        if hasActiveTurn {
            recordActiveTurnTrajectoryIfNonEmpty(interrupted: true)
        } else {
            state.blossomStatus.clearTaskTitle()
            state.phase = .idle
            state.statusText = "就绪 · \(config.voiceHotkeyDisplayLabel) 唤醒"
        }
        telemetry.logEvent("voice_session_stopped", fields: [:])
        if triggerConsolidation {
            scheduleMemoryConsolidationIfNeeded(isSessionEnding: true)
        }
    }

    /// Unified stop entry point wired to the Status Pill Stop button: cancels any active turn,
    /// command runner, speculative inference, or pending voice utterance (checked via real execution
    /// state rather than UI `phase` alone), stops voice capture, returns cleanly to Idle `Control computer`,
    /// and plays at most ONE voice cue (`.interrupt` if cancelling an active task, else `.stopListening`).
    /// When interrupting an actively running task, desktop annotations are preserved so answer cards
    /// remain readable; when stopping an idle voice session, all desktop annotations are cleared cleanly.
    public func stopAll(triggerConsolidation: Bool = true, playCue: Bool = true) {
        cancelSpeechStoppedWatchdog()
        let hadActiveTask = hasActiveTurn
            || commandRunnerTask != nil
            || activeTurnTask != nil
            || finalizeResponseTask != nil
            || responseInFlight
            || pendingSpeculativeTurn != nil
            || isPromotingSpeculative
            || NativeHUDInteraction.isBusyPhase(state.phase)
        let hadPendingVoiceWork = awaitingVoiceUtteranceFinal || voiceUtteranceActive
        let wasVoiceActive = state.isVoiceActive || isVoiceLiveActive

        if hadActiveTask || hadPendingVoiceWork {
            interrupt(playCue: false)
        } else if state.agentCursorVisible {
            dismissAgentCursor(physicalTakeover: physicalMonitor.isInterrupted())
        }
        if wasVoiceActive {
            stopVoiceSession(
                triggerConsolidation: triggerConsolidation,
                playCue: false,
                clearDesktopAnnotations: !hadActiveTask
            )
        }

        state.isVoiceActive = false
        state.isVoiceDormant = false
        state.isMuted = false
        state.lastError = nil
        audio.setMuted(false)
        state.blossomStatus.clearTaskTitle()
        state.phase = .idle
        state.statusText = hadActiveTask ? "已中断" : "就绪 · \(config.voiceHotkeyDisplayLabel) 唤醒"

        if playCue {
            if hadActiveTask {
                voiceCuePlayer.play(.interrupt)
            } else if wasVoiceActive {
                voiceCuePlayer.play(.stopListening)
            }
        }
    }

    public func prewarmAuth() async {
        await auth.prewarm()
    }

    public func interrupt(playCue: Bool = true, physicalTakeover: Bool = false) {
        interruptInternal(playCue: playCue, physicalTakeover: physicalTakeover, discardSpeechHolds: true)
    }

    private func interruptInternal(
        playCue: Bool,
        physicalTakeover: Bool,
        discardSpeechHolds: Bool
    ) {
        executionPermit.revoke()
        if discardSpeechHolds {
            clearAllPartialBrakes(markResolved: true)
        } else {
            hasAnonymousPartialBrake = false
        }
        let wasActive = hasActiveTurn
        let effectivePhysicalTakeover = physicalTakeover || physicalMonitor.isInterrupted()
        let hadInterruptibleWork = wasActive
            || commandRunnerTask != nil
            || activeTurnTask != nil
            || finalizeResponseTask != nil
            || responseInFlight
            || awaitingVoiceUtteranceFinal
            || pendingSpeculativeTurn != nil
            || isPromotingSpeculative
            || NativeHUDInteraction.isBusyPhase(state.phase)
        if playCue && hadInterruptibleWork {
            voiceCuePlayer.play(.interrupt)
        }
        audioMeterDispatchGate.reset()
        state.audioMeter.reset()
        cancelSpeechStoppedWatchdog()
        discardPendingSpeculative(reason: "cancelled")
        cancelSpeculativePromotionInFlight()
        cancelCloudDecisionEvaluation()
        if let cid = speechChainTracker.activeChain?.chainID {
            let sidecar = cloudDecisionSidecar
            Task { await sidecar.endChain(cid) }
        }
        speechChainTracker.reset()
        resetEarlyPlanner()
        pendingVoiceAdmissionContext = nil
        activePromotedSpeculativeID = nil
        activeTurnRound = 0
        activeTurnCallID = nil
        activeTurnRawVoiceUtteranceID = nil
        telemetry.clearActiveLLMRound()
        clearDeferredPreemptedVoiceState(clearBuffer: true)
        activeTurnRawVoicePrompt = nil
        activeTurnStartedAt = nil
        activeTurnScopedUnactedUtteranceIDs = nil
        activeTurnAppliedAnyVFSPatch = false
        checkedTransitions.removeAll()
        stopErrorSelfHealUsedInTurn = false
        replyState.awaitingSpotlightVerification = false
        replyState.preHotkeySpotlightSnapshot = nil
        replyState.activeKeyboardTransaction = nil
        replyState.spotlightHotReuseState = nil
        spotlightOpenedByCurrentTurn = nil
        revokedSpotlightRecoveryCandidate = nil
        expectedKeyboardTarget = nil
        if wasActive {
            recordActiveTurnTrajectoryIfNonEmpty(interrupted: true)
        }
        let interruptedGeneration = epochCoordinator.currentEpoch
        _ = handleInterruptedExternalActionsIfNeeded()
        clearActiveTurnFollowUpSpeech()
        preActionSleepBaselineLock.withLock { $0 = PreActionSleepBaseline() }
        resetSteering(discardSpeech: discardSpeechHolds)
        bumpTurnEpoch()
        activeTurnTask?.cancel()
        activeTurnTask = nil
        commandRunnerTask?.cancel()
        commandRunnerTask = nil
        finalizeResponseTask?.cancel()
        finalizeResponseTask = nil
        pendingCommands.removeAll()
        replyState.activeStreamingInkText = nil
        replyState.dismissedStreamingText1 = false
        replyState.streamedPartialProse = nil
        cancelAllStreamingInkTexts()
        finishVisualActions(interrupted: true)
        resetTurnLatencyMilestones()
        clearPendingVoiceTranscriptionHUD(cancelAwaitingFinal: discardSpeechHolds && !wasActive)
        _ = commandExecutor.releaseAllHeldInputs()
        softReviewClosedGeneration = nil
        lastReviewExecutionBlock = nil
        partialCancelledReviewUtterances.removeAll()
        invalidatePendingReviewForLifecycle(reason: "turn_interrupted")
        dismissAgentCursor(physicalTakeover: effectivePhysicalTakeover)
        pendingPhysicalYieldFence = nil
        physicalMonitor.reset()
        responseInFlight = false
        activeResponseGeneration = realtime.reserveResponseGeneration()
        hasActiveTurn = false

        scheduleTransportCancellation()

        state.isStreamingAnswer = false
        state.lastError = nil
        state.transcriptFeedback.clear()
        state.blossomStatus.clearTaskTitle()
        state.requestNarrationInterrupt(.escapeInterrupt)
        state.phase = state.isVoiceActive ? (state.isMuted ? .muted : .listening) : .idle
        state.statusText = "已中断"

        if wasActive {
            telemetry.finishTurn(status: "interrupted", interrupted: true, generation: interruptedGeneration)
        }

        if activeTurnAwaitingCompletion {
            activeTurnAwaitingCompletion = false
            onTurnCompleted?(latestAssistantReply, "Interrupted")
        }
    }

    public func submitTextPrompt(_ rawText: String) {
        submitPrompt(rawText, source: "text", speechOnset: nil)
    }

    private var isUnactedVoiceTurn: Bool {
        hasActiveTurn
            && currentTurnInputSource == "voice"
            && !effectLedger.hasExternalSideEffect
            && effectLedger.count == 0
            && activeTurnVisualProgress.count == 0
            && replyState.patchSummaries.isEmpty
            && !activeTurnAppliedLongTermMemoryPatch
            && !activeTurnAppliedAnyVFSPatch
            && pendingVFSPatchTasks.isEmpty
            && !steeringInbox.hasSteered
    }

    private func recordVoiceComposition(
        fragments: UnactedVoiceFragmentBuffer, latestUID: String?, wasDeferred: Bool
    ) -> [String] {
        var ids = fragments.retainedUtteranceIDs
        if let uid = latestUID, !uid.isEmpty, !ids.contains(uid) { ids.append(uid) }
        if !fragments.isEmpty {
            var fields: [String: Any] = ["fragment_count": fragments.count]
            if wasDeferred { fields["deferred_before_submit"] = true }
            if let uid = latestUID, !uid.isEmpty { fields["utterance_id"] = uid }
            if !ids.isEmpty { fields["utterance_ids"] = ids }
            telemetry.logEvent("voice.unacted_coalesced", fields: fields)
        }
        return ids
    }

    private func submitPrompt(
        _ rawText: String,
        source: String,
        speechOnset: SpeechOnsetSnapshot?,
        utteranceID: String? = nil,
        earlyDecision: CloudDecisionResult? = nil,
        supersedingEarlyTurn: Bool = false,
        earlyHandoffUtteranceIDs: [String]? = nil,
        displayTranscriptOverride: String? = nil
    ) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if source == "voice", blockVoiceTurnIfScreenLocked(stage: "submit_prompt", utteranceID: utteranceID) {
            return
        }
        let isEarlyPlannerDispatch = (earlyDecision != nil)

        hasAnonymousPartialBrake = false
        cancelEarlyHandoffVerification()
        // A post-stop early dispatch owns the prefix, not the outstanding ASR Final.
        if !isEarlyPlannerDispatch { cancelSpeechStoppedWatchdog() }
        discardPendingSpeculative(reason: "cancelled")
        cancelSpeculativePromotionInFlight()

        let now = monotonicNowProvider()
        let previousWasUnactedVoiceTurn = isUnactedVoiceTurn
        let previousRawVoicePrompt = activeTurnRawVoicePrompt
        let previousTurnStartedAt = activeTurnStartedAt
        let previousRawVoiceUtteranceID = activeTurnRawVoiceUtteranceID

        if !(source == "text" && state.keepFocusAfterSubmit) {
            state.onReleaseFocus?()
        }
        let invalidatedPrewarmedFrame = interruptActiveTurnSilently(
            skipTrajectoryRecord: previousWasUnactedVoiceTurn
        )
        let epoch = bumpTurnEpoch()

        let hadDeferredFragments = hasDeferredPreemptedVoiceFragments
        if !isEarlyPlannerDispatch && !supersedingEarlyTurn {
            clearDeferredPreemptedVoiceState(clearBuffer: false)
        }

        let effectivePrompt: String
        var turnUtteranceIDs: [String] = []
        if source == "voice" && isEarlyPlannerDispatch {
            // Early planner turn already receives the combined chain partial; preserve deferred
            // fragments in `speechChainTracker` so the arriving Final can compose the full sentence.
            effectivePrompt = trimmed
            if let chainUIDs = speechChainTracker.activeChain?.utteranceIDs, !chainUIDs.isEmpty {
                turnUtteranceIDs = chainUIDs
            }
            if let uid = utteranceID, !uid.isEmpty, !turnUtteranceIDs.contains(uid) {
                turnUtteranceIDs.append(uid)
            }
            var earlyScoped = Set(turnUtteranceIDs)
            if let activeChain = speechChainTracker.activeChain,
               activeChain.chainID == earlyDecision?.speechChainID {
                for entry in activeChain.deferredEntries { earlyScoped.insert(entry.utteranceID) }
            }
            activeTurnScopedUnactedUtteranceIDs = earlyScoped
            activeTurnRawVoicePrompt = trimmed
            activeTurnRawVoiceUtteranceID = (utteranceID?.isEmpty == false) ? utteranceID : nil
        } else if source == "voice" && supersedingEarlyTurn {
            // Early-planner Final handoff (Branch 1 continuation or Branch 3 replan):
            // `trimmed` is already the authoritative composed chain Final (`fullChainFinal`), and
            // `earlyHandoffUtteranceIDs` preserves full ordered chain UID lineage. Remove ONLY the
            // superseded chain's fragments (preserving any unrelated earlier unacted fragments) and
            // never re-buffer the superseded early partial into `unactedVoiceBuffer`.
            var ids: [String] = []
            for uid in earlyHandoffUtteranceIDs ?? [] where !uid.isEmpty && !ids.contains(uid) {
                ids.append(uid)
            }
            if let uid = utteranceID, !uid.isEmpty, !ids.contains(uid) {
                ids.append(uid)
            }
            var supersededUIDs = Set(ids)
            if let prevUID = previousRawVoiceUtteranceID, !prevUID.isEmpty {
                supersededUIDs.insert(prevUID)
            }
            removeDeferredPreemptedVoiceFragments(matchingUtteranceIDs: supersededUIDs)
            pruneUnactedVoiceBuffer(now: now)
            hasDeferredPreemptedVoiceFragments = !unactedVoiceBuffer.isEmpty
            activeTurnScopedUnactedUtteranceIDs = supersededUIDs
            effectivePrompt = trimmed
            turnUtteranceIDs = ids
            activeTurnRawVoicePrompt = trimmed
            activeTurnRawVoiceUtteranceID = (utteranceID?.isEmpty == false) ? utteranceID : nil
        } else if source == "voice" {
            activeTurnScopedUnactedUtteranceIDs = nil
            if ActiveTurnBargeInGuard.isExplicitCancelOrStopUtterance(trimmed) {
                let discardedBuffered = unactedVoiceBuffer.clearAndCount()
                let totalDiscarded = discardedBuffered + (previousWasUnactedVoiceTurn ? 1 : 0)
                if totalDiscarded > 0 {
                    telemetry.logEvent("voice.unacted_discarded", fields: [
                        "reason": "explicit_cancel",
                        "discarded_count": totalDiscarded,
                    ])
                }
                if let uid = utteranceID, !uid.isEmpty {
                    turnUtteranceIDs = [uid]
                }
                effectivePrompt = trimmed
            } else {
                if previousWasUnactedVoiceTurn, let prevPrompt = previousRawVoicePrompt {
                    if let eviction = unactedVoiceBuffer.record(
                        fragment: prevPrompt,
                        at: previousTurnStartedAt ?? now,
                        now: now,
                        telemetryUtteranceID: previousRawVoiceUtteranceID
                    ) {
                        logUnactedFragmentEvicted(eviction)
                    }
                } else if !hadDeferredFragments {
                    unactedVoiceBuffer.clear()
                }
                pruneUnactedVoiceBuffer(now: now)
                let composed = unactedVoiceBuffer.composePrompt(latestVoice: trimmed, now: now)
                effectivePrompt = composed.prompt
                turnUtteranceIDs = recordVoiceComposition(
                    fragments: unactedVoiceBuffer, latestUID: utteranceID, wasDeferred: hadDeferredFragments
                )
            }
            activeTurnRawVoicePrompt = trimmed
            activeTurnRawVoiceUtteranceID = (utteranceID?.isEmpty == false) ? utteranceID : nil
        } else {
            unactedVoiceBuffer.clear()
            activeEarlyPlannerTurn = nil
            pendingEarlyPartialHeaderNotice = nil
            activeTurnScopedUnactedUtteranceIDs = nil
            activeTurnRawVoicePrompt = nil
            activeTurnRawVoiceUtteranceID = nil
            effectivePrompt = trimmed
        }
        if source != "voice" {
            pendingVoiceAdmissionContext = nil
        }
        if let earlyDecision {
            let priorSameChain = (activeEarlyPlannerTurn?.speechChainID == earlyDecision.speechChainID)
                ? activeEarlyPlannerTurn
                : nil
            var mergedUIDs = priorSameChain?.utteranceIDs ?? []
            for uid in turnUtteranceIDs where !uid.isEmpty && !mergedUIDs.contains(uid) {
                mergedUIDs.append(uid)
            }
            var mergedDeferred = priorSameChain?.committedDeferredEntries ?? []
            if speechChainTracker.activeChain?.chainID == earlyDecision.speechChainID {
                for entry in speechChainTracker.activeChain?.deferredEntries ?? [] where !mergedDeferred.contains(entry) {
                    mergedDeferred.append(entry)
                }
            }
            var prefixes = priorSameChain?.dispatchedPrefixes ?? []
            if !earlyDecision.evaluatedText.isEmpty, !prefixes.contains(earlyDecision.evaluatedText) {
                prefixes.append(earlyDecision.evaluatedText)
            }
            activeEarlyPlannerTurn = EarlyPlannerTurnState(
                speechChainID: earlyDecision.speechChainID,
                dispatchedPartialText: earlyDecision.evaluatedText,
                decisionElapsedMs: earlyDecision.elapsedMs,
                turnEpoch: epoch,
                evaluationSequence: earlyDecision.evaluationSequence,
                stageCount: max(earlyDecision.stageIndex, (priorSameChain?.stageCount ?? 0) + 1),
                utteranceIDs: mergedUIDs,
                committedDeferredEntries: mergedDeferred,
                dispatchedPrefixes: prefixes,
                cumulativeExecutedPrefix: priorSameChain?.cumulativeExecutedPrefix,
                completedActionStageCount: priorSameChain?.completedActionStageCount ?? 0,
                lastStageExecutedExternalActions: false,
                isRunning: true,
                completedAtMonotonic: nil,
                lastCloudCancelScore: priorSameChain?.lastCloudCancelScore,
                localCorrection: priorSameChain?.localCorrection ?? false
            )
            if let settledPrefix = earlyDecision.settledPrefix, !settledPrefix.isEmpty {
                pendingEarlyPartialHeaderNotice = Self.earlyRelayStageTier2Header(
                    earlierExecutedPrefix: settledPrefix,
                    stageIndex: earlyDecision.stageIndex
                )
            } else {
                pendingEarlyPartialHeaderNotice = Self.livePartialTier2Header
            }
        }
        activeTurnRound = 0
        activeTurnCallID = nil
        activeTurnStartedAt = now

        state.lastError = nil
        state.streamingAnswer = ""
        state.isStreamingAnswer = false
        state.streamingAnswerIsProse = false
        state.currentTurnHasFormalVisualAnswer = false
        state.requestNarrationInterrupt(source == "voice" ? .newVoiceTurn : .newTask)
        flushFaceTrackingCanonicalOffsets()
        clearDesktopInkTexts()
        if !isEarlyPlannerDispatch {
            awaitingVoiceUtteranceFinal = false
            voiceUtteranceActive = false
            transcriptBuffer = ""
            clearActiveTurnFollowUpSpeech()
        }
        continuationSpeechHoldTimedOutEarlyChainID = nil
        preActionSleepBaselineLock.withLock { $0 = PreActionSleepBaseline() }
        let hudTranscript = displayTranscriptOverride ?? earlyDecision?.evaluatedText ?? trimmed
        state.liveTranscript = hudTranscript
        state.transcriptFeedback.showAcknowledged(hudTranscript, source: source)
        state.blossomStatus.clearTaskTitle()
        state.phase = .thinking
        state.statusText = "正在观察屏幕…"
        executionPermit = ExecutionPermit()
        focusDriftedDuringVoiceHold = false
        if !isEarlyPlannerDispatch && !voiceHolds.isEmpty {
            if holdFocusBaseline == nil { holdFocusBaseline = captureFocusSnapshot() }
            executionPermit.hold()
        } else {
            holdFocusBaseline = nil
        }
        hasActiveTurn = true
        activeTurnAwaitingCompletion = true
        stepCount = 0
        completedModelTurns = 0
        checkedTransitions.removeAll()
        stopErrorSelfHealUsedInTurn = false
        turnCommandIndex = 0
        latestAssistantReply = ""
        replyState.reset()
        spotlightOpenedByCurrentTurn = nil
        revokedSpotlightRecoveryCandidate = nil
        resetTurnLatencyMilestones(origin: monotonicNowProvider())
        pendingPhysicalYieldFence = nil
        physicalMonitor.reset()
        physicalMonitor.reconcileInitialHardwareModifiers(at: monotonicNowProvider())
        syncPhysicalYieldDispatchState()

        let targetApp: AppIdentity
        if let onset = speechOnset {
            targetApp = AppIdentity(name: onset.onsetAppName, bundleID: onset.onsetBundleID, pid: onset.onsetAppPID)
        } else {
            targetApp = currentFrontmostIdentity()
        }
        turnDefaultTargetApp = targetApp
        establishExpectedKeyboardTarget(intent: .turnContext)
        activeTurnUserPrompt = effectivePrompt
        // Include coalesced clauses without carrying their old unexecuted-voice framing.
        let request = (isEarlyPlannerDispatch || supersedingEarlyTurn)
            ? trimmed
            : (unactedVoiceBuffer.entries.map(\.text) + [trimmed]).joined(separator: " | ")
        activeTurnVisualProgress = VisualProgress(request: request)
        activeTurnFrontmostApps = targetApp.name.isEmpty ? [] : [targetApp.name]
        activeTurnExecutedMemoryCommands.removeAll()
        activeTurnAppliedLongTermMemoryPatch = false
        activeTurnAppliedAnyVFSPatch = false

        telemetry.newTurn(
            source: source,
            prompt: effectivePrompt,
            frontmostApp: targetApp.name,
            generation: epochCoordinator.currentEpoch,
            utteranceIDs: turnUtteranceIDs
        )
        telemetry.logUserInput(
            source: source,
            text: trimmed,
            isFinal: !isEarlyPlannerDispatch,
            inputStage: isEarlyPlannerDispatch ? "early_partial" : "final"
        )
        emitTurnTTFAcknowledgeIfNeeded(source: source)

        activeTurnTaskID &+= 1
        let taskID = activeTurnTaskID
        currentTurnInputSource = source
        let responseGeneration = realtime.reserveResponseGeneration()
        activeResponseGeneration = responseGeneration
        let prewarmed = invalidatedPrewarmedFrame
            ? nil
            : (speechOnset?.prewarmedFrame ?? (source == "voice" ? prewarmedFrame : nil))
        let prewarmedStreamSequence: UInt64? = invalidatedPrewarmedFrame
            ? nil
            : (speechOnset?.prewarmedFrame != nil
                ? speechOnset?.prewarmedFrameStreamSequence
                : (source == "voice" ? prewarmedFrameStreamSequence : nil))
        let warmedCandidate: WarmedSpeechStartFrame? = (source == "voice" && !invalidatedPrewarmedFrame)
            ? warmedSpeechStartFrame
            : nil
        // Consume-once: clear speechOnsetSnapshot, prewarmedFrame & warmedSpeechStartFrame immediately upon turn consumption (Issue #73).
        invalidatePrewarmedFrames()
        activeTurnTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runUserTurn(
                promptText: effectivePrompt,
                source: source,
                epoch: epoch,
                taskID: taskID,
                responseGeneration: responseGeneration,
                prewarmedFrame: prewarmed,
                prewarmedFrameStreamSequence: prewarmedStreamSequence,
                warmedSpeechStartFrame: warmedCandidate
            )
        }
    }

    public func setTelemetry(_ logger: TelemetryLogger) {
        self.telemetry = logger
        self.telemetryStorageLock.withLock { self._telemetryStorage = logger }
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
        faceAnchorTracker.stop()
        state.faceTrackingOffsets = [:]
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
        cancelAllEphemeralInkTextDismissTimers()
        invalidatePrewarmedFrames()
        lastExternalActionAt = 0
        effectLedger = EffectLedger()
        pendingPartialBrakes.removeAll()
        hasAnonymousPartialBrake = false
        holdFocusBaseline = nil
        focusDriftedDuringVoiceHold = false
        yieldingResponseGeneration = nil
        lastInterruptedActionSummary = nil
        pendingVisualSummary = nil
        activeTurnDeliveredVisualSummary = nil
        currentTurnInputSource = nil
        clearDeferredPreemptedVoiceState(clearBuffer: true)
        activeTurnRawVoicePrompt = nil
        activeTurnStartedAt = nil
        activeTurnScopedUnactedUtteranceIDs = nil
        cancelSpeechStoppedWatchdog()
        awaitingVoiceUtteranceFinal = false
        voiceUtteranceActive = false
        clearActiveTurnFollowUpSpeech()
        preActionSleepBaselineLock.withLock { $0 = PreActionSleepBaseline() }
        resetCancelledUtteranceTracking()
        activePromotedSpeculativeID = nil
        discardPendingSpeculative(reason: nil)
        resetSpeculativeMismatchBackoff()
        cancelSpeculativePromotionInFlight()
        lastSpeechStoppedAt = nil
        transcriptBuffer = ""
        pendingMemoryUpdateNotices.removeAll()
        pendingVoiceAdmissionContext = nil
        isPushToTalkActive = false
        clearSpeechStartPTTBindings()
        recentAmbientBuffer.clear()
        speakerProfileStore.resetSessionClusters()
        speakerAudioTap.reset()
        cancelCloudDecisionEvaluation()
        cancelSteerCoalesceTimerAndBuffer()
        speechChainTracker.reset()
        resetEarlyPlanner()
        await cloudDecisionSidecar.reset()
        activePartialClauseTimeline = nil
        pendingUserClearedAnnotationsNotice = nil
        activeTurnUserPrompt = ""
        activeTurnFrontmostApps.removeAll()
        activeTurnExecutedMemoryCommands.removeAll()
        activeTurnAppliedLongTermMemoryPatch = false
        activeTurnAppliedAnyVFSPatch = false
        replyState.awaitingSpotlightVerification = false
        replyState.preHotkeySpotlightSnapshot = nil
        replyState.activeKeyboardTransaction = nil
        replyState.spotlightHotReuseState = nil
        spotlightOpenedByCurrentTurn = nil
        revokedSpotlightRecoveryCandidate = nil
        expectedKeyboardTarget = nil
        cancelMemoryConsolidation(clearBufferedTrajectories: true)
        lastCapturedGeometry = nil
        lastFullScreenGeometry = nil
        await realtime.resetConversation(rotateCacheKey: false)
        await realtime.disconnect()
    }

    public func shutdown() {
        screenLockCancellables.removeAll()
        invalidatePendingReviewForLifecycle(reason: "session_shutdown")
        faceAnchorTracker.stop()
        state.faceTrackingOffsets = [:]
        discardPendingSpeculative(reason: nil)
        cancelSpeculativePromotionInFlight()
        cancelCloudDecisionEvaluation()
        cancelSteerCoalesceTimerAndBuffer()
        speechChainTracker.reset()
        resetEarlyPlanner()
        pendingVoiceAdmissionContext = nil
        isPushToTalkActive = false
        clearSpeechStartPTTBindings()
        recentAmbientBuffer.clear()
        speakerAudioTap.reset()
        stopAll(triggerConsolidation: false, playCue: false)
        physicalMonitor.setObservationActive(false)
        pcmForwardingContinuation?.finish()
        pcmForwardingContinuation = nil
        pcmForwardingTask?.cancel()
        pcmForwardingTask = nil
        cancelMemoryConsolidation(clearBufferedTrajectories: false)
        let transport = realtime
        Task { await transport.disconnect() }
    }

    // MARK: - Testing Hooks

    public func wireRealtimeEventsForTesting() async {
        await wireRealtimeEvents()
    }

    public func dispatchEventForTesting(_ event: RealtimeEvent) {
        handleRealtimeEvent(event, responseGeneration: nil, telemetryUtteranceID: nil)
    }

    internal func dispatchEventForTesting(
        _ event: RealtimeEvent,
        responseGeneration: UInt64? = nil,
        telemetryUtteranceID: String? = nil
    ) {
        handleRealtimeEvent(
            event,
            responseGeneration: responseGeneration,
            telemetryUtteranceID: telemetryUtteranceID
        )
    }

    /// Synchronously executes a single canonical `SkydiveAppEvent.Command` (convenience for tests & diagnostics).
    @discardableResult
    public func executeCommandForTesting(_ command: SkydiveAppEvent.Command) async throws -> DesktopInput.CompletedCommand {
        let previous = isExecutingStandaloneCommandForTesting
        isExecutingStandaloneCommandForTesting = true
        defer { isExecutingStandaloneCommandForTesting = previous }
        return try await commandExecutor.execute(command)
    }

    @discardableResult
    internal func executeSingleCommandForTesting(_ command: SkydiveAppEvent.Command) async throws -> DesktopInput.CompletedCommand {
        let previous = isExecutingStandaloneCommandForTesting
        isExecutingStandaloneCommandForTesting = true
        defer { isExecutingStandaloneCommandForTesting = previous }
        return try await executeSingleCommand(command)
    }

    // MARK: - Turn Execution Pipeline

    internal func clearWarmedSpeechStartFrame() {
        warmedSpeechStartFrame = nil
        inFlightVisualWarmupFrame = nil
        visualKVWarmupTask?.cancel()
        visualKVWarmupTask = nil
    }

    private func invalidatePrewarmedFrames(preserveVisualWarmup: Bool = false) {
        prewarmedFrame = nil
        prewarmedFrameStreamSequence = nil
        speechOnsetTask?.cancel()
        speechOnsetTask = nil
        speechOnsetSnapshot = nil
        if !preserveVisualWarmup {
            clearWarmedSpeechStartFrame()
        }
    }

    private func recordExternalOSActionExecuted() {
        lastExternalActionAt = max(lastExternalActionAt, CFAbsoluteTimeGetCurrent())
        invalidatePrewarmedFrames()
    }

    private func cancelActiveInkIfNeeded() -> Bool {
        guard inkLayer.cancelActiveTools() else { return false }
        syncInkLayerToAppState()
        return true
    }

    private var drawingPausedHint: String {
        inkLayer.hasCommittedStrokes
            ? "Drawing paused. Ink is preserved. Restart tools with absolute coordinates."
            : "Drawing paused. No ink was retained. Restart tools with absolute coordinates."
    }

    private func deliverVisualSummary(_ summary: String?) {
        guard let summary, pendingVisualSummary == summary else { return }
        activeTurnDeliveredVisualSummary = summary
        pendingVisualSummary = nil
    }

    /// Close gestures before the next generation dispatches, without invalidating the app snapshot.
    private func finishVisualActions(interrupted: Bool) {
        let paused = cancelActiveInkIfNeeded() || activeTurnVisualProgress.paused
        if !interrupted {
            pendingVisualSummary = nil
        } else if activeTurnVisualProgress.count > 0 {
            // Replace old progress rather than concatenating a chain of interrupted turns.
            pendingVisualSummary = activeTurnVisualProgress.summary + (paused ? " " + drawingPausedHint : "")
        } else if paused {
            pendingVisualSummary = drawingPausedHint
        } else if pendingVisualSummary == nil {
            // A superseded request and its header will be rolled out of the conversation.
            pendingVisualSummary = activeTurnDeliveredVisualSummary
        }
        activeTurnDeliveredVisualSummary = nil
        activeTurnVisualProgress = VisualProgress()
    }

    @discardableResult
    private func handleInterruptedExternalActionsIfNeeded() -> Bool {
        guard effectLedger.hasExternalSideEffect else {
            return false
        }
        invalidatePrewarmedFrames()
        if let summary = effectLedger.interruptedExternalSummary {
            lastInterruptedActionSummary = summary
        }
        effectLedger.executingExternalAction = false
        return true
    }

    private func consumeInterruptedActionSummary() -> String? {
        let summary = lastInterruptedActionSummary
        lastInterruptedActionSummary = nil
        return summary
    }

    private func peekInterruptedActionSummary() -> String? {
        lastInterruptedActionSummary
    }

    private func consumePeekedInterruptedActionSummary(matching expected: String?) {
        guard let expected, lastInterruptedActionSummary == expected else { return }
        lastInterruptedActionSummary = nil
    }

    @discardableResult
    private func interruptActiveTurnSilently(skipTrajectoryRecord: Bool = false) -> Bool {
        executionPermit.revoke()
        let wasActive = hasActiveTurn
        let interruptedGeneration = epochCoordinator.currentEpoch
        if wasActive {
            if skipTrajectoryRecord {
                activeTurnUserPrompt = ""
                activeTurnFrontmostApps.removeAll()
                activeTurnExecutedMemoryCommands.removeAll()
                activeTurnAppliedLongTermMemoryPatch = false
                activeTurnAppliedAnyVFSPatch = false
            } else {
                recordActiveTurnTrajectoryIfNonEmpty(interrupted: true)
            }
        }
        let invalidatedPrewarmedFrame = handleInterruptedExternalActionsIfNeeded()
        resetSteering(discardSpeech: hasActiveTurn && !skipTrajectoryRecord)
        activeTurnTask?.cancel()
        activeTurnTask = nil
        commandRunnerTask?.cancel()
        commandRunnerTask = nil
        finalizeResponseTask?.cancel()
        finalizeResponseTask = nil
        pendingCommands.removeAll()
        replyState.activeStreamingInkText = nil
        replyState.dismissedStreamingText1 = false
        replyState.streamedPartialProse = nil
        cancelAllStreamingInkTexts()
        finishVisualActions(interrupted: true)
        _ = commandExecutor.releaseAllHeldInputs()
        softReviewClosedGeneration = nil
        lastReviewExecutionBlock = nil
        invalidatePendingReviewForLifecycle(reason: "turn_swapped")
        dismissAgentCursor(physicalTakeover: physicalMonitor.isInterrupted())
        pendingPhysicalYieldFence = nil
        if let oldPromotedID = activePromotedSpeculativeID {
            activePromotedSpeculativeID = nil
            schedulePromotedSpeculativeCancellation(id: oldPromotedID)
        }
        responseInFlight = false
        hasActiveTurn = false
        if wasActive {
            telemetry.finishTurn(status: "interrupted", interrupted: true, generation: interruptedGeneration)
        }
        return invalidatedPrewarmedFrame
    }

    // MARK: - Dual-Semantics Action Review Gate & Enterprise Guardrail

    /// Explicitly approves a live review bound to `reviewID`.
    /// Enforces atomic at-most-once claim, target snapshot re-verification (`bundleID`/`windowID`),
    /// `turnEpoch` match, and explicit approval source for `.hardApproval`.
    @discardableResult
    public func approvePendingReview(reviewID: UUID, source: String) -> Bool {
        guard !executionPermit.isRevoked, !physicalMonitor.isInterrupted() else {
            invalidatePendingReviewForLifecycle(reason: "interrupted_or_revoked")
            return false
        }
        guard let current = appSession.currentPendingReview, current.id == reviewID else {
            return false
        }
        let liveFront = currentFrontmostIdentity()
        let liveWinID = currentFrontmostWindowID(forPID: liveFront.pid)
        let claim = appSession.claimApprovedReview(
            expectedReviewID: reviewID,
            source: source,
            expectedTurnEpoch: turnEpoch,
            currentTargetBundleID: liveFront.bundleID,
            currentTargetWindowID: liveWinID,
            verifyTargetSnapshot: current.mode == .hardApproval,
            nowMonotonic: monotonicNowProvider()
        )
        switch claim {
        case .approved(let approvedReview):
            clearPendingReviewGate(
                expectedReviewID: reviewID,
                resumeWith: .approved(review: approvedReview, source: source)
            )
            state.statusText = (approvedReview.mode == .hardApproval) ? "已确认，执行中…" : "继续执行…"
            telemetry.logEvent("action_review.approved", fields: [
                "review_id": reviewID.uuidString,
                "mode": approvedReview.mode.rawValue,
                "source": source,
            ])
            return true

        case .rejected(let reason):
            if reason == "target_changed" || reason == "turn_changed" {
                clearPendingReviewGate(
                    expectedReviewID: reviewID,
                    resumeWith: .invalidated(reviewID: reviewID, reason: reason)
                )
                state.statusText = "目标已变化，审批已失效"
            } else if reason == "expired" {
                clearPendingReviewGate(
                    expectedReviewID: reviewID,
                    resumeWith: .expired(reviewID: reviewID)
                )
                state.statusText = "确认已超时，操作未执行"
            }
            telemetry.logEvent("action_review.approval_rejected", fields: [
                "review_id": reviewID.uuidString,
                "reason": reason,
                "source": source,
            ])
            return false
        }
    }

    /// Explicitly cancels a live review bound to `reviewID`.
    @discardableResult
    public func cancelPendingReview(reviewID: UUID, source: String) -> Bool {
        guard appSession.currentPendingReview?.id == reviewID else { return false }
        _ = appSession.cancelPendingReview(
            expectedReviewID: reviewID,
            source: source,
            nowMonotonic: monotonicNowProvider()
        )
        clearPendingReviewGate(
            expectedReviewID: reviewID,
            resumeWith: .cancelled(reviewID: reviewID, source: source)
        )
        state.statusText = "已取消确认"
        telemetry.logEvent("action_review.cancelled", fields: [
            "review_id": reviewID.uuidString,
            "source": source,
        ])
        return true
    }

    /// Handles model-issued `confirm.cancel` commands. Strictly cancels only — never approves or bypasses.
    private func cancelActiveReviewFromModelCommand() -> String {
        let existingID = appSession.currentPendingReview?.id
        let msg = appSession.cancelActiveReview(source: "command", nowMonotonic: monotonicNowProvider())
        if let id = existingID {
            clearPendingReviewGate(
                expectedReviewID: id,
                resumeWith: .cancelled(reviewID: id, source: "command")
            )
            telemetry.logEvent("action_review.cancelled", fields: [
                "review_id": id.uuidString,
                "source": "command",
            ])
        } else {
            clearPendingReviewGate()
        }
        state.statusText = "已取消确认"
        return msg
    }

    /// Invalidates any active review cleanly across turn/focus/disconnect/steering/shutdown boundaries.
    private func invalidatePendingReviewForLifecycle(reason: String) {
        let existingID = appSession.currentPendingReview?.id
        let didInvalidate = appSession.invalidatePendingReview(
            reason: reason,
            nowMonotonic: monotonicNowProvider()
        )
        if let id = existingID {
            clearPendingReviewGate(
                expectedReviewID: id,
                resumeWith: .invalidated(reviewID: id, reason: reason)
            )
        } else if confirmHUDController.isVisible || executionPermit.hasBlocker(.pendingApproval) {
            clearPendingReviewGate()
        }
        if didInvalidate {
            telemetry.logEvent("action_review.invalidated", fields: [
                "reason": reason,
                "review_id": existingID?.uuidString ?? "",
            ])
        }
    }

    private func activatePendingReviewGate(
        _ review: SkydiveAppSession.PendingConfirmReview,
        epoch: UInt64
    ) {
        activeReviewDeadlineTask?.cancel()
        activeReviewDeadlineTask = nil
        activeReviewDriftMonitorTask?.cancel()
        activeReviewDriftMonitorTask = nil
        activeReviewAXEnrichmentTask?.cancel()
        activeReviewAXEnrichmentTask = nil
        if let obs = activeReviewWorkspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            activeReviewWorkspaceObserver = nil
        }

        executionPermit.addBlocker(.pendingApproval)

        state.reviewKeyInterceptor.setActiveReview(
            id: review.id,
            mode: review.mode,
            onAction: { [weak self] action in
                Task { @MainActor [weak self] in
                    self?.handleReviewKeyAction(action)
                }
            }
        )

        confirmHUDController.present(
            review: review,
            nowMonotonic: monotonicNowProvider(),
            onApprove: { [weak self] reviewID, source in
                _ = self?.approvePendingReview(reviewID: reviewID, source: source)
            },
            onCancel: { [weak self] reviewID, source in
                _ = self?.cancelPendingReview(reviewID: reviewID, source: source)
            }
        )

        let reviewID = review.id
        let durationNs = UInt64(max(1.0, review.durationMs) * 1_000_000.0)
        activeReviewDeadlineTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: durationNs)
            guard !Task.isCancelled, let self else { return }
            guard self.appSession.currentPendingReview?.id == reviewID else { return }
            let now = max(self.monotonicNowProvider(), review.deadlineMonotonic)
            guard let updated = self.appSession.evaluatePendingReview(nowMonotonic: now) else { return }
            switch updated.phase {
            case .expired:
                self.clearPendingReviewGate(
                    expectedReviewID: reviewID,
                    resumeWith: .expired(reviewID: reviewID)
                )
                self.state.statusText = "确认已超时，操作未执行"
                self.telemetry.logEvent("action_review.expired", fields: [
                    "review_id": reviewID.uuidString,
                    "mode": updated.mode.rawValue,
                ])
            case .elapsed:
                // Soft Review elapsed: clear pacing pause cleanly and prompt fresh screenshot re-evaluation
                // — NEVER auto-clicks!
                _ = try? self.appSession.ensureNoPendingReview(nowMonotonic: now)
                self.clearPendingReviewGate(
                    expectedReviewID: reviewID,
                    resumeWith: .elapsed(review: updated)
                )
                self.state.statusText = "审阅窗口结束，重新检查屏幕…"
                self.telemetry.logEvent("action_review.elapsed", fields: [
                    "review_id": reviewID.uuidString,
                    "mode": updated.mode.rawValue,
                ])
            case .awaitingUser:
                break
            }
        }

        if review.mode == .hardApproval {
            activeReviewWorkspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.checkActiveHardApprovalTargetDrift()
                }
            }

            let pollNs = max(10_000_000, reviewTargetDriftPollIntervalNs)
            activeReviewDriftMonitorTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: pollNs)
                    guard !Task.isCancelled, let self else { break }
                    guard self.appSession.currentPendingReview?.id == reviewID else { break }
                    if self.turnEpoch != epoch {
                        self.invalidatePendingReviewForLifecycle(reason: "turn_changed")
                        break
                    }
                    self.checkActiveHardApprovalTargetDrift()
                    if self.appSession.currentPendingReview?.id != reviewID { break }
                }
            }
        }

        if review.axLabelBestEffort == nil {
            let policy = actionSafetyPolicy
            let targetPoint = review.screenPoint
            let targetPID = currentFrontmostIdentity().pid
            activeReviewAXEnrichmentTask = Task { @MainActor [weak self] in
                guard let label = await policy.fetchBestEffortAXLabel(at: targetPoint, pid: targetPID),
                      !Task.isCancelled,
                      let self else { return }
                guard self.appSession.updateAXLabelBestEffort(label, for: reviewID) else { return }
                self.confirmHUDController.updateAXLabel(label, for: reviewID)
            }
        }
    }

    private func clearPendingReviewGate(
        expectedReviewID: UUID? = nil,
        resumeWith outcome: PendingReviewWaitOutcome? = nil
    ) {
        let shouldDismissUI: Bool = {
            guard let expectedReviewID else { return true }
            if let shown = confirmHUDController.activeReviewForTesting {
                return shown.id == expectedReviewID
            }
            return appSession.currentPendingReview == nil || appSession.currentPendingReview?.id == expectedReviewID
        }()

        if shouldDismissUI {
            activeReviewDeadlineTask?.cancel()
            activeReviewDeadlineTask = nil
            activeReviewDriftMonitorTask?.cancel()
            activeReviewDriftMonitorTask = nil
            activeReviewAXEnrichmentTask?.cancel()
            activeReviewAXEnrichmentTask = nil
            if let obs = activeReviewWorkspaceObserver {
                NSWorkspace.shared.notificationCenter.removeObserver(obs)
                activeReviewWorkspaceObserver = nil
            }
            state.reviewKeyInterceptor.clear()
            confirmHUDController.dismiss()
            executionPermit.removeBlocker(.pendingApproval)
        }

        if let waiter = activeReviewWaiter {
            if expectedReviewID == nil || waiter.reviewID == expectedReviewID {
                activeReviewWaiter = nil
                waiter.continuation.resume(
                    returning: outcome ?? .invalidated(reviewID: waiter.reviewID, reason: "cleared")
                )
            }
        }
    }

    private func handleReviewKeyAction(_ action: ConfirmReviewKeyAction) {
        switch action {
        case .passThrough, .swallowOnly:
            break
        case .cancel(let reviewID, _):
            _ = cancelPendingReview(reviewID: reviewID, source: "hotkey_escape")
        case .approve(let reviewID, _, let source):
            _ = approvePendingReview(reviewID: reviewID, source: source)
        }
    }

    internal func checkActiveHardApprovalTargetDrift() {
        guard let review = appSession.currentPendingReview,
              review.mode == .hardApproval,
              review.phase == .awaitingUser else {
            return
        }
        let liveFront = currentFrontmostIdentity()
        let liveWinID = currentFrontmostWindowID(forPID: liveFront.pid)
        let targetMatches = review.matchesTarget(
            bundleID: liveFront.bundleID,
            windowID: liveWinID,
            requireWindowID: true
        )
        let turnMatches = (review.turnEpoch == 0 || review.turnEpoch == turnEpoch)
        if !targetMatches {
            invalidatePendingReviewForLifecycle(reason: "target_changed")
        } else if !turnMatches {
            invalidatePendingReviewForLifecycle(reason: "turn_changed")
        } else if executionPermit.isRevoked || physicalMonitor.isInterrupted() {
            invalidatePendingReviewForLifecycle(reason: "interrupted_or_revoked")
        }
    }

    private func waitForReviewResolution(
        review: SkydiveAppSession.PendingConfirmReview,
        epoch: UInt64
    ) async -> PendingReviewWaitOutcome {
        if let immediate = immediateWaitOutcomeIfResolved(review: review, epoch: epoch) {
            return immediate
        }
        let reviewID = review.id
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let immediate = immediateWaitOutcomeIfResolved(review: review, epoch: epoch) {
                    continuation.resume(returning: immediate)
                    return
                }
                if let prior = activeReviewWaiter {
                    activeReviewWaiter = nil
                    prior.continuation.resume(
                        returning: .invalidated(reviewID: prior.reviewID, reason: "superseded")
                    )
                }
                activeReviewWaiter = (reviewID: reviewID, continuation: continuation)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let waiter = self.activeReviewWaiter, waiter.reviewID == reviewID {
                    self.activeReviewWaiter = nil
                    waiter.continuation.resume(
                        returning: .invalidated(reviewID: reviewID, reason: "task_cancelled")
                    )
                }
            }
        }
    }

    private func immediateWaitOutcomeIfResolved(
        review: SkydiveAppSession.PendingConfirmReview,
        epoch: UInt64
    ) -> PendingReviewWaitOutcome? {
        let reviewID = review.id
        if Task.isCancelled || epoch != turnEpoch {
            return .invalidated(reviewID: reviewID, reason: "turn_changed")
        }
        if let current = appSession.currentPendingReview, current.id == reviewID {
            switch current.phase {
            case .awaitingUser:
                return nil
            case .expired:
                return .expired(reviewID: reviewID)
            case .elapsed:
                return .elapsed(review: current)
            }
        }
        if let outcome = appSession.latestReviewOutcome, outcome.reviewID == reviewID {
            switch outcome.resolution {
            case .approved(let source):
                if source == "soft_pacing_elapsed" {
                    return .elapsed(review: review)
                }
                return .approved(review: review, source: source)
            case .cancelled(let source):
                return .cancelled(reviewID: reviewID, source: source)
            case .expired:
                return .expired(reviewID: reviewID)
            case .invalidated(let reason):
                return .invalidated(reviewID: reviewID, reason: reason)
            }
        }
        return .invalidated(reviewID: reviewID, reason: "review_absent")
    }

    private func resolveAnchorPointForReview(
        command: SkydiveAppEvent.Command,
        screenPoint: CGPoint?
    ) -> CGPoint {
        if let screenPoint {
            return screenPoint
        }
        if let pt = command.point {
            let space = lastCapturedGeometry.map(DisplayCoordinateSpace.init(geometry:)) ?? commandExecutor.coordinateSpace
            return CoordinateResolver.resolve(
                pt.toCoordinateSpec(),
                in: space,
                currentCursor: lastPointerScreenPoint
            )
        }
        let cursor = lastPointerScreenPoint ?? currentLiveCursorPoint()
        if cursor != .zero {
            return cursor
        }
        if let geom = lastCapturedGeometry {
            return CGPoint(
                x: geom.originX + geom.screenWidth * 0.5,
                y: geom.originY + geom.screenHeight * 0.5
            )
        }
        let bounds = CGDisplayBounds(CGMainDisplayID())
        return CGPoint(x: bounds.midX, y: bounds.midY)
    }

    /// Evaluates opt-in Enterprise Guardrail for `cmd`. When OFF, returns `.allow` immediately.
    /// When ON and a high-confidence irreversible action matches, upgrades to a local `.hardApproval`
    /// `PendingActionReview` bound to `(turnEpoch, targetBundleID, targetWindowID, cmd)` and waits
    /// fail-closed for explicit approval (re-verifying target & permit atomically before dispatch).
    private func enforceEnterpriseGuardrailIfNeeded(
        for cmd: SkydiveAppEvent.Command,
        epoch: UInt64,
        activeModFlags: CGEventFlags
    ) async -> EnterpriseGuardrailOutcome {
        guard actionSafetyPolicy.isEnterpriseGuardrailEnabled else { return .allow }

        let resolvedClickPoint: CGPoint? = {
            guard cmd.kind == .click else { return nil }
            if let pt = cmd.point {
                let space = lastCapturedGeometry.map(DisplayCoordinateSpace.init(geometry:)) ?? commandExecutor.coordinateSpace
                return CoordinateResolver.resolve(
                    pt.toCoordinateSpec(),
                    in: space,
                    currentCursor: lastPointerScreenPoint
                )
            }
            return lastPointerScreenPoint ?? currentLiveCursorPoint()
        }()

        let frontBefore = currentFrontmostIdentity()
        let windowIDBefore = currentFrontmostWindowID(forPID: frontBefore.pid)
        let spotlightActive = isSpotlightVisibleForRecheck()

        let clickTargetPID = resolvedClickPoint.flatMap { ActionSafetyPolicy.topmostWindowOwnerPID(at: $0) }
        let evalContext = ActionSafetyEvaluationContext(
            command: cmd,
            activeModifierFlags: activeModFlags,
            frontmostBundleID: frontBefore.bundleID,
            frontmostAppName: frontBefore.name,
            frontmostPID: clickTargetPID ?? frontBefore.pid,
            screenPoint: resolvedClickPoint,
            isSpotlightActive: spotlightActive
        )

        let decision = await actionSafetyPolicy.evaluate(context: evalContext)
        guard !Task.isCancelled, epoch == turnEpoch, !yieldingToSteering, !executionPermit.isRevoked else {
            return .blocked("Turn changed before guardrail evaluation completed.")
        }

        guard case .requireHardApproval(let requirement) = decision else {
            return .allow
        }

        // Strict fail-closed binding: never treat `nil` / `0` windowID or empty bundleID as a wildcard pass.
        guard !frontBefore.bundleID.isEmpty, let verifiedWindowID = windowIDBefore, verifiedWindowID != 0 else {
            telemetry.logEvent("action_review.target_unverified_blocked", fields: [
                "rule_id": requirement.ruleID,
                "bundle_id": frontBefore.bundleID,
            ])
            return .blocked("Hard approval blocked fail-closed: target window could not be verified.")
        }

        let anchorPoint = resolveAnchorPointForReview(command: cmd, screenPoint: resolvedClickPoint)
        let review: SkydiveAppSession.PendingConfirmReview
        do {
            review = try appSession.startConfirmReview(
                durationMs: hardApprovalDurationMs,
                screenPoint: anchorPoint,
                mode: .hardApproval,
                turnEpoch: epoch,
                responseGeneration: activeResponseGeneration,
                ruleID: requirement.ruleID,
                actionSummary: requirement.actionSummary,
                targetBundleID: frontBefore.bundleID,
                targetWindowID: verifiedWindowID,
                axLabelBestEffort: requirement.axLabelBestEffort,
                expectedAXRole: requirement.expectedAXRole,
                boundCommand: cmd,
                isPaymentOrHighTrustBoundary: requirement.isPaymentOrHighTrustBoundary,
                nowMonotonic: monotonicNowProvider()
            )
        } catch {
            return .blocked(error.localizedDescription)
        }

        activatePendingReviewGate(review, epoch: epoch)
        state.statusText = "等待确认：\(requirement.actionSummary)"
        telemetry.logEvent("action_review.hard_approval_requested", fields: [
            "review_id": review.id.uuidString,
            "rule_id": requirement.ruleID,
            "action": requirement.actionSummary,
            "bundle_id": frontBefore.bundleID,
            "window_id": Int(verifiedWindowID),
        ])

        let outcome = await waitForReviewResolution(review: review, epoch: epoch)
        switch outcome {
        case .approved(let approvedReview, let source):
            // Verify epoch, permit, and strict command/target binding BEFORE returning for final pre-dispatch verification.
            guard !Task.isCancelled,
                  epoch == turnEpoch,
                  !yieldingToSteering,
                  !executionPermit.isRevoked,
                  !physicalMonitor.isInterrupted(),
                  approvedReview.boundCommand == cmd else {
                return .approvedButBlocked(
                    reviewID: review.id,
                    source: source,
                    ruleID: requirement.ruleID,
                    reason: "turn_or_permit_changed",
                    message: "Hard approval approved but execution blocked (turn or permit changed)."
                )
            }
            let liveFront = currentFrontmostIdentity()
            let liveWinID = currentFrontmostWindowID(forPID: liveFront.pid)
            guard approvedReview.matchesTarget(
                bundleID: liveFront.bundleID,
                windowID: liveWinID,
                requireWindowID: true
            ) else {
                let reason = (liveWinID == nil || liveWinID == 0) ? "window_unverified" : "target_changed"
                return .approvedButBlocked(
                    reviewID: review.id,
                    source: source,
                    ruleID: requirement.ruleID,
                    reason: reason,
                    message: "Hard approval approved but execution blocked (\(reason))."
                )
            }
            return .approvedPendingFinalVerify(ApprovedGuardrailDispatchContext(
                review: approvedReview,
                source: source,
                ruleID: requirement.ruleID,
                clickPoint: resolvedClickPoint
            ))

        case .expired:
            return .blocked("Hard approval expired without explicit user confirmation (action NOT executed).")

        case .cancelled(_, let source):
            return .blocked("Hard approval cancelled (\(source); action NOT executed).")

        case .invalidated(_, let reason):
            return .blocked("Hard approval invalidated (\(reason); action NOT executed).")

        case .elapsed:
            // Defensive fail-closed guard: `.hardApproval` can NEVER proceed via elapsed timeout.
            return .blocked("Hard approval rejected without explicit user confirmation.")
        }
    }

    /// Final atomic pre-dispatch verification run right after `mayDispatch()` and immediately before
    /// `executeSingleCommand`: re-verifies bundleID + windowID + (for AX-triggered clicks) AX button
    /// role & title. Returns `nil` when verified, or a block reason string when execution must be blocked.
    private func verifyApprovedGuardrailTargetBeforeDispatch(
        _ ctx: ApprovedGuardrailDispatchContext,
        epoch: UInt64
    ) async -> String? {
        guard !Task.isCancelled,
              epoch == turnEpoch,
              !yieldingToSteering,
              !executionPermit.isRevoked,
              !physicalMonitor.isInterrupted() else {
            return "turn_or_permit_changed"
        }
        let liveFront = currentFrontmostIdentity()
        let liveWinID = currentFrontmostWindowID(forPID: liveFront.pid)
        guard ctx.review.matchesTarget(
            bundleID: liveFront.bundleID,
            windowID: liveWinID,
            requireWindowID: true
        ) else {
            return (liveWinID == nil || liveWinID == 0) ? "window_unverified" : "target_changed"
        }

        if ctx.ruleID == "ax_high_risk_button", let clickPoint = ctx.clickPoint {
            let clickOwnerPID = ActionSafetyPolicy.topmostWindowOwnerPID(at: clickPoint) ?? liveFront.pid
            let liveHit = await actionSafetyPolicy.probeAXHitWithBudget(at: clickPoint, pid: clickOwnerPID)
            guard !Task.isCancelled,
                  epoch == turnEpoch,
                  !yieldingToSteering,
                  !executionPermit.isRevoked,
                  !physicalMonitor.isInterrupted() else {
                return "turn_or_permit_changed"
            }
            let postProbeFront = currentFrontmostIdentity()
            let postProbeWinID = currentFrontmostWindowID(forPID: postProbeFront.pid)
            guard ctx.review.matchesTarget(
                bundleID: postProbeFront.bundleID,
                windowID: postProbeWinID,
                requireWindowID: true
            ) else {
                return (postProbeWinID == nil || postProbeWinID == 0) ? "window_unverified" : "target_changed"
            }
            guard ActionSafetyPolicy.axHitMatchesApprovedTarget(
                liveHit,
                expectedRole: ctx.review.expectedAXRole,
                expectedLabel: ctx.review.axLabelBestEffort
            ) else {
                return "target_changed"
            }
        }
        return nil
    }

    private func recordApprovedButBlockedExecution(
        reviewID: UUID,
        source: String,
        ruleID: String,
        reason: String,
        epoch: UInt64
    ) {
        lastReviewExecutionBlock = ReviewExecutionBlockNotice(
            reviewID: reviewID,
            turnEpoch: epoch,
            responseGeneration: activeResponseGeneration,
            reason: reason
        )
        telemetry.logEvent("action_review.approved_but_blocked", fields: [
            "review_id": reviewID.uuidString,
            "source": source,
            "rule_id": ruleID,
            "reason": reason,
        ])
    }

    private func recordSpeechStartReviewBinding(uid: String?, reviewID: UUID?) {
        if let uid, !uid.isEmpty {
            reviewIDAtSpeechStartByUID[uid] = reviewID
            reviewIDAtSpeechStartOrder.removeAll { $0 == uid }
            reviewIDAtSpeechStartOrder.append(uid)
            while reviewIDAtSpeechStartOrder.count > 16 {
                let evicted = reviewIDAtSpeechStartOrder.removeFirst()
                reviewIDAtSpeechStartByUID.removeValue(forKey: evicted)
            }
        } else {
            latestSpeechStartReviewID = reviewID
            hasLatestSpeechStartReviewBinding = true
        }
    }

    private func consumeSpeechStartReviewBinding(uid: String?) -> UUID? {
        if let uid, !uid.isEmpty {
            reviewIDAtSpeechStartOrder.removeAll { $0 == uid }
            // Non-empty UID missing from onset map: fail closed (never borrow a newer utterance's onset!).
            guard let entry = reviewIDAtSpeechStartByUID.removeValue(forKey: uid) else {
                return nil
            }
            return entry
        }
        guard hasLatestSpeechStartReviewBinding else { return nil }
        let bound = latestSpeechStartReviewID
        hasLatestSpeechStartReviewBinding = false
        latestSpeechStartReviewID = nil
        return bound
    }

    private func recordPartialCancelledReviewUtterance(uid: String?, itemID: String?) {
        let normalizedUID = (uid?.isEmpty == false) ? uid : nil
        let normalizedItemID = (itemID?.isEmpty == false) ? itemID : nil
        let entry = PartialCancelledReviewUtterance(uid: normalizedUID, itemID: normalizedItemID)
        partialCancelledReviewUtterances.removeAll {
            (normalizedUID != nil && $0.uid == normalizedUID)
                || (normalizedItemID != nil && $0.itemID == normalizedItemID)
        }
        partialCancelledReviewUtterances.append(entry)
        if partialCancelledReviewUtterances.count > 8 {
            partialCancelledReviewUtterances.removeFirst(partialCancelledReviewUtterances.count - 8)
        }
    }

    private func matchesPartialCancelledReviewUtterance(uid: String?, itemID: String?) -> Bool {
        let normalizedUID = (uid?.isEmpty == false) ? uid : nil
        let normalizedItemID = (itemID?.isEmpty == false) ? itemID : nil
        return partialCancelledReviewUtterances.contains { entry in
            if let normalizedUID, let entryUID = entry.uid, entryUID == normalizedUID { return true }
            if let normalizedItemID, let entryItem = entry.itemID, entryItem == normalizedItemID { return true }
            return normalizedUID == nil && normalizedItemID == nil && entry.uid == nil && entry.itemID == nil
        }
    }

    private func consumePartialCancelledReviewUtterance(uid: String?, itemID: String?) -> Bool {
        let normalizedUID = (uid?.isEmpty == false) ? uid : nil
        let normalizedItemID = (itemID?.isEmpty == false) ? itemID : nil
        guard let idx = partialCancelledReviewUtterances.firstIndex(where: { entry in
            if let normalizedUID, let entryUID = entry.uid, entryUID == normalizedUID { return true }
            if let normalizedItemID, let entryItem = entry.itemID, entryItem == normalizedItemID { return true }
            return normalizedUID == nil && normalizedItemID == nil && entry.uid == nil && entry.itemID == nil
        }) else {
            return false
        }
        partialCancelledReviewUtterances.remove(at: idx)
        return true
    }

    /// Evaluates incoming Partial ASR against an active review.
    /// Partial ASR can ONLY cancel — NEVER approve!
    /// On partial cancel, keeps a tombstone instead of marking the utterance `.resolved` so a
    /// compound correction Final (e.g. "别发，改成明天下午再发") still flows into steering.
    private func handlePartialTranscriptDuringActiveReview(
        _ text: String,
        metrics: SpeechUtteranceMetrics?,
        uid: String?,
        itemID: String?
    ) -> Bool {
        if matchesPartialCancelledReviewUtterance(uid: uid, itemID: itemID) {
            return true
        }
        guard let pending = appSession.currentPendingReview,
              pending.phase == .awaitingUser else {
            return false
        }
        guard !state.isMuted else { return true }
        if let itemID, cancelledUtteranceIDs.contains(itemID) || stoppedOrSupersededUtteranceIDs.contains(itemID) {
            return true
        }
        if voiceRouter.policy.allowsBasePeak(metrics?.peakRMS),
           ActionReviewVoiceMatcher.shouldCancelOnPartial(text) {
            _ = cancelPendingReview(reviewID: pending.id, source: "partial_voice_cancel")
            recordPartialCancelledReviewUtterance(
                uid: uid ?? activeVoiceTelemetryUtteranceID,
                itemID: itemID
            )
        }
        // Always absorb non-cancel partials (e.g. Partial "确认") while review is pending so
        // Partial ASR NEVER approves and NEVER prematurely triggers steering!
        return true
    }

    /// Evaluates a **Final** ASR transcript while a review is active.
    /// - Rejects far-field background ghosts below `minUtterancePeakRMS`.
    /// - Negation/cancel -> cancels review (0 execution).
    /// - Explicit approval phrase with zero negation -> requires BOTH utterance-start `reviewID` match
    ///   AND compatible typed `ApprovalIntent` (rejecting pre-review speech, cross-review late Finals,
    ///   mismatched send/delete intents, and voice approval on payment/high-trust boundaries).
    /// - Unrelated speech / spoken correction -> invalidates review (`spoken_correction`) and returns `false`
    ///   so the caller routes the correction through normal steering/submission.
    private func handleFinalTranscriptDuringActiveReview(
        _ finalPrompt: String,
        metrics: SpeechUtteranceMetrics?,
        finalUID: String?
    ) -> Bool {
        let onsetReviewID = consumeSpeechStartReviewBinding(uid: finalUID)
        guard let pending = appSession.currentPendingReview,
              pending.phase == .awaitingUser else {
            return false
        }
        guard !state.isMuted else { return true }
        guard voiceRouter.policy.allowsBasePeak(metrics?.peakRMS) else {
            telemetry.logEvent("action_review.voice_ignored_far_field", fields: [
                "review_id": pending.id.uuidString,
                "text_preview": String(finalPrompt.prefix(60)),
            ])
            return true
        }
        switch ActionReviewVoiceMatcher.evaluateFinalTranscript(finalPrompt) {
        case .cancel:
            _ = cancelPendingReview(reviewID: pending.id, source: "final_voice_cancel")
            return true

        case .approve(let intent):
            guard onsetReviewID == pending.id else {
                telemetry.logEvent("action_review.voice_approval_rejected_onset_mismatch", fields: [
                    "review_id": pending.id.uuidString,
                    "onset_review_id": onsetReviewID?.uuidString ?? "none",
                    "intent": intent.rawValue,
                ])
                return true
            }
            guard ActionReviewVoiceMatcher.isIntentCompatible(intent, with: pending) else {
                telemetry.logEvent("action_review.voice_approval_rejected_intent_mismatch", fields: [
                    "review_id": pending.id.uuidString,
                    "rule_id": pending.ruleID ?? "",
                    "intent": intent.rawValue,
                ])
                return true
            }
            // Release this utterance's voice hold before approving so `executionPermit` is not held
            // by `.voiceCorrection` from the approval utterance itself.
            releaseVoiceHold(finalUID)
            _ = approvePendingReview(reviewID: pending.id, source: "final_voice")
            return true

        case .none:
            // Spoken correction while awaiting approval immediately invalidates the pending review
            // and discards the queued submission tail, then lets normal routing steer the model.
            invalidatePendingReviewForLifecycle(reason: "spoken_correction")
            return false
        }
    }

    // MARK: - Cooperative voice steering

    private var voiceRouter: VoiceRouter {
        VoiceRouter(policy: ActiveTurnBargeInGuard(
            minUtterancePeakRMS: config.vadMinUtterancePeakRMS,
            activeTurnMinPeakRMS: config.vadActiveTurnMinPeakRMS
        ))
    }

    private func scheduleTransportCancellation() {
        let transport = realtime
        let previous = transportCancellation
        transportCancellation = Task {
            await previous?.value
            await transport.cancelResponse()
        }
    }

    private func schedulePromotedSpeculativeCancellation(id: UUID) {
        let transport = realtime
        let previous = transportCancellation
        transportCancellation = Task {
            await previous?.value
            await transport.cancelPromotedSpeculativeResponse(id: id)
        }
    }

    private func holdVoiceCommit(_ uid: String, timeout: TimeInterval) {
        // Always record pending barge-in utterance UIDs so Double-Escape / interrupt() marks them
        // `.resolved` even when client-side VAD commit blocking (`voiceHoldEnabled`) is disabled.
        if !uid.isEmpty {
            pendingBargeInUtteranceUIDs.insert(uid)
        }
        guard config.voiceHoldEnabled else { return }
        if holdFocusBaseline == nil {
            holdFocusBaseline = captureFocusSnapshot()
        }
        executionPermit.hold()
        voiceHolds[uid]?.cancel()
        // VAD discard and ASR terminal events normally resolve the hold. If the stream
        // disappears without either, fail closed: never auto-authorize a pending Send/Enter,
        // and never mark unrelated younger holds resolved.
        voiceHolds[uid] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.01, timeout) * 1e9))
            guard !Task.isCancelled, let self, self.voiceHolds[uid] != nil else { return }
            self.telemetry.logEvent("voice.commit_barrier_timeout", fields: ["utterance_id": uid])
            self.pendingBargeInUtteranceUIDs.remove(uid)
            self.voiceUtteranceLedger.insert(uid, .resolved)
            self.failClosedHold(forUtteranceID: uid, reason: "commit_barrier_timeout")
        }
    }

    private func failClosedHold(forUtteranceID uid: String?, reason: String) {
        if let uid {
            pendingBargeInUtteranceUIDs.remove(uid)
            voiceUtteranceLedger.insert(uid, .resolved)
            voiceHolds.removeValue(forKey: uid)?.cancel()
        }
        executionPermit.revoke()
        telemetry.logEvent("voice.commit_barrier_fail_closed", fields: [
            "reason": reason,
            "utterance_id": uid ?? "",
            "remaining_holds": voiceHolds.count,
        ])
        if hasActiveTurn || isPromotingSpeculative {
            interruptInternal(playCue: false, physicalTakeover: false, discardSpeechHolds: false)
        } else if voiceHolds.isEmpty {
            holdFocusBaseline = nil
            focusDriftedDuringVoiceHold = false
        }
    }

    private func releaseVoiceHold(_ uid: String?) {
        guard let uid else { return }
        pendingBargeInUtteranceUIDs.remove(uid)
        resolveActiveTurnFollowUpSpeech(uid)
        voiceHolds.removeValue(forKey: uid)?.cancel()
        if voiceHolds.isEmpty {
            if let baseline = holdFocusBaseline {
                if !focusMatches(baseline) {
                    focusDriftedDuringVoiceHold = true
                }
                holdFocusBaseline = nil
            }
            executionPermit.release()
        }
    }

    private func releaseVoiceHolds(discard: Bool) {
        if hasActiveTurn, let baseline = holdFocusBaseline, !focusMatches(baseline) {
            focusDriftedDuringVoiceHold = true
        }
        for (uid, timer) in voiceHolds {
            timer.cancel()
            if discard { voiceUtteranceLedger.insert(uid, .resolved) }
        }
        voiceHolds.removeAll()
        if discard {
            for uid in pendingBargeInUtteranceUIDs {
                voiceUtteranceLedger.insert(uid, .resolved)
            }
        }
        pendingBargeInUtteranceUIDs.removeAll()
        clearActiveTurnFollowUpSpeech()
        holdFocusBaseline = nil
        if !hasActiveTurn {
            focusDriftedDuringVoiceHold = false
        }
        executionPermit.release()
    }

    private func cancelEarlyHandoffVerification() {
        earlyHandoffVerifyGeneration &+= 1
        earlyHandoffVerifyTask?.cancel()
        earlyHandoffVerifyTask = nil
        executionPermit.removeBlocker(.earlyHandoffVerification)
    }

    private func resetEarlyPlanner() {
        cancelEarlyHandoffVerification()
        activeEarlyPlannerTurn = nil
        pendingAdditiveContinuation = nil
        pendingEarlyPartialHeaderNotice = nil
        continuationSpeechHoldTimedOutEarlyChainID = nil
    }

    private func recordActiveTurnFollowUpSpeech(_ uid: String?) {
        guard let uid, !uid.isEmpty else { return }
        if activeEarlyPlannerTurn == nil && uid == activeTurnRawVoiceUtteranceID {
            return
        }
        activeTurnFollowUpSpeechUIDs.insert(uid)
    }

    private func resolveActiveTurnFollowUpSpeech(_ uid: String?) {
        if let uid, !uid.isEmpty {
            activeTurnFollowUpSpeechUIDs.remove(uid)
        }
        wakeContinuationSpeechHoldWaiter()
    }

    private func clearActiveTurnFollowUpSpeech() {
        activeTurnFollowUpSpeechUIDs.removeAll()
        continuationSpeechHoldTimedOutEarlyChainID = nil
        wakeContinuationSpeechHoldWaiter()
    }

    private func wakeContinuationSpeechHoldWaiter(reason: ContinuationSpeechHoldWakeReason = .signalled) {
        if let waiter = continuationSpeechHoldWaiter {
            continuationSpeechHoldWaiter = nil
            waiter.continuation.resume(returning: reason)
        }
    }

    private func resumeContinuationSpeechHoldWaiter(
        id: UUID,
        reason: ContinuationSpeechHoldWakeReason = .signalled
    ) {
        guard let waiter = continuationSpeechHoldWaiter, waiter.id == id else { return }
        continuationSpeechHoldWaiter = nil
        waiter.continuation.resume(returning: reason)
    }

    private func hasPendingFollowUpSpeechForContinuationHold() -> Bool {
        if !activeTurnFollowUpSpeechUIDs.isEmpty {
            return true
        }
        if steerCoalesceTimerTask != nil {
            return true
        }
        if let early = activeEarlyPlannerTurn,
           early.isRunning,
           early.speechChainID != continuationSpeechHoldTimedOutEarlyChainID,
           (voiceUtteranceActive || awaitingVoiceUtteranceFinal) {
            return true
        }
        return false
    }

    /// Pure eligibility gate deciding whether a continuation boundary should briefly hold for
    /// active in-progress follow-up voice speech before dispatching the next cloud round.
    /// Returns `true` ONLY after a foreground app switch, Spotlight launch, or short opening-round
    /// single-intent prep step (excluding active held inputs/drags, error recovery, and rapid
    /// unmodified keyboard bursts).
    public nonisolated static func isEligibleForSpeechCoalesceContinuationHold(
        completedModelTurns: Int,
        executedCommands: [SkydiveAppEvent.Command],
        activeModifierFlags: CGEventFlags = [],
        hasHeldInputs: Bool = false,
        foregroundAppSwitched: Bool,
        abortedBatchOnError: Bool,
        hasErrorDiagnostics: Bool
    ) -> Bool {
        guard !hasHeldInputs, !abortedBatchOnError, !hasErrorDiagnostics else { return false }
        guard !executedCommands.isEmpty else { return false }
        if isRapidKeyboardContinuation(
            executedCommands: executedCommands,
            activeModifierFlags: activeModifierFlags
        ) {
            return false
        }
        if foregroundAppSwitched {
            return true
        }
        let launchedSpotlight = executedCommands.contains {
            $0.kind == .hotkey && $0.hotkeyName.flatMap(SymbolicHotKey.parse) == .spotlight
        }
        if launchedSpotlight {
            return true
        }
        guard completedModelTurns == 1 else { return false }
        let nonSleepExternalCount = executedCommands.reduce(0) { count, cmd in
            count + (externalOSActionCommands.contains(cmd.kind) ? 1 : 0)
        }
        return nonSleepExternalCount >= 1 && nonSleepExternalCount <= 4
    }

    private func didCurrentBatchSwitchForegroundApp() -> Bool {
        if replyState.observedForegroundAppSwitch {
            return true
        }
        let initialPID: pid_t
        if replyState.batchInitialFrontmostPID > 0 {
            initialPID = replyState.batchInitialFrontmostPID
        } else if completedModelTurns == 1, let turnPID = turnDefaultTargetApp?.pid, turnPID > 0 {
            initialPID = turnPID
        } else {
            return false
        }
        let live = currentFrontmostIdentity()
        guard live.pid > 0, live.pid != initialPID else { return false }
        if FocusDisposition.isPassiveOverlayCandidate(bundleID: live.bundleID, name: live.name)
            || ExternalAppTracker.shared.isSelfApp(pid: live.pid, bundleID: live.bundleID, name: live.name) {
            return false
        }
        return true
    }

    /// Bounded continuation-boundary hold when the user is actively speaking a follow-up utterance
    /// right as a foreground app switch or short single-intent prep step finishes settling:
    /// - If the follow-up Final arrives during the hold window, `enqueueSteering` cancels this
    ///   continuation task immediately and sends ONE coalesced steering round with ONE fresh frame,
    ///   eliminating the wasted `stop`-only cloud round.
    /// - If speech is discarded/ignored or the bounded timeout expires, immediately resumes normal
    ///   continuation with zero hang/deadlock risk.
    private func waitForActiveFollowUpSpeechBeforeContinuation(
        epoch: UInt64,
        recheck: TransitionRecheck?,
        stopErrorSelfHeal: Bool
    ) async {
        let timeoutMs = continuationSpeechHoldTimeoutMsForTesting ?? config.continuationSpeechHoldMs
        guard timeoutMs > 0 else { return }
        guard recheck == nil,
              !stopErrorSelfHeal,
              hasActiveTurn,
              state.isVoiceActive,
              !state.isMuted,
              !yieldingToSteering,
              !yieldingToPhysicalInput,
              steeringInbox.isEmpty,
              eligibleAdditiveContinuation(epoch: epoch) == nil,
              hasPendingFollowUpSpeechForContinuationHold() else {
            return
        }

        let foregroundAppSwitched = didCurrentBatchSwitchForegroundApp()
        let inputState = commandExecutor.state
        guard Self.isEligibleForSpeechCoalesceContinuationHold(
            completedModelTurns: completedModelTurns,
            executedCommands: replyState.executedCommandEntries,
            activeModifierFlags: inputState.activeModifierFlags,
            hasHeldInputs: inputState.hasAnyHeldInput,
            foregroundAppSwitched: foregroundAppSwitched,
            abortedBatchOnError: replyState.abortedBatchOnError,
            hasErrorDiagnostics: !replyState.errorDiagnostics.isEmpty
        ) else {
            return
        }

        let holdStartedAt = monotonicNowProvider()
        let deadline = holdStartedAt + (timeoutMs / 1000.0)
        telemetry.logEvent("continuation.speech_coalesce_hold_started", fields: [
            "utterance_ids": Array(activeTurnFollowUpSpeechUIDs).sorted(),
            "timeout_ms": Int(timeoutMs.rounded()),
            "foreground_app_switched": foregroundAppSwitched,
            "completed_turns": completedModelTurns,
            "has_steer_coalesce_timer": steerCoalesceTimerTask != nil,
        ])

        var outcome = "resolved_without_steering"
        var timedOutByTimer = false
        while true {
            if Task.isCancelled || epoch != turnEpoch || !hasActiveTurn || state.isMuted {
                outcome = yieldingToSteering ? "coalesced_into_steering" : "cancelled"
                break
            }
            if yieldingToSteering || !steeringInbox.isEmpty {
                outcome = "coalesced_into_steering"
                break
            }
            if yieldingToPhysicalInput {
                outcome = "physical_yield"
                break
            }
            if eligibleAdditiveContinuation(epoch: epoch) != nil {
                outcome = "coalesced_early_final"
                break
            }
            if !hasPendingFollowUpSpeechForContinuationHold() {
                outcome = "resolved_without_steering"
                break
            }

            let now = monotonicNowProvider()
            let remainingSec = deadline - now
            if timedOutByTimer || remainingSec <= 0.001 {
                if steerCoalesceTimerTask != nil,
                   let flushed = takePendingSteerCoalesceWithoutCancelling() {
                    let resolvedUID = flushed.utteranceID ?? telemetry.allocateVoiceUtteranceID()
                    let waitedMs = max(0.0, (now - holdStartedAt) * 1000.0)
                    telemetry.logEvent("continuation.speech_coalesce_hold_ended", fields: [
                        "outcome": "flushed_steer_coalesce_at_deadline",
                        "waited_ms": Int(waitedMs.rounded()),
                        "utterance_id": resolvedUID,
                    ])
                    enqueueSteering(flushed.text, uid: resolvedUID)
                    return
                }
                // Expire the currently held UIDs from repeating a second hold on later rounds while
                // leaving `pendingBargeInUtteranceUIDs` intact so late Finals still steer normally.
                activeTurnFollowUpSpeechUIDs.removeAll()
                if let early = activeEarlyPlannerTurn, early.isRunning {
                    continuationSpeechHoldTimedOutEarlyChainID = early.speechChainID
                }
                outcome = "timeout"
                break
            }

            let waiterID = UUID()
            let remainingNs = UInt64(max(1.0, remainingSec * 1_000_000_000.0))
            let timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: remainingNs)
                guard !Task.isCancelled else { return }
                self?.resumeContinuationSpeechHoldWaiter(id: waiterID, reason: .timeout)
            }
            let wakeReason = await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<ContinuationSpeechHoldWakeReason, Never>) in
                    if Task.isCancelled
                        || self.turnEpoch != epoch
                        || !self.hasActiveTurn
                        || self.state.isMuted
                        || self.yieldingToSteering
                        || self.yieldingToPhysicalInput
                        || !self.steeringInbox.isEmpty
                        || self.eligibleAdditiveContinuation(epoch: epoch) != nil
                        || !self.hasPendingFollowUpSpeechForContinuationHold() {
                        continuation.resume(returning: .signalled)
                        return
                    }
                    // Defensive single-waiter invariant: resume any stale waiter before installing.
                    self.wakeContinuationSpeechHoldWaiter(reason: .cancelled)
                    self.continuationSpeechHoldWaiter = (id: waiterID, continuation: continuation)
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.resumeContinuationSpeechHoldWaiter(id: waiterID, reason: .cancelled)
                }
            }
            timeoutTask.cancel()
            if wakeReason == .timeout {
                timedOutByTimer = true
            }
        }

        let waitedMs = max(0.0, (monotonicNowProvider() - holdStartedAt) * 1000.0)
        telemetry.logEvent("continuation.speech_coalesce_hold_ended", fields: [
            "outcome": outcome,
            "waited_ms": Int(waitedMs.rounded()),
            "foreground_app_switched": foregroundAppSwitched,
        ])
    }

    private func resetSteering(discardSpeech: Bool) {
        pendingAdditiveContinuation = nil
        cancelSteerCoalesceTimerAndBuffer()
        executionPermit.revoke()
        // A merge or fail-closed abort can race a younger onset. Carry surviving holds and
        // their timers intact when `discardSpeech == false`.
        if discardSpeech { releaseVoiceHolds(discard: true) }
        focusDriftedDuringVoiceHold = false
        pendingPhysicalYieldFence = nil
        physicalYieldHardRefusalMetadata = nil
        yieldingResponseGeneration = nil
        steeringInbox = SteeringInbox()
        effectLedger = EffectLedger()
        syncPhysicalYieldDispatchState()
    }

    private func clearAllPartialBrakes(markResolved: Bool) {
        let existing = pendingPartialBrakes
        pendingPartialBrakes.removeAll()
        hasAnonymousPartialBrake = false
        if markResolved {
            for brake in existing {
                if let uid = brake.uid { voiceUtteranceLedger.insert(uid, .resolved) }
                if let itemID = brake.itemID { recordStoppedOrSupersededUtteranceID(itemID) }
            }
        }
    }

    private func recordPartialBrake(uid: String?, itemID: String?) {
        let normalizedUID = (uid?.isEmpty == false) ? uid : nil
        let normalizedItemID = (itemID?.isEmpty == false) ? itemID : nil
        if normalizedUID != nil || normalizedItemID != nil {
            pendingPartialBrakes.removeAll { existing in
                (normalizedUID != nil && existing.uid == normalizedUID)
                    || (normalizedItemID != nil && existing.itemID == normalizedItemID)
            }
            pendingPartialBrakes.append(PendingPartialBrake(uid: normalizedUID, itemID: normalizedItemID))
            if pendingPartialBrakes.count > 8 {
                pendingPartialBrakes.removeFirst(pendingPartialBrakes.count - 8)
            }
        } else {
            hasAnonymousPartialBrake = true
        }
    }

    private func matchPartialBrake(uid: String?, itemID: String?, consume: Bool) -> Bool {
        let normalizedUID = (uid?.isEmpty == false) ? uid : nil
        let normalizedItemID = (itemID?.isEmpty == false) ? itemID : nil
        // Require positive ID correlation whenever an ID is present; never allow an anonymous
        // (nil, nil) partial brake to match an identified utterance or stick across utterances.
        if let normalizedUID {
            guard let idx = pendingPartialBrakes.firstIndex(where: { $0.uid == normalizedUID }) else {
                return false
            }
            if consume { pendingPartialBrakes.remove(at: idx) }
            return true
        }
        if let normalizedItemID {
            guard let idx = pendingPartialBrakes.firstIndex(where: { $0.itemID == normalizedItemID }) else {
                return false
            }
            if consume { pendingPartialBrakes.remove(at: idx) }
            return true
        }
        guard hasAnonymousPartialBrake else { return false }
        if consume { hasAnonymousPartialBrake = false }
        return true
    }

    private func checkPartialBrake(_ text: String, metrics: SpeechUtteranceMetrics?, uid: String?, itemID: String?) {
        guard !state.isMuted, !text.isEmpty else { return }
        if let itemID, cancelledUtteranceIDs.contains(itemID) || stoppedOrSupersededUtteranceIDs.contains(itemID) { return }
        // A hypothesis can revoke authority, never release a hold or submit a request.
        guard voiceRouter.shouldBrakePartial(text, metrics: metrics) else { return }
        let holdUID = uid ?? activeVoiceTelemetryUtteranceID
        brakeVoice(uid: uid, holdUID: holdUID, partial: true, itemID: itemID)
    }

    private func brakeVoice(uid: String?, holdUID: String? = nil, partial: Bool, itemID: String? = nil) {
        cancelSteerCoalesceTimerAndBuffer()
        executionPermit.revoke()
        let effectiveHoldUID = holdUID ?? uid
        if let activeChainID = speechChainTracker.activeChain?.chainID {
            let sidecar = cloudDecisionSidecar
            Task { await sidecar.endChain(activeChainID) }
        }
        cancelCloudDecisionEvaluation()
        resetEarlyPlanner()
        if partial {
            // Detach this utterance's hold before aborting so its matching revised Final
            // (e.g. "不要" -> "不要太快", "不对" -> "不对，打开 Chrome") is NOT marked `.resolved`.
            if let effectiveHoldUID {
                pendingBargeInUtteranceUIDs.remove(effectiveHoldUID)
                voiceHolds.removeValue(forKey: effectiveHoldUID)?.cancel()
            }
        } else if let effectiveHoldUID {
            pendingBargeInUtteranceUIDs.remove(effectiveHoldUID)
            voiceUtteranceLedger.insert(effectiveHoldUID, .resolved)
        }
        activeVoiceTelemetryUtteranceID = nil
        clearActiveTurnFollowUpSpeech()
        if isUnactedVoiceTurn { activeTurnUserPrompt = "" }
        telemetry.logEvent("voice.brake", fields: ["partial": partial, "utterance_id": effectiveHoldUID ?? ""])
        interruptInternal(playCue: false, physicalTakeover: false, discardSpeechHolds: !partial)
        if partial {
            recordPartialBrake(uid: effectiveHoldUID, itemID: itemID)
        }
    }

    private func captureFocusSnapshot() -> FocusSnapshot {
        let pid = currentFrontmostIdentity().pid
        return FocusSnapshot(
            pid: pid,
            windowID: currentFrontmostWindowID(forPID: pid),
            displayID: currentActiveDisplayID()
        )
    }

    private func focusMatches(_ snapshot: FocusSnapshot) -> Bool {
        let currentPID = currentFrontmostIdentity().pid
        return currentPID == snapshot.pid
            && currentFrontmostWindowID(forPID: currentPID) == snapshot.windowID
            && currentActiveDisplayID() == snapshot.displayID
    }

    private func recordCancelledCommands(_ commands: [SkydiveAppEvent.Command]) {
        for command in commands {
            let isExternal = Self.externalOSActionCommands.contains(command.kind)
            let isVisual = Self.visualActionCommands.contains(command.kind)
            effectLedger.recordCancelled(
                Self.compactExternalActionDescription(for: command),
                isExternalAction: isExternal,
                isVisualAction: isVisual
            )
        }
    }

    private func abortForFocusChangedDuringSpeech(currentCommand: SkydiveAppEvent.Command) async {
        focusDriftedDuringVoiceHold = false
        var cancelled = [currentCommand]
        cancelled.append(contentsOf: pendingCommands.map(\.command))
        recordCancelledCommands(cancelled)
        pendingCommands.removeAll()
        replyState.errorDiagnostics.append("Focus changed during speech. Recheck the target before submitting.")
        replyState.abortedBatchOnError = true
        if Self.requiresKeyboardFocus(currentCommand, modifiers: commandExecutor.state.activeModifierFlags) {
            await revokeKeyboardFocus(.crossAppFocusDrift, delivery: replyState.activeKeyboardTransaction?.deliveryState ?? .notStarted, epoch: turnEpoch)
        }
    }

    private func mayDispatch(
        _ command: SkydiveAppEvent.Command,
        epoch: UInt64,
        focusBaseline: FocusSnapshot? = nil
    ) async -> Bool {
        guard !Task.isCancelled, epoch == turnEpoch, !yieldingToSteering, !yieldingToPhysicalInput else { return false }
        guard let permit = ExecutionPermit.current else { return true }
        guard !permit.isRevoked, !permit.hasBlocker(.physicalYield) else { return false }
        let requiresCommit = VoiceCommitRisk.requiresBarrier(command, activeModifierFlags: commandExecutor.state.activeModifierFlags)
        let isExternalOSAction = Self.externalOSActionCommands.contains(command.kind)
        let shouldWaitForBlocker = requiresCommit || (isExternalOSAction && permit.blocksAllInteractiveDispatches)
        guard shouldWaitForBlocker else { return true }

        if permit.blocksDispatch(commit: requiresCommit) {
            let baseline = holdFocusBaseline ?? focusBaseline ?? captureFocusSnapshot()
            guard await permit.waitForDispatch(commit: requiresCommit),
                  !Task.isCancelled, epoch == turnEpoch, !yieldingToSteering, !yieldingToPhysicalInput else {
                return false
            }
            let drifted = (requiresCommit && focusDriftedDuringVoiceHold) || !focusMatches(baseline)
            if requiresCommit { focusDriftedDuringVoiceHold = false }
            guard !drifted else {
                await abortForFocusChangedDuringSpeech(currentCommand: command)
                return false
            }
            return true
        }

        if requiresCommit && focusDriftedDuringVoiceHold {
            await abortForFocusChangedDuringSpeech(currentCommand: command)
            return false
        }
        return true
    }

    private func recordEffect(_ description: String, isExternalAction: Bool, isVisualAction: Bool) {
        effectLedger.recordExecuted(
            description,
            isExternalAction: isExternalAction,
            isVisualAction: isVisualAction
        )
    }

    private func acknowledgeSteering(forGeneration generation: UInt64?) {
        if let delivered = steeringInbox.acknowledge(forGeneration: generation) {
            activeTurnUserPrompt = delivered
        }
    }

    private func enqueueSteering(_ text: String, uid: String) {
        let alreadyYielding = yieldingToSteering
        guard steeringInbox.enqueue(.init(id: uid, text: text)) else { return }
        telemetry.logEvent("voice.steering_enqueued", fields: ["utterance_id": uid, "queue_depth": steeringInbox.pending.count])
        guard !alreadyYielding else { return }
        // Retire prior desktop answer pills, not a visual result just applied by this plan.
        if effectLedger.count == 0 && activeTurnVisualProgress.count == 0 { clearDesktopInkTexts() }

        // Close only the old response. Keep the user turn, task, effects, epoch and completion callback.
        executionPermit.yieldPlan()
        invalidatePendingReviewForLifecycle(reason: "voice_steering_redirect")
        recordCancelledCommands(pendingCommands.map(\.command))
        pendingCommands.removeAll()
        if yieldingResponseGeneration == nil {
            yieldingResponseGeneration = activeResponseGeneration
        }
        activeResponseGeneration = nil
        let promotedID = activePromotedSpeculativeID
        activePromotedSpeculativeID = nil
        activeTurnTask?.cancel()
        finalizeResponseTask?.cancel()
        wakeContinuationSpeechHoldWaiter()
        if replyState.executingCommandKind == .sleep { commandRunnerTask?.cancel() }
        let epoch = turnEpoch
        finalizeResponseTaskID &+= 1
        let finalizeID = finalizeResponseTaskID
        finalizeResponseTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.finalizeResponseTaskID == finalizeID { self.finalizeResponseTask = nil }
            }
            if let promotedID { await self.realtime.cancelPromotedSpeculativeResponse(id: promotedID) }
            guard !Task.isCancelled, self.turnEpoch == epoch else { return }
            if let runner = self.commandRunnerTask { await runner.value }
            guard !Task.isCancelled, self.turnEpoch == epoch else { return }
            for patch in Array(self.pendingVFSPatchTasks.values) { await patch.value }
            guard !Task.isCancelled, self.turnEpoch == epoch, self.hasActiveTurn else { return }
            self.cancelAllStreamingInkTexts()
            self.finishVisualActions(interrupted: true)
            _ = self.commandExecutor.releaseAllHeldInputs()
            // Steering is not approval or cancellation of an existing review.
            self.invalidatePrewarmedFrames()
            self.state.isStreamingAnswer = false
            self.state.requestNarrationInterrupt(.newVoiceTurn)
            self.responseInFlight = false
            let supersededFence = self.pendingPhysicalYieldFence ?? self.physicalMonitor.activeYieldFence
            self.pendingPhysicalYieldFence = nil
            self.syncPhysicalYieldDispatchState()
            await self.sendContinuationTurn(
                epoch: epoch,
                recheck: nil,
                steering: true,
                physicalYieldFence: supersededFence
            )
        }
    }

    // MARK: - Scoped Physical Input Yield & Fresh-Observation NACK Handoff

    private func wirePhysicalMonitorCallbacks() {
        let dispatchState = self.physicalYieldDispatchState
        physicalMonitor.setOnPhysicalYield { [weak self] fence in
            let decision = dispatchState.evaluateYield(for: fence.scope)
            guard decision.shouldYield || decision.shouldDismissCursorOnly else { return }
            let capturedEpoch = decision.capturedEpoch
            let handleOnMain: @MainActor () -> Void = { [weak self] in
                guard let self else { return }
                if decision.shouldYield {
                    self.handleObservedPhysicalYield(
                        fence,
                        expectedEpoch: capturedEpoch,
                        didBlockPermit: decision.didBlockPermit
                    )
                } else if decision.shouldDismissCursorOnly {
                    guard capturedEpoch == self.turnEpoch, self.state.agentCursorVisible else { return }
                    self.dismissAgentCursor(physicalTakeover: true)
                }
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated(handleOnMain)
            } else {
                Task { @MainActor in
                    handleOnMain()
                }
            }
        }
    }

    internal func syncPhysicalYieldDispatchState() {
        let inputState = commandExecutor.state
        let hasHeldButtons = inputState.hasHeldButtons
        let execScope: DesktopInput.CommandInputScope? = replyState.executingCommand.map { cmd in
            DesktopInput.commandInputScope(for: cmd, hasHeldMouseButton: hasHeldButtons)
        }
        var queuedScopes = Set<DesktopInput.CommandInputScope>()
        for entry in pendingCommands {
            queuedScopes.insert(
                DesktopInput.commandInputScope(for: entry.command, hasHeldMouseButton: hasHeldButtons)
            )
        }
        var agentHeldScopes = Set<DesktopInput.CommandInputScope>()
        if hasHeldButtons {
            agentHeldScopes.insert(.mouseButton)
        }
        if inputState.hasHeldKeysOrModifiers {
            agentHeldScopes.insert(.keyboard)
        }
        physicalYieldDispatchState.update(
            hasActiveTurn: hasActiveTurn,
            turnEpoch: turnEpoch,
            isAgentCursorVisible: state.agentCursorVisible,
            executingScope: execScope,
            isExecutingSleep: replyState.executingCommandKind == .sleep,
            queuedScopes: queuedScopes,
            agentHeldScopes: agentHeldScopes,
            isYieldingToPhysicalInput: yieldingToPhysicalInput,
            activePermit: hasActiveTurn ? executionPermit : nil
        )
    }

    private func hasConflictingActiveQueuedOrHeldInput(for scope: PhysicalInputScope) -> Bool {
        let inputState = commandExecutor.state
        let hasHeldButtons = inputState.hasHeldButtons
        if hasHeldButtons && scope.conflicts(with: .mouseButton) {
            return true
        }
        if inputState.hasHeldKeysOrModifiers && scope.conflicts(with: .keyboard) {
            return true
        }
        if let execCmd = replyState.executingCommand {
            if scope == .click && execCmd.kind == .sleep {
                return true
            }
            if scope.conflicts(with: execCmd, hasHeldMouseButton: hasHeldButtons) {
                return true
            }
        }
        for entry in pendingCommands {
            if scope.conflicts(with: entry.command, hasHeldMouseButton: hasHeldButtons) {
                return true
            }
        }
        return false
    }

    private func handleObservedPhysicalYield(
        _ fence: PhysicalYieldFence,
        expectedEpoch: UInt64,
        didBlockPermit: Bool
    ) {
        guard expectedEpoch == turnEpoch, hasActiveTurn, !yieldingToSteering else {
            return
        }
        if yieldingToPhysicalInput {
            pendingPhysicalYieldFence = physicalMonitor.ensureActiveFence(from: fence)
            if state.agentCursorVisible && (fence.scope == .pointer || fence.scope == .click) {
                dismissAgentCursor(physicalTakeover: true)
            }
            state.blossomStatus.setTaskTitle("You're in control")
            state.statusText = "Paused · Waiting for you"
            return
        }
        guard hasConflictingActiveQueuedOrHeldInput(for: fence.scope) else {
            // Release any optimistically added blocker if the conflicting command already completed
            // before the MainActor hop — never leave an ownerless `.physicalYield` blocker.
            if didBlockPermit {
                executionPermit.removeBlocker(.physicalYield)
            }
            if state.agentCursorVisible && (fence.scope == .pointer || fence.scope == .click) {
                dismissAgentCursor(physicalTakeover: true)
            }
            return
        }
        beginPhysicalYieldContinuation(
            fence: fence,
            immediateTriggerCommand: nil,
            calledFromCommandRunner: false
        )
    }

    private func sleepForPhysicalYield(nanoseconds: UInt64, epoch: UInt64) async {
        if let customSleep = physicalYieldSleepOverride {
            await customSleep(nanoseconds)
            await Task.yield()
            return
        }
        _ = await Self.sleepCheckingEpoch(
            nanoseconds: nanoseconds,
            expectedEpoch: epoch,
            coordinator: epochCoordinator
        )
    }

    private func beginPhysicalYieldContinuation(
        fence: PhysicalYieldFence,
        immediateTriggerCommand: SkydiveAppEvent.Command?,
        calledFromCommandRunner: Bool,
        reason: String? = nil
    ) {
        guard hasActiveTurn, !yieldingToSteering else { return }
        let alreadyYielding = yieldingToPhysicalInput
        // Always register/merge into the monitor's canonical `_activeFence` (including modifier-hold
        // conflicts) so recovery and `satisfyFenceIfFresh` never split across two fence representations.
        let canonicalFence = physicalMonitor.ensureActiveFence(from: fence, reason: reason)
        pendingPhysicalYieldFence = canonicalFence

        // 1. Synchronously activate `.physicalYield` and yield the active permit plan.
        executionPermit.addBlocker(.physicalYield)
        executionPermit.yieldPlan()

        // 2. Immediately release all held inputs (keys -> mouse -> modifiers).
        _ = commandExecutor.releaseAllHeldInputs()

        // 3. Dismiss virtual AgentCursor cleanly at user's live position without warping back.
        dismissAgentCursor(physicalTakeover: true)

        // 4. Record cancelled tail accurately in EffectLedger without double-counting.
        var cancelledCommands: [SkydiveAppEvent.Command] = []
        if let trigger = immediateTriggerCommand {
            cancelledCommands.append(trigger)
        }
        if !pendingCommands.isEmpty {
            cancelledCommands.append(contentsOf: pendingCommands.map(\.command))
            pendingCommands.removeAll()
        }
        if !cancelledCommands.isEmpty {
            recordCancelledCommands(cancelledCommands)
        }
        syncPhysicalYieldDispatchState()

        // 5. Show subtle non-modal Blossom status while keeping Voice Listening active.
        state.blossomStatus.setTaskTitle("You're in control")
        state.statusText = "Paused · Waiting for you"

        let resolvedReason = reason ?? physicalMonitor.currentConflictReason ?? ""
        telemetry.logEvent(
            "input.physical_yield",
            fields: [
                "scope": canonicalFence.scope.rawValue,
                "revision": canonicalFence.revision,
                "cancelled_tail": cancelledCommands.count,
                "reason": resolvedReason
            ]
        )

        guard !alreadyYielding else { return }

        // 6. Preserve turn context (same lifecycle pattern as `enqueueSteering`, never wiping via `interruptInternal`).
        if yieldingResponseGeneration == nil {
            yieldingResponseGeneration = activeResponseGeneration
        }
        activeResponseGeneration = nil
        let promotedID = activePromotedSpeculativeID
        activePromotedSpeculativeID = nil
        activeTurnTask?.cancel()
        finalizeResponseTask?.cancel()
        wakeContinuationSpeechHoldWaiter()
        if !calledFromCommandRunner && replyState.executingCommandKind == .sleep {
            commandRunnerTask?.cancel()
        }

        let epoch = turnEpoch
        let runnerToAwait: Task<Void, Never>? = calledFromCommandRunner ? nil : commandRunnerTask
        finalizeResponseTaskID &+= 1
        let finalizeID = finalizeResponseTaskID
        finalizeResponseTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.finalizeResponseTaskID == finalizeID { self.finalizeResponseTask = nil }
            }
            if let promotedID {
                await self.realtime.cancelPromotedSpeculativeResponse(id: promotedID)
            }
            guard !Task.isCancelled, self.turnEpoch == epoch, self.hasActiveTurn, !self.yieldingToSteering else { return }
            if let runner = runnerToAwait {
                await runner.value
            }
            guard !Task.isCancelled, self.turnEpoch == epoch, self.hasActiveTurn, !self.yieldingToSteering else { return }
            for patch in Array(self.pendingVFSPatchTasks.values) {
                await patch.value
            }
            guard !Task.isCancelled, self.turnEpoch == epoch, self.hasActiveTurn, !self.yieldingToSteering else { return }

            self.cancelAllStreamingInkTexts()
            self.finishVisualActions(interrupted: true)
            _ = self.commandExecutor.releaseAllHeldInputs()
            self.invalidatePrewarmedFrames()
            self.state.isStreamingAnswer = false
            self.responseInFlight = false

            // Wait for quiet period AND strictly enforce fresh-picture epoch fence (`pictureTime > pictureRequiredAfter`).
            var freshCaptureAttempts = 0
            let maxFreshCaptureAttempts = 24
            while !Task.isCancelled && self.turnEpoch == epoch && self.hasActiveTurn && !self.yieldingToSteering {
                guard let currentFence = self.physicalMonitor.activeYieldFence ?? self.pendingPhysicalYieldFence else {
                    return
                }
                self.pendingPhysicalYieldFence = currentFence
                let now = self.monotonicNowProvider()
                let remainingQuiet = currentFence.resumeAfterMonotonic - now
                if remainingQuiet > 0 || self.physicalMonitor.hasActivePhysicalHolds(for: currentFence.scope, now: now) {
                    let waitSeconds = remainingQuiet > 0 ? min(remainingQuiet, 0.25) : 0.05
                    let waitNs = UInt64(max(0.005, waitSeconds) * 1_000_000_000.0)
                    await self.sleepForPhysicalYield(nanoseconds: waitNs, epoch: epoch)
                    continue
                }

                freshCaptureAttempts += 1
                let displayFence = self.multiDisplayCoordinator.snapshot()
                let includeStrip = Self.shouldIncludeMultiDisplayStripOnContinuation(
                    completedModelTurns: self.completedModelTurns,
                    isPeekingDisplay: displayFence.isPeekingDisplay,
                    holdingDisplaySwitchFrames: displayFence.holdingDisplaySwitchFrames,
                    hasPendingDisplayNotice: !self.pendingDisplayNotices.isEmpty
                )
                let captured = await self.captureLatestFrame(
                    forceFresh: true,
                    includeMultiDisplayStrip: includeStrip
                )
                guard !Task.isCancelled, self.turnEpoch == epoch, self.hasActiveTurn, !self.yieldingToSteering else { return }

                // Verify that no newer physical input revision superseded `currentFence` during capture,
                // AND that capture started strictly after `pictureRequiredAfter`.
                let latestFence = self.physicalMonitor.activeYieldFence ?? currentFence
                if latestFence.revision == currentFence.revision,
                   let captured,
                   !captured.jpegData.isEmpty,
                   let clearedFence = self.physicalMonitor.satisfyFenceIfFresh(
                       pictureTime: captured.capturedAtMonotonic,
                       now: self.monotonicNowProvider(),
                       matching: currentFence
                   ) {
                    self.pendingPhysicalYieldFence = nil
                    self.lastFrameMonotonicSeconds = captured.capturedAtMonotonic
                    self.syncPhysicalYieldDispatchState()
                    if let refusalMeta = self.physicalYieldHardRefusalMetadata {
                        self.physicalYieldHardRefusalMetadata = nil
                        await self.finalizeNonCompletedGeneration(
                            epoch: epoch,
                            metadata: refusalMeta,
                            logResponseTerminal: false
                        )
                        return
                    }
                    await self.sendContinuationTurn(
                        epoch: epoch,
                        recheck: nil,
                        physicalYieldFence: clearedFence,
                        preCapturedFreshFrame: captured
                    )
                    return
                }

                self.telemetry.logEvent(
                    "input.physical_yield_stale_picture_rejected",
                    fields: [
                        "attempt": freshCaptureAttempts,
                        "picture_time": captured?.capturedAtMonotonic ?? -1.0,
                        "required_after": latestFence.pictureRequiredAfter,
                        "fence_revision": latestFence.revision
                    ]
                )
                if freshCaptureAttempts >= maxFreshCaptureAttempts {
                    self.pendingPhysicalYieldFence = nil
                    self.syncPhysicalYieldDispatchState()
                    if let refusalMeta = self.physicalYieldHardRefusalMetadata {
                        self.physicalYieldHardRefusalMetadata = nil
                        await self.finalizeNonCompletedGeneration(
                            epoch: epoch,
                            metadata: refusalMeta,
                            logResponseTerminal: false
                        )
                        return
                    }
                    self.failActiveTurn("无法获取用户操作后的新屏幕画面，已安全暂停。", preserveYoungerActiveSpeech: true)
                    return
                }
                await self.sleepForPhysicalYield(nanoseconds: 25_000_000, epoch: epoch)
            }
        }
    }

    // MARK: - Phase 0A, 1, 2 & 3: Continuous Partial Timeline, Jev Async Sidecar & STEER_COALESCE

    private func beginPartialClauseTimeline(utteranceID: String, at now: TimeInterval) {
        activePartialClauseTimeline = SessionPartialClauseTimeline(
            utteranceID: utteranceID,
            speechStartedAt: now
        )
    }

    private func recordPartialForClauseTimeline(
        _ text: String,
        utteranceID: String?,
        at now: TimeInterval,
        isStablePartial: Bool = false
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let uid = (utteranceID?.isEmpty == false ? utteranceID : nil)
            ?? activeVoiceTelemetryUtteranceID
            ?? activeUtteranceID
            ?? "utt_anon"
        if activePartialClauseTimeline == nil || activePartialClauseTimeline?.utteranceID != uid {
            activePartialClauseTimeline = SessionPartialClauseTimeline(
                utteranceID: uid,
                speechStartedAt: now
            )
        }
        guard var timeline = activePartialClauseTimeline else { return }
        if timeline.firstPartialAt == nil {
            timeline.firstPartialAt = now
        }
        if isStablePartial {
            timeline.hadStablePartial = true
        }
        let normalized = PartialASRShadowEvaluator.normalize(trimmed)
        if !normalized.isEmpty && normalized != timeline.lastPartialNormalized {
            timeline.partialRevisionCount += 1
            timeline.lastPartialNormalized = normalized
        }
        if timeline.firstActionableClauseAt == nil,
           let candidate = PartialASRShadowEvaluator.extractActionableClausePrefix(from: trimmed) {
            timeline.firstActionableClauseAt = now
            timeline.clausePrefixCandidate = candidate
        }
        activePartialClauseTimeline = timeline
    }

    private func markSpeechStoppedForClauseTimeline(utteranceID: String?, at now: TimeInterval) {
        guard var timeline = activePartialClauseTimeline else { return }
        if let utteranceID, !utteranceID.isEmpty, timeline.utteranceID != utteranceID {
            return
        }
        timeline.speechStoppedAt = now
        activePartialClauseTimeline = timeline
    }

    private func finalizePartialClauseTimeline(
        finalText: String,
        utteranceID: String?,
        at now: TimeInterval
    ) {
        let trimmed = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let timeline = activePartialClauseTimeline else { return }
        if let utteranceID, !utteranceID.isEmpty, timeline.utteranceID != utteranceID {
            return
        }
        activePartialClauseTimeline = nil
        guard !realtime.emitsPartialClauseTimelineTelemetry else { return }

        let snapshot = PartialASRShadowSnapshot(
            lastVoicedFrameAt: timeline.speechStoppedAt,
            smartTurnCommitAt: timeline.speechStoppedAt ?? now,
            firstStablePartialAt: timeline.hadStablePartial ? timeline.firstPartialAt : nil,
            firstStablePartial: timeline.hadStablePartial ? timeline.clausePrefixCandidate : nil,
            stoppedLatestPartial: nil,
            stablePartialRevised: false,
            speechStartedAt: timeline.speechStartedAt,
            firstPartialAt: timeline.firstPartialAt,
            partialRevisionCount: timeline.partialRevisionCount,
            firstActionableClauseAt: timeline.firstActionableClauseAt,
            clausePrefixCandidate: timeline.clausePrefixCandidate
        )
        let eval = PartialASRShadowEvaluator.evaluateClauseTimeline(
            snapshot: snapshot,
            finalTranscript: trimmed,
            finalReceivedAt: now
        )
        var fields: [String: Any] = [
            "partial_revision_count": eval.partialRevisionCount,
            "had_actionable_clause": eval.firstActionableClauseAt != nil,
            "had_stable_partial": eval.hadStablePartial,
            "clause_prefix_chars": eval.clausePrefixChars,
            "clause_prefix_matched_final": eval.clausePrefixMatchedFinal,
            "utterance_id": timeline.utteranceID,
        ]
        if let firstPartialAt = eval.firstPartialAt {
            fields["first_partial_at"] = (firstPartialAt * 1000.0).rounded() / 1000.0
        }
        if let firstActionableAt = eval.firstActionableClauseAt {
            fields["first_actionable_clause_at"] = (firstActionableAt * 1000.0).rounded() / 1000.0
        }
        if let acousticLeadMs = eval.firstActionablePrefixBeforeAcousticEOSMs {
            fields["first_actionable_prefix_before_acoustic_eos_ms"] = (acousticLeadMs * 10.0).rounded() / 10.0
        }
        if let commitLeadMs = eval.firstActionablePrefixBeforeCommitMs {
            fields["first_actionable_prefix_before_commit_ms"] = (commitLeadMs * 10.0).rounded() / 10.0
        }
        if let leadBeforeEOSMs = eval.firstActionablePrefixBeforeEOSMs {
            fields["first_actionable_prefix_before_eos_ms"] = (leadBeforeEOSMs * 10.0).rounded() / 10.0
        }
        if let durationMs = eval.utteranceDurationMs {
            fields["utterance_duration_ms"] = (durationMs * 10.0).rounded() / 10.0
        }
        if let candidate = eval.clausePrefixCandidate, !candidate.isEmpty {
            fields["clause_prefix_candidate"] = telemetry.keepText
                ? String(candidate.prefix(120))
                : "<redacted:\(candidate.count)>"
        }
        telemetry.logEvent("voice.partial_clause_timeline", fields: fields)
    }

    private func cancelCloudDecisionEvaluation() {
        cloudDecisionCancelGeneration &+= 1
        cloudDecisionEvalTask?.cancel()
        cloudDecisionEvalTask = nil
    }

    private func earlyPlannerBlockingReason(expectedEpoch: UInt64? = nil) -> String? {
        if state.isMuted { return "muted" }
        if !((state.isVoiceActive || isVoiceLiveActive) && !isScreenLockedNow()) {
            return "voice_inactive"
        }
        if let expectedEpoch, expectedEpoch != turnEpoch { return "stale_turn_epoch" }
        if state.isTextComposing || (state.isComposerHoldingKeyboardFocus?() ?? false) {
            return "text_composing"
        }
        if confirmHUDController.isVisible
            || appSession.currentPendingReview?.phase == .awaitingUser
            || executionPermit.hasBlocker(.pendingApproval) {
            return "pending_confirm_review"
        }
        if physicalMonitor.isInterrupted() || executionPermit.hasBlocker(.physicalYield) {
            return "physical_takeover"
        }
        let activeTurn = hasActiveTurn || isPromotingSpeculative
        // While idle, a stale `.revoked` permit from an earlier interrupted turn must never block
        // a brand-new idle utterance; only active blockers (.physicalYield / .pendingApproval) apply.
        let permitBlocksInteractive: Bool = activeTurn
            ? executionPermit.blocksAllInteractiveDispatches
            : (executionPermit.hasBlocker(.physicalYield) || executionPermit.hasBlocker(.pendingApproval))
        if permitBlocksInteractive { return "execution_permit_blocked" }
        if activeTurn { return "active_turn" }
        return nil
    }

    private func invalidateIdleChainOnBrake(chainID: String, utteranceID: String) {
        speechChainTracker.markBraked(chainID: chainID)
        cancelCloudDecisionEvaluation()
        let sidecar = cloudDecisionSidecar
        Task { await sidecar.cancelChain(chainID) }
    }

    /// Unified single-entry voice chain sidecar router:
    /// - 0 ms deterministic `VoiceBrakeClassifier` negation/cancel check invalidates braked chains immediately.
    /// - Layer-1 Decision sidecar (`local` Gemma 4 E2B or `cloud` `Microsoft-Decision-1.1`, `~2.5 Hz`)
    ///   evaluates `combinedChainText` through the 5-gate single-flight actor and directly dispatches an
    ///   early planner turn with Tier-2 `[Live partial ...]` header in `.active` mode.
    private func evaluateUnifiedVoiceChainSidecar(
        partialText text: String,
        utteranceID: String?,
        at now: TimeInterval,
        allowEmptyLivePartialWithDeferredPrefix: Bool = false,
        isDeferredFinalEvaluation: Bool = false
    ) {
        if isScreenLockedNow() {
            quarantineVoiceUtteranceWhileLocked(uid: utteranceID)
            invalidateCachedFramesForScreenLock()
            return
        }
        let cloudMode = config.cloudDecisionMode
        guard cloudMode != .off,
              !hasActiveTurn,
              !isPromotingSpeculative,
              speculativeSemanticVerifyTask == nil,
              pendingSpeculativeTurn == nil,
              state.isVoiceActive,
              !state.isMuted else {
            return
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            guard allowEmptyLivePartialWithDeferredPrefix else { return }
        } else {
            guard mayExtendUnactedBufferOnPartial(trimmed, utteranceID: utteranceID) else { return }
        }

        // P1 #3: Require an explicit non-empty UID; never let an anonymous (`nil`) or untracked UID hijack a chain.
        guard let uid = utteranceID, !uid.isEmpty else {
            return
        }
        // A late ASR revision can invalidate an in-flight verdict, but must not
        // create a chain or start another Decision after stop.
        if awaitingVoiceUtteranceFinal {
            if !trimmed.isEmpty,
               uid == activeVoiceTelemetryUtteranceID,
               uid == speechChainTracker.activeChain?.utteranceIDs.last {
                _ = speechChainTracker.updateLivePartial(trimmed, utteranceID: uid, at: now)
            }
            return
        }
        let chain: SpeechChainTracker.ActiveChain
        if trimmed.isEmpty {
            guard let existing = speechChainTracker.activeChain,
                  existing.containsUtterance(uid),
                  !existing.combinedChainText.isEmpty else {
                return
            }
            chain = existing
        } else {
            guard let updated = speechChainTracker.updateLivePartial(trimmed, utteranceID: uid, at: now) else {
                return
            }
            chain = updated
        }
        let combinedText = chain.combinedChainText
        guard !combinedText.isEmpty else { return }
        let expectedEpoch = turnEpoch

        // P1 #2: 0 ms idle brake immediately invalidates any in-flight Decision sidecar work.
        if chain.braked || VoiceBrakeClassifier.classifyBrakeIntent(combinedText) != .none {
            invalidateIdleChainOnBrake(chainID: chain.chainID, utteranceID: uid)
            return
        }

        // Red Line 1: Never re-evaluate or dispatch another early turn while an early stage is in-flight!
        if chain.earlyPlannerInFlight
            || (activeEarlyPlannerTurn?.speechChainID == chain.chainID && activeEarlyPlannerTurn?.isRunning == true) {
            return
        }

        // Defer Decision evaluation while an earlier preempted segment's Final (`u024`) is still in flight
        // so Decision never scores a headless trailing fragment missing its leading clause.
        let awaitingPreemptedFinal = !preemptedUtteranceIDs.isEmpty || pendingAnonymousPreemptedFinalCount > 0
        guard !awaitingPreemptedFinal,
              chain.elapsedMs(at: now) + 1e-6 >= config.decisionMinElapsedMs else {
            return
        }
        let snapshot = CloudDecisionSnapshot(
            speechChainID: chain.chainID,
            combinedText: combinedText,
            chainStartedAtMonotonic: chain.startedAtMonotonic,
            timestampMonotonic: now,
            frontmostApp: currentFrontmostIdentity().name,
            activeTurnStatus: hasActiveTurn ? "active" : "idle",
            isDeferredFinalEvaluation: isDeferredFinalEvaluation
        )
        let cancelGen = cloudDecisionCancelGeneration
        cloudDecisionEvalDispatchToken &+= 1
        let dispatchToken = cloudDecisionEvalDispatchToken
        let sidecar = cloudDecisionSidecar
        let priorRelease = pendingSidecarReleaseTask
        cloudDecisionEvalTask = Task { @MainActor [weak self] in
            if let priorRelease {
                await priorRelease.value
            }
            guard let self,
                  !Task.isCancelled,
                  self.cloudDecisionCancelGeneration == cancelGen,
                  self.cloudDecisionEvalDispatchToken == dispatchToken else {
                return
            }
            _ = await sidecar.evaluate(
                snapshot: snapshot,
                onResult: { [weak self] verdict in
                    self?.enqueueCloudDecisionResult(
                        verdict,
                        cancelGen: cancelGen,
                        expectedEpoch: expectedEpoch
                    )
                }
            )
            self.drainEnqueuedCloudDecisionResults()
        }
    }

    private nonisolated func enqueueCloudDecisionResult(
        _ result: CloudDecisionResult,
        cancelGen: UInt64,
        expectedEpoch: UInt64
    ) {
        let delivery = PendingCloudDecisionDelivery(
            result: result,
            cancelGen: cancelGen,
            expectedEpoch: expectedEpoch
        )
        let shouldScheduleDrain = pendingCloudDecisionQueueLock.withLock { state -> Bool in
            state.items.append(delivery)
            if state.draining { return false }
            state.draining = true
            return true
        }
        guard shouldScheduleDrain else { return }
        Task { @MainActor [weak self] in
            self?.drainEnqueuedCloudDecisionResults()
        }
    }

    private func drainEnqueuedCloudDecisionResults() {
        while true {
            let next = pendingCloudDecisionQueueLock.withLock { state -> PendingCloudDecisionDelivery? in
                guard !state.items.isEmpty else {
                    state.draining = false
                    return nil
                }
                return state.items.removeFirst()
            }
            guard let item = next else { return }
            guard cloudDecisionCancelGeneration == item.cancelGen else { continue }
            handleCloudDecisionResult(item.result, expectedEpoch: item.expectedEpoch)
        }
    }

    private func handleCloudDecisionResult(_ result: CloudDecisionResult, expectedEpoch: UInt64) {
        telemetry.logEvent("voice.cloud_decision_tick", fields: result.telemetryFields)

        guard config.cloudDecisionMode == .active, result.backend != .invalid else { return }
        if var early = activeEarlyPlannerTurn,
           early.speechChainID == result.speechChainID,
           result.elapsedMs > early.decisionElapsedMs {
            if result.backend == .local {
                if result.outcome == .cancelOrCorrection {
                    early.localCorrection = true
                }
            } else if let score = result.isCancelOrCorrection {
                early.lastCloudCancelScore = max(early.lastCloudCancelScore ?? score, score)
            }
            activeEarlyPlannerTurn = early
        }

        guard result.outcome == .dispatchEarly else { return }
        // Invariant: NEVER leave a chain locked inside `CloudDecisionSidecarClient` if DesktopSession
        // drops/rejects a `dispatch_early` verdict without starting an early turn!
        var acceptedDispatch = false
        var releaseHandledByRetryTask = false
        defer {
            if !acceptedDispatch && !releaseHandledByRetryTask {
                let sidecar = cloudDecisionSidecar
                let chainID = result.speechChainID
                let evalSeq = result.evaluationSequence
                let prior = pendingSidecarReleaseTask
                pendingSidecarReleaseTask = Task {
                    await prior?.value
                    await sidecar.releaseUnacceptedDispatch(
                        chainID,
                        evaluationSequence: evalSeq
                    )
                }
            }
        }

        if isScreenLockedNow() {
            quarantineVoiceUtteranceWhileLocked(uid: activeVoiceTelemetryUtteranceID)
            invalidateCachedFramesForScreenLock()
            return
        }
        pruneUnactedVoiceBuffer()
        let stageEligible = activeEarlyPlannerTurn == nil
            || (activeEarlyPlannerTurn?.speechChainID == result.speechChainID
                && activeEarlyPlannerTurn?.isRunning == false
                && activeEarlyPlannerTurn?.hardRefusalOutcome == nil)
        guard turnEpoch == expectedEpoch,
              let activeChain = speechChainTracker.activeChain,
              activeChain.chainID == result.speechChainID,
              !activeChain.braked,
              !activeChain.earlyPlannerInFlight,
              stageEligible,
              !hasActiveTurn,
              pendingSpeculativeTurn == nil,
              speculativeSemanticVerifyTask == nil,
              !isPromotingSpeculative,
              voiceUtteranceActive || awaitingVoiceUtteranceFinal,
              state.isVoiceActive,
              !state.isMuted else {
            return
        }

        // Only salvage an in-flight verdict for the stopped segment. Do not start a
        // new cloud evaluation here, or act on a superseded/cancelled stopped partial.
        if awaitingVoiceUtteranceFinal {
            guard let uid = activeVoiceTelemetryUtteranceID,
                  uid == activeChain.utteranceIDs.last,
                  voiceUtteranceLedger.contains(uid, .stopped),
                  !voiceUtteranceLedger.contains(uid, .resolved),
                  mayExtendUnactedBufferOnPartial(activeChain.livePartialText, utteranceID: uid),
                  activeChain.deferredFragments == speculativeFragmentSnapshot().entries.map(\.text),
                  !VoiceBrakeClassifier.containsNegationOrCancel(activeChain.combinedChainText) else { return }
        }

        // P1 #1: Verify `evaluatedText` is still a consistent prefix of the live `combinedChainText`.
        // Strict prefix extension (including streaming ASR punctuation/whitespace churn such as
        // `"打开 teams 。"` -> `"打开 teams，切到张三"`) is ACCEPTED without discarding the valid verdict;
        // genuine earlier-word revisions (`"Search Alice"` -> `"Search Bob"`) discard, reopen, and re-score.
        let currentCombined = activeChain.combinedChainText
        guard CloudDecisionSidecarClient.isConsistentPrefix(
            evaluatedText: result.evaluatedText,
            currentText: currentCombined
        ) else {
            telemetry.logEvent("voice.early_turn_stale_verdict_discarded", fields: [
                "chain_id": result.speechChainID,
                "stage_index": result.stageIndex,
            ])
            guard voiceUtteranceActive, !currentCombined.isEmpty else { return }
            releaseHandledByRetryTask = true
            let sidecar = cloudDecisionSidecar
            let cancelGen = cloudDecisionCancelGeneration
            cloudDecisionEvalDispatchToken &+= 1
            let dispatchToken = cloudDecisionEvalDispatchToken
            let revisedSnapshot = CloudDecisionSnapshot(
                speechChainID: activeChain.chainID,
                combinedText: currentCombined,
                chainStartedAtMonotonic: activeChain.startedAtMonotonic,
                timestampMonotonic: monotonicNowProvider(),
                frontmostApp: currentFrontmostIdentity().name,
                activeTurnStatus: hasActiveTurn ? "active" : "idle"
            )
            cloudDecisionEvalTask = Task { @MainActor [weak self] in
                await sidecar.reopenChainAfterStaleVerdict(
                    activeChain.chainID,
                    evaluationSequence: result.evaluationSequence
                )
                guard let self,
                      !Task.isCancelled,
                      self.cloudDecisionCancelGeneration == cancelGen,
                      self.cloudDecisionEvalDispatchToken == dispatchToken else { return }
                _ = await sidecar.evaluate(
                    snapshot: revisedSnapshot,
                    onResult: { [weak self] verdict in
                        self?.enqueueCloudDecisionResult(
                            verdict,
                            cancelGen: cancelGen,
                            expectedEpoch: expectedEpoch
                        )
                    }
                )
                self.drainEnqueuedCloudDecisionResults()
            }
            return
        }

        // If the speaker appended a brake/negation after the evaluated prefix during the actor hop, do not dispatch.
        if let extendedTail = CloudDecisionSidecarClient.extractIncrementalDelta(
            fullText: currentCombined,
            afterPrefix: result.evaluatedText
        ), !extendedTail.isEmpty,
           VoiceBrakeClassifier.containsNegationOrCancel(extendedTail) {
            return
        }

        // Red Line 3 defense in depth: never early-dispatch irreversible high-risk clauses.
        let dispatchPrompt = result.dispatchPromptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dispatchPrompt.isEmpty,
              !CloudDecisionSidecarClient.containsIrreversibleAction(dispatchPrompt) else {
            telemetry.logEvent("voice.early_turn_blocked", fields: [
                "chain_id": result.speechChainID,
                "stage_index": result.stageIndex,
                "reason": "irreversible_high_risk",
            ])
            return
        }

        if let blockingReason = earlyPlannerBlockingReason(expectedEpoch: expectedEpoch) {
            telemetry.logEvent("voice.early_turn_blocked", fields: [
                "chain_id": result.speechChainID,
                "stage_index": result.stageIndex,
                "reason": blockingReason,
            ])
            return
        }

        acceptedDispatch = true
        let sidecar = cloudDecisionSidecar
        let acceptedChainID = result.speechChainID
        let acceptedEvalSeq = result.evaluationSequence
        Task {
            await sidecar.confirmEarlyDispatchAccepted(
                acceptedChainID,
                evaluationSequence: acceptedEvalSeq
            )
        }
        speechChainTracker.markEarlyPlannerDispatched(
            chainID: result.speechChainID,
            partialText: result.evaluatedText,
            stageIndex: result.stageIndex
        )
        var dispatchFields: [String: Any] = [
            "backend": result.backend.rawValue,
            "chain_id": result.speechChainID,
            "stage_index": result.stageIndex,
            "elapsed_ms": (result.elapsedMs * 10.0).rounded() / 10.0,
            "latency_ms": (result.latencyMs * 10.0).rounded() / 10.0,
            "partial_chars": dispatchPrompt.count,
        ]
        if result.settledPrefix != nil {
            dispatchFields["is_delta_relay"] = true
        }
        if let score = result.canStartNow {
            dispatchFields["can_start_now"] = (score * 10000.0).rounded() / 10000.0
        }
        telemetry.logEvent("voice.early_turn_dispatched", fields: dispatchFields)
        submitPrompt(
            dispatchPrompt,
            source: "voice",
            speechOnset: speechOnsetSnapshot,
            utteranceID: activeVoiceTelemetryUtteranceID,
            earlyDecision: result
        )
        // Track the initial early-planner utterance UID(s) immediately so Double-Escape / interrupt()
        // arriving before the first `speechStopped` still marks them `.resolved`.
        for uid in activeChain.utteranceIDs where !uid.isEmpty {
            pendingBargeInUtteranceUIDs.insert(uid)
        }
        if let activeUID = activeVoiceTelemetryUtteranceID, !activeUID.isEmpty {
            pendingBargeInUtteranceUIDs.insert(activeUID)
        }
    }

    /// Handles the arriving full `Final` transcript for a speech chain that already dispatched an early
    /// planner turn, cleanly executing Identical No-op, Branch 1 (completed -> continue on `previous_response_id`),
    /// Branch 2 (running + additive -> queue continuation without cancelling step 1), or Branch 3
    /// (cancel/negation/contradiction -> cancel immediately and replan or stop).
    private func handleFinalForEarlyPlannerTurn(
        finalPrompt: String,
        rawText: String,
        utteranceID: String?,
        early: EarlyPlannerTurnState
    ) {
        cancelEarlyHandoffVerification()
        let chainID = early.speechChainID
        // Capture full ordered UID lineage and committed deferred entries BEFORE ending the chain.
        var chainUtteranceIDs = early.utteranceIDs
        var effectiveDeferredEntries = early.committedDeferredEntries
        if let activeChain = speechChainTracker.activeChain, activeChain.chainID == chainID {
            for uid in activeChain.utteranceIDs where !uid.isEmpty && !chainUtteranceIDs.contains(uid) {
                chainUtteranceIDs.append(uid)
            }
            for entry in activeChain.deferredEntries where !effectiveDeferredEntries.contains(entry) {
                effectiveDeferredEntries.append(entry)
            }
        }
        if let uid = utteranceID, !uid.isEmpty, !chainUtteranceIDs.contains(uid) {
            chainUtteranceIDs.append(uid)
        }
        let fullChainFinal = SpeechChainTracker.composeFinalText(
            finalSegment: finalPrompt,
            deferredTexts: effectiveDeferredEntries.map(\.text)
        )
        speechChainTracker.endChain(chainID)
        cloudDecisionCancelGeneration &+= 1
        cloudDecisionEvalTask?.cancel()
        cloudDecisionEvalTask = nil
        let sidecar = cloudDecisionSidecar
        finalizePartialClauseTimeline(
            finalText: fullChainFinal,
            utteranceID: utteranceID,
            at: monotonicNowProvider()
        )
        transcriptBuffer = ""
        state.liveTranscript = fullChainFinal

        let classification = EarlyTurnFinalClassification.classify(
            dispatchedPartial: early.dispatchedPartialText,
            fullFinal: fullChainFinal,
            lastCloudCancelScore: early.lastCloudCancelScore,
            localCorrection: early.localCorrection
        )

        var supersededUIDs = Set(chainUtteranceIDs)
        for entry in effectiveDeferredEntries {
            supersededUIDs.insert(entry.utteranceID)
        }
        activeTurnFollowUpSpeechUIDs.subtract(supersededUIDs)
        if let utteranceID, !utteranceID.isEmpty {
            activeTurnFollowUpSpeechUIDs.remove(utteranceID)
        }
        defer { wakeContinuationSpeechHoldWaiter() }

        // Semantic slow path (~30 ms on local Gemma 4 E2B, fail-closed on timeout/error/<0.80):
        // ONLY when fast path fell through to a non-cancel lexical/structural mismatch.
        if sidecar.supportsSemanticHandoffVerification
            && classification.isSemanticRescueEligible(
                dispatchedPartial: early.dispatchedPartialText,
                fullFinal: fullChainFinal
            ) {
            let capturedAdmissionContext = pendingVoiceAdmissionContext
            pendingVoiceAdmissionContext = nil
            let verifyGen = earlyHandoffVerifyGeneration
            let originalReason: String? = {
                if case .contradictionOrCancel(let reason, _) = classification { return reason }
                return nil
            }()
            // Pause interactive external OS actions on the running early turn until semantic
            // compatibility is confirmed or the contradicted turn is revoked (bounded <= 350 ms).
            if hasActiveTurn && turnEpoch == early.turnEpoch {
                executionPermit.addBlocker(.earlyHandoffVerification)
            }
            earlyHandoffVerifyTask = Task { @MainActor [weak self] in
                let semantic = await sidecar.verifyEarlyHandoffCompatibility(
                    dispatchedPartial: early.dispatchedPartialText,
                    finalTranscript: fullChainFinal,
                    chainID: chainID
                )
                guard let self, !Task.isCancelled, self.earlyHandoffVerifyGeneration == verifyGen else {
                    return
                }
                self.earlyHandoffVerifyTask = nil
                guard !self.state.isMuted,
                      self.turnEpoch == early.turnEpoch,
                      self.activeEarlyPlannerTurn?.speechChainID == chainID,
                      self.activeEarlyPlannerTurn?.turnEpoch == early.turnEpoch else {
                    self.executionPermit.removeBlocker(.earlyHandoffVerification)
                    if self.activeEarlyPlannerTurn?.speechChainID == chainID {
                        self.activeEarlyPlannerTurn = nil
                    }
                    return
                }
                let resolvedClassification: EarlyTurnFinalClassification = semantic.isCompatible
                    ? .additiveContinuation
                    : classification
                let latestEarly = self.activeEarlyPlannerTurn ?? early
                let earlyStillRunning = self.hasActiveTurn && self.turnEpoch == latestEarly.turnEpoch
                self.applyEarlyPlannerFinalClassification(
                    resolvedClassification,
                    originalReason: originalReason,
                    semanticResult: semantic,
                    capturedAdmissionContext: capturedAdmissionContext,
                    early: latestEarly,
                    earlyIsRunning: earlyStillRunning,
                    fullChainFinal: fullChainFinal,
                    utteranceID: utteranceID,
                    chainUtteranceIDs: chainUtteranceIDs,
                    supersededUIDs: supersededUIDs
                )
            }
            return
        }

        Task { await sidecar.endChain(chainID) }
        applyEarlyPlannerFinalClassification(
            classification,
            originalReason: nil,
            semanticResult: nil,
            capturedAdmissionContext: pendingVoiceAdmissionContext,
            early: early,
            earlyIsRunning: early.isRunning,
            fullChainFinal: fullChainFinal,
            utteranceID: utteranceID,
            chainUtteranceIDs: chainUtteranceIDs,
            supersededUIDs: supersededUIDs
        )
    }

    private func applyEarlyPlannerFinalClassification(
        _ classification: EarlyTurnFinalClassification,
        originalReason: String?,
        semanticResult: SemanticHandoffVerificationResult?,
        capturedAdmissionContext: PendingVoiceAdmissionContext?,
        early: EarlyPlannerTurnState,
        earlyIsRunning: Bool,
        fullChainFinal: String,
        utteranceID: String?,
        chainUtteranceIDs: [String],
        supersededUIDs: Set<String>
    ) {
        let chainID = early.speechChainID
        func attachSemanticTelemetry(to fields: inout [String: Any]) {
            if let semanticResult {
                fields["semantic_verifier_used"] = true
                fields["semantic_latency_ms"] = (semanticResult.latencyMs * 10.0).rounded() / 10.0
                fields["semantic_outcome"] = semanticResult.outcomeLabel
                if let prob = semanticResult.sameProbability {
                    fields["semantic_same_prob"] = (prob * 10000.0).rounded() / 10000.0
                }
                if semanticResult.isCompatible, let originalReason {
                    fields["semantic_rescued_reason"] = originalReason
                }
            } else {
                fields["semantic_verifier_used"] = false
            }
        }

        switch classification {
        case .identical:
            if let refusalOutcome = early.hardRefusalOutcome {
                // Early stage for this exact request hit a hard safety filter / refusal / 0-usage stop:
                // NEVER fall through into `branch1_misfire_final_fallback` to resend the refused prompt!
                activeEarlyPlannerTurn = nil
                pendingEarlyPartialHeaderNotice = nil
                pendingVoiceAdmissionContext = nil
                executionPermit.removeBlocker(.earlyHandoffVerification)
                removeDeferredPreemptedVoiceFragments(matchingUtteranceIDs: supersededUIDs)
                var handoffFields: [String: Any] = [
                    "chain_id": chainID,
                    "branch": "identical_refusal_noop",
                    "refusal_outcome": refusalOutcome.telemetryStatus,
                    "early_running": earlyIsRunning,
                    "stages": early.stageCount,
                ]
                if !chainUtteranceIDs.isEmpty { handoffFields["utterance_ids"] = chainUtteranceIDs }
                attachSemanticTelemetry(to: &handoffFields)
                telemetry.logEvent("voice.early_turn_final_handoff", fields: handoffFields)
            } else if earlyIsRunning || early.lastStageExecutedExternalActions {
                // Only skip Final when the matching stage is still actively running OR actually executed
                // real external OS actions; a completed 0-action misfire MUST NOT suppress Final!
                activeEarlyPlannerTurn = nil
                pendingEarlyPartialHeaderNotice = nil
                pendingVoiceAdmissionContext = nil
                executionPermit.removeBlocker(.earlyHandoffVerification)
                removeDeferredPreemptedVoiceFragments(matchingUtteranceIDs: supersededUIDs)
                var handoffFields: [String: Any] = [
                    "chain_id": chainID,
                    "branch": "identical_noop",
                    "early_running": earlyIsRunning,
                    "stages": early.stageCount,
                ]
                if !chainUtteranceIDs.isEmpty { handoffFields["utterance_ids"] = chainUtteranceIDs }
                attachSemanticTelemetry(to: &handoffFields)
                telemetry.logEvent("voice.early_turn_final_handoff", fields: handoffFields)
            } else {
                // Completed 0-action misfire matching Final: execute the unexecuted tail after any
                // previously executed prefix, or run the full Final cleanly when no stage acted.
                activeEarlyPlannerTurn = nil
                executionPermit.removeBlocker(.earlyHandoffVerification)
                removeDeferredPreemptedVoiceFragments(matchingUtteranceIDs: supersededUIDs)
                let executedPrefix = early.cumulativeExecutedPrefix
                let unexecutedTail = executedPrefix.flatMap {
                    CloudDecisionSidecarClient.extractIncrementalDelta(
                        fullText: fullChainFinal,
                        afterPrefix: $0
                    )
                }
                let useTailOnly = (executedPrefix != nil && unexecutedTail?.isEmpty == false)
                let finalSubmitPrompt = useTailOnly ? unexecutedTail! : fullChainFinal
                pendingEarlyPartialHeaderNotice = executedPrefix.map {
                    Self.earlyTurnCompletedContinuationHeader(earlierPartial: $0)
                }
                var handoffFields: [String: Any] = [
                    "chain_id": chainID,
                    "branch": "branch1_misfire_final_fallback",
                    "early_running": false,
                    "stages": early.stageCount,
                    "misfire_recovery": true,
                ]
                if useTailOnly { handoffFields["remaining_tail_only"] = true }
                if !chainUtteranceIDs.isEmpty { handoffFields["utterance_ids"] = chainUtteranceIDs }
                attachSemanticTelemetry(to: &handoffFields)
                telemetry.logEvent("voice.early_turn_final_handoff", fields: handoffFields)
                pendingVoiceAdmissionContext = capturedAdmissionContext
                submitPrompt(
                    finalSubmitPrompt,
                    source: "voice",
                    speechOnset: nil,
                    utteranceID: utteranceID,
                    supersedingEarlyTurn: true,
                    earlyHandoffUtteranceIDs: chainUtteranceIDs,
                    displayTranscriptOverride: fullChainFinal
                )
            }

        case .contradictionOrCancel(let reason, let isPureCancel):
            activeEarlyPlannerTurn = nil
            pendingEarlyPartialHeaderNotice = nil
            if isPureCancel {
                pendingVoiceAdmissionContext = nil
                clearDeferredPreemptedVoiceState(clearBuffer: true)
            } else {
                removeDeferredPreemptedVoiceFragments(matchingUtteranceIDs: supersededUIDs)
            }
            var handoffFields: [String: Any] = [
                "chain_id": chainID,
                "branch": "branch3_cancel_replan",
                "reason": reason,
                "pure_cancel": isPureCancel,
                "early_running": earlyIsRunning,
                "stages": early.stageCount,
            ]
            if !chainUtteranceIDs.isEmpty { handoffFields["utterance_ids"] = chainUtteranceIDs }
            attachSemanticTelemetry(to: &handoffFields)
            telemetry.logEvent("voice.early_turn_final_handoff", fields: handoffFields)
            if isPureCancel {
                if earlyIsRunning || hasActiveTurn {
                    brakeVoice(uid: utteranceID, partial: false)
                } else {
                    executionPermit.removeBlocker(.earlyHandoffVerification)
                    state.transcriptFeedback.clear()
                    state.phase = state.isVoiceActive ? (state.isMuted ? .muted : .listening) : .idle
                    state.statusText = state.isVoiceActive
                        ? (state.isMuted ? "已静音" : "正在聆听…")
                        : "就绪 · \(config.voiceHotkeyDisplayLabel) 唤醒"
                }
            } else {
                // Revoke before releasing so any command parked on `.earlyHandoffVerification`
                // aborts without executing the contradicted early step.
                executionPermit.revoke()
                if earlyIsRunning || hasActiveTurn {
                    scheduleTransportCancellation()
                }
                pendingVoiceAdmissionContext = capturedAdmissionContext
                submitPrompt(
                    fullChainFinal,
                    source: "voice",
                    speechOnset: nil,
                    utteranceID: utteranceID,
                    supersedingEarlyTurn: true,
                    earlyHandoffUtteranceIDs: chainUtteranceIDs
                )
            }

        case .additiveContinuation:
            removeDeferredPreemptedVoiceFragments(matchingUtteranceIDs: supersededUIDs)
            if let refusalOutcome = early.hardRefusalOutcome {
                // Block BOTH identical and non-empty additive continuation on a chain whose
                // early stage already hit a hard safety filter / refusal / 0-usage stop.
                activeEarlyPlannerTurn = nil
                pendingEarlyPartialHeaderNotice = nil
                pendingVoiceAdmissionContext = nil
                executionPermit.removeBlocker(.earlyHandoffVerification)
                var handoffFields: [String: Any] = [
                    "chain_id": chainID,
                    "branch": "additive_refusal_noop",
                    "refusal_outcome": refusalOutcome.telemetryStatus,
                    "early_running": earlyIsRunning,
                    "stages": early.stageCount,
                ]
                if !chainUtteranceIDs.isEmpty { handoffFields["utterance_ids"] = chainUtteranceIDs }
                attachSemanticTelemetry(to: &handoffFields)
                telemetry.logEvent("voice.early_turn_final_handoff", fields: handoffFields)
                return
            }
            // Only compute tail-only / allow empty-tail skip relative to a running stage or a prefix
            // that actually executed external OS actions — never relative to a 0-action misfire!
            let useRemainingTailOnly = (early.cumulativeExecutedPrefix != nil)
                || (earlyIsRunning && early.stageCount > 1)
            let continuationAnchor = earlyIsRunning
                ? early.dispatchedPartialText
                : (early.cumulativeExecutedPrefix ?? early.dispatchedPartialText)
            let remainingTail = useRemainingTailOnly
                ? CloudDecisionSidecarClient.extractIncrementalDelta(
                    fullText: fullChainFinal,
                    afterPrefix: continuationAnchor
                )
                : nil
            // If a running or action-executing early prefix already covered every actionable word
            // (e.g. Final only added trailing punctuation/connector), skip redundant continuation.
            if useRemainingTailOnly,
               (earlyIsRunning || early.lastStageExecutedExternalActions),
               let tail = remainingTail, tail.isEmpty {
                activeEarlyPlannerTurn = nil
                pendingEarlyPartialHeaderNotice = nil
                pendingVoiceAdmissionContext = nil
                executionPermit.removeBlocker(.earlyHandoffVerification)
                var handoffFields: [String: Any] = [
                    "chain_id": chainID,
                    "branch": "identical_noop",
                    "early_running": earlyIsRunning,
                    "stages": early.stageCount,
                ]
                if !chainUtteranceIDs.isEmpty { handoffFields["utterance_ids"] = chainUtteranceIDs }
                attachSemanticTelemetry(to: &handoffFields)
                telemetry.logEvent("voice.early_turn_final_handoff", fields: handoffFields)
                return
            }
            let continuationPrompt = (useRemainingTailOnly && remainingTail?.isEmpty == false)
                ? remainingTail!
                : fullChainFinal
            if !earlyIsRunning || !hasActiveTurn {
                // Branch 1: Early turn already completed cleanly -> continue directly on its committed
                // `previous_response_id` with remaining tail (or full Final) + fresh screenshot + Tier-2 notice.
                activeEarlyPlannerTurn = nil
                executionPermit.removeBlocker(.earlyHandoffVerification)
                pendingEarlyPartialHeaderNotice = Self.earlyTurnCompletedContinuationHeader(
                    earlierPartial: continuationAnchor
                )
                var handoffFields: [String: Any] = [
                    "chain_id": chainID,
                    "branch": "branch1_completed_continue",
                    "early_running": false,
                    "stages": early.stageCount,
                ]
                if useRemainingTailOnly && remainingTail?.isEmpty == false {
                    handoffFields["remaining_tail_only"] = true
                }
                if !chainUtteranceIDs.isEmpty { handoffFields["utterance_ids"] = chainUtteranceIDs }
                attachSemanticTelemetry(to: &handoffFields)
                telemetry.logEvent("voice.early_turn_final_handoff", fields: handoffFields)
                pendingVoiceAdmissionContext = capturedAdmissionContext
                submitPrompt(
                    continuationPrompt,
                    source: "voice",
                    speechOnset: nil,
                    utteranceID: utteranceID,
                    supersedingEarlyTurn: true,
                    earlyHandoffUtteranceIDs: chainUtteranceIDs,
                    displayTranscriptOverride: fullChainFinal
                )
            } else {
                // Branch 2: Early turn still running / awaiting TTFT and Final is additive ->
                // NEVER cancel the good in-progress step; queue continuation BEFORE releasing
                // `.earlyHandoffVerification` so a parked runner immediately sees the queued tail.
                activeEarlyPlannerTurn = nil
                pendingVoiceAdmissionContext = nil
                pendingAdditiveContinuation = AdditiveContinuation(
                    turnEpoch: early.turnEpoch,
                    dispatchedPartial: continuationAnchor,
                    finalText: fullChainFinal,
                    utteranceID: utteranceID,
                    utteranceIDs: chainUtteranceIDs,
                    prompt: continuationPrompt
                )
                executionPermit.removeBlocker(.earlyHandoffVerification)
                var handoffFields: [String: Any] = [
                    "chain_id": chainID,
                    "branch": "branch2_queued_continuation",
                    "early_running": true,
                    "stages": early.stageCount,
                ]
                if useRemainingTailOnly && remainingTail?.isEmpty == false {
                    handoffFields["remaining_tail_only"] = true
                }
                if !chainUtteranceIDs.isEmpty { handoffFields["utterance_ids"] = chainUtteranceIDs }
                attachSemanticTelemetry(to: &handoffFields)
                telemetry.logEvent("voice.early_turn_final_handoff", fields: handoffFields)
            }
        }
    }

    private func cancelSteerCoalesceTimerAndBuffer() {
        steerCoalesceTimerID &+= 1
        steerCoalesceTimerTask?.cancel()
        steerCoalesceTimerTask = nil
        steeringCoalescer.cancel()
    }

    private func takePendingSteerCoalesceWithoutCancelling() -> (text: String, utteranceID: String?)? {
        steerCoalesceTimerID &+= 1
        steerCoalesceTimerTask?.cancel()
        steerCoalesceTimerTask = nil
        return steeringCoalescer.flush()
    }

    private func routeAdmittedSteering(_ text: String, uid: String) {
        cancelEarlyHandoffVerification()
        switch VoiceBrakeClassifier.classifyBrakeIntent(text) {
        case .brakeOnly:
            cancelSteerCoalesceTimerAndBuffer()
            brakeVoice(uid: uid, partial: false)

        case .brakeAndSteer(let reason, _):
            // Compound brake + correction (e.g. "别发，改成明天下午再发"):
            // Immediately revoke the old plan's commit permit AND route the full replacement goal to steering!
            cancelSteerCoalesceTimerAndBuffer()
            executionPermit.revoke()
            telemetry.logEvent("voice.brake_and_steer", fields: [
                "utterance_id": uid,
                "reason": reason,
            ])
            enqueueSteering(text, uid: uid)

        case .none:
            let now = monotonicNowProvider()
            let (bufferedText, shouldFlush) = steeringCoalescer.evaluate(text, utteranceID: uid, now: now)
            guard !bufferedText.isEmpty else { return }
            if shouldFlush {
                steerCoalesceTimerID &+= 1
                steerCoalesceTimerTask?.cancel()
                steerCoalesceTimerTask = nil
                if bufferedText != text {
                    telemetry.logEvent("voice.steer_coalesced", fields: [
                        "utterance_id": uid,
                        "merged_chars": bufferedText.count,
                    ])
                }
                enqueueSteering(bufferedText, uid: uid)
            } else {
                let remainingMs = max(10.0, steeringCoalescer.remainingWindowMs(now: now))
                armSteerCoalesceTimer(epoch: turnEpoch, fallbackUID: uid, delayMs: remainingMs)
            }
        }
    }

    private func armSteerCoalesceTimer(epoch: UInt64, fallbackUID: String, delayMs: Double) {
        steerCoalesceTimerID &+= 1
        let timerID = steerCoalesceTimerID
        steerCoalesceTimerTask?.cancel()
        let delayNs = UInt64(max(1.0, delayMs) * 1_000_000.0)
        steerCoalesceTimerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self else { return }
            guard self.steerCoalesceTimerID == timerID else { return }
            self.steerCoalesceTimerTask = nil
            guard !self.state.isMuted else {
                self.steeringCoalescer.cancel()
                return
            }
            guard let flushed = self.steeringCoalescer.flush() else { return }
            let resolvedUID = flushed.utteranceID ?? fallbackUID
            if self.turnEpoch == epoch && self.hasActiveTurn {
                self.enqueueSteering(flushed.text, uid: resolvedUID)
            } else if !self.hasActiveTurn && !self.isPromotingSpeculative {
                // Never silently drop an admitted user Final if the prior turn finished naturally.
                self.telemetry.logEvent("voice.steer_coalesce_handoff", fields: [
                    "utterance_id": resolvedUID,
                    "source": "timer_after_turn_complete",
                ])
                self.submitPrompt(flushed.text, source: "voice", speechOnset: nil, utteranceID: resolvedUID)
            }
        }
    }

    private func wireRealtimeEvents() async {
        await realtime.setContextualEventHandler { [weak self] event, generation, telemetryUtteranceID in
            Task { @MainActor [weak self] in
                self?.handleRealtimeEvent(
                    event,
                    responseGeneration: generation,
                    telemetryUtteranceID: telemetryUtteranceID
                )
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
        responseGeneration: UInt64?,
        prewarmedFrame: CapturedFrame? = nil,
        prewarmedFrameStreamSequence: UInt64? = nil,
        warmedSpeechStartFrame warmedCandidate: WarmedSpeechStartFrame? = nil
    ) async {
        defer {
            if activeTurnTaskID == taskID {
                activeTurnTask = nil
            }
        }
        // A local brake never waits for the network, but its cancellation must not hit the next request.
        await transportCancellation?.value
        guard !Task.isCancelled, epoch == turnEpoch else { return }

        do {
            await wireRealtimeEvents()
            if await !realtime.connected() {
                try await realtime.connect()
            }
            guard !Task.isCancelled, epoch == turnEpoch else { return }
            if source == "voice" {
                if blockVoiceTurnIfScreenLocked(stage: "run_user_turn", utteranceID: activeTurnRawVoiceUtteranceID) {
                    interruptInternal(playCue: false, physicalTakeover: false, discardSpeechHolds: true)
                    return
                }
            } else {
                // Reconcile/self-heal screen-lock notification latch BEFORE snapshotting `turnInvalidationGeneration`
                // so the first post-unlock text turn never self-invalidates its own fresh capture.
                _ = isScreenLockedNow()
            }

            let turnInvalidationGeneration = frameInvalidationGeneration
            var reusedWarmedScreenshot = false
            let frame: CapturedFrame?
            if let warmed = warmedCandidate {
                switch evaluateWarmedSpeechStartFrameForDirectReuse(warmed) {
                case .reuseDirectly(let reusableFrame):
                    setLatestFrame(reusableFrame)
                    frame = reusableFrame
                    reusedWarmedScreenshot = true
                case .verifyWithFreshCapture:
                    if let fresh = await captureLatestFrame(forceFresh: true) {
                        if warmed.isWithinTTL(now: wallClockNowProvider()),
                           warmed.frame.capturedAt >= lastExternalActionAt,
                           warmed.matchesUnchangedFrame(fresh) {
                            let reused = warmed.substitutingExactWarmedJPEG(into: fresh)
                            setLatestFrame(reused)
                            frame = reused
                            reusedWarmedScreenshot = true
                        } else {
                            frame = fresh
                            reusedWarmedScreenshot = false
                        }
                    } else {
                        frame = nil
                    }
                case .discardStale:
                    self.prewarmedFrame = nil
                    self.speechOnsetSnapshot = nil
                    frame = await captureLatestFrame(forceFresh: true)
                    reusedWarmedScreenshot = false
                }
            } else if let prewarmedFrame,
                      isPrewarmedFrameReusable(prewarmedFrame, streamSequence: prewarmedFrameStreamSequence) {
                setLatestFrame(prewarmedFrame)
                frame = prewarmedFrame
            } else {
                if prewarmedFrame != nil {
                    self.prewarmedFrame = nil
                    self.prewarmedFrameStreamSequence = nil
                    self.speechOnsetSnapshot = nil
                }
                frame = await captureLatestFrame(forceFresh: true)
            }
            guard !Task.isCancelled, epoch == turnEpoch else { return }
            if frameInvalidationGeneration != turnInvalidationGeneration {
                interruptInternal(playCue: false, physicalTakeover: false, discardSpeechHolds: true)
                return
            }
            if source == "voice", blockVoiceTurnIfScreenLocked(stage: "run_user_turn_post_capture", utteranceID: activeTurnRawVoiceUtteranceID) {
                interruptInternal(playCue: false, physicalTakeover: false, discardSpeechHolds: true)
                return
            }

            var inputScreenshotName: String? = nil
            if let frame {
                updateCoordinateSpace(from: frame)
                await syncTransportPictureGeometryIfNeeded(from: frame)
                guard !Task.isCancelled, epoch == turnEpoch else { return }
                lastFrameMonotonicSeconds = frame.capturedAtMonotonic
                modelObservedPictureTime = frame.capturedAtMonotonic
                commandExecutor.updatePictureTimestamp(modelObservedPictureTime)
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
                    action: "input",
                    round: 1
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

            let callCtx = telemetry.beginLLMRound()
            activeTurnRound = callCtx.round
            activeTurnCallID = callCtx.callID

            var wsFields: [String: Any] = [
                "chars": combinedUserMessage.count,
                "trigger": "initial",
                "reused_warmed_screenshot": reusedWarmedScreenshot,
            ]
            if let f = frame {
                wsFields["picture_w"] = f.geometry.imageWidth
                wsFields["picture_h"] = f.geometry.imageHeight
                wsFields["encoded_w"] = f.cgImage.width
                wsFields["encoded_h"] = f.cgImage.height
            }
            if let shot = inputScreenshotName {
                wsFields["screenshot"] = shot
            }
            telemetry.logWSEvent(
                direction: "out",
                eventType: "turn.input",
                fields: wsFields,
                round: callCtx.round,
                callID: callCtx.callID
            )

            turnPromptSentAt = CFAbsoluteTimeGetCurrent()
            responseInFlight = true
            state.phase = .thinking
            state.statusText = "思考中…"

            lastSentScreen = SleepScreenSnapshot(frame).map { (epoch, $0) }
            let images: [ScreenImageAttachment]
            if let jpeg = frame?.jpegData, !jpeg.isEmpty {
                images = [ScreenImageAttachment(jpegData: jpeg)]
            } else {
                images = []
            }
            try await realtime.sendUserText(
                combinedUserMessage,
                attachedImages: images,
                triggerResponse: true,
                responseGeneration: responseGeneration
            )
        } catch {
            guard !Task.isCancelled, epoch == turnEpoch else { return }
            failActiveTurn(error.localizedDescription, preserveYoungerActiveSpeech: true)
        }
    }

    // MARK: - Isolated Partial ASR Speculative Inference & Final Verification Gate

    private func currentActiveDisplayID(fallbackFrame: CapturedFrame? = nil) -> CGDirectDisplayID? {
        if let override = activeDisplayIDProviderForTesting {
            return override()
        }
        if let screen = ActiveDisplayResolver.currentActiveScreen(),
           let liveID = ActiveDisplayResolver.displayID(for: screen) {
            return liveID
        }
        if state.activeCapturedDisplayID != kCGNullDirectDisplay {
            return state.activeCapturedDisplayID
        }
        if let frameID = fallbackFrame?.geometry.displayID, frameID != kCGNullDirectDisplay {
            return frameID
        }
        if let latestID = latestFrame?.geometry.displayID, latestID != kCGNullDirectDisplay {
            return latestID
        }
        return nil
    }

    internal func currentFrontmostWindowID(forPID pid: pid_t) -> CGWindowID? {
        if let sendableOverride = liveWindowIDProbeForTesting {
            return sendableOverride(pid)
        }
        if let override = frontmostWindowIDProviderForTesting {
            return override(pid)
        }
        return SecureInputFocus.frontmostWindowID(forPID: pid)
    }

    /// Captures a read-only screenshot for speculative inference without mutating `latestFrame`,
    /// overlays, coordinate space, display coordinator state, or releasing held inputs.
    private func captureReadOnlySpeculativeFrame(targetDisplayID: CGDirectDisplayID?) async -> CapturedFrame? {
        let captureWidth = config.captureMaxWidth
        if let override = env.captureFrame {
            return await override(true)
        }
        if let overrideW = env.captureFrameWithWidth {
            return await overrideW(true, captureWidth)
        }
        return try? await ScreenCaptureManager.shared.captureFrame(
            fresh: true,
            maxWidth: captureWidth,
            targetDisplayID: targetDisplayID,
            encodeJPEG: true
        )
    }

    /// Pure read-only check verifying that `frame` matches the last synced picture geometry
    /// so speculative launches skip frames captured across an uncommitted display/resolution change
    /// (Tier-1 instructions stay immutable and never reset the server chain on geometry sync).
    private func isPictureGeometryCompatibleForSpeculation(_ frame: CapturedFrame) async -> Bool {
        let g = frame.geometry
        let w = max(1, g.imageWidth)
        let h = max(1, g.imageHeight)
        let ppp = (g.screenWidth / Double(w) * 100.0).rounded() / 100.0
        if let syncedW = lastSyncedPictureWidth,
           let syncedH = lastSyncedPictureHeight,
           let syncedPPP = lastSyncedPointsPerPixel {
            return syncedW == w && syncedH == h && abs(syncedPPP - ppp) < 0.01
        }
        return await realtime.matchesSyncedPictureGeometry(
            pictureWidth: w,
            pictureHeight: h,
            displayPointsPerPixel: ppp,
            cursorSpeedPreset: state.cursorSpeedPreset
        )
    }

    @discardableResult
    private func cancelSpeculativeSemanticVerification(
        closeChainIfPending: Bool = false
    ) -> PendingSpeculativeSemanticVerify? {
        speculativeSemanticVerifyGeneration &+= 1
        speculativeSemanticVerifyTask?.cancel()
        speculativeSemanticVerifyTask = nil
        let pending = pendingSpeculativeSemanticVerify
        pendingSpeculativeSemanticVerify = nil
        if closeChainIfPending, let cid = pending?.chainID {
            speechChainTracker.endChain(cid)
            let sidecar = cloudDecisionSidecar
            Task { await sidecar.endChain(cid) }
        }
        return pending
    }

    private func cancelSpeculativePromotionInFlight() {
        _ = cancelSpeculativeSemanticVerification(closeChainIfPending: true)
        speculativePromotionTaskID &+= 1
        speculativePromotionTask?.cancel()
        speculativePromotionTask = nil
        isPromotingSpeculative = false
        isReplayingPromotedSpeculative = false
        deferredPostPromoteEvents.removeAll()
    }

    private func logSpeculativeSkipped(reason: String, utteranceID: String?) {
        var fields: [String: Any] = [
            "reason": reason,
            "trigger_source": Self.speculativeTriggerSource,
            "request_dispatched": false,
        ]
        if let uid = (utteranceID?.isEmpty == false ? utteranceID : nil) ?? activeVoiceTelemetryUtteranceID,
           !uid.isEmpty {
            fields["utterance_id"] = uid
        }
        telemetry.logEvent("speculative.skipped", fields: fields)
    }

    private func resetSpeculativeMismatchBackoff() {
        speculativeMismatchStreak = 0
        speculativeMismatchCooldownUntil = nil
    }

    private func recordSpeculativeMiss(
        reason: String,
        utteranceID: String? = nil,
        requestDispatched: Bool,
        expectedEpoch: UInt64,
        mismatchKind: PartialASRStrictDiffKind? = nil,
        semanticResult: SemanticHandoffVerificationResult? = nil,
        terminalOutcome: ResponseOutcome? = nil
    ) {
        let resolvedUID = (utteranceID?.isEmpty == false ? utteranceID : nil) ?? activeVoiceTelemetryUtteranceID
        if expectedEpoch == turnEpoch {
            if reason == "text_mismatch" {
                // Phase 0B (TTFT-4.1): Pure streaming `tail_append` continuations MUST NOT trip the
                // 2-strike 35s cooldown breaker; only true lexical rewrites / contradictions count strikes.
                if mismatchKind != .tailAppend,
                   requestDispatched,
                   resolvedUID.map({ voiceUtteranceLedger.insert($0, .mismatchCounted) }) ?? true {
                    speculativeMismatchStreak += 1
                    if speculativeMismatchStreak >= 2 {
                        speculativeMismatchCooldownUntil = monotonicNowProvider() + ResponsesRateLimitGate.cooldownSeconds
                    }
                }
            } else if reason != "cancelled" {
                speculativeMismatchStreak = 0
            }
        }
        var fields: [String: Any] = [
            "hit": false,
            "reason": reason,
            "trigger_source": Self.speculativeTriggerSource,
            "request_dispatched": requestDispatched,
        ]
        if let mismatchKind {
            fields["speculative_mismatch_kind"] = mismatchKind.rawValue
        }
        if let semanticResult {
            fields["semantic_verifier_used"] = true
            fields["semantic_latency_ms"] = (semanticResult.latencyMs * 10.0).rounded() / 10.0
            fields["semantic_outcome"] = semanticResult.outcomeLabel
            if let prob = semanticResult.sameProbability {
                fields["semantic_same_prob"] = (prob * 10000.0).rounded() / 10000.0
            }
        }
        if let terminalOutcome {
            fields["terminal_outcome"] = terminalOutcome.telemetryStatus
            if let reasonDetail = terminalOutcome.reasonDetail, !reasonDetail.isEmpty {
                fields["terminal_outcome_reason"] = reasonDetail
            }
        }
        if let resolvedUID, !resolvedUID.isEmpty {
            fields["utterance_id"] = resolvedUID
        }
        telemetry.logEvent("speculative.outcome", fields: fields)
    }

    private func shouldSkipSpeculation(utteranceID: String?) -> Bool {
        if let until = speculativeMismatchCooldownUntil, monotonicNowProvider() >= until {
            resetSpeculativeMismatchBackoff()
        }
        let localReason: String? = speculativeMismatchCooldownUntil == nil ? nil : "text_mismatch_cooldown"
        guard let reason = realtime.speculativeSkipReason ?? localReason else { return false }
        logSpeculativeSkipped(reason: reason, utteranceID: utteranceID)
        return true
    }

    private func discardPendingSpeculative(
        reason: String?,
        mismatchKind: PartialASRStrictDiffKind? = nil,
        semanticResult: SemanticHandoffVerificationResult? = nil
    ) {
        guard let pending = pendingSpeculativeTurn else { return }
        pendingSpeculativeTurn = nil
        let requestDispatched = pending.attempt.cancelAndQueryDispatched()
        switch pending.launchState {
        case .launching(let task):
            task.cancel()
        case .active(let id):
            let transport = realtime
            Task { await transport.discardSpeculativeResponse(id: id) }
        case .failed:
            break
        case .skipped:
            return
        }
        if let reason {
            recordSpeculativeMiss(
                reason: reason,
                utteranceID: pending.telemetryUtteranceID,
                requestDispatched: requestDispatched,
                expectedEpoch: pending.turnEpoch,
                mismatchKind: mismatchKind,
                semanticResult: semanticResult
            )
        }
    }

    private func isSpeechOnsetMatchingLiveContext(
        _ onset: SpeechOnsetSnapshot?,
        front: AppIdentity,
        windowID: CGWindowID?,
        displayID: CGDirectDisplayID?
    ) -> Bool {
        guard let onset,
              onset.onsetAppPID == front.pid,
              let onsetWindowID = onset.onsetWindowID,
              let liveWindowID = windowID,
              onsetWindowID == liveWindowID,
              let onsetDisplayID = onset.onsetDisplayID,
              let liveDisplayID = displayID,
              onsetDisplayID != 0,
              liveDisplayID != 0,
              onsetDisplayID == liveDisplayID else {
            return false
        }
        if let frameDisplayID = onset.prewarmedFrame?.geometry.displayID,
           frameDisplayID != liveDisplayID {
            return false
        }
        return true
    }

    private func maybeLaunchSpeculativeInference(
        partialText: String,
        utteranceMetrics: SpeechUtteranceMetrics?,
        telemetryUtteranceID: String? = nil
    ) {
        guard config.speculativePartialASREnabled,
              realtime.supportsSpeculativeResponses,
              !hasActiveTurn,
              !isPromotingSpeculative,
              (state.isVoiceActive || isVoiceLiveActive),
              !state.isMuted else {
            return
        }
        guard awaitingVoiceUtteranceFinal else { return }

        let resolvedUID = (telemetryUtteranceID?.isEmpty == false ? telemetryUtteranceID : nil)
            ?? activeVoiceTelemetryUtteranceID

        // Never launch speculative inference or reuse pre-lock frames while macOS screen is locked (Issue #102).
        if isScreenLockedNow() {
            invalidateCachedFramesForScreenLock()
            logSpeculativeSkipped(reason: "screen_locked", utteranceID: resolvedUID)
            return
        }

        // Capture the authoritative commit-time context snapshot first and fail-closed invalidate
        // any drifted/unverifiable `speechOnsetSnapshot` BEFORE skip checks so neither speculation
        // nor any subsequent formal fallback can reuse a stale prewarmed screenshot from an old app/window.
        let front = currentFrontmostIdentity()
        let frontWindowID = currentFrontmostWindowID(forPID: front.pid)
        let liveDisplayID = currentActiveDisplayID()
        let onsetMatchesCommitContext = isSpeechOnsetMatchingLiveContext(
            speechOnsetSnapshot,
            front: front,
            windowID: frontWindowID,
            displayID: liveDisplayID
        )
        if speechOnsetSnapshot != nil && !onsetMatchesCommitContext {
            invalidatePrewarmedFrames()
        }

        // TTFT-4.1 (One Commit, One Bet): enforce at most one speculative launch per utterance commit.
        if let uid = resolvedUID, voiceUtteranceLedger.contains(uid, .speculated) {
            logSpeculativeSkipped(reason: "duplicate_utterance", utteranceID: uid)
            return
        }

        // Never fire speculative inference when Decision already dispatched an early planner turn
        // or while an async semantic verification is in flight (atomic mutual exclusion per chain).
        if activeEarlyPlannerTurn != nil
            || earlyHandoffVerifyTask != nil
            || speculativeSemanticVerifyTask != nil
            || speechChainTracker.activeChain?.earlyPlannerDispatched == true {
            logSpeculativeSkipped(reason: "early_planner_dispatched", utteranceID: resolvedUID)
            return
        }

        // Always honor Push-to-Talk mode independently of `speakerAdmissionMode`, strictly using onset-bound PTT state.
        if state.voiceInteractionMode == .pushToTalk {
            let onsetHeld = resolvedUID.flatMap { pttActiveAtSpeechStartByUID[$0] } ?? false
            if !onsetHeld && !VoiceAdmissionPolicy.isUrgentBrakePhrase(partialText) {
                logSpeculativeSkipped(reason: "push_to_talk_not_held", utteranceID: resolvedUID)
                return
            }
        }

        // In active speaker admission mode, avoid firing speculative LLM calls for non-addressed
        // meeting discussion or turns requiring recent ambient Tier-2 context.
        if config.speakerAdmissionMode == .active {
            let mode = state.voiceInteractionMode
            if mode == .meetingAssist
                && !VoiceAdmissionPolicy.isUrgentBrakePhrase(partialText)
                && !VoiceAdmissionPolicy.containsWakeWord(partialText)
                && !VoiceAdmissionPolicy.hasDesktopCommandIntent(partialText) {
                logSpeculativeSkipped(reason: "meeting_assist_unaddressed", utteranceID: resolvedUID)
                return
            }
            if !recentAmbientBuffer.activeEntries(now: monotonicNowProvider()).isEmpty {
                logSpeculativeSkipped(reason: "recent_ambient_context_present", utteranceID: resolvedUID)
                return
            }
        }

        // Skip speculation during unstable multi-display transitions so speculative capture never
        // races with display switches or triggers side-effecting `.release`.
        let fence = multiDisplayCoordinator.snapshot()
        if fence.holdingDisplaySwitchFrames || fence.isPeekingDisplay {
            logSpeculativeSkipped(reason: "display_transition", utteranceID: resolvedUID)
            return
        }

        let trimmed = partialText.trimmingCharacters(in: .whitespacesAndNewlines)
        let strictKey = PartialASRShadowEvaluator.strictPromotionKey(trimmed)
        guard !trimmed.isEmpty, !strictKey.isEmpty else { return }
        guard !ActiveTurnBargeInGuard.isExplicitCancelOrStopUtterance(trimmed) else { return }

        let minPeakRMS = config.vadMinUtterancePeakRMS
        if let metrics = utteranceMetrics, minPeakRMS > 0.0, metrics.peakRMS < minPeakRMS {
            return
        }

        if let existing = pendingSpeculativeTurn {
            if existing.telemetryUtteranceID == resolvedUID {
                logSpeculativeSkipped(reason: "duplicate_utterance", utteranceID: resolvedUID)
                return
            }
            discardPendingSpeculative(reason: "cancelled")
        }
        guard !shouldSkipSpeculation(utteranceID: resolvedUID) else { return }

        if let uid = resolvedUID {
            voiceUtteranceLedger.insert(uid, .speculated)
        }

        let token = UUID()
        let attempt = SpeculativeAttemptState()
        let snapshotEpoch = turnEpoch
        let reusableOnset: SpeechOnsetSnapshot? = onsetMatchesCommitContext ? speechOnsetSnapshot : nil
        let initialDisplayID = (liveDisplayID != nil && liveDisplayID != 0)
            ? liveDisplayID
            : reusableOnset?.prewarmedFrame?.geometry.displayID
        let snapshotMemoryRevision = memoryRevision
        let launchedAtMonotonic = monotonicNowProvider()
        let launchedAtWall = CFAbsoluteTimeGetCurrent()

        let fragments = speculativeFragmentSnapshot()
        let launchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runSpeculativeLaunch(
                token: token,
                attempt: attempt,
                partialText: fragments.promptWithRetainedFragments(latestVoice: trimmed),
                telemetryUtteranceID: resolvedUID,
                snapshotEpoch: snapshotEpoch,
                targetApp: front,
                reusableOnset: reusableOnset,
                targetDisplayID: initialDisplayID
            )
        }

        pendingSpeculativeTurn = PendingSpeculativeTurn(
            token: token,
            partialText: trimmed,
            fragments: fragments,
            attempt: attempt,
            onsetMatchesCommitContext: onsetMatchesCommitContext,
            turnEpoch: snapshotEpoch,
            frontmostPID: front.pid,
            frontmostWindowID: frontWindowID,
            displayID: initialDisplayID,
            memoryRevision: snapshotMemoryRevision,
            targetApp: front,
            speechOnset: reusableOnset,
            telemetryUtteranceID: resolvedUID,
            launchedAtMonotonic: launchedAtMonotonic,
            launchedAtWall: launchedAtWall,
            frame: nil,
            peekedDisplayNoticeCount: 0,
            peekedIncludedDisplayRecovery: false,
            peekedMemoryNoticeCount: 0,
            peekedInterruptedActionSummary: nil,
            launchState: .launching(task: launchTask)
        )
    }

    private func runSpeculativeLaunch(
        token: UUID,
        attempt: SpeculativeAttemptState,
        partialText: String,
        telemetryUtteranceID: String?,
        snapshotEpoch: UInt64,
        targetApp: AppIdentity,
        reusableOnset: SpeechOnsetSnapshot?,
        targetDisplayID: CGDirectDisplayID?
    ) async {
        func isStillValid() -> Bool {
            !Task.isCancelled
                && !attempt.isCancelled
                && pendingSpeculativeTurn?.token == token
                && turnEpoch == snapshotEpoch
                && !hasActiveTurn
                && !state.isMuted
        }

        await transportCancellation?.value
        guard isStillValid() else { return }
        await wireRealtimeEvents()
        if await !realtime.connected() {
            do {
                try await realtime.connect()
            } catch {
                if pendingSpeculativeTurn?.token == token {
                    pendingSpeculativeTurn?.launchState = .failed(reason: "speculative_failed")
                }
                return
            }
        }
        guard isStillValid() else { return }

        // Pure read-only frame resolution bound strictly to the validated commit-time context:
        // require valid non-zero displayID match and verified window/app identity to reuse prewarmed frames;
        // otherwise fail closed with a fresh read-only capture.
        let resolvedFrame: CapturedFrame?
        var reusedWarmedScreenshot = false
        let candidatePrewarmed: CapturedFrame?
        let candidatePrewarmedSequence: UInt64?
        if let onset = reusableOnset,
           let prewarmed = onset.prewarmedFrame,
           prewarmed.capturedAt >= lastExternalActionAt,
           let expectedDisplay = targetDisplayID,
           expectedDisplay != 0,
           prewarmed.geometry.displayID == expectedDisplay {
            candidatePrewarmed = prewarmed
            candidatePrewarmedSequence = onset.prewarmedFrameStreamSequence
        } else if reusableOnset != nil,
                  let onsetTask = speechOnsetTask,
                  let awaitedFrame = await onsetTask.value,
                  awaitedFrame.capturedAt >= lastExternalActionAt,
                  let expectedDisplay = targetDisplayID,
                  expectedDisplay != 0,
                  awaitedFrame.geometry.displayID == expectedDisplay {
            guard isStillValid() else { return }
            candidatePrewarmed = awaitedFrame
            candidatePrewarmedSequence = self.speechOnsetSnapshot?.prewarmedFrameStreamSequence ?? self.prewarmedFrameStreamSequence
        } else {
            candidatePrewarmed = nil
            candidatePrewarmedSequence = nil
        }

        let warmedCandidate = warmedSpeechStartFrame
        let effectiveTargetDisplayID: CGDirectDisplayID? = state.singleDisplayMode
            ? (state.selectedDisplayID ?? targetDisplayID)
            : targetDisplayID
        if let warmed = warmedCandidate,
           let expectedDisplay = targetDisplayID,
           expectedDisplay != 0,
           warmed.displayID == expectedDisplay {
            switch evaluateWarmedSpeechStartFrameForDirectReuse(warmed) {
            case .reuseDirectly(let reusableFrame):
                resolvedFrame = reusableFrame
                reusedWarmedScreenshot = true
            case .verifyWithFreshCapture:
                if let fresh = await captureReadOnlySpeculativeFrame(targetDisplayID: effectiveTargetDisplayID) {
                    if warmed.isWithinTTL(now: wallClockNowProvider()),
                       warmed.frame.capturedAt >= lastExternalActionAt,
                       warmed.matchesUnchangedFrame(fresh) {
                        resolvedFrame = warmed.substitutingExactWarmedJPEG(into: fresh)
                        reusedWarmedScreenshot = true
                    } else {
                        resolvedFrame = fresh
                    }
                } else {
                    resolvedFrame = nil
                }
            case .discardStale:
                resolvedFrame = await captureReadOnlySpeculativeFrame(targetDisplayID: effectiveTargetDisplayID)
            }
        } else if let candidatePrewarmed,
                  isPrewarmedFrameReusable(candidatePrewarmed, streamSequence: candidatePrewarmedSequence) {
            resolvedFrame = candidatePrewarmed
        } else {
            resolvedFrame = await captureReadOnlySpeculativeFrame(targetDisplayID: effectiveTargetDisplayID)
        }
        guard isStillValid() else { return }

        // Abort before dispatching HTTP if focus/window/display/memory drifted during frame capture,
        // and invalidate stale onset immediately so subsequent formal fallback captures fresh.
        if let pending = pendingSpeculativeTurn,
           let driftReason = verifySpeculativeContextInvariants(pending) {
            invalidatePrewarmedFrames()
            pendingSpeculativeTurn?.launchState = .failed(reason: driftReason)
            return
        }

        if let frame = resolvedFrame {
            let geometryCompatible = await isPictureGeometryCompatibleForSpeculation(frame)
            guard isStillValid() else { return }
            if !geometryCompatible {
                if let pending = pendingSpeculativeTurn, verifySpeculativeContextInvariants(pending) != nil {
                    invalidatePrewarmedFrames()
                }
                logSpeculativeSkipped(reason: "geometry_changed", utteranceID: telemetryUtteranceID)
                if pendingSpeculativeTurn?.token == token {
                    pendingSpeculativeTurn?.launchState = .skipped
                    pendingSpeculativeTurn = nil
                }
                return
            }
            if pendingSpeculativeTurn?.displayID == nil {
                pendingSpeculativeTurn?.displayID = currentActiveDisplayID(fallbackFrame: frame)
            }
        }

        guard !shouldSkipSpeculation(utteranceID: telemetryUtteranceID) else {
            if let pending = pendingSpeculativeTurn, verifySpeculativeContextInvariants(pending) != nil {
                invalidatePrewarmedFrames()
            }
            pendingSpeculativeTurn = nil
            return
        }
        let peekedDisplay = peekDisplayChangeNotice()
        let peekedMemory = peekMemoryUpdateNotices()
        let peekedInterrupted = peekInterruptedActionSummary()
        let peekedUserClearNotice = peekUserClearedAnnotationsNotice()
        let tier2Header = buildTier2TurnHeader(
            confirmedCommands: [],
            errorDiagnostics: [],
            inputSource: "voice",
            interruptedActionsSummary: peekedInterrupted,
            targetAppOverride: targetApp,
            frameOverride: resolvedFrame,
            consumePendingNotices: false
        )
        let combinedUserMessage = """
        \(tier2Header)

        User request:
        \(partialText)
        """

        guard isStillValid() else { return }
        pendingSpeculativeTurn?.frame = resolvedFrame
        pendingSpeculativeTurn?.reusedWarmedScreenshot = reusedWarmedScreenshot
        pendingSpeculativeTurn?.peekedDisplayNoticeCount = peekedDisplay.pendingCount
        pendingSpeculativeTurn?.peekedIncludedDisplayRecovery = peekedDisplay.includedRecovery
        pendingSpeculativeTurn?.peekedMemoryNoticeCount = peekedMemory.count
        pendingSpeculativeTurn?.peekedInterruptedActionSummary = peekedInterrupted
        pendingSpeculativeTurn?.peekedVisualSummary = pendingVisualSummary
        pendingSpeculativeTurn?.peekedUserClearedAnnotationsNotice = peekedUserClearNotice

        let attachedImages = resolvedFrame
            .flatMap { $0.jpegData.isEmpty ? nil : [ScreenImageAttachment(jpegData: $0.jpegData)] } ?? []
        let handleID = await realtime.startSpeculativeResponse(
            combinedUserMessage,
            attachedImages: attachedImages,
            utteranceID: telemetryUtteranceID,
            attempt: attempt
        )
        guard let handleID else {
            if pendingSpeculativeTurn?.token == token {
                if realtime.speculativeSkipReason != nil {
                    pendingSpeculativeTurn?.launchState = .skipped
                    pendingSpeculativeTurn = nil
                } else {
                    pendingSpeculativeTurn?.launchState = .failed(reason: "speculative_failed")
                }
            }
            return
        }
        guard isStillValid() else {
            _ = attempt.cancelAndQueryDispatched()
            await realtime.discardSpeculativeResponse(id: handleID)
            return
        }
        pendingSpeculativeTurn?.launchState = .active(id: handleID)
    }

    // Value semantics: never consume or extend the live buffer on a speculative path.
    // Use the live activity anchor for expiry, but a refresh alone doesn't change the prompt.
    private func speculativeFragmentSnapshot(at now: TimeInterval? = nil) -> UnactedVoiceFragmentBuffer {
        guard hasDeferredPreemptedVoiceFragments else { return .init() }
        var snapshot = unactedVoiceBuffer
        snapshot.pruneExpired(now: now ?? monotonicNowProvider())
        return snapshot
    }

    /// Rechecked before dispatch, on Final, and on both sides of transport promotion.
    private func verifySpeculativeContextInvariants(
        _ pending: PendingSpeculativeTurn, at now: CFAbsoluteTime? = nil
    ) -> String? {
        let liveFront = currentFrontmostIdentity()
        if liveFront.pid != pending.frontmostPID {
            return "frontmost_changed"
        }
        if currentFrontmostWindowID(forPID: liveFront.pid) != pending.frontmostWindowID {
            return "window_changed"
        }
        if let expectedDisplayID = pending.displayID,
           let liveDisplayID = currentActiveDisplayID(),
           liveDisplayID != expectedDisplayID {
            return "display_changed"
        }
        if memoryRevision != pending.memoryRevision {
            return "memory_changed"
        }
        if pending.fragments.entries != speculativeFragmentSnapshot(at: now).entries {
            return "deferred_fragments_changed"
        }
        return nil
    }

    private enum WarmedFrameDirectReuseDecision {
        case reuseDirectly(CapturedFrame)
        case verifyWithFreshCapture
        case discardStale
    }

    private func liveStreamThumbnailSample(
        for displayID: CGDirectDisplayID?
    ) -> ScreenCaptureManager.StreamThumbnailSample? {
        if let provider = liveStreamThumbnailSampleProvider {
            return provider(displayID)
        }
        let hasTestCaptureOverride = (env.captureFrame != nil || env.captureFrameWithWidth != nil)
        guard !hasTestCaptureOverride else { return nil }
        return ScreenCaptureManager.shared.latestStreamThumbnailSample(
            for: displayID,
            maxAgeSeconds: 2.0
        )
    }

    private func recentStreamThumbnails(
        for displayID: CGDirectDisplayID?
    ) -> [ScreenCaptureManager.StreamThumbnailSample] {
        if let provider = recentStreamThumbnailsProvider {
            return provider(displayID)
        }
        let hasTestCaptureOverride = (env.captureFrame != nil || env.captureFrameWithWidth != nil)
        guard !hasTestCaptureOverride else { return [] }
        return ScreenCaptureManager.shared.recentStreamThumbnails(
            for: displayID,
            maxAgeSeconds: 0.6
        )
    }

    internal nonisolated static func isDesktopStaticFromRecentThumbnails(
        _ samples: [ScreenCaptureManager.StreamThumbnailSample],
        now: CFAbsoluteTime,
        motionWindowSeconds: TimeInterval = 0.45,
        maxBlockMADThreshold: Double = WarmedSpeechStartFrame.staticFrameMaxBlockMADThreshold
    ) -> Bool {
        guard samples.count >= 2 else { return true }
        let recent = samples.filter { (now - $0.timestamp) <= motionWindowSeconds }
        guard recent.count >= 2 else { return true }
        for idx in 1..<recent.count {
            let prev = recent[idx - 1]
            let curr = recent[idx]
            guard prev.thumbnail.count == curr.thumbnail.count, !prev.thumbnail.isEmpty else {
                continue
            }
            let blockMAD = ScreenCaptureManager.thumbnailMaxBlockMAD(prev.thumbnail, curr.thumbnail)
            if blockMAD >= maxBlockMADThreshold {
                // Allow 1px menu-bar/cursor micro-flicker under the default static threshold while
                // still skipping on genuine scrolling, typing, spinners, or window transitions.
                if maxBlockMADThreshold == WarmedSpeechStartFrame.staticFrameMaxBlockMADThreshold,
                   WarmedSpeechStartFrame.isMicroFlickerStatic(prev.thumbnail, curr.thumbnail) {
                    continue
                }
                return false
            }
        }
        return true
    }

    private func isPrewarmedFrameReusable(
        _ prewarmed: CapturedFrame,
        streamSequence: UInt64?
    ) -> Bool {
        let now = wallClockNowProvider()
        let age = now - prewarmed.capturedAt
        guard age >= 0 && age <= WarmedSpeechStartFrame.defaultTTLSeconds else {
            return false
        }
        guard prewarmed.capturedAt >= lastExternalActionAt else {
            return false
        }
        let hasTestCaptureOverride = (env.captureFrame != nil || env.captureFrameWithWidth != nil)
        guard let liveSample = liveStreamThumbnailSample(for: prewarmed.geometry.displayID) else {
            // In production without a live SCStream sample, fail closed and capture fresh.
            // Keep TTL-validated single-capture reuse only for synthetic test capture hooks
            // that do not install a stream sample provider.
            return hasTestCaptureOverride && liveStreamThumbnailSampleProvider == nil
        }
        // Strictly require exact zero-damage SCStream sequence equality whenever a live stream
        // sample exists — NEVER fall back to coarse thumbnail MAD when `streamSequence` is nil
        // (e.g. micro-flicker visual KV warmup in-flight or cold-start capture) or advanced.
        guard let boundSequence = streamSequence,
              liveSample.displayID == prewarmed.geometry.displayID,
              liveSample.sequence == boundSequence else {
            return false
        }
        return true
    }

    private func evaluateWarmedSpeechStartFrameForDirectReuse(
        _ warmed: WarmedSpeechStartFrame
    ) -> WarmedFrameDirectReuseDecision {
        let now = wallClockNowProvider()
        guard warmed.isWithinTTL(now: now) else {
            return .discardStale
        }
        guard warmed.frame.capturedAt >= lastExternalActionAt else {
            return .discardStale
        }
        if let onsetActive = warmed.onsetActiveDisplayID,
           let liveActive = currentActiveDisplayID(),
           onsetActive != 0, liveActive != 0,
           onsetActive != liveActive {
            return .discardStale
        }
        if let physicalProvider = physicalCursorDisplayProvider {
            let livePhysical = physicalProvider()
            if livePhysical != 0, warmed.displayID != 0, livePhysical != warmed.displayID {
                return .discardStale
            }
        }
        if state.activeCapturedDisplayID != kCGNullDirectDisplay,
           warmed.displayID != kCGNullDirectDisplay,
           state.activeCapturedDisplayID != warmed.displayID {
            return .discardStale
        }
        let liveFront = currentFrontmostIdentity()
        if liveFront.pid != warmed.onsetFrontmostPID {
            return .discardStale
        }
        if currentFrontmostWindowID(forPID: liveFront.pid) != warmed.onsetFrontmostWindowID {
            return .discardStale
        }

        // Direct reuse without a fresh capture is permitted ONLY when a live SCStream sample on the
        // exact same display proves zero WindowServer damage frames arrived since BEFORE capture.
        // Whenever the stream sample is unavailable or sequence advanced, fail closed and verify
        // exact full-resolution pixel identity against a fresh capture.
        if let liveSample = liveStreamThumbnailSample(for: warmed.displayID),
           let warmedSeq = warmed.streamSequence,
           liveSample.displayID == warmed.displayID,
           liveSample.sequence == warmedSeq {
            return .reuseDirectly(warmed.frame)
        }
        return .verifyWithFreshCapture
    }

    private func logSessionVisualKVWarmupSkipped(_ reason: String) {
        telemetry.logEvent("responses.visual_kv_warmup_done", fields: [
            "status_code": 0,
            "elapsed_ms": 0,
            "input_tokens": 0,
            "cached_tokens": 0,
            "output_tokens": 0,
            "skipped_reason": reason
        ])
    }

    private func maybeLaunchSpeechStartVisualKVWarmup(
        frame: CapturedFrame,
        captureStartedWall: CFAbsoluteTime,
        preCaptureStreamSample: ScreenCaptureManager.StreamThumbnailSample?,
        onsetActiveDisplayID: CGDirectDisplayID?,
        onsetFrontmostPID: pid_t,
        onsetFrontmostWindowID: CGWindowID?,
        onsetEpoch: UInt64,
        onsetInvalidationGeneration: UInt64
    ) async {
        guard config.visualKVWarmupEnabled else {
            clearWarmedSpeechStartFrame()
            logSessionVisualKVWarmupSkipped("disabled")
            return
        }
        guard !frame.jpegData.isEmpty else { return }
        guard voiceUtteranceActive,
              !awaitingVoiceUtteranceFinal,
              pendingSpeculativeTurn == nil,
              !hasActiveTurn,
              !isPromotingSpeculative,
              turnEpoch == onsetEpoch else {
            if hasActiveTurn || isPromotingSpeculative {
                logSessionVisualKVWarmupSkipped("active_turn")
            }
            return
        }

        let nowWall = wallClockNowProvider()
        let recentSamples = recentStreamThumbnails(for: frame.geometry.displayID)
        guard Self.isDesktopStaticFromRecentThumbnails(recentSamples, now: nowWall) else {
            clearWarmedSpeechStartFrame()
            logSessionVisualKVWarmupSkipped("screen_moving")
            return
        }

        // Preserve an already-warmed (or currently warming) static speech-start screenshot across
        // rapid VAD flickers ONLY when the full-resolution pixels are exact matches within TTL,
        // without ever advancing the original capturedAt or streamSequence.
        if let existing = warmedSpeechStartFrame,
           existing.isWithinTTL(now: nowWall),
           existing.frame.capturedAt >= lastExternalActionAt,
           existing.onsetActiveDisplayID == onsetActiveDisplayID,
           existing.onsetFrontmostPID == onsetFrontmostPID,
           existing.onsetFrontmostWindowID == onsetFrontmostWindowID,
           existing.matchesUnchangedFrame(frame) {
            let preservedFrame = existing.substitutingExactWarmedJPEG(into: frame)
            self.prewarmedFrame = preservedFrame
            self.prewarmedFrameStreamSequence = existing.streamSequence
            if let snap = self.speechOnsetSnapshot,
               snap.onsetAppPID == onsetFrontmostPID, snap.onsetWindowID == onsetFrontmostWindowID {
                self.speechOnsetSnapshot = snap.withPrewarmedFrame(preservedFrame, streamSequence: existing.streamSequence)
            }
            logSessionVisualKVWarmupSkipped("already_warm")
            return
        }
        if let inFlight = inFlightVisualWarmupFrame,
           visualKVWarmupTask != nil,
           inFlight.isWithinTTL(now: nowWall),
           inFlight.frame.capturedAt >= lastExternalActionAt,
           inFlight.onsetActiveDisplayID == onsetActiveDisplayID,
           inFlight.onsetFrontmostPID == onsetFrontmostPID,
           inFlight.onsetFrontmostWindowID == onsetFrontmostWindowID,
           inFlight.matchesUnchangedFrame(frame) {
            let preservedFrame = inFlight.substitutingExactWarmedJPEG(into: frame)
            self.prewarmedFrame = preservedFrame
            self.prewarmedFrameStreamSequence = inFlight.streamSequence
            if let snap = self.speechOnsetSnapshot,
               snap.onsetAppPID == onsetFrontmostPID, snap.onsetWindowID == onsetFrontmostWindowID {
                self.speechOnsetSnapshot = snap.withPrewarmedFrame(preservedFrame, streamSequence: inFlight.streamSequence)
            }
            logSessionVisualKVWarmupSkipped("in_flight")
            return
        }

        // Before Turn 1 has synced geometry, synchronize once so visual warmup and `t001-r01` share
        // byte-for-byte identical Tier-1 instructions. After Turn 1, keep geometry checks strictly
        // read-only so an uncommitted speech onset never mutates instructions or resets the server chain.
        if lastSyncedPictureWidth == nil {
            await syncTransportPictureGeometryIfNeeded(from: frame)
        } else {
            let compatible = await isPictureGeometryCompatibleForSpeculation(frame)
            if !compatible {
                clearWarmedSpeechStartFrame()
                logSessionVisualKVWarmupSkipped("geometry_changed")
                return
            }
        }
        guard !Task.isCancelled,
              !isScreenLockedNow(),
              frameInvalidationGeneration == onsetInvalidationGeneration,
              turnEpoch == onsetEpoch,
              voiceUtteranceActive,
              !awaitingVoiceUtteranceFinal,
              pendingSpeculativeTurn == nil,
              !hasActiveTurn,
              !isPromotingSpeculative else {
            return
        }

        // Bind a stream sequence ONLY if the pre-capture sequence on this exact display remained
        // unchanged through capture and geometry sync — never bind an older frame to a newer sequence.
        // If `SCStream.sequence` advanced due to tiny menu-bar/clock/cursor micro-flicker while the
        // desktop itself remained visually static (`globalMAD <= 1.5` and `maxBlockMAD <= 4.0`),
        // STILL warm the frame with `streamSequence: nil` so reuse goes through `.verifyWithFreshCapture`
        // + exact full-resolution `pixelHashHex` / JPEG SHA-256 verification (0% stale-frame risk).
        let postCaptureStreamSample = liveStreamThumbnailSample(for: frame.geometry.displayID)
        let boundStreamSequence: UInt64?
        if let pre = preCaptureStreamSample,
           let post = postCaptureStreamSample,
           pre.displayID == frame.geometry.displayID,
           post.displayID == frame.geometry.displayID {
            if pre.sequence == post.sequence {
                boundStreamSequence = pre.sequence
            } else if post.sequence > pre.sequence,
                      WarmedSpeechStartFrame.isMicroFlickerStatic(pre.thumbnail, post.thumbnail) {
                boundStreamSequence = nil
            } else {
                clearWarmedSpeechStartFrame()
                logSessionVisualKVWarmupSkipped("screen_moving")
                return
            }
        } else {
            boundStreamSequence = nil
        }

        let warmed = WarmedSpeechStartFrame(
            frame: frame,
            onsetActiveDisplayID: onsetActiveDisplayID,
            onsetFrontmostPID: onsetFrontmostPID,
            onsetFrontmostWindowID: onsetFrontmostWindowID,
            streamSequence: boundStreamSequence,
            capturedAt: captureStartedWall
        )
        // Screen changed relative to any earlier warmed screenshot; clear stale warmed state before
        // starting the new out-of-band warmup and promote only once the warmup succeeds.
        warmedSpeechStartFrame = nil
        inFlightVisualWarmupFrame = warmed
        visualKVWarmupTask?.cancel()
        let transport = realtime
        let jpegData = warmed.jpegData
        let frameHash = warmed.frameHash
        visualKVWarmupTask = Task { @MainActor [weak self] in
            guard let self,
                  !Task.isCancelled,
                  self.turnEpoch == onsetEpoch,
                  self.voiceUtteranceActive,
                  !self.awaitingVoiceUtteranceFinal,
                  self.pendingSpeculativeTurn == nil,
                  !self.hasActiveTurn,
                  !self.isPromotingSpeculative else {
                return
            }
            let outcome = await transport.prewarmVisualKVCache(jpegData: jpegData, frameHash: frameHash)
            guard !Task.isCancelled,
                  self.inFlightVisualWarmupFrame?.frameHash == frameHash else {
                return
            }
            self.inFlightVisualWarmupFrame = nil
            self.visualKVWarmupTask = nil
            guard !self.isScreenLockedNow(),
                  self.frameInvalidationGeneration == onsetInvalidationGeneration,
                  self.turnEpoch == onsetEpoch,
                  !self.hasActiveTurn,
                  !self.isPromotingSpeculative else {
                return
            }
            switch outcome {
            case .warmed, .skippedCooldown, .coalescedInFlight:
                self.warmedSpeechStartFrame = warmed
            case .skippedDisabled, .skippedXCTest, .skippedFlickerCooldown,
                 .skippedRealTurnCompleted, .skippedActiveTurn, .rateLimited,
                 .cancelled, .disconnected, .failed:
                break
            }
        }
    }

    private func startSpeechOnsetPrewarm(overwriteSnapshot: Bool) {
        guard !isScreenLockedNow() else {
            invalidateCachedFramesForScreenLock()
            return
        }
        let front = currentFrontmostIdentity()
        let frontWindowID = currentFrontmostWindowID(forPID: front.pid)
        let onsetDisplayID = currentActiveDisplayID()
        if overwriteSnapshot || speechOnsetSnapshot == nil {
            speechOnsetSnapshot = SpeechOnsetSnapshot(
                onsetAppPID: front.pid, onsetAppName: front.name, onsetBundleID: front.bundleID,
                onsetWindowID: frontWindowID, onsetDisplayID: onsetDisplayID
            )
        }
        let startedAt = CFAbsoluteTimeGetCurrent()
        let captureStartedWall = wallClockNowProvider()
        let preCaptureStreamSample = liveStreamThumbnailSample(for: onsetDisplayID ?? currentTargetDisplayIDForStream())
        let onsetInvalidationGeneration = frameInvalidationGeneration
        let onsetEpoch = turnEpoch
        speechOnsetTask?.cancel()
        speechOnsetTask = Task { @MainActor [weak self] in
            guard let self else { return nil }
            let frame = await self.captureLatestFrame(forceFresh: true)
            guard !Task.isCancelled,
                  !self.isScreenLockedNow(),
                  self.frameInvalidationGeneration == onsetInvalidationGeneration,
                  self.turnEpoch == onsetEpoch,
                  !self.hasActiveTurn,
                  !self.isPromotingSpeculative,
                  startedAt >= self.lastExternalActionAt else { return nil }
            let liveFront = self.currentFrontmostIdentity()
            guard liveFront.pid == front.pid,
                  self.currentFrontmostWindowID(forPID: liveFront.pid) == frontWindowID,
                  (onsetDisplayID == nil || self.currentActiveDisplayID() == onsetDisplayID) else {
                return nil
            }
            let postCaptureStreamSample = frame.flatMap { self.liveStreamThumbnailSample(for: $0.geometry.displayID) }
            let prewarmedSeq: UInt64? = {
                guard let frame,
                      let pre = preCaptureStreamSample,
                      let post = postCaptureStreamSample,
                      pre.displayID == frame.geometry.displayID,
                      post.displayID == frame.geometry.displayID,
                      pre.sequence == post.sequence else {
                    return nil
                }
                return pre.sequence
            }()
            self.prewarmedFrame = frame
            self.prewarmedFrameStreamSequence = prewarmedSeq
            if let snap = self.speechOnsetSnapshot,
               snap.onsetAppPID == front.pid, snap.onsetWindowID == frontWindowID {
                self.speechOnsetSnapshot = snap.withPrewarmedFrame(frame, streamSequence: prewarmedSeq)
            }
            if let frame {
                await self.maybeLaunchSpeechStartVisualKVWarmup(
                    frame: frame,
                    captureStartedWall: captureStartedWall,
                    preCaptureStreamSample: preCaptureStreamSample,
                    onsetActiveDisplayID: onsetDisplayID,
                    onsetFrontmostPID: front.pid,
                    onsetFrontmostWindowID: frontWindowID,
                    onsetEpoch: onsetEpoch,
                    onsetInvalidationGeneration: onsetInvalidationGeneration
                )
            }
            return frame
        }
    }

    private func submitVoiceFallback(
        _ finalPrompt: String,
        onset: SpeechOnsetSnapshot?,
        utteranceID: String?
    ) {
        if onset == nil { invalidatePrewarmedFrames() }
        submitPrompt(finalPrompt, source: "voice", speechOnset: onset, utteranceID: utteranceID)
    }

    private func logUnpromotedSpeculativeUsage(_ usage: SpeculativeUsageSnapshot) {
        telemetry.logResponsesUsage(
            model: usage.model, reasoningEffort: usage.reasoningEffort,
            inputTokens: usage.inputTokens, cachedTokens: usage.cachedTokens,
            outputTokens: usage.outputTokens, reasoningTokens: usage.reasoningTokens,
            activeImageCount: nil, round: nil, callID: nil,
            turnOverride: 0, includeActiveRoundContext: false,
            speculative: true, promoted: false
        )
    }

    /// Only promote a literal extension. The telemetry classifier also tolerates case and
    /// whitespace edits, and the live early planner tolerates rewritten clause separators.
    /// Neither relaxation is appropriate for a response that may already contain commands.
    nonisolated static func isSafeSpeculativeAppend(partial: String, final: String) -> Bool {
        guard PartialASRShadowEvaluator.classifyStrictDiff(partial: partial, final: final) == .tailAppend else {
            return false
        }
        let prefix = PartialASRShadowEvaluator.strictPromotionKey(partial)
        let full = PartialASRShadowEvaluator.strictPromotionKey(final)
        guard CloudDecisionSidecarClient.hasBoundaryAlignedPrefix(full, prefix: prefix),
              EarlyTurnFinalClassification.classify(dispatchedPartial: prefix, fullFinal: full) == .additiveContinuation else {
            return false
        }
        // An unfinished sign, handle, or path is not a complete token. Use the
        // literal prefix when possible: strictPromotionKey can strip a final dot.
        let literal = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        let boundary = full.hasPrefix(literal) ? literal : prefix
        if let last = boundary.last, "+-−$#/%._@:\\~*=^&|".contains(last),
           let next = full.dropFirst(boundary.count).first, !next.isWhitespace {
            return false
        }
        // A replacement target isn't necessarily a standalone Jev brake.
        let tail = String(full.dropFirst(prefix.count))
        return tail.range(
            of: #"改成|改为|改用|换成|换为|不对|不是|错了|不要|不用|(?:^|[\s，。；、,;]|先|然后)别(?!人|的)|\b(?:instead|rather|actually|no|not|never|don['’]?t|i meant|change to)\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) == nil
    }

    /// Classification of a speculative partial-vs-final divergence that is safe to submit to the
    /// local Gemma semantic verifier. Speculative responses have ALREADY sent `partial` to the
    /// planner, so literal dictation payloads, quoted strings, digits, code symbols, and brake or
    /// override markers are fail-closed before calling Gemma.
    public nonisolated enum SpeculativeSemanticRescueKind: Equatable, Sendable {
        /// Same-goal benign rewrite (e.g. spoken filler removal or non-dictation homophone cleanup):
        /// promotes without queueing a redundant continuation round.
        case equivalent
        /// Filler-cleaned prefix followed by a safe additive tail: promotes the leading speculative
        /// step and queues `pendingAdditiveContinuation` for the full final transcript.
        case additive
    }

    private nonisolated static let speculativeOverridePattern =
        #"改成|改为|改用|换成|换为|不对|不是|错了|不要|不用|(?:^|[\s，。；、,;]|先|然后)别(?!人|的)|\b(?:instead|rather|actually|no|not|never|don['’]?t|i meant|change to)\b"#

    /// Pure deterministic fail-closed gate deciding whether `(partial, final)` is dictation-safe
    /// and eligible for local Gemma semantic verification on the Speculative Partial ASR path.
    public nonisolated static func speculativeSemanticRescueEligibility(
        partial: String,
        final: String
    ) -> SpeculativeSemanticRescueKind? {
        let trimmedPartial = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedFinal = final.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPartial.isEmpty, !trimmedFinal.isEmpty else { return nil }

        // 1. Zero brake / cancel / negation / self-correction override in either transcript.
        guard VoiceBrakeClassifier.classifyBrakeIntent(trimmedPartial) == .none,
              VoiceBrakeClassifier.classifyBrakeIntent(trimmedFinal) == .none,
              !ActiveTurnBargeInGuard.isExplicitCancelOrStopUtterance(trimmedPartial),
              !ActiveTurnBargeInGuard.isExplicitCancelOrStopUtterance(trimmedFinal) else {
            return nil
        }
        let partialHasOverride = trimmedPartial.range(
            of: speculativeOverridePattern,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
        let finalHasOverride = trimmedFinal.range(
            of: speculativeOverridePattern,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
        if finalHasOverride && !partialHasOverride {
            return nil
        }

        // 2. Reuse EarlyTurnFinalClassification's strict structural eligibility (blocks case_only,
        // internal_punctuation, mid-token ASCII extensions, and cancel/negation).
        let classification = EarlyTurnFinalClassification.classify(
            dispatchedPartial: trimmedPartial,
            fullFinal: trimmedFinal
        )
        guard classification.isSemanticRescueEligible(
            dispatchedPartial: trimmedPartial,
            fullFinal: trimmedFinal
        ) else {
            return nil
        }

        let partialPayload = extractDictationPayload(trimmedPartial)
        let finalPayload = extractDictationPayload(trimmedFinal)
        let partialQuotes = extractQuotedLiterals(trimmedPartial)
        let finalQuotes = extractQuotedLiterals(trimmedFinal)
        let cleanPartial = stripBenignSpokenFillers(trimmedPartial)
        let cleanFinal = stripBenignSpokenFillers(trimmedFinal)

        // 3. Filler-normalized additive continuation: ONLY when `partial` did NOT already enter a
        // literal dictation payload or quoted literal (which Terra may already have typed verbatim).
        if partialPayload == nil,
           partialQuotes.isEmpty,
           !cleanPartial.isEmpty,
           !cleanFinal.isEmpty,
           isSafeSpeculativeAppend(partial: cleanPartial, final: cleanFinal) {
            return .additive
        }

        // 4. Equivalent rewrite: literal dictation payloads, quoted strings, digits, and math/code
        // symbols MUST be strictly preserved between `partial` and `final`.
        guard partialPayload == finalPayload,
              partialQuotes == finalQuotes,
              extractDigitTokens(trimmedPartial) == extractDigitTokens(trimmedFinal),
              extractPreservedCodeSymbols(trimmedPartial) == extractPreservedCodeSymbols(trimmedFinal) else {
            return nil
        }

        let normCleanPartial = PartialASRShadowEvaluator.normalize(cleanPartial)
        let normCleanFinal = PartialASRShadowEvaluator.normalize(cleanFinal)
        if !normCleanPartial.isEmpty && normCleanPartial == normCleanFinal {
            return .equivalent
        }

        // Allow bounded non-dictation ASR homophone normalization only when `final` neither
        // appends a new clause connector, diverges substantially in length, nor swaps distinct
        // ASCII entities/apps/contacts or phonetically unrelated CJK words/recipients.
        if !hasAddedClauseConnector(partial: cleanPartial, final: cleanFinal),
           abs(cleanFinal.count - cleanPartial.count) <= 4,
           isPhoneticHomophoneCompatible(partial: cleanPartial, final: cleanFinal) {
            return .equivalent
        }

        return nil
    }

    private nonisolated static func isPhoneticHomophoneCompatible(partial: String, final: String) -> Bool {
        let pASCII = extractASCIIEntityTokens(partial)
        let fASCII = extractASCIIEntityTokens(final)
        // If both sides contain ASCII entity/app/contact words, require exact match (blocks Teams->Chrome, Alice->Bob).
        if !pASCII.isEmpty && !fASCII.isEmpty && pASCII != fASCII {
            return false
        }
        // Cross-script phonetic rewrite (e.g. "打开提姆斯" <-> "打开 Teams") delegates to Gemma.
        if pASCII.isEmpty != fASCII.isEmpty {
            return true
        }
        // Same-script CJK diff: compare diacritic-free Mandarin syllables and allow only exact or
        // near-homophone single-edit confusions (e.g. 玉林 lin <-> 玉玲 ling), blocking 张三<->李四, 微信<->日历, 明天<->今天.
        let pCJK = extractCJKOnly(partial)
        let fCJK = extractCJKOnly(final)
        guard !pCJK.isEmpty, !fCJK.isEmpty, pCJK != fCJK else { return true }
        let pSyllables = mandarinPinyinSyllables(pCJK)
        let fSyllables = mandarinPinyinSyllables(fCJK)
        guard !pSyllables.isEmpty, pSyllables.count == fSyllables.count else { return false }

        var diffCount = 0
        for (lhs, rhs) in zip(pSyllables, fSyllables) where lhs != rhs {
            diffCount += 1
            if diffCount > 2 || !areNearHomophoneSyllables(lhs, rhs) {
                return false
            }
        }
        return true
    }

    private nonisolated static func extractASCIIEntityTokens(_ text: String) -> [String] {
        let ignored: Set<String> = ["a", "an", "the", "to", "for", "please", "um", "uh", "erm", "hmm"]
        return text.lowercased()
            .components(separatedBy: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz").inverted)
            .filter { $0.count >= 2 && !ignored.contains($0) }
    }

    private nonisolated static func extractCJKOnly(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { scalar in
            switch scalar.value {
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FA1F:
                return true
            default:
                return false
            }
        }))
    }

    private nonisolated static func mandarinPinyinSyllables(_ cjk: String) -> [String] {
        guard let latin = cjk.applyingTransform(.mandarinToLatin, reverse: false),
              let stripped = latin.applyingTransform(.stripDiacritics, reverse: false) else {
            return []
        }
        return stripped.lowercased()
            .components(separatedBy: CharacterSet.lowercaseLetters.inverted)
            .filter { !$0.isEmpty }
    }

    private nonisolated static func areNearHomophoneSyllables(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        let a = Array(lhs)
        let b = Array(rhs)
        guard abs(a.count - b.count) <= 1 else { return false }
        // Single-edit Levenshtein distance check (e.g. lin/ling, chen/cheng, zhi/zi, shi/si, lan/nan).
        var prev = Array(0...b.count)
        for i in 1...a.count {
            var curr = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                let cost = (a[i - 1] == b[j - 1]) ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            prev = curr
        }
        guard prev[b.count] == 1 else { return false }
        if a.first == b.first { return true }
        let confusionInitials: Set<String> = ["ln", "nl", "fh", "hf"]
        if let fa = a.first, let fb = b.first, confusionInitials.contains("\(fa)\(fb)") {
            return true
        }
        return false
    }

    /// Composes the full apples-to-apples spoken text actually dispatched to the planner when
    /// prepended unacted prior fragments exist alongside the latest speculative/final segment.
    nonisolated static func composeSpeculativeVerificationText(
        priorFragments: [String],
        latestSegment: String
    ) -> String {
        let trimmedLatest = latestSegment.trimmingCharacters(in: .whitespacesAndNewlines)
        let priorJoined = AzureTranscriptionClient.joinContinuationSegments(priorFragments)
        guard !priorJoined.isEmpty else { return trimmedLatest }
        guard !trimmedLatest.isEmpty else { return priorJoined }
        return "\(priorJoined) \(trimmedLatest)"
    }

    private nonisolated static func extractDictationPayload(_ text: String) -> String? {
        let zhPattern =
            #"(?:发(?:一[条句个段封])?(?:消息|短信|微信|邮件|信)(?:给\S{1,6})?|回(?:复)?(?:一[条句个段])?(?:给\S{1,6})?|告诉(?:他|她|它|我|大家|\S{1,4})|跟(?:他|她|\S{1,4})|对(?:他|她|\S{1,4}))说|(?:消息|短信|邮件|回复)说|(?:发消息|发短信|回复|写)[：:]|(?:内容|正文|标题)(?:是|为)|(?:输入|打字|填入|填写|写上|写下|键入|粘贴)"#
        let enPattern =
            #"\b(?:type|enter|input|write|dictate|paste|saying|reply\s+with|reply\s+that|text\s+\w+\s+that)\b|\b(?:say|reply|message)\s*[:,\"]"#

        let zhRange = text.range(of: zhPattern, options: .regularExpression)
        let enRange = text.range(of: enPattern, options: [.regularExpression, .caseInsensitive])
        let matchEnd: String.Index
        switch (zhRange, enRange) {
        case let (z?, e?):
            matchEnd = z.lowerBound <= e.lowerBound ? z.upperBound : e.upperBound
        case let (z?, nil):
            matchEnd = z.upperBound
        case let (nil, e?):
            matchEnd = e.upperBound
        case (nil, nil):
            return nil
        }

        let introducerSeparators = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "：:，,、"))
        var remainder = String(text[matchEnd...])
        while let first = remainder.unicodeScalars.first, introducerSeparators.contains(first) {
            remainder.unicodeScalars.removeFirst()
        }
        let key = PartialASRShadowEvaluator.strictPromotionKey(remainder)
        return key.isEmpty ? nil : key
    }

    private nonisolated static func extractQuotedLiterals(_ text: String) -> [String] {
        let pattern = #"\"[^\"]*\"|“[^”]*”|‘[^’]*’|「[^」]*」|『[^』]*』|`[^`]*`|(?<![A-Za-z0-9])'[^']*'"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return []
        }
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        return regex.matches(in: text, options: [], range: range).map { ns.substring(with: $0.range) }
    }

    private nonisolated static func extractDigitTokens(_ text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"\d+(?:[.,:/]\d+)*"#, options: []) else {
            return []
        }
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        return regex.matches(in: text, options: [], range: range).map { ns.substring(with: $0.range) }
    }

    private nonisolated static func extractPreservedCodeSymbols(_ text: String) -> String {
        let preserved = CharacterSet(charactersIn: "+-$%#/@:\\")
        return String(String.UnicodeScalarView(text.unicodeScalars.filter { preserved.contains($0) }))
    }

    private nonisolated static func stripBenignSpokenFillers(_ text: String) -> String {
        var current = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let leadingPattern =
            #"^(?:(?:嗯+|呃+|额+|啊+|哦+|诶+|唉+|那个|就是说|就是)[，,、。…\s]+|(?:um+|uh+|erm+|hmm+|well)\b[,\s]+)"#
        while let range = current.range(of: leadingPattern, options: [.regularExpression, .caseInsensitive]) {
            current.removeSubrange(range)
            current = current.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let inlineZHPattern = #"[，,、\s]+(?:嗯+|呃+|额+|啊+|哦+|诶+)[，,、\s]+"#
        while let range = current.range(of: inlineZHPattern, options: .regularExpression) {
            current.replaceSubrange(range, with: " ")
        }
        let inlineENPattern = #"(?:^|[,\s]+)(?:um+|uh+|erm+|hmm+)(?:[,\s]+|$)"#
        while let range = current.range(of: inlineENPattern, options: [.regularExpression, .caseInsensitive]) {
            current.replaceSubrange(range, with: " ")
        }
        return current.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func hasAddedClauseConnector(partial: String, final: String) -> Bool {
        let connectors = ["然后", "并且", "顺便", "接着", "而且", "再帮我", " and then ", " then ", " and "]
        let lowerPartial = partial.lowercased()
        let lowerFinal = final.lowercased()
        for connector in connectors {
            let pCount = lowerPartial.components(separatedBy: connector).count - 1
            let fCount = lowerFinal.components(separatedBy: connector).count - 1
            if fCount > pCount {
                return true
            }
        }
        return false
    }

    private func endSpeechChainIfPresent(_ chainID: String?) {
        guard let chainID, !chainID.isEmpty else { return }
        speechChainTracker.endChain(chainID)
        let sidecar = cloudDecisionSidecar
        Task { await sidecar.endChain(chainID) }
    }

    private func handleFinalTranscriptWithPendingSpeculative(
        finalPrompt: String,
        rawText: String,
        onset: SpeechOnsetSnapshot?,
        utteranceID: String? = nil,
        finalChainID: String? = nil
    ) {
        _ = cancelSpeculativeSemanticVerification()
        guard let pending = pendingSpeculativeTurn else {
            endSpeechChainIfPresent(finalChainID)
            submitPrompt(finalPrompt, source: "voice", speechOnset: onset, utteranceID: utteranceID)
            return
        }

        let resolvedUID = utteranceID ?? pending.telemetryUtteranceID
        let safeFallbackOnset = pending.onsetMatchesCommitContext ? onset : nil

        if turnEpoch != pending.turnEpoch || state.isMuted {
            endSpeechChainIfPresent(finalChainID)
            discardPendingSpeculative(reason: "cancelled")
            submitVoiceFallback(finalPrompt, onset: safeFallbackOnset, utteranceID: resolvedUID)
            return
        }
        if case .skipped = pending.launchState {
            endSpeechChainIfPresent(finalChainID)
            pendingSpeculativeTurn = nil
            submitVoiceFallback(finalPrompt, onset: safeFallbackOnset, utteranceID: resolvedUID)
            return
        }
        // Verify context invariants BEFORE text mismatch so simultaneous mismatch + window/display switch forces fresh capture.
        if let contextMiss = verifySpeculativeContextInvariants(pending) {
            endSpeechChainIfPresent(finalChainID)
            discardPendingSpeculative(reason: contextMiss)
            submitVoiceFallback(finalPrompt, onset: nil, utteranceID: resolvedUID)
            return
        }
        if case .failed(let failReason) = pending.launchState {
            endSpeechChainIfPresent(finalChainID)
            discardPendingSpeculative(reason: failReason)
            submitVoiceFallback(finalPrompt, onset: safeFallbackOnset, utteranceID: resolvedUID)
            return
        }
        let exact = PartialASRShadowEvaluator.matchesForSpeculativePromotion(partial: pending.partialText, final: finalPrompt)
        let safeAppend = !exact && Self.isSafeSpeculativeAppend(partial: pending.partialText, final: finalPrompt)
        if !exact && !safeAppend {
            let mismatchKind = PartialASRShadowEvaluator.classifySpeculativeMismatchKind(
                partial: pending.partialText,
                final: finalPrompt
            )
            // Semantic rescue slow path (~14-28 ms on local Gemma 4 E2B, strictly fail-closed on
            // timeout/error/<threshold and dictation/number/entity/brake/override violations).
            // Compare the EXACT full text sent to the planner (including any prepended unacted
            // prior fragments) against the full final text that would be submitted.
            let priorTexts = pending.fragments.entries.map(\.text)
            let dispatchedFullText = Self.composeSpeculativeVerificationText(
                priorFragments: priorTexts,
                latestSegment: pending.partialText
            )
            let finalFullText = Self.composeSpeculativeVerificationText(
                priorFragments: priorTexts,
                latestSegment: finalPrompt
            )
            if cloudDecisionSidecar.supportsSemanticHandoffVerification,
               let rescueKind = Self.speculativeSemanticRescueEligibility(
                   partial: dispatchedFullText,
                   final: finalFullText
               ) {
                let verifyEpoch = turnEpoch
                let expectedToken = pending.token
                let capturedAdmissionContext = pendingVoiceAdmissionContext
                pendingVoiceAdmissionContext = nil
                speculativeSemanticVerifyGeneration &+= 1
                let verifyGen = speculativeSemanticVerifyGeneration
                pendingSpeculativeSemanticVerify = PendingSpeculativeSemanticVerify(
                    token: expectedToken,
                    finalPrompt: finalPrompt,
                    utteranceID: resolvedUID,
                    chainID: finalChainID
                )
                let sidecar = cloudDecisionSidecar
                let finalArrivedAtMonotonic = monotonicNowProvider()
                speculativeSemanticVerifyTask = Task { @MainActor [weak self] in
                    let semantic = await sidecar.verifyEarlyHandoffCompatibility(
                        dispatchedPartial: dispatchedFullText,
                        finalTranscript: finalFullText,
                        chainID: nil
                    )
                    guard let self,
                          !Task.isCancelled,
                          self.speculativeSemanticVerifyGeneration == verifyGen else {
                        return
                    }
                    self.speculativeSemanticVerifyTask = nil
                    self.pendingSpeculativeSemanticVerify = nil
                    guard self.turnEpoch == verifyEpoch,
                          !self.hasActiveTurn,
                          !self.isPromotingSpeculative,
                          (self.state.isVoiceActive || self.isVoiceLiveActive),
                          !self.state.isMuted else {
                        if let stale = self.pendingSpeculativeTurn, stale.token == expectedToken {
                            self.discardPendingSpeculative(reason: "cancelled")
                        }
                        self.endSpeechChainIfPresent(finalChainID)
                        return
                    }
                    if self.blockVoiceTurnIfScreenLocked(
                        stage: "speculative_semantic_verify",
                        utteranceID: resolvedUID
                    ) {
                        self.endSpeechChainIfPresent(finalChainID)
                        return
                    }
                    self.endSpeechChainIfPresent(finalChainID)
                    self.pendingVoiceAdmissionContext = capturedAdmissionContext
                    guard let current = self.pendingSpeculativeTurn, current.token == expectedToken else {
                        self.submitVoiceFallback(finalPrompt, onset: nil, utteranceID: resolvedUID)
                        return
                    }
                    if case .skipped = current.launchState {
                        self.pendingSpeculativeTurn = nil
                        self.submitVoiceFallback(finalPrompt, onset: safeFallbackOnset, utteranceID: resolvedUID)
                        return
                    }
                    if let postVerifyContextMiss = self.verifySpeculativeContextInvariants(current) {
                        self.discardPendingSpeculative(reason: postVerifyContextMiss)
                        self.submitVoiceFallback(finalPrompt, onset: nil, utteranceID: resolvedUID)
                        return
                    }
                    if case .failed(let failReason) = current.launchState {
                        self.discardPendingSpeculative(reason: failReason)
                        self.submitVoiceFallback(finalPrompt, onset: safeFallbackOnset, utteranceID: resolvedUID)
                        return
                    }
                    guard semantic.isCompatible else {
                        self.discardPendingSpeculative(
                            reason: "text_mismatch",
                            mismatchKind: mismatchKind,
                            semanticResult: semantic
                        )
                        self.submitVoiceFallback(finalPrompt, onset: safeFallbackOnset, utteranceID: resolvedUID)
                        return
                    }
                    self.beginSpeculativePromotion(
                        expectedToken: expectedToken,
                        verifyEpoch: verifyEpoch,
                        finalPrompt: finalPrompt,
                        isAdditive: rescueKind == .additive,
                        rawText: rawText,
                        finalArrivedAtMonotonic: finalArrivedAtMonotonic,
                        fallbackOnset: safeFallbackOnset,
                        utteranceID: resolvedUID,
                        semanticResult: semantic
                    )
                }
                return
            }

            endSpeechChainIfPresent(finalChainID)
            discardPendingSpeculative(reason: "text_mismatch", mismatchKind: mismatchKind)
            submitVoiceFallback(finalPrompt, onset: safeFallbackOnset, utteranceID: resolvedUID)
            return
        }

        endSpeechChainIfPresent(finalChainID)
        beginSpeculativePromotion(
            expectedToken: pending.token,
            verifyEpoch: turnEpoch,
            finalPrompt: finalPrompt,
            isAdditive: !exact,
            rawText: rawText,
            finalArrivedAtMonotonic: monotonicNowProvider(),
            fallbackOnset: safeFallbackOnset,
            utteranceID: resolvedUID,
            semanticResult: nil
        )
    }

    private func beginSpeculativePromotion(
        expectedToken: UUID,
        verifyEpoch: UInt64,
        finalPrompt: String,
        isAdditive: Bool,
        rawText: String,
        finalArrivedAtMonotonic: TimeInterval,
        fallbackOnset: SpeechOnsetSnapshot?,
        utteranceID: String? = nil,
        semanticResult: SemanticHandoffVerificationResult? = nil
    ) {
        isPromotingSpeculative = true

        speculativePromotionTask?.cancel()
        speculativePromotionTaskID &+= 1
        let promotionTaskID = speculativePromotionTaskID
        speculativePromotionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.promotePendingSpeculativeTurn(
                promotionTaskID: promotionTaskID,
                expectedToken: expectedToken,
                verifyEpoch: verifyEpoch,
                finalPrompt: finalPrompt,
                isAdditive: isAdditive,
                rawText: rawText,
                finalArrivedAtMonotonic: finalArrivedAtMonotonic,
                fallbackOnset: fallbackOnset,
                utteranceID: utteranceID,
                semanticResult: semanticResult
            )
        }
    }

    private func promotePendingSpeculativeTurn(
        promotionTaskID: UInt64,
        expectedToken: UUID,
        verifyEpoch: UInt64,
        finalPrompt: String,
        isAdditive: Bool,
        rawText: String,
        finalArrivedAtMonotonic: TimeInterval,
        fallbackOnset: SpeechOnsetSnapshot?,
        utteranceID: String? = nil,
        semanticResult: SemanticHandoffVerificationResult? = nil
    ) async {
        defer {
            if speculativePromotionTaskID == promotionTaskID {
                isPromotingSpeculative = false
                if isReplayingPromotedSpeculative {
                    isReplayingPromotedSpeculative = false
                    deferredPostPromoteEvents.removeAll()
                }
                speculativePromotionTask = nil
            }
        }

        if let current = pendingSpeculativeTurn,
           current.token == expectedToken,
           case .launching(let launchTask) = current.launchState {
            await launchTask.value
        }

        guard !Task.isCancelled, verifyEpoch == turnEpoch, !hasActiveTurn, !state.isMuted else {
            if let stale = pendingSpeculativeTurn, stale.token == expectedToken {
                discardPendingSpeculative(reason: "cancelled")
            }
            return
        }
        if blockVoiceTurnIfScreenLocked(stage: "speculative_promote", utteranceID: utteranceID) {
            return
        }

        guard let resolved = pendingSpeculativeTurn, resolved.token == expectedToken else {
            submitVoiceFallback(finalPrompt, onset: fallbackOnset, utteranceID: utteranceID)
            return
        }

        let resolvedUID = utteranceID ?? resolved.telemetryUtteranceID
        let safeFallbackOnset = resolved.onsetMatchesCommitContext ? fallbackOnset : nil

        if case .skipped = resolved.launchState {
            pendingSpeculativeTurn = nil
            submitVoiceFallback(finalPrompt, onset: safeFallbackOnset, utteranceID: resolvedUID)
            return
        }

        if let contextMiss = verifySpeculativeContextInvariants(resolved) {
            discardPendingSpeculative(reason: contextMiss)
            submitVoiceFallback(finalPrompt, onset: nil, utteranceID: resolvedUID)
            return
        }

        pendingSpeculativeTurn = nil

        let handleID: UUID
        switch resolved.launchState {
        case .active(let id):
            handleID = id
        case .failed(let failReason):
            recordSpeculativeMiss(
                reason: failReason, utteranceID: resolvedUID,
                requestDispatched: resolved.attempt.cancelAndQueryDispatched(), expectedEpoch: resolved.turnEpoch
            )
            submitVoiceFallback(finalPrompt, onset: safeFallbackOnset, utteranceID: resolvedUID)
            return
        case .skipped:
            submitVoiceFallback(finalPrompt, onset: safeFallbackOnset, utteranceID: resolvedUID)
            return
        case .launching:
            recordSpeculativeMiss(
                reason: "speculative_failed", utteranceID: resolvedUID,
                requestDispatched: resolved.attempt.cancelAndQueryDispatched(), expectedEpoch: resolved.turnEpoch
            )
            submitVoiceFallback(finalPrompt, onset: safeFallbackOnset, utteranceID: resolvedUID)
            return
        }

        isReplayingPromotedSpeculative = true
        deferredPostPromoteEvents.removeAll()
        let promotionResult = await realtime.promoteSpeculativeResponse(id: handleID)

        guard !Task.isCancelled, verifyEpoch == turnEpoch, !hasActiveTurn, !state.isMuted else {
            isReplayingPromotedSpeculative = false
            deferredPostPromoteEvents.removeAll()
            if case .promoted(let snapshot) = promotionResult {
                if let usage = snapshot.completedUsage { logUnpromotedSpeculativeUsage(usage) }
                await realtime.abortSpeculativePromotion(id: handleID, responseGeneration: snapshot.responseGeneration)
            }
            return
        }

        switch promotionResult {
        case .failed(let failReason, let outcome, let metadata):
            isReplayingPromotedSpeculative = false
            deferredPostPromoteEvents.removeAll()
            let terminalMeta = metadata ?? outcome.map { ResponseTerminalMetadata(outcome: $0) }
            let isHardStop = terminalMeta?.isHardSafetyOrZeroUsageStop == true
            // Check hard safety/zero-usage stop BEFORE context invariants so foreground drift
            // during `await promoteSpeculativeResponse` never falls through into auto-retry fallback.
            let postAwaitContextMiss = isHardStop ? nil : verifySpeculativeContextInvariants(resolved)
            recordSpeculativeMiss(
                reason: postAwaitContextMiss ?? failReason, utteranceID: resolvedUID,
                requestDispatched: resolved.attempt.cancelAndQueryDispatched(), expectedEpoch: resolved.turnEpoch,
                terminalOutcome: outcome
            )
            if isHardStop, let terminalMeta {
                finalizeUnadoptedSpeculativeNonCompleted(
                    resolved: resolved,
                    finalPrompt: finalPrompt,
                    resolvedUID: resolvedUID,
                    metadata: terminalMeta
                )
                return
            }
            submitVoiceFallback(
                finalPrompt,
                onset: postAwaitContextMiss != nil ? nil : safeFallbackOnset,
                utteranceID: resolvedUID
            )

        case .promoted(let snapshot):
            if isScreenLockedNow() {
                isReplayingPromotedSpeculative = false
                deferredPostPromoteEvents.removeAll()
                if let usage = snapshot.completedUsage { logUnpromotedSpeculativeUsage(usage) }
                await realtime.abortSpeculativePromotion(id: handleID, responseGeneration: snapshot.responseGeneration)
                _ = blockVoiceTurnIfScreenLocked(stage: "speculative_promote_post_await", utteranceID: resolvedUID)
                return
            }
            let adoptionTime = monotonicNowProvider()
            if let postAwaitContextMiss = verifySpeculativeContextInvariants(resolved, at: adoptionTime) {
                isReplayingPromotedSpeculative = false
                deferredPostPromoteEvents.removeAll()
                if let usage = snapshot.completedUsage { logUnpromotedSpeculativeUsage(usage) }
                let dispatched = resolved.attempt.cancelAndQueryDispatched() || snapshot.receivedResponseCreated || snapshot.isCompleted
                await realtime.abortSpeculativePromotion(id: handleID, responseGeneration: snapshot.responseGeneration)
                recordSpeculativeMiss(
                    reason: postAwaitContextMiss, utteranceID: resolvedUID,
                    requestDispatched: dispatched, expectedEpoch: resolved.turnEpoch
                )
                guard !Task.isCancelled, verifyEpoch == turnEpoch, !hasActiveTurn, !state.isMuted else { return }
                submitVoiceFallback(finalPrompt, onset: nil, utteranceID: resolvedUID)
                return
            }
            resetSpeculativeMismatchBackoff()
            adoptPromotedSpeculativeTurn(
                resolved: resolved,
                snapshot: snapshot,
                adoptionTime: adoptionTime,
                finalPrompt: finalPrompt,
                isAdditive: isAdditive,
                rawText: rawText,
                finalArrivedAtMonotonic: finalArrivedAtMonotonic,
                utteranceID: resolvedUID,
                semanticResult: semanticResult
            )
        }
    }

    private func adoptPromotedSpeculativeTurn(
        resolved: PendingSpeculativeTurn,
        snapshot: SpeculativePromotionSnapshot,
        adoptionTime: CFAbsoluteTime,
        finalPrompt: String,
        isAdditive: Bool,
        rawText: String,
        finalArrivedAtMonotonic: TimeInterval,
        utteranceID: String? = nil,
        semanticResult: SemanticHandoffVerificationResult? = nil
    ) {
        state.onReleaseFocus?()
        let epoch = bumpTurnEpoch()

        // Consume-once: clear speechOnsetSnapshot & prewarmedFrame immediately on adoption (Issue #73).
        invalidatePrewarmedFrames()

        // The last post-await invariant check and this consume run in one MainActor turn.
        let promotedUID = utteranceID ?? resolved.telemetryUtteranceID
        let promotedUIDs = recordVoiceComposition(fragments: resolved.fragments, latestUID: promotedUID, wasDeferred: true)
        let effectivePrompt = resolved.fragments.promptWithRetainedFragments(latestVoice: finalPrompt)
        let spokenFinal = AzureTranscriptionClient.joinContinuationSegments(resolved.fragments.entries.map(\.text) + [finalPrompt])
        clearDeferredPreemptedVoiceState(clearBuffer: true)
        activeTurnScopedUnactedUtteranceIDs = nil
        if isAdditive {
            pendingAdditiveContinuation = AdditiveContinuation(
                turnEpoch: epoch,
                dispatchedPartial: resolved.partialText, finalText: spokenFinal,
                utteranceID: promotedUID, utteranceIDs: promotedUIDs, prompt: effectivePrompt
            )
        }
        activeTurnRawVoicePrompt = spokenFinal
        activeTurnStartedAt = adoptionTime
        state.lastError = nil
        state.streamingAnswer = ""
        state.isStreamingAnswer = false
        state.streamingAnswerIsProse = false
        state.currentTurnHasFormalVisualAnswer = false
        state.requestNarrationInterrupt(.newVoiceTurn)
        clearDesktopInkTexts()
        cancelSpeechStoppedWatchdog()
        awaitingVoiceUtteranceFinal = false
        voiceUtteranceActive = false
        if let promotedUID, !promotedUID.isEmpty {
            activeTurnFollowUpSpeechUIDs.remove(promotedUID)
        }
        activeTurnFollowUpSpeechUIDs.subtract(promotedUIDs)
        preActionSleepBaselineLock.withLock { $0 = PreActionSleepBaseline() }
        state.liveTranscript = rawText
        transcriptBuffer = ""
        state.transcriptFeedback.showAcknowledged(finalPrompt, source: "voice")
        state.blossomStatus.clearTaskTitle()
        state.phase = .thinking
        state.statusText = "思考中…"
        executionPermit = ExecutionPermit()
        focusDriftedDuringVoiceHold = false
        if !voiceHolds.isEmpty {
            if holdFocusBaseline == nil { holdFocusBaseline = captureFocusSnapshot() }
            executionPermit.hold()
        } else {
            holdFocusBaseline = nil
        }
        hasActiveTurn = true
        activeTurnAwaitingCompletion = true
        currentTurnInputSource = "voice"
        stepCount = 0
        completedModelTurns = 0
        checkedTransitions.removeAll()
        stopErrorSelfHealUsedInTurn = false
        turnCommandIndex = 0
        latestAssistantReply = ""
        replyState.reset()
        spotlightOpenedByCurrentTurn = nil
        revokedSpotlightRecoveryCandidate = nil
        resetTurnLatencyMilestones(origin: monotonicNowProvider())
        pendingPhysicalYieldFence = nil
        physicalMonitor.reset()
        physicalMonitor.reconcileInitialHardwareModifiers(at: monotonicNowProvider())
        syncPhysicalYieldDispatchState()

        turnDefaultTargetApp = resolved.targetApp
        establishExpectedKeyboardTarget(intent: .turnContext)
        activeTurnUserPrompt = effectivePrompt
        activeTurnVisualProgress = VisualProgress(request: effectivePrompt)
        activeTurnFrontmostApps = resolved.targetApp.name.isEmpty ? [] : [resolved.targetApp.name]
        activeTurnExecutedMemoryCommands.removeAll()
        activeTurnAppliedLongTermMemoryPatch = false
        activeTurnAppliedAnyVFSPatch = false

        // Apply the speculative frame to live session state ONLY upon confirmed promotion.
        lastSentScreen = SleepScreenSnapshot(resolved.frame).map { (epoch, $0) }
        if let frame = resolved.frame {
            setLatestFrame(frame)
            updateCoordinateSpace(from: frame)
            lastFrameMonotonicSeconds = frame.capturedAtMonotonic
            modelObservedPictureTime = frame.capturedAtMonotonic
            commandExecutor.updatePictureTimestamp(modelObservedPictureTime)
            appSession.recordPicture(
                SkydiveAppSession.Picture(
                    width: frame.geometry.imageWidth,
                    height: frame.geometry.imageHeight,
                    displayPointsPerPixel: frame.geometry.screenWidth / Double(max(1, frame.geometry.imageWidth)),
                    capturedAtMonotonic: lastFrameMonotonicSeconds
                )
            )
            if lastSyncedPictureWidth == nil {
                let w = max(1, frame.geometry.imageWidth)
                let h = max(1, frame.geometry.imageHeight)
                let ppp = (frame.geometry.screenWidth / Double(w) * 100.0).rounded() / 100.0
                lastSyncedPictureWidth = w
                lastSyncedPictureHeight = h
                lastSyncedPointsPerPixel = ppp
            }
        }

        consumePeekedDisplayChangeNotice(
            pendingCount: resolved.peekedDisplayNoticeCount,
            includedRecovery: resolved.peekedIncludedDisplayRecovery
        )
        consumePeekedMemoryUpdateNotices(count: resolved.peekedMemoryNoticeCount)
        consumePeekedInterruptedActionSummary(matching: resolved.peekedInterruptedActionSummary)
        deliverVisualSummary(resolved.peekedVisualSummary)
        consumePeekedUserClearedAnnotationsNotice(matching: resolved.peekedUserClearedAnnotationsNotice)

        activeTurnRawVoiceUtteranceID = (promotedUID?.isEmpty == false) ? promotedUID : nil
        let adoptedTurn = telemetry.newTurn(
            source: "voice",
            prompt: effectivePrompt,
            frontmostApp: resolved.targetApp.name,
            generation: epochCoordinator.currentEpoch,
            utteranceIDs: promotedUIDs
        )
        telemetry.logUserInput(source: "voice", text: finalPrompt, isFinal: true, inputStage: "final")
        emitTurnTTFAcknowledgeIfNeeded(source: "voice")

        let callCtx = telemetry.beginLLMRound(turnOverride: adoptedTurn)
        activeTurnRound = callCtx.round
        activeTurnCallID = callCtx.callID

        let inputScreenshotName = resolved.frame.flatMap {
            telemetry.saveScreenshot(
                $0.jpegData,
                step: 0,
                action: "input",
                round: callCtx.round,
                turnOverride: adoptedTurn
            )?.lastPathComponent
        }
        var wsFields: [String: Any] = [
            "speculative": true,
            "trigger": "speculative_promoted",
            "reused_warmed_screenshot": resolved.reusedWarmedScreenshot,
        ]
        if let f = resolved.frame {
            wsFields["picture_w"] = f.geometry.imageWidth
            wsFields["picture_h"] = f.geometry.imageHeight
            wsFields["encoded_w"] = f.cgImage.width
            wsFields["encoded_h"] = f.cgImage.height
        }
        if let shot = inputScreenshotName {
            wsFields["screenshot"] = shot
        }
        telemetry.logWSEvent(
            direction: "out",
            eventType: "turn.input",
            fields: wsFields,
            round: callCtx.round,
            callID: callCtx.callID,
            turnOverride: adoptedTurn
        )

        let headStartMs = max(0.0, (finalArrivedAtMonotonic - resolved.launchedAtMonotonic) * 1000.0)
        let promotionKind: String = {
            if semanticResult != nil {
                return isAdditive ? "semantic_additive" : "semantic_equivalent"
            }
            return isAdditive ? "tail_append" : "exact"
        }()
        var outcomeFields: [String: Any] = [
            "hit": true,
            "promotion_kind": promotionKind,
            "trigger_source": Self.speculativeTriggerSource,
            "request_dispatched": resolved.attempt.wasDispatched,
            "head_start_ms": (headStartMs * 10.0).rounded() / 10.0,
            "buffered_chars": snapshot.bufferedCharCount,
        ]
        if let semanticResult {
            outcomeFields["semantic_verifier_used"] = true
            outcomeFields["semantic_latency_ms"] = (semanticResult.latencyMs * 10.0).rounded() / 10.0
            outcomeFields["semantic_outcome"] = semanticResult.outcomeLabel
            if let prob = semanticResult.sameProbability {
                outcomeFields["semantic_same_prob"] = (prob * 10000.0).rounded() / 10000.0
            }
        }
        if let promotedUID, !promotedUID.isEmpty {
            outcomeFields["utterance_id"] = promotedUID
        }
        telemetry.logEvent("speculative.outcome", fields: outcomeFields)

        // Confirm adoption strictly before replaying buffered deltas so the transport immediately
        // releases its pre-promote rollback snapshot and binds buffered live usage to this turn.
        if let gen = snapshot.responseGeneration {
            realtime.confirmPromotedSpeculativeAdoption(
                responseGeneration: gen,
                turn: adoptedTurn,
                round: callCtx.round,
                callID: callCtx.callID
            )
        }

        turnPromptSentAt = resolved.launchedAtWall
        activeResponseGeneration = snapshot.responseGeneration
        responseInFlight = true
        activePromotedSpeculativeID = snapshot.isCompleted ? nil : snapshot.id

        if snapshot.receivedResponseCreated {
            processRealtimeEventDirect(.responseCreated)
        }
        for delta in snapshot.bufferedDeltas {
            guard turnEpoch == epoch else { break }
            processRealtimeEventDirect(.assistantTextDelta(delta))
        }
        if snapshot.bufferedDeltas.isEmpty,
           let fullText = snapshot.fullAssistantTextIfNoDeltas,
           !fullText.isEmpty,
           turnEpoch == epoch {
            processRealtimeEventDirect(.assistantTextDone(fullText))
        }
        if snapshot.isCompleted, turnEpoch == epoch {
            if let usage = snapshot.completedUsage {
                telemetry.logResponsesUsage(
                    model: usage.model,
                    reasoningEffort: usage.reasoningEffort,
                    inputTokens: usage.inputTokens,
                    cachedTokens: usage.cachedTokens,
                    outputTokens: usage.outputTokens,
                    reasoningTokens: usage.reasoningTokens,
                    activeImageCount: usage.activeImageCount,
                    round: callCtx.round,
                    callID: callCtx.callID,
                    turnOverride: adoptedTurn,
                    speculative: true,
                    promoted: true
                )
            }
            let replayTerminal: RealtimeEvent
            if let meta = snapshot.terminalMetadata {
                replayTerminal = .responseTerminal(meta)
            } else {
                replayTerminal = snapshot.isIncomplete ? .responseIncomplete : .responseDone
            }
            processRealtimeEventDirect(replayTerminal, responseGeneration: snapshot.responseGeneration)
        }

        isReplayingPromotedSpeculative = false
        let deferred = deferredPostPromoteEvents
        deferredPostPromoteEvents.removeAll()
        var replayedCreated = snapshot.receivedResponseCreated
        let alreadyCompleted = snapshot.isCompleted
        for entry in deferred {
            guard turnEpoch == epoch else { break }
            if alreadyCompleted { break }
            if let gen = entry.responseGeneration, gen != activeResponseGeneration { continue }
            if case .responseCreated = entry.event, replayedCreated { continue }
            if case .responseCreated = entry.event { replayedCreated = true }
            processRealtimeEventDirect(entry.event, responseGeneration: entry.responseGeneration)
        }
    }

    // MARK: - Realtime Event Stream Handling

    private func handleRealtimeEvent(
        _ event: RealtimeEvent,
        responseGeneration: UInt64?,
        telemetryUtteranceID: String? = nil
    ) {
        if yieldingToSteering || yieldingToPhysicalInput {
            // The old plan may still stream while its last action reaches a safe point.
            // If its terminal event arrives before cancellation completes, ResponsesClient has
            // already committed that generation in history — acknowledge it so committed steering
            // updates and visual handoffs are never redelivered.
            switch event {
            case .responseDone, .responseIncomplete, .responseTerminal:
                let matchesYieldingGeneration: Bool = {
                    guard let gen = responseGeneration else {
                        return yieldingResponseGeneration == nil && steeringInbox.inFlightGeneration == nil
                    }
                    return gen == yieldingResponseGeneration || gen == steeringInbox.inFlightGeneration
                }()
                guard matchesYieldingGeneration else { return }
                let matchedOriginalYieldingGen = (responseGeneration == nil && yieldingResponseGeneration == nil)
                    || (responseGeneration != nil && responseGeneration == yieldingResponseGeneration)
                if let meta = event.responseTerminalMetadata {
                    lastResponseTerminalMetadata = meta
                    telemetry.logResponseTerminal(
                        meta,
                        round: activeTurnRound > 0 ? activeTurnRound : nil,
                        callID: activeTurnCallID,
                        executedCommands: replyState.effectiveCompletedCommandCount,
                        superseded: true
                    )
                    if yieldingToPhysicalInput,
                       !yieldingToSteering,
                       matchedOriginalYieldingGen,
                       meta.isHardSafetyOrZeroUsageStop {
                        physicalYieldHardRefusalMetadata = meta
                    }
                }
                if let gen = responseGeneration {
                    if gen == yieldingResponseGeneration {
                        activeTurnDeliveredVisualSummary = nil
                        yieldingResponseGeneration = nil
                    }
                    acknowledgeSteering(forGeneration: gen)
                } else if yieldingResponseGeneration == nil && steeringInbox.inFlightGeneration == nil {
                    activeTurnDeliveredVisualSummary = nil
                    acknowledgeSteering(forGeneration: nil)
                }
                return
            case .responseCreated, .assistantTextDelta, .assistantTextDone:
                return
            case .error(let message) where !RealtimeEvent.isTranscriptionErrorMessage(message):
                return
            default:
                break
            }
        }
        if isReplayingPromotedSpeculative {
            switch event {
            case .responseCreated,
                 .assistantTextDelta,
                 .assistantTextDone,
                 .responseDone,
                 .responseIncomplete,
                 .responseTerminal,
                 .error:
                deferredPostPromoteEvents.append((event: event, responseGeneration: responseGeneration))
                return
            case .connected,
                 .disconnected,
                 .speechStarted,
                 .speechStopped,
                 .speechDiscarded,
                 .asrCommitTimedOut,
                 .stablePartialTranscript,
                 .userTranscript:
                break
            }
        }
        if let gen = responseGeneration {
            switch event {
            case .responseCreated,
                 .assistantTextDelta,
                 .assistantTextDone,
                 .responseDone,
                 .responseIncomplete,
                 .responseTerminal,
                 .error:
                guard hasActiveTurn, gen == activeResponseGeneration else { return }
            case .connected,
                 .disconnected,
                 .speechStarted,
                 .speechStopped,
                 .speechDiscarded,
                 .asrCommitTimedOut,
                 .stablePartialTranscript,
                 .userTranscript:
                break
            }
        }
        processRealtimeEventDirect(
            event,
            responseGeneration: responseGeneration,
            telemetryUtteranceID: telemetryUtteranceID
        )
    }

    private func processRealtimeEventDirect(
        _ event: RealtimeEvent,
        responseGeneration: UInt64? = nil,
        telemetryUtteranceID: String? = nil
    ) {
        let incomingUID = (telemetryUtteranceID?.isEmpty == false) ? telemetryUtteranceID : nil
        switch event {
        case .connected(let backend):
            state.backendLabel = backend
            if !loggedSessionStart {
                loggedSessionStart = true
                telemetry.logSessionStart(
                    backend: backend,
                    model: config.responsesModel,
                    voiceHotkey: config.voiceHotkeyDisplayLabel,
                    replyActionOrder: config.replyActionOrder,
                    endpointHost: config.resolvedEndpointHost,
                    endpointSource: config.resolvedEndpointSource
                )
                if !config.overrideConflicts.isEmpty || !config.clearedInheritedKeys.isEmpty {
                    let conflictPayload: [[String: Any]] = config.overrideConflicts.map { conflict in
                        [
                            "key": conflict.key,
                            "winning_source": conflict.winningSource,
                            "overridden_sources": conflict.overriddenSources,
                        ]
                    }
                    var overrideFields: [String: Any] = [
                        "conflict_count": config.overrideConflicts.count,
                        "conflicts": conflictPayload,
                    ]
                    if !config.clearedInheritedKeys.isEmpty {
                        overrideFields["cleared_inherited_keys"] = config.clearedInheritedKeys
                    }
                    telemetry.logEvent("config.override_applied", fields: overrideFields)
                }
            }
            telemetry.logWSEvent(direction: "in", eventType: "connected", fields: ["backend": backend])

        case .disconnected(let reason):
            telemetry.logWSEvent(direction: "in", eventType: "disconnected", fields: ["reason": reason])
            cancelSpeechStoppedWatchdog()
            discardPendingSpeculative(reason: "cancelled")
            cancelSpeculativePromotionInFlight()
            activePromotedSpeculativeID = nil
            resetCancelledUtteranceTracking()
            clearDeferredPreemptedVoiceState(clearBuffer: true)
            voiceUtteranceActive = false
            awaitingVoiceUtteranceFinal = false
            clearActiveTurnFollowUpSpeech()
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
                invalidatePendingReviewForLifecycle(reason: "disconnected")
                clearPendingVoiceTranscriptionHUD(cancelAwaitingFinal: false)
                state.blossomStatus.clearTaskTitle()
                state.phase = .idle
                state.statusText = "就绪 · \(config.voiceHotkeyDisplayLabel) 唤醒"
            }

        case .speechDiscarded(let reason):
            let uid = incomingUID ?? activeVoiceTelemetryUtteranceID
            _ = matchPartialBrake(uid: incomingUID, itemID: nil, consume: true)
            if let uid {
                pendingBargeInUtteranceUIDs.remove(uid)
                voiceUtteranceLedger.insert(uid, .resolved)
                resolveActiveTurnFollowUpSpeech(uid)
            } else {
                clearActiveTurnFollowUpSpeech()
            }
            if reason.allowsCommitRelease {
                releaseVoiceHold(uid)
            } else if let uid, voiceHolds[uid] != nil {
                failClosedHold(forUtteranceID: uid, reason: "speech_discarded_\(reason.rawValue)")
            } else if uid == nil && !voiceHolds.isEmpty {
                failClosedHold(forUtteranceID: nil, reason: "speech_discarded_\(reason.rawValue)")
            }
            guard uid == activeVoiceTelemetryUtteranceID else { return }
            activeVoiceTelemetryUtteranceID = nil
            voiceUtteranceActive = false
            speechChainTracker.pruneExpiredDeferredFragments(at: monotonicNowProvider())
            if let cid = speechChainTracker.activeChain?.chainID,
               speechChainTracker.matchesChain(utteranceID: incomingUID, chainID: cid),
               speechChainTracker.activeChain?.hasDeferredBoundary == false {
                speechChainTracker.endChain(cid)
                let sidecar = cloudDecisionSidecar
                Task { await sidecar.endChain(cid) }
                if activeEarlyPlannerTurn?.speechChainID == cid, activeEarlyPlannerTurn?.isRunning == false {
                    activeEarlyPlannerTurn = nil
                }
            }
            if !hasActiveTurn && !isPromotingSpeculative {
                cancelSpeechStoppedWatchdog()
                awaitingVoiceUtteranceFinal = false
                activeUtteranceID = nil
                discardPendingSpeculative(reason: "cancelled")
                // Preserve an in-flight or completed static-desktop visual KV warmup across benign
                // breath pauses / short discards so the next clause still hits the visual KV cache.
                invalidatePrewarmedFrames(preserveVisualWarmup: true)
                clearPendingVoiceTranscriptionHUD(cancelAwaitingFinal: false)
                _ = flushDeferredVoiceFragmentsIfNeeded(reason: "newer_speech_discarded")
            }

        case .speechStarted:
            // Clear any anonymous partial brake immediately on a new onset while preserving
            // UID/itemID-keyed pending partial-brake revisions across newer speech onsets.
            hasAnonymousPartialBrake = false
            if let incomingUID, voiceUtteranceLedger.contains(incomingUID, .resolved) { return }
            if isScreenLockedNow() {
                quarantineVoiceUtteranceWhileLocked(uid: incomingUID)
                invalidateCachedFramesForScreenLock()
                return
            }
            let speechStartReviewID: UUID? = (appSession.currentPendingReview?.phase == .awaitingUser)
                ? appSession.currentPendingReview?.id
                : nil
            recordSpeechStartReviewBinding(uid: incomingUID, reviewID: speechStartReviewID)
            let cancelledSemanticVerify = cancelSpeculativeSemanticVerification()
            discardPendingSpeculative(reason: "cancelled")
            guard state.isVoiceActive, !state.isMuted else {
                endSpeechChainIfPresent(cancelledSemanticVerify?.chainID)
                return
            }
            let previousTelemetryUID = activeVoiceTelemetryUtteranceID
            let isIdleOrReady = !hasActiveTurn && !isPromotingSpeculative
            let preemptedAwaitingFinal = isIdleOrReady && awaitingVoiceUtteranceFinal
            if isIdleOrReady, let cancelledSemanticVerify {
                let verifyNow = monotonicNowProvider()
                let priorPrompt = cancelledSemanticVerify.finalPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                if !priorPrompt.isEmpty,
                   !ActiveTurnBargeInGuard.isExplicitCancelOrStopUtterance(priorPrompt),
                   VoiceBrakeClassifier.classifyBrakeIntent(priorPrompt) == .none {
                    pruneUnactedVoiceBuffer(now: verifyNow)
                    if let eviction = unactedVoiceBuffer.record(
                        fragment: priorPrompt,
                        at: verifyNow,
                        now: verifyNow,
                        telemetryUtteranceID: cancelledSemanticVerify.utteranceID
                    ) {
                        logUnactedFragmentEvicted(eviction)
                    }
                    hasDeferredPreemptedVoiceFragments = !unactedVoiceBuffer.isEmpty
                    _ = speechChainTracker.recordDeferredFinal(
                        priorPrompt,
                        utteranceID: cancelledSemanticVerify.utteranceID,
                        at: verifyNow
                    )
                }
            }
            if isIdleOrReady {
                cancelSpeechStoppedWatchdog()
                if let prevID = activeUtteranceID, !prevID.isEmpty {
                    recordStoppedOrSupersededUtteranceID(prevID)
                    if preemptedAwaitingFinal {
                        recordPreemptedUtteranceID(prevID)
                        if let previousTelemetryUID, !previousTelemetryUID.isEmpty {
                            preemptedTelemetryUtteranceIDByItemID[prevID] = previousTelemetryUID
                        }
                    }
                } else if preemptedAwaitingFinal {
                    pendingAnonymousPreemptedFinalCount += 1
                    if let previousTelemetryUID, !previousTelemetryUID.isEmpty {
                        pendingAnonymousPreemptedTelemetryUtteranceIDs.append(previousTelemetryUID)
                    }
                }
            }
            let startedTelemetryUID = incomingUID ?? telemetry.allocateVoiceUtteranceID()
            activeVoiceTelemetryUtteranceID = startedTelemetryUID
            recordSpeechStartReviewBinding(uid: startedTelemetryUID, reviewID: speechStartReviewID)
            recordSpeechStartPTTBinding(uid: incomingUID, active: isPushToTalkActive)
            recordSpeechStartPTTBinding(uid: startedTelemetryUID, active: isPushToTalkActive)
            let startNow = monotonicNowProvider()
            let continuingActiveEarlyTurnChain: Bool = {
                guard let early = activeEarlyPlannerTurn,
                      early.isRunning,
                      speechChainTracker.activeChain?.chainID == early.speechChainID,
                      speechChainTracker.canInherit(at: startNow) else {
                    return false
                }
                _ = speechChainTracker.onSpeechStarted(
                    utteranceID: startedTelemetryUID,
                    at: startNow,
                    hasUnactedPrior: true
                )
                return true
            }()
            if !isIdleOrReady {
                recordActiveTurnFollowUpSpeech(startedTelemetryUID)
                if continuingActiveEarlyTurnChain {
                    if !startedTelemetryUID.isEmpty {
                        pendingBargeInUtteranceUIDs.insert(startedTelemetryUID)
                    }
                } else {
                    holdVoiceCommit(startedTelemetryUID, timeout: 90)
                }
            }
            telemetry.logEvent("voice.speech_started", fields: [
                "utterance_id": startedTelemetryUID,
                "has_active_turn": hasActiveTurn,
            ])
            if config.speakerAdmissionMode != .off {
                speakerAudioTap.markSpeechStarted(utteranceID: startedTelemetryUID)
            }
            guard isIdleOrReady else {
                // Refresh speech-onset app identity to the live frontmost app on active-turn barge-in
                // without spawning a wasted prewarm capture task while the turn is running (Issue #73).
                let liveFront = currentFrontmostIdentity()
                let liveWindowID = currentFrontmostWindowID(forPID: liveFront.pid)
                let liveDisplayID = currentActiveDisplayID()
                speechOnsetSnapshot = SpeechOnsetSnapshot(
                    onsetAppPID: liveFront.pid,
                    onsetAppName: liveFront.name,
                    onsetBundleID: liveFront.bundleID,
                    onsetWindowID: liveWindowID,
                    onsetDisplayID: liveDisplayID,
                    prewarmedFrame: nil
                )
                if continuingActiveEarlyTurnChain {
                    voiceUtteranceActive = true
                    awaitingVoiceUtteranceFinal = false
                }
                return
            }
            pruneUnactedVoiceBuffer(now: startNow)
            let hasUnactedPriorForChain = preemptedAwaitingFinal
                || hasDeferredPreemptedVoiceFragments
                || !unactedVoiceBuffer.isEmpty
                || (activeEarlyPlannerTurn != nil
                    && speechChainTracker.activeChain?.chainID == activeEarlyPlannerTurn?.speechChainID)
            let (_, inheritedChain) = speechChainTracker.onSpeechStarted(
                utteranceID: startedTelemetryUID,
                at: startNow,
                hasUnactedPrior: hasUnactedPriorForChain
            )
            if executionPermit.isRevoked {
                executionPermit = ExecutionPermit()
            }
            if !inheritedChain {
                cancelEarlyHandoffVerification()
                activeEarlyPlannerTurn = nil
                pendingEarlyPartialHeaderNotice = nil
                beginPartialClauseTimeline(utteranceID: startedTelemetryUID, at: startNow)
            }
            if config.cloudDecisionMode != .off {
                let sidecar = cloudDecisionSidecar
                Task { await sidecar.warmUp() }
            }
            voiceUtteranceActive = true
            awaitingVoiceUtteranceFinal = false
            activeUtteranceID = nil
            lastSpeechStoppedAt = nil
            transcriptBuffer = ""
            state.lastError = nil
            state.transcriptFeedback.clear()
            state.requestNarrationInterrupt(.newVoiceTurn)
            state.phase = .listening
            state.statusText = "正在聆听…"
            startSpeechOnsetPrewarm(overwriteSnapshot: true)

        case .speechStopped:
            if matchPartialBrake(uid: incomingUID, itemID: nil, consume: false) { return }
            let duplicateCandidateUID: String? = incomingUID ?? (
                (activeVoiceTelemetryUtteranceID?.isEmpty == false) ? activeVoiceTelemetryUtteranceID : nil
            )
            if let uid = duplicateCandidateUID, voiceUtteranceLedger.contains(uid, .resolved) { return }
            if let dupUID = duplicateCandidateUID,
               voiceUtteranceLedger.contains(dupUID, .stopped) {
                if state.isVoiceActive && !state.isMuted
                    && !hasActiveTurn && !isPromotingSpeculative
                    && config.speculativePartialASREnabled
                    && realtime.supportsSpeculativeResponses {
                    logSpeculativeSkipped(reason: "duplicate_utterance", utteranceID: dupUID)
                }
                return
            }
            voiceUtteranceActive = false
            guard state.isVoiceActive, !state.isMuted else { return }
            if isScreenLockedNow() {
                quarantineVoiceUtteranceWhileLocked(
                    uid: incomingUID,
                    itemID: realtime.lastSpeechStoppedItemID()
                )
                invalidateCachedFramesForScreenLock()
                return
            }
            let stoppedTelemetryUID: String
            if let incomingUID {
                stoppedTelemetryUID = incomingUID
                if activeVoiceTelemetryUtteranceID == nil {
                    activeVoiceTelemetryUtteranceID = incomingUID
                }
            } else if let current = activeVoiceTelemetryUtteranceID, !current.isEmpty {
                stoppedTelemetryUID = current
            } else {
                let allocated = telemetry.allocateVoiceUtteranceID()
                activeVoiceTelemetryUtteranceID = allocated
                stoppedTelemetryUID = allocated
            }
            voiceUtteranceLedger.insert(stoppedTelemetryUID, .stopped)
            let stopNow = monotonicNowProvider()
            speechChainTracker.onSpeechStopped(utteranceID: incomingUID, at: stopNow)
            telemetry.logEvent("voice.speech_stopped", fields: [
                "utterance_id": stoppedTelemetryUID,
                "has_active_turn": hasActiveTurn,
            ])
            if config.speakerAdmissionMode != .off {
                let stoppedMetrics = realtime.lastSpeechStoppedUtteranceMetrics()
                let voicedMs = stoppedMetrics.map { Int($0.speechDurationMs.rounded()) }
                speakerAudioTap.markSpeechStopped(
                    utteranceID: stoppedTelemetryUID,
                    voicedDurationMs: voicedMs
                )
            }
            let stoppedMatchesRunningEarlyTurn: Bool = {
                guard let early = activeEarlyPlannerTurn, early.isRunning else { return false }
                return speechChainTracker.matchesChain(
                    utteranceID: incomingUID,
                    chainID: early.speechChainID
                )
            }()
            if hasActiveTurn || isPromotingSpeculative {
                recordActiveTurnFollowUpSpeech(stoppedTelemetryUID)
                if stoppedMatchesRunningEarlyTurn {
                    if !stoppedTelemetryUID.isEmpty {
                        pendingBargeInUtteranceUIDs.insert(stoppedTelemetryUID)
                    }
                } else {
                    let holdTimeout = (speechStoppedFinalTimeoutSeconds.isFinite && speechStoppedFinalTimeoutSeconds > 0)
                        ? speechStoppedFinalTimeoutSeconds
                        : 35.0
                    holdVoiceCommit(stoppedTelemetryUID, timeout: holdTimeout)
                }
            } else {
                awaitingVoiceUtteranceFinal = true
                if let stoppedItemID = realtime.lastSpeechStoppedItemID(),
                   !stoppedItemID.isEmpty,
                   !stoppedOrSupersededUtteranceIDs.contains(stoppedItemID),
                   !cancelledUtteranceIDs.contains(stoppedItemID) {
                    activeUtteranceID = stoppedItemID
                }
                lastSpeechStoppedAt = stopNow
                markSpeechStoppedForClauseTimeline(utteranceID: stoppedTelemetryUID, at: stopNow)
                let authoritativePartial = realtime.lastSpeechStoppedPartialTranscript(
                    forUtteranceID: stoppedTelemetryUID
                )
                let currentPartial = (authoritativePartial ?? transcriptBuffer)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                // Expiry is a speech lifecycle event, independent of whether we speculate.
                pruneUnactedVoiceBuffer()
                if let authoritativePartial, speechChainTracker.activeChain?.utteranceIDs.last == stoppedTelemetryUID {
                    _ = speechChainTracker.updateLivePartial(authoritativePartial, utteranceID: stoppedTelemetryUID, at: stopNow)
                }
                // Stay visually in `.listening` (cyan) until an actual non-empty final transcript
                // launches a turn (`submitPrompt` / `adoptPromotedSpeculativeTurn`), preventing
                // cyan -> purple -> cyan flicker on coughs, key clicks, or empty ASR completions.
                state.statusText = "转写中…"
                state.transcriptFeedback.showTranscribing(partialText: currentPartial.isEmpty ? transcriptBuffer : currentPartial)
                armSpeechStoppedWatchdog()
                if !currentPartial.isEmpty {
                    maybeLaunchSpeculativeInference(
                        partialText: currentPartial,
                        utteranceMetrics: realtime.lastSpeechStoppedUtteranceMetrics(),
                        telemetryUtteranceID: stoppedTelemetryUID
                    )
                }
            }

        case .asrCommitTimedOut(let utteranceID, let itemID, _):
            handleASRCommitTimedOut(
                utteranceID: utteranceID,
                itemID: itemID,
                telemetryUtteranceID: incomingUID
            )

        case .stablePartialTranscript(let text, let metrics, let itemID):
            let normalizedItemID = (itemID?.isEmpty == false) ? itemID : nil
            if isScreenLockedNow() {
                quarantineVoiceUtteranceWhileLocked(uid: incomingUID, itemID: normalizedItemID)
                invalidateCachedFramesForScreenLock()
                return
            }
            if matchPartialBrake(uid: incomingUID, itemID: normalizedItemID, consume: false) { return }
            if let uid = incomingUID, voiceUtteranceLedger.contains(uid, .resolved) { return }
            if handlePartialTranscriptDuringActiveReview(text, metrics: metrics, uid: incomingUID, itemID: normalizedItemID) {
                return
            }
            if hasActiveTurn || isPromotingSpeculative {
                checkPartialBrake(text, metrics: metrics, uid: incomingUID, itemID: normalizedItemID)
                return
            }
            guard !hasActiveTurn, !isPromotingSpeculative, state.isVoiceActive, !state.isMuted else { return }
            if let itemID, !itemID.isEmpty {
                if cancelledUtteranceIDs.contains(itemID) || stoppedOrSupersededUtteranceIDs.contains(itemID) {
                    return
                }
                if let current = activeUtteranceID, current != itemID, awaitingVoiceUtteranceFinal {
                    return
                }
                activeUtteranceID = itemID
            } else {
                guard pendingAnonymousCancelledFinalCount == 0 || voiceUtteranceActive else { return }
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let stablePartialNow = monotonicNowProvider()
            recordAdmittedPartialSpeechActivity(trimmed, utteranceID: incomingUID, at: stablePartialNow)
            recordPartialForClauseTimeline(
                trimmed,
                utteranceID: incomingUID,
                at: stablePartialNow,
                isStablePartial: true
            )
            if transcriptBuffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                transcriptBuffer = trimmed
                state.liveTranscript = trimmed
                if !awaitingVoiceUtteranceFinal {
                    state.transcriptFeedback.showListeningPartial(trimmed)
                }
            }

        case .userTranscript(let text, let isFinal, let utteranceMetrics, let itemID):
            let normalizedItemID = (itemID?.isEmpty == false) ? itemID : nil
            if isScreenLockedNow() {
                if isFinal && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    _ = blockVoiceTurnIfScreenLocked(
                        stage: "transcript_final",
                        utteranceID: incomingUID ?? activeVoiceTelemetryUtteranceID,
                        itemID: normalizedItemID
                    )
                } else {
                    quarantineVoiceUtteranceWhileLocked(uid: incomingUID, itemID: normalizedItemID)
                    invalidateCachedFramesForScreenLock()
                }
                return
            }
            if matchPartialBrake(uid: incomingUID, itemID: normalizedItemID, consume: isFinal) {
                guard isFinal else { return }
                // A stop prefix ("不要" / "不对") can grow into a replacement request ("不要太快" /
                // "不对，打开 Chrome"). Never revive the old plan; route a non-brake Final cleanly
                // whether the session is idle, awaiting a newer onset, or already running a newer turn.
                if let uid = incomingUID {
                    voiceUtteranceLedger.insert(uid, .resolved)
                    resolveActiveTurnFollowUpSpeech(uid)
                }
                if let id = normalizedItemID { recordStoppedOrSupersededUtteranceID(id) }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, !state.isMuted {
                    // Never fall back to a newer utterance's `activeVoiceTelemetryUtteranceID` when a
                    // partial-brake Final lacks `uid` (matched only by `itemID`): fail closed in PTT mode.
                    let resolvedBrakeUID = incomingUID
                    if hasActiveTurn || isPromotingSpeculative {
                        discardPendingSpeculative(reason: "cancelled")
                        let executing = replyState.executingCommandKind.map { $0 != .sleep } ?? false
                        let unacted = isPromotingSpeculative || (isUnactedVoiceTurn && !executing)
                        switch voiceRouter.route(trimmed, metrics: utteranceMetrics, unacted: unacted) {
                        case .brake, .ignore:
                            break
                        case .steer:
                            let admission = evaluateRewrittenPartialBrakeAdmission(
                                trimmed,
                                utteranceMetrics: utteranceMetrics,
                                utteranceID: resolvedBrakeUID
                            )
                            guard admission.shouldProceed else { return }
                            pendingVoiceAdmissionContext = admission.pendingContext
                            routeAdmittedSteering(trimmed, uid: incomingUID ?? normalizedItemID ?? telemetry.allocateVoiceUtteranceID())
                        case .merge:
                            let admission = evaluateRewrittenPartialBrakeAdmission(
                                trimmed,
                                utteranceMetrics: utteranceMetrics,
                                utteranceID: resolvedBrakeUID
                            )
                            guard admission.shouldProceed else { return }
                            pendingVoiceAdmissionContext = admission.pendingContext
                            submitVoiceFallback(trimmed, onset: nil, utteranceID: incomingUID)
                        }
                    } else {
                        let routeDecision = voiceRouter.route(trimmed, metrics: utteranceMetrics, unacted: false)
                        if routeDecision == .steer || routeDecision == .merge {
                            let admission = evaluateRewrittenPartialBrakeAdmission(
                                trimmed,
                                utteranceMetrics: utteranceMetrics,
                                utteranceID: resolvedBrakeUID
                            )
                            guard admission.shouldProceed else {
                                return
                            }
                            let newerSpeechActive =
                                (voiceUtteranceActive || awaitingVoiceUtteranceFinal)
                                && incomingUID != nil
                                && activeVoiceTelemetryUtteranceID != nil
                                && incomingUID != activeVoiceTelemetryUtteranceID
                            if newerSpeechActive {
                                let now = monotonicNowProvider()
                                pruneUnactedVoiceBuffer(now: now)
                                if let eviction = unactedVoiceBuffer.record(
                                    fragment: trimmed,
                                    at: now,
                                    now: now,
                                    telemetryUtteranceID: incomingUID,
                                    allowCompoundRedirect: true
                                ) {
                                    logUnactedFragmentEvicted(eviction)
                                }
                                hasDeferredPreemptedVoiceFragments = !unactedVoiceBuffer.isEmpty
                                discardPendingSpeculative(reason: "cancelled")
                            } else {
                                pendingVoiceAdmissionContext = admission.pendingContext
                                submitVoiceFallback(trimmed, onset: nil, utteranceID: incomingUID)
                            }
                        }
                    }
                }
                return
            }
            if let uid = incomingUID, voiceUtteranceLedger.contains(uid, .resolved) { return }
            if !isFinal {
                if handlePartialTranscriptDuringActiveReview(text, metrics: utteranceMetrics, uid: incomingUID, itemID: normalizedItemID) {
                    return
                }
                if hasActiveTurn || isPromotingSpeculative {
                    checkPartialBrake(text, metrics: utteranceMetrics, uid: incomingUID, itemID: normalizedItemID)
                    if let early = activeEarlyPlannerTurn,
                       early.isRunning,
                       speechChainTracker.matchesChain(utteranceID: incomingUID, chainID: early.speechChainID) {
                        let trimmedPartial = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmedPartial.isEmpty {
                            speechChainTracker.updateLivePartial(
                                trimmedPartial,
                                utteranceID: incomingUID,
                                at: monotonicNowProvider()
                            )
                            if VoiceBrakeClassifier.classifyBrakeIntent(trimmedPartial) != .none {
                                brakeVoice(
                                    uid: incomingUID,
                                    holdUID: incomingUID ?? activeVoiceTelemetryUtteranceID,
                                    partial: true,
                                    itemID: normalizedItemID
                                )
                            }
                        }
                    }
                    return
                }
            }
            if isFinal {
                // A cancelled item without a UID may belong to an older utterance, not the current hold.
                if let uid = incomingUID { voiceUtteranceLedger.insert(uid, .resolved) }
                if let id = normalizedItemID {
                    recordStoppedOrSupersededUtteranceID(id)
                    if cancelledUtteranceIDs.remove(id) != nil {
                        resolveActiveTurnFollowUpSpeech(incomingUID)
                        let newerUtteranceInProgress =
                            (activeUtteranceID != nil && activeUtteranceID != id)
                            || voiceUtteranceActive
                            || awaitingVoiceUtteranceFinal
                        if !newerUtteranceInProgress {
                            cancelSpeechStoppedWatchdog()
                            discardPendingSpeculative(reason: "cancelled")
                            invalidatePrewarmedFrames(preserveVisualWarmup: true)
                            transcriptBuffer = ""
                            lastSpeechStoppedAt = nil
                            if incomingUID == nil || incomingUID == activeVoiceTelemetryUtteranceID {
                                activeVoiceTelemetryUtteranceID = nil
                            }
                        }
                        telemetry.logEvent("voice.cancelled_transcript_discarded", fields: [
                            "raw_length": text.count,
                            "had_active_turn": hasActiveTurn,
                            "item_id": id,
                            "preserved_newer_utterance": newerUtteranceInProgress,
                        ])
                        if !hasActiveTurn && !newerUtteranceInProgress {
                            state.liveTranscript = ""
                            state.transcriptFeedback.clear()
                            state.phase = state.isVoiceActive ? (state.isMuted ? .muted : .listening) : .idle
                            state.statusText = state.isVoiceActive
                                ? (state.isMuted ? "已静音" : "正在聆听…")
                                : "就绪 · \(config.voiceHotkeyDisplayLabel) 唤醒"
                        }
                        return
                    }
                } else if pendingAnonymousCancelledFinalCount > 0 {
                    pendingAnonymousCancelledFinalCount -= 1
                    let newerUtteranceInProgress = voiceUtteranceActive || awaitingVoiceUtteranceFinal
                    if !newerUtteranceInProgress {
                        cancelSpeechStoppedWatchdog()
                        discardPendingSpeculative(reason: "cancelled")
                        invalidatePrewarmedFrames(preserveVisualWarmup: true)
                        transcriptBuffer = ""
                        lastSpeechStoppedAt = nil
                        if incomingUID == nil || incomingUID == activeVoiceTelemetryUtteranceID {
                            activeVoiceTelemetryUtteranceID = nil
                        }
                    }
                    telemetry.logEvent("voice.cancelled_transcript_discarded", fields: [
                        "raw_length": text.count,
                        "had_active_turn": hasActiveTurn,
                        "remaining_cancelled": pendingAnonymousCancelledFinalCount,
                        "preserved_newer_utterance": newerUtteranceInProgress,
                    ])
                    if !hasActiveTurn && !newerUtteranceInProgress {
                        state.liveTranscript = ""
                        state.transcriptFeedback.clear()
                        state.phase = state.isVoiceActive ? (state.isMuted ? .muted : .listening) : .idle
                        state.statusText = state.isVoiceActive
                            ? (state.isMuted ? "已静音" : "正在聆听…")
                            : "就绪 · \(config.voiceHotkeyDisplayLabel) 唤醒"
                    }
                    return
                }

                let finalUID = incomingUID ?? activeVoiceTelemetryUtteranceID
                // Release only this utterance, after routing has closed the old plan if needed.
                defer { releaseVoiceHold(finalUID) }
                let uidMatchesActive: Bool = {
                    guard let incomingUID else { return true }
                    guard let currentUID = activeVoiceTelemetryUtteranceID else { return false }
                    return incomingUID == currentUID
                }()
                let finalPrompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !finalPrompt.isEmpty {
                    let matchedPreempted = (!hasActiveTurn && !isPromotingSpeculative)
                        ? consumePreemptedOlderUtteranceMatch(normalizedItemID: normalizedItemID)
                        : false
                    let mismatchedIncomingUIDWhileAwaiting =
                        !hasActiveTurn
                        && !isPromotingSpeculative
                        && (voiceUtteranceActive || awaitingVoiceUtteranceFinal)
                        && incomingUID != nil
                        && activeVoiceTelemetryUtteranceID != nil
                        && incomingUID != activeVoiceTelemetryUtteranceID
                    let isPreemptedOlderUtterance = matchedPreempted || mismatchedIncomingUIDWhileAwaiting
                    if isPreemptedOlderUtterance {
                        let poppedPreemptedUID = popPreemptedTelemetryUtteranceID(normalizedItemID: normalizedItemID)
                        let preemptedUID = incomingUID ?? poppedPreemptedUID
                        if !matchedPreempted, let uid = preemptedUID, !uid.isEmpty {
                            let staleItemIDs = preemptedTelemetryUtteranceIDByItemID
                                .filter { $0.value == uid }
                                .map(\.key)
                            for staleID in staleItemIDs {
                                preemptedTelemetryUtteranceIDByItemID.removeValue(forKey: staleID)
                                preemptedUtteranceIDs.remove(staleID)
                            }
                        }
                        if ActiveTurnBargeInGuard.isExplicitCancelOrStopUtterance(finalPrompt) {
                            let discardedBuffered = unactedVoiceBuffer.clearAndCount()
                            hasDeferredPreemptedVoiceFragments = false
                            if let cid = speechChainTracker.activeChain?.chainID {
                                let sidecar = cloudDecisionSidecar
                                Task { await sidecar.endChain(cid) }
                            }
                            speechChainTracker.reset()
                            if discardedBuffered > 0 {
                                telemetry.logEvent("voice.unacted_discarded", fields: [
                                    "reason": "explicit_cancel",
                                    "discarded_count": discardedBuffered,
                                ])
                            }
                        } else {
                            let admission = evaluateVoiceAdmissionForFinal(
                                finalPrompt,
                                utteranceMetrics: utteranceMetrics,
                                utteranceID: preemptedUID
                            )
                            guard admission.shouldProceed else {
                                return
                            }
                            let now = monotonicNowProvider()
                            pruneUnactedVoiceBuffer(now: now)
                            if let eviction = unactedVoiceBuffer.record(
                                fragment: finalPrompt,
                                at: now,
                                now: now,
                                telemetryUtteranceID: preemptedUID
                            ) {
                                logUnactedFragmentEvicted(eviction)
                            }
                            hasDeferredPreemptedVoiceFragments = !unactedVoiceBuffer.isEmpty
                            discardPendingSpeculative(reason: "cancelled")
                            let recordedChain = speechChainTracker.recordDeferredFinal(
                                finalPrompt,
                                utteranceID: preemptedUID,
                                at: now
                            )
                            if activeEarlyPlannerTurn == nil,
                               speechChainTracker.activeChain?.earlyPlannerDispatched != true {
                                speechChainTracker.reconcileDeferredFragments(
                                    retainingUtteranceIDs: Set(unactedVoiceBuffer.retainedUtteranceIDs),
                                    maxCount: unactedVoiceBuffer.count
                                )
                            }
                            let updatedChain = recordedChain != nil ? speechChainTracker.activeChain : nil
                            var deferFields: [String: Any] = [
                                "buffered_count": unactedVoiceBuffer.count,
                                "voice_utterance_active": voiceUtteranceActive,
                                "awaiting_newer_final": awaitingVoiceUtteranceFinal,
                            ]
                            if let preemptedUID, !preemptedUID.isEmpty {
                                deferFields["utterance_id"] = preemptedUID
                            }
                            if let cid = updatedChain?.chainID {
                                deferFields["chain_id"] = cid
                            }
                            telemetry.logEvent("voice.fragment_deferred_while_speaking", fields: deferFields)
                            // Immediately evaluate the unified Layer-0/Layer-1 router on the buffered
                            // finalized prior clause (`u001`) + any live partial (`u002`) so complete
                            // deferred leading steps dispatch Stage #1 early while the user keeps speaking!
                            if let updatedChain,
                               !updatedChain.combinedChainText.isEmpty,
                               !hasActiveTurn,
                               !isPromotingSpeculative {
                                evaluateUnifiedVoiceChainSidecar(
                                    partialText: updatedChain.livePartialText,
                                    utteranceID: activeVoiceTelemetryUtteranceID,
                                    at: now,
                                    allowEmptyLivePartialWithDeferredPrefix: true,
                                    isDeferredFinalEvaluation: true
                                )
                            }
                        }
                        return
                    }

                    let resolvedFinalUID = incomingUID ?? activeVoiceTelemetryUtteranceID
                    let belongsToCurrentUtterance = uidMatchesActive
                        && ((normalizedItemID == nil)
                            || (activeUtteranceID == nil)
                            || (activeUtteranceID == normalizedItemID))
                    if belongsToCurrentUtterance {
                        cancelSpeechStoppedWatchdog()
                        awaitingVoiceUtteranceFinal = false
                        voiceUtteranceActive = false
                        activeUtteranceID = nil
                        activeVoiceTelemetryUtteranceID = nil
                    }
                    let wasPartialCancelledReview = consumePartialCancelledReviewUtterance(
                        uid: incomingUID ?? finalUID,
                        itemID: normalizedItemID
                    )
                    if wasPartialCancelledReview {
                        _ = consumeSpeechStartReviewBinding(uid: finalUID)
                        switch voiceRouter.route(finalPrompt, metrics: utteranceMetrics, unacted: false) {
                        case .brake, .ignore:
                            // Pure cancel phrase already cancelled the review on partial; no duplicate interrupt.
                            return
                        case .steer, .merge:
                            // Compound correction (e.g. "别发，改成明天下午再发"): flow into normal steering/submission!
                            break
                        }
                    } else if handleFinalTranscriptDuringActiveReview(
                        finalPrompt,
                        metrics: utteranceMetrics,
                        finalUID: finalUID
                    ) {
                        return
                    }
                    let admission = evaluateVoiceAdmissionForFinal(
                        finalPrompt,
                        utteranceMetrics: utteranceMetrics,
                        utteranceID: resolvedFinalUID
                    )
                    guard admission.shouldProceed else {
                        discardPendingSpeculative(reason: "voice_admission_suppressed")
                        if !hasActiveTurn {
                            state.liveTranscript = ""
                            state.transcriptFeedback.clear()
                            state.phase = state.isVoiceActive ? (state.isMuted ? .muted : .listening) : .idle
                            state.statusText = state.isVoiceActive
                                ? (state.isMuted ? "已静音" : "正在聆听…")
                                : "就绪 · \(config.voiceHotkeyDisplayLabel) 唤醒"
                        }
                        return
                    }
                    pendingVoiceAdmissionContext = admission.pendingContext
                    if let early = activeEarlyPlannerTurn,
                       speechChainTracker.matchesChain(utteranceID: incomingUID, chainID: early.speechChainID) {
                        guard !state.isMuted else {
                            pendingVoiceAdmissionContext = nil
                            return
                        }
                        handleFinalForEarlyPlannerTurn(
                            finalPrompt: finalPrompt,
                            rawText: text,
                            utteranceID: resolvedFinalUID,
                            early: early
                        )
                        return
                    }
                    if hasActiveTurn || isPromotingSpeculative {
                        guard !state.isMuted else {
                            pendingVoiceAdmissionContext = nil
                            return
                        }
                        discardPendingSpeculative(reason: "cancelled")
                        let executing = replyState.executingCommandKind.map { $0 != .sleep } ?? false
                        let unacted = isPromotingSpeculative || (isUnactedVoiceTurn && !executing)
                        switch voiceRouter.route(finalPrompt, metrics: utteranceMetrics, unacted: unacted) {
                        case .brake:
                            pendingVoiceAdmissionContext = nil
                            brakeVoice(uid: resolvedFinalUID, partial: false)
                            return
                        case .steer:
                            routeAdmittedSteering(finalPrompt, uid: resolvedFinalUID ?? normalizedItemID ?? telemetry.allocateVoiceUtteranceID())
                            return
                        case .merge:
                            cancelSteerCoalesceTimerAndBuffer()
                            break
                        case .ignore(let reason):
                            pendingVoiceAdmissionContext = nil
                            var fields: [String: Any] = [
                                "reason": reason,
                                "text_preview": String(finalPrompt.prefix(80)),
                            ]
                            if let resolvedFinalUID, !resolvedFinalUID.isEmpty {
                                fields["utterance_id"] = resolvedFinalUID
                            }
                            if let metrics = utteranceMetrics {
                                fields["peak_rms"] = (metrics.peakRMS * 10000.0).rounded() / 10000.0
                                fields["mean_rms"] = (metrics.meanRMS * 10000.0).rounded() / 10000.0
                                fields["duration_ms"] = (metrics.speechDurationMs * 10.0).rounded() / 10.0
                            }
                            telemetry.logEvent("voice.barge_in_ignored", fields: fields)
                            return
                        }
                    }
                    let finalChainID = speechChainTracker.activeChain?.chainID
                    finalizePartialClauseTimeline(
                        finalText: finalPrompt,
                        utteranceID: resolvedFinalUID,
                        at: monotonicNowProvider()
                    )
                    transcriptBuffer = text
                    state.liveTranscript = text
                    let onset = speechOnsetSnapshot
                    if !hasActiveTurn && !isPromotingSpeculative && pendingSpeculativeTurn != nil {
                        handleFinalTranscriptWithPendingSpeculative(
                            finalPrompt: finalPrompt,
                            rawText: text,
                            onset: onset,
                            utteranceID: resolvedFinalUID,
                            finalChainID: finalChainID
                        )
                    } else {
                        endSpeechChainIfPresent(finalChainID)
                        submitPrompt(
                            finalPrompt,
                            source: "voice",
                            speechOnset: onset,
                            utteranceID: resolvedFinalUID
                        )
                    }
                } else {
                    // Guard late empty `.completed` from an older utterance A so it never wipes a newer active B's HUD/speculation.
                    let matchedPreemptedEmpty = (!hasActiveTurn && !isPromotingSpeculative)
                        ? consumePreemptedOlderUtteranceMatch(normalizedItemID: normalizedItemID)
                        : false
                    let mismatchedEmptyUIDWhileAwaiting =
                        !hasActiveTurn
                        && !isPromotingSpeculative
                        && (voiceUtteranceActive || awaitingVoiceUtteranceFinal)
                        && incomingUID != nil
                        && activeVoiceTelemetryUtteranceID != nil
                        && incomingUID != activeVoiceTelemetryUtteranceID
                    let isPreemptedOlderEmpty = matchedPreemptedEmpty || mismatchedEmptyUIDWhileAwaiting
                    let poppedPreemptedEmptyUID = isPreemptedOlderEmpty
                        ? popPreemptedTelemetryUtteranceID(normalizedItemID: normalizedItemID)
                        : nil
                    let belongsToActiveUtterance: Bool
                    if isPreemptedOlderEmpty || !uidMatchesActive {
                        belongsToActiveUtterance = false
                    } else if let id = normalizedItemID {
                        belongsToActiveUtterance = !voiceUtteranceActive
                            && (activeUtteranceID == nil || activeUtteranceID == id)
                    } else {
                        belongsToActiveUtterance = !voiceUtteranceActive
                    }
                    let resolvedEmptyUID = incomingUID
                        ?? poppedPreemptedEmptyUID
                        ?? (belongsToActiveUtterance ? activeVoiceTelemetryUtteranceID : nil)
                    var emptyFields: [String: Any] = [
                        "raw_length": text.count,
                        "had_active_turn": hasActiveTurn,
                        "preserved_newer_utterance": !belongsToActiveUtterance,
                    ]
                    if let resolvedEmptyUID, !resolvedEmptyUID.isEmpty {
                        emptyFields["utterance_id"] = resolvedEmptyUID
                    }
                    telemetry.logEvent("transcription.empty_completed", fields: emptyFields)
                    guard belongsToActiveUtterance else { return }
                    cancelSpeechStoppedWatchdog()
                    awaitingVoiceUtteranceFinal = false
                    voiceUtteranceActive = false
                    activeUtteranceID = nil
                    activeVoiceTelemetryUtteranceID = nil
                    discardPendingSpeculative(reason: "empty_final")
                    invalidatePrewarmedFrames(preserveVisualWarmup: true)
                    transcriptBuffer = ""
                    lastSpeechStoppedAt = nil
                    if !hasActiveTurn && flushDeferredVoiceFragmentsIfNeeded(reason: "empty_newer_final") {
                        return
                    }
                    if !hasActiveTurn {
                        state.liveTranscript = ""
                        state.transcriptFeedback.clear()
                        state.phase = state.isVoiceActive ? (state.isMuted ? .muted : .listening) : .idle
                        state.statusText = state.isVoiceActive
                            ? (state.isMuted ? "已静音" : "正在聆听…")
                            : "就绪 · \(config.voiceHotkeyDisplayLabel) 唤醒"
                    }
                }
            } else {
                guard !hasActiveTurn, !isPromotingSpeculative else { return }
                if let id = normalizedItemID {
                    if cancelledUtteranceIDs.contains(id) || stoppedOrSupersededUtteranceIDs.contains(id) {
                        return
                    }
                    // Lock activeUtteranceID once an utterance has stopped awaiting its Final so a late
                    // partial from an older utterance A can never hijack B's cancel target or HUD.
                    if let current = activeUtteranceID, current != id, awaitingVoiceUtteranceFinal {
                        return
                    }
                    activeUtteranceID = id
                } else {
                    guard pendingAnonymousCancelledFinalCount == 0 || voiceUtteranceActive else { return }
                }
                transcriptBuffer = text
                state.liveTranscript = text
                state.transcriptFeedback.showListeningPartial(text)
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    let partialAllowed = mayExtendUnactedBufferOnPartial(trimmed, utteranceID: incomingUID)
                    let partialNow = monotonicNowProvider()
                    if partialAllowed {
                        recordAdmittedPartialSpeechActivity(trimmed, utteranceID: incomingUID, at: partialNow)
                    }
                    recordPartialForClauseTimeline(
                        trimmed,
                        utteranceID: incomingUID,
                        at: partialNow,
                        isStablePartial: false
                    )
                    if partialAllowed {
                        evaluateUnifiedVoiceChainSidecar(
                            partialText: trimmed,
                            utteranceID: incomingUID,
                            at: partialNow
                        )
                    }
                    if prewarmedFrame == nil && speechOnsetTask == nil {
                        startSpeechOnsetPrewarm(overwriteSnapshot: false)
                    }
                }
            }

        case .responseCreated:
            responseInFlight = true
            cancelAllStreamingInkTexts()
            replyState.reset(continuing: true, preserveSpotlightVerification: true)
            state.blossomStatus.beginResponseTurn()
            if !hasActiveTurn {
                resetTurnLatencyMilestones(origin: monotonicNowProvider())
            }
            if let sentAt = turnPromptSentAt {
                lastRoundTripSeconds = max(0, CFAbsoluteTimeGetCurrent() - sentAt)
            }
            telemetry.logWSEvent(
                direction: "in",
                eventType: "response.created",
                round: activeTurnRound > 0 ? activeTurnRound : nil,
                callID: activeTurnCallID
            )
            if hasActiveTurn {
                state.phase = .responding
                state.statusText = "响应中…"
            }

        case .assistantTextDelta(let delta):
            guard !delta.isEmpty else { return }
            if !replyState.loggedFirstToken {
                replyState.loggedFirstToken = true
                telemetry.logAssistantFirstToken(
                    delta,
                    round: activeTurnRound > 0 ? activeTurnRound : nil,
                    callID: activeTurnCallID
                )
                if let sentAt = turnPromptSentAt {
                    let firstTokenMs = max(0, (CFAbsoluteTimeGetCurrent() - sentAt) * 1000.0)
                    telemetry.logProtocolTiming(
                        stage: "first_token",
                        commandProtocol: "skydive_31",
                        latencyMs: firstTokenMs,
                        schemaPromptChars: lastSyncedSystemPromptChars,
                        round: activeTurnRound > 0 ? activeTurnRound : nil,
                        callID: activeTurnCallID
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
                    telemetry.logAssistantFirstToken(
                        fullText,
                        round: activeTurnRound > 0 ? activeTurnRound : nil,
                        callID: activeTurnCallID
                    )
                }
                replyState.receivedTextDelta = true
                replyState.rawAssistantText = fullText
                consumeAssistantDelta(fullText)
            }

        case .responseDone:
            activePromotedSpeculativeID = nil
            telemetry.logWSEvent(
                direction: "in",
                eventType: "response.done",
                round: activeTurnRound > 0 ? activeTurnRound : nil,
                callID: activeTurnCallID
            )
            finalizeCurrentResponse(
                metadata: ResponseTerminalMetadata(outcome: .completed, responseStatus: "completed"),
                responseGeneration: responseGeneration
            )

        case .responseIncomplete:
            activePromotedSpeculativeID = nil
            telemetry.logWSEvent(
                direction: "in",
                eventType: "response.incomplete",
                round: activeTurnRound > 0 ? activeTurnRound : nil,
                callID: activeTurnCallID
            )
            finalizeCurrentResponse(
                metadata: ResponseTerminalMetadata(outcome: .incompleteUnknown(reason: nil), responseStatus: "incomplete"),
                responseGeneration: responseGeneration
            )

        case .responseTerminal(let metadata):
            activePromotedSpeculativeID = nil
            let wsEventType = (metadata.outcome == .completed) ? "response.done" : "response.incomplete"
            var wsFields: [String: Any] = ["outcome": metadata.outcome.telemetryStatus]
            if let reason = metadata.outcome.reasonDetail, !reason.isEmpty {
                wsFields["reason"] = reason
            }
            telemetry.logWSEvent(
                direction: "in",
                eventType: wsEventType,
                fields: wsFields,
                round: activeTurnRound > 0 ? activeTurnRound : nil,
                callID: activeTurnCallID
            )
            finalizeCurrentResponse(metadata: metadata, responseGeneration: responseGeneration)

        case .error(let message):
            telemetry.logWSEvent(direction: "in", eventType: "error", fields: ["message": message])
            if RealtimeEvent.isTranscriptionErrorMessage(message) {
                handleTranscriptionError(message, uid: incomingUID)
                return
            }
            activePromotedSpeculativeID = nil
            failActiveTurn(message, preserveYoungerActiveSpeech: true)
        }
    }

    private func handleTranscriptionError(_ message: String, uid: String?) {
        if let uid {
            pendingBargeInUtteranceUIDs.remove(uid)
            voiceUtteranceLedger.insert(uid, .resolved)
            resolveActiveTurnFollowUpSpeech(uid)
            _ = matchPartialBrake(uid: uid, itemID: nil, consume: true)
            if voiceHolds[uid] != nil {
                // Server ASR recognition/commit failure for a held utterance must NEVER authorize
                // Enter/Send: fail closed without marking unrelated younger holds resolved.
                failClosedHold(forUtteranceID: uid, reason: "correlated_transcription_error")
            } else {
                guard activeVoiceTelemetryUtteranceID == nil || activeVoiceTelemetryUtteranceID == uid else { return }
            }
        } else {
            clearActiveTurnFollowUpSpeech()
            if !voiceHolds.isEmpty {
                // Uncorrelated server error while a commit hold is active: fail closed without
                // releasing Enter or marking active speech `.resolved`.
                failClosedHold(forUtteranceID: nil, reason: "uncorrelated_transcription_error")
            }
        }
        cancelSpeechStoppedWatchdog()
        if RealtimeEvent.isTranscriptionConnectErrorMessage(message) {
            // Stop broken voice capture cleanly (preserving any active LLM/desktop command turn
            // and existing desktop annotations — error teardown must never clear user drawings
            // or fabricate a user-cleared reset notice).
            let activeTurnRunning = hasActiveTurn
            if state.isVoiceActive || isVoiceLiveActive {
                stopVoiceSession(
                    triggerConsolidation: false,
                    playCue: false,
                    clearDesktopAnnotations: false
                )
            }
            if activeTurnRunning {
                state.lastError = message
                telemetry.logError(message, context: "transcription_connect")
            } else {
                failActiveTurn(message)
            }
            return
        }
        if hasActiveTurn {
            // A background ASR error must never tear down or abort an active LLM/desktop command turn.
            awaitingVoiceUtteranceFinal = false
            voiceUtteranceActive = false
            activeUtteranceID = nil
            transcriptBuffer = ""
            lastSpeechStoppedAt = nil
            state.transcriptFeedback.clear()
            telemetry.logEvent("voice.transcription_error_ignored", fields: [
                "message": message,
                "has_active_turn": true,
            ])
            return
        }
        discardPendingSpeculative(reason: "cancelled")
        cancelSpeculativePromotionInFlight()
        invalidatePrewarmedFrames()
        clearPendingVoiceTranscriptionHUD(cancelAwaitingFinal: false)
        awaitingVoiceUtteranceFinal = false
        voiceUtteranceActive = false
        activeUtteranceID = nil
        state.blossomStatus.clearTaskTitle()
        state.phase = state.isVoiceActive ? (state.isMuted ? .muted : .listening) : .idle
        state.statusText = state.isVoiceActive
            ? (state.isMuted ? "已静音" : "正在聆听…")
            : "就绪 · \(config.voiceHotkeyDisplayLabel) 唤醒"
        telemetry.logError(message, context: "transcription")
    }

    private func consumeAssistantDelta(_ delta: String) {
        guard !delta.isEmpty else { return }
        let items = replyState.parser.feed(delta)
        handleParsedStreamItems(items)
        updatePartialLineStreamingPreview()
    }

    private func cancelActiveStreamingInkTextPreviewIfAny() {
        guard let active = replyState.activeStreamingInkText else { return }
        replyState.activeStreamingInkText = nil
        cancelStreamingInkText1(id: active.id)
    }

    private func canStreamInkText1PreviewNow() -> Bool {
        guard !replyState.abortedBatchOnError, !replyState.isLockedAgainstFurtherStreamItems else { return false }
        if let kind = replyState.executingCommandKind {
            if kind == .ink || kind == .annotationsClear || kind == .canvas || kind == .stop || kind == .hangup || Self.observationRequiringCommands.contains(kind) {
                return false
            }
        }
        for pending in pendingCommands {
            let kind = pending.command.kind
            if kind == .ink || kind == .annotationsClear || kind == .canvas || kind == .stop || kind == .hangup || Self.observationRequiringCommands.contains(kind) {
                return false
            }
        }
        return true
    }

    private func updatePartialLineStreamingPreview() {
        guard !replyState.insidePatchBlock,
              !replyState.abortedBatchOnError,
              !replyState.isLockedAgainstFurtherStreamItems else { return }
        switch replyState.parser.currentPartialPreview() {
        case .none:
            return

        case .inkText1(let preview):
            guard !replyState.dismissedStreamingText1, canStreamInkText1PreviewNow() else { return }
            let streamingID: UUID
            if let existing = replyState.activeStreamingInkText {
                streamingID = existing.id
                if existing.lastText == preview.text
                    && existing.point == preview.point
                    && existing.color == preview.color
                    && existing.size == preview.size
                    && existing.idName == preview.id
                    && existing.trackFace == preview.trackFace {
                    return
                }
            } else {
                streamingID = UUID()
            }
            if projectStreamingInkText1(id: streamingID, preview: preview) {
                replyState.activeStreamingInkText = ReplyTurnState.ActiveStreamingInkText(
                    id: streamingID,
                    lastText: preview.text,
                    point: preview.point,
                    color: preview.color,
                    size: preview.size,
                    idName: preview.id,
                    trackFace: preview.trackFace
                )
                state.currentTurnHasFormalVisualAnswer = true
                let trimmed = preview.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    emitTurnTTFMeaningfulIfNeeded(kind: "ink_text1", streamed: true)
                }
            }

        case .prose(let partialProse):
            let trimmed = partialProse.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            guard replyState.streamedPartialProse != trimmed else { return }
            replyState.streamedPartialProse = trimmed
            // Capture the exact first-visible-glyph timestamp with zero streaming delay, but defer
            // emitting `turn.ttf_meaningful(kind: "prose")` until the line commits (`\n`) or a normal
            // `.completed` response ends so single-delta safety refusals never log `ttf_meaningful`.
            if !activeTurnLoggedTTFMeaningful && pendingStreamedProseTTFMeaningfulMs == nil {
                pendingStreamedProseTTFMeaningfulMs = monotonicTurnElapsedMs()
            }
            if replyState.heldRefusalProseLine != nil {
                // A second prose line began streaming after a held first line -> flush held line cleanly.
                flushHeldRefusalProseLineIfNeeded()
            }
            if replyState.proseLines.isEmpty,
               replyState.heldRefusalProseLine == nil,
               !replyState.flushedDeferredRefusalProse,
               Self.shouldHoldRefusalProsePreview(trimmed, alreadyHolding: replyState.deferredRefusalProse != nil) {
                // Hold standardized English refusal prefix until either a non-refusal continuation
                // chunk arrives (immediate flush) or the terminal event arrives (zero English flash).
                replyState.deferredRefusalProse = trimmed
                return
            }
            if replyState.deferredRefusalProse != nil {
                replyState.deferredRefusalProse = nil
                replyState.flushedDeferredRefusalProse = true
            }
            let committedPrefix = replyState.proseLines.joined(separator: "\n")
            latestAssistantReply = committedPrefix.isEmpty ? trimmed : "\(committedPrefix)\n\(trimmed)"
            publishProseNarrationWithBackdropContrast(trimmed, isStreaming: true)
            state.transcriptFeedback.clearIfAcknowledged()
        }
    }

    private func resetTurnLatencyMilestones(origin: TimeInterval? = nil) {
        activeTurnLatencyOrigin = origin
        activeTurnLastMilestoneMs = 0.0
        activeTurnLoggedTTFAcknowledge = false
        activeTurnLoggedTTFMeaningful = false
        pendingStreamedProseTTFMeaningfulMs = nil
        activeTurnLoggedTTFAction = false
    }

    private func monotonicTurnElapsedMs() -> Double {
        let now = monotonicNowProvider()
        let origin = activeTurnLatencyOrigin ?? now
        if activeTurnLatencyOrigin == nil {
            activeTurnLatencyOrigin = origin
        }
        let rawMs = max(0.0, (now - origin) * 1000.0)
        let monoMs = max(activeTurnLastMilestoneMs, rawMs)
        activeTurnLastMilestoneMs = monoMs
        return (monoMs * 10.0).rounded() / 10.0
    }

    private func emitTurnTTFAcknowledgeIfNeeded(source: String) {
        guard !activeTurnLoggedTTFAcknowledge else { return }
        activeTurnLoggedTTFAcknowledge = true
        let ms = monotonicTurnElapsedMs()
        var fields: [String: Any] = [
            "ms_since_turn_start": ms,
            "source": source,
        ]
        if source == "voice", let stoppedAt = lastSpeechStoppedAt {
            let sinceStopMs = max(0.0, (monotonicNowProvider() - stoppedAt) * 1000.0)
            if sinceStopMs < 30_000.0 {
                fields["ms_since_speech_stop"] = (sinceStopMs * 10.0).rounded() / 10.0
            }
        }
        lastSpeechStoppedAt = nil
        telemetry.logEvent("turn.ttf_acknowledge", fields: fields)
    }

    private func emitTurnTTFMeaningfulIfNeeded(
        kind: String,
        streamed: Bool,
        overrideMs: Double? = nil
    ) {
        guard !activeTurnLoggedTTFMeaningful else { return }
        activeTurnLoggedTTFMeaningful = true
        let ms = overrideMs ?? monotonicTurnElapsedMs()
        state.transcriptFeedback.clearIfAcknowledged()
        telemetry.logEvent("turn.ttf_meaningful", fields: [
            "first_visible_glyph_ms": ms,
            "kind": kind,
            "streamed": streamed,
        ])
    }

    private func emitTurnTTFActionIfNeeded(tool: String) {
        guard !activeTurnLoggedTTFAction else { return }
        activeTurnLoggedTTFAction = true
        let ms = monotonicTurnElapsedMs()
        state.transcriptFeedback.clearIfAcknowledged()
        telemetry.logEvent("turn.ttf_action", fields: [
            "first_external_action_ms": ms,
            "tool": tool,
        ])
    }

    private func handleParsedStreamItems(_ items: [DesktopCommandSyntax.StreamItem]) {
        for item in items {
            switch item {
            case .proseLine(let line):
                if replyState.isLockedAgainstFurtherStreamItems {
                    continue
                }
                replyState.dismissedStreamingText1 = false
                cancelActiveStreamingInkTextPreviewIfAny()
                handleProseOrPatchLine(line)

            case .patchBlock(let block):
                if replyState.isLockedAgainstFurtherStreamItems {
                    continue
                }
                flushHeldRefusalProseLineIfNeeded()
                replyState.dismissedStreamingText1 = false
                cancelActiveStreamingInkTextPreviewIfAny()
                replyState.streamedPartialProse = nil
                applyVFSPatchBlock(block)

            case .command(let cmd):
                if replyState.isLockedAgainstFurtherStreamItems {
                    cancelActiveStreamingInkTextPreviewIfAny()
                    continue
                }
                flushHeldRefusalProseLineIfNeeded()
                replyState.streamedPartialProse = nil
                let wasDismissedStreamingText1 = replyState.dismissedStreamingText1
                replyState.dismissedStreamingText1 = false
                if wasDismissedStreamingText1 && cmd.kind == .ink && cmd.ink?.tool == .text1 {
                    cancelActiveStreamingInkTextPreviewIfAny()
                    continue
                }
                let rawLine = cmd.rawLine ?? cmd.kind.rawValue
                var matchedStreamingID: UUID? = nil
                if !replyState.abortedBatchOnError,
                   cmd.kind == .ink,
                   cmd.ink?.tool == .text1,
                   let active = replyState.activeStreamingInkText {
                    matchedStreamingID = active.id
                    replyState.activeStreamingInkText = nil
                    if let ink = cmd.ink, let pt = ink.points.first, let finalText = ink.text {
                        let preview = DesktopCommandSyntax.PartialInkText1Preview(
                            color: ink.color,
                            size: ink.size,
                            point: pt,
                            text: finalText
                        )
                        _ = projectStreamingInkText1(id: active.id, preview: preview)
                    }
                } else {
                    cancelActiveStreamingInkTextPreviewIfAny()
                }
                enqueueParsedCommand(cmd, rawLine: rawLine, streamingInkTextID: matchedStreamingID)

            case .error(let rawLine, let err):
                if replyState.isLockedAgainstFurtherStreamItems {
                    cancelActiveStreamingInkTextPreviewIfAny()
                    continue
                }
                replyState.dismissedStreamingText1 = false
                cancelActiveStreamingInkTextPreviewIfAny()
                replyState.streamedPartialProse = nil
                let hint = SkydiveSystemPrompt.errorUsageHint(for: err)
                let diag = "Rejected line '\(rawLine)': \(hint)"
                replyState.errorDiagnostics.append(diag)
                telemetry.logWireParseError(rawLine: rawLine, error: hint)
                if replyState.parser.rejectRemainingResponse {
                    replyState.rejectRemainingResponse = true
                    replyState.abortedBatchOnError = true
                }
            }
        }
    }

    private func flushHeldRefusalProseLineIfNeeded() {
        guard let held = replyState.heldRefusalProseLine else { return }
        replyState.heldRefusalProseLine = nil
        replyState.flushedDeferredRefusalProse = true
        let recordedMs = pendingStreamedProseTTFMeaningfulMs
        pendingStreamedProseTTFMeaningfulMs = nil
        replyState.proseLines.append(held)
        latestAssistantReply = replyState.proseLines.joined(separator: "\n")
        publishProseNarrationWithBackdropContrast(held, isStreaming: true)
        state.transcriptFeedback.clearIfAcknowledged()
        emitTurnTTFMeaningfulIfNeeded(
            kind: "prose",
            streamed: recordedMs != nil,
            overrideMs: recordedMs
        )
    }

    private func handleProseOrPatchLine(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed == "*** Begin Patch" {
            flushHeldRefusalProseLineIfNeeded()
            replyState.insidePatchBlock = true
            replyState.patchBufferLines = [line]
            replyState.streamedPartialProse = nil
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
        let previouslyStreamed = replyState.streamedPartialProse
        let wasDeferredRefusal = (replyState.deferredRefusalProse != nil)
        replyState.streamedPartialProse = nil
        replyState.deferredRefusalProse = nil
        let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLine.isEmpty else { return }

        if replyState.proseLines.isEmpty,
           replyState.heldRefusalProseLine == nil,
           !replyState.flushedDeferredRefusalProse,
           Self.shouldHoldRefusalProsePreview(trimmedLine, alreadyHolding: wasDeferredRefusal) {
            // Even when a standardized English refusal line arrives with a trailing `\n`, keep holding
            // this single line until either a second non-refusal line/command arrives (immediate flush)
            // or the terminal event arrives (zero English flash and zero `turn.ttf_meaningful`).
            replyState.heldRefusalProseLine = trimmedLine
            if !activeTurnLoggedTTFMeaningful && pendingStreamedProseTTFMeaningfulMs == nil {
                pendingStreamedProseTTFMeaningfulMs = monotonicTurnElapsedMs()
            }
            return
        }

        flushHeldRefusalProseLineIfNeeded()
        replyState.flushedDeferredRefusalProse = true
        let recordedStreamedMs = pendingStreamedProseTTFMeaningfulMs
        pendingStreamedProseTTFMeaningfulMs = nil
        replyState.proseLines.append(line)
        latestAssistantReply = replyState.proseLines.joined(separator: "\n")
        let alreadyPublishedIdentically = !wasDeferredRefusal
            && (previouslyStreamed == trimmedLine)
            && state.streamingAnswerIsProse
            && state.isStreamingAnswer
            && state.streamingAnswer == trimmedLine
        if !alreadyPublishedIdentically {
            publishProseNarrationWithBackdropContrast(trimmedLine, isStreaming: true)
            state.transcriptFeedback.clearIfAcknowledged()
        }
        emitTurnTTFMeaningfulIfNeeded(
            kind: "prose",
            streamed: (!wasDeferredRefusal && previouslyStreamed != nil) || recordedStreamedMs != nil,
            overrideMs: recordedStreamedMs
        )
    }

    @discardableResult
    internal func applyVFSPatchBlockForTesting(_ patchText: String) -> Task<Void, Never> {
        applyVFSPatchBlock(patchText)
    }

    @discardableResult
    private func applyVFSPatchBlock(_ patchText: String) -> Task<Void, Never> {
        unactedVoiceBuffer.clear()
        let store = vfsMemory
        let epoch = turnEpoch
        let patchTaskID = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                self?.pendingVFSPatchTasks.removeValue(forKey: patchTaskID)
            }
            guard !Task.isCancelled else { return }
            do {
                let summary = try await ApplyPatchProcessor.apply(patchText, to: store)
                guard let self, !Task.isCancelled else { return }
                self.memoryRevision &+= 1
                if !summary.memoryNotices.isEmpty {
                    self.queueMemoryUpdateNotices(summary.memoryNotices)
                }
                await self.refreshMemoryStateFromStore()
                self.telemetry.logEvent("vfs_patch_applied", fields: ["summary": summary.description])
                guard epoch == self.turnEpoch else { return }
                self.activeTurnAppliedAnyVFSPatch = true
                self.recordEffect(summary.description, isExternalAction: false, isVisualAction: false)
                if summary.mutatedLongTermMemory {
                    self.activeTurnAppliedLongTermMemoryPatch = true
                }
                self.replyState.patchSummaries.append(summary.description)
                self.replyState.confirmedSummaries.append(summary.description)
            } catch is CancellationError {
                return
            } catch {
                guard let self else { return }
                let msg = error.localizedDescription
                self.telemetry.logEvent("vfs_patch_error", fields: ["error": msg])
                guard epoch == self.turnEpoch else { return }
                self.replyState.errorDiagnostics.append("apply_patch error: \(msg)")
            }
        }
        pendingVFSPatchTasks[patchTaskID] = task
        return task
    }

    private func enqueueParsedCommand(
        _ command: SkydiveAppEvent.Command,
        rawLine: String,
        streamingInkTextID: UUID? = nil
    ) {
        // Fail-fast: ignore trailing streamed commands from the same response once an earlier command errored
        // or an explicit `.stop` / `.hangup` control command has already been queued or executed.
        if replyState.abortedBatchOnError || replyState.isLockedAgainstFurtherStreamItems {
            if let streamingInkTextID {
                cancelStreamingInkText1(id: streamingInkTextID)
            }
            return
        }
        pendingCommands.append((rawLine: rawLine, command: command, streamingInkTextID: streamingInkTextID))
        syncPhysicalYieldDispatchState()
        if command.kind == .stop || command.kind == .hangup || Self.commandShortcut(command, modifiers: []) == "q" {
            replyState.terminationQueued = true
        }
        if commandRunnerTask == nil {
            let epoch = turnEpoch
            commandRunnerTaskID &+= 1
            let runnerID = commandRunnerTaskID
            commandRunnerTask = Task { @MainActor [weak self] in
                guard let self else { return }
                await ExecutionPermit.$current.withValue(self.executionPermit) {
                    await self.drainPendingCommands(epoch: epoch, runnerID: runnerID)
                }
            }
        }
    }

    private func drainPendingCommands(epoch: UInt64, runnerID: UInt64) async {
        defer {
            if commandRunnerTaskID == runnerID, epoch == turnEpoch {
                // An aborted batch may be retried within this turn. A normal continuation
                // (including a truncated response) must keep its open gesture instead.
                if replyState.abortedBatchOnError && cancelActiveInkIfNeeded() {
                    activeTurnVisualProgress.paused = true
                    replyState.errorDiagnostics.append(
                        "\(drawingPausedHint) No ink tool remains active. Do not send move or up for the cancelled gesture."
                    )
                }
                replyState.executingCommandKind = nil
                replyState.executingCommand = nil
                commandRunnerTask = nil
                syncPhysicalYieldDispatchState()
            }
        }

        while !pendingCommands.isEmpty {
            guard !Task.isCancelled, epoch == turnEpoch, !yieldingToSteering, !yieldingToPhysicalInput else { return }
            if replyState.hasTerminatedByControlCommand {
                pendingCommands.removeAll()
                syncPhysicalYieldDispatchState()
                return
            }
            let next = pendingCommands.removeFirst()

            if replyState.batchExecutedCount >= maxCommandsPerBatch {
                let skippedCount = pendingCommands.count + 1
                var skipped = [next.command]
                skipped.append(contentsOf: pendingCommands.map(\.command))
                recordCancelledCommands(skipped)
                replyState.abortedBatchOnError = true
                replyState.errorDiagnostics.append(
                    "Reached per-batch command limit (\(maxCommandsPerBatch)); skipped \(skippedCount) remaining command(s)."
                )
                pendingCommands.removeAll()
                replyState.activeStreamingInkText = nil
                replyState.dismissedStreamingText1 = false
                cancelAllStreamingInkTexts()
                return
            }

            var cmd = next.command
            var rawLine = next.rawLine
            let streamingInkTextID = next.streamingInkTextID
            // P1 #4: When `text` targeting Spotlight embeds `\n` / `\r` (e.g. `text "Chrome\n"`),
            // split out Return so it flows through the exact same Gate 3 hot-reuse freshness check!
            let isTargetingSpotlight = (expectedKeyboardTarget?.isSpotlight == true)
                || replyState.spotlightHotReuseState != nil
                || replyState.awaitingSpotlightVerification
            if isTargetingSpotlight,
               cmd.kind == .text,
               let split = SpotlightInputPolicy.splitEmbeddedReturnForGate3(cmd) {
                cmd = split.current
                rawLine = split.current.rawLine ?? rawLine
                if !split.deferred.isEmpty {
                    let deferredItems: [(rawLine: String, command: SkydiveAppEvent.Command, streamingInkTextID: UUID?)] = split.deferred.map {
                        (rawLine: $0.rawLine ?? $0.kind.rawValue, command: $0, streamingInkTextID: nil)
                    }
                    pendingCommands.insert(contentsOf: deferredItems, at: 0)
                }
            }
            let cmdDescription = Self.compactExternalActionDescription(for: cmd)
            let isExternalOSAction = Self.externalOSActionCommands.contains(cmd.kind)
            let isVisualAction = Self.visualActionCommands.contains(cmd.kind)
            let isSpotlightHotkey = (cmd.kind == .hotkey && cmd.hotkeyName.flatMap(SymbolicHotKey.parse) == .spotlight)
            replyState.executingCommandKind = cmd.kind
            replyState.executingCommand = cmd
            syncPhysicalYieldDispatchState()

            // Snapshot focus baseline before inter-command settle/sleep so focus drift during
            // sleep or while a hold is already active blocks commit-risk dispatch.
            let preSettleFocus = holdFocusBaseline ?? captureFocusSnapshot()

            // Decoupled lightweight inter-command transition pacing (zero screenshot overhead).
            if let prevCmd = replyState.lastExecutedCommand {
                let canProceed = await waitInterCommandSettleIfNeeded(
                    previous: prevCmd,
                    next: cmd,
                    lastExecutedAt: replyState.lastExecutedCommandAt,
                    epoch: epoch
                )
                guard canProceed else { return }
            }

            let argsJSON = encodeCommandSummaryJSON(cmd)
            let startTime = CFAbsoluteTimeGetCurrent()
            let activeModFlags = commandExecutor.state.activeModifierFlags
            let isRapidPressStep = DesktopInput.isRapidUnmodifiedPress(cmd, activeModifierFlags: activeModFlags)
            var frontBefore = currentFrontmostIdentity()
            var executedResult: (completed: DesktopInput.CompletedCommand, spotlight: SpotlightWindowSnapshot?)?
            var dispatchFailure: Error?

            while true {
                // Fail-closed immediately if a prior review is still pending/expired OR if a Soft Review
                // already closed execution for this response generation — late SSE commands in the SAME
                // generation after countdown elapses MUST wait for a fresh screenshot in the next turn.
                if Self.observationRequiringCommands.contains(cmd.kind)
                    && cmd.kind != .confirmCancel {
                    if cmd.kind != .confirm && appSession.currentPendingReview != nil {
                        do {
                            try appSession.ensureNoPendingReview(nowMonotonic: monotonicNowProvider())
                        } catch {
                            dispatchFailure = error
                            break
                        }
                    }
                    let closedSameGeneration = replyState.closedBySoftReview
                        || (softReviewClosedGeneration != nil && softReviewClosedGeneration == activeResponseGeneration)
                    if closedSameGeneration {
                        dispatchFailure = DesktopControlError.reviewInProgress
                        break
                    }
                }

                // Scoped physical yield & fresh-picture epoch fence check BEFORE dispatch, using
                // strictly `modelObservedPictureTime` (the picture actually supplied to this model response).
                if let conflict = physicalMonitor.activeConflict(
                    for: cmd,
                    hasHeldMouseButton: commandExecutor.state.hasHeldButtons,
                    pictureTime: modelObservedPictureTime,
                    now: monotonicNowProvider()
                ) {
                    if epoch == turnEpoch && !yieldingToSteering && !physicalMonitor.escapeDetector.isTriggered {
                        beginPhysicalYieldContinuation(
                            fence: conflict.fence,
                            immediateTriggerCommand: cmd,
                            calledFromCommandRunner: true,
                            reason: conflict.reason
                        )
                    } else if epoch == turnEpoch && yieldingToSteering {
                        recordCancelledCommands([cmd])
                    }
                    return
                }
                if yieldingToPhysicalInput {
                    if epoch == turnEpoch {
                        recordCancelledCommands([cmd])
                    }
                    return
                }

                // A held command has already left pendingCommands but is not a confirmed effect.
                guard await mayDispatch(cmd, epoch: epoch, focusBaseline: preSettleFocus),
                      await verifySpotlightBeforeCommandIfNeeded(cmd, epoch: epoch),
                      !Task.isCancelled, epoch == turnEpoch, !yieldingToSteering, !yieldingToPhysicalInput else {
                    if epoch == turnEpoch && (yieldingToSteering || yieldingToPhysicalInput) {
                        recordCancelledCommands([cmd])
                    }
                    return
                }

                let kbPreflight = await verifyKeyboardTargetBeforeCommandIfNeeded(cmd, epoch: epoch)
                guard kbPreflight.allowed,
                      !Task.isCancelled, epoch == turnEpoch, !yieldingToSteering, !yieldingToPhysicalInput else {
                    if epoch == turnEpoch && (yieldingToSteering || yieldingToPhysicalInput) {
                        recordCancelledCommands([cmd])
                    }
                    return
                }

                // Red Line 3: During an unfinalized early planner stage (Stage #1 or Stage #2+ relay),
                // deterministically block high-confidence irreversible commits before `Final` arrives.
                var verifiedGuardrailContext: ApprovedGuardrailDispatchContext? = nil
                var guardrailBlockMessage: String? = nil
                if isUnfinalizedEarlyPlannerTurn(epoch: epoch) {
                    let frontNow = currentFrontmostIdentity()
                    let axFocus: KeyboardAXFocusContext? = {
                        guard ActionSafetyPolicy.isBareReturnOrEmbeddedReturnCommand(
                            cmd,
                            activeModifierFlags: commandExecutor.state.activeModifierFlags
                        ) else {
                            return nil
                        }
                        if let probes = keyboardTargetGuardProbes {
                            return probes.observeTarget().axContext
                        }
                        return usesLiveKeyboardProbes ? .probeLive() : nil
                    }()
                    let earlyCtx = ActionSafetyEvaluationContext(
                        command: cmd,
                        activeModifierFlags: commandExecutor.state.activeModifierFlags,
                        frontmostBundleID: frontNow.bundleID,
                        frontmostAppName: frontNow.name,
                        frontmostPID: frontNow.pid,
                        isSpotlightActive: isSpotlightVisibleForRecheck(),
                        focusedAXRole: axFocus?.role,
                        focusedAXSubrole: axFocus?.subrole,
                        focusedAXIsEditable: axFocus?.confirmsEditableInput,
                        focusedAXIdentifierOrLabel: axFocus?.identifierOrLabel
                    )
                    if let req = ActionSafetyPolicy.evaluateEarlyPartialIrreversibleCommit(context: earlyCtx) {
                        telemetry.logEvent("voice.early_turn_commit_blocked", fields: [
                            "chain_id": activeEarlyPlannerTurn?.speechChainID ?? "",
                            "stage_index": activeEarlyPlannerTurn?.stageCount ?? 1,
                            "rule_id": req.ruleID,
                            "command": cmd.kind.rawValue,
                        ])
                        guardrailBlockMessage = "Deferred until user finishes speaking: \(req.actionSummary) (live partial)"
                    }
                }

                // Opt-in Enterprise Guardrail (default OFF): upgrade verified high-confidence irreversible
                // commands into a local fail-closed `.hardApproval` gate before dispatch.
                if guardrailBlockMessage == nil, actionSafetyPolicy.isEnterpriseGuardrailEnabled {
                    let guardrailOutcome = await enforceEnterpriseGuardrailIfNeeded(
                        for: cmd,
                        epoch: epoch,
                        activeModFlags: commandExecutor.state.activeModifierFlags
                    )
                    switch guardrailOutcome {
                    case .allow:
                        break
                    case .approvedPendingFinalVerify(let ctx):
                        let mayProceed = await mayDispatch(cmd, epoch: epoch, focusBaseline: preSettleFocus)
                        if !mayProceed {
                            recordApprovedButBlockedExecution(
                                reviewID: ctx.review.id,
                                source: ctx.source,
                                ruleID: ctx.ruleID,
                                reason: "permit_or_turn_changed",
                                epoch: epoch
                            )
                            guardrailBlockMessage = "Hard approval approved but execution blocked (permit or turn changed)."
                        } else if let finalBlockReason = await verifyApprovedGuardrailTargetBeforeDispatch(ctx, epoch: epoch) {
                            recordApprovedButBlockedExecution(
                                reviewID: ctx.review.id,
                                source: ctx.source,
                                ruleID: ctx.ruleID,
                                reason: finalBlockReason,
                                epoch: epoch
                            )
                            guardrailBlockMessage = "Hard approval approved but execution blocked (\(finalBlockReason))."
                        } else {
                            verifiedGuardrailContext = ctx
                        }
                    case .approvedButBlocked(let reviewID, let source, let ruleID, let reason, let message):
                        recordApprovedButBlockedExecution(
                            reviewID: reviewID,
                            source: source,
                            ruleID: ruleID,
                            reason: reason,
                            epoch: epoch
                        )
                        guardrailBlockMessage = message
                    case .blocked(let reasonMessage):
                        guardrailBlockMessage = reasonMessage
                    }
                }

                if let reasonMessage = guardrailBlockMessage {
                    guard !Task.isCancelled, epoch == turnEpoch else { return }
                    stepCount += 1
                    replyState.batchExecutedCount += 1
                    turnCommandIndex += 1
                    let currentIndex = turnCommandIndex
                    replyState.executedCommands.append(cmd.kind)
                    replyState.executedCommandEntries.append(cmd)
                    recordCancelledCommands([cmd] + pendingCommands.map(\.command))
                    pendingCommands.removeAll()
                    replyState.abortedBatchOnError = true
                    replyState.activeStreamingInkText = nil
                    replyState.dismissedStreamingText1 = false
                    cancelAllStreamingInkTexts()
                    replyState.errorDiagnostics.append("\(cmd.kind.rawValue): \(reasonMessage)")
                    let durationMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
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
                        error: reasonMessage
                    )
                    onToolExecuted?(record)
                    telemetry.logToolCall(
                        step: stepCount,
                        tool: cmd.kind.rawValue,
                        ok: false,
                        durationMs: durationMs,
                        frontmostApp: frontAfter.name,
                        screenChanged: nil,
                        screenshot: nil,
                        error: reasonMessage,
                        rawLine: rawLine,
                        argsJSON: argsJSON,
                        screenPoint: lastPointerScreenPoint,
                        generation: epochCoordinator.currentEpoch,
                        composerHoldsKeyFocus: state.isTextComposing || (state.isComposerHoldingKeyboardFocus?() ?? false),
                        bundleID: frontAfter.bundleID,
                        round: activeTurnRound > 0 ? activeTurnRound : nil,
                        callID: activeTurnCallID
                    )
                    return
                }

                // Guarded speculative micro-batch watchdog for rapid consecutive unmodified `press` bursts (>= 3 steps).
                frontBefore = currentFrontmostIdentity()
                if replyState.batchInitialFrontmostPID == 0,
                   frontBefore.pid > 0,
                   !FocusDisposition.isPassiveOverlayCandidate(bundleID: frontBefore.bundleID, name: frontBefore.name),
                   !ExternalAppTracker.shared.isSelfApp(pid: frontBefore.pid, bundleID: frontBefore.bundleID, name: frontBefore.name) {
                    replyState.batchInitialFrontmostPID = frontBefore.pid
                }
                guard await prepareRapidPressBurstPreStep(
                    isRapidPressStep: isRapidPressStep,
                    activeModFlags: commandExecutor.state.activeModifierFlags,
                    frontBeforePID: frontBefore.pid,
                    epoch: epoch
                ) else { return }

                state.phase = .working
                state.statusText = "执行 \(cmd.kind.rawValue)…"
                state.blossomStatus.setCommandTaskTitle(for: cmd)
                if !replyState.loggedFirstCommandDispatch {
                    replyState.loggedFirstCommandDispatch = true
                    if let sentAt = turnPromptSentAt {
                        let dispatchMs = max(0, (CFAbsoluteTimeGetCurrent() - sentAt) * 1000.0)
                        telemetry.logProtocolTiming(
                            stage: "first_command_dispatch",
                            commandProtocol: "skydive_31",
                            latencyMs: dispatchMs,
                            schemaPromptChars: lastSyncedSystemPromptChars,
                            tool: cmd.kind.rawValue,
                            round: activeTurnRound > 0 ? activeTurnRound : nil,
                            callID: activeTurnCallID
                        )
                    }
                }

                let preDispatchFocus = holdFocusBaseline ?? preSettleFocus
                do {
                    if Self.observationRequiringCommands.contains(cmd.kind) && cmd.kind != .confirm && cmd.kind != .confirmCancel {
                        try appSession.ensureNoPendingReview(nowMonotonic: monotonicNowProvider())
                    }
                    let spotlight = isSpotlightHotkey && shouldVerifySpotlightFocus()
                        ? spotlightPreflight(includeResultDigest: true)
                        : nil
                    if isExternalOSAction {
                        effectLedger.executingExternalAction = true
                        if env.streamThumbnail == nil {
                            let targetDisplay = currentTargetDisplayIDForStream()
                            let baselineSample = ScreenCaptureManager.shared.latestStreamThumbnailSample(
                                for: targetDisplay
                            )
                            let baselinePID: pid_t? = frontBefore.pid > 0 ? frontBefore.pid : nil
                            preActionSleepBaselineLock.withLock {
                                $0 = PreActionSleepBaseline(
                                    sample: baselineSample,
                                    pid: baselinePID,
                                    displayID: targetDisplay
                                )
                            }
                        }
                    } else if cmd.kind == .sleep && env.streamThumbnail == nil {
                        let targetDisplay = currentTargetDisplayIDForStream()
                        preActionSleepBaselineLock.withLock {
                            if $0.displayID == nil {
                                $0.displayID = targetDisplay
                            }
                        }
                    }
                    let completed: DesktopInput.CompletedCommand
                    if let focus = spotlight?.queryFocus {
                        // Cmd+Space is a toggle. Keep an already-focused search field open and replace its query.
                        for key in ["cmd+a", "backspace"] {
                            guard !Task.isCancelled, epoch == turnEpoch else {
                                if epoch == turnEpoch { effectLedger.executingExternalAction = false }
                                return
                            }
                            let step = SkydiveAppEvent.Command(kind: .press, rawLine: "press \(key)", keyToken: key)
                            guard await mayDispatch(step, epoch: epoch, focusBaseline: preDispatchFocus) else {
                                if epoch == turnEpoch {
                                    effectLedger.executingExternalAction = false
                                    if yieldingToSteering { recordCancelledCommands([cmd]) }
                                }
                                return
                            }
                            try checkSpotlightReuse(cmd, focus: focus)
                            _ = try await executeSingleCommand(step)
                        }
                        completed = .init(command: cmd, summary: "Reused focused Spotlight and cleared its query.")
                    } else {
                        // Visibility alone may be Siri. Use the normal shortcut and verify against
                        // the preflight window IDs before allowing follow-up input.
                        if let verifiedCtx = verifiedGuardrailContext {
                            telemetry.logEvent("action_review.approved_dispatched", fields: [
                                "review_id": verifiedCtx.review.id.uuidString,
                                "source": verifiedCtx.source,
                                "rule_id": verifiedCtx.ruleID,
                            ])
                        }
                        if cmd.kind == .text, let guardInstance = kbPreflight.guardInstance {
                            let previousInFlight = commandExecutor.delegates.checkKeyboardInFlight
                            let previousFrontmost = commandExecutor.delegates.frontmostBundleID
                            let gate2Checker = guardInstance.makeInFlightChecker(
                                expected: kbPreflight.expected,
                                baselineGeneration: kbPreflight.baselineGeneration,
                                baselineHasModalSheet: kbPreflight.baselineHasModalSheet,
                                baselineSpotlightFocus: kbPreflight.baselineSpotlightFocus,
                                baselineSpotlightWindowIDs: kbPreflight.baselineSpotlightWindowIDs
                            )
                            commandExecutor.delegates.checkKeyboardInFlight = {
                                if let existingReason = previousInFlight?() {
                                    return existingReason
                                }
                                return gate2Checker()
                            }
                            if kbPreflight.expected?.isSpotlight == true {
                                // Spotlight (`com.apple.Spotlight` / `com.apple.campo`) is a non-activating Layer 23 overlay
                                // whose underlying frontmost app can still be `com.apple.ScreenContinuity`.
                                commandExecutor.delegates.frontmostBundleID = { "com.apple.Spotlight" }
                            }
                            defer {
                                commandExecutor.delegates.checkKeyboardInFlight = previousInFlight
                                commandExecutor.delegates.frontmostBundleID = previousFrontmost
                            }
                            completed = try await executeSingleCommand(cmd, streamingInkTextID: streamingInkTextID)
                        } else {
                            completed = try await executeSingleCommand(cmd, streamingInkTextID: streamingInkTextID)
                        }
                    }
                    if epoch == turnEpoch {
                        effectLedger.executingExternalAction = false
                    }
                    executedResult = (completed, spotlight)
                    break
                } catch DesktopControlError.withheldBeforeDispatch {
                    if epoch == turnEpoch { effectLedger.executingExternalAction = false }
                    if epoch == turnEpoch && (yieldingToPhysicalInput || executionPermit.hasBlocker(.physicalYield)) {
                        if let fence = physicalMonitor.activeYieldFence ?? pendingPhysicalYieldFence, !yieldingToPhysicalInput {
                            beginPhysicalYieldContinuation(
                                fence: fence,
                                immediateTriggerCommand: cmd,
                                calledFromCommandRunner: true
                            )
                        } else {
                            recordCancelledCommands([cmd])
                        }
                        return
                    }
                    guard !Task.isCancelled, epoch == turnEpoch, !executionPermit.isRevoked, !yieldingToSteering else {
                        if epoch == turnEpoch && yieldingToSteering {
                            recordCancelledCommands([cmd])
                        }
                        return
                    }
                    let retryBaseline = holdFocusBaseline ?? preDispatchFocus
                    let requiresCommit = VoiceCommitRisk.requiresBarrier(cmd, activeModifierFlags: commandExecutor.state.activeModifierFlags)
                    guard await executionPermit.waitForDispatch(commit: requiresCommit),
                          !Task.isCancelled, epoch == turnEpoch, !yieldingToSteering, !yieldingToPhysicalInput, !executionPermit.isRevoked else {
                        if epoch == turnEpoch && (yieldingToSteering || yieldingToPhysicalInput) {
                            recordCancelledCommands([cmd])
                        }
                        return
                    }
                    let drifted = (requiresCommit && focusDriftedDuringVoiceHold) || !focusMatches(retryBaseline)
                    if requiresCommit { focusDriftedDuringVoiceHold = false }
                    guard !drifted else {
                        await abortForFocusChangedDuringSpeech(currentCommand: cmd)
                        return
                    }
                    continue
                } catch {
                    if epoch == turnEpoch { effectLedger.executingExternalAction = false }
                    dispatchFailure = error
                    break
                }
            }

            if let error = dispatchFailure {
                if case DesktopControlError.partiallyDispatchedOutcomeUnknown(let detail) = error {
                    if epoch == turnEpoch {
                        effectLedger.recordDispatchedOutcomeUnknown(
                            cmdDescription,
                            isExternalAction: isExternalOSAction,
                            isVisualAction: isVisualAction
                        )
                        recordCancelledCommands(pendingCommands.map(\.command))
                        pendingCommands.removeAll()
                        syncPhysicalYieldDispatchState()
                        replyState.activeStreamingInkText = nil
                        replyState.dismissedStreamingText1 = false
                        cancelAllStreamingInkTexts()
                        if Self.requiresKeyboardFocus(cmd, modifiers: activeModFlags) {
                            await revokeKeyboardFocus(.unconfirmedTargetOwnership, delivery: .partiallyDelivered, epoch: epoch)
                            guard epoch == turnEpoch else { return }
                        }
                        if !Task.isCancelled && !yieldingToSteering && !executionPermit.isRevoked {
                            if let fence = physicalMonitor.activeYieldFence ?? pendingPhysicalYieldFence,
                               !physicalMonitor.escapeDetector.isTriggered {
                                beginPhysicalYieldContinuation(
                                    fence: fence,
                                    immediateTriggerCommand: nil,
                                    calledFromCommandRunner: true
                                )
                            } else {
                                replyState.errorDiagnostics.append("\(cmd.kind.rawValue): \(detail)")
                                replyState.abortedBatchOnError = true
                            }
                        }
                    }
                    return
                }
                if case DesktopControlError.userInputConflict = error,
                   epoch == turnEpoch,
                   !yieldingToSteering,
                   !physicalMonitor.escapeDetector.isTriggered,
                   let fence = physicalMonitor.activeYieldFence ?? pendingPhysicalYieldFence {
                    if !yieldingToPhysicalInput {
                        beginPhysicalYieldContinuation(
                            fence: fence,
                            immediateTriggerCommand: cmd,
                            calledFromCommandRunner: true
                        )
                    } else {
                        recordCancelledCommands([cmd])
                    }
                    return
                }
                if error is CancellationError {
                    if epoch == turnEpoch && (yieldingToSteering || yieldingToPhysicalInput) {
                        recordCancelledCommands([cmd])
                    }
                    return
                }
                let controlError = error as? DesktopControlError
                let keyboardFailure: (KeyboardTargetBlockReason, KeyboardDeliveryState)?
                if case .keyboardTargetBlocked(let delivery, let reason, _) = controlError {
                    keyboardFailure = (reason, delivery)
                } else if isSpotlightHotkey {
                    keyboardFailure = (.spotlightNotQueryReady, .notStarted)
                } else if replyState.activeKeyboardTransaction != nil,
                          SpotlightInputPolicy.isCoupledCommitKey(cmd, activeModifierFlags: activeModFlags) {
                    keyboardFailure = (.crossAppFocusDrift, .submissionUncertain)
                } else if cmd.kind == .text {
                    keyboardFailure = (.unconfirmedTargetOwnership, .notStarted)
                } else {
                    keyboardFailure = nil
                }
                let hasUncertainDelivery = keyboardFailure.map {
                    $0.1 == .partiallyDelivered || $0.1 == .submissionUncertain
                } ?? false

                guard !Task.isCancelled, epoch == turnEpoch, !yieldingToSteering, !yieldingToPhysicalInput, !executionPermit.isRevoked else {
                    if epoch == turnEpoch && (yieldingToSteering || yieldingToPhysicalInput) {
                        // A concurrent handoff supersedes the response, not a partial/uncertain delivery.
                        if hasUncertainDelivery {
                            effectLedger.recordDispatchedOutcomeUnknown(
                                cmdDescription,
                                isExternalAction: isExternalOSAction,
                                isVisualAction: isVisualAction
                            )
                        } else {
                            recordCancelledCommands([cmd])
                        }
                        if let (reason, delivery) = keyboardFailure {
                            await revokeKeyboardFocus(reason, delivery: delivery, epoch: epoch)
                        }
                    }
                    return
                }

                stepCount += 1
                replyState.batchExecutedCount += 1
                turnCommandIndex += 1
                let currentIndex = turnCommandIndex
                replyState.executedCommands.append(cmd.kind)
                replyState.executedCommandEntries.append(cmd)
                if hasUncertainDelivery {
                    effectLedger.recordDispatchedOutcomeUnknown(
                        cmdDescription,
                        isExternalAction: isExternalOSAction,
                        isVisualAction: isVisualAction
                    )
                } else {
                    effectLedger.recordFailed(
                        cmdDescription,
                        isExternalAction: isExternalOSAction,
                        isVisualAction: isVisualAction
                    )
                }
                let durationMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
                if case .userInputConflict = controlError {
                    dismissAgentCursor(physicalTakeover: true)
                }
                let hint = controlError.map { SkydiveSystemPrompt.errorUsageHint(for: $0) } ?? error.localizedDescription
                if let (reason, delivery) = keyboardFailure {
                    telemetry.logEvent(
                        "keyboard.target_guard_blocked",
                        fields: KeyboardTargetGuard.telemetryFields(
                            gate: cmd.kind == .text ? "in_flight" : "commit",
                            command: cmd.kind.rawValue,
                            reason: reason,
                            deliveryState: delivery,
                            expected: expectedKeyboardTarget,
                            observed: nil
                        )
                    )
                    replyState.abortedBatchOnError = true
                    await revokeKeyboardFocus(reason, delivery: delivery, epoch: epoch)
                    guard !Task.isCancelled, epoch == turnEpoch else { return }
                }
                replyState.errorDiagnostics.append("\(cmd.kind.rawValue): \(hint)")

                let frontAfter = currentFrontmostIdentity()
                if !frontAfter.name.isEmpty && activeTurnFrontmostApps.last != frontAfter.name {
                    activeTurnFrontmostApps.append(frontAfter.name)
                }
                activeTurnExecutedMemoryCommands.append(
                    MemoryExecutedCommand(tool: cmd.kind.rawValue, rawLine: rawLine, ok: false, error: hint)
                )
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
                let loggedScreenPoint: CGPoint? = (Self.isPointerMarkerCommand(cmd) || cmd.kind == .confirm)
                    ? lastPointerScreenPoint
                    : nil
                let composerHasFocusErr = state.isTextComposing || (state.isComposerHoldingKeyboardFocus?() ?? false)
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
                    screenPoint: loggedScreenPoint,
                    generation: epochCoordinator.currentEpoch,
                    composerHoldsKeyFocus: composerHasFocusErr,
                    bundleID: frontAfter.bundleID,
                    round: activeTurnRound > 0 ? activeTurnRound : nil,
                    callID: activeTurnCallID
                )
                _ = frontBefore
                // Fail-fast: abort remaining queued commands in this open-loop batch so subsequent
                // keystrokes/clicks don't run blindly against an unexpected/failed UI state.
                replyState.abortedBatchOnError = true
                replyState.activeStreamingInkText = nil
                replyState.dismissedStreamingText1 = false
                cancelAllStreamingInkTexts()
                if !pendingCommands.isEmpty {
                    let skippedCount = pendingCommands.count
                    recordCancelledCommands(pendingCommands.map(\.command))
                    replyState.errorDiagnostics.append(
                        "Aborted \(skippedCount) remaining queued command(s) after \(cmd.kind.rawValue) error."
                    )
                    pendingCommands.removeAll()
                }
                return
            }

            guard let (completed, spotlight) = executedResult, !Task.isCancelled, epoch == turnEpoch else { return }
            syncPhysicalYieldDispatchState()
            stepCount += 1
            replyState.batchExecutedCount += 1
            turnCommandIndex += 1
            let currentIndex = turnCommandIndex
            replyState.executedCommands.append(cmd.kind)
            replyState.executedCommandEntries.append(cmd)
            if cmd.kind != .stop && cmd.kind != .hangup {
                replyState.effectiveCompletedCommandCount += 1
            }
            if isVisualAction {
                activeTurnVisualProgress.record(cmd)
                unactedVoiceBuffer.clear()
            }
            if isExternalOSAction {
                emitTurnTTFActionIfNeeded(tool: cmd.kind.rawValue)
                unactedVoiceBuffer.clear()
            }
            if isExternalOSAction || isVisualAction
                || [.taskActivate, .taskDismiss, .taskFinish, .confirmCancel].contains(cmd.kind) {
                if completed.telemetryNote == "dock_ax_press_timed_out" {
                    effectLedger.recordDispatchedOutcomeUnknown(
                        cmdDescription,
                        isExternalAction: isExternalOSAction,
                        isVisualAction: isVisualAction
                    )
                } else {
                    recordEffect(cmdDescription, isExternalAction: isExternalOSAction, isVisualAction: isVisualAction)
                }
            }
            let shortcut = Self.commandShortcut(cmd, modifiers: activeModFlags)
            if isSpotlightHotkey {
                // Always revalidate immediately before trailing input, including after an intervening sleep.
                replyState.awaitingSpotlightVerification = true
                replyState.preHotkeySpotlightSnapshot = spotlight
                replyState.coldSpotlightLaunchAt = spotlight?.isVisible == false && spotlight?.queryFocus == nil
                    ? monotonicNowProvider() : nil
                if shouldVerifySpotlightFocus() || keyboardTargetGuardProbes != nil {
                    expectedKeyboardTarget = .spotlight(intent: .spotlightHotkey)
                    let underlyingPID: pid_t? = {
                        let lowerBundle = frontBefore.bundleID.lowercased()
                        if frontBefore.pid > 0,
                           lowerBundle != "com.apple.spotlight",
                           lowerBundle != "com.apple.campo",
                           !FocusDisposition.isPassiveOverlayCandidate(bundleID: frontBefore.bundleID, name: frontBefore.name),
                           !ExternalAppTracker.shared.isSelfApp(pid: frontBefore.pid, bundleID: frontBefore.bundleID, name: frontBefore.name) {
                            return frontBefore.pid
                        }
                        if let prev = spotlightOpenedByCurrentTurn?.underlyingAppPID, prev > 0 {
                            return prev
                        }
                        if let defaultPID = turnDefaultTargetApp?.pid, defaultPID > 0 {
                            return defaultPID
                        }
                        return nil
                    }()
                    replyState.spotlightLaunchUnderlyingAppPID = underlyingPID
                    revokedSpotlightRecoveryCandidate = nil
                    if let focus = spotlight?.queryFocus {
                        let currentGen = keyboardTargetGuardProbes?.focusGeneration()
                            ?? ExternalAppTracker.shared.currentFocusGeneration
                        spotlightOpenedByCurrentTurn = TurnOpenedSpotlightState(
                            turnEpoch: epoch,
                            verifiedFocus: focus,
                            underlyingAppPID: underlyingPID,
                            verifiedFocusGeneration: currentGen
                        )
                    } else {
                        // Never leave an unbound `verifiedFocus == nil` ownership record that could
                        // lazily adopt an unrelated external Campo window in a later round; the exact
                        // opened windowID is eagerly bound upon Guard-2 verification.
                        spotlightOpenedByCurrentTurn = nil
                    }
                }
                if let focus = spotlight?.queryFocus {
                    // Hot reuse (`cmd+a` + `backspace`): bump client-side `QueryRevision` and capture
                    // both AX digest and real Spotlight result-region luma digest so Gate 3 requires
                    // positive refresh evidence before allowing immediate `press enter`.
                    spotlightQueryRevisionCounter &+= 1
                    let preVisualDigest = spotlight?.visualDigest
                        ?? currentWatchdogThumbnailReading().flatMap {
                            SpotlightInputPolicy.spotlightResultRegionDigest(thumbnail: $0.thumbnail)
                        }
                    replyState.spotlightHotReuseState = SpotlightHotReuseState(
                        revision: spotlightQueryRevisionCounter,
                        queryFocus: focus,
                        preReuseQueryText: spotlight?.queryText,
                        preReuseResultDigest: spotlight?.resultDigest,
                        preReuseVisualDigest: preVisualDigest
                    )
                } else {
                    // Cold-open Spotlight launch: zero added hot-reuse delay before `press enter`.
                    replyState.spotlightHotReuseState = nil
                }
            } else if cmd.kind == .hotkey {
                spotlightOpenedByCurrentTurn = nil
                revokedSpotlightRecoveryCandidate = nil
                replyState.spotlightHotReuseState = nil
            } else if cmd.kind == .text {
                if var tx = replyState.activeKeyboardTransaction {
                    let utf16Count = cmd.text?.utf16.count ?? 0
                    let endedWithReturn = cmd.text?.hasSuffix("\n") == true
                    tx.deliveredUTF16Units = utf16Count
                    tx.deliveryState = endedWithReturn ? .submitted : .fullyDelivered
                    replyState.activeKeyboardTransaction = endedWithReturn ? nil : tx
                }
                if expectedKeyboardTarget?.isSpotlight == true,
                   spotlightOpenedByCurrentTurn?.turnEpoch == epoch,
                   let text = cmd.text,
                   !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    spotlightOpenedByCurrentTurn?.deliveredQueryText = true
                    spotlightOpenedByCurrentTurn?.verifiedFocusGeneration = keyboardTargetGuardProbes?.focusGeneration()
                        ?? ExternalAppTracker.shared.currentFocusGeneration
                }
                if replyState.spotlightHotReuseState != nil {
                    replyState.spotlightHotReuseState?.expectedQueryText = cmd.text
                    replyState.spotlightHotReuseState?.typedAt = CFAbsoluteTimeGetCurrent()
                }
            } else if SpotlightInputPolicy.isCoupledCommitKey(cmd, activeModifierFlags: activeModFlags) {
                if expectedKeyboardTarget?.isSpotlight == true {
                    expectedKeyboardTarget = nil
                    replyState.awaitingSpotlightVerification = false
                    replyState.preHotkeySpotlightSnapshot = nil
                    revokedSpotlightRecoveryCandidate = nil
                }
                replyState.activeKeyboardTransaction = nil
                replyState.spotlightHotReuseState = nil
            } else if cmd.kind == .press,
                      let rawKey = cmd.keyToken?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                      rawKey == "esc" || rawKey == "escape" {
                spotlightOpenedByCurrentTurn = nil
                revokedSpotlightRecoveryCandidate = nil
                replyState.spotlightHotReuseState = nil
                if expectedKeyboardTarget?.isSpotlight == true {
                    expectedKeyboardTarget = nil
                    establishExpectedKeyboardTarget(intent: .turnContext)
                }
            } else if cmd.kind == .click,
                      completed.telemetryNote != "thumbnail_pointer", completed.telemetryNote != "thumbnail_peek" {
                spotlightOpenedByCurrentTurn = nil
                revokedSpotlightRecoveryCandidate = nil
                // Keep the previous application baseline if the click yields PID 0 or a
                // transient overlay: Gate 1 must still re-verify it before allowing input.
                if expectedKeyboardTarget?.isSpotlight == true { expectedKeyboardTarget = nil }
                if keyboardFocusLoss == nil || (cmd.button ?? .left) == .left {
                    establishExpectedKeyboardTarget(intent: .click)
                }
                replyState.spotlightHotReuseState = nil
            } else if let pressIntent = SpotlightInputPolicy.targetIntentForPress(cmd) {
                let isSpotlightTabNavigation = expectedKeyboardTarget?.isSpotlight == true
                    && SpotlightInputPolicy.isSpotlightSelectionOnlyKey(cmd, activeModifierFlags: activeModFlags)
                if !isSpotlightTabNavigation {
                    spotlightOpenedByCurrentTurn = nil
                    revokedSpotlightRecoveryCandidate = nil
                    if expectedKeyboardTarget?.isSpotlight == true {
                        expectedKeyboardTarget = nil
                    }
                    if shortcut == "l", case let .app(process, windowID, _) = expectedKeyboardTarget {
                        // Selecting the location field cannot authorize a different window or
                        // a modal that gained focus while the shortcut was being delivered.
                        expectedKeyboardTarget = .app(process: process, windowID: windowID, intent: pressIntent)
                    } else {
                        establishExpectedKeyboardTarget(intent: pressIntent)
                    }
                    replyState.spotlightHotReuseState = nil
                }
            }
            let durationMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
            replyState.lastExecutedCommand = cmd
            replyState.lastExecutedCommandAt = CFAbsoluteTimeGetCurrent()
            let isRealPointerCommand = Self.isPointerMarkerCommand(cmd)
                && completed.telemetryNote != "thumbnail_pointer"
                && completed.telemetryNote != "thumbnail_peek"
            let executedPointerPoint: CGPoint? = isRealPointerCommand
                ? (completed.screenPoint ?? lastPointerScreenPoint)
                : nil
            if isRealPointerCommand, let executedPointerPoint {
                lastPointerScreenPoint = executedPointerPoint
                replyState.lastPointerAction = (kind: cmd.kind, screenPoint: executedPointerPoint)
            }
            if completed.dismissedAnnotation {
                replyState.dismissedAnnotationInTurn = true
            }
            // Starting a review countdown is NOT a user-approved or completed external command;
            // pending review status is surfaced separately via `Review:` in the Tier 2 header.
            // Uncertain dispatches (e.g. timed-out Dock AXPress) belong in `Uncertain commands:`,
            // never `Confirmed commands:`.
            if cmd.kind != .confirm {
                if completed.telemetryNote == "dock_ax_press_timed_out" {
                    replyState.uncertainSummaries.append("\(cmd.kind.rawValue): \(completed.summary)")
                } else {
                    replyState.confirmedSummaries.append("\(cmd.kind.rawValue): \(completed.summary)")
                }
            }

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
                emitTurnTTFMeaningfulIfNeeded(
                    kind: cmd.kind == .label ? "label" : "ink_text1",
                    streamed: streamingInkTextID != nil
                )
                replyState.visualReplyTexts.append(visualText)
                if replyState.proseLines.isEmpty {
                    let merged = replyState.visualReplyTexts.joined(separator: "\n")
                    latestAssistantReply = merged
                    state.streamingAnswerIsProse = false
                    state.streamingAnswer = merged
                }
            }

            // Quit can expose another application or a save dialog. Seal the response,
            // including late stream deltas, and settle before taking the next picture.
            if shortcut == "q" {
                replyState.rejectRemainingResponse = true
                recordCancelledCommands(pendingCommands.map(\.command))
                pendingCommands.removeAll()
                expectedKeyboardTarget = nil
                spotlightOpenedByCurrentTurn = nil
                revokedSpotlightRecoveryCandidate = nil
                requireFreshObservation()
            }
            guard let postCapture = await captureMidBatchPostStepScreenshotIfNeeded(
                cmd: cmd,
                rawLine: rawLine,
                epoch: epoch,
                pointerScreenPoint: executedPointerPoint
            ) else { return }
            let screenChanged = postCapture.screenChanged
            let postScreenshotName = postCapture.screenshotName

            let frontAfter = currentFrontmostIdentity()
            if frontBefore.pid > 0, frontAfter.pid > 0, frontAfter.pid != frontBefore.pid,
               !FocusDisposition.isPassiveOverlayCandidate(bundleID: frontAfter.bundleID, name: frontAfter.name),
               !ExternalAppTracker.shared.isSelfApp(pid: frontAfter.pid, bundleID: frontAfter.bundleID, name: frontAfter.name) {
                replyState.observedForegroundAppSwitch = true
            }
            if !frontAfter.name.isEmpty && activeTurnFrontmostApps.last != frontAfter.name {
                activeTurnFrontmostApps.append(frontAfter.name)
            }
            activeTurnExecutedMemoryCommands.append(
                MemoryExecutedCommand(tool: cmd.kind.rawValue, rawLine: rawLine, ok: true, error: nil)
            )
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
            let loggedScreenPoint: CGPoint? = isRealPointerCommand
                ? executedPointerPoint
                : (cmd.kind == .confirm ? lastPointerScreenPoint : nil)
            let composerHasFocus = state.isTextComposing || (state.isComposerHoldingKeyboardFocus?() ?? false)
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
                screenPoint: loggedScreenPoint,
                generation: epochCoordinator.currentEpoch,
                composerHoldsKeyFocus: composerHasFocus,
                bundleID: frontAfter.bundleID,
                round: activeTurnRound > 0 ? activeTurnRound : nil,
                callID: activeTurnCallID
            )

            if cmd.kind == .confirmCancel,
               completed.summary == "Cancelled pending review.",
               appSession.latestReviewOutcome?.mode == .hardApproval,
               !pendingCommands.isEmpty {
                // `confirm.cancel` can ONLY cancel — never bypass a Hard Approval gate to run queued tail actions.
                let skippedCount = pendingCommands.count
                recordCancelledCommands(pendingCommands.map(\.command))
                pendingCommands.removeAll()
                replyState.abortedBatchOnError = true
                replyState.errorDiagnostics.append(
                    "confirm.cancel dismissed hard approval and discarded \(skippedCount) queued trailing command(s)."
                )
                return
            }

            if cmd.kind == .stop || cmd.kind == .hangup {
                if cmd.kind == .stop {
                    replyState.stoppedByControlCommand = true
                } else {
                    replyState.hungUpByControlCommand = true
                }
                pendingCommands.removeAll()
                replyState.activeStreamingInkText = nil
                replyState.dismissedStreamingText1 = false
                cancelAllStreamingInkTexts()
                return
            }

            guard recordRapidPressBurstPostStep(
                isRapidPressStep: isRapidPressStep,
                frontAfterPID: frontAfter.pid,
                stepStartedAt: startTime
            ) else { return }
        }

        // Queue drained cleanly: clear executing barrier so any partial `ink text1` line held behind
        // an earlier `.ink` command begins streaming immediately in strict FIFO order.
        replyState.executingCommandKind = nil
        replyState.executingCommand = nil
        syncPhysicalYieldDispatchState()
        if !Task.isCancelled,
           epoch == turnEpoch,
           responseInFlight,
           !replyState.abortedBatchOnError,
           !replyState.isLockedAgainstFurtherStreamItems {
            updatePartialLineStreamingPreview()
        }
    }

    private func executeSingleCommand(
        _ command: SkydiveAppEvent.Command,
        streamingInkTextID: UUID? = nil
    ) async throws -> DesktopInput.CompletedCommand {
        guard await mayDispatch(command, epoch: turnEpoch) else { throw CancellationError() }
        if let interruptReason = env.interruptCheck?() {
            throw DesktopControlError.userInputConflict(interruptReason)
        }
        let isExternalOSAction = Self.externalOSActionCommands.contains(command.kind)
        if Self.externalOSKeyboardCommands.contains(command.kind),
           (state.isTextComposing || (state.isComposerHoldingKeyboardFocus?() ?? false)) {
            state.onReleaseFocus?()
        }
        if isExternalOSAction {
            recordExternalOSActionExecuted()
        }
        setFinalizingStreamingInkTextID(streamingInkTextID)
        defer { setFinalizingStreamingInkTextID(nil) }
        if command.kind == .confirm {
            pendingConfirmDispatchContext = (epoch: turnEpoch, responseGeneration: activeResponseGeneration)
        }
        defer {
            if command.kind == .confirm {
                pendingConfirmDispatchContext = nil
            }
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

        let effectiveCommand: SkydiveAppEvent.Command
        switch try await validateAndRouteMultiDisplayCommand(command) {
        case .handled(let completed):
            return completed
        case .proceed(let routed):
            effectiveCommand = routed
        }

        guard await mayDispatch(effectiveCommand, epoch: turnEpoch) else { throw CancellationError() }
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
            prepareAgentCursorTakeoverIfNeeded(preTakeoverPoint: currentLiveCursorPoint())
            lastPointerScreenPoint = screenPt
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
            let picturePt = CoordinateResolver.cgPointToFramePixel(screenPt, in: space)
            return DesktopInput.CompletedCommand(
                command: effectiveCommand,
                summary: "Moved pointer to (\(Int(picturePt.x.rounded())),\(Int(picturePt.y.rounded()))).",
                screenPoint: screenPt
            )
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
            prepareAgentCursorTakeoverIfNeeded(preTakeoverPoint: currentLiveCursorPoint())
            lastPointerScreenPoint = screenPt
            state.agentCursorTarget = screenPt
            let btn = (effectiveCommand.button ?? .left).rawValue
            let count = effectiveCommand.clickCount ?? 1
            await clickHook(screenPt, btn, count, [])
            let picturePt = CoordinateResolver.cgPointToFramePixel(screenPt, in: space)
            return DesktopInput.CompletedCommand(
                command: effectiveCommand,
                summary: "Clicked \(btn) at (\(Int(picturePt.x.rounded())),\(Int(picturePt.y.rounded()))).",
                screenPoint: screenPt
            )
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
        if Self.visualActionCommands.contains(effectiveCommand.kind) {
            // No executor hop between the final cancellation check, mutation and progress accounting.
            try Task.checkCancellation()
            return try await commandExecutor.execute(effectiveCommand, isolation: MainActor.shared)
        }
        return try await commandExecutor.execute(effectiveCommand)
    }

    private func finalizeCurrentResponse(
        metadata: ResponseTerminalMetadata,
        responseGeneration: UInt64? = nil
    ) {
        let effectiveGeneration = responseGeneration ?? activeResponseGeneration
        lastResponseTerminalMetadata = metadata
        let isIncompleteStream = (metadata.outcome != .completed)
        let isHardStop = metadata.isHardSafetyOrZeroUsageStop

        // Terminal events commit user input in ResponsesClient. A later continuation
        // can roll back its own request, but not this already-delivered handoff.
        activeTurnDeliveredVisualSummary = nil
        acknowledgeSteering(forGeneration: effectiveGeneration)
        if isHardStop {
            // Synchronous MainActor cutoff BEFORE awaiting `commandRunnerTask`:
            // seal this generation, revoke permit, cancel unstarted queued commands (e.g. a queued
            // `click` behind an in-flight `sleep`), abort active sleep, release held inputs, and
            // publish only the clean localized Chinese pause notice.
            replyState.rejectRemainingResponse = true
            executionPermit.revoke()
            recordCancelledCommands(pendingCommands.map(\.command))
            pendingCommands.removeAll()
            commandRunnerTask?.cancel()
            _ = commandExecutor.releaseAllHeldInputs()
            replyState.deferredRefusalProse = nil
            replyState.heldRefusalProseLine = nil
            pendingStreamedProseTTFMeaningfulMs = nil
            cancelActiveStreamingInkTextPreviewIfAny()
            if let discarded = replyState.parser.discardIncompleteTrailingBuffer() {
                let preview = telemetry.keepText
                    ? String(discarded.prefix(80))
                    : "<redacted:\(discarded.count)>"
                telemetry.logEvent("response.incomplete_trailing_discarded", fields: [
                    "discarded_chars": discarded.count,
                    "discarded_preview": preview,
                ])
            }
            let notice = Self.localizedNonCompletedNotice(for: metadata.outcome)
            latestAssistantReply = notice
            publishProseNarrationWithBackdropContrast(notice, isStreaming: false)
        } else if isIncompleteStream {
            replyState.deferredRefusalProse = nil
            replyState.heldRefusalProseLine = nil
            pendingStreamedProseTTFMeaningfulMs = nil
            cancelActiveStreamingInkTextPreviewIfAny()
            if let discarded = replyState.parser.discardIncompleteTrailingBuffer() {
                let preview = telemetry.keepText
                    ? String(discarded.prefix(80))
                    : "<redacted:\(discarded.count)>"
                telemetry.logEvent("response.incomplete_trailing_discarded", fields: [
                    "discarded_chars": discarded.count,
                    "discarded_preview": preview,
                ])
            }
        } else {
            let trailing = replyState.parser.finish()
            handleParsedStreamItems(trailing)
            flushHeldRefusalProseLineIfNeeded()
        }
        if state.isStreamingAnswer {
            state.isStreamingAnswer = false
        }

        let rawOutput = replyState.rawAssistantText.trimmingCharacters(in: .whitespacesAndNewlines)
        let roundForLog = activeTurnRound > 0 ? activeTurnRound : nil
        let callIDForLog = activeTurnCallID
        if !rawOutput.isEmpty {
            telemetry.logAssistantRawWire(rawOutput, round: roundForLog, callID: callIDForLog)
        }
        let proseReply = replyState.proseLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !proseReply.isEmpty && !isHardStop {
            telemetry.logAssistantReply(proseReply, round: roundForLog, callID: callIDForLog)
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
            if let verify = self.earlyHandoffVerifyTask,
               self.activeEarlyPlannerTurn?.turnEpoch == epoch {
                await verify.value
            }
            if !self.pendingVFSPatchTasks.isEmpty {
                let patchTasks = Array(self.pendingVFSPatchTasks.values)
                for task in patchTasks {
                    await task.value
                }
            }
            guard !Task.isCancelled,
                  epoch == self.turnEpoch,
                  !self.yieldingToSteering,
                  !self.yieldingToPhysicalInput else { return }

            let effectiveCount = self.replyState.effectiveCompletedCommandCount
            self.telemetry.logResponseTerminal(
                metadata,
                round: roundForLog,
                callID: callIDForLog,
                executedCommands: effectiveCount
            )

            let executedAnyEffectiveAction = effectiveCount > 0 || !self.replyState.patchSummaries.isEmpty
            let shouldFinalizeAsNonCompleted: Bool = {
                if isHardStop {
                    return true
                }
                switch metadata.outcome {
                case .filtered, .refused, .failed, .cancelled:
                    return true
                case .incompleteUnknown, .outputLimit:
                    return !executedAnyEffectiveAction
                case .completed:
                    return false
                }
            }()

            if shouldFinalizeAsNonCompleted {
                self.responseInFlight = false
                await self.finalizeNonCompletedGeneration(
                    epoch: epoch,
                    metadata: metadata,
                    responseGeneration: effectiveGeneration,
                    logResponseTerminal: false
                )
                return
            }

            // Clean Soft Review (`confirm MS X,Y` with no batch error): pause continuation while the
            // hollow countdown ring is visible until user presses Tab/Esc or deadline elapses, then
            // capture a fresh screenshot for model re-evaluation (NEVER auto-clicks).
            if let pending = self.appSession.evaluatePendingReview(nowMonotonic: self.monotonicNowProvider()),
               pending.mode == .softPacing,
               pending.phase == .awaitingUser,
               !self.replyState.abortedBatchOnError,
               self.replyState.errorDiagnostics.isEmpty,
               !self.replyState.stoppedByControlCommand,
               !self.replyState.hungUpByControlCommand {
                _ = await self.waitForReviewResolution(review: pending, epoch: epoch)
                guard !Task.isCancelled, epoch == self.turnEpoch else { return }
            }

            self.responseInFlight = false
            self.completedModelTurns += 1
            let recheck = self.unverifiedTransitionAtStop()
            let stopErrorSelfHeal = (recheck == nil) && self.canSelfHealStopWithErrors()
            let needsContinuation = recheck != nil || self.shouldContinueAfterResponse(allowStopErrorSelfHeal: stopErrorSelfHeal)
            let cappedTail = !self.withinContinuationLimit && self.pendingAdditiveContinuation?.turnEpoch == epoch
                && !self.replyState.hungUpByControlCommand && !self.state.isMuted
            if needsContinuation && self.withinContinuationLimit {
                await self.waitForActiveFollowUpSpeechBeforeContinuation(
                    epoch: epoch,
                    recheck: recheck,
                    stopErrorSelfHeal: stopErrorSelfHeal
                )
                guard !Task.isCancelled,
                      epoch == self.turnEpoch,
                      !self.yieldingToSteering,
                      !self.yieldingToPhysicalInput else { return }
                await self.sendContinuationTurn(epoch: epoch, recheck: recheck, stopErrorSelfHeal: stopErrorSelfHeal)
            } else if needsContinuation || cappedTail {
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
                await self.completeActiveTurn(epoch: epoch, statusOverride: "已连续执行 \(self.completedModelTurns) 轮并暂停")
            } else {
                await self.completeActiveTurn(epoch: epoch)
            }
        }
    }

    /// A model stop still seals the batch and releases inputs. Only reconsider task completion
    /// after the runner drains, never when a stop was merely queued (e.g. failed focus check).
    private func unverifiedTransitionAtStop() -> TransitionRecheck? {
        guard replyState.stoppedByControlCommand, replyState.executedCommands.last == .stop,
              !replyState.hungUpByControlCommand,
              !replyState.abortedBatchOnError, replyState.visualReplyTexts.isEmpty,
              !ActiveTurnBargeInGuard.isExplicitCancelOrStopUtterance(activeTurnRawVoicePrompt ?? activeTurnUserPrompt)
        else { return nil }

        let batch = replyState.executedCommandEntries.dropLast() // exclude the executed stop
        if !checkedTransitions.contains(.spotlight), let launcher = batch.lastIndex(where: {
            $0.kind == .hotkey && $0.hotkeyName.flatMap(SymbolicHotKey.parse) == .spotlight
        }) {
            let submitted = batch.suffix(from: launcher).contains { command in
                guard command.kind == .press, let key = command.keyToken?.lowercased() else { return false }
                return key == "enter" || key == "return"
            }
            if !submitted || isSpotlightVisibleForRecheck() {
                return .spotlight
            }
        }
        guard !checkedTransitions.contains(.softWait),
              let last = batch.last, last.kind == .sleep, !last.hardSleep,
              batch.contains(where: { Self.externalOSActionCommands.contains($0.kind) })
        else { return nil }
        return .softWait
    }

    private func canSelfHealStopWithErrors() -> Bool {
        !stopErrorSelfHealUsedInTurn
            && replyState.stoppedByControlCommand
            && !replyState.hungUpByControlCommand
            && !replyState.errorDiagnostics.isEmpty
            && !ActiveTurnBargeInGuard.isExplicitCancelOrStopUtterance(activeTurnRawVoicePrompt ?? activeTurnUserPrompt)
    }

    private func shouldContinueAfterResponse(allowStopErrorSelfHeal: Bool = false) -> Bool {
        Self.shouldContinueAfterResponse(
            executedCommands: replyState.executedCommandEntries,
            errorDiagnostics: replyState.errorDiagnostics,
            visualReplyTexts: replyState.visualReplyTexts,
            stoppedByControlCommand: replyState.stoppedByControlCommand,
            hungUpByControlCommand: replyState.hungUpByControlCommand,
            hasActiveTask: appSession.activeTask() != nil,
            hasActiveInkTool: inkLayer.activeTool != nil,
            allowStopErrorSelfHeal: allowStopErrorSelfHeal
        )
    }

    /// Pure continuation decision helper implementing the canonical post-response continuation contract:
    /// 1. Explicit termination (`hangup` always -> `false`; `stop` -> `false`, except at most 1 bounded
    ///    self-heal continuation per user turn when `allowStopErrorSelfHeal` is `true` and `!errorDiagnostics.isEmpty`).
    /// 2. Error recovery (`!errorDiagnostics.isEmpty`) -> `true`.
    /// 3. External OS action / observation (`observationRequiringCommands`) -> `true`.
    /// 4. Pure prose reply (0 commands) -> `false`.
    /// 5. `task.finish`: `true` if a next queued task is now active, else `false`.
    /// 6. Non-terminal prep/state-setup (unclosed ink tools, `canvas` open/clear/focus/move/resize/rename,
    ///    `annotations.clear`, `task.activate`, `task.dismiss`, `angle`, `confirm.cancel`) without `stop` -> `true`
    ///    even when `proseLines` is non-empty; `canvas close`-only cleanup stays terminal (`false`).
    /// 7. Terminal visual answer (`ink text1` or `label` / `platter + label`) with no trailing prep command -> `false`.
    /// 8. Any remaining non-terminal drawing/canvas commands without `stop` -> `true`.
    public nonisolated static func shouldContinueAfterResponse(
        executedCommands: [SkydiveAppEvent.Command],
        errorDiagnostics: [String],
        visualReplyTexts: [String],
        stoppedByControlCommand: Bool,
        hungUpByControlCommand: Bool,
        hasActiveTask: Bool,
        hasActiveInkTool: Bool = false,
        allowStopErrorSelfHeal: Bool = false
    ) -> Bool {
        if hungUpByControlCommand {
            return false
        }
        if stoppedByControlCommand {
            return allowStopErrorSelfHeal && !errorDiagnostics.isEmpty
        }
        if !errorDiagnostics.isEmpty {
            return true
        }
        if executedCommands.contains(where: { observationRequiringCommands.contains($0.kind) }) {
            return true
        }
        if executedCommands.isEmpty {
            return false
        }
        if executedCommands.contains(where: { $0.kind == .taskFinish }) {
            return hasActiveTask
        }
        if hasActiveInkTool || hasUnclosedInkGesture(in: executedCommands) {
            return true
        }
        if executedCommands.allSatisfy({ $0.kind == .canvas && $0.canvasOperation == .close }) {
            return false
        }
        if !visualReplyTexts.isEmpty {
            let trailingCommands: ArraySlice<SkydiveAppEvent.Command>
            if let lastVisualIdx = executedCommands.lastIndex(where: isTerminalVisualAnswerCommand) {
                trailingCommands = executedCommands.dropFirst(lastVisualIdx + 1)
            } else {
                trailingCommands = executedCommands[...]
            }
            return trailingCommands.contains(where: isNonTerminalPrepCommand)
        }
        return true
    }

    private nonisolated static func isTerminalVisualAnswerCommand(_ command: SkydiveAppEvent.Command) -> Bool {
        if command.kind == .label {
            return !(command.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
        if command.kind == .ink, command.ink?.tool == .text1 {
            return !(command.ink?.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
        return false
    }

    private nonisolated static func isNonTerminalPrepCommand(_ command: SkydiveAppEvent.Command) -> Bool {
        switch command.kind {
        case .canvas:
            let op = command.canvasOperation ?? .open
            switch op {
            case .open, .clear, .focus, .move, .resize, .rename:
                return true
            case .close:
                return false
            }
        case .annotationsClear, .taskActivate, .taskDismiss, .angle, .confirmCancel:
            return true
        case .ink:
            guard let ink = command.ink else { return false }
            switch ink.tool {
            case .bg, .eraser, .selection:
                return true
            case .pen, .pen2, .pen3, .pen4, .pen5, .pen6, .pen7:
                return ink.gesture == .down || ink.gesture == .hold || ink.gesture == .move
            case .text1:
                return false
            }
        default:
            return false
        }
    }

    private nonisolated static func hasUnclosedInkGesture(in commands: [SkydiveAppEvent.Command]) -> Bool {
        var openTool: SkydiveAppEvent.Ink.Tool? = nil
        for cmd in commands {
            if cmd.kind == .annotationsClear && (cmd.placement?.canvasID?.isEmpty ?? true) {
                openTool = nil
                continue
            }
            guard cmd.kind == .ink, let ink = cmd.ink else { continue }
            switch ink.gesture {
            case .down, .hold:
                openTool = ink.tool
            case .move:
                if ink.tool != .bg {
                    openTool = ink.tool
                }
            case .up, .lift:
                if openTool == ink.tool {
                    openTool = nil
                }
            default:
                break
            }
        }
        return openTool != nil
    }

    private var withinContinuationLimit: Bool {
        maxContinuationTurns == 0 || completedModelTurns < maxContinuationTurns
    }

    private func eligibleAdditiveContinuation(epoch: UInt64) -> AdditiveContinuation? {
        guard let queued = pendingAdditiveContinuation, queued.turnEpoch == epoch,
              withinContinuationLimit, !state.isMuted, !replyState.hungUpByControlCommand else { return nil }
        return queued
    }

    private func sendContinuationTurn(
        epoch: UInt64,
        recheck: TransitionRecheck?,
        stopErrorSelfHeal: Bool = false,
        steering: Bool = false,
        physicalYieldFence: PhysicalYieldFence? = nil,
        preCapturedFreshFrame: CapturedFrame? = nil
    ) async {
        await transportCancellation?.value
        guard !Task.isCancelled, epoch == turnEpoch else { return }
        // Clear any prior finished command action title (e.g. "Pressing key") immediately
        // before post-action settle, fresh capture, or waiting on remote `response.created`.
        state.blossomStatus.beginResponseTurn()

        let isPhysicalYieldHandoff = (physicalYieldFence != nil) && !steering
        // Losing an unsubmitted query between responses must not silently retarget
        // the next text/Return to the application underneath the overlay.
        let pendingLaunch = recheck == nil && !stopErrorSelfHeal && (steering || replyState.preHotkeySpotlightSnapshot?.queryFocus == nil)
        let keepSpotlightTarget = pendingLaunch && replyState.awaitingSpotlightVerification
        let stillOpen = !keepSpotlightTarget && refreshAgentOpenedSpotlightIfStillActive(epoch: epoch)
        if !keepSpotlightTarget, !stillOpen, expectedKeyboardTarget?.isSpotlight == true {
            await revokeKeyboardFocus(.spotlightNotQueryReady, delivery: replyState.activeKeyboardTransaction?.deliveryState ?? .notStarted, epoch: epoch)
            guard !Task.isCancelled, epoch == turnEpoch else { return }
        }
        let forceObservation = replyState.requiresFreshObservation
        // Keep the Final queued across capture awaits: a superseding handoff must see it too.
        let hasEarlyFinalContinuation = !steering && eligibleAdditiveContinuation(epoch: epoch) != nil
        // A pre-stop screenshot may predate the wait, UI transition, or partial drawing before error self-heal.
        var attachments = (!forceObservation && !steering && !hasEarlyFinalContinuation && !isPhysicalYieldHandoff && recheck == nil && !stopErrorSelfHeal) ? Self.selectBatchScreenshots(
            replyState.batchScreenshots,
            maxCount: batchScreenshotLimit
        ) : []
        var attachedGeometry: DisplayGeometry?
        var attachedSleepSnapshot: SleepScreenSnapshot?
        if let lastJPEG = attachments.last?.jpegData,
           let meta = replyState.batchScreenshotMetadata.last(where: { $0.outboundJPEG == lastJPEG }) {
            attachedGeometry = meta.geometry
            attachedSleepSnapshot = meta.sleepSnapshot
        }
        var continuationScreenshotName: String? = attachments.isEmpty ? nil : replyState.batchScreenshots.last?.screenshotName
        var continuationPictureW: Int? = attachments.isEmpty ? nil : replyState.batchScreenshots.last?.pictureWidth
        var continuationPictureH: Int? = attachments.isEmpty ? nil : replyState.batchScreenshots.last?.pictureHeight
        var continuationEncodedW: Int? = attachments.isEmpty ? nil : replyState.batchScreenshots.last?.encodedWidth
        var continuationEncodedH: Int? = attachments.isEmpty ? nil : replyState.batchScreenshots.last?.encodedHeight
        var suppliedPictureMonotonic: CFAbsoluteTime? = attachments.isEmpty ? nil : replyState.batchScreenshots.last?.capturedAtMonotonic
        let excludeTrailingStop = (steering || hasEarlyFinalContinuation || isPhysicalYieldHandoff || recheck != nil || stopErrorSelfHeal) && replyState.executedCommands.last == .stop
        let lastExecuted = replyState.executedCommands.dropLast(excludeTrailingStop ? 1 : 0).last
        let needsPostWaitFreshFrame = (lastExecuted == .sleep)
            && replyState.batchScreenshots.last?.commandKind != lastExecuted
        var verifiedNACKFence: PhysicalYieldFence? = isPhysicalYieldHandoff ? physicalYieldFence : nil
        if attachments.isEmpty || needsPostWaitFreshFrame {
            let needsPostActionSettle =
                !isPhysicalYieldHandoff
                && !replyState.abortedBatchOnError
                && replyState.executedCommands.contains(where: { Self.observationRequiringCommands.contains($0) })
                && lastExecuted != .sleep
                && lastExecuted != .inspect
                && lastExecuted != .canvasList
            if needsPostActionSettle {
                await performPostActionSettleBeforeContinuation(epoch: epoch)
                guard !Task.isCancelled, epoch == turnEpoch else { return }
            }

            let captureFreshFrame: () async -> CapturedFrame? = {
                let fence = self.multiDisplayCoordinator.snapshot()
                let includeStrip = Self.shouldIncludeMultiDisplayStripOnContinuation(
                    completedModelTurns: self.completedModelTurns,
                    isPeekingDisplay: fence.isPeekingDisplay,
                    holdingDisplaySwitchFrames: fence.holdingDisplaySwitchFrames,
                    hasPendingDisplayNotice: !self.pendingDisplayNotices.isEmpty
                )
                return await self.captureLatestFrame(forceFresh: true, includeMultiDisplayStrip: includeStrip)
            }

            var frame: CapturedFrame?
            if let preCapturedFreshFrame, !forceObservation {
                frame = preCapturedFreshFrame
            } else {
                frame = await captureFreshFrame()
            }
            guard !Task.isCancelled, epoch == turnEpoch else { return }

            // Steering must share the exact same `satisfyFenceIfFresh()` check as physical yield:
            // retry briefly for a fresh frame, and NEVER emit a NACK claiming a fresh picture if stale.
            if steering, let supersededFence = physicalYieldFence {
                var attempts = 0
                while let candidate = frame,
                      !Task.isCancelled,
                      epoch == turnEpoch,
                      attempts < 6 {
                    if let cleared = physicalMonitor.satisfyFenceIfFresh(
                        pictureTime: candidate.capturedAtMonotonic,
                        now: monotonicNowProvider(),
                        matching: supersededFence
                    ) {
                        verifiedNACKFence = cleared
                        break
                    }
                    attempts += 1
                    await sleepForPhysicalYield(nanoseconds: 25_000_000, epoch: epoch)
                    guard !Task.isCancelled, epoch == turnEpoch else { return }
                    frame = await captureFreshFrame()
                }
                if verifiedNACKFence == nil, let candidate = frame {
                    verifiedNACKFence = physicalMonitor.satisfyFenceIfFresh(
                        pictureTime: candidate.capturedAtMonotonic,
                        now: monotonicNowProvider(),
                        matching: supersededFence
                    )
                }
            }

            if let frame, (!forceObservation && !steering && !isPhysicalYieldHandoff && recheck == nil) || !frame.jpegData.isEmpty {
                updateCoordinateSpace(from: frame)
                await syncTransportPictureGeometryIfNeeded(from: frame)
                guard !Task.isCancelled, epoch == turnEpoch else { return }
                lastFrameMonotonicSeconds = frame.capturedAtMonotonic
                suppliedPictureMonotonic = frame.capturedAtMonotonic
                appSession.recordPicture(
                    SkydiveAppSession.Picture(
                        width: frame.geometry.imageWidth,
                        height: frame.geometry.imageHeight,
                        displayPointsPerPixel: frame.geometry.screenWidth / Double(max(1, frame.geometry.imageWidth)),
                        capturedAtMonotonic: lastFrameMonotonicSeconds
                    )
                )
                if !isPhysicalYieldHandoff && !steering {
                    _ = physicalMonitor.satisfyFenceIfFresh(
                        pictureTime: frame.capturedAtMonotonic,
                        now: monotonicNowProvider()
                    )
                }
                let outboundJPEG = frame.jpegData
                let actionLabel: String
                if steering {
                    actionLabel = "voice_steering"
                } else if isPhysicalYieldHandoff {
                    actionLabel = "physical_yield_nack"
                } else if recheck != nil {
                    actionLabel = "recheck"
                } else if stopErrorSelfHeal {
                    actionLabel = "self_heal"
                } else {
                    actionLabel = lastExecuted?.rawValue ?? "continuation"
                }
                continuationScreenshotName = telemetry.saveScreenshot(
                    outboundJPEG,
                    step: stepCount,
                    action: actionLabel,
                    round: activeTurnRound + 1
                )?.lastPathComponent
                continuationPictureW = frame.geometry.imageWidth
                continuationPictureH = frame.geometry.imageHeight
                continuationEncodedW = frame.cgImage.width
                continuationEncodedH = frame.cgImage.height
                attachedGeometry = frame.geometry
                attachedSleepSnapshot = SleepScreenSnapshot(frame)
                attachments = [ScreenImageAttachment(jpegData: outboundJPEG)]
            } else if forceObservation || recheck != nil || steering || isPhysicalYieldHandoff {
                failActiveTurn("无法获取操作后的屏幕画面，已暂停验证。", preserveYoungerActiveSpeech: true)
                return
            }
        }

        // Advance `modelObservedPictureTime` ONLY for the picture actually delivered to the next model response.
        if let supplied = suppliedPictureMonotonic {
            modelObservedPictureTime = supplied
            commandExecutor.updatePictureTimestamp(supplied)
        }

        // Decouple snapshot identity from raw JPEG byte equality so optional pointer-marker
        // re-encoding (`SKYDIVE_POINTER_MARKER=1`) never breaks subsequent sleep deduplication.
        let screen = attachments.isEmpty ? nil : attachedSleepSnapshot
        let lastPointerHint: String? = {
            guard let pointerAction = replyState.lastPointerAction,
                  let geometry = attachedGeometry else {
                return nil
            }
            return Self.formatLastPointerHint(
                action: pointerAction.kind,
                screenPoint: pointerAction.screenPoint,
                geometry: geometry
            )
        }()
        let canOmitScreenshot = !forceObservation && !steering && !hasEarlyFinalContinuation && !isPhysicalYieldHandoff && recheck == nil && !stopErrorSelfHeal && !replyState.executedCommands.isEmpty
            && replyState.executedCommands.allSatisfy { $0 == .sleep }
            && replyState.patchSummaries.isEmpty
            && replyState.errorDiagnostics.isEmpty
            && !replyState.abortedBatchOnError
            && attachments.count == 1
            && peekDisplayChangeNotice().notice == nil
        // Report the confirmed actions, not "stop: Stopped." as evidence of completion.
        var confirmed = replyState.confirmedSummaries
        if excludeTrailingStop { _ = confirmed.popLast() }
        let userInputNACKNotice = verifiedNACKFence.map {
            SkydiveSystemPrompt.formatUserInputInterruptionNACK(
                fence: $0,
                freshPictureMonotonic: modelObservedPictureTime
            )
        }
        // A newer steering command takes precedence. Preserve the whole earlier goal
        // as context, but never dispatch its tail independently after the redirect.
        let earlyFinalContinuation = eligibleAdditiveContinuation(epoch: epoch)
        pendingAdditiveContinuation = nil
        if steering, let earlyFinalContinuation {
            activeTurnUserPrompt = earlyFinalContinuation.prompt
        }
        let earlyContinuationNotice = steering ? nil : earlyFinalContinuation.map {
            Self.earlyTurnCompletedContinuationHeader(earlierPartial: $0.dispatchedPartial)
        }
        let continuationGen = realtime.reserveResponseGeneration()
        let steeringItems = steering ? steeringInbox.deliver(forGeneration: continuationGen) : []
        let steeringRequest = steering ? steeringItems.map(\.text).joined(separator: "\n") : nil
        let willHaveDeliveredVisualSummary = (activeTurnDeliveredVisualSummary != nil) || (pendingVisualSummary != nil)

        var transitionRecheckNotice: String? = nil
        var stopErrorSelfHealNotice: String? = nil
        if let recheck {
            checkedTransitions.insert(recheck)
            telemetry.logEvent("turn.unverified_transition_recheck", fields: [
                "reason": recheck.rawValue,
                "recheck_index": checkedTransitions.count,
            ])
            transitionRecheckNotice = "[Transition recheck] You stopped before observing the result. Verify the user's original goal against this new screenshot. "
                + "If complete, reply only with `stop`. Otherwise continue only the remaining steps without `stop`. "
                + "Never repeat a send or submission; ask if its outcome is unclear."
        } else if stopErrorSelfHeal {
            stopErrorSelfHealUsedInTurn = true
            telemetry.logEvent("turn.stop_error_self_heal", fields: [
                "error_count": replyState.errorDiagnostics.count,
            ])
            stopErrorSelfHealNotice = "[Self-heal after command errors] One or more commands failed before `stop`. "
                + "Review the error diagnostics and current screen above, fix any missing or rejected commands, "
                + "and finish with `stop` once complete."
        }
        var screenshotDeduped = false
        if canOmitScreenshot, let previous = lastSentScreen, previous.epoch == epoch,
           let screen, let mad = previous.snapshot.unchangedMaxBlockMAD(screen) {
            attachments.removeAll()
            screenshotDeduped = true
            telemetry.logEvent("continuation.sleep_screenshot_deduped", fields: [
                "sleep_commands": replyState.executedCommands.count,
                "max_block_mad": (mad * 100.0).rounded() / 100.0
            ])
        } else {
            lastSentScreen = screen.map { (epoch, $0) }
        }

        let header = buildTier2TurnHeader(
            confirmedCommands: confirmed,
            uncertainCommands: replyState.uncertainSummaries,
            errorDiagnostics: replyState.errorDiagnostics + [keyboardFocusLoss?.recoveryHint].compactMap { $0 },
            isContinuation: true,
            inputSource: (steering || hasEarlyFinalContinuation) ? "voice" : currentTurnInputSource,
            userInputInterruptionNotice: userInputNACKNotice,
            targetAppOverride: currentFrontmostIdentity(),
            lastPointerHint: lastPointerHint,
            earlyPartialNoticeOverride: earlyContinuationNotice,
            continuationUserRequest: !steering ? earlyFinalContinuation?.prompt : nil,
            isVoiceSteeringUpdate: steering,
            effectLedgerSummary: (steering || isPhysicalYieldHandoff) ? effectLedger.summary : nil,
            priorGoalContext: (steering && !willHaveDeliveredVisualSummary) ? String(activeTurnUserPrompt.prefix(320)) : nil,
            activeGoalContext: (!steering && isPhysicalYieldHandoff && !activeTurnUserPrompt.isEmpty) ? String(activeTurnUserPrompt.prefix(320)) : nil,
            latestUserRequest: steeringRequest,
            transitionRecheckNotice: transitionRecheckNotice,
            stopErrorSelfHealNotice: stopErrorSelfHealNotice,
            screenUnchangedAfterSleep: screenshotDeduped
        )

        if !steering, let earlyCont = earlyFinalContinuation {
            activeTurnUserPrompt = earlyCont.prompt
            activeTurnRawVoicePrompt = earlyCont.finalText
            activeTurnRawVoiceUtteranceID = earlyCont.utteranceID
            if var scoped = activeTurnScopedUnactedUtteranceIDs {
                for uid in earlyCont.utteranceIDs where !uid.isEmpty { scoped.insert(uid) }
                if let uid = earlyCont.utteranceID, !uid.isEmpty { scoped.insert(uid) }
                activeTurnScopedUnactedUtteranceIDs = scoped
            }
            activeTurnVisualProgress = VisualProgress(request: earlyCont.finalText)
            currentTurnInputSource = "voice"
            state.liveTranscript = earlyCont.finalText
            state.transcriptFeedback.showAcknowledged(earlyCont.finalText, source: "voice")
            turnDefaultTargetApp = currentFrontmostIdentity()
        }
        if steering {
            let request = steeringRequest ?? ""
            activeTurnVisualProgress = VisualProgress(request: request)
            activeTurnRawVoicePrompt = request
            activeTurnRawVoiceUtteranceID = steeringItems.last?.id
            currentTurnInputSource = "voice"
            state.liveTranscript = request
            state.transcriptFeedback.showAcknowledged(request, source: "voice")
            turnDefaultTargetApp = currentFrontmostIdentity()
            latestAssistantReply = ""
            state.streamingAnswer = ""
            state.currentTurnHasFormalVisualAnswer = false
            physicalYieldHardRefusalMetadata = nil
            yieldingResponseGeneration = nil
            executionPermit.revoke()
            executionPermit = ExecutionPermit()
            invalidatePendingReviewForLifecycle(reason: "voice_steering_redirect")
            focusDriftedDuringVoiceHold = false
            if !voiceHolds.isEmpty {
                if holdFocusBaseline == nil { holdFocusBaseline = captureFocusSnapshot() }
                executionPermit.hold()
            } else {
                holdFocusBaseline = nil
            }
            syncPhysicalYieldDispatchState()
        } else if isPhysicalYieldHandoff {
            turnDefaultTargetApp = currentFrontmostIdentity()
            yieldingResponseGeneration = nil
            executionPermit.revoke()
            executionPermit = ExecutionPermit()
            focusDriftedDuringVoiceHold = false
            if !voiceHolds.isEmpty {
                if holdFocusBaseline == nil { holdFocusBaseline = captureFocusSnapshot() }
                executionPermit.hold()
            } else {
                holdFocusBaseline = nil
            }
            // Never attach an ownerless `.physicalYield` blocker to the new permit: any newly arriving
            // fence will be scope-checked per command or owned by a dedicated recovery continuation.
            syncPhysicalYieldDispatchState()
        } else {
            focusDriftedDuringVoiceHold = false
        }

        // A fresh launch can still need its first verification after yielding. Reused query
        // focus is valid only for this batch, and a stop/recheck always starts clean — EXCEPT
        // when this SAME turn opened Spotlight via `hotkey spotlight` and that exact Spotlight
        // window is still visibly open over the same underlying app (so Round 2 `press cmd+a` +
        // `text ...` retries inside our own Spotlight window instead of hitting `sensitive_overlay_active`).
        replyState.reset(continuing: true, preserveSpotlightVerification: pendingLaunch)
        preActionSleepBaselineLock.withLock { $0 = PreActionSleepBaseline() }
        if keepSpotlightTarget {
            expectedKeyboardTarget = .spotlight(intent: .spotlightHotkey)
        } else if stillOpen {
            expectedKeyboardTarget = .spotlight(intent: .spotlightHotkey)
            // Mark that the next Round-2+ `text` must capture a fresh pre-retype Gate-3 hot-reuse
            // baseline immediately before typing (never prematurely at Round-1 end, so delayed
            // Round-1 results arriving between rounds cannot falsely satisfy Round-2 Gate 3).
            spotlightOpenedByCurrentTurn?.requiresHotReuseRefreshOnNextText = true
        } else if let target = replyState.activeKeyboardTransaction?.expectedTarget {
            expectedKeyboardTarget = target
        } else {
            expectedKeyboardTarget = nil
            establishExpectedKeyboardTarget(intent: .turnContext)
        }
        softReviewClosedGeneration = nil
        let callCtx = telemetry.beginLLMRound()
        activeTurnRound = callCtx.round
        activeTurnCallID = callCtx.callID

        let continuationTrigger: String = {
            if steering { return "voice_steering" }
            if hasEarlyFinalContinuation { return "early_turn_final_continuation" }
            if isPhysicalYieldHandoff { return "physical_yield_nack" }
            if recheck != nil { return "recheck" }
            if stopErrorSelfHeal { return "self_heal" }
            return "continuation"
        }()
        var wsFields: [String: Any] = [
            "trigger": continuationTrigger,
            "chars": header.count,
            "screenshot_count": attachments.count,
        ]
        if steering {
            wsFields["utterance_ids"] = steeringItems.map(\.id)
        } else if let earlyCont = earlyFinalContinuation, !earlyCont.utteranceIDs.isEmpty {
            wsFields["utterance_ids"] = earlyCont.utteranceIDs
        }
        if screenshotDeduped {
            wsFields["screenshot_deduped"] = true
        } else if let shot = continuationScreenshotName, !shot.isEmpty {
            wsFields["screenshot"] = shot
        }
        if let pw = continuationPictureW, let ph = continuationPictureH {
            wsFields["picture_w"] = pw
            wsFields["picture_h"] = ph
        }
        if let ew = continuationEncodedW, let eh = continuationEncodedH {
            wsFields["encoded_w"] = ew
            wsFields["encoded_h"] = eh
        }
        telemetry.logWSEvent(
            direction: "out",
            eventType: "continuation.input",
            fields: wsFields,
            round: callCtx.round,
            callID: callCtx.callID
        )

        activeResponseGeneration = continuationGen
        turnPromptSentAt = CFAbsoluteTimeGetCurrent()
        responseInFlight = true
        state.blossomStatus.beginResponseTurn()
        state.phase = .thinking
        state.statusText = "继续执行…"

        do {
            try await realtime.sendUserText(
                header,
                attachedImages: attachments,
                triggerResponse: true,
                responseGeneration: continuationGen
            )
        } catch {
            guard !Task.isCancelled, epoch == turnEpoch else { return }
            failActiveTurn(error.localizedDescription, preserveYoungerActiveSpeech: true)
        }
    }

    /// Shared presentation + telemetry + completion callback helper for non-completed terminal outcomes.
    private func emitNonCompletedOutcomePresentation(
        metadata: ResponseTerminalMetadata,
        turnOverride: Int? = nil,
        generation: UInt64
    ) -> (notice: String, errorDetail: String) {
        let notice = Self.localizedNonCompletedNotice(for: metadata.outcome)
        let errorDetail = Self.nonCompletedErrorDetail(for: metadata.outcome)
        latestAssistantReply = notice
        publishProseNarrationWithBackdropContrast(notice, isStreaming: false)
        state.phase = state.isVoiceActive ? (state.isMuted ? .muted : .listening) : .idle
        state.statusText = metadata.outcome.isFilteredOrRefused ? "已安全暂停" : "响应未完整结束"
        telemetry.finishTurn(
            status: metadata.outcome.telemetryStatus,
            interrupted: false,
            error: errorDetail,
            generation: generation,
            turnOverride: turnOverride
        )
        if activeTurnAwaitingCompletion {
            activeTurnAwaitingCompletion = false
            onTurnCompleted?(notice, errorDetail)
        }
        return (notice, errorDetail)
    }

    /// Finalizes a pre-promotion speculative response that terminated with a hard safety/zero-usage
    /// stop before adoption — reusing `emitNonCompletedOutcomePresentation` and never auto-retrying.
    private func finalizeUnadoptedSpeculativeNonCompleted(
        resolved: PendingSpeculativeTurn,
        finalPrompt: String,
        resolvedUID: String?,
        metadata: ResponseTerminalMetadata
    ) {
        lastResponseTerminalMetadata = metadata
        invalidatePrewarmedFrames()
        var refusedUIDs = Set(resolved.fragments.entries.compactMap(\.telemetryUtteranceID).filter { !$0.isEmpty })
        if let resolvedUID, !resolvedUID.isEmpty {
            refusedUIDs.insert(resolvedUID)
        }
        removeDeferredPreemptedVoiceFragments(matchingUtteranceIDs: refusedUIDs)
        let isYoungerVoiceActive = (activeVoiceTelemetryUtteranceID != nil && activeVoiceTelemetryUtteranceID != resolvedUID)
        if !isYoungerVoiceActive {
            cancelSpeechStoppedWatchdog()
            awaitingVoiceUtteranceFinal = false
            voiceUtteranceActive = false
            state.transcriptFeedback.clear()
        }
        state.blossomStatus.clearTaskTitle()
        let adoptedTurn = telemetry.newTurn(
            source: "voice",
            prompt: finalPrompt,
            frontmostApp: currentFrontmostIdentity().name,
            generation: epochCoordinator.currentEpoch,
            utteranceIDs: resolvedUID.map { [$0] } ?? []
        )
        let callCtx = telemetry.beginLLMRound(turnOverride: adoptedTurn)
        telemetry.logResponseTerminal(
            metadata,
            round: callCtx.round,
            callID: callCtx.callID,
            turnOverride: adoptedTurn,
            executedCommands: 0
        )
        _ = emitNonCompletedOutcomePresentation(
            metadata: metadata,
            turnOverride: adoptedTurn,
            generation: epochCoordinator.currentEpoch
        )
    }

    /// Unified generation-scoped finalization for non-completed terminal outcomes (`.filtered`,
    /// `.refused`, zero-command `.incompleteUnknown`, zero-command `.outputLimit`).
    ///
    /// - Preserves younger active voice utterances (`voiceUtteranceActive`, `awaitingVoiceUtteranceFinal`,
    ///   `activeUtteranceID`, `speechChainTracker`, `transcriptBuffer`, `voiceUtteranceLedger`).
    /// - Records `hardRefusalOutcome` on matching `activeEarlyPlannerTurn` so arriving Final never
    ///   re-dispatches a refused request via `branch1_misfire_final_fallback`.
    /// - Never auto-retries/replays prompts and never writes refusal prose into notes/memory.
    private func finalizeNonCompletedGeneration(
        epoch: UInt64,
        metadata: ResponseTerminalMetadata,
        responseGeneration: UInt64? = nil,
        logResponseTerminal: Bool = true
    ) async {
        if !metadata.isHardSafetyOrZeroUsageStop {
            await realtime.rollbackUncommittedZeroActionGeneration(expectedGeneration: responseGeneration)
        }
        guard !Task.isCancelled, epoch == turnEpoch else { return }

        if logResponseTerminal {
            telemetry.logResponseTerminal(
                metadata,
                round: activeTurnRound > 0 ? activeTurnRound : nil,
                callID: activeTurnCallID,
                executedCommands: replyState.effectiveCompletedCommandCount
            )
        }

        _ = handleInterruptedExternalActionsIfNeeded()

        if var early = activeEarlyPlannerTurn, early.turnEpoch == epoch {
            let executedExternal = effectLedger.hasConfirmedExternalExecution
            early.isRunning = false
            early.completedAtMonotonic = monotonicNowProvider()
            early.lastStageExecutedExternalActions = executedExternal
            if metadata.isHardSafetyOrZeroUsageStop {
                early.hardRefusalOutcome = metadata.outcome
            }
            activeEarlyPlannerTurn = early
            speechChainTracker.markEarlyPlannerStageSettled(
                chainID: early.speechChainID,
                settledPrefix: early.dispatchedPartialText,
                executedExternalActions: executedExternal
            )
        }

        let hasYoungerActiveVoice = voiceUtteranceActive
            || awaitingVoiceUtteranceFinal
            || !voiceHolds.isEmpty
            || !pendingBargeInUtteranceUIDs.isEmpty
            || !activeTurnFollowUpSpeechUIDs.isEmpty
        let pendingCoalescedSteer = takePendingSteerCoalesceWithoutCancelling()
        clearActiveTurnFollowUpSpeech()
        preActionSleepBaselineLock.withLock { $0 = PreActionSleepBaseline() }
        resetSteering(discardSpeech: false)
        releaseVoiceHolds(discard: false)
        executionPermit = ExecutionPermit()
        softReviewClosedGeneration = nil
        lastReviewExecutionBlock = nil
        partialCancelledReviewUtterances.removeAll()
        invalidatePendingReviewForLifecycle(reason: "turn_\(metadata.outcome.telemetryStatus)")
        hasActiveTurn = false
        responseInFlight = false
        activePromotedSpeculativeID = nil
        activeTurnRound = 0
        activeTurnCallID = nil
        activeTurnRawVoiceUtteranceID = nil
        telemetry.clearActiveLLMRound()
        activeResponseGeneration = realtime.reserveResponseGeneration()

        let scopedUnactedUIDs = activeTurnScopedUnactedUtteranceIDs
        activeTurnScopedUnactedUtteranceIDs = nil
        if let early = activeEarlyPlannerTurn, early.turnEpoch == epoch {
            var earlyUIDs = scopedUnactedUIDs ?? Set<String>()
            for uid in early.utteranceIDs where !uid.isEmpty { earlyUIDs.insert(uid) }
            for entry in early.committedDeferredEntries { earlyUIDs.insert(entry.utteranceID) }
            removeDeferredPreemptedVoiceFragments(matchingUtteranceIDs: earlyUIDs)
        } else if let scopedUnactedUIDs {
            removeDeferredPreemptedVoiceFragments(matchingUtteranceIDs: scopedUnactedUIDs)
        } else if !hasYoungerActiveVoice {
            unactedVoiceBuffer.clear()
            hasDeferredPreemptedVoiceFragments = false
        }

        activeTurnRawVoicePrompt = nil
        activeTurnStartedAt = nil
        activeTurnAppliedAnyVFSPatch = false
        checkedTransitions.removeAll()
        stopErrorSelfHealUsedInTurn = false
        replyState.awaitingSpotlightVerification = false
        replyState.preHotkeySpotlightSnapshot = nil
        replyState.activeKeyboardTransaction = nil
        replyState.spotlightHotReuseState = nil
        spotlightOpenedByCurrentTurn = nil
        revokedSpotlightRecoveryCandidate = nil
        expectedKeyboardTarget = nil
        replyState.activeStreamingInkText = nil
        replyState.dismissedStreamingText1 = false
        replyState.streamedPartialProse = nil
        replyState.deferredRefusalProse = nil
        replyState.heldRefusalProseLine = nil
        replyState.flushedDeferredRefusalProse = false
        cancelAllStreamingInkTexts()
        finishVisualActions(interrupted: true)
        resetTurnLatencyMilestones()
        _ = commandExecutor.releaseAllHeldInputs()
        state.isStreamingAnswer = false
        if !hasYoungerActiveVoice {
            state.transcriptFeedback.clear()
        }
        state.blossomStatus.clearTaskTitle()
        let wasPhysicalTakeover = physicalMonitor.isInterrupted()
        dismissAgentCursor(physicalTakeover: wasPhysicalTakeover)
        physicalMonitor.reset()

        // Never write refused/filtered/incomplete prose into session notes or trigger successful memory consolidation.
        if !activeTurnExecutedMemoryCommands.isEmpty {
            recordActiveTurnTrajectoryIfNonEmpty(interrupted: true)
        } else {
            activeTurnUserPrompt = ""
            activeTurnFrontmostApps.removeAll()
            activeTurnExecutedMemoryCommands.removeAll()
            activeTurnAppliedLongTermMemoryPatch = false
        }

        _ = emitNonCompletedOutcomePresentation(
            metadata: metadata,
            generation: epochCoordinator.currentEpoch
        )

        if let handoff = pendingCoalescedSteer,
           !state.isMuted,
           !hasActiveTurn,
           !isPromotingSpeculative {
            telemetry.logEvent("voice.steer_coalesce_handoff", fields: [
                "utterance_id": handoff.utteranceID ?? "",
                "source": "turn_\(metadata.outcome.telemetryStatus)",
            ])
            submitPrompt(handoff.text, source: "voice", speechOnset: nil, utteranceID: handoff.utteranceID)
        }
    }

    private func completeActiveTurn(epoch: UInt64, statusOverride: String? = nil) async {
        if hasActiveTurn && eligibleAdditiveContinuation(epoch: epoch) == nil {
            await realtime.compactAfterCompletedTurn()
            guard !Task.isCancelled, epoch == turnEpoch else { return }
        }
        if let verify = earlyHandoffVerifyTask, activeEarlyPlannerTurn?.turnEpoch == epoch {
            await verify.value
            guard !Task.isCancelled, epoch == turnEpoch else { return }
        }
        // A stop/prose-only response completes the prefix, not the full request. Continue
        // within the same epoch so we keep the effect ledger and fire completion only once.
        if hasActiveTurn, statusOverride == nil, let queued = eligibleAdditiveContinuation(epoch: epoch) {
            var handoffFields: [String: Any] = [
                "branch": "branch2_post_completion_continue",
                "utterance_id": queued.utteranceID ?? "",
            ]
            if !queued.utteranceIDs.isEmpty {
                handoffFields["utterance_ids"] = queued.utteranceIDs
            }
            telemetry.logEvent("voice.early_turn_final_handoff", fields: handoffFields)
            await sendContinuationTurn(epoch: epoch, recheck: nil)
            return
        }
        // No Final yet: settle this early stage (unlocking Red Line 1 for conditional Case A/B
        // re-evaluation while the user keeps speaking, or ready for Branch 1 when Final arrives).
        var settledEarlyStage: (chainID: String, evalSeq: UInt64, executedExternal: Bool, settledPrefix: String)? = nil
        if var early = activeEarlyPlannerTurn, early.turnEpoch == epoch {
            let executedExternal = effectLedger.hasConfirmedExternalExecution
            early.isRunning = false
            early.completedAtMonotonic = monotonicNowProvider()
            early.lastStageExecutedExternalActions = executedExternal
            if executedExternal {
                early.cumulativeExecutedPrefix = early.dispatchedPartialText
                early.completedActionStageCount += 1
            }
            activeEarlyPlannerTurn = early
            speechChainTracker.markEarlyPlannerStageSettled(
                chainID: early.speechChainID,
                settledPrefix: early.dispatchedPartialText,
                executedExternalActions: executedExternal
            )
            settledEarlyStage = (
                chainID: early.speechChainID,
                evalSeq: early.evaluationSequence,
                executedExternal: executedExternal,
                settledPrefix: early.dispatchedPartialText
            )
        }
        // Preserve any admitted user Final currently waiting inside the bounded steering coalescer:
        // natural turn completion must hand it off as the next turn rather than silently dropping it.
        let pendingCoalescedSteer = takePendingSteerCoalesceWithoutCancelling()
        clearActiveTurnFollowUpSpeech()
        preActionSleepBaselineLock.withLock { $0 = PreActionSleepBaseline() }
        resetSteering(discardSpeech: false)
        releaseVoiceHolds(discard: false)
        executionPermit = ExecutionPermit()
        softReviewClosedGeneration = nil
        lastReviewExecutionBlock = nil
        partialCancelledReviewUtterances.removeAll()
        invalidatePendingReviewForLifecycle(reason: "turn_completed")
        hasActiveTurn = false
        responseInFlight = false
        activePromotedSpeculativeID = nil
        activeTurnRound = 0
        activeTurnCallID = nil
        activeTurnRawVoiceUtteranceID = nil
        telemetry.clearActiveLLMRound()
        activeResponseGeneration = realtime.reserveResponseGeneration()
        let scopedUnactedUIDs = activeTurnScopedUnactedUtteranceIDs
        activeTurnScopedUnactedUtteranceIDs = nil
        if let early = activeEarlyPlannerTurn, early.turnEpoch == epoch {
            var earlyUIDs = scopedUnactedUIDs ?? Set<String>()
            for uid in early.utteranceIDs where !uid.isEmpty { earlyUIDs.insert(uid) }
            for entry in early.committedDeferredEntries { earlyUIDs.insert(entry.utteranceID) }
            removeDeferredPreemptedVoiceFragments(matchingUtteranceIDs: earlyUIDs)
        } else if let scopedUnactedUIDs {
            removeDeferredPreemptedVoiceFragments(matchingUtteranceIDs: scopedUnactedUIDs)
        } else {
            unactedVoiceBuffer.clear()
            hasDeferredPreemptedVoiceFragments = false
        }
        activeTurnRawVoicePrompt = nil
        activeTurnStartedAt = nil
        activeTurnAppliedAnyVFSPatch = false
        checkedTransitions.removeAll()
        stopErrorSelfHealUsedInTurn = false
        replyState.awaitingSpotlightVerification = false
        replyState.preHotkeySpotlightSnapshot = nil
        replyState.activeKeyboardTransaction = nil
        replyState.spotlightHotReuseState = nil
        spotlightOpenedByCurrentTurn = nil
        revokedSpotlightRecoveryCandidate = nil
        expectedKeyboardTarget = nil
        replyState.activeStreamingInkText = nil
        replyState.dismissedStreamingText1 = false
        replyState.streamedPartialProse = nil
        cancelAllStreamingInkTexts()
        finishVisualActions(interrupted: false)
        resetTurnLatencyMilestones()
        state.isStreamingAnswer = false
        state.transcriptFeedback.clear()
        state.blossomStatus.clearTaskTitle()
        let wasPhysicalTakeover = physicalMonitor.isInterrupted()
        dismissAgentCursor(physicalTakeover: wasPhysicalTakeover)
        physicalMonitor.reset()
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

        recordActiveTurnTrajectoryIfNonEmpty(interrupted: false)
        scheduleMemoryConsolidationIfNeeded(isSessionEnding: false)

        telemetry.finishTurn(
            status: "completed",
            interrupted: false,
            generation: epochCoordinator.currentEpoch
        )

        if activeTurnAwaitingCompletion {
            activeTurnAwaitingCompletion = false
            onTurnCompleted?(reply, nil)
        }

        if let handoff = pendingCoalescedSteer,
           !state.isMuted,
           !hasActiveTurn,
           !isPromotingSpeculative {
            telemetry.logEvent("voice.steer_coalesce_handoff", fields: [
                "utterance_id": handoff.utteranceID ?? "",
                "source": "turn_completed",
            ])
            submitPrompt(handoff.text, source: "voice", speechOnset: nil, utteranceID: handoff.utteranceID)
        } else if let settled = settledEarlyStage {
            await cloudDecisionSidecar.onEarlyTurnSettled(
                settled.chainID,
                evaluationSequence: settled.evalSeq,
                executedActions: settled.executedExternal,
                settledFullPrefix: settled.settledPrefix
            )
            // If the user already spoke additional words while this early stage was running,
            // immediately re-evaluate the live partial (Case A misfire unlock or Case B delta relay).
            if !Task.isCancelled,
               !hasActiveTurn,
               !isPromotingSpeculative,
               voiceUtteranceActive,
               !awaitingVoiceUtteranceFinal,
               state.isVoiceActive,
               !state.isMuted,
               let activeChain = speechChainTracker.activeChain,
               activeChain.chainID == settled.chainID,
               !activeChain.braked,
               !activeChain.combinedChainText.isEmpty,
               activeChain.combinedChainText != settled.settledPrefix {
                evaluateUnifiedVoiceChainSidecar(
                    partialText: activeChain.livePartialText,
                    utteranceID: activeVoiceTelemetryUtteranceID,
                    at: monotonicNowProvider(),
                    allowEmptyLivePartialWithDeferredPrefix: activeChain.hasDeferredBoundary
                )
            }
        }
    }

    private func recordActiveTurnTrajectoryIfNonEmpty(interrupted: Bool) {
        let prompt = activeTurnUserPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty || !activeTurnExecutedMemoryCommands.isEmpty else { return }
        let record = MemoryTrajectoryRecord(
            userPrompt: prompt,
            frontmostApps: activeTurnFrontmostApps,
            executedCommands: activeTurnExecutedMemoryCommands,
            interrupted: interrupted,
            appliedLongTermMemoryPatch: activeTurnAppliedLongTermMemoryPatch
        )
        unconsolidatedTrajectories.append(record)
        if unconsolidatedTrajectories.count > 12 {
            unconsolidatedTrajectories.removeFirst(unconsolidatedTrajectories.count - 12)
        }
        activeTurnUserPrompt = ""
        activeTurnFrontmostApps.removeAll()
        activeTurnExecutedMemoryCommands.removeAll()
        activeTurnAppliedLongTermMemoryPatch = false
        activeTurnAppliedAnyVFSPatch = false
    }

    private static func isRetryableConsolidationSkipReason(_ skipReason: String?) -> Bool {
        guard let skipReason else { return false }
        if skipReason == "cooldown" || skipReason == "rate_limit_cooldown" || skipReason == "in_flight" || skipReason == "error" || skipReason == "http_429" {
            return true
        }
        return skipReason.hasPrefix("http_5")
    }

    @discardableResult
    internal func scheduleMemoryConsolidationIfNeeded(isSessionEnding: Bool) -> Task<Void, Never>? {
        guard memoryConsolidator.isEnabled else { return nil }
        guard !unconsolidatedTrajectories.isEmpty else { return nil }
        guard let reason = MemoryConsolidationTrigger.evaluate(
            records: unconsolidatedTrajectories,
            isSessionEnding: isSessionEnding
        ) else {
            return nil
        }
        if memoryConsolidationTask != nil {
            return memoryConsolidationTask
        }
        let batch = unconsolidatedTrajectories
        unconsolidatedTrajectories.removeAll()
        memoryConsolidationTaskID &+= 1
        let taskID = memoryConsolidationTaskID
        let consolidator = memoryConsolidator
        let task = Task(priority: .utility) { [weak self] in
            let result = await consolidator.consolidate(records: batch, reason: reason)
            await MainActor.run { [weak self] in
                guard let self, self.memoryConsolidationTaskID == taskID, !Task.isCancelled else { return }
                self.memoryConsolidationTask = nil

                if result.skipped && Self.isRetryableConsolidationSkipReason(result.skipReason) {
                    let isCooldownOrInFlight = (result.skipReason == "cooldown" || result.skipReason == "rate_limit_cooldown" || result.skipReason == "in_flight")
                    if isCooldownOrInFlight || self.consolidationRetryCount < Self.maxConsolidationRetries {
                        if !isCooldownOrInFlight {
                            self.consolidationRetryCount += 1
                        }
                        self.unconsolidatedTrajectories.insert(contentsOf: batch, at: 0)
                        if self.unconsolidatedTrajectories.count > 12 {
                            self.unconsolidatedTrajectories = Array(self.unconsolidatedTrajectories.suffix(12))
                        }
                    } else {
                        self.consolidationRetryCount = 0
                    }
                    return
                }

                self.consolidationRetryCount = 0
                if result.didMutate {
                    self.queueMemoryUpdateNotices(result.noticeLines)
                    Task { @MainActor [weak self] in
                        await self?.refreshMemoryStateFromStore()
                    }
                }
                if !self.unconsolidatedTrajectories.isEmpty,
                   !(result.skipped && result.skipReason == "disabled") {
                    self.scheduleMemoryConsolidationIfNeeded(isSessionEnding: false)
                }
            }
        }
        memoryConsolidationTask = task
        return task
    }

    private func failActiveTurn(
        _ message: String,
        preserveYoungerActiveSpeech: Bool = false
    ) {
        let wasActive = hasActiveTurn
        let keepYoungerSpeech = preserveYoungerActiveSpeech
            && wasActive
            && (voiceUtteranceActive
                || awaitingVoiceUtteranceFinal
                || !voiceHolds.isEmpty
                || !pendingBargeInUtteranceUIDs.isEmpty
                || !activeTurnFollowUpSpeechUIDs.isEmpty)
        let pendingCoalescedSteer = keepYoungerSpeech ? takePendingSteerCoalesceWithoutCancelling() : nil

        clearActiveTurnFollowUpSpeech()
        preActionSleepBaselineLock.withLock { $0 = PreActionSleepBaseline() }
        if keepYoungerSpeech {
            resetSteering(discardSpeech: false)
            releaseVoiceHolds(discard: false)
            executionPermit = ExecutionPermit()
        } else {
            resetSteering(discardSpeech: true)
            cancelSpeechStoppedWatchdog()
        }
        if !wasActive {
            discardPendingSpeculative(reason: "cancelled")
        }
        cancelSpeculativePromotionInFlight()
        if wasActive {
            recordActiveTurnTrajectoryIfNonEmpty(interrupted: true)
        }
        let failedGeneration = epochCoordinator.currentEpoch
        let failedEpoch = turnEpoch
        bumpTurnEpoch()
        activeTurnTask?.cancel()
        activeTurnTask = nil
        commandRunnerTask?.cancel()
        commandRunnerTask = nil
        finalizeResponseTask?.cancel()
        finalizeResponseTask = nil
        pendingCommands.removeAll()
        replyState.activeStreamingInkText = nil
        replyState.dismissedStreamingText1 = false
        replyState.streamedPartialProse = nil
        replyState.deferredRefusalProse = nil
        replyState.heldRefusalProseLine = nil
        replyState.flushedDeferredRefusalProse = false
        cancelAllStreamingInkTexts()
        finishVisualActions(interrupted: true)
        resetTurnLatencyMilestones()
        if !wasActive && pendingAnonymousCancelledFinalCount > 0 && !voiceUtteranceActive && !awaitingVoiceUtteranceFinal {
            pendingAnonymousCancelledFinalCount -= 1
        }
        if !keepYoungerSpeech {
            clearPendingVoiceTranscriptionHUD(cancelAwaitingFinal: false)
            awaitingVoiceUtteranceFinal = false
            voiceUtteranceActive = false
            activeUtteranceID = nil
            cancelSteerCoalesceTimerAndBuffer()
            cancelCloudDecisionEvaluation()
            if let cid = speechChainTracker.activeChain?.chainID {
                let sidecar = cloudDecisionSidecar
                Task { await sidecar.endChain(cid) }
            }
            speechChainTracker.reset()
            resetEarlyPlanner()
            clearDeferredPreemptedVoiceState(clearBuffer: true)
        } else {
            let scopedUnactedUIDs = activeTurnScopedUnactedUtteranceIDs
            if let early = activeEarlyPlannerTurn, early.turnEpoch == failedEpoch {
                var earlyUIDs = scopedUnactedUIDs ?? Set<String>()
                for uid in early.utteranceIDs where !uid.isEmpty { earlyUIDs.insert(uid) }
                for entry in early.committedDeferredEntries { earlyUIDs.insert(entry.utteranceID) }
                removeDeferredPreemptedVoiceFragments(matchingUtteranceIDs: earlyUIDs)
                resetEarlyPlanner()
            } else if let scopedUnactedUIDs {
                removeDeferredPreemptedVoiceFragments(matchingUtteranceIDs: scopedUnactedUIDs)
            }
        }
        activePromotedSpeculativeID = nil
        activeTurnRound = 0
        activeTurnCallID = nil
        activeTurnRawVoiceUtteranceID = nil
        telemetry.clearActiveLLMRound()
        activeResponseGeneration = realtime.reserveResponseGeneration()
        hasActiveTurn = false
        responseInFlight = false
        activeTurnRawVoicePrompt = nil
        activeTurnStartedAt = nil
        activeTurnScopedUnactedUtteranceIDs = nil
        activeTurnAppliedAnyVFSPatch = false
        checkedTransitions.removeAll()
        stopErrorSelfHealUsedInTurn = false
        replyState.awaitingSpotlightVerification = false
        replyState.preHotkeySpotlightSnapshot = nil
        replyState.activeKeyboardTransaction = nil
        replyState.spotlightHotReuseState = nil
        spotlightOpenedByCurrentTurn = nil
        revokedSpotlightRecoveryCandidate = nil
        expectedKeyboardTarget = nil
        state.isStreamingAnswer = false
        state.blossomStatus.clearTaskTitle()
        _ = commandExecutor.releaseAllHeldInputs()
        softReviewClosedGeneration = nil
        lastReviewExecutionBlock = nil
        partialCancelledReviewUtterances.removeAll()
        invalidatePendingReviewForLifecycle(reason: "turn_failed")
        dismissAgentCursor(physicalTakeover: physicalMonitor.isInterrupted())
        physicalMonitor.reset()
        state.lastError = message
        state.phase = state.isVoiceActive ? (state.isMuted ? .muted : .listening) : .idle
        state.statusText = "出现错误"

        telemetry.logError(message, context: "turn")
        telemetry.finishTurn(status: "error", interrupted: false, error: message, generation: failedGeneration)

        if activeTurnAwaitingCompletion {
            activeTurnAwaitingCompletion = false
            onTurnCompleted?(latestAssistantReply, message)
        }

        if let handoff = pendingCoalescedSteer,
           !state.isMuted,
           !hasActiveTurn,
           !isPromotingSpeculative {
            telemetry.logEvent("voice.steer_coalesce_handoff", fields: [
                "utterance_id": handoff.utteranceID ?? "",
                "source": "turn_failed",
            ])
            submitPrompt(handoff.text, source: "voice", speechOnset: nil, utteranceID: handoff.utteranceID)
        }
    }

    // MARK: - Tier 2 Dynamic Frame Header Builder

    private func buildTier2TurnHeader(
        confirmedCommands: [String],
        uncertainCommands: [String] = [],
        errorDiagnostics: [String],
        isContinuation: Bool = false,
        inputSource: String? = nil,
        interruptedActionsSummary: String? = nil,
        userInputInterruptionNotice: String? = nil,
        targetAppOverride: AppIdentity? = nil,
        frameOverride: CapturedFrame? = nil,
        consumePendingNotices: Bool = true,
        lastPointerHint: String? = nil,
        earlyPartialNoticeOverride: String? = nil,
        continuationUserRequest: String? = nil,
        isVoiceSteeringUpdate: Bool = false,
        effectLedgerSummary: String? = nil,
        priorGoalContext: String? = nil,
        activeGoalContext: String? = nil,
        latestUserRequest: String? = nil,
        transitionRecheckNotice: String? = nil,
        stopErrorSelfHealNotice: String? = nil,
        screenUnchangedAfterSleep: Bool = false
    ) -> String {
        let now = Date()
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let timeFormatter = DateFormatter()
        timeFormatter.locale = Locale(identifier: "en_US_POSIX")
        timeFormatter.dateFormat = "HH:mm:ss"

        let inputState = commandExecutor.state
        // On initial user turn (`confirmedCommands.isEmpty`), prefer `targetAppOverride` / `turnDefaultTargetApp`
        // so voice turns preserve the speech-onset app even if the user switched focus while speaking.
        let front = targetAppOverride ?? (confirmedCommands.isEmpty ? turnDefaultTargetApp : nil) ?? currentFrontmostIdentity()
        let focusedSummary: String? = {
            if isContinuation { return liveFocusedSummary(front: front) }
            if let snap = appSession.latestInspection()?.snapshot,
               let summary = AccessibilityTreePresentation.focusedSummary(from: snap) {
                return summary
            }
            return "\(front.name) (\(front.bundleID))"
        }()

        let geometry = frameOverride?.geometry ?? lastCapturedGeometry
        let evaluatedReview = appSession.evaluatePendingReview(nowMonotonic: monotonicNowProvider())
        let reviewSummary: String? = evaluatedReview.map { rev in
            let reviewPt: CGPoint = geometry?.toImage(
                screenX: Double(rev.screenPoint.x),
                screenY: Double(rev.screenPoint.y)
            ) ?? rev.screenPoint
            let rx = Int(reviewPt.x.rounded())
            let ry = Int(reviewPt.y.rounded())
            switch rev.phase {
            case .awaitingUser:
                return String(
                    format: "confirm pending (%@) at (%d,%d), %.0fms",
                    rev.mode.rawValue,
                    rx,
                    ry,
                    rev.durationMs
                )
            case .expired:
                return String(
                    format: "confirm expired (NOT executed; await fresh user instruction or confirm cancel) at (%d,%d)",
                    rx,
                    ry
                )
            case .elapsed:
                return String(
                    format: "confirm elapsed at (%d,%d)",
                    rx,
                    ry
                )
            }
        }
        let actionReviewStatus: String? = {
            if let block = lastReviewExecutionBlock, block.turnEpoch == turnEpoch {
                if consumePendingNotices {
                    lastReviewExecutionBlock = nil
                    lastReportedReviewOutcomeID = block.reviewID
                }
                return "Approval: approved / Execution: blocked / Reason: \(block.reason)"
            }
            if let rev = evaluatedReview, rev.turnEpoch == 0 || rev.turnEpoch == turnEpoch {
                let summaryNote = rev.actionSummary.isEmpty ? "" : " action=\"\(rev.actionSummary)\""
                switch rev.phase {
                case .awaitingUser:
                    return "status=pending mode=\(rev.mode.rawValue)\(summaryNote) (NOT executed)"
                case .expired:
                    return "status=expired mode=\(rev.mode.rawValue)\(summaryNote) (NOT executed; do NOT auto-retry; await fresh user instruction or confirm cancel)"
                case .elapsed:
                    return "status=elapsed mode=\(rev.mode.rawValue)\(summaryNote) (review window finished; inspect fresh screenshot before acting)"
                }
            }
            guard let outcome = appSession.latestReviewOutcome,
                  outcome.turnEpoch == turnEpoch,
                  outcome.reviewID != lastReportedReviewOutcomeID else {
                return nil
            }
            if consumePendingNotices {
                lastReportedReviewOutcomeID = outcome.reviewID
            }
            switch outcome.resolution {
            case .approved(let source):
                if source == "soft_pacing_elapsed" {
                    return "status=elapsed mode=\(outcome.mode.rawValue) (review window finished; inspect fresh screenshot before acting)"
                }
                return "status=approved mode=\(outcome.mode.rawValue) source=\(source)"
            case .cancelled(let source):
                let statusLabel = (source == "command") ? "cancelled_by_command" : "cancelled_by_user"
                return "status=\(statusLabel) mode=\(outcome.mode.rawValue) source=\(source) (NOT executed; do NOT auto-retry)"
            case .expired:
                return "status=expired mode=\(outcome.mode.rawValue) (NOT executed; do NOT auto-retry; await fresh user instruction or confirm cancel)"
            case .invalidated(let reason):
                return "status=invalidated mode=\(outcome.mode.rawValue) reason=\(reason) (NOT executed; target or turn changed)"
            }
        }()

        let pictureW = (frameOverride == nil ? lastMultiDisplayLayout?.compositeWidth : nil) ?? geometry?.imageWidth
        let pictureH = (frameOverride == nil ? lastMultiDisplayLayout?.compositeHeight : nil) ?? geometry?.imageHeight
        let pointsPerPixel: Double? = geometry.map { $0.screenWidth / Double(max(1, $0.imageWidth)) }
        let composerPictureRect: CGRect? = geometry.flatMap { geom in
            state.composerScreenRectCG.flatMap { geom.projectToImageRect($0) }
        }
        let multiDisplaySummary: String? = {
            guard frameOverride == nil, let layout = lastMultiDisplayLayout, layout.isMultiDisplay else { return nil }
            let summary = layout.thumbnailBoundsSummaryLine()
            return summary.isEmpty ? nil : summary
        }()
        let displayChangeNotice = consumePendingNotices
            ? consumeDisplayChangeNotice()
            : peekDisplayChangeNotice().notice
        let memoryUpdateNotices = consumePendingNotices
            ? consumeMemoryUpdateNotices()
            : peekMemoryUpdateNotices().notices
        let earlyPartialNotice: String? = {
            if let override = earlyPartialNoticeOverride {
                return override
            }
            if consumePendingNotices {
                let notice = pendingEarlyPartialHeaderNotice
                pendingEarlyPartialHeaderNotice = nil
                return notice
            }
            return pendingEarlyPartialHeaderNotice
        }()
        let voiceAdmissionHeader: String? = (inputSource == "voice")
            ? renderVoiceAdmissionHeader(consume: consumePendingNotices)
            : nil
        let userClearedNotice = consumePendingNotices
            ? consumeUserClearedAnnotationsNotice()
            : peekUserClearedAnnotationsNotice()
        let activeCanvases = canvasWindows.listCanvases(forDisplay: currentEffectiveDisplayID())
        let activeCanvasesSummary: String? = activeCanvases.isEmpty
            ? nil
            : activeCanvases.map(DesktopCanvasWindows.formattedSummary(for:)).joined(separator: "; ")

        let interruptedDrawingSummary = pendingVisualSummary
        if let summary = interruptedDrawingSummary, consumePendingNotices {
            deliverVisualSummary(summary)
        }

        let turnState = SkydiveSystemPrompt.TurnState(
            dateString: dateFormatter.string(from: now),
            timeString: timeFormatter.string(from: now),
            monotonicSeconds: ProcessInfo.processInfo.systemUptime,
            frameTimestampSeconds: frameOverride?.capturedAtMonotonic ?? lastFrameMonotonicSeconds,
            roundTripSeconds: lastRoundTripSeconds,
            heldModifiers: inputState.heldModifierNames,
            heldKeys: inputState.heldRegularKeyNames,
            heldMouseButtons: inputState.heldMouseButtonNames,
            confirmedCommands: confirmedCommands,
            uncertainCommands: uncertainCommands,
            lastPointerHint: lastPointerHint,
            focusedContextSummary: focusedSummary,
            activeTaskSummary: appSession.taskSummaryLine(),
            displayChangeNotice: displayChangeNotice,
            pendingReviewSummary: reviewSummary,
            actionReviewStatus: actionReviewStatus,
            dismissedAnnotationNotice: replyState.dismissedAnnotationInTurn,
            userClearedDesktopAnnotationsNotice: userClearedNotice,
            pictureWidth: pictureW,
            pictureHeight: pictureH,
            displayPointsPerPixel: pointsPerPixel,
            cursorSpeedPreset: state.cursorSpeedPreset,
            composerPictureRect: composerPictureRect,
            multiDisplaySummary: multiDisplaySummary,
            inputSource: inputSource,
            interruptedActionsSummary: interruptedActionsSummary,
            userInputInterruptionNotice: userInputInterruptionNotice,
            memoryUpdateNotices: memoryUpdateNotices,
            earlyPartialNotice: earlyPartialNotice,
            voiceAdmissionHeader: voiceAdmissionHeader,
            activeCanvasesSummary: activeCanvasesSummary,
            interruptedDrawingSummary: interruptedDrawingSummary,
            errorDiagnostics: errorDiagnostics,
            continuationUserRequest: continuationUserRequest,
            isVoiceSteeringUpdate: isVoiceSteeringUpdate,
            effectLedgerSummary: effectLedgerSummary,
            priorGoalContext: priorGoalContext,
            activeGoalContext: activeGoalContext,
            latestUserRequest: latestUserRequest,
            transitionRecheckNotice: transitionRecheckNotice,
            stopErrorSelfHealNotice: stopErrorSelfHealNotice,
            screenUnchangedAfterSleep: screenUnchangedAfterSleep
        )

        return SkydiveSystemPrompt.buildTurnHeader(turnState)
    }

    private func encodeCommandSummaryJSON(_ cmd: SkydiveAppEvent.Command) -> String {
        guard let data = try? JSONEncoder().encode(cmd),
              let str = String(data: data, encoding: .utf8) else {
            return "{\"kind\":\"\(cmd.kind.rawValue)\"}"
        }
        return str
    }
}
