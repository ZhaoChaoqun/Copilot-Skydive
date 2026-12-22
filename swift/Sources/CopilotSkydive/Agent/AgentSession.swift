import AppKit
import CoreGraphics
import Foundation
import ImageIO

private struct PendingToolCall: Sendable {
    let callID: String
    let name: String
    let argumentsJSON: String
    let rawWireLine: String?

    init(
        callID: String,
        name: String,
        argumentsJSON: String,
        rawWireLine: String? = nil
    ) {
        self.callID = callID
        self.name = name
        self.argumentsJSON = argumentsJSON
        self.rawWireLine = rawWireLine
    }
}

private struct WireCommandResult: Sendable {
    let rawLine: String
    let toolName: String
    let ok: Bool
    let summaryJSON: String
}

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

/// End-to-end single-process Agent session orchestrator bridging capture-only `AudioCaptureEngine`,
/// `ResponsesVoiceDirectTransport`, `ScreenCaptureManager`, `FrameMotionDetector`,
/// `CoordinateResolver`, `DesktopActions`, `ActionGate`, `VFSMemoryStore`,
/// `TaskStore`, `TelemetryLogger`, and the native Liquid Glass UI (`AppState`).
@MainActor
public final class AgentSession {
    public nonisolated static let fastPostActionSettleNs: UInt64 = 100_000_000
    public nonisolated static let windowTransitionSettleNs: UInt64 = 280_000_000

    public let state: AppState
    public private(set) var telemetry: TelemetryLogger
    public let screenHistory: ScreenHistoryArchive
    public let vfsMemory: VFSMemoryStore
    public let actionGate: ActionGate
    private let cachedSchemaPromptChars: Int

    /// Optional evaluation/observability hooks fired on tool completion and end of a text turn.
    public var onToolExecuted: ((ToolExecutionRecord) -> Void)?
    public var onTurnCompleted: ((_ reply: String, _ error: String?) -> Void)?

    private let config: EnvConfig
    private let auth: AuthProvider
    private let realtime: RealtimeTransport
    public let audio: AudioCaptureEngine
    public struct WireBatchScreenshot: Sendable, Equatable {
        public let stepIndex: Int
        public let rawLine: String
        public let toolName: String
        public let jpegData: Data
        public let caption: String?
        public let pruneMarker: String?
        public let screenChanged: Bool

        public init(
            stepIndex: Int,
            rawLine: String,
            toolName: String,
            jpegData: Data,
            caption: String? = nil,
            pruneMarker: String? = nil,
            screenChanged: Bool
        ) {
            self.stepIndex = stepIndex
            self.rawLine = rawLine
            self.toolName = toolName
            self.jpegData = jpegData
            self.caption = caption
            self.pruneMarker = pruneMarker
            self.screenChanged = screenChanged
        }
    }

    public nonisolated static let maxWireBatchScreenshots: Int = 5

    /// Selects chronological screenshots from a Wire batch for multi-image continuation:
    /// retains every step where `screenChanged == true` (plus observation tools `zoom`/`see_screen`)
    /// and ALWAYS includes the final captured screenshot, capped at `maxCount` with uniform sampling.
    public nonisolated static func selectBatchScreenshots(
        _ captured: [WireBatchScreenshot],
        maxCount: Int = maxWireBatchScreenshots
    ) -> [ScreenImageAttachment] {
        guard !captured.isEmpty else { return [] }
        let lastIndex = captured.count - 1
        var selected: [WireBatchScreenshot] = []
        selected.reserveCapacity(captured.count)
        for (idx, item) in captured.enumerated() where !item.jpegData.isEmpty {
            if item.screenChanged || item.toolName == "zoom" || item.toolName == "see_screen" || idx == lastIndex {
                selected.append(item)
            }
        }
        guard !selected.isEmpty else { return [] }

        let cap = max(1, maxCount)
        if selected.count > cap {
            if cap == 1 {
                selected = [selected[selected.count - 1]]
            } else {
                var sampled: [WireBatchScreenshot] = []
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

    /// Downscales intermediate batch screenshots to keep multi-image payloads fast and compact,
    /// leaving small or non-image (synthetic test) byte buffers untouched.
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

    private let env: DesktopEnvironment

    private var activeTurnTask: Task<Void, Never>?
    private var activeTurnTaskID: UInt64 = 0
    private var speechOnsetTask: Task<CapturedFrame?, Never>?
    private var speculativePrewarmTask: Task<CapturedFrame?, Never>?
    private var speculativeAppSwitchTask: Task<CapturedFrame?, Never>?
    private var speculativeAppSwitchTarget: AppIdentity?
    private var speculativeAppSwitchDoneInUtterance: Bool = false
    private var pendingResponsesVoiceOnset: SpeechOnsetSnapshot?
    private var pendingResponsesVoiceOnsetTask: Task<CapturedFrame?, Never>?
    private var pendingResponsesVoiceEndpointTimestamp: CFAbsoluteTime?
    private var pendingResponsesVoiceEndpointLatencyMs: Double?
    private var speechOnsetStartedAt: CFAbsoluteTime?
    private var toolRunnerTask: Task<Void, Never>?
    private var pendingToolQueue: [PendingToolCall] = []
    private var turnEpoch: UInt64 = 0
    private var responseInFlight = false
    private var activeTurnAwaitingCompletion = false
    private var turnToolExecutionIndex = 0

    public private(set) var speechOnsetSnapshot: SpeechOnsetSnapshot?
    public private(set) var turnDefaultTargetApp: AppIdentity?
    private var prewarmedFrame: CapturedFrame?
    private var latestFrame: CapturedFrame?
    public private(set) var lastCapturedGeometry: DisplayGeometry?
    public private(set) var lastFullScreenGeometry: DisplayGeometry?
    /// Last pointer screen coordinate set by `move` so subsequent decoupled `click`, `hold`, and relative `move`
    /// operate at the exact moved target even when the OS cursor isn't warped (e.g. headless tests).
    public private(set) var lastPointerScreenPoint: CGPoint? = nil

    private func setLatestFrame(_ frame: CapturedFrame?, isROI: Bool = false) {
        latestFrame = frame
        lastCapturedGeometry = frame?.geometry
        if frame == nil {
            lastFullScreenGeometry = nil
        } else if !isROI {
            lastFullScreenGeometry = frame?.geometry
        }
    }
    private var stepCount = 0
    private let maxToolSteps: Int
    public nonisolated static let defaultMaxToolSteps = 40
    public nonisolated static let batchFocusSettleNs: UInt64 = 25_000_000 // 25ms focus settle when batching click -> type/hotkey
    public nonisolated static let waitPollIntervalSeconds: Double = 0.10
    public nonisolated static let waitEarlyExitSettleSeconds: Double = 0.05
    public nonisolated static let waitCapAfterWindowSwitchSeconds: Double = 0.25
    private var streamingBuffer = ""
    private var transcriptBuffer = ""
    private var lastVoiceSpeechMs: Double?
    private var hasActiveTurn = false
    private var isVoiceLiveActive = false
    private var sessionStartLogged = false
    private var latestAssistantReply = ""

    // Skydive-Wire v1 streaming command state & latency telemetry
    /// Complete set of tools implemented by `executeToolCall`.
    /// Must stay 100% aligned with `SkydiveWire.supportedToolNames`.
    public nonisolated static let supportedToolNames: Set<String> = [
        "see_screen", "recall_screen", "zoom",
        "click", "move", "text", "press_keys", "scroll",
        "hold", "release",
        "read_clipboard", "write_clipboard",
        "open_app", "open_url", "list_windows", "focus_window", "wait",
        "show_card", "clear_cards", "style_answer", "label", "clear_labels",
        "highlight", "clear_highlights", "clear_annotations", "clear",
        "draw_shape", "eraser", "platter", "move_shapes", "scale_shapes",
        "copy_shapes", "paste_shapes", "undo_shape", "clear_shapes",
        "canvas", "canvas_list",
        "read_memory", "patch_memory"
    ]
    /// Pure desktop overlay tools that never mutate underlying macOS apps and may finish
    /// in the same turn with `say` + `done` without a follow-up screenshot round-trip.
    public nonisolated static let wireOverlayOnlyTools: Set<String> = [
        "draw_shape", "eraser", "platter", "move_shapes", "scale_shapes",
        "copy_shapes", "paste_shapes", "undo_shape",
        "clear", "clear_shapes", "clear_labels", "clear_annotations",
        "clear_highlights", "clear_cards",
        "highlight", "label", "style_answer", "show_card", "canvas"
    ]

    /// Unconditional post-action observation tools (every non-overlay desktop/read tool).
    public nonisolated static let wireObservationTools: Set<String> =
        supportedToolNames.subtracting(wireOverlayOnlyTools)

    public nonisolated static func isReturnKey(_ keys: String?) -> Bool {
        guard let raw = keys?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return raw == "return" || raw == "enter"
    }

    public nonisolated static func isReturnKeyCommand(toolName: String, argumentsJSON: String) -> Bool {
        guard toolName == "press_keys",
              let data = argumentsJSON.data(using: .utf8),
              let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return isReturnKey(args["keys"] as? String)
    }

    /// Unified physical anti-premature-stop rule:
    /// Only pure desktop overlay tools (`wireOverlayOnlyTools`) — or a same-turn `[click] + text + press return`
    /// explicit submit batch — may finish in 1 turn with `say` + `done`. Standalone `text` (e.g. search box)
    /// and all other desktop/read actions MUST suppress premature `say`/`done` and return a fresh screenshot.
    public nonisolated static func wireToolRequiresPostActionObservation(
        toolName: String,
        argumentsJSON: String
    ) -> Bool {
        _ = argumentsJSON
        return !wireOverlayOnlyTools.contains(toolName)
    }

    public nonisolated static func wireToolRequiresPostActionObservation(
        toolName: String,
        args: [String: Any]
    ) -> Bool {
        _ = args
        return !wireOverlayOnlyTools.contains(toolName)
    }
    public static let wireInteractiveUIActionTools: Set<String> = [
        "open_app", "open_url", "focus_window",
        "click", "text", "press_keys", "scroll", "move", "hold", "release"
    ]
    public static let wireCoordinateTargetTools: Set<String> = [
        "click", "move", "hold", "scroll"
    ]
    public static func isCoordinateTargetingWireCommand(toolName: String, argumentsJSON: String) -> Bool {
        guard wireCoordinateTargetTools.contains(toolName) else { return false }
        if toolName == "scroll" || toolName == "move" || toolName == "click" {
            return true
        }
        guard let data = argumentsJSON.data(using: .utf8),
              let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        if args["x"] != nil || args["y"] != nil {
            return true
        }
        if toolName == "hold",
           let rawTarget = args["target"] as? String,
           case .mouseButton = DesktopActions.parseHoldTarget(rawTarget) {
            return true
        }
        return false
    }
    private struct WireTurnState {
        var parser = SkydiveWireStreamParser()
        var doneReceived = false
        var didEmitSay = false
        var emittedAnswerInResponse = false
        var streamingSayLineBuffer = ""
        var activePolylineStreamID: String? = nil
        var activePolylineShapeUUID: UUID? = nil
        var pendingStreamingPolylineUUIDs: [UUID] = []
        var doneSummary: String? = nil
        var observed = false
        var observedTools: [String] = []
        var sawTextInBatch = false
        var hasNonSubmitObservationInBatch = false
        var endedWithTextReturnSubmit = false
        var appSwitched = false
        var batchFailed = false
        var batchTruncated = false
        var executedResults: [WireCommandResult] = []
        var batchScreenshots: [WireBatchScreenshot] = []
        var recalledAttachments: [ScreenImageAttachment] = []
        var skipFallbackScreenshot = false
        var didConsumeDelta = false
        var lastDedupKey: String? = nil
        var lastExecutedToolName: String? = nil
        var lastExecutedSucceeded: Bool = false
        var lastExecutedScreenChanged: Bool = false

        mutating func reset() {
            parser.reset()
            doneReceived = false
            didEmitSay = false
            emittedAnswerInResponse = false
            streamingSayLineBuffer = ""
            activePolylineStreamID = nil
            activePolylineShapeUUID = nil
            pendingStreamingPolylineUUIDs.removeAll()
            doneSummary = nil
            observed = false
            observedTools.removeAll()
            sawTextInBatch = false
            hasNonSubmitObservationInBatch = false
            endedWithTextReturnSubmit = false
            appSwitched = false
            batchFailed = false
            batchTruncated = false
            executedResults.removeAll()
            batchScreenshots.removeAll()
            recalledAttachments.removeAll()
            skipFallbackScreenshot = false
            didConsumeDelta = false
            lastDedupKey = nil
            lastExecutedToolName = nil
            lastExecutedSucceeded = false
            lastExecutedScreenChanged = false
        }

        /// Silently drops consecutive identical idempotent navigation commands within a single Wire batch.
        /// Never deduplicates `click` so consecutive `click` lines fire native double/triple-clicks!
        mutating func shouldDropConsecutiveDuplicate(toolName: String, argumentsJSON: String) -> Bool {
            let dedupKey: String?
            switch toolName {
            case "open_app", "focus_window", "open_url":
                dedupKey = "\(toolName):\(argumentsJSON)"
            default:
                dedupKey = nil
            }
            if let dedupKey, dedupKey == lastDedupKey {
                return true
            }
            lastDedupKey = dedupKey
            return false
        }
    }

    private var wireState = WireTurnState()
    private var wireCommandSeq: Int = 0
    private var wireFinalSummaryRequested = false
    public private(set) var wireIgnoredDoneAfterObservationCount: Int = 0
    public private(set) var wireIgnoredPrematureDoneCount: Int = 0
    private var turnPromptSentAt: CFAbsoluteTime? = nil
    private var turnFirstTokenRecorded = false
    private var turnFirstCommandDispatchRecorded = false
    public private(set) var lastOutboundAnnotatedJPEG: Data? = nil

    public var pendingToolCount: Int { pendingToolQueue.count }
    public var isToolRunnerActive: Bool { toolRunnerTask != nil }

    /// Constructs the native `ResponsesVoiceDirectTransport` (`azure-streaming-asr` + `gpt-4.1` `/openai/v1/responses` + Skydive-Wire).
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
        screenHistory: ScreenHistoryArchive? = nil,
        environment: DesktopEnvironment = .live,
        maxToolSteps: Int = AgentSession.defaultMaxToolSteps
    ) {
        self.state = state
        self.config = config
        self.maxToolSteps = max(1, maxToolSteps)
        self.cachedSchemaPromptChars = ToolSchemas.systemPrompt().count
        let auth = AuthProvider(config: config)
        self.auth = auth
        self.realtime = realtime ?? Self.makeDefaultTransport(config: config, auth: auth, telemetry: telemetry)
        self.telemetry = telemetry
        self.actionGate = actionGate
        self.screenHistory = screenHistory ?? ScreenHistoryArchive()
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
        self.state.backendLabel = "Responses Direct (\(config.responsesModel))"

        // Wire audio level -> Metal shader orb amplitude at 60fps
        self.audio.onAudioLevel = { [weak state] rms, peak in
            Task { @MainActor in
                state?.audioRMS = rms
                state?.audioPeak = peak
            }
        }
        // Sync configured voice hotkey label into observable UI state
        self.state.voiceHotkeyLabel = config.voiceHotkeyDisplayLabel
        if self.state.phase == .idle {
            self.state.statusText = "就绪 · \(config.voiceHotkeyDisplayLabel) 唤醒"
        }

        // Wire 24kHz mono PCM16 capture chunks directly to the active transport (zero playback/queue middleman)
        self.audio.onPCMChunk = { [weak self] data in
            guard let self else { return }
            Task {
                await self.realtime.appendAudioPCM16(data)
            }
        }
        // Wire audio capture diagnostics -> blackbox TelemetryLogger / events.jsonl (zero hot-path spam)
        self.audio.onAudioDiagnostic = { [weak self] event, fields in
            Task { @MainActor [weak self] in
                self?.telemetry.logEvent(event, fields: fields)
            }
        }
    }

    // MARK: - Lifecycle

    public func toggleListening() {
        if isVoiceLiveActive {
            stopVoiceSession()
        } else {
            startVoiceSession()
        }
    }

    private func setVoiceLiveActive(_ active: Bool) {
        isVoiceLiveActive = active
        if state.isVoiceActive != active {
            state.isVoiceActive = active
        }
    }

    public func toggleMute() {
        state.isMuted.toggle()
        audio.setMuted(state.isMuted)
        if state.isMuted {
            state.phase = .muted
            state.statusText = "麦克风已静音"
        } else if isVoiceLiveActive {
            state.phase = .listening
            state.statusText = "正在聆听…"
        }
    }

    public func startVoiceSession() {
        GlassChimes.shared.play(.start)
        // Always leave text composing mode and expand the pill so the user immediately sees
        // live listening feedback & waveform reactivity instead of a covered TextField.
        if state.isTextComposing {
            state.isTextComposing = false
            state.onReleaseFocus?()
        }
        state.isExpanded = true
        state.phase = .listening
        state.isMuted = false
        state.statusText = "正在连接语音引擎…"
        state.lastError = nil
        setVoiceLiveActive(true)

        if env.audioStart == nil {
            ScreenCaptureManager.shared.warmUp()
        }
        logSessionStartIfNeeded()

        Task {
            let micOK: Bool
            if let hook = self.env.micPermission {
                micOK = await hook()
            } else {
                micOK = await Permissions.requestMicrophoneIfNeeded()
            }
            if !micOK {
                state.phase = .idle
                state.lastError = "麦克风权限未开启"
                state.statusText = "需要麦克风权限"
                setVoiceLiveActive(false)
                return
            }

            await wireRealtimeEvents()
            do {
                if !(await realtime.connected()) {
                    try await realtime.connect()
                }
                if let hook = self.env.audioStart {
                    try hook()
                } else {
                    try audio.start()
                }
                if isVoiceLiveActive {
                    state.phase = state.isMuted ? .muted : .listening
                    state.statusText = state.isMuted ? "已静音" : "正在聆听…"
                }
            } catch {
                audio.stop()
                state.phase = .idle
                state.lastError = error.localizedDescription
                state.statusText = "连接失败"
                setVoiceLiveActive(false)
                telemetry.logError(error.localizedDescription, context: "startVoiceSession")
            }
        }
    }

    public func stopVoiceSession() {
        GlassChimes.shared.play(.stop)
        setVoiceLiveActive(false)
        audio.stop()
        releaseHeldInputsSafelySync()
        cancelExecutionTasks()
        if hasActiveTurn {
            telemetry.finishTurn(status: "completed")
            hasActiveTurn = false
        }
        state.audioRMS = 0
        state.audioPeak = 0
        state.agentCursorVisible = false
        state.agentActionLabel = nil
        state.phase = .idle
        state.statusText = "就绪 · \(config.voiceHotkeyDisplayLabel) 唤醒"
        Task {
            await realtime.cancelResponse()
        }
    }

    public func prewarmAuth() async {
        await auth.prewarm()
    }

    public func interrupt() {
        GlassChimes.shared.play(.stop)
        actionGate.resetEmergencyStop()
        releaseHeldInputsSafelySync()
        cancelExecutionTasks()
        state.agentCursorVisible = false
        state.agentActionLabel = nil
        state.phase = isVoiceLiveActive ? (state.isMuted ? .muted : .listening) : .idle
        state.statusText = isVoiceLiveActive ? "已打断 · 继续聆听" : "已中断"
        telemetry.logEvent("turn.interrupt")
        if hasActiveTurn {
            telemetry.finishTurn(status: "interrupted", interrupted: true)
            hasActiveTurn = false
        }
        Task {
            await realtime.cancelResponse()
        }
    }

    public func submitTextPrompt(_ rawText: String) {
        let prompt = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }

        GlassChimes.shared.play(.submit)
        logSessionStartIfNeeded()
        state.onReleaseFocus?()
        state.composerText = ""

        dispatchUserTurn(
            prompt: prompt,
            source: "text",
            waitForExternalFocus: true
        )
    }

    /// Unified user turn pipeline shared by text submission and voice final transcription.
    private func dispatchUserTurn(
        prompt: String,
        source: String,
        waitForExternalFocus: Bool = false,
        capturedOnset: SpeechOnsetSnapshot? = nil,
        pendingOnsetTask: Task<CapturedFrame?, Never>? = nil,
        pendingSpeculative: Task<CapturedFrame?, Never>? = nil,
        speculativeSwitchedApp: AppIdentity? = nil,
        pendingSpeculativeSwitchTask: Task<CapturedFrame?, Never>? = nil,
        speechMs: Double? = nil
    ) {
        let wasMidExecution = responseInFlight || toolRunnerTask != nil || !pendingToolQueue.isEmpty || !wireState.executedResults.isEmpty
        let executedSnapshot = wasMidExecution ? wireState.executedResults : []
        let skippedCommands = wasMidExecution ? pendingToolQueue.compactMap { $0.rawWireLine ?? $0.name } : []
        if wasMidExecution {
            pendingOnsetTask?.cancel()
            pendingSpeculative?.cancel()
            pendingSpeculativeSwitchTask?.cancel()
        }

        actionGate.resetEmergencyStop()
        cancelExecutionTasks(preserveSpeechOnset: source == "voice")
        let epoch = turnEpoch
        activeTurnAwaitingCompletion = true
        turnToolExecutionIndex = 0
        stepCount = 0
        wireFinalSummaryRequested = false
        streamingBuffer = ""
        latestAssistantReply = ""
        state.lastUserPrompt = prompt
        state.lastError = nil
        state.phase = .thinking
        state.statusText = "思考中…"

        activeTurnTaskID &+= 1
        let taskID = activeTurnTaskID
        activeTurnTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeTurnTaskID == taskID {
                    self.activeTurnTask = nil
                }
            }

            if waitForExternalFocus {
                await self.waitForExternalAppFocus()
                guard !Task.isCancelled, self.turnEpoch == epoch else { return }
            }

            let awaitedSwitchFrame: CapturedFrame? = wasMidExecution ? nil : await pendingSpeculativeSwitchTask?.value
            let awaitedOnsetFrame: CapturedFrame? = wasMidExecution ? nil : await pendingOnsetTask?.value
            let awaitedSpeculativeFrame: CapturedFrame? = wasMidExecution ? nil : await pendingSpeculative?.value
            guard !Task.isCancelled, self.turnEpoch == epoch else { return }

            await self.wireRealtimeEvents()
            do {
                if wasMidExecution {
                    await self.realtime.cancelResponse()
                    guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                }
                if !(await self.realtime.connected()) {
                    try await self.realtime.connect()
                }
                guard !Task.isCancelled, self.turnEpoch == epoch else { return }

                let frame: CapturedFrame?
                if wasMidExecution || source == "text" {
                    frame = await self.captureScreen(fresh: wasMidExecution)
                } else if let switchedFrame = awaitedSwitchFrame {
                    frame = switchedFrame
                } else {
                    let now = CFAbsoluteTimeGetCurrent()
                    let candidates: [CapturedFrame?] = [
                        self.prewarmedFrame,
                        awaitedSpeculativeFrame,
                        capturedOnset?.prewarmedFrame,
                        awaitedOnsetFrame,
                        self.latestFrame
                    ]
                    if let cached = candidates.compactMap({ $0 }).first(where: { (now - $0.capturedAt) < 3.0 }) {
                        frame = cached
                    } else {
                        frame = await self.captureScreen(fresh: false)
                    }
                }
                guard !Task.isCancelled, self.turnEpoch == epoch else { return }

                let targetApp: AppIdentity
                if source == "voice", !wasMidExecution, let switched = speculativeSwitchedApp {
                    targetApp = switched
                } else if source == "voice", !wasMidExecution, let onset = capturedOnset, onset.onsetAppPID > 0 {
                    targetApp = onset.appIdentity
                } else {
                    targetApp = self.currentFrontmostApp()
                }

                self.setLatestFrame(frame)
                self.prewarmedFrame = nil
                self.turnDefaultTargetApp = targetApp

                self.telemetry.newTurn(source: source, prompt: prompt, frontmostApp: targetApp.name)
                self.hasActiveTurn = true
                self.telemetry.logUserInput(source: source, text: prompt, isFinal: true, speechMs: speechMs)
                if let jpeg = frame?.jpegData {
                    _ = self.telemetry.saveScreenshot(jpeg, step: 0, action: "input")
                }

                let memoryContext = await self.vfsMemory.renderPromptSnapshot(maxCharsPerFile: 1200)
                guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                let overlayContext = self.buildVisibleOverlayContext()
                let baseEnriched = Self.formatEnrichedUserMessage(
                    prompt: prompt,
                    app: targetApp,
                    memoryContext: memoryContext,
                    overlayContext: overlayContext
                )
                let enriched = wasMidExecution
                    ? "\(Self.formatMidExecutionPrefix(executed: executedSnapshot, skippedCommands: skippedCommands))\n\(baseEnriched)"
                    : baseEnriched

                self.responseInFlight = true
                self.beginProtocolTurnTiming()
                if let jpeg = frame?.jpegData, !jpeg.isEmpty {
                    let actionTag = source == "voice" ? "voice_input" : "user_input"
                    let entry = self.archiveOutboundFrame(
                        jpegData: jpeg,
                        app: targetApp.name,
                        pid: targetApp.pid,
                        action: actionTag,
                        hint: prompt
                    )
                    let attachment = ScreenImageAttachment(jpegData: jpeg, pruneMarker: entry?.pruneMarker)
                    try await self.realtime.sendUserText(enriched, attachedImages: [attachment], triggerResponse: true)
                } else {
                    try await self.realtime.sendUserText(enriched, attachedImages: [], triggerResponse: true)
                }
            } catch {
                guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                self.responseInFlight = false
                self.state.phase = (source == "voice" && self.isVoiceLiveActive) ? (self.state.isMuted ? .muted : .listening) : .idle
                self.state.lastError = error.localizedDescription
                self.state.statusText = "请求失败"
                self.state.streamingAnswer = "连接云端实时引擎失败：\(error.localizedDescription)"
                self.telemetry.logError(error.localizedDescription, context: "dispatchUserTurn.\(source)")
                if self.hasActiveTurn {
                    self.telemetry.finishTurn(status: "error", error: error.localizedDescription)
                    self.hasActiveTurn = false
                }
                self.finishTurnIfAwaiting(reply: self.streamingBuffer, error: error.localizedDescription)
            }
        }
    }

    public func setTelemetry(_ logger: TelemetryLogger) {
        telemetry = logger
        sessionStartLogged = false
    }

    /// Resets session transport, cached frames, and transient UI between automated evaluation cases.
    public func resetForNextEvalCase() async {
        cancelExecutionTasks()
        setLatestFrame(nil)
        prewarmedFrame = nil
        lastOutboundAnnotatedJPEG = nil
        pendingResponsesVoiceOnset = nil
        pendingResponsesVoiceOnsetTask?.cancel()
        pendingResponsesVoiceOnsetTask = nil
        pendingResponsesVoiceEndpointTimestamp = nil
        stepCount = 0
        wireFinalSummaryRequested = false
        turnToolExecutionIndex = 0
        streamingBuffer = ""
        transcriptBuffer = ""
        if let responses = realtime as? ResponsesVoiceDirectTransport {
            await responses.resetConversation(rotateCacheKey: true)
        }
        await realtime.disconnect()
        state.resetCanvasAndTransientUI()
    }

    public func shutdown() {
        releaseHeldInputsSafelySync()
        cancelExecutionTasks()
        if hasActiveTurn {
            telemetry.finishTurn(status: "shutdown")
            hasActiveTurn = false
        }
        setVoiceLiveActive(false)
        audio.stop()
        ScreenCaptureManager.shared.stopStream()
        Task {
            await realtime.disconnect()
        }
    }

    /// Exposes event dispatch for deterministic offline unit testing with a mock `RealtimeTransport`.
    public func dispatchEventForTesting(_ event: RealtimeEvent) {
        handleRealtimeEvent(event)
    }

    /// Wires `RealtimeTransport` callbacks to this session for deterministic offline integration testing.
    public func wireRealtimeEventsForTesting() async {
        await wireRealtimeEvents()
    }

    private func currentFrontmostApp() -> AppIdentity {
        let front = resolveFrontmostApp()
        return AppIdentity(name: front.name, bundleID: front.bundleID, pid: front.pid)
    }

    /// Resolves the external frontmost app PID for `windowAtAttachment` binding on newly created
    /// shapes, labels, and platters, synchronizing `state.activeExternalAppPID` when unset.
    private func currentAttachmentAppPID() -> pid_t? {
        let front = currentFrontmostApp()
        guard front.pid > 0,
              !ExternalAppTracker.shared.isSelfApp(pid: front.pid, bundleID: front.bundleID, name: front.name) else {
            return state.activeExternalAppPID
        }
        if state.activeExternalAppPID == nil {
            state.activeExternalAppPID = front.pid
        }
        return front.pid
    }

    /// Formats the user prompt with frontmost app metadata, optional visible overlay hint, and optional local memory context.
    public nonisolated static func formatEnrichedUserMessage(
        prompt: String,
        app: AppIdentity,
        memoryContext: String = "",
        overlayContext: String = ""
    ) -> String {
        var headerLines: [String] = ["[Frontmost app: \(app.name)]"]
        if !overlayContext.isEmpty {
            headerLines.append(overlayContext)
        }
        if !memoryContext.isEmpty {
            headerLines.append(memoryContext)
            headerLines.append("User request: \(prompt)")
            return headerLines.joined(separator: "\n")
        }
        if headerLines.count == 1 {
            return "[Frontmost app: \(app.name)] \(prompt)"
        }
        headerLines.append("User request: \(prompt)")
        return headerLines.joined(separator: "\n")
    }

    /// Concise dynamic hint appended to the user turn (never the system prompt) describing any
    /// currently visible floating answer pill and canvas drawings excluded from screenshots.
    public func buildVisibleOverlayContext() -> String {
        var lines: [String] = []
        if state.showAnswerPlatter {
            let trimmed = state.streamingAnswer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let singleLine = trimmed
                    .replacingOccurrences(of: "\r\n", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                let snippet = singleLine.count > 80
                    ? String(singleLine.prefix(79)) + "…"
                    : singleLine
                let sizeLabel = "\(Int(state.answerFontSize.rounded()))pt"
                let colorLabel = state.answerTextColor ?? "default"
                let boldSuffix = state.answerBold ? ", bold=true" : ""
                lines.append("[Visible floating answer on screen: \"\(snippet)\" (size=\(sizeLabel), color=\(colorLabel)\(boldSuffix))]")
            }
        }
        if !state.drawnShapes.isEmpty {
            let n = state.drawnShapes.count
            var seenGroups = Set<String>()
            var orderedGroups: [String] = []
            for shape in state.drawnShapes {
                if let g = shape.group?.trimmingCharacters(in: .whitespacesAndNewlines), !g.isEmpty {
                    let key = g.lowercased()
                    if seenGroups.insert(key).inserted {
                        orderedGroups.append(g)
                    }
                }
            }
            if orderedGroups.isEmpty {
                lines.append("[Visible canvas drawings: \(n) \(n == 1 ? "shape" : "shapes")]")
            } else {
                lines.append("[Visible canvas drawings: \(n) \(n == 1 ? "shape" : "shapes") (groups: \(orderedGroups.joined(separator: ", ")))]")
            }
        }
        if !state.floatingLabels.isEmpty {
            let summary = state.floatingLabels.map { item -> String in
                let colorTag = item.color.map { ", color=\($0)" } ?? ""
                let styleTag = item.fontStyle.map { ", style=\($0.rawValue)" } ?? ""
                let canvasTag = item.canvasID.map { ", canvas=\($0)" } ?? ""
                return "\(item.id)=\"\(item.text)\"@(\(String(format: "%.2f", item.x)),\(String(format: "%.2f", item.y)))\(colorTag)\(styleTag)\(canvasTag)"
            }.joined(separator: "; ")
            lines.append("[Visible floating labels: \(summary)]")
        }
        if !state.glassPlatters.isEmpty {
            let ids = state.glassPlatters.map(\.id).joined(separator: ", ")
            lines.append("[Visible glass platters: \(ids)]")
        }
        if !state.floatingCanvases.isEmpty {
            let boards = state.floatingCanvases.map { "\($0.id) (\"\($0.title)\")" }.joined(separator: ", ")
            lines.append("[Open floating canvases: \(boards)]")
        }
        return lines.joined(separator: "\n")
    }

    /// Formats a concise, strictly factual interruption boundary note prepended when the user
    /// speaks or types while a prior turn/tool batch is still executing. Semantic intent
    /// interpretation (continue / redirect / stop) is delegated entirely to the cloud model.
    private nonisolated static func formatMidExecutionPrefix(
        executed: [WireCommandResult],
        skippedCommands: [String]
    ) -> String {
        var lines: [String] = [
            "[Mid-execution user input — continue from current screen state and follow the user's latest instruction (continue, redirect, or stop).]"
        ]
        if !executed.isEmpty {
            let items = executed.map { item -> String in
                let raw = item.rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = raw.isEmpty ? item.toolName : raw
                let status: String
                if item.ok {
                    status = "ok"
                } else if let data = item.summaryJSON.data(using: .utf8),
                          let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let err = dict["error"] as? String,
                          !err.isEmpty {
                    status = "err: \(String(err.prefix(80)))"
                } else {
                    status = "err"
                }
                return "\(label) (\(status))"
            }
            lines.append("[Executed before interruption: \(items.joined(separator: "; "))]")
        }
        if !skippedCommands.isEmpty {
            let items = skippedCommands
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !items.isEmpty {
                lines.append("[Skipped pending commands: \(items.joined(separator: "; "))]")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Produces the outbound post-action JPEG copy (annotated with a red crosshair when enabled)
    /// and optional `pointer_marker` hint without ever mutating `postFrame`.
    public nonisolated static func prepareOutboundPointerMarker(
        postFrame: CapturedFrame?,
        postJPEG: Data?,
        screenPoint: CGPoint,
        enabled: Bool
    ) -> (jpeg: Data?, markerHint: String?) {
        guard enabled, postJPEG != nil, let postFrame else {
            return (postJPEG, nil)
        }
        guard let annotated = PointerMarkerAnnotator.annotate(frame: postFrame, screenPoint: screenPoint) else {
            return (postJPEG, nil)
        }
        return (annotated, PointerMarkerAnnotator.markerHint(screenPoint: screenPoint))
    }

    private func finishTurnIfAwaiting(reply: String, error: String?) {
        guard activeTurnAwaitingCompletion else { return }
        activeTurnAwaitingCompletion = false
        onTurnCompleted?(reply, error)
    }

    private func logSessionStartIfNeeded() {
        guard !sessionStartLogged else { return }
        sessionStartLogged = true
        telemetry.logSessionStart(
            backend: config.backend,
            model: config.responsesModel,
            voiceHotkey: config.voiceHotkeyDisplayLabel
        )
    }

    private func beginProtocolTurnTiming(at timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
        turnPromptSentAt = timestamp
        turnFirstTokenRecorded = false
        turnFirstCommandDispatchRecorded = false
        resetWireResponseState()
    }

    private func resetWireResponseState() {
        wireState.reset()
        state.isStreamingAnswer = false
    }

    private func recordFirstTokenTimingIfNeeded(at timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
        guard !turnFirstTokenRecorded else { return }
        turnFirstTokenRecorded = true
        let anchor = turnPromptSentAt ?? timestamp
        let ms = max(0.0, (timestamp - anchor) * 1000.0)
        telemetry.logProtocolTiming(
            stage: "first_token",
            commandProtocol: "wire",
            latencyMs: ms,
            schemaPromptChars: cachedSchemaPromptChars
        )
    }

    private func recordFirstCommandDispatchTimingIfNeeded(
        toolName: String,
        at timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) {
        guard !turnFirstCommandDispatchRecorded else { return }
        turnFirstCommandDispatchRecorded = true
        let anchor = turnPromptSentAt ?? timestamp
        let ms = max(0.0, (timestamp - anchor) * 1000.0)
        telemetry.logProtocolTiming(
            stage: "first_command_dispatch",
            commandProtocol: "wire",
            latencyMs: ms,
            schemaPromptChars: cachedSchemaPromptChars,
            tool: toolName
        )
    }

    private func cancelExecutionTasks(
        preserveSpeechOnset: Bool = false
    ) {
        turnEpoch &+= 1
        activeTurnTask?.cancel()
        activeTurnTask = nil
        if !preserveSpeechOnset {
            speechOnsetTask?.cancel()
            speechOnsetTask = nil
            speculativePrewarmTask?.cancel()
            speculativePrewarmTask = nil
            speculativeAppSwitchTask?.cancel()
            speculativeAppSwitchTask = nil
            speculativeAppSwitchTarget = nil
            speculativeAppSwitchDoneInUtterance = false
            pendingResponsesVoiceOnset = nil
            pendingResponsesVoiceOnsetTask?.cancel()
            pendingResponsesVoiceOnsetTask = nil
            pendingResponsesVoiceEndpointTimestamp = nil
            pendingResponsesVoiceEndpointLatencyMs = nil
        }
        toolRunnerTask?.cancel()
        toolRunnerTask = nil
        pendingToolQueue.removeAll()
        responseInFlight = false
        activeTurnAwaitingCompletion = false
        wireFinalSummaryRequested = false
        resetWireResponseState()
    }

    private func waitForExternalAppFocus() async {
        // If our own app was temporarily activated for Composer TextField typing, wait up to ~90ms
        // for macOS WindowServer to finish reactivating the external target application.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() else {
            return
        }
        let stepNs: UInt64 = 15_000_000 // 15ms
        for _ in 0..<6 {
            try? await Task.sleep(nanoseconds: stepNs)
            if Task.isCancelled { return }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier != getpid() {
                try? await Task.sleep(nanoseconds: 20_000_000)
                return
            }
        }
    }

    private func enrichFrameContext(_ frame: CapturedFrame) -> CapturedFrame {
        guard frame.frameGeneration == 0 else { return frame }
        let front = currentFrontmostApp()
        return frame.withContext(
            frameGeneration: actionGate.currentGeneration,
            activeWindowID: frame.activeWindowID,
            activeAppPID: frame.activeAppPID ?? (front.pid > 0 ? front.pid : nil),
            windowFrame: frame.windowFrame
        )
    }

    private func captureScreen(
        fresh: Bool,
        maxWidth: Int? = nil,
        jpegQuality: CGFloat? = nil,
        roiScreenRect: CGRect? = nil
    ) async -> CapturedFrame? {
        let resolvedMaxW = maxWidth ?? ScreenCaptureManager.defaultMaxWidth
        let mode: CaptureQualityMode = resolvedMaxW >= ScreenCaptureManager.highDetailMaxWidth ? .highDetail : .standard
        let resolvedQuality = jpegQuality ?? mode.jpegQuality
        let raw: CapturedFrame?
        if let widthHook = env.captureFrameWithWidth {
            raw = await widthHook(fresh, resolvedMaxW)
        } else if let hook = env.captureFrame {
            raw = await hook(fresh)
        } else {
            raw = try? await ScreenCaptureManager.shared.captureFrame(
                fresh: fresh,
                maxWidth: resolvedMaxW,
                mode: mode,
                jpegQuality: resolvedQuality,
                roiScreenRect: roiScreenRect
            )
        }
        guard let base = raw else { return nil }
        let finalFrame: CapturedFrame
        if let roi = roiScreenRect, (env.captureFrameWithWidth != nil || env.captureFrame != nil) {
            finalFrame = (try? ScreenCaptureManager.cropFrame(
                base,
                roiScreenRect: roi,
                maxWidth: resolvedMaxW,
                jpegQuality: resolvedQuality
            )) ?? base
        } else {
            finalFrame = base
        }
        return enrichFrameContext(finalFrame)
    }

    private func resolveFrontmostApp() -> (name: String, bundleID: String, pid: pid_t) {
        if let hook = env.frontmostApp {
            return hook()
        }
        if let provider = env.frontmostAppProvider {
            let id = provider()
            return (id.name, id.bundleID, id.pid)
        }
        return DesktopActions.frontmostApp()
    }

    private func resolveActiveWindowFrame(pid: pid_t) -> CGRect? {
        if let hook = env.activeWindow {
            return hook(pid)
        }
        return DesktopActions.activeWindowFrame(pid: pid)
    }

    private func resolveWindowsList() -> [WindowEntry] {
        if let hook = env.listWindows {
            return hook()
        }
        return DesktopActions.listWindows()
    }

    private func isPointInDock(_ screenPoint: CGPoint) -> Bool {
        if let hook = env.dockCheck {
            return hook(screenPoint)
        }
        return ActionGate.isPointInLiveSystemDock(screenPoint)
    }

    // MARK: - Realtime event routing

    private func wireRealtimeEvents() async {
        await realtime.setEventHandler { [weak self] event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.handleRealtimeEvent(event)
                }
            }
        }
    }

    private func handleRealtimeEvent(_ event: RealtimeEvent) {
        switch event {
        case .connected(let backend):
            state.backendLabel = backend
            logSessionStartIfNeeded()
            telemetry.logWSEvent(direction: "recv", eventType: "connected", fields: ["detail": backend])
            if isVoiceLiveActive && !state.isMuted {
                state.phase = .listening
                state.statusText = "已连接 \(backend)"
            }

        case .disconnected(let reason):
            finishTurnIfAwaiting(reply: streamingBuffer, error: "disconnected: \(reason)")
            cancelExecutionTasks()
            if isVoiceLiveActive {
                state.statusText = "连接中断：\(reason)"
                state.phase = .idle
                setVoiceLiveActive(false)
                audio.stop()
            }
            telemetry.logWSEvent(direction: "recv", eventType: "disconnected", fields: ["detail": reason])
            telemetry.logEvent("realtime.disconnected", fields: ["reason": reason])
            if hasActiveTurn {
                telemetry.finishTurn(status: "disconnected")
                hasActiveTurn = false
            }

        case .speechStarted:
            // Lock onsetAppPID and prewarm a single display frame at speech onset to prevent focus drift.
            transcriptBuffer = ""
            streamingBuffer = ""
            lastVoiceSpeechMs = nil
            speculativeAppSwitchDoneInUtterance = false
            speculativeAppSwitchTarget = nil
            speculativeAppSwitchTask?.cancel()
            speculativeAppSwitchTask = nil
            speechOnsetStartedAt = CFAbsoluteTimeGetCurrent()
            telemetry.logWSEvent(direction: "recv", eventType: "input_audio_buffer.speech_started")
            state.phase = .listening
            state.statusText = "听到语音…"

            let onsetFront = currentFrontmostApp()
            let onsetTime = CFAbsoluteTimeGetCurrent()
            let initialSnapshot = SpeechOnsetSnapshot(
                onsetAppPID: onsetFront.pid,
                onsetAppName: onsetFront.name,
                onsetBundleID: onsetFront.bundleID,
                capturedAt: onsetTime,
                prewarmedFrame: nil
            )
            speechOnsetSnapshot = initialSnapshot
            speechOnsetTask?.cancel()
            speechOnsetTask = Task { [weak self] in
                guard let self else { return nil }
                let captured = await self.captureScreen(fresh: false)
                guard !Task.isCancelled else { return nil }
                if let captured {
                    self.prewarmedFrame = captured
                    self.setLatestFrame(captured)
                }
                if self.speechOnsetSnapshot?.capturedAt == onsetTime {
                    self.speechOnsetSnapshot = self.speechOnsetSnapshot?.withPrewarmedFrame(captured)
                }
                return captured
            }

        case .speechStopped:
            // On responses-direct, transcription (`AzureTranscriptionClient`) is decoupled from reasoning
            // (`ResponsesClient`): preserve onset snapshot + prewarmed frame and wait for the final
            // `.userTranscript(_, isFinal: true)` before calling Responses.
            telemetry.logWSEvent(direction: "recv", eventType: "input_audio_buffer.speech_stopped")
            let nowTs = CFAbsoluteTimeGetCurrent()
            lastVoiceSpeechMs = speechOnsetStartedAt.map { max(0.0, (nowTs - $0) * 1000.0) }
            speechOnsetStartedAt = nil
            pendingResponsesVoiceOnset = speechOnsetSnapshot
            pendingResponsesVoiceOnsetTask = speechOnsetTask
            pendingResponsesVoiceEndpointTimestamp = CFAbsoluteTimeGetCurrent()
            pendingResponsesVoiceEndpointLatencyMs = realtime.consumeLastEndpointLatencyMs()
            speechOnsetSnapshot = nil
            speechOnsetTask = nil
            state.phase = .thinking
            state.statusText = "转写中…"
            scheduleSpeculativePrewarmIfStale()

        case .userTranscript(let text, let isFinal):
            if isFinal {
                handleResponsesVoiceFinalTranscript(text)
            } else {
                transcriptBuffer = text
                state.liveTranscript = text
                if !maybeTriggerSpeculativeAppSwitch(partialTranscript: text) {
                    scheduleSpeculativePrewarmIfStale()
                }
            }

        case .responseCreated:
            responseInFlight = true
            if turnPromptSentAt == nil {
                turnPromptSentAt = CFAbsoluteTimeGetCurrent()
                turnFirstTokenRecorded = false
                turnFirstCommandDispatchRecorded = false
            }
            resetWireResponseState()
            telemetry.logWSEvent(direction: "recv", eventType: "response.created")

        case .assistantTextDelta(let delta):
            recordFirstTokenTimingIfNeeded()
            wireState.didConsumeDelta = true
            let commands = wireState.parser.feed(delta)
            if !commands.isEmpty {
                handleWireCommands(commands)
            }

        case .assistantTextDone(let full):
            // Never overwrite user-facing `streamingAnswer` with raw Skydive-Wire DSL lines.
            // Fallback only if a transport delivered `.assistantTextDone` without prior deltas.
            if !wireState.didConsumeDelta && !full.isEmpty {
                recordFirstTokenTimingIfNeeded()
                var fallbackCommands = wireState.parser.feed(full)
                fallbackCommands.append(contentsOf: wireState.parser.finish())
                if !fallbackCommands.isEmpty {
                    handleWireCommands(fallbackCommands)
                }
            }

        case .responseDone:
            responseInFlight = false
            telemetry.logWSEvent(direction: "recv", eventType: "response.done")

            let flushed = wireState.parser.finish()
            if !flushed.isEmpty {
                handleWireCommands(flushed)
            }
            state.isStreamingAnswer = false
            wireState.streamingSayLineBuffer = ""
            if toolRunnerTask != nil || !pendingToolQueue.isEmpty {
                return
            }
            if shouldSendWireContinuation() {
                dispatchWireContinuation(epoch: turnEpoch)
                return
            }
            handleWireTurnDidStopWithoutContinuation()

        case .error(let msg):
            responseInFlight = false
            wireFinalSummaryRequested = false
            resetWireResponseState()
            state.lastError = msg
            state.statusText = "错误"
            state.streamingAnswer = "引擎返回错误：\(msg)"
            state.showAnswerPlatter = true
            telemetry.logWSEvent(direction: "recv", eventType: "error", fields: ["detail": msg])
            telemetry.logError(msg, context: "realtime.event")
            if hasActiveTurn {
                telemetry.finishTurn(status: "error", error: msg)
                hasActiveTurn = false
            }
            if toolRunnerTask == nil && pendingToolQueue.isEmpty {
                finishTurnIfAwaiting(reply: streamingBuffer, error: msg)
            }
        }
    }

    private func currentHeldInputsDisplayNames() -> [String] {
        if let hook = env.heldInputsSnapshot {
            return hook()
        }
        return DesktopActions.HeldInputRegistry.shared.snapshot().map(\.displayName)
    }

    private func releaseHeldInputsSafelySync() {
        if env.releaseInput != nil {
            let hook = env.releaseInput
            Task { _ = await hook?("all") }
        } else if !DesktopActions.HeldInputRegistry.shared.snapshot().isEmpty {
            _ = DesktopActions.releaseAllHeldInputs()
        }
    }

    @discardableResult
    private func releaseHeldInputsIfAnyAsync() async -> Int {
        guard !currentHeldInputsDisplayNames().isEmpty else { return 0 }
        if let hook = env.releaseInput {
            return await hook("all").releasedCount
        }
        return await DesktopActions.releaseAllHeldInputsAsync()
    }

    private func suppressIntermediateSayAndDone(order: String) {
        if wireState.emittedAnswerInResponse || !streamingBuffer.isEmpty || !wireState.streamingSayLineBuffer.isEmpty {
            let cleared = streamingBuffer.isEmpty ? wireState.streamingSayLineBuffer : streamingBuffer
            streamingBuffer = ""
            wireState.streamingSayLineBuffer = ""
            state.isStreamingAnswer = false
            state.streamingAnswer = ""
            state.showAnswerPlatter = false
            wireState.didEmitSay = false
            wireState.doneSummary = nil
            wireState.emittedAnswerInResponse = false
            telemetry.logEvent("wire.say_ignored_after_observation", fields: [
                "observed_tools": wireState.observedTools.joined(separator: ","),
                "order": order,
                "ignored_say": String(cleared.prefix(200))
            ])
        }
        if wireState.doneReceived {
            wireState.doneReceived = false
            wireIgnoredDoneAfterObservationCount += 1
            telemetry.logEvent("wire.done_ignored_after_observation", fields: [
                "observed_tools": wireState.observedTools.joined(separator: ","),
                "order": order
            ])
        }
    }

    // MARK: - Skydive-Wire v1 streaming command dispatch & continuation

    private func handleWireCommands(_ commands: [SkydiveWireCommand]) {
        for command in commands {
            switch command {
            case .sayDelta(let chunk):
                guard !chunk.isEmpty, !wireState.observed else { continue }
                wireState.didEmitSay = true
                wireState.emittedAnswerInResponse = true
                let wasHidden = !state.showAnswerPlatter
                let isFirst = streamingBuffer.isEmpty && wireState.streamingSayLineBuffer.isEmpty
                wireState.streamingSayLineBuffer += chunk
                if state.phase == .thinking || state.phase == .listening {
                    state.phase = .responding
                }
                if isFirst {
                    state.answerCustomAnchor = nil
                    telemetry.logAssistantFirstToken(chunk)
                }
                state.isStreamingAnswer = true
                state.streamingAnswer = streamingBuffer.isEmpty
                    ? wireState.streamingSayLineBuffer
                    : "\(streamingBuffer)\n\(wireState.streamingSayLineBuffer)"
                state.showAnswerPlatter = true
                if wasHidden {
                    state.answerRevealToken &+= 1
                }

            case .polylinePointsDelta(let streamID, let kind, let points, let color, let lineWidth, let closed, let smooth, let fillOpacity, let group, let shapeID, let canvasID):
                let shapeUUID: UUID
                if wireState.activePolylineStreamID == streamID, let existing = wireState.activePolylineShapeUUID {
                    shapeUUID = existing
                } else {
                    let created = UUID()
                    wireState.activePolylineStreamID = streamID
                    wireState.activePolylineShapeUUID = created
                    wireState.pendingStreamingPolylineUUIDs.append(created)
                    shapeUUID = created
                }
                var partialArgs: [String: Any] = [
                    "shape": kind.rawValue,
                    "points": points,
                    "closed": closed,
                    "smooth": smooth
                ]
                if let color, !color.isEmpty { partialArgs["color"] = color }
                if let lineWidth { partialArgs["line_width"] = lineWidth }
                if let fillOpacity { partialArgs["fill_opacity"] = fillOpacity }
                if let group, !group.isEmpty { partialArgs["group"] = group }
                if let shapeID, !shapeID.isEmpty { partialArgs["id"] = shapeID }
                if let canvasID, !canvasID.isEmpty { partialArgs["canvas"] = canvasID }
                if case .success(let partialShape) = ShapeGeometryResolver.resolve(
                    args: partialArgs,
                    geometry: currentDisplayGeometry()
                ) {
                    let attached = canvasID == nil ? currentAttachmentAppPID() : nil
                    state.upsertStreamingShape(id: shapeUUID, shape: partialShape.withAttachedAppPID(attached))
                }

            case .say(let text):
                let wasStreamingLine = !wireState.streamingSayLineBuffer.isEmpty
                wireState.streamingSayLineBuffer = ""
                state.isStreamingAnswer = false
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if wireState.observed {
                    telemetry.logEvent("wire.say_ignored_after_observation", fields: [
                        "observed_tools": wireState.observedTools.joined(separator: ","),
                        "ignored_say": String(trimmed.prefix(200))
                    ])
                    continue
                }
                wireState.didEmitSay = true
                wireState.emittedAnswerInResponse = true
                let wasHidden = !state.showAnswerPlatter
                if state.phase == .thinking || state.phase == .listening {
                    state.phase = .responding
                }
                let isFirst = streamingBuffer.isEmpty && !wasStreamingLine
                streamingBuffer = streamingBuffer.isEmpty ? trimmed : "\(streamingBuffer)\n\(trimmed)"
                if isFirst {
                    state.answerCustomAnchor = nil
                    telemetry.logAssistantFirstToken(trimmed)
                }
                state.streamingAnswer = streamingBuffer
                state.showAnswerPlatter = true
                if wasHidden {
                    state.answerRevealToken &+= 1
                }

            case .done(let summary):
                if wireState.observed {
                    wireState.doneReceived = false
                    wireIgnoredDoneAfterObservationCount += 1
                    var fields: [String: Any] = [
                        "observed_tools": wireState.observedTools.joined(separator: ",")
                    ]
                    if let summary = summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
                        fields["ignored_summary"] = String(summary.prefix(200))
                    }
                    telemetry.logEvent("wire.done_ignored_after_observation", fields: fields)
                    continue
                }
                if wireState.batchFailed || wireState.batchTruncated || wireState.executedResults.contains(where: { !$0.ok }) {
                    wireState.doneReceived = false
                    wireIgnoredPrematureDoneCount += 1
                    var fields: [String: Any] = [
                        "failed_count": wireState.executedResults.filter { !$0.ok }.count,
                        "app_switched": wireState.appSwitched,
                        "batch_truncated": wireState.batchTruncated
                    ]
                    if let summary = summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
                        fields["ignored_summary"] = String(summary.prefix(200))
                    }
                    telemetry.logEvent("wire.done_ignored_after_batch_failure", fields: fields)
                    continue
                }
                wireState.doneReceived = true
                if let summary = summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
                    wireState.doneSummary = summary
                    wireState.emittedAnswerInResponse = true
                    if state.phase == .thinking || state.phase == .listening {
                        state.phase = .responding
                    }
                    let isFirst = streamingBuffer.isEmpty
                    if streamingBuffer != summary {
                        streamingBuffer = isFirst ? summary : "\(streamingBuffer)\n\(summary)"
                    }
                    if isFirst {
                        telemetry.logAssistantFirstToken(summary)
                    }
                    state.streamingAnswer = streamingBuffer
                    state.showAnswerPlatter = true
                }

            case .tool(let rawLine, let verb, let toolName, let argsJSON):
                if toolName == "style_answer" && verb == "say" {
                    wireState.streamingSayLineBuffer = ""
                    state.isStreamingAnswer = false
                }
                if toolName == "draw_shape" {
                    wireState.activePolylineStreamID = nil
                    wireState.activePolylineShapeUUID = nil
                }
                if wireState.observed && toolName == "style_answer" && verb == "say" {
                    telemetry.logEvent("wire.say_ignored_after_observation", fields: [
                        "observed_tools": wireState.observedTools.joined(separator: ","),
                        "ignored_say": String(rawLine.prefix(200))
                    ])
                    continue
                }
                if wireFinalSummaryRequested && !(toolName == "style_answer" && verb == "say") {
                    telemetry.logEvent("wire.tool_ignored_in_final_summary", fields: [
                        "tool": toolName,
                        "detail": rawLine
                    ])
                    continue
                }
                if wireState.shouldDropConsecutiveDuplicate(toolName: toolName, argumentsJSON: argsJSON) {
                    continue
                }
                if wireState.batchFailed {
                    wireState.batchTruncated = true
                    let skippedSummary = encodeJSON([
                        "ok": false,
                        "skipped": true,
                        "reason": "skipped because prior command failed"
                    ])
                    wireState.executedResults.append(
                        WireCommandResult(
                            rawLine: rawLine,
                            toolName: toolName,
                            ok: false,
                            summaryJSON: skippedSummary
                        )
                    )
                    telemetry.logEvent("wire.batch_truncated_after_failure", fields: [
                        "trigger_tool": "prior_command_failed",
                        "dropped_count": 1,
                        "dropped_commands": rawLine
                    ])
                    continue
                }
                if wireState.appSwitched && Self.isCoordinateTargetingWireCommand(toolName: toolName, argumentsJSON: argsJSON) {
                    wireState.batchTruncated = true
                    let skippedSummary = encodeJSON([
                        "ok": false,
                        "skipped": true,
                        "reason": "dropped stale coordinate command batched after app/URL switch; inspect fresh screenshot first"
                    ])
                    wireState.executedResults.append(
                        WireCommandResult(
                            rawLine: rawLine,
                            toolName: toolName,
                            ok: false,
                            summaryJSON: skippedSummary
                        )
                    )
                    telemetry.logEvent("wire.batch_truncated_after_app_switch", fields: [
                        "trigger_tool": "app_switch",
                        "dropped_count": 1,
                        "dropped_commands": rawLine
                    ])
                    continue
                }
                if Self.wireToolRequiresPostActionObservation(toolName: toolName, argumentsJSON: argsJSON) {
                    if toolName == "text" {
                        wireState.sawTextInBatch = true
                        wireState.endedWithTextReturnSubmit = false
                        wireState.observed = true
                        if !wireState.observedTools.contains(toolName) {
                            wireState.observedTools.append(toolName)
                        }
                        suppressIntermediateSayAndDone(order: "before_observation")
                    } else if toolName == "click" || toolName == "move" {
                        wireState.endedWithTextReturnSubmit = false
                        wireState.observed = true
                        if !wireState.observedTools.contains(toolName) {
                            wireState.observedTools.append(toolName)
                        }
                        suppressIntermediateSayAndDone(order: "before_observation")
                    } else if Self.isReturnKeyCommand(toolName: toolName, argumentsJSON: argsJSON),
                              wireState.sawTextInBatch,
                              !wireState.hasNonSubmitObservationInBatch {
                        // Explicit `[move] + [click] + text + press return` submit batch: allow same-turn `say` + `done` completion!
                        wireState.endedWithTextReturnSubmit = true
                        wireState.observed = false
                        wireState.observedTools.removeAll()
                    } else {
                        wireState.hasNonSubmitObservationInBatch = true
                        wireState.endedWithTextReturnSubmit = false
                        wireState.observed = true
                        if !wireState.observedTools.contains(toolName) {
                            wireState.observedTools.append(toolName)
                        }
                        suppressIntermediateSayAndDone(order: "before_observation")
                    }
                }
                wireCommandSeq += 1
                let callID = "wire_\(wireCommandSeq)"
                telemetry.logWSEvent(
                    direction: "recv",
                    eventType: "wire.command",
                    fields: ["detail": rawLine, "tool": toolName, "call_id": callID]
                )
                recordFirstCommandDispatchTimingIfNeeded(toolName: toolName)
                pendingToolQueue.append(
                    PendingToolCall(
                        callID: callID,
                        name: toolName,
                        argumentsJSON: argsJSON,
                        rawWireLine: rawLine
                    )
                )
                // Dispatch immediately during token streaming — NEVER wait for `.responseDone`.
                startToolRunnerIfNeeded(epoch: turnEpoch)
            }
        }
    }

    private func shouldForceWireContinuationDespiteDone(logTelemetry: Bool) -> Bool {
        if wireState.observed {
            return true
        }
        let hasFailureOrTruncation = wireState.batchFailed
            || wireState.batchTruncated
            || wireState.executedResults.contains { !$0.ok }
        if hasFailureOrTruncation {
            if logTelemetry && wireState.doneReceived {
                wireIgnoredPrematureDoneCount += 1
                telemetry.logEvent("wire.done_ignored_after_batch_failure", fields: [
                    "failed_count": wireState.executedResults.filter { !$0.ok }.count,
                    "app_switched": wireState.appSwitched,
                    "batch_truncated": wireState.batchTruncated
                ])
            }
            return true
        }
        let isBareDone = wireState.doneReceived
            && !wireState.didEmitSay
            && (wireState.doneSummary?.isEmpty ?? true)
        let ranInteractiveUIAction = wireState.executedResults.contains {
            Self.wireInteractiveUIActionTools.contains($0.toolName)
        }
        if isBareDone && ranInteractiveUIAction {
            if logTelemetry {
                wireIgnoredPrematureDoneCount += 1
                let actions = wireState.executedResults
                    .map(\.toolName)
                    .filter { Self.wireInteractiveUIActionTools.contains($0) }
                telemetry.logEvent("wire.done_ignored_bare_after_ui_action", fields: [
                    "actions": actions.joined(separator: ",")
                ])
            }
            return true
        }
        return false
    }

    private func shouldSendWireContinuation() -> Bool {
        guard !wireState.executedResults.isEmpty, stepCount < maxToolSteps else { return false }
        if !wireState.doneReceived { return true }
        return shouldForceWireContinuationDespiteDone(logTelemetry: true)
    }

    private func handleWireTurnDidStopWithoutContinuation() {
        let hitMaxStepsWithoutDone = !wireState.executedResults.isEmpty
            && (!wireState.doneReceived || shouldForceWireContinuationDespiteDone(logTelemetry: false))
            && stepCount >= maxToolSteps
        if hitMaxStepsWithoutDone && !wireFinalSummaryRequested {
            wireFinalSummaryRequested = true
            telemetry.logEvent("wire.max_tool_steps_reached", fields: [
                "step_count": stepCount,
                "max_tool_steps": maxToolSteps,
                "wrap_up_summary_requested": true
            ])
            dispatchWireContinuation(epoch: turnEpoch, requestFinalSummary: true)
            return
        }

        let wasFinalSummaryTurn = wireFinalSummaryRequested
        wireFinalSummaryRequested = false
        let wrapUpFinishedEmpty = wasFinalSummaryTurn
            && streamingBuffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let showStaticMaxStepsNotice = wrapUpFinishedEmpty || hitMaxStepsWithoutDone

        if showStaticMaxStepsNotice {
            let notice = "已达到本轮最大操作步数（\(maxToolSteps) 步），已暂停等待你的下一步指示。"
            streamingBuffer = notice
            state.streamingAnswer = notice
            state.showAnswerPlatter = true
            state.statusText = "已达步数上限"
            if !wasFinalSummaryTurn {
                telemetry.logEvent("wire.max_tool_steps_reached", fields: [
                    "step_count": stepCount,
                    "max_tool_steps": maxToolSteps,
                    "wrap_up_summary_requested": false
                ])
            }
        }
        if !streamingBuffer.isEmpty && latestAssistantReply != streamingBuffer {
            recordCleanAssistantReply(streamingBuffer)
        }
        resetWireResponseState()
        finalizeCompletedTurn()
        streamingBuffer = ""
        if showStaticMaxStepsNotice {
            state.statusText = "已达步数上限"
        }
    }

    private func dispatchWireContinuation(epoch: UInt64, requestFinalSummary: Bool = false) {
        let resultsSnapshot = wireState.executedResults
        let batchScreenshots = wireState.batchScreenshots
        let recalledSnapshot = wireState.recalledAttachments
        let skipFallback = wireState.skipFallbackScreenshot
        let hadEmittedIntermediateAnswer = wireState.emittedAnswerInResponse || !streamingBuffer.isEmpty
        resetWireResponseState()
        streamingBuffer = ""
        if hadEmittedIntermediateAnswer {
            state.isStreamingAnswer = false
            state.streamingAnswer = ""
            state.showAnswerPlatter = false
        }
        if requestFinalSummary {
            state.statusText = "整理总结中…"
        }

        activeTurnTaskID &+= 1
        let taskID = activeTurnTaskID
        activeTurnTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeTurnTaskID == taskID {
                    self.activeTurnTask = nil
                }
            }
            guard !Task.isCancelled, self.turnEpoch == epoch else { return }

            var attachments = Self.selectBatchScreenshots(batchScreenshots) + recalledSnapshot
            let recalledOnly = batchScreenshots.isEmpty && !recalledSnapshot.isEmpty
            if attachments.isEmpty && !skipFallback {
                if let fresh = await self.captureScreen(fresh: true) {
                    guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                    self.setLatestFrame(fresh, isROI: false)
                    let front = self.currentFrontmostApp()
                    let entry = self.archiveOutboundFrame(
                        jpegData: fresh.jpegData,
                        app: front.name,
                        pid: front.pid,
                        action: "continuation",
                        hint: ""
                    )
                    attachments = [ScreenImageAttachment(jpegData: fresh.jpegData, pruneMarker: entry?.pruneMarker)]
                } else if let cached = self.latestFrame?.jpegData {
                    attachments = [ScreenImageAttachment(jpegData: cached)]
                }
            }
            guard !Task.isCancelled, self.turnEpoch == epoch else { return }

            let resultsBlock = SkydiveWire.formatWireResultsMessage(
                results: resultsSnapshot.map { ($0.rawLine, $0.toolName, $0.ok, $0.summaryJSON) },
                hasScreenshot: !attachments.isEmpty,
                screenshotCaption: attachments.count == 1 ? attachments[0].caption : nil,
                screenshotCount: attachments.count,
                recalledOnly: recalledOnly,
                heldInputs: self.currentHeldInputsDisplayNames()
            )
            let payload: String
            if requestFinalSummary {
                let wrapUpDirective = #"[Step budget reached] Do NOT emit any more action commands. Immediately summarize everything you have observed so far for the user using say "..." (with \n and - bullets for lists) followed by done."#
                payload = "\(resultsBlock)\n\(wrapUpDirective)"
            } else {
                payload = resultsBlock
            }

            self.beginProtocolTurnTiming()
            self.responseInFlight = true
            do {
                try await self.realtime.sendUserText(payload, attachedImages: attachments, triggerResponse: true)
            } catch {
                guard self.turnEpoch == epoch else { return }
                self.responseInFlight = false
                if requestFinalSummary {
                    self.wireFinalSummaryRequested = false
                    if self.streamingBuffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        let notice = "已达到本轮最大操作步数（\(self.maxToolSteps) 步），已暂停等待你的下一步指示。"
                        self.streamingBuffer = notice
                        self.state.streamingAnswer = notice
                        self.state.showAnswerPlatter = true
                        self.state.statusText = "已达步数上限"
                    }
                }
                self.telemetry.logError(error.localizedDescription, context: requestFinalSummary ? "wireFinalSummaryContinuation" : "wireContinuation")
                self.finishTurnIfAwaiting(reply: self.streamingBuffer, error: error.localizedDescription)
            }
        }
    }

    // MARK: - Responses Direct Decoupled Voice Pipeline

    private func scheduleSpeculativePrewarmIfStale() {
        let now = CFAbsoluteTimeGetCurrent()
        let freshFrame = prewarmedFrame ?? latestFrame
        if let freshFrame, (now - freshFrame.capturedAt) < 2.0 {
            return
        }
        guard speculativePrewarmTask == nil, speechOnsetTask == nil else {
            return
        }
        speculativePrewarmTask = Task { [weak self] in
            guard let self else { return nil }
            defer { self.speculativePrewarmTask = nil }
            let captured = await self.captureScreen(fresh: false)
            guard !Task.isCancelled else { return nil }
            if let captured {
                self.prewarmedFrame = captured
                self.setLatestFrame(captured)
            }
            return captured
        }
    }

    // MARK: - B8: Tier-1 Zero-LLM Speculative Voice App Pre-Switch

    /// Pure deterministic matcher extracting an unambiguous, reversible app-open cue from a live
    /// voice partial transcript (e.g. `"打开 Teams"`, `"切到 Calendar"`, `"open FaceTime"`).
    /// Immediately rejects negation/destructive phrasing (`不要`/`别`/`关掉`/`退出`/`删`/`close`/`quit`).
    public nonisolated static func matchSpeculativeAppSwitchCue(_ partialTranscript: String) -> String? {
        let trimmed = partialTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3 else { return nil }
        let lower = trimmed.lowercased()

        let blockedTokens = [
            "不要", "别", "不用", "关掉", "关闭", "退出", "删", "删除", "卸载",
            "don't", "do not", "stop", "close ", "quit ", "kill ", "delete ", "remove "
        ]
        if blockedTokens.contains(where: { lower.contains($0) }) { return nil }

        let cnPrefixes = ["帮我打开", "请帮我打开", "请打开", "麻烦打开", "帮我切到", "帮我切换到", "切换到", "打开", "切到", "跳到", "回到"]
        let enPrefixes = ["please open ", "switch to ", "go to ", "open "]

        var tail: String? = nil
        for prefix in cnPrefixes {
            if let range = lower.range(of: prefix) {
                let rest = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !rest.isEmpty { tail = rest; break }
            }
        }
        if tail == nil {
            for prefix in enPrefixes {
                if let range = lower.range(of: prefix) {
                    let rest = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !rest.isEmpty { tail = rest; break }
                }
            }
        }
        guard var candidate = tail else { return nil }

        // Trim trailing clauses / punctuation ("打开 Teams 看看周四" -> "Teams")
        let stopMarkers = ["，", "。", "、", ",", ".", "!", "?", "？", "！", "然后", "看看", "看下", "查一下", "查下", "帮我", "里", "中", " and ", " to ", " then "]
        for marker in stopMarkers {
            if let r = candidate.lowercased().range(of: marker) {
                let offset = candidate.lowercased().distance(from: candidate.lowercased().startIndex, to: r.lowerBound)
                candidate = String(candidate.prefix(offset))
            }
        }
        candidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return nil }

        let aliases: [(prefixes: [String], canonical: String)] = [
            (["microsoft teams", "teams"], "Microsoft Teams"),
            (["google chrome", "chrome", "谷歌浏览器", "谷歌"], "Google Chrome"),
            (["safari", "浏览器"], "Safari"),
            (["calendar", "日历"], "Calendar"),
            (["facetime", "face time"], "FaceTime"),
            (["photo booth", "photobooth", "大头贴"], "Photo Booth"),
            (["notes", "备忘录"], "Notes"),
            (["finder", "访达"], "Finder"),
            (["messages", "信息"], "Messages"),
            (["mail", "邮件"], "Mail"),
            (["slack"], "Slack"),
            (["wechat", "微信"], "WeChat"),
            (["terminal", "终端"], "Terminal"),
            (["system settings", "settings", "系统设置", "设置"], "System Settings"),
            (["microsoft outlook", "outlook"], "Microsoft Outlook"),
            (["visual studio code", "vs code", "vscode"], "Visual Studio Code"),
            (["music", "音乐"], "Music"),
            (["calculator", "计算器"], "Calculator"),
            (["preview", "预览"], "Preview"),
            (["keynote"], "Keynote"),
            (["pages"], "Pages"),
            (["numbers"], "Numbers")
        ]

        let norm = candidate.lowercased()
        for entry in aliases {
            if entry.prefixes.contains(where: { norm == $0 || norm.hasPrefix($0 + " ") }) {
                return entry.canonical
            }
        }
        return nil
    }

    @discardableResult
    private func maybeTriggerSpeculativeAppSwitch(partialTranscript: String) -> Bool {
        guard !speculativeAppSwitchDoneInUtterance,
              !responseInFlight,
              toolRunnerTask == nil,
              let appName = Self.matchSpeculativeAppSwitchCue(partialTranscript) else {
            return false
        }

        let currentFront = currentFrontmostApp()
        if currentFront.name.localizedCaseInsensitiveCompare(appName) == .orderedSame {
            speculativeAppSwitchDoneInUtterance = true
            return false
        }

        let switchedIdentity: AppIdentity?
        if let hook = env.speculativeAppActivate {
            switchedIdentity = hook(appName)
        } else if let running = DesktopActions.findRunningRegularApp(named: appName) {
            running.activate(options: [])
            switchedIdentity = AppIdentity(
                name: running.localizedName ?? appName,
                bundleID: running.bundleIdentifier ?? "",
                pid: running.processIdentifier
            )
        } else if let appURL = ["/Applications/\(appName).app", "/System/Applications/\(appName).app"]
            .map(URL.init(fileURLWithPath:))
            .first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            let openCfg = NSWorkspace.OpenConfiguration()
            openCfg.activates = true
            NSWorkspace.shared.openApplication(at: appURL, configuration: openCfg, completionHandler: nil)
            switchedIdentity = AppIdentity(name: appName, bundleID: "", pid: 0)
        } else {
            switchedIdentity = nil
        }

        guard let target = switchedIdentity else { return false }

        speculativeAppSwitchDoneInUtterance = true
        speculativeAppSwitchTarget = target
        speechOnsetTask?.cancel()
        speculativePrewarmTask?.cancel()
        speculativeAppSwitchTask?.cancel()

        telemetry.logEvent("voice.speculative_app_switch", fields: ["app": target.name])
        speculativeAppSwitchTask = Task { [weak self] in
            guard let self else { return nil }
            await self.sleepForActionSettle(180_000_000)
            guard !Task.isCancelled else { return nil }
            let fresh = await self.captureScreen(fresh: true)
            guard !Task.isCancelled else { return nil }
            if let fresh {
                self.prewarmedFrame = fresh
                self.setLatestFrame(fresh)
            }
            return fresh
        }
        return true
    }

    private func handleResponsesVoiceFinalTranscript(_ rawText: String) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let capturedSpeechMs = lastVoiceSpeechMs
        lastVoiceSpeechMs = nil

        let capturedOnset = pendingResponsesVoiceOnset ?? speechOnsetSnapshot
        let pendingOnsetTask = pendingResponsesVoiceOnsetTask ?? speechOnsetTask
        let pendingSpeculative = speculativePrewarmTask
        let switchedApp = speculativeAppSwitchTarget
        let switchTask = speculativeAppSwitchTask

        pendingResponsesVoiceOnset = nil
        pendingResponsesVoiceOnsetTask = nil
        pendingResponsesVoiceEndpointTimestamp = nil
        pendingResponsesVoiceEndpointLatencyMs = nil
        speechOnsetSnapshot = nil
        speechOnsetTask = nil
        speculativePrewarmTask = nil
        speculativeAppSwitchTarget = nil
        speculativeAppSwitchTask = nil
        speculativeAppSwitchDoneInUtterance = false

        guard !trimmed.isEmpty else {
            state.liveTranscript = ""
            state.phase = isVoiceLiveActive ? (state.isMuted ? .muted : .listening) : .idle
            state.statusText = isVoiceLiveActive ? (state.isMuted ? "已静音" : "正在聆听…") : "就绪"
            return
        }

        transcriptBuffer = trimmed
        state.liveTranscript = ""

        dispatchUserTurn(
            prompt: trimmed,
            source: "voice",
            waitForExternalFocus: false,
            capturedOnset: capturedOnset,
            pendingOnsetTask: pendingOnsetTask,
            pendingSpeculative: pendingSpeculative,
            speculativeSwitchedApp: switchedApp,
            pendingSpeculativeSwitchTask: switchTask,
            speechMs: capturedSpeechMs
        )
    }

    private func recordCleanAssistantReply(_ full: String) {
        let trimmed = full.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        latestAssistantReply = trimmed
        state.appendNote(user: state.lastUserPrompt, assistant: trimmed)
        telemetry.logAssistantReply(trimmed)
    }

    private func finalizeCompletedTurn() {
        if hasActiveTurn {
            telemetry.finishTurn(status: "completed")
            hasActiveTurn = false
        }
        turnPromptSentAt = nil
        turnFirstTokenRecorded = false
        turnFirstCommandDispatchRecorded = false
        state.agentCursorVisible = false
        state.agentActionLabel = nil
        if isVoiceLiveActive {
            state.phase = state.isMuted ? .muted : .listening
            state.statusText = state.isMuted ? "已静音" : "正在聆听…"
        } else {
            state.phase = .idle
            state.statusText = "完成"
        }
        finishTurnIfAwaiting(reply: streamingBuffer, error: state.lastError)
    }

    // MARK: - Strict FIFO serial tool execution loop

    private func startToolRunnerIfNeeded(epoch: UInt64) {
        guard toolRunnerTask == nil else { return }
        toolRunnerTask = Task { [weak self] in
            await self?.drainToolQueue(epoch: epoch)
        }
    }

    private func drainToolQueue(epoch: UInt64) async {
        var executedAny = false
        while !Task.isCancelled && self.turnEpoch == epoch && !pendingToolQueue.isEmpty {
            let item = pendingToolQueue.removeFirst()
            let nextQueuedToolName = pendingToolQueue.first?.name
            await executeToolCall(item, epoch: epoch, nextQueuedToolName: nextQueuedToolName)
            if Task.isCancelled || self.turnEpoch != epoch {
                break
            }
            executedAny = true
        }

        if self.turnEpoch == epoch {
            toolRunnerTask = nil
        }

        guard executedAny, !Task.isCancelled, self.turnEpoch == epoch, pendingToolQueue.isEmpty else {
            return
        }

        if responseInFlight {
            return
        }
        if shouldSendWireContinuation() {
            dispatchWireContinuation(epoch: epoch)
        } else {
            handleWireTurnDidStopWithoutContinuation()
        }
    }

    private func capturePostActionFrame(
        beforeThumbnail: [UInt8]?,
        settleNs: UInt64 = AgentSession.fastPostActionSettleNs
    ) async -> (changed: Bool, jpeg: Data?) {
        let res = await capturePostActionFrame(
            beforeThumbnail: beforeThumbnail,
            settleNs: settleNs,
            pointerMarkerScreenPoint: nil
        )
        return (res.changed, res.jpeg)
    }

    /// Fast fixed-delay post-action capture (100ms for interactive actions, 280ms for window transitions)
    /// with cheap single-pass thumbnail MAD diffing and optional fused single-JPEG pointer marker annotation.
    private func capturePostActionFrame(
        beforeThumbnail: [UInt8]?,
        settleNs: UInt64 = AgentSession.fastPostActionSettleNs,
        pointerMarkerScreenPoint: CGPoint?
    ) async -> (changed: Bool, jpeg: Data?, markerHint: String?) {
        await sleepForActionSettle(settleNs)
        if Task.isCancelled { return (false, nil, nil) }

        let after: CapturedFrame
        let outboundJPEG: Data
        let markerHint: String?

        if let pt = pointerMarkerScreenPoint,
           config.pointerMarkerEnabled,
           env.captureFrame == nil,
           env.captureFrameWithWidth == nil,
           let fused = try? await ScreenCaptureManager.shared.captureAnnotatedFrame(screenPoint: pt, fresh: true) {
            after = enrichFrameContext(fused.frame)
            outboundJPEG = fused.annotatedJPEG
            markerHint = PointerMarkerAnnotator.markerHint(screenPoint: pt)
            lastOutboundAnnotatedJPEG = outboundJPEG
        } else if let captured = await captureScreen(fresh: true) {
            after = captured
            if let pt = pointerMarkerScreenPoint {
                let (annotated, hint) = Self.prepareOutboundPointerMarker(
                    postFrame: captured,
                    postJPEG: captured.jpegData,
                    screenPoint: pt,
                    enabled: config.pointerMarkerEnabled
                )
                outboundJPEG = annotated ?? captured.jpegData
                markerHint = hint
                if hint != nil {
                    lastOutboundAnnotatedJPEG = outboundJPEG
                }
            } else {
                outboundJPEG = captured.jpegData
                markerHint = nil
            }
        } else {
            return (false, nil, nil)
        }
        setLatestFrame(after)

        let changed: Bool
        if let hook = env.lumaChanged {
            changed = await hook()
        } else if let beforeThumb = beforeThumbnail,
                  !beforeThumb.isEmpty,
                  beforeThumb.count == after.thumbnail.count {
            changed = ScreenCaptureManager.thumbnailMAD(beforeThumb, after.thumbnail) >= 1.6
        } else {
            changed = true
        }
        return (changed, outboundJPEG, markerHint)
    }

    // MARK: - Coordinate Resolution Helpers

    /// Extracts a `CoordinateSpec` from raw tool arguments supporting numeric pixels,
    /// `0.0...1.0` normalized ratios, percentage strings (`"50%"`), and relative deltas (`"+20"`).
    public nonisolated static func parseCoordinateSpec(
        args: [String: Any],
        xKey: String = "x",
        yKey: String = "y"
    ) -> CoordinateSpec? {
        guard let rawX = args[xKey], let rawY = args[yKey] else { return nil }
        if let xStr = rawX as? String, let yStr = rawY as? String {
            return CoordinateSpec.parse(xToken: xStr, yToken: yStr)
        }
        if let xNum = numericValue(rawX), let yNum = numericValue(rawY) {
            return CoordinateSpec.fromNumbers(x: xNum, y: yNum)
        }
        let xToken = tokenString(rawX)
        let yToken = tokenString(rawY)
        if let xToken, let yToken {
            return CoordinateSpec.parse(xToken: xToken, yToken: yToken)
        }
        return nil
    }

    private nonisolated static func numericValue(_ raw: Any) -> Double? {
        if type(of: raw) == Bool.self { return nil }
        if let n = raw as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        if let d = raw as? Double, d.isFinite { return d }
        if let i = raw as? Int { return Double(i) }
        return nil
    }

    private nonisolated static func tokenString(_ raw: Any) -> String? {
        if let s = raw as? String { return s }
        if let n = numericValue(raw) {
            return n.rounded() == n ? String(Int(n)) : String(n)
        }
        return nil
    }

    /// Resolves `zoom` arguments (`x`, `y`, `width`/`w`, `height`/`h`) expressed either as normalized `0...1`
    /// fractions / percentages or as image pixels relative to `geometry` into a clamped CoreGraphics screen ROI rect.
    public nonisolated static func resolveZoomROIRect(
        args: [String: Any],
        geometry: DisplayGeometry
    ) -> CGRect? {
        func parseAxis(_ raw: Any?) -> (value: Double, explicitPercent: Bool)? {
            guard let raw else { return nil }
            if let str = raw as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                if trimmed.hasSuffix("%") {
                    let numPart = String(trimmed.dropLast()).trimmingCharacters(in: .whitespaces)
                    guard let pct = Double(numPart), pct.isFinite, pct >= 0 else { return nil }
                    return (pct / 100.0, true)
                }
                guard let val = Double(trimmed), val.isFinite, val >= 0 else { return nil }
                return (val, false)
            }
            guard let val = numericValue(raw), val >= 0 else { return nil }
            return (val, false)
        }

        guard let ax = parseAxis(args["x"]),
              let ay = parseAxis(args["y"]),
              let aw = parseAxis(args["width"] ?? args["w"]),
              let ah = parseAxis(args["height"] ?? args["h"]),
              aw.value > 0, ah.value > 0 else {
            return nil
        }

        let bounds = geometry.screenRect
        guard bounds.width >= 1, bounds.height >= 1 else { return nil }

        let anyPercent = ax.explicitPercent || ay.explicitPercent || aw.explicitPercent || ah.explicitPercent
        let allUnitNormalized = ax.value <= 1.0 && ay.value <= 1.0 && aw.value <= 1.0 && ah.value <= 1.0
        let rawRect: CGRect
        if anyPercent || allUnitNormalized {
            let sx = bounds.minX + ax.value * bounds.width
            let sy = bounds.minY + ay.value * bounds.height
            let sw = aw.value * bounds.width
            let sh = ah.value * bounds.height
            rawRect = CGRect(x: sx, y: sy, width: sw, height: sh)
        } else {
            let origin = geometry.toScreen(imgX: ax.value, imgY: ay.value)
            let sw = (aw.value / Double(max(1, geometry.imageWidth))) * bounds.width
            let sh = (ah.value / Double(max(1, geometry.imageHeight))) * bounds.height
            rawRect = CGRect(x: origin.x, y: origin.y, width: sw, height: sh)
        }

        let clipped = rawRect.intersection(bounds)
        guard !clipped.isNull, clipped.width >= 4.0, clipped.height >= 4.0 else {
            return nil
        }
        return clipped
    }

    private func currentPointerScreenPoint() -> CGPoint {
        lastPointerScreenPoint ?? DesktopActions.currentCursor()
    }

    private func resolveCoordinatePoint(
        args: [String: Any],
        frame: CapturedFrame,
        xKey: String = "x",
        yKey: String = "y"
    ) -> CGPoint? {
        guard let spec = Self.parseCoordinateSpec(args: args, xKey: xKey, yKey: yKey) else {
            return nil
        }
        let space = DisplayCoordinateSpace(geometry: frame.geometry)
        return CoordinateResolver.resolve(spec, in: space, currentCursor: currentPointerScreenPoint())
    }

    private func resolveStrictCoordinatePoint(
        args: [String: Any],
        frame: CapturedFrame,
        xKey: String = "x",
        yKey: String = "y"
    ) -> (point: CGPoint?, error: String?) {
        guard let spec = Self.parseCoordinateSpec(args: args, xKey: xKey, yKey: yKey) else {
            return (nil, "move requires valid coordinates: move X,Y [SPEED] or move X Y [SPEED].")
        }
        let space = DisplayCoordinateSpace(geometry: frame.geometry)
        switch CoordinateResolver.resolveStrict(spec, in: space, currentCursor: currentPointerScreenPoint()) {
        case .success(let pt):
            return (pt, nil)
        case .failure(let err):
            return (nil, err.localizedDescription)
        }
    }

    // MARK: - Native tool execution

    /// A3 batch-skip: skips intermediate 100ms post-action screenshots between tightly coupled commands
    /// (`move -> click`, `click -> click`, `move -> hold`, `hold -> move`, `move -> move`, `move -> release`,
    /// `hold -> click`, `click -> release`, `[click/text/press_keys/focus_window] -> [text/press_keys]`),
    /// capturing a single fresh post-action screenshot once the coupled sequence settles.
    public nonisolated static func shouldSkipIntermediateCapture(for toolName: String, nextQueuedToolName: String?) -> Bool {
        guard let next = nextQueuedToolName else { return false }
        if next == "click" {
            return toolName == "move" || toolName == "click" || toolName == "hold"
        }
        if next == "hold" {
            return toolName == "move"
        }
        if next == "move" || next == "release" {
            return toolName == "hold" || toolName == "move" || (next == "release" && toolName == "click")
        }
        if next == "text" || next == "press_keys" {
            return toolName == "click" || toolName == "text" || toolName == "press_keys" || toolName == "focus_window"
        }
        return false
    }

    private func sleepForActionSettle(_ ns: UInt64) async {
        guard ns > 0 else { return }
        if let sleepHook = env.postActionSleep {
            await sleepHook(ns)
        } else {
            try? await Task.sleep(nanoseconds: ns)
        }
    }

    private func executeToolCall(
        _ call: PendingToolCall,
        epoch: UInt64,
        nextQueuedToolName: String? = nil
    ) async {
        let t0 = CFAbsoluteTimeGetCurrent()
        let name = call.name
        let argsJSON = call.argumentsJSON

        stepCount += 1
        if stepCount > maxToolSteps {
            let err = encodeJSON(["ok": false, "error": "达到单回合最大操作步数 (\(maxToolSteps))"])
            telemetry.logToolCall(step: stepCount, tool: name, ok: false, durationMs: 0, error: "max_tool_steps")
            wireState.executedResults.append(
                WireCommandResult(
                    rawLine: call.rawWireLine ?? name,
                    toolName: name,
                    ok: false,
                    summaryJSON: err
                )
            )
            return
        }

        let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any]) ?? [:]
        let currentStep = stepCount
        let skipIntermediateCapture = Self.shouldSkipIntermediateCapture(for: name, nextQueuedToolName: nextQueuedToolName)
        state.phase = .working
        state.statusText = toolStatusLabel(name, args: args)

        let guardObj = InterruptGuard(escapeDetector: actionGate.escapeDetector)
        var attachedJPEG: Data? = nil
        var attachedCaption: String? = nil
        var resultDict: [String: Any] = ["ok": true]
        var logScreenChanged: Bool? = nil

        let partOfTerminalTextSubmit = wireState.endedWithTextReturnSubmit
            && (name == "move" || name == "click" || name == "text" || (name == "press_keys" && Self.isReturnKey(args["keys"] as? String)))
        if !partOfTerminalTextSubmit && Self.wireToolRequiresPostActionObservation(toolName: name, args: args) {
            wireState.observed = true
            if !wireState.observedTools.contains(name) {
                wireState.observedTools.append(name)
            }
            suppressIntermediateSayAndDone(order: "execution_guard")
        }

        if let hook = env.testTool, let custom = await hook(name, args) {
            if let sc = custom["screen_changed"] as? Bool {
                logScreenChanged = sc
            }
            resultDict = custom
        } else {
            switch name {
            case "see_screen":
                let front = currentFrontmostApp()
                guard let frame = await captureScreen(
                    fresh: true,
                    maxWidth: ScreenCaptureManager.highDetailMaxWidth,
                    jpegQuality: CaptureQualityMode.highDetail.jpegQuality
                ) else {
                    resultDict = ["ok": false, "error": "屏幕捕获失败"]
                    break
                }
                setLatestFrame(frame)
                attachedJPEG = frame.jpegData
                resultDict = [
                    "ok": true,
                    "frontmost_app": front.name,
                    "image_width": frame.geometry.imageWidth,
                    "image_height": frame.geometry.imageHeight,
                    "frame_generation": frame.frameGeneration
                ]

            case "recall_screen":
                // Zero-disturbance historical screen recall: never switches apps, never moves cursor,
                // and never triggers a fresh live desktop screenshot capture.
                wireState.skipFallbackScreenshot = true
                let mode = ((args["mode"] as? String) ?? "list").lowercased()
                let filter = args["filter"] as? String
                let query: ScreenHistoryQuery
                switch mode {
                case "frames":
                    let seqs: [Int]
                    if let intArr = args["seqs"] as? [Int] {
                        seqs = intArr
                    } else if let numArr = args["seqs"] as? [NSNumber] {
                        seqs = numArr.map(\.intValue)
                    } else {
                        seqs = []
                    }
                    query = .frames(seqs)
                case "last":
                    let secs = (args["seconds"] as? NSNumber)?.doubleValue ?? 600.0
                    query = .last(seconds: secs, filter: filter)
                case "range":
                    let start = (args["start"] as? String) ?? "00:00:00"
                    let end = (args["end"] as? String) ?? "23:59:59"
                    query = .timeRange(startHHMMSS: start, endHHMMSS: end, filter: filter)
                default:
                    query = .list(filter: filter)
                }

                let matched = screenHistory.query(query)
                let catalogLines = matched.map(\.catalogLine)

                if mode == "list" {
                    resultDict = [
                        "ok": true,
                        "mode": "list",
                        "total_archived": screenHistory.count,
                        "matched_count": matched.count,
                        "frames": catalogLines
                    ]
                } else {
                    let loaded = screenHistory.loadAttachments(
                        for: matched,
                        maxImages: ScreenHistoryArchive.maxRecalledImages
                    )
                    for item in loaded {
                        wireState.recalledAttachments.append(item.attachment)
                    }
                    var dict: [String: Any] = [
                        "ok": true,
                        "mode": mode,
                        "total_archived": screenHistory.count,
                        "matched_count": matched.count,
                        "returned_count": loaded.count,
                        "returned_seqs": loaded.map(\.entry.seq),
                        "frames": catalogLines
                    ]
                    if matched.isEmpty {
                        dict["hint"] = "No archived screenshots matched that query. Use `recall_screen list` to inspect available frames."
                    }
                    resultDict = dict
                }

            case "zoom":
                let front = currentFrontmostApp()
                guard let baseFrame = await ensureFrame() else {
                    resultDict = ["ok": false, "error": "屏幕捕获失败"]
                    break
                }
                let baseGeometry = lastFullScreenGeometry ?? baseFrame.geometry
                guard let roiRect = Self.resolveZoomROIRect(args: args, geometry: baseGeometry) else {
                    resultDict = ["ok": false, "error": "zoom 需要有效的区域坐标 (x, y, width, height)"]
                    break
                }
                guard let croppedFrame = await captureScreen(
                    fresh: true,
                    maxWidth: ScreenCaptureManager.highDetailMaxWidth,
                    jpegQuality: CaptureQualityMode.highDetail.jpegQuality,
                    roiScreenRect: roiRect
                ) else {
                    resultDict = ["ok": false, "error": "局部放大截图失败"]
                    break
                }
                setLatestFrame(croppedFrame, isROI: true)
                attachedJPEG = croppedFrame.jpegData
                let g = croppedFrame.geometry
                let rx = Int(round(g.originX))
                let ry = Int(round(g.originY))
                let rw = Int(round(g.screenWidth))
                let rh = Int(round(g.screenHeight))
                let roiCaption = "[Zoomed ROI frame \(g.imageWidth)x\(g.imageHeight) covering screen rect (\(rx), \(ry), \(rw)x\(rh)); coordinates map directly onto this image]"
                attachedCaption = roiCaption
                resultDict = [
                    "ok": true,
                    "frontmost_app": front.name,
                    "image_width": g.imageWidth,
                    "image_height": g.imageHeight,
                    "roi_screen_rect": [
                        "x": rx,
                        "y": ry,
                        "width": rw,
                        "height": rh
                    ],
                    "caption": roiCaption,
                    "frame_generation": croppedFrame.frameGeneration
                ]

            case "click":
                if let parseErr = args["error"] as? String, !parseErr.isEmpty {
                    resultDict = ["ok": false, "error": parseErr]
                    break
                }
                let rawButton = ((args["button"] as? String) ?? "left").lowercased()
                let button = ["left", "right", "middle"].contains(rawButton) ? rawButton : "left"

                guard let frame = await ensureFrame() else {
                    resultDict = ["ok": false, "error": "无可用屏幕帧"]
                    break
                }

                let front = currentFrontmostApp()
                let beforeApp = front.name
                let screenPoint = currentPointerScreenPoint()
                let resolvedSource = "pointer"

                if Task.isCancelled || self.turnEpoch != epoch { return }
                let imgPt = frame.geometry.toImage(screenX: screenPoint.x, screenY: screenPoint.y)

                // Hard guard BEFORE posting any mouse event: block accidental macOS Dock clicks.
                if isPointInDock(screenPoint) {
                    let activeWinFrame = resolveActiveWindowFrame(pid: front.pid)
                    attachedJPEG = frame.jpegData
                    logScreenChanged = false
                    let sx = Int(round(screenPoint.x))
                    let sy = Int(round(screenPoint.y))
                    telemetry.logEvent("dock.intercept", fields: [
                        "reason": "hard_dock_click_blocked",
                        "x": sx,
                        "y": sy,
                        "frontmost_app": beforeApp
                    ])
                    resultDict = [
                        "ok": false,
                        "blocked_dock_click": true,
                        "source": resolvedSource,
                        "screen_x": sx,
                        "screen_y": sy,
                        "frontmost_app": beforeApp,
                        "active_window_visible": activeWinFrame != nil,
                        "error": "落点 (\(sx), \(sy)) 位于 macOS Dock 区域而非当前应用「\(beforeApp)」窗口内，已拦截以防误打开系统应用。请使用 open_app 切换应用或在目标窗口内选择坐标，切勿点击 Dock。"
                    ]
                    break
                }

                let beforeThumb = frame.thumbnail
                let clickLabel = "点击"
                if let clickHook = env.clickAction {
                    await clickHook(screenPoint, button, 1, [])
                } else {
                    if Task.isCancelled || self.turnEpoch != epoch { return }
                    if guardObj.checkInterrupted() {
                        resultDict = [
                            "ok": false,
                            "interrupted": true,
                            "reason": guardObj.interruptReason ?? "用户打断操作"
                        ]
                        break
                    }

                    await enforceExternalAppFocusBeforeMutation()
                    if Task.isCancelled || self.turnEpoch != epoch { return }

                    state.agentActionLabel = clickLabel
                    state.agentCursorTarget = screenPoint
                    state.agentCursorVisible = true
                    state.triggerClickRipple(at: screenPoint)
                    GlassChimes.shared.play(.click)
                    let clickedOK = await DesktopActions.clickAsync(
                        at: screenPoint,
                        button: button,
                        count: 1,
                        modifiers: [],
                        pacing: .fast,
                        guard: guardObj
                    )
                    if !clickedOK {
                        resultDict = [
                            "ok": false,
                            "interrupted": true,
                            "reason": guardObj.interruptReason ?? "用户打断操作"
                        ]
                        break
                    }
                    // Decoupled pointer model: keep cursor where `move` placed it so consecutive `click`
                    // triggers native double-click and relative `move +DX,+DY` continues from here.
                }

                if skipIntermediateCapture {
                    // Consecutive `click` -> `click` skips settle sleep so macOS double-click fires immediately;
                    // `click` -> `text`/`press_keys` keeps a crisp 25ms focus settle.
                    if nextQueuedToolName != "click" {
                        await sleepForActionSettle(Self.batchFocusSettleNs)
                    }
                    resultDict = [
                        "ok": true,
                        "button": button,
                        "source": resolvedSource,
                        "screen_x": Int(round(screenPoint.x)),
                        "screen_y": Int(round(screenPoint.y)),
                        "batch_capture_skipped": true,
                        "frontmost_app": currentFrontmostApp().name
                    ]
                    break
                }

                let (changed, outboundPostJPEG, pointerMarkerHint) = await capturePostActionFrame(
                    beforeThumbnail: beforeThumb,
                    settleNs: Self.fastPostActionSettleNs,
                    pointerMarkerScreenPoint: screenPoint
                )
                attachedJPEG = outboundPostJPEG
                logScreenChanged = changed

                let afterFront = currentFrontmostApp()
                let afterApp = afterFront.name
                let normalizedY = imgPt.y / Double(max(1, frame.geometry.imageHeight))
                var outcome = Self.evaluateClickOutcome(
                    source: resolvedSource,
                    screenPoint: screenPoint,
                    normalizedY: normalizedY,
                    landedOn: "",
                    screenChanged: changed,
                    beforeApp: beforeApp,
                    afterApp: afterApp,
                    target: nil
                )
                outcome["button"] = button
                if let pointerMarkerHint {
                    outcome["pointer_marker"] = pointerMarkerHint
                }
                resultDict = outcome

            case "move":
                if let parseErr = args["error"] as? String, !parseErr.isEmpty {
                    resultDict = ["ok": false, "error": parseErr]
                    break
                }
                if guardObj.checkInterrupted() {
                    resultDict = [
                        "ok": false,
                        "interrupted": true,
                        "reason": guardObj.interruptReason ?? "用户打断操作"
                    ]
                    break
                }
                guard let frame = await ensureFrame() else {
                    resultDict = ["ok": false, "error": "无法获取屏幕图像"]
                    break
                }

                var explicitSpeed: Double? = nil
                if let rawSpeed = args["speed"] {
                    let parsedSpeed: Double?
                    if let n = rawSpeed as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
                        parsedSpeed = n.doubleValue
                    } else if let s = rawSpeed as? String {
                        parsedSpeed = Double(s.trimmingCharacters(in: .whitespacesAndNewlines))
                    } else {
                        parsedSpeed = nil
                    }
                    guard let s = parsedSpeed, s.isFinite, s >= 1.0 else {
                        resultDict = ["ok": false, "error": "Invalid move speed: speed must be a finite number >= 1.0 pt/s."]
                        break
                    }
                    explicitSpeed = s
                }

                let beforeThumb = frame.thumbnail
                let resolvedSource = "coords"
                let strictCoord = resolveStrictCoordinatePoint(args: args, frame: frame)
                guard let pt = strictCoord.point else {
                    resultDict = ["ok": false, "error": strictCoord.error ?? "Invalid move coordinates."]
                    break
                }

                let startPt = currentPointerScreenPoint()
                state.agentCursorVisible = true
                if let speedHook = env.moveActionWithSpeed {
                    state.agentCursorTarget = pt
                    await speedHook(pt, explicitSpeed)
                } else if let hook = env.moveAction {
                    state.agentCursorTarget = pt
                    await hook(pt)
                } else {
                    let activePreset = state.cursorSpeedPreset
                    let movedOK = await DesktopActions.moveAsync(
                        to: pt,
                        from: startPt,
                        speedPtPerSec: explicitSpeed,
                        preset: activePreset,
                        guard: guardObj,
                        onStep: { [weak self] stepPt in
                            Task { @MainActor [weak self] in
                                self?.state.agentCursorTarget = stepPt
                            }
                        }
                    )
                    if !movedOK {
                        resultDict = [
                            "ok": false,
                            "interrupted": true,
                            "reason": guardObj.interruptReason ?? "用户打断操作"
                        ]
                        break
                    }
                    state.agentCursorTarget = pt
                }
                lastPointerScreenPoint = pt

                if skipIntermediateCapture {
                    var res: [String: Any] = [
                        "ok": true,
                        "x": Int(pt.x.rounded()),
                        "y": Int(pt.y.rounded()),
                        "source": resolvedSource,
                        "batch_capture_skipped": true
                    ]
                    if let explicitSpeed { res["speed"] = explicitSpeed }
                    resultDict = res
                    break
                }
                let (changed, postJPEG, pointerMarkerHint) = await capturePostActionFrame(
                    beforeThumbnail: beforeThumb,
                    settleNs: Self.fastPostActionSettleNs,
                    pointerMarkerScreenPoint: pt
                )
                attachedJPEG = postJPEG
                logScreenChanged = changed
                var moveRes: [String: Any] = [
                    "ok": true,
                    "x": Int(pt.x.rounded()),
                    "y": Int(pt.y.rounded()),
                    "source": resolvedSource,
                    "screen_changed": changed
                ]
                if let explicitSpeed { moveRes["speed"] = explicitSpeed }
                if let pointerMarkerHint { moveRes["pointer_marker"] = pointerMarkerHint }
                resultDict = moveRes

            case "read_clipboard":
                let text = env.readClipboard?() ?? DesktopActions.readClipboardString()
                let clipped = text.map { String($0.prefix(6000)) } ?? ""
                resultDict = [
                    "ok": true,
                    "has_text": !clipped.isEmpty,
                    "length": text?.count ?? 0,
                    "truncated": (text?.count ?? 0) > 6000,
                    "text": clipped
                ]

            case "write_clipboard":
                let text = (args["text"] as? String) ?? ""
                if let hook = env.writeClipboard {
                    hook(text)
                } else {
                    _ = DesktopActions.setClipboardString(text)
                }
                resultDict = [
                    "ok": true,
                    "length": text.count
                ]

            case "text":
                let text = (args["text"] as? String) ?? ""
                if guardObj.checkInterrupted() {
                    resultDict = [
                        "ok": false,
                        "interrupted": true,
                        "reason": guardObj.interruptReason ?? "用户打断操作"
                    ]
                    break
                }

                await enforceExternalAppFocusBeforeMutation()

                let releasedBeforeType = await releaseHeldInputsIfAnyAsync()
                let beforeThumb = latestFrame?.thumbnail
                let typeResult: (ok: Bool, error: String?)
                if let hook = env.textAction {
                    typeResult = await hook(text)
                } else {
                    typeResult = await DesktopActions.typeLiteralTextAsync(text, guard: guardObj)
                }
                if !typeResult.ok {
                    if let err = typeResult.error, err == "Oversized text command." {
                        resultDict = [
                            "ok": false,
                            "error": err
                        ]
                    } else {
                        resultDict = [
                            "ok": false,
                            "interrupted": true,
                            "error": typeResult.error ?? guardObj.interruptReason ?? "用户打断操作",
                            "reason": typeResult.error ?? guardObj.interruptReason ?? "用户打断操作"
                        ]
                    }
                    break
                }
                if skipIntermediateCapture {
                    await sleepForActionSettle(Self.batchFocusSettleNs)
                    var res: [String: Any] = [
                        "ok": true,
                        "typed_chars": text.count,
                        "batch_capture_skipped": true,
                        "frontmost_app": currentFrontmostApp().name
                    ]
                    if releasedBeforeType > 0 { res["released_held_inputs"] = releasedBeforeType }
                    resultDict = res
                    break
                }
                let (changed, postJPEG) = await capturePostActionFrame(
                    beforeThumbnail: beforeThumb,
                    settleNs: Self.fastPostActionSettleNs
                )
                attachedJPEG = postJPEG
                logScreenChanged = changed
                var res: [String: Any] = [
                    "ok": true,
                    "typed_chars": text.count,
                    "screen_changed": changed,
                    "frontmost_app": currentFrontmostApp().name
                ]
                if releasedBeforeType > 0 { res["released_held_inputs"] = releasedBeforeType }
                resultDict = res

            case "press_keys":
                let keys = (args["keys"] as? String) ?? ""
                let rep = (args["repeat"] as? Int) ?? 1
                if guardObj.checkInterrupted() {
                    resultDict = [
                        "ok": false,
                        "interrupted": true,
                        "reason": guardObj.interruptReason ?? "用户打断操作"
                    ]
                    break
                }

                // P1-1: Semantic macOS system shortcuts (show_desktop, mission_control, space_left/right, spotlight, etc.)
                if let symbolic = DesktopActions.SymbolicShortcut.parse(keys) {
                    _ = await releaseHeldInputsIfAnyAsync()
                    let beforeThumb = latestFrame?.thumbnail
                    let symResult: (ok: Bool, detail: String)
                    if let hook = env.symbolicShortcut {
                        symResult = await hook(symbolic.rawValue)
                    } else {
                        symResult = await DesktopActions.executeSymbolicShortcutAsync(symbolic.rawValue, guard: guardObj)
                    }
                    let (changed, postJPEG) = await capturePostActionFrame(
                        beforeThumbnail: beforeThumb,
                        settleNs: Self.windowTransitionSettleNs
                    )
                    attachedJPEG = postJPEG
                    logScreenChanged = changed
                    resultDict = [
                        "ok": symResult.ok,
                        "keys": keys,
                        "symbolic_shortcut": symbolic.rawValue,
                        "detail": symResult.detail,
                        "screen_changed": changed,
                        "frontmost_app": currentFrontmostApp().name
                    ]
                    break
                }

                await enforceExternalAppFocusBeforeMutation()
                if keys.contains("+") {
                    _ = await releaseHeldInputsIfAnyAsync()
                } else {
                    if let heldErr = DesktopActions.validatePressKeysAgainstHeldInputs(keys) {
                        resultDict = [
                            "ok": false,
                            "error": heldErr
                        ]
                        break
                    }
                    if env.heldInputsSnapshot != nil,
                       let parsedTarget = DesktopActions.parseHoldTarget(keys),
                       currentHeldInputsDisplayNames().contains(parsedTarget.displayName) {
                        resultDict = [
                            "ok": false,
                            "error": "\(keys.trimmingCharacters(in: .whitespacesAndNewlines)) is already held. Use release before tapping it."
                        ]
                        break
                    }
                }
                let beforeThumb = latestFrame?.thumbnail
                let pressedOK: Bool
                if let hook = env.pressKeysAction {
                    pressedOK = await hook(keys, rep)
                } else {
                    pressedOK = await DesktopActions.pressKeysAsync(keys, repeatCount: rep, guard: guardObj)
                }
                if !pressedOK {
                    resultDict = [
                        "ok": false,
                        "interrupted": true,
                        "reason": guardObj.interruptReason ?? "用户打断操作"
                    ]
                    break
                }
                if skipIntermediateCapture {
                    await sleepForActionSettle(Self.batchFocusSettleNs)
                    resultDict = [
                        "ok": true,
                        "keys": keys,
                        "batch_capture_skipped": true,
                        "frontmost_app": currentFrontmostApp().name
                    ]
                    break
                }
                let (changed, postJPEG) = await capturePostActionFrame(
                    beforeThumbnail: beforeThumb,
                    settleNs: Self.fastPostActionSettleNs
                )
                attachedJPEG = postJPEG
                logScreenChanged = changed
                resultDict = [
                    "ok": true,
                    "keys": keys,
                    "screen_changed": changed,
                    "frontmost_app": currentFrontmostApp().name
                ]

            case "hold":
                if let parseErr = args["error"] as? String, !parseErr.isEmpty {
                    resultDict = ["ok": false, "error": parseErr]
                    break
                }
                let target = (args["target"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !target.isEmpty else {
                    resultDict = ["ok": false, "error": "hold requires a single target (key, modifier, or left/right/middle)."]
                    break
                }
                if guardObj.checkInterrupted() {
                    resultDict = [
                        "ok": false,
                        "interrupted": true,
                        "reason": guardObj.interruptReason ?? "用户打断操作"
                    ]
                    break
                }
                var holdPoint: CGPoint? = nil
                if case .mouseButton = DesktopActions.parseHoldTarget(target) {
                    let pt = currentPointerScreenPoint()
                    if isPointInDock(pt) {
                        resultDict = ["ok": false, "blocked_dock_click": true, "error": "落点位于 macOS Dock 区域，已拦截。"]
                        break
                    }
                    holdPoint = pt
                }
                await enforceExternalAppFocusBeforeMutation()
                let holdRes: (ok: Bool, detail: String)
                if let hook = env.holdInput {
                    holdRes = await hook(target, holdPoint)
                } else {
                    if let pt = holdPoint {
                        state.agentCursorTarget = pt
                        state.agentCursorVisible = true
                    }
                    holdRes = await DesktopActions.holdInputAsync(target: target, at: holdPoint, guard: guardObj)
                }
                var holdResult: [String: Any] = [
                    "ok": holdRes.ok,
                    "target": target,
                    "detail": holdRes.detail,
                    "held_inputs": currentHeldInputsDisplayNames()
                ]
                if !holdRes.ok {
                    holdResult["error"] = holdRes.detail
                }
                if skipIntermediateCapture {
                    holdResult["batch_capture_skipped"] = true
                }
                resultDict = holdResult

            case "release":
                let unexpectedArgs = ((args["unexpected_args"] as? String) ?? (args["target"] as? String) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard unexpectedArgs.isEmpty else {
                    resultDict = [
                        "ok": false,
                        "error": "release takes no arguments and clears all holds."
                    ]
                    break
                }
                let beforeThumb = latestFrame?.thumbnail
                let relRes: (ok: Bool, releasedCount: Int, detail: String)
                if let hook = env.releaseInput {
                    relRes = await hook("all")
                } else {
                    let count = await DesktopActions.releaseAllHeldInputsAsync()
                    relRes = (true, count, "Released \(count) held input(s)")
                }
                var releaseResult: [String: Any] = [
                    "ok": relRes.ok,
                    "released_count": relRes.releasedCount,
                    "detail": relRes.detail,
                    "held_inputs": currentHeldInputsDisplayNames()
                ]
                if skipIntermediateCapture {
                    releaseResult["batch_capture_skipped"] = true
                } else if relRes.ok {
                    let (changed, postJPEG) = await capturePostActionFrame(
                        beforeThumbnail: beforeThumb,
                        settleNs: Self.fastPostActionSettleNs
                    )
                    attachedJPEG = postJPEG
                    logScreenChanged = changed
                    releaseResult["screen_changed"] = changed
                }
                resultDict = releaseResult

            case "scroll":
                let dy = (args["dy"] as? Int) ?? 320
                let dx = (args["dx"] as? Int) ?? 0
                await enforceExternalAppFocusBeforeMutation()
                let beforeThumb = latestFrame?.thumbnail
                var pt: CGPoint? = nil
                if args["x"] != nil, args["y"] != nil, let frame = await ensureFrame() {
                    pt = resolveCoordinatePoint(args: args, frame: frame)
                }
                if let hook = env.scrollAction {
                    await hook(pt, dx, dy)
                } else {
                    await DesktopActions.scrollAsync(at: pt, dx: dx, dy: dy, guard: guardObj)
                }
                let (changed, postJPEG) = await capturePostActionFrame(
                    beforeThumbnail: beforeThumb,
                    settleNs: Self.fastPostActionSettleNs
                )
                attachedJPEG = postJPEG
                logScreenChanged = changed
                resultDict = [
                    "ok": true,
                    "dx": dx,
                    "dy": dy,
                    "screen_changed": changed,
                    "frontmost_app": currentFrontmostApp().name
                ]

            case "open_app":
                let appName = (args["name"] as? String) ?? ""
                let preFront = resolveFrontmostApp()
                let preWindows = resolveWindowsList()
                let already = Self.isAppAlreadyFrontmostAndVisible(
                    requestedApp: appName,
                    frontmost: preFront,
                    windows: preWindows
                )
                if already.matched {
                    turnDefaultTargetApp = AppIdentity(name: preFront.name, bundleID: preFront.bundleID, pid: preFront.pid)
                    attachedJPEG = latestFrame?.jpegData
                    logScreenChanged = false
                    resultDict = [
                        "ok": true,
                        "installed": true,
                        "already_frontmost": true,
                        "target_app_frontmost": true,
                        "visible_window_count": already.visibleWindowCount,
                        "frontmost_app": preFront.name,
                        "screen_changed": false,
                        "frame_generation": actionGate.currentGeneration,
                        "message": "\(preFront.name) 已在前台显示"
                    ]
                    break
                }

                let beforeThumb = latestFrame?.thumbnail
                let openResult: Result<String, NSError>
                if let hook = env.openApp {
                    openResult = await hook(appName)
                } else {
                    openResult = await DesktopActions.openAppAsync(named: appName)
                }
                switch openResult {
                case .success(let msg):
                    let (changed, postJPEG) = await capturePostActionFrame(
                        beforeThumbnail: beforeThumb,
                        settleNs: Self.windowTransitionSettleNs
                    )
                    attachedJPEG = postJPEG
                    logScreenChanged = changed
                    let front = resolveFrontmostApp()
                    turnDefaultTargetApp = AppIdentity(name: front.name, bundleID: front.bundleID, pid: front.pid)
                    let running = env.openApp == nil ? DesktopActions.findRunningRegularApp(named: appName) : nil
                    let windows = resolveWindowsList()
                    var res: [String: Any] = [
                        "ok": true,
                        "installed": true,
                        "message": msg,
                        "screen_changed": changed
                    ]
                    let status = Self.evaluateOpenAppStatus(
                        requestedApp: appName,
                        resolvedPID: running?.processIdentifier,
                        resolvedAppName: running?.localizedName,
                        frontmost: front,
                        windows: windows,
                        capturedDisplayRect: latestFrame?.geometry.screenRect
                    )
                    for (k, v) in status {
                        res[k] = v
                    }
                    resultDict = res
                case .failure:
                    let browsers = env.runningBrowsers?() ?? DesktopActions.runningBrowsers()
                    resultDict = DesktopActions.failOpenNotInstalledPayload(
                        appName: appName,
                        runningBrowsers: browsers
                    )
                }

            case "open_url":
                let rawURL = (args["url"] as? String) ?? ""
                let beforeThumb = latestFrame?.thumbnail
                switch DesktopActions.openURL(rawURL) {
                case .success(let msg):
                    guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                    let (changed, postJPEG) = await capturePostActionFrame(
                        beforeThumbnail: beforeThumb,
                        settleNs: Self.windowTransitionSettleNs
                    )
                    attachedJPEG = postJPEG
                    logScreenChanged = changed
                    let front = resolveFrontmostApp()
                    turnDefaultTargetApp = AppIdentity(name: front.name, bundleID: front.bundleID, pid: front.pid)
                    resultDict = [
                        "ok": true,
                        "message": msg,
                        "screen_changed": changed
                    ]
                case .failure(let err):
                    resultDict = ["ok": false, "error": err.localizedDescription]
                }

            case "list_windows":
                let filterApp = (args["app"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let front = resolveFrontmostApp()
                let rawWindows = env.listWindows?() ?? DesktopActions.listWindows()
                let filtered: [WindowEntry]
                if filterApp.isEmpty {
                    filtered = rawWindows
                } else {
                    filtered = rawWindows.filter {
                        $0.appName.localizedCaseInsensitiveContains(filterApp)
                            || $0.title.localizedCaseInsensitiveContains(filterApp)
                    }
                }
                let serialized: [[String: Any]] = filtered.prefix(40).enumerated().map { idx, win in
                    [
                        "index": idx,
                        "app": win.appName,
                        "pid": Int(win.pid),
                        "title": win.title,
                        "frontmost": win.isFrontmost || win.pid == front.pid,
                        "bounds": [
                            "x": Int(win.frame.origin.x.rounded()),
                            "y": Int(win.frame.origin.y.rounded()),
                            "width": Int(win.frame.width.rounded()),
                            "height": Int(win.frame.height.rounded())
                        ]
                    ]
                }
                resultDict = [
                    "ok": true,
                    "frontmost_app": front.name,
                    "count": serialized.count,
                    "windows": serialized
                ]

            case "focus_window":
                let appName = ((args["app"] as? String) ?? (args["name"] as? String) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let titleFilter = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let windowIndex = args["index"] as? Int
                guard !appName.isEmpty else {
                    resultDict = ["ok": false, "error": "focus_window 需要指定应用名称"]
                    break
                }
                let beforeThumb = latestFrame?.thumbnail
                let focusRes: Result<(app: String, title: String, pid: pid_t), NSError>
                if let hook = env.focusWindow {
                    focusRes = await hook(appName, titleFilter, windowIndex)
                } else {
                    focusRes = await DesktopActions.focusWindowAsync(
                        appName: appName,
                        titleContains: titleFilter,
                        windowIndex: windowIndex
                    )
                }
                switch focusRes {
                case .success(let info):
                    guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                    if skipIntermediateCapture {
                        await sleepForActionSettle(Self.batchFocusSettleNs)
                        let front = resolveFrontmostApp()
                        turnDefaultTargetApp = AppIdentity(name: front.name, bundleID: front.bundleID, pid: front.pid)
                        resultDict = [
                            "ok": true,
                            "app": info.app,
                            "title": info.title,
                            "pid": Int(info.pid),
                            "frontmost_app": front.name,
                            "batch_capture_skipped": true
                        ]
                        break
                    }
                    let (changed, postJPEG) = await capturePostActionFrame(
                        beforeThumbnail: beforeThumb,
                        settleNs: Self.windowTransitionSettleNs
                    )
                    attachedJPEG = postJPEG
                    logScreenChanged = changed
                    let front = resolveFrontmostApp()
                    turnDefaultTargetApp = AppIdentity(name: front.name, bundleID: front.bundleID, pid: front.pid)
                    resultDict = [
                        "ok": true,
                        "app": info.app,
                        "title": info.title,
                        "pid": Int(info.pid),
                        "frontmost_app": front.name,
                        "screen_changed": changed
                    ]
                case .failure(let err):
                    resultDict = ["ok": false, "error": err.localizedDescription]
                }

            case "show_card":
                let title = (args["title"] as? String) ?? "摘要"
                let body = (args["body"] as? String) ?? ""
                let badge = (args["badge"] as? String) ?? "INSIGHT"
                state.pinCard(title: title, body: body, badge: badge)
                resultDict = ["ok": true, "card_count": state.pinnedCards.count]

            case "clear_cards":
                state.clearCards()
                resultDict = ["ok": true]

            case "highlight":
                let caption = args["caption"] as? String
                if let frame = await ensureFrame() {
                    if let pt = resolveCoordinatePoint(args: args, frame: frame) {
                        let space = DisplayCoordinateSpace(geometry: frame.geometry)
                        let wPts = max(24.0, ((args["width"] as? NSNumber)?.doubleValue ?? 96.0) * space.scaleX)
                        let hPts = max(24.0, ((args["height"] as? NSNumber)?.doubleValue ?? 48.0) * space.scaleY)
                        let rect = CGRect(x: pt.x - wPts / 2.0, y: pt.y - hPts / 2.0, width: wPts, height: hPts)
                        state.addHighlight(screenRect: rect, caption: caption ?? "")
                        resultDict = [
                            "ok": true,
                            "screen_x": Int(round(pt.x)),
                            "screen_y": Int(round(pt.y))
                        ]
                    } else {
                        resultDict = ["ok": false, "error": "请提供坐标 (x, y)"]
                    }
                } else {
                    resultDict = ["ok": false, "error": "无可用屏幕帧"]
                }

            case "clear_highlights":
                state.clearHighlights()
                resultDict = ["ok": true]

            case "clear":
                let rawTarget = ((args["target"] as? String) ?? (args["id"] as? String) ?? (args["group"] as? String) ?? "all")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let lower = rawTarget.lowercased()
                if rawTarget.isEmpty || lower == "all" {
                    let clearedShapes = state.drawnShapes.count
                    let clearedLabels = state.floatingLabels.count
                    let clearedPlatters = state.glassPlatters.count
                    let clearedCanvases = state.closeFloatingCanvas(id: "all")
                    state.clearShapes()
                    state.clearFloatingLabels()
                    state.clearGlassPlatters()
                    state.clearHighlights()
                    state.clearCards()
                    resultDict = [
                        "ok": true,
                        "target": "all",
                        "cleared_shapes": clearedShapes,
                        "cleared_labels": clearedLabels,
                        "cleared_platters": clearedPlatters,
                        "cleared_canvases": clearedCanvases,
                        "remaining_shapes": 0,
                        "remaining_labels": 0
                    ]
                } else if lower == "shapes" {
                    let clearedShapes = state.drawnShapes.count
                    state.clearShapesOnly()
                    resultDict = [
                        "ok": true,
                        "target": "shapes",
                        "cleared_shapes": clearedShapes,
                        "remaining_shapes": 0,
                        "remaining_labels": state.floatingLabels.count
                    ]
                } else if lower == "labels" {
                    let clearedLabels = state.floatingLabels.count
                    state.clearFloatingLabels()
                    resultDict = [
                        "ok": true,
                        "target": "labels",
                        "cleared_labels": clearedLabels,
                        "remaining_shapes": state.drawnShapes.count,
                        "remaining_labels": 0
                    ]
                } else if lower == "platters" {
                    let clearedPlatters = state.glassPlatters.count
                    state.clearGlassPlatters()
                    resultDict = [
                        "ok": true,
                        "target": "platters",
                        "cleared_platters": clearedPlatters,
                        "remaining_platters": 0
                    ]
                } else if lower == "canvases" {
                    let clearedCanvases = state.closeFloatingCanvas(id: "all")
                    resultDict = [
                        "ok": true,
                        "target": "canvases",
                        "cleared_canvases": clearedCanvases,
                        "remaining_canvases": 0
                    ]
                } else {
                    let removedLabel = state.removeFloatingLabel(id: rawTarget)
                    let removedPlatter = state.removeGlassPlatter(id: rawTarget)
                    let removedCanvas = state.closeFloatingCanvas(id: rawTarget)
                    let removedShapes = state.clearShapes(matching: rawTarget)
                    resultDict = [
                        "ok": true,
                        "target": rawTarget,
                        "removed_label": removedLabel,
                        "removed_platter": removedPlatter,
                        "removed_canvas": removedCanvas > 0,
                        "removed_shapes": removedShapes,
                        "remaining_shapes": state.drawnShapes.count,
                        "remaining_labels": state.floatingLabels.count
                    ]
                }

            case "clear_annotations":
                state.clearHighlights()
                state.clearShapes()
                state.clearFloatingLabels()
                state.clearGlassPlatters()
                resultDict = ["ok": true, "cleared": true]

            case "label":
                let rawID = (args["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let textArg = args["text"] as? String
                let xArg: Double? = {
                    if let n = args["x"] as? NSNumber { return n.doubleValue }
                    if let s = args["x"] as? String { return Double(s) }
                    return nil
                }()
                let yArg: Double? = {
                    if let n = args["y"] as? NSNumber { return n.doubleValue }
                    if let s = args["y"] as? String { return Double(s) }
                    return nil
                }()
                let colorArg = args["color"] as? String
                let styleArg = args["style"] as? String
                let sizeArg: String? = {
                    if let s = args["size"] as? String { return s }
                    if let n = args["size"] as? NSNumber { return "\(n.doubleValue)" }
                    return nil
                }()
                let emphasizedArg = args["emphasized"] as? Bool
                let backingArg = (args["bg"] as? String).flatMap(LabelBackingStyle.parse)
                let canvasArg = ((args["canvas"] as? String) ?? (args["canvas_id"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
                let canvasID = (canvasArg?.isEmpty == false) ? canvasArg : nil
                let refSize: CGSize? = {
                    if let cid = canvasID, let board = state.floatingCanvases.first(where: { $0.id == cid.lowercased() }) {
                        return board.screenRect.size
                    }
                    return latestFrame.flatMap { frame in
                        let w = frame.geometry.imageWidth
                        let h = frame.geometry.imageHeight
                        return (w > 0 && h > 0) ? CGSize(width: w, height: h) : nil
                    }
                }()
                let attachedPID = canvasID == nil ? currentAttachmentAppPID() : nil
                if let saved = state.upsertFloatingLabel(
                    id: rawID,
                    text: textArg,
                    x: xArg,
                    y: yArg,
                    color: colorArg,
                    size: sizeArg,
                    style: styleArg,
                    emphasized: emphasizedArg,
                    backing: backingArg,
                    canvasID: canvasID,
                    attachedAppPID: attachedPID,
                    referenceSize: refSize
                ) {
                    var res: [String: Any] = [
                        "ok": true,
                        "id": saved.id,
                        "text": saved.text,
                        "x": saved.x,
                        "y": saved.y,
                        "color": saved.color ?? "default",
                        "font_size": Double(saved.fontSize),
                        "bg": saved.backing.rawValue,
                        "emphasized": saved.emphasized,
                        "label_count": state.floatingLabels.count
                    ]
                    if let st = saved.fontStyle { res["style"] = st.rawValue }
                    if let cid = saved.canvasID { res["canvas"] = cid }
                    resultDict = res
                } else {
                    resultDict = ["ok": false, "error": "label 需要文本或 id（例如 label 650,205 white style title2 id p1 : Ryan 0）"]
                }

            case "clear_labels":
                if let rawID = (args["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !rawID.isEmpty {
                    let removed = state.removeFloatingLabel(id: rawID)
                    resultDict = ["ok": true, "removed": removed, "id": rawID.lowercased(), "label_count": state.floatingLabels.count]
                } else {
                    let clearedCount = state.floatingLabels.count
                    state.clearFloatingLabels()
                    resultDict = ["ok": true, "cleared_count": clearedCount, "label_count": 0]
                }

            case "style_answer":
                let reset = (args["reset"] as? Bool) ?? false
                let colorArg = args["color"] as? String
                let sizeArg: String? = {
                    if let s = args["size"] as? String { return s }
                    if let n = args["size"] as? NSNumber { return "\(n.doubleValue)" }
                    return nil
                }()
                let scaleArg: Double? = {
                    if let n = args["scale"] as? NSNumber { return n.doubleValue }
                    if let s = args["scale"] as? String { return Double(s) }
                    return nil
                }()
                let boldArg = args["bold"] as? Bool
                let backingArg = (args["bg"] as? String).flatMap(LabelBackingStyle.parse)
                let textArg = (args["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

                var customAnchor: CGPoint? = nil
                if let ax = (args["at_x"] as? NSNumber)?.doubleValue ?? (args["at_x"] as? String).flatMap(Double.init),
                   let ay = (args["at_y"] as? NSNumber)?.doubleValue ?? (args["at_y"] as? String).flatMap(Double.init),
                   let spec = CoordinateSpec.fromNumbers(x: ax, y: ay) {
                    let space = DisplayCoordinateSpace(geometry: currentDisplayGeometry())
                    customAnchor = CoordinateResolver.resolve(spec, in: space)
                }

                state.applyAnswerStyle(
                    text: textArg,
                    color: colorArg,
                    size: sizeArg,
                    scale: scaleArg,
                    bold: boldArg,
                    backing: backingArg,
                    customAnchor: customAnchor,
                    reset: reset
                )
                if let textArg, !textArg.isEmpty, !wireState.observed {
                    wireState.didEmitSay = true
                    wireState.emittedAnswerInResponse = true
                    if state.phase == .thinking || state.phase == .listening {
                        state.phase = .responding
                    }
                    let isFirst = streamingBuffer.isEmpty
                    streamingBuffer = isFirst ? textArg : "\(streamingBuffer)\n\(textArg)"
                    if isFirst {
                        telemetry.logAssistantFirstToken(textArg)
                    }
                    state.streamingAnswer = streamingBuffer
                    state.showAnswerPlatter = true
                }
                var res: [String: Any] = [
                    "ok": true,
                    "visible": state.showAnswerPlatter,
                    "font_size": Double(state.answerFontSize),
                    "color": state.answerTextColor ?? "default",
                    "bold": state.answerBold,
                    "bg": state.answerBackingStyle.rawValue,
                    "text_length": state.streamingAnswer.count
                ]
                if let pt = state.answerCustomAnchor {
                    res["at_x"] = Int(pt.x.rounded())
                    res["at_y"] = Int(pt.y.rounded())
                }
                resultDict = res

            case "draw_shape":
                let clearExisting = (args["clear_existing"] as? Bool) ?? (args["clear"] as? Bool) ?? false
                if clearExisting {
                    state.clearShapes()
                }
                if clearExisting && (args["shape"] as? String) == nil && (args["kind"] as? String) == nil {
                    resultDict = ["ok": true, "cleared": true, "shape_count": state.drawnShapes.count]
                } else {
                    let canvasArg = ((args["canvas"] as? String) ?? (args["canvas_id"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let targetGeometry: DisplayGeometry = {
                        if let cid = canvasArg, !cid.isEmpty,
                           let board = state.floatingCanvases.first(where: { $0.id == cid.lowercased() }) {
                            return DisplayGeometry(
                                displayID: CGMainDisplayID(),
                                originX: Double(board.screenRect.origin.x),
                                originY: Double(board.screenRect.origin.y),
                                screenWidth: Double(board.screenRect.width),
                                screenHeight: Double(board.screenRect.height),
                                imageWidth: Int(board.screenRect.width.rounded()),
                                imageHeight: Int(board.screenRect.height.rounded())
                            )
                        }
                        return currentDisplayGeometry()
                    }()
                    switch ShapeGeometryResolver.resolve(args: args, geometry: targetGeometry) {
                    case .success(let resolvedShape):
                        let attachedPID = resolvedShape.canvasID == nil ? currentAttachmentAppPID() : nil
                        let shape = resolvedShape.withAttachedAppPID(attachedPID)
                        let finalShapeID: UUID
                        if (shape.kind == .polyline || shape.kind == .pen), !wireState.pendingStreamingPolylineUUIDs.isEmpty {
                            let streamID = wireState.pendingStreamingPolylineUUIDs.removeFirst()
                            state.upsertStreamingShape(id: streamID, shape: shape)
                            finalShapeID = streamID
                        } else {
                            state.addShape(shape)
                            finalShapeID = shape.id
                        }
                        var payload: [String: Any] = [
                            "ok": true,
                            "shape_id": finalShapeID.uuidString,
                            "shape": shape.kind.rawValue,
                            "color": shape.color.name,
                            "line_width": Double(shape.lineWidth),
                            "shape_count": state.drawnShapes.count
                        ]
                        if !shape.label.isEmpty {
                            payload["label"] = shape.label
                        }
                        if let g = shape.group, !g.isEmpty {
                            payload["group"] = g
                        }
                        if let sid = shape.shapeID, !sid.isEmpty {
                            payload["id"] = sid
                        }
                        if let cid = shape.canvasID, !cid.isEmpty {
                            payload["canvas"] = cid
                        }
                        if let c = shape.center {
                            payload["center_x"] = Int(c.x.rounded())
                            payload["center_y"] = Int(c.y.rounded())
                        }
                        if let r = shape.radius {
                            payload["radius"] = Int(r.rounded())
                        }
                        if let sa = shape.startAngle, let ea = shape.endAngle {
                            payload["start_angle"] = sa
                            payload["end_angle"] = ea
                        }
                        if let rect = shape.rect {
                            payload["rect"] = [
                                "x": Int(rect.origin.x.rounded()),
                                "y": Int(rect.origin.y.rounded()),
                                "width": Int(rect.width.rounded()),
                                "height": Int(rect.height.rounded())
                            ]
                        }
                        if let s = shape.startPoint, let e = shape.endPoint {
                            payload["start"] = ["x": Int(s.x.rounded()), "y": Int(s.y.rounded())]
                            payload["end"] = ["x": Int(e.x.rounded()), "y": Int(e.y.rounded())]
                        }
                        if let pts = shape.points, !pts.isEmpty {
                            payload["point_count"] = pts.count
                            payload["closed"] = shape.closed
                            payload["smooth"] = shape.smooth
                        }
                        resultDict = payload
                    case .failure(let err):
                        resultDict = ["ok": false, "error": err.localizedDescription]
                    }
                }

            case "eraser":
                let canvasArg = ((args["canvas"] as? String) ?? (args["canvas_id"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
                let canvasID = (canvasArg?.isEmpty == false) ? canvasArg : nil
                if let target = (args["target"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty {
                    let removed = state.clearShapes(matching: target)
                    resultDict = [
                        "ok": true,
                        "mode": "target",
                        "target": target,
                        "erased_count": removed,
                        "remaining_shapes": state.drawnShapes.count
                    ]
                } else {
                    let rawPoints = ShapeGeometryResolver.parseRawPoints(args["points"])
                    if rawPoints.isEmpty {
                        resultDict = ["ok": false, "error": "eraser 需要擦除路径坐标或目标 id/group"]
                    } else {
                        let width = (args["width"] as? NSNumber)?.doubleValue ?? (args["width"] as? String).flatMap(Double.init) ?? 24.0
                        let screenPts = ShapeGeometryResolver.mapScreenPoints(rawPoints: rawPoints, geometry: currentDisplayGeometry())
                        let erased = state.erasePenStrokes(alongPath: screenPts, width: CGFloat(width), canvasID: canvasID)
                        resultDict = [
                            "ok": true,
                            "mode": "path",
                            "erased_count": erased,
                            "remaining_shapes": state.drawnShapes.count
                        ]
                    }
                }

            case "platter":
                let x1 = (args["x1"] as? NSNumber)?.doubleValue ?? (args["x1"] as? String).flatMap(Double.init)
                let y1 = (args["y1"] as? NSNumber)?.doubleValue ?? (args["y1"] as? String).flatMap(Double.init)
                let x2 = (args["x2"] as? NSNumber)?.doubleValue ?? (args["x2"] as? String).flatMap(Double.init)
                let y2 = (args["y2"] as? NSNumber)?.doubleValue ?? (args["y2"] as? String).flatMap(Double.init)
                guard let sx1 = x1, let sy1 = y1, let sx2 = x2, let sy2 = y2 else {
                    resultDict = ["ok": false, "error": "platter 需要 x1 y1 x2 y2 坐标"]
                    break
                }
                let geo = currentDisplayGeometry()
                let pts = ShapeGeometryResolver.mapScreenPoints(rawPoints: [(sx1, sy1), (sx2, sy2)], geometry: geo)
                let rect = CGRect(
                    x: min(pts[0].x, pts[1].x),
                    y: min(pts[0].y, pts[1].y),
                    width: max(48.0, abs(pts[1].x - pts[0].x)),
                    height: max(36.0, abs(pts[1].y - pts[0].y))
                )
                let tint = (args["tint"] as? String).map { DrawnShapeColor.parse($0) }
                let radius = (args["radius"] as? NSNumber)?.doubleValue ?? (args["radius"] as? String).flatMap(Double.init) ?? 22.0
                let idArg = (args["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let canvasArg = ((args["canvas"] as? String) ?? (args["canvas_id"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
                let canvasID = (canvasArg?.isEmpty == false) ? canvasArg : nil
                let attachedPID = canvasID == nil ? currentAttachmentAppPID() : nil
                let saved = state.upsertGlassPlatter(
                    id: idArg,
                    screenRect: rect,
                    tint: tint,
                    cornerRadius: CGFloat(radius),
                    canvasID: canvasID,
                    attachedAppPID: attachedPID
                )
                resultDict = [
                    "ok": true,
                    "id": saved.id,
                    "x": Int(saved.screenRect.minX.rounded()),
                    "y": Int(saved.screenRect.minY.rounded()),
                    "width": Int(saved.screenRect.width.rounded()),
                    "height": Int(saved.screenRect.height.rounded()),
                    "radius": Double(saved.cornerRadius),
                    "platter_count": state.glassPlatters.count
                ]

            case "copy_shapes":
                let group = ((args["group"] as? String) ?? (args["id"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
                let canvas = (args["canvas"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let count = state.copyShapes(matching: group, canvasID: canvas)
                if count > 0 {
                    resultDict = ["ok": true, "copied_count": count, "group": group ?? "all"]
                } else {
                    resultDict = ["ok": false, "error": "没有可复制的图形", "copied_count": 0]
                }

            case "paste_shapes":
                let targetGroup = (args["group"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let canvas = (args["canvas"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let geo = currentDisplayGeometry()
                var targetPt: CGPoint? = nil
                if let px = (args["x"] as? NSNumber)?.doubleValue ?? (args["x"] as? String).flatMap(Double.init),
                   let py = (args["y"] as? NSNumber)?.doubleValue ?? (args["y"] as? String).flatMap(Double.init) {
                    let mapped = ShapeGeometryResolver.mapScreenPoints(rawPoints: [(px, py)], geometry: geo)
                    targetPt = mapped.first
                }
                let attachedPID = (canvas?.isEmpty != false) ? currentAttachmentAppPID() : nil
                let pasted = state.pasteShapes(
                    at: targetPt,
                    targetGroup: targetGroup,
                    canvasID: canvas,
                    displayGeometry: geo,
                    attachedAppPID: attachedPID
                )
                if !pasted.isEmpty {
                    resultDict = [
                        "ok": true,
                        "pasted_count": pasted.count,
                        "group": pasted.first?.group ?? "",
                        "shape_count": state.drawnShapes.count
                    ]
                } else {
                    resultDict = ["ok": false, "error": "剪贴板中没有已复制的图形，请先调用 copy_shapes", "pasted_count": 0]
                }

            case "canvas":
                let action = ((args["action"] as? String) ?? "open").lowercased()
                let idArg = (args["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                if action == "close" {
                    let closed = state.closeFloatingCanvas(id: idArg)
                    resultDict = [
                        "ok": true,
                        "action": "close",
                        "closed_count": closed,
                        "open_canvases": state.floatingCanvases.map(\.id)
                    ]
                } else {
                    let titleArg = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    var rect: CGRect? = nil
                    if let x = (args["x"] as? NSNumber)?.doubleValue,
                       let y = (args["y"] as? NSNumber)?.doubleValue,
                       let w = (args["width"] as? NSNumber)?.doubleValue,
                       let h = (args["height"] as? NSNumber)?.doubleValue,
                       let originSpec = CoordinateSpec.fromNumbers(x: x, y: y) {
                        let geo = currentDisplayGeometry()
                        let space = DisplayCoordinateSpace(geometry: geo)
                        let origin = CoordinateResolver.resolve(originSpec, in: space)
                        let rw = w <= 1.0 ? w * geo.screenWidth : w * space.scaleX
                        let rh = h <= 1.0 ? h * geo.screenHeight : h * space.scaleY
                        rect = CGRect(x: origin.x, y: origin.y, width: max(260, rw), height: max(200, rh))
                    }
                    let board = state.openFloatingCanvas(id: idArg, title: titleArg, screenRect: rect)
                    resultDict = [
                        "ok": true,
                        "action": "open",
                        "id": board.id,
                        "title": board.title,
                        "width": Int(board.screenRect.width.rounded()),
                        "height": Int(board.screenRect.height.rounded()),
                        "open_canvases": state.floatingCanvases.map(\.id)
                    ]
                }

            case "canvas_list":
                let list: [[String: Any]] = state.floatingCanvases.map { board in
                    [
                        "id": board.id,
                        "title": board.title,
                        "shape_count": state.shapes(forCanvas: board.id).count,
                        "label_count": state.labels(forCanvas: board.id).count,
                        "x": Int(board.screenRect.minX.rounded()),
                        "y": Int(board.screenRect.minY.rounded()),
                        "width": Int(board.screenRect.width.rounded()),
                        "height": Int(board.screenRect.height.rounded())
                    ]
                }
                resultDict = [
                    "ok": true,
                    "count": list.count,
                    "canvases": list
                ]

            case "move_shapes":
                let dx: Double = {
                    if let n = args["dx"] as? NSNumber { return n.doubleValue }
                    if let s = args["dx"] as? String, let v = Double(s) { return v }
                    return 0.0
                }()
                let dy: Double = {
                    if let n = args["dy"] as? NSNumber { return n.doubleValue }
                    if let s = args["dy"] as? String, let v = Double(s) { return v }
                    return 0.0
                }()
                let groupArg = ((args["group"] as? String) ?? (args["id"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
                let group = (groupArg?.isEmpty == false) ? groupArg : nil
                let displayGeometry = currentDisplayGeometry()
                let movedCount = state.moveShapes(
                    dx: CGFloat(dx),
                    dy: CGFloat(dy),
                    group: group,
                    displayGeometry: displayGeometry
                )
                if movedCount > 0 {
                    var res: [String: Any] = [
                        "ok": true,
                        "moved_count": movedCount,
                        "dx": dx,
                        "dy": dy,
                        "shape_count": state.drawnShapes.count
                    ]
                    if let group { res["group"] = group }
                    resultDict = res
                } else {
                    resultDict = [
                        "ok": false,
                        "error": group.map { "no drawn shapes matching group/id '\($0)'" } ?? "no drawn shapes on canvas to move",
                        "moved_count": 0
                    ]
                }

            case "scale_shapes":
                let factor: Double = {
                    if let n = args["factor"] as? NSNumber { return n.doubleValue }
                    if let n = args["scale"] as? NSNumber { return n.doubleValue }
                    if let s = args["factor"] as? String, let v = Double(s) { return v }
                    if let s = args["scale"] as? String, let v = Double(s) { return v }
                    return 1.0
                }()
                let dx: Double = {
                    if let n = args["dx"] as? NSNumber { return n.doubleValue }
                    if let s = args["dx"] as? String, let v = Double(s) { return v }
                    return 0.0
                }()
                let dy: Double = {
                    if let n = args["dy"] as? NSNumber { return n.doubleValue }
                    if let s = args["dy"] as? String, let v = Double(s) { return v }
                    return 0.0
                }()
                let groupArg = ((args["group"] as? String) ?? (args["id"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
                let group = (groupArg?.isEmpty == false) ? groupArg : nil
                let displayGeometry = currentDisplayGeometry()
                if let scaled = state.scaleShapes(factor: factor, dx: dx, dy: dy, group: group, displayGeometry: displayGeometry) {
                    var res: [String: Any] = [
                        "ok": true,
                        "shape_count": scaled.shapes.count,
                        "applied_factor": Double(scaled.appliedFactor),
                        "bounds": [
                            "x": Int(scaled.newBounds.origin.x.rounded()),
                            "y": Int(scaled.newBounds.origin.y.rounded()),
                            "width": Int(scaled.newBounds.width.rounded()),
                            "height": Int(scaled.newBounds.height.rounded())
                        ]
                    ]
                    if let group { res["group"] = group }
                    resultDict = res
                } else {
                    resultDict = [
                        "ok": false,
                        "error": group.map { "no drawn shapes matching group/id '\($0)'" } ?? "no drawn shapes on canvas to scale",
                        "shape_count": 0
                    ]
                }

            case "undo_shape":
                if let removed = state.undoLastShape() {
                    resultDict = [
                        "ok": true,
                        "undone_shape": removed.kind.rawValue,
                        "remaining_shape_count": state.drawnShapes.count
                    ]
                } else {
                    resultDict = [
                        "ok": true,
                        "undone_shape": "",
                        "remaining_shape_count": 0
                    ]
                }

            case "clear_shapes":
                state.clearShapes()
                resultDict = ["ok": true, "shape_count": 0]

            case "wait":
                let requestedSecs = min(3.0, max(0.05, (args["seconds"] as? NSNumber)?.doubleValue ?? 0.6))
                let prevTool = wireState.lastExecutedToolName
                let isAfterWindowSwitch = wireState.lastExecutedSucceeded
                    && (prevTool == "open_app" || prevTool == "open_url" || prevTool == "focus_window")

                // Skip redundant wait when a preceding open_app/open_url/focus_window in the same batch
                // already brought the target window forward and captured a fresh changed screenshot.
                if isAfterWindowSwitch, wireState.lastExecutedScreenChanged, latestFrame != nil {
                    telemetry.logEvent("wire.wait_skipped_redundant", fields: [
                        "preceding_tool": prevTool ?? "",
                        "requested_wait": requestedSecs
                    ])
                    logScreenChanged = false
                    resultDict = [
                        "ok": true,
                        "waited": 0.0,
                        "requested_wait": requestedSecs,
                        "early_exit": true,
                        "skipped_redundant_wait": true,
                        "screen_changed": false
                    ]
                    break
                }

                // Cap wait immediately after an unchanged window switch (e.g. cold app still painting)
                // to <= 250ms with early-exit polling instead of burning a full 1–3s sleep.
                let cappedAfterSwitch = isAfterWindowSwitch && requestedSecs > Self.waitCapAfterWindowSwitchSeconds
                let maxWaitSecs = cappedAfterSwitch ? Self.waitCapAfterWindowSwitchSeconds : requestedSecs
                if cappedAfterSwitch {
                    telemetry.logEvent("wire.wait_capped_after_window_switch", fields: [
                        "preceding_tool": prevTool ?? "",
                        "requested_wait": requestedSecs,
                        "capped_wait": maxWaitSecs
                    ])
                }

                let preFrame = latestFrame
                let waitStart = CFAbsoluteTimeGetCurrent()
                let pollInterval = Self.waitPollIntervalSeconds
                var elapsed = 0.0
                var earlyExit = false
                var observedChangeDuringWait = false
                var interruptedDuringWait = false

                func hasFrameChanged(_ candidate: CapturedFrame) async -> Bool {
                    if let hook = env.lumaChanged {
                        return await hook()
                    }
                    guard let preFrame else { return true }
                    if preFrame.thumbnail.count == candidate.thumbnail.count && !preFrame.thumbnail.isEmpty {
                        return ScreenCaptureManager.thumbnailMAD(preFrame.thumbnail, candidate.thumbnail) >= 1.6
                    }
                    return preFrame.jpegData != candidate.jpegData
                }

                while elapsed < maxWaitSecs - 0.001 {
                    if Task.isCancelled || self.turnEpoch != epoch { return }
                    if guardObj.checkInterrupted() {
                        interruptedDuringWait = true
                        resultDict = [
                            "ok": false,
                            "interrupted": true,
                            "reason": guardObj.interruptReason ?? "用户打断操作"
                        ]
                        break
                    }

                    let stepSecs = min(pollInterval, maxWaitSecs - elapsed)
                    await sleepForActionSettle(UInt64((max(0.0, stepSecs) * 1_000_000_000).rounded()))
                    if Task.isCancelled || self.turnEpoch != epoch { return }
                    elapsed += stepSecs

                    // Poll low-overhead 15fps SCStream hot frame on intermediate 100ms ticks;
                    // wake immediately once the screen changes instead of sleeping to maxWaitSecs.
                    if elapsed < maxWaitSecs - 0.005 {
                        let probeFrame: CapturedFrame?
                        if let cached = await captureScreen(fresh: false) {
                            probeFrame = cached
                        } else {
                            probeFrame = await captureScreen(fresh: true)
                        }
                        if Task.isCancelled || self.turnEpoch != epoch { return }
                        if let probeFrame, await hasFrameChanged(probeFrame) {
                            observedChangeDuringWait = true
                            earlyExit = true
                            let settleSecs = min(Self.waitEarlyExitSettleSeconds, max(0.0, maxWaitSecs - elapsed))
                            if settleSecs > 0.001 {
                                await sleepForActionSettle(UInt64((settleSecs * 1_000_000_000).rounded()))
                                if Task.isCancelled || self.turnEpoch != epoch { return }
                                elapsed += settleSecs
                            }
                            break
                        }
                    }
                }

                guard !interruptedDuringWait else { break }
                guard !Task.isCancelled, self.turnEpoch == epoch else { return }

                let measuredWaited = env.postActionSleep != nil
                    ? elapsed
                    : max(0.0, CFAbsoluteTimeGetCurrent() - waitStart)
                let roundedWaited = (measuredWaited * 1000.0).rounded() / 1000.0
                var res: [String: Any] = [
                    "ok": true,
                    "waited": roundedWaited,
                    "requested_wait": requestedSecs,
                    "early_exit": earlyExit
                ]
                if cappedAfterSwitch {
                    res["capped_after_open_app"] = true
                }
                if let postFrame = await captureScreen(fresh: true) {
                    let screenChanged: Bool
                    if observedChangeDuringWait {
                        screenChanged = true
                    } else {
                        screenChanged = await hasFrameChanged(postFrame)
                    }
                    let updatedFrame = postFrame.withContext(frameGeneration: actionGate.currentGeneration)
                    setLatestFrame(updatedFrame)
                    attachedJPEG = updatedFrame.jpegData
                    logScreenChanged = screenChanged
                    res["screen_changed"] = screenChanged
                }
                resultDict = res

            case "read_memory":
                let rawFile = (args["file"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                do {
                    if !rawFile.isEmpty {
                        let content = try await vfsMemory.read(path: rawFile)
                        resultDict = [
                            "ok": true,
                            "file": rawFile,
                            "content": content
                        ]
                    } else {
                        let snapshot = await vfsMemory.renderPromptSnapshot(maxCharsPerFile: 4000)
                        let files = await vfsMemory.listFiles().map { meta -> [String: Any] in
                            [
                                "file": meta.filename,
                                "exists": meta.exists,
                                "bytes": meta.sizeBytes,
                                "lines": meta.lineCount
                            ]
                        }
                        resultDict = [
                            "ok": true,
                            "content": snapshot,
                            "files": files
                        ]
                    }
                } catch {
                    resultDict = ["ok": false, "error": error.localizedDescription]
                }

            case "patch_memory":
                let rawFile = (args["file"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let rawContent = args["content"] as? String
                let mode = ((args["mode"] as? String) ?? "append").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                do {
                    guard !rawFile.isEmpty else {
                        resultDict = ["ok": false, "error": "请提供 file（notes.md / memory.md / preferences.md）和 content"]
                        break
                    }
                    if mode == "clear" || mode == "delete" {
                        try await vfsMemory.delete(path: rawFile)
                    } else if let content = rawContent {
                        if mode == "replace" {
                            try await vfsMemory.write(path: rawFile, content: content)
                        } else {
                            try await vfsMemory.append(path: rawFile, content: content)
                        }
                    } else {
                        resultDict = ["ok": false, "error": "请提供 content"]
                        break
                    }
                    resultDict = [
                        "ok": true,
                        "file": rawFile,
                        "mode": mode
                    ]
                } catch {
                    resultDict = ["ok": false, "error": error.localizedDescription]
                }

            default:
                resultDict = ["ok": false, "error": "未知工具：\(name)"]
            }
        }

        if Task.isCancelled || self.turnEpoch != epoch {
            return
        }

        let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        let ok = (resultDict["ok"] as? Bool) ?? false
        let errStr = resultDict["error"] as? String
        let postFront = resolveFrontmostApp()
        let frontName = (resultDict["frontmost_app"] as? String) ?? postFront.name

        // Persist at most ONE shared post-step JPEG asynchronously (reused by ScreenHistoryArchive with zero duplicate write).
        let sharedPostFrameURL: URL?
        if let jpeg = attachedJPEG, !jpeg.isEmpty {
            sharedPostFrameURL = telemetry.saveScreenshot(jpeg, step: currentStep, action: name)
        } else {
            sharedPostFrameURL = nil
        }

        telemetry.logToolCall(
            step: currentStep,
            tool: name,
            ok: ok,
            durationMs: ms,
            frontmostApp: frontName,
            screenChanged: logScreenChanged,
            screenshot: sharedPostFrameURL?.lastPathComponent,
            error: errStr
        )

        turnToolExecutionIndex += 1
        let toolRecord = ToolExecutionRecord(
            index: turnToolExecutionIndex,
            name: name,
            argumentsJSON: argsJSON,
            ok: ok,
            durationMs: (ms * 10.0).rounded() / 10.0,
            screenChanged: logScreenChanged,
            noEffect: (resultDict["no_effect"] as? Bool) ?? false,
            appSwitchedUnexpectedly: (resultDict["app_switched_unexpectedly"] as? Bool) ?? false,
            frontmostApp: frontName,
            error: errStr
        )
        onToolExecuted?(toolRecord)

        guard !Task.isCancelled, self.turnEpoch == epoch else { return }

        let outJSON = encodeJSON(resultDict)

        let rawStepLine = call.rawWireLine ?? name
        wireState.executedResults.append(
            WireCommandResult(
                rawLine: rawStepLine,
                toolName: name,
                ok: ok,
                summaryJSON: String(outJSON.prefix(8192))
            )
        )
        wireState.lastExecutedToolName = name
        wireState.lastExecutedSucceeded = ok
        wireState.lastExecutedScreenChanged = logScreenChanged ?? false
        if let jpg = attachedJPEG, !jpg.isEmpty {
            let hintText = attachedCaption ?? ""
            let frontNow = currentFrontmostApp()
            let archived = archiveOutboundFrame(
                jpegData: jpg,
                app: frontNow.name,
                pid: frontNow.pid,
                action: rawStepLine,
                hint: hintText,
                existingFileURL: sharedPostFrameURL
            )
            wireState.batchScreenshots.append(
                WireBatchScreenshot(
                    stepIndex: wireState.executedResults.count,
                    rawLine: rawStepLine,
                    toolName: name,
                    jpegData: jpg,
                    caption: attachedCaption,
                    pruneMarker: archived?.pruneMarker,
                    screenChanged: logScreenChanged ?? true
                )
            )
        }
        if !ok {
            wireState.batchFailed = true
            let dropped = pendingToolQueue
            if !dropped.isEmpty {
                wireState.batchTruncated = true
                pendingToolQueue.removeAll()
                for item in dropped {
                    let rawLine = item.rawWireLine ?? item.name
                    let skippedSummary = encodeJSON([
                        "ok": false,
                        "skipped": true,
                        "reason": "skipped because prior command failed"
                    ])
                    wireState.executedResults.append(
                        WireCommandResult(
                            rawLine: rawLine,
                            toolName: item.name,
                            ok: false,
                            summaryJSON: skippedSummary
                        )
                    )
                }
                telemetry.logEvent("wire.batch_truncated_after_failure", fields: [
                    "trigger_tool": name,
                    "dropped_count": dropped.count,
                    "dropped_commands": dropped.map { $0.rawWireLine ?? $0.name }.joined(separator: "; ")
                ])
            }
        } else if (name == "open_app" || name == "open_url" || name == "focus_window")
            && ((resultDict["already_frontmost"] as? Bool) != true) {
            wireState.appSwitched = true
            var kept: [PendingToolCall] = []
            var dropped: [PendingToolCall] = []
            for queued in pendingToolQueue {
                if Self.isCoordinateTargetingWireCommand(toolName: queued.name, argumentsJSON: queued.argumentsJSON) {
                    dropped.append(queued)
                } else {
                    kept.append(queued)
                }
            }
            if !dropped.isEmpty {
                wireState.batchTruncated = true
                pendingToolQueue = kept
                for item in dropped {
                    let rawLine = item.rawWireLine ?? item.name
                    let skippedSummary = encodeJSON([
                        "ok": false,
                        "skipped": true,
                        "reason": "dropped stale coordinate command batched after \(name); inspect fresh screenshot first"
                    ])
                    wireState.executedResults.append(
                        WireCommandResult(
                            rawLine: rawLine,
                            toolName: item.name,
                            ok: false,
                            summaryJSON: skippedSummary
                        )
                    )
                }
                telemetry.logEvent("wire.batch_truncated_after_app_switch", fields: [
                    "trigger_tool": name,
                    "dropped_count": dropped.count,
                    "dropped_commands": dropped.map { $0.rawWireLine ?? $0.name }.joined(separator: "; ")
                ])
            }
        }
    }

    private func enforceExternalAppFocusBeforeMutation() async {
        if let hook = env.ensureExternalFocus {
            _ = await hook()
            return
        }
        guard env.clickAction == nil
                && env.moveAction == nil
                && env.moveActionWithSpeed == nil
                && env.pressKeysAction == nil
                && env.textAction == nil
                && env.scrollAction == nil else {
            return
        }
        _ = await SyntheticAppFocusEnforcer.ensureExternalAppFocusedAsync()
    }

    private static func isDesktopActionTool(_ name: String, args: [String: Any]) -> Bool {
        switch name {
        case "click", "move", "hold", "release", "text", "press_keys", "scroll", "draw_shape", "open_app", "open_url":
            return true
        default:
            return false
        }
    }

    private func ensureFrame() async -> CapturedFrame? {
        if let f = latestFrame { return f }
        let captured = await captureScreen(fresh: false)
        if let captured { setLatestFrame(captured) }
        return captured
    }

    private func currentDisplayGeometry() -> DisplayGeometry {
        if let frameGeo = latestFrame?.geometry {
            return frameGeo
        }
        let mainID = CGMainDisplayID()
        let bounds = CGDisplayBounds(mainID)
        return DisplayGeometry(
            displayID: mainID,
            originX: Double(bounds.origin.x),
            originY: Double(bounds.origin.y),
            screenWidth: max(1.0, Double(bounds.width)),
            screenHeight: max(1.0, Double(bounds.height)),
            imageWidth: max(1, Int(bounds.width.rounded())),
            imageHeight: max(1, Int(bounds.height.rounded()))
        )
    }

    private func currentFrontmostWindowTitle(pid: pid_t) -> String {
        env.frontmostWindowTitle?(pid) ?? ""
    }

    @discardableResult
    private func archiveOutboundFrame(
        jpegData: Data,
        app: String,
        pid: pid_t,
        action: String,
        hint: String,
        existingFileURL: URL? = nil
    ) -> ScreenHistoryEntry? {
        screenHistory.record(
            jpegData: jpegData,
            app: app,
            windowTitle: currentFrontmostWindowTitle(pid: pid),
            action: action,
            hint: hint,
            existingFileURL: existingFileURL
        )
    }

    private func toolStatusLabel(_ name: String, args: [String: Any]) -> String {
        switch name {
        case "see_screen": return "查看屏幕…"
        case "recall_screen": return "回溯历史画面…"
        case "zoom": return "放大查看局部…"
        case "click":
            return "执行点击…"
        case "text": return "输入文本…"
        case "press_keys": return "快捷键 \(args["keys"] as? String ?? "")"
        case "move": return "移动鼠标指针"
        case "hold": return "按住 \(args["target"] as? String ?? "")"
        case "release": return "释放按键"
        case "read_clipboard": return "读取剪贴板…"
        case "write_clipboard": return "写入剪贴板…"
        case "list_windows": return "列举当前窗口…"
        case "focus_window": return "聚焦窗口 \(args["app"] as? String ?? "")"
        case "open_app": return "打开 \(args["name"] as? String ?? "")"
        case "show_card": return "固定摘要卡片"
        case "style_answer": return "调整输出样式"
        case "label": return "标注浮动标签"
        case "clear_labels": return "清除浮动标签"
        case "clear": return "清除屏幕内容"
        case "highlight": return "标注屏幕区域"
        case "draw_shape":
            let shapeName = (args["shape"] as? String) ?? "图形"
            return shapeName.lowercased().hasPrefix("pen") ? "手绘墨迹" : "绘制 \(shapeName)"
        case "eraser": return "擦除手绘墨迹"
        case "platter": return "放置毛玻璃底板"
        case "copy_shapes": return "复制屏幕图形"
        case "paste_shapes": return "粘贴屏幕图形"
        case "canvas": return ((args["action"] as? String) == "close") ? "关闭悬浮白板" : "打开悬浮白板"
        case "canvas_list": return "查看已打开白板"
        case "move_shapes": return "移动屏幕图形"
        case "scale_shapes": return "缩放屏幕图形"
        case "undo_shape": return "撤销上一笔画"
        case "clear_shapes": return "清除屏幕图形"
        case "clear_annotations": return "清除屏幕标注"
        case "read_memory": return "读取本地记忆…"
        case "patch_memory": return "更新本地记忆…"
        default: return "执行 \(name)…"
        }
    }

    private func parseInt64Arg(_ raw: Any?) -> Int64? {
        guard let raw, type(of: raw) != Bool.self else { return nil }
        if let n = raw as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() {
            return nil
        }
        if let v = raw as? Int64 { return v }
        if let v = raw as? Int { return Int64(v) }
        if let num = raw as? NSNumber {
            return num.int64Value
        }
        if let str = raw as? String {
            return Int64(str.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    // MARK: - Open-app visibility verification

    /// Returns `(matched: true, visibleWindowCount)` when the requested app is already frontmost
    /// with at least one on-screen visible window, enabling a 0ms `open_app` short-circuit.
    public nonisolated static func isAppAlreadyFrontmostAndVisible(
        requestedApp: String,
        frontmost: (name: String, bundleID: String, pid: pid_t),
        windows: [WindowEntry]
    ) -> (matched: Bool, visibleWindowCount: Int) {
        guard frontmost.pid > 0 else { return (false, 0) }
        let req = requestedApp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !req.isEmpty else { return (false, 0) }
        let frontName = frontmost.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let frontBundle = frontmost.bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let nameMatches: Bool = {
            if frontName == req || frontBundle == req { return true }
            if !frontName.isEmpty && (frontName.contains(req) || req.contains(frontName)) { return true }
            if req == "vs code" && frontName == "code" { return true }
            return false
        }()
        guard nameMatches else { return (false, 0) }
        let visible = windows.filter {
            $0.pid == frontmost.pid && $0.frame.width >= 80 && $0.frame.height >= 80
        }
        return (!visible.isEmpty, visible.count)
    }

    /// Evaluates whether the requested app actually became frontmost and has at least one layer-0
    /// on-screen window on the captured display, detecting multi-display placement and emitting
    /// explicit anti-Dock warnings whenever focus or window visibility did not succeed.
    public nonisolated static func evaluateOpenAppStatus(
        requestedApp: String,
        resolvedPID: pid_t?,
        resolvedAppName: String?,
        frontmost: (name: String, bundleID: String, pid: pid_t),
        windows: [WindowEntry],
        capturedDisplayRect: CGRect?
    ) -> [String: Any] {
        let req = requestedApp.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = (resolvedAppName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        func matchesTarget(appName: String, pid: pid_t, bundleID: String = "") -> Bool {
            if let rpid = resolvedPID, rpid > 0, pid == rpid {
                return true
            }
            if !bundleID.isEmpty && !req.isEmpty && bundleID.caseInsensitiveCompare(req) == .orderedSame {
                return true
            }
            if !resolvedName.isEmpty && appName.caseInsensitiveCompare(resolvedName) == .orderedSame {
                return true
            }
            if !req.isEmpty {
                if appName.caseInsensitiveCompare(req) == .orderedSame {
                    return true
                }
                if req.count >= 2 && appName.localizedCaseInsensitiveContains(req) {
                    return true
                }
            }
            return false
        }

        let targetFrontmost = matchesTarget(
            appName: frontmost.name,
            pid: frontmost.pid,
            bundleID: frontmost.bundleID
        )

        let targetWindows = windows.filter { w in
            matchesTarget(appName: w.appName, pid: w.pid)
        }

        let onCurrentDisplay: [WindowEntry]
        let onOtherDisplay: [WindowEntry]
        if let displayRect = capturedDisplayRect {
            onCurrentDisplay = targetWindows.filter { w in
                let inter = w.frame.intersection(displayRect)
                let center = CGPoint(x: w.frame.midX, y: w.frame.midY)
                return displayRect.contains(center) || (!inter.isNull && inter.width >= 40 && inter.height >= 40)
            }
            onOtherDisplay = targetWindows.filter { w in
                let inter = w.frame.intersection(displayRect)
                let center = CGPoint(x: w.frame.midX, y: w.frame.midY)
                return !(displayRect.contains(center) || (!inter.isNull && inter.width >= 40 && inter.height >= 40))
            }
        } else {
            onCurrentDisplay = targetWindows
            onOtherDisplay = []
        }

        let visibleCount = onCurrentDisplay.count
        let hasOtherDisplayWindow = !onOtherDisplay.isEmpty

        var status: [String: Any] = [
            "frontmost_app": frontmost.name,
            "target_app_frontmost": targetFrontmost,
            "visible_window_count": visibleCount,
            "window_on_other_display": hasOtherDisplayWindow
        ]

        if let other = onOtherDisplay.first {
            status["other_display_frame"] = [
                Int(round(other.frame.minX)),
                Int(round(other.frame.minY)),
                Int(round(other.frame.width)),
                Int(round(other.frame.height))
            ]
        }

        let displayLabel = resolvedName.isEmpty ? (req.isEmpty ? "目标应用" : req) : resolvedName
        if !targetFrontmost && visibleCount == 0 {
            if hasOtherDisplayWindow {
                status["warning"] = "「\(displayLabel)」未成为前台（当前前台为「\(frontmost.name)」），且当前截屏显示器上无可见窗口（窗口位于其他显示器）。禁止盲点 macOS Dock，请重试 open_app 或告知用户切换显示器。"
            } else {
                status["warning"] = "「\(displayLabel)」未能成为前台（当前前台仍为「\(frontmost.name)」）且当前屏幕上没有在屏窗口（窗口可能已关闭、最小化或在其它桌面空间）。禁止盲点屏幕边缘的 macOS Dock，请重试 open_app、检查浏览器网页版或告知用户手动打开「\(displayLabel)」窗口。"
            }
        } else if visibleCount == 0 {
            if hasOtherDisplayWindow {
                status["warning"] = "「\(displayLabel)」已位于前台，但当前截屏显示器上无可见窗口（窗口位于其他显示器，见 other_display_frame）。禁止盲点 Dock，请提示用户将窗口移到当前屏幕。"
            } else {
                status["warning"] = "「\(displayLabel)」虽已成为前台，但当前显示器上无可见窗口（visible_window_count=0，可能主窗口已关闭、最小化或在其它桌面空间）。禁止盲点 Dock，请尝试新建窗口快捷键 (cmd+n) 或告知用户。"
            }
        } else if !targetFrontmost {
            status["warning"] = "「\(displayLabel)」在当前屏幕有 \(visibleCount) 个可见窗口，但前台仍为「\(frontmost.name)」。请勿在错误前台下盲点界面或 Dock，请重试 open_app(\"\(displayLabel)\")。"
        }

        return status
    }

    // MARK: - Click outcome & unexpected app-switch detection

    /// Returns `true` when clicking changed the frontmost application unexpectedly (e.g. hitting a macOS Dock icon
    /// or stray background window while operating inside `beforeApp`).
    public nonisolated static func isUnexpectedAppSwitch(
        beforeApp: String,
        afterApp: String,
        target: String?,
        normalizedY: Double
    ) -> Bool {
        let before = beforeApp.trimmingCharacters(in: .whitespacesAndNewlines)
        let after = afterApp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !before.isEmpty, !after.isEmpty, before != "Unknown", after != "Unknown" else {
            return false
        }
        if before.caseInsensitiveCompare(after) == .orderedSame {
            return false
        }

        let t = (target ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if ActionGate.targetsSystemChrome(t) {
            return false
        }

        // If the user/agent explicitly named the destination app AND the click did NOT land in the
        // bottom macOS Dock strip, treat it as an intentional cross-window click (e.g. side-by-side window).
        if !t.isEmpty,
           t.localizedCaseInsensitiveContains(after),
           normalizedY <= 0.88 {
            return false
        }

        return true
    }

    public nonisolated static func evaluateClickOutcome(
        source: String,
        screenPoint: CGPoint,
        normalizedY: Double,
        landedOn: String,
        screenChanged: Bool,
        beforeApp: String,
        afterApp: String,
        target: String?
    ) -> [String: Any] {
        let unexpectedSwitch = isUnexpectedAppSwitch(
            beforeApp: beforeApp,
            afterApp: afterApp,
            target: target,
            normalizedY: normalizedY
        )

        var res: [String: Any] = [
            "ok": true,
            "source": source,
            "screen_x": Int(screenPoint.x),
            "screen_y": Int(screenPoint.y),
            "landed_on": landedOn,
            "hit_element": landedOn,
            "screen_changed": screenChanged,
            "frontmost_app": afterApp
        ]

        if unexpectedSwitch {
            res["app_switched_unexpectedly"] = true
            res["previous_app"] = beforeApp
            res["hint"] = "Click switched focus from \(beforeApp) to \(afterApp) (likely hit Dock or another window). Refocus \(beforeApp) with open_app, inspect the red crosshair, adjust coordinates inside \(beforeApp) window, and continue completing the user's request."
        } else if !screenChanged {
            res["no_effect"] = true
            res["hint"] = "Click produced no visible screen change; inspect the red crosshair, then adjust coordinates or try a keyboard shortcut."
        }

        return res
    }

    private func encodeJSON(_ dict: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: []),
              let str = String(data: data, encoding: .utf8) else { return "{\"ok\":false}" }
        return str
    }
}
