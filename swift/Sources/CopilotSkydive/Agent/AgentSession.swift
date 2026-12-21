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

/// End-to-end single-process Agent session orchestrator bridging capture-only `AudioCaptureEngine`,
/// `ResponsesVoiceDirectTransport`, `ScreenCaptureManager`, `FrameMotionDetector`,
/// `CoordinateResolver`, `AXInspector`, `DesktopActions`, `ActionGate`, `VFSMemoryStore`,
/// `TaskStore`, `TelemetryLogger`, and the native Liquid Glass UI (`AppState`).
@MainActor
public final class AgentSession {
    public static let preClickCursorSleepNs: UInt64 = 35_000_000

    public let state: AppState
    public private(set) var telemetry: TelemetryLogger
    public private(set) var activeSessionRecorder: SessionRecorder?
    public let screenHistory: ScreenHistoryArchive
    public let taskStore: TaskStore
    public let taskStateMachine: TaskStateMachine
    public let vfsMemory: VFSMemoryStore
    public let actionGate: ActionGate
    public let motionDetector: FrameMotionDetector
    public let settleTracker: AdaptiveSettleTracker

    /// Optional evaluation/observability hooks fired on tool completion and end of a text turn.
    public var onToolExecuted: ((EvalToolCallRecord) -> Void)?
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

    private let recorderFactory: (@Sendable (EnvConfig, TelemetryLogger) -> SessionRecorder)?
    private let autoSessionRecording: Bool
    private let captureFrameHook: (@Sendable (Bool) async -> CapturedFrame?)?
    private let captureFrameWithWidthHook: (@Sendable (Bool, Int) async -> CapturedFrame?)?
    private let frontmostAppProvider: (@Sendable () -> AppIdentity)?
    private let testToolHook: (@Sendable (String, [String: Any]) async -> [String: Any]?)?
    private let micPermissionHook: (@Sendable () async -> Bool)?
    private let audioStartHook: (@Sendable () throws -> Void)?
    private let dockCheckHook: (@Sendable (CGPoint) -> Bool)?
    private let clickActionHook: (@Sendable (CGPoint, String, Int, [String]) async -> Void)?
    private let hoverActionHook: (@Sendable (CGPoint) async -> Void)?
    private let readClipboardHook: (@Sendable () -> String?)?
    private let writeClipboardHook: (@Sendable (String) -> Void)?
    private let focusWindowHook: (@Sendable (String, String?, Int?) async -> Result<(app: String, title: String, pid: pid_t), NSError>)?
    private let landedElementHook: (@Sendable (CGPoint) -> String?)?
    private let popoverExcerptHook: (@Sendable (CGPoint, pid_t) -> String?)?
    private let frontmostAppHook: (@Sendable () -> (name: String, bundleID: String, pid: pid_t))?
    private let frontmostWindowTitleHook: (@Sendable (pid_t) -> String?)?
    private let activeWindowHook: (@Sendable (pid_t) -> CGRect?)?
    private let openAppHook: (@Sendable (String) async -> Result<String, NSError>)?
    private let runningBrowsersHook: (@Sendable () -> [String])?
    private let listWindowsHook: (@Sendable () -> [WindowEntry])?
    private let typeTextActionHook: (@Sendable (String, Bool) async -> Bool)?
    private let pressKeysActionHook: (@Sendable (String, Int) async -> Bool)?
    private let scrollActionHook: (@Sendable (CGPoint?, Int, Int) async -> Void)?
    private let lumaChangedHook: (@Sendable () async -> Bool)?
    private let interruptCheckHook: (@Sendable () -> String?)?
    private let ensureExternalFocusHook: (@Sendable () async -> Bool)?
    private let inspectUIHook: (@Sendable (pid_t, CGRect?, Int) async -> [UIElementInfo])?
    private let clickTargetGateHook: (@Sendable (CGPoint, pid_t, String?, Bool) -> ActionGateDecision)?
    private let textInputGateHook: (@Sendable (pid_t?) -> ActionGateDecision)?

    private var activeTurnTask: Task<Void, Never>?
    private var activeTurnTaskID: UInt64 = 0
    private var speechOnsetTask: Task<CapturedFrame?, Never>?
    private var speculativePrewarmTask: Task<CapturedFrame?, Never>?
    private var pendingResponsesVoiceOnset: SpeechOnsetSnapshot?
    private var pendingResponsesVoiceOnsetTask: Task<CapturedFrame?, Never>?
    private var pendingResponsesVoiceEndpointTimestamp: CFAbsoluteTime?
    private var pendingResponsesVoiceEndpointLatencyMs: Double?
    private var toolRunnerTask: Task<Void, Never>?
    private var escapeMonitor: GlobalEscapeMonitor?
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
    private var streamingBuffer = ""
    private var transcriptBuffer = ""
    private var lastVoiceSpeechMs: Double?
    private var hasActiveTurn = false
    private var isVoiceLiveActive = false
    private var sessionStartLogged = false
    public private(set) var activeTaskID: Int64?
    private var turnOwnedTaskID: Int64?
    private var taskToolsInvokedInTurn = false
    private var preserveOpenTasksOnResponseDone = false
    private var lastResumedTaskInTurn: TaskRecord?
    private var latestAssistantReply = ""

    // Skydive-Wire v1 streaming command state & latency telemetry
    /// Complete set of tools implemented by `executeSingleTool`.
    /// Must stay 100% aligned with `SkydiveWire.supportedToolNames`.
    public nonisolated static let supportedToolNames: Set<String> = [
        "see_screen", "recall_screen", "zoom", "inspect_ui",
        "click", "hover", "type_text", "press_keys", "scroll", "drag",
        "read_clipboard", "write_clipboard",
        "open_app", "open_url", "list_windows", "focus_window", "wait",
        "show_card", "clear_cards", "style_answer",
        "highlight", "clear_highlights", "clear_annotations",
        "draw_shape", "scale_shapes", "undo_shape", "clear_shapes",
        "read_memory", "patch_memory",
        "task_create", "task_update", "task_complete", "task_list"
    ]
    public static let wireObservationTools: Set<String> = [
        "see_screen", "recall_screen", "inspect_ui", "zoom", "wait", "read_memory", "read_clipboard", "list_windows", "task_list"
    ]
    public static let wireInteractiveUIActionTools: Set<String> = [
        "open_app", "open_url", "focus_window",
        "click", "double_click", "right_click", "middle_click",
        "type_text", "press_keys", "scroll", "drag", "hover"
    ]
    public static let wireCoordinateTargetTools: Set<String> = [
        "click", "hover", "double_click", "right_click", "middle_click", "drag", "scroll"
    ]
    public static func isCoordinateTargetingWireCommand(toolName: String, argumentsJSON: String) -> Bool {
        guard wireCoordinateTargetTools.contains(toolName) else { return false }
        if toolName == "drag" || toolName == "scroll" {
            return true
        }
        guard let data = argumentsJSON.data(using: .utf8),
              let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return true
        }
        if args["x"] != nil || args["y"] != nil {
            return true
        }
        return args["element_id"] == nil
    }
    private var wireParser = SkydiveWireStreamParser()
    private var wireCommandSeq: Int = 0
    private var wireDoneReceivedInResponse = false
    private var wireDidEmitSayInResponse = false
    private var wireDoneSummaryInResponse: String? = nil
    private var wireObservedInResponse = false
    private var wireObservedToolsInResponse: [String] = []
    private var wireAppSwitchedInResponse = false
    private var wireBatchFailedInResponse = false
    private var wireBatchTruncatedInResponse = false
    private var wireFinalSummaryRequested = false
    public private(set) var wireIgnoredDoneAfterObservationCount: Int = 0
    public private(set) var wireIgnoredPrematureDoneCount: Int = 0
    private var wireExecutedResults: [WireCommandResult] = []
    private var wireBatchScreenshots: [WireBatchScreenshot] = []
    private var wireRecalledAttachments: [ScreenImageAttachment] = []
    private var wireSkipFallbackScreenshot = false
    private var turnPromptSentAt: CFAbsoluteTime? = nil
    private var turnFirstTokenRecorded = false
    private var turnFirstCommandDispatchRecorded = false
    private var wireDidConsumeDeltaInResponse = false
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
        taskStore: TaskStore? = nil,
        vfsMemory: VFSMemoryStore? = nil,
        actionGate: ActionGate = .shared,
        motionDetector: FrameMotionDetector = FrameMotionDetector(),
        settleTracker: AdaptiveSettleTracker? = nil,
        sessionRecorder: SessionRecorder? = nil,
        screenHistory: ScreenHistoryArchive? = nil,
        recorderFactory: (@Sendable (EnvConfig, TelemetryLogger) -> SessionRecorder)? = nil,
        autoSessionRecording: Bool? = nil,
        captureFrameHook: (@Sendable (Bool) async -> CapturedFrame?)? = nil,
        captureFrameWithWidthHook: (@Sendable (Bool, Int) async -> CapturedFrame?)? = nil,
        frontmostAppProvider: (@Sendable () -> AppIdentity)? = nil,
        testToolHook: (@Sendable (String, [String: Any]) async -> [String: Any]?)? = nil,
        micPermissionHook: (@Sendable () async -> Bool)? = nil,
        audioStartHook: (@Sendable () throws -> Void)? = nil,
        dockCheckHook: (@Sendable (CGPoint) -> Bool)? = nil,
        clickActionHook: (@Sendable (CGPoint, String, Int, [String]) async -> Void)? = nil,
        hoverActionHook: (@Sendable (CGPoint) async -> Void)? = nil,
        readClipboardHook: (@Sendable () -> String?)? = nil,
        writeClipboardHook: (@Sendable (String) -> Void)? = nil,
        focusWindowHook: (@Sendable (String, String?, Int?) async -> Result<(app: String, title: String, pid: pid_t), NSError>)? = nil,
        landedElementHook: (@Sendable (CGPoint) -> String?)? = nil,
        popoverExcerptHook: (@Sendable (CGPoint, pid_t) -> String?)? = nil,
        frontmostAppHook: (@Sendable () -> (name: String, bundleID: String, pid: pid_t))? = nil,
        frontmostWindowTitleHook: (@Sendable (pid_t) -> String?)? = nil,
        activeWindowHook: (@Sendable (pid_t) -> CGRect?)? = nil,
        openAppHook: (@Sendable (String) async -> Result<String, NSError>)? = nil,
        runningBrowsersHook: (@Sendable () -> [String])? = nil,
        listWindowsHook: (@Sendable () -> [WindowEntry])? = nil,
        typeTextActionHook: (@Sendable (String, Bool) async -> Bool)? = nil,
        pressKeysActionHook: (@Sendable (String, Int) async -> Bool)? = nil,
        scrollActionHook: (@Sendable (CGPoint?, Int, Int) async -> Void)? = nil,
        lumaChangedHook: (@Sendable () async -> Bool)? = nil,
        interruptCheckHook: (@Sendable () -> String?)? = nil,
        ensureExternalFocusHook: (@Sendable () async -> Bool)? = nil,
        inspectUIHook: (@Sendable (pid_t, CGRect?, Int) async -> [UIElementInfo])? = nil,
        clickTargetGateHook: (@Sendable (CGPoint, pid_t, String?, Bool) -> ActionGateDecision)? = nil,
        textInputGateHook: (@Sendable (pid_t?) -> ActionGateDecision)? = nil,
        maxToolSteps: Int = AgentSession.defaultMaxToolSteps
    ) {
        self.state = state
        self.config = config
        self.maxToolSteps = max(1, maxToolSteps)
        let auth = AuthProvider(config: config)
        self.auth = auth
        self.realtime = realtime ?? Self.makeDefaultTransport(config: config, auth: auth, telemetry: telemetry)
        self.telemetry = telemetry
        self.actionGate = actionGate
        self.motionDetector = motionDetector
        self.settleTracker = settleTracker ?? AdaptiveSettleTracker(detector: motionDetector)
        self.activeSessionRecorder = sessionRecorder
        self.screenHistory = screenHistory ?? ScreenHistoryArchive(directory: sessionRecorder?.framesDir)
        self.recorderFactory = recorderFactory
        self.autoSessionRecording = autoSessionRecording
            ?? (sessionRecorder != nil || recorderFactory != nil || !SessionRecorder.isRunningUnderTests())
        if let provided = taskStore {
            self.taskStore = provided
        } else if config.dbPath != nil, let configured = try? TaskStore(config: config) {
            self.taskStore = configured
        } else if NSClassFromString("XCTestCase") != nil,
                  let ephemeral = try? TaskStore(inMemory: true) {
            self.taskStore = ephemeral
        } else {
            self.taskStore = .shared
        }
        if let providedVFS = vfsMemory {
            self.vfsMemory = providedVFS
        } else if NSClassFromString("XCTestCase") != nil {
            let tmpDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("skydive-vfs-test-\(UUID().uuidString)", isDirectory: true)
            self.vfsMemory = VFSMemoryStore(rootDirectory: tmpDir)
        } else {
            self.vfsMemory = VFSMemoryStore()
        }
        self.taskStateMachine = TaskStateMachine(store: self.taskStore)
        self.captureFrameHook = captureFrameHook
        self.captureFrameWithWidthHook = captureFrameWithWidthHook
        self.frontmostAppProvider = frontmostAppProvider
        self.testToolHook = testToolHook
        self.micPermissionHook = micPermissionHook
        self.audioStartHook = audioStartHook
        self.dockCheckHook = dockCheckHook
        self.clickActionHook = clickActionHook
        self.hoverActionHook = hoverActionHook
        self.readClipboardHook = readClipboardHook
        self.writeClipboardHook = writeClipboardHook
        self.focusWindowHook = focusWindowHook
        self.landedElementHook = landedElementHook
        self.popoverExcerptHook = popoverExcerptHook
        self.frontmostAppHook = frontmostAppHook
        self.frontmostWindowTitleHook = frontmostWindowTitleHook
        self.activeWindowHook = activeWindowHook
        self.openAppHook = openAppHook
        self.runningBrowsersHook = runningBrowsersHook
        self.listWindowsHook = listWindowsHook
        self.typeTextActionHook = typeTextActionHook
        self.pressKeysActionHook = pressKeysActionHook
        self.scrollActionHook = scrollActionHook
        self.lumaChangedHook = lumaChangedHook
        self.interruptCheckHook = interruptCheckHook
        self.ensureExternalFocusHook = ensureExternalFocusHook
        self.inspectUIHook = inspectUIHook
        self.clickTargetGateHook = clickTargetGateHook
        self.textInputGateHook = textInputGateHook
        self.audio = audio ?? AudioCaptureEngine()
        self.state.backendLabel = "Responses Direct (\(config.responsesModel))"

        // Restore recent tasks from SQLite into AppState.notes.
        if state.notes.isEmpty, let recent = try? self.taskStore.recentTasks(limit: 80) {
            state.hydrateNotes(from: recent, limit: 80)
        }
        syncTaskStateToUI()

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

        if audioStartHook == nil {
            ScreenCaptureManager.shared.warmUp()
            startGlobalEscapeMonitorIfNeeded()
        }
        logSessionStartIfNeeded()

        Task {
            let micOK: Bool
            if let hook = self.micPermissionHook {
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
                if let hook = self.audioStartHook {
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
        stopGlobalEscapeMonitor()
        _ = actionGate.inputTracker.releaseAllHeldInputsAtomically()
        cancelExecutionTasks()
        completeActiveTask(state: .cancelled, reason: .interrupted)
        state.audioRMS = 0
        state.audioPeak = 0
        state.agentCursorVisible = false
        state.agentActionLabel = nil
        state.phase = .idle
        state.statusText = "就绪 · \(config.voiceHotkeyDisplayLabel) 唤醒"
        finalizeSessionRecorderIfNeeded(outcome: "completed")
        Task {
            await realtime.cancelResponse()
        }
    }

    public func prewarmAuth() async {
        await auth.prewarm()
    }

    public func interrupt() {
        GlassChimes.shared.play(.stop)
        _ = actionGate.triggerEmergencyStop(reason: "interrupt")
        actionGate.resetEmergencyStop()
        cancelExecutionTasks()
        completeActiveTask(state: .cancelled, reason: .interrupted)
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

        // Immediately drop Composer focus and reactivate the external frontmost app
        // BEFORE capturing the screen or querying AXInspector.
        state.onReleaseFocus?()

        let wasMidExecution = responseInFlight || toolRunnerTask != nil || !pendingToolQueue.isEmpty || !wireExecutedResults.isEmpty
        let executedSnapshot = wasMidExecution ? wireExecutedResults : []
        let skippedCommands = wasMidExecution ? pendingToolQueue.compactMap { $0.rawWireLine ?? $0.name } : []

        actionGate.resetEmergencyStop()
        cancelExecutionTasks()
        let epoch = turnEpoch
        activeTurnAwaitingCompletion = true
        turnToolExecutionIndex = 0

        state.lastUserPrompt = prompt
        state.composerText = ""
        state.phase = .thinking
        state.statusText = "思考中…"
        state.lastError = nil
        streamingBuffer = ""
        stepCount = 0
        wireFinalSummaryRequested = false

        activeTurnTaskID &+= 1
        let taskID = activeTurnTaskID
        activeTurnTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeTurnTaskID == taskID {
                    self.activeTurnTask = nil
                }
            }
            await self.waitForExternalAppFocus()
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

                // Attach crisp current display frame (always fresh after interrupting mid-execution)
                let frame = await self.captureScreen(fresh: wasMidExecution)
                guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                self.setLatestFrame(frame)

                let front = self.currentFrontmostApp()
                self.turnDefaultTargetApp = front
                self.telemetry.newTurn(source: "text", prompt: prompt, frontmostApp: front.name)
                self.hasActiveTurn = true
                self.telemetry.markClock(.endpoint, explicitMs: 0.0)
                if let jpeg = frame?.jpegData {
                    _ = self.telemetry.saveScreenshot(jpeg, step: 0, action: "input")
                }
                self.telemetry.logUserInput(source: "text", text: prompt, isFinal: true)

                let (_, promptContext) = await self.startNewTask(
                    request: prompt,
                    source: .text,
                    frontmostApp: front.name
                )
                guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                let overlayContext = self.buildVisibleOverlayContext()
                let baseEnriched = Self.formatEnrichedUserMessage(
                    prompt: prompt,
                    app: front,
                    memoryContext: promptContext,
                    overlayContext: overlayContext
                )
                let enriched = wasMidExecution
                    ? "\(Self.formatMidExecutionPrefix(executed: executedSnapshot, skippedCommands: skippedCommands))\n\(baseEnriched)"
                    : baseEnriched
                self.responseInFlight = true
                self.beginProtocolTurnTiming()
                if let jpeg = frame?.jpegData, !jpeg.isEmpty {
                    self.telemetry.recordFrameToModel()
                    let entry = self.archiveOutboundFrame(
                        jpegData: jpeg,
                        app: front.name,
                        pid: front.pid,
                        action: "user_input",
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
                self.completeActiveTask(state: .failed, reason: .error, summary: error.localizedDescription, autoResumeQueued: false)
                self.state.phase = .idle
                self.state.lastError = error.localizedDescription
                self.state.statusText = "请求失败"
                self.state.streamingAnswer = "连接云端实时引擎失败：\(error.localizedDescription)"
                self.telemetry.logError(error.localizedDescription, context: "submitTextPrompt")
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
        _ = try? taskStateMachine.cancelAllOpenTasks(reason: .interrupted)
        turnOwnedTaskID = nil
        taskToolsInvokedInTurn = false
        preserveOpenTasksOnResponseDone = false
        lastResumedTaskInTurn = nil
        syncTaskStateToUI()
        setLatestFrame(nil)
        prewarmedFrame = nil
        lastOutboundAnnotatedJPEG = nil
        pendingResponsesVoiceOnset = nil
        pendingResponsesVoiceOnsetTask?.cancel()
        pendingResponsesVoiceOnsetTask = nil
        pendingResponsesVoiceEndpointTimestamp = nil
        AXInspector.shared.resetDiffHistory()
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
        stopGlobalEscapeMonitor()
        _ = actionGate.inputTracker.releaseAllHeldInputsAtomically()
        cancelExecutionTasks()
        completeActiveTask(state: .cancelled, reason: .interrupted, autoResumeQueued: false)
        setVoiceLiveActive(false)
        audio.stop()
        ScreenCaptureManager.shared.stopStream()
        finalizeSessionRecorderIfNeeded(outcome: "shutdown")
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

    private func startGlobalEscapeMonitorIfNeeded() {
        guard escapeMonitor == nil else { return }
        actionGate.escapeDetector.setOnTrigger { [weak self, tracker = actionGate.inputTracker] in
            // Release any held L2 keys/modifiers/mouse buttons immediately on the event thread
            _ = tracker.releaseAllHeldInputsAtomically()
            Task { @MainActor in
                self?.interrupt()
            }
        }
        let monitor = GlobalEscapeMonitor(detector: actionGate.escapeDetector)
        monitor.start()
        escapeMonitor = monitor
    }

    private func stopGlobalEscapeMonitor() {
        escapeMonitor?.stop()
        escapeMonitor = nil
        actionGate.escapeDetector.setOnTrigger(nil)
    }

    private func currentFrontmostApp() -> AppIdentity {
        let front = resolveFrontmostApp()
        return AppIdentity(name: front.name, bundleID: front.bundleID, pid: front.pid)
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
            lines.append("[Visible canvas drawings: \(n) \(n == 1 ? "shape" : "shapes")]")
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
        ensureSessionRecorderStarted()
        guard !sessionStartLogged else { return }
        sessionStartLogged = true
        let front = currentFrontmostApp()
        let schemaChars = currentSchemaPromptChars(frontmostBundleID: front.bundleID, frontmostAppName: front.name)
        telemetry.logSessionStart(
            backend: config.backend,
            commandProtocol: "wire",
            schemaPromptChars: schemaChars,
            pointerMarkerEnabled: config.pointerMarkerEnabled
        )
    }

    private func currentSchemaPromptChars(
        frontmostBundleID: String? = nil,
        frontmostAppName: String? = nil
    ) -> Int {
        ToolSchemas.systemPrompt(
            frontmostBundleID: frontmostBundleID,
            frontmostAppName: frontmostAppName
        ).count
    }

    private func beginProtocolTurnTiming(at timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
        turnPromptSentAt = timestamp
        turnFirstTokenRecorded = false
        turnFirstCommandDispatchRecorded = false
        resetWireResponseState()
    }

    private func resetWireResponseState() {
        wireParser.reset()
        wireDoneReceivedInResponse = false
        wireDidEmitSayInResponse = false
        wireDoneSummaryInResponse = nil
        wireObservedInResponse = false
        wireObservedToolsInResponse.removeAll()
        wireAppSwitchedInResponse = false
        wireBatchFailedInResponse = false
        wireBatchTruncatedInResponse = false
        wireExecutedResults.removeAll()
        wireBatchScreenshots.removeAll()
        wireRecalledAttachments.removeAll()
        wireSkipFallbackScreenshot = false
        wireDidConsumeDeltaInResponse = false
    }

    private func recordFirstTokenTimingIfNeeded(at timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
        guard !turnFirstTokenRecorded else { return }
        turnFirstTokenRecorded = true
        let anchor = turnPromptSentAt ?? timestamp
        let ms = max(0.0, (timestamp - anchor) * 1000.0)
        let front = currentFrontmostApp()
        telemetry.logProtocolTiming(
            commandProtocol: "wire",
            schemaPromptChars: currentSchemaPromptChars(frontmostBundleID: front.bundleID, frontmostAppName: front.name),
            firstTokenMs: ms,
            stage: "first_token",
            at: timestamp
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
        let front = currentFrontmostApp()
        telemetry.logProtocolTiming(
            commandProtocol: "wire",
            schemaPromptChars: currentSchemaPromptChars(frontmostBundleID: front.bundleID, frontmostAppName: front.name),
            firstCommandDispatchMs: ms,
            stage: "first_command_dispatch",
            toolName: toolName,
            at: timestamp
        )
    }

    private func ensureSessionRecorderStarted() {
        if activeSessionRecorder == nil {
            if let factory = recorderFactory {
                activeSessionRecorder = factory(config, telemetry)
            } else if autoSessionRecording {
                activeSessionRecorder = SessionRecorder(config: config, telemetry: telemetry)
            }
        }
        guard let recorder = activeSessionRecorder else { return }
        if recorder.recordingStatus == .idle {
            _ = recorder.startRecording()
        }
        screenHistory.setStorageDirectory(recorder.framesDir)
        state.isRecording = recorder.isRecording
        state.activeSessionDir = recorder.sessionDir.path
    }

    @discardableResult
    public func finalizeSessionRecorderIfNeeded(outcome: String = "completed") -> SessionArtifacts? {
        if hasActiveTurn {
            telemetry.finishTurn(status: outcome, interrupted: outcome == "interrupted")
            hasActiveTurn = false
        }
        guard let recorder = activeSessionRecorder else { return nil }
        let artifacts = recorder.finalize(outcome: outcome)
        state.isRecording = false
        state.lastSessionReportURL = artifacts.reportURL
        activeSessionRecorder = nil
        sessionStartLogged = false
        return artifacts
    }

    private func syncTaskStateToUI(resumedTask: TaskRecord? = nil) {
        let snap = taskStateMachine.snapshot()
        activeTaskID = snap.activeTask?.id
        state.syncTaskSnapshot(snap, resumedTask: resumedTask)
    }

    private func buildPromptContext(
        resumedTaskNotice: TaskRecord? = nil
    ) async -> String {
        var sections: [String] = []
        let vfsSnapshot = await vfsMemory.renderPromptSnapshot(maxCharsPerFile: 1200)
        if !vfsSnapshot.isEmpty {
            sections.append(vfsSnapshot)
        }
        let taskSnapshotText = taskStateMachine.snapshotSummaryForPrompt()
        if !taskSnapshotText.isEmpty {
            sections.append(taskSnapshotText)
        }
        if let resumed = resumedTaskNotice {
            sections.append("[Resumed queued task] Task #\(resumed.id) (\(resumed.title)) is now ACTIVE again. Continue it unless the user directs otherwise.")
        }
        return sections.joined(separator: "\n")
    }

    @discardableResult
    private func startNewTask(
        request: String,
        source: TaskSource,
        frontmostApp: String
    ) async -> (taskID: Int64?, promptContext: String) {
        latestAssistantReply = ""
        taskToolsInvokedInTurn = false
        preserveOpenTasksOnResponseDone = false
        turnOwnedTaskID = nil
        lastResumedTaskInTurn = nil

        let existingSnap = taskStateMachine.snapshot()

        // 1. Explicit cancellation ("取消", "算了", "停下", "cancel", "cancel all")
        if !existingSnap.isEmpty && TaskStateMachine.isExplicitCancellationRequest(request) {
            preserveOpenTasksOnResponseDone = true
            var resumed: TaskRecord?
            if TaskStateMachine.isExplicitCancelAllRequest(request) {
                _ = try? taskStateMachine.cancelAllOpenTasks(reason: .userCancelled)
            } else if let currentActive = existingSnap.activeTask {
                let res = try? taskStateMachine.completeTask(
                    id: currentActive.id,
                    state: .cancelled,
                    reason: .userCancelled,
                    autoResumeQueued: true
                )
                resumed = res?.resumedTask
            } else if let waiting = existingSnap.waitingInputTasks.first {
                let res = try? taskStateMachine.completeTask(
                    id: waiting.id,
                    state: .cancelled,
                    reason: .userCancelled,
                    autoResumeQueued: true
                )
                resumed = res?.resumedTask
            }
            lastResumedTaskInTurn = resumed
            syncTaskStateToUI(resumedTask: resumed)

            let context = await buildPromptContext(resumedTaskNotice: resumed)
            return (activeTaskID, context)
        }

        // 2. Bystander / casual chitchat isolation: never disrupt active/queued/waiting_input tasks.
        if !existingSnap.isEmpty && TaskStateMachine.isLikelyChitchatOrBystander(request) {
            preserveOpenTasksOnResponseDone = true
            syncTaskStateToUI()
            let context = await buildPromptContext()
            return (activeTaskID, context)
        }

        // 3. Normal task request: preempt any running active task into `.queued` (LIFO) instead of cancelling it.
        let apps = (frontmostApp.isEmpty || frontmostApp == "Unknown") ? [] : [frontmostApp]
        let created = try? taskStateMachine.createTask(
            title: TaskStore.deriveTitle(from: request),
            description: request,
            initialState: .active,
            preemptCurrent: true,
            source: source,
            appsUsed: apps
        )
        let taskID = created?.task.id
        turnOwnedTaskID = taskID
        syncTaskStateToUI()

        let promptContext = await buildPromptContext()
        return (taskID, promptContext)
    }

    @discardableResult
    private func completeActiveTask(
        state: TaskState,
        reason: TaskReason,
        summary: String? = nil,
        autoResumeQueued: Bool = false
    ) -> TaskCompleteResult? {
        guard let taskID = activeTaskID ?? taskStateMachine.activeTaskID else { return nil }
        let trimmedOverride = summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedReply = latestAssistantReply.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalSummary: String? = !trimmedOverride.isEmpty ? trimmedOverride : (!trimmedReply.isEmpty ? trimmedReply : nil)
        let result = try? taskStateMachine.completeTask(
            id: taskID,
            state: state,
            reason: reason,
            summary: finalSummary,
            autoResumeQueued: autoResumeQueued
        )
        latestAssistantReply = ""
        if let resumed = result?.resumedTask {
            lastResumedTaskInTurn = resumed
        }
        syncTaskStateToUI(resumedTask: result?.resumedTask)
        return result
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
        if let widthHook = captureFrameWithWidthHook {
            raw = await widthHook(fresh, resolvedMaxW)
        } else if let hook = captureFrameHook {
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
        if let roi = roiScreenRect, (captureFrameWithWidthHook != nil || captureFrameHook != nil) {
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
        if let hook = frontmostAppHook {
            return hook()
        }
        if let provider = frontmostAppProvider {
            let id = provider()
            return (id.name, id.bundleID, id.pid)
        }
        return AXInspector.shared.frontmostApp()
    }

    private func resolveActiveWindowFrame(pid: pid_t) -> CGRect? {
        if let hook = activeWindowHook {
            return hook(pid)
        }
        return AXInspector.shared.activeWindowFrame(pid: pid)
    }

    private func resolveWindowsList() -> [WindowEntry] {
        if let hook = listWindowsHook {
            return hook()
        }
        return AXInspector.shared.listWindows()
    }

    private func isPointInDock(_ screenPoint: CGPoint) -> Bool {
        if let hook = dockCheckHook {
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
            finalizeSessionRecorderIfNeeded(outcome: "disconnected")

        case .speechStarted:
            // Lock onsetAppPID and prewarm a single display frame at speech onset to prevent focus drift.
            transcriptBuffer = ""
            streamingBuffer = ""
            lastVoiceSpeechMs = nil
            telemetry.markSpeechStarted()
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
            let capturedSpeechMs = telemetry.consumeSpeechDurationMs()
            lastVoiceSpeechMs = capturedSpeechMs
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
                // Replaceable partial hypothesis / accumulated streaming delta:
                // update HUD caption & speculatively pre-warm a fresh frame if stale,
                // NEVER executing side-effectful desktop actions until `isFinal == true`.
                transcriptBuffer = text
                state.liveTranscript = text
                scheduleSpeculativePrewarmIfStale()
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
            telemetry.markClock(.feedback)

        case .assistantTextDelta(let delta):
            recordFirstTokenTimingIfNeeded()
            wireDidConsumeDeltaInResponse = true
            let commands = wireParser.feed(delta)
            if !commands.isEmpty {
                handleWireCommands(commands)
            }

        case .assistantTextDone(let full):
            // Never overwrite user-facing `streamingAnswer` with raw Skydive-Wire DSL lines.
            // Fallback only if a transport delivered `.assistantTextDone` without prior deltas.
            if !wireDidConsumeDeltaInResponse && !full.isEmpty {
                recordFirstTokenTimingIfNeeded()
                var fallbackCommands = wireParser.feed(full)
                fallbackCommands.append(contentsOf: wireParser.finish())
                if !fallbackCommands.isEmpty {
                    handleWireCommands(fallbackCommands)
                }
            }

        case .responseDone:
            responseInFlight = false
            telemetry.logWSEvent(direction: "recv", eventType: "response.done")

            let flushed = wireParser.finish()
            if !flushed.isEmpty {
                handleWireCommands(flushed)
            }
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
            completeActiveTask(state: .failed, reason: .error, summary: msg, autoResumeQueued: false)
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

    // MARK: - Skydive-Wire v1 streaming command dispatch & continuation

    private func handleWireCommands(_ commands: [SkydiveWireCommand]) {
        for command in commands {
            switch command {
            case .say(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                wireDidEmitSayInResponse = true
                if state.phase == .thinking || state.phase == .listening {
                    state.phase = .responding
                }
                let isFirst = streamingBuffer.isEmpty
                streamingBuffer = isFirst ? trimmed : "\(streamingBuffer)\n\(trimmed)"
                if isFirst {
                    telemetry.logAssistantFirstToken(trimmed)
                }
                state.streamingAnswer = streamingBuffer
                state.showAnswerPlatter = true

            case .done(let summary):
                if wireObservedInResponse {
                    wireDoneReceivedInResponse = false
                    wireIgnoredDoneAfterObservationCount += 1
                    var fields: [String: Any] = [
                        "observed_tools": wireObservedToolsInResponse.joined(separator: ",")
                    ]
                    if let summary = summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
                        fields["ignored_summary"] = String(summary.prefix(200))
                    }
                    telemetry.logEvent("wire.done_ignored_after_observation", fields: fields)
                    continue
                }
                if wireBatchFailedInResponse || wireBatchTruncatedInResponse || wireExecutedResults.contains(where: { !$0.ok }) {
                    wireDoneReceivedInResponse = false
                    wireIgnoredPrematureDoneCount += 1
                    var fields: [String: Any] = [
                        "failed_count": wireExecutedResults.filter { !$0.ok }.count,
                        "app_switched": wireAppSwitchedInResponse,
                        "batch_truncated": wireBatchTruncatedInResponse
                    ]
                    if let summary = summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
                        fields["ignored_summary"] = String(summary.prefix(200))
                    }
                    telemetry.logEvent("wire.done_ignored_after_batch_failure", fields: fields)
                    continue
                }
                wireDoneReceivedInResponse = true
                if let summary = summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
                    wireDoneSummaryInResponse = summary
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
                if wireFinalSummaryRequested && !(toolName == "style_answer" && verb == "say") {
                    telemetry.logEvent("wire.tool_ignored_in_final_summary", fields: [
                        "tool": toolName,
                        "detail": rawLine
                    ])
                    continue
                }
                if wireBatchFailedInResponse {
                    wireBatchTruncatedInResponse = true
                    let skippedSummary = encodeJSON([
                        "ok": false,
                        "skipped": true,
                        "reason": "skipped because prior command failed"
                    ])
                    wireExecutedResults.append(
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
                if wireAppSwitchedInResponse && Self.isCoordinateTargetingWireCommand(toolName: toolName, argumentsJSON: argsJSON) {
                    wireBatchTruncatedInResponse = true
                    let skippedSummary = encodeJSON([
                        "ok": false,
                        "skipped": true,
                        "reason": "dropped stale coordinate command batched after app/URL switch; inspect fresh screenshot first"
                    ])
                    wireExecutedResults.append(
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
                if Self.wireObservationTools.contains(toolName) {
                    wireObservedInResponse = true
                    if !wireObservedToolsInResponse.contains(toolName) {
                        wireObservedToolsInResponse.append(toolName)
                    }
                    if wireDoneReceivedInResponse {
                        wireDoneReceivedInResponse = false
                        wireIgnoredDoneAfterObservationCount += 1
                        telemetry.logEvent("wire.done_ignored_after_observation", fields: [
                            "observed_tools": wireObservedToolsInResponse.joined(separator: ","),
                            "order": "done_before_observation"
                        ])
                    }
                }
                wireCommandSeq += 1
                let callID = "wire_\(wireCommandSeq)"
                telemetry.logWSEvent(
                    direction: "recv",
                    eventType: "wire.command",
                    fields: ["detail": rawLine, "tool": toolName, "call_id": callID]
                )
                telemetry.markClock(.feedback)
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
        if wireObservedInResponse {
            return true
        }
        let hasFailureOrTruncation = wireBatchFailedInResponse
            || wireBatchTruncatedInResponse
            || wireExecutedResults.contains { !$0.ok }
        if hasFailureOrTruncation {
            if logTelemetry && wireDoneReceivedInResponse {
                wireIgnoredPrematureDoneCount += 1
                telemetry.logEvent("wire.done_ignored_after_batch_failure", fields: [
                    "failed_count": wireExecutedResults.filter { !$0.ok }.count,
                    "app_switched": wireAppSwitchedInResponse,
                    "batch_truncated": wireBatchTruncatedInResponse
                ])
            }
            return true
        }
        let isBareDone = wireDoneReceivedInResponse
            && !wireDidEmitSayInResponse
            && (wireDoneSummaryInResponse?.isEmpty ?? true)
            && !wireExecutedResults.contains { $0.toolName == "task_complete" }
        let ranInteractiveUIAction = wireExecutedResults.contains {
            Self.wireInteractiveUIActionTools.contains($0.toolName)
        }
        if isBareDone && ranInteractiveUIAction {
            if logTelemetry {
                wireIgnoredPrematureDoneCount += 1
                let actions = wireExecutedResults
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
        guard !wireExecutedResults.isEmpty, stepCount < maxToolSteps else { return false }
        if !wireDoneReceivedInResponse { return true }
        return shouldForceWireContinuationDespiteDone(logTelemetry: true)
    }

    private func handleWireTurnDidStopWithoutContinuation() {
        let hitMaxStepsWithoutDone = !wireExecutedResults.isEmpty
            && (!wireDoneReceivedInResponse || shouldForceWireContinuationDespiteDone(logTelemetry: false))
            && stepCount >= maxToolSteps
        if hitMaxStepsWithoutDone && !wireFinalSummaryRequested {
            wireFinalSummaryRequested = true
            telemetry.logEvent("wire.max_tool_steps_reached", fields: [
                "step_count": stepCount,
                "max_tool_steps": maxToolSteps,
                "wrap_up_summary_requested": true
            ])
            dispatchWireFinalSummaryContinuation(epoch: turnEpoch)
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
        if showStaticMaxStepsNotice {
            state.statusText = "已达步数上限"
        }
    }

    private func dispatchWireFinalSummaryContinuation(epoch: UInt64) {
        let resultsSnapshot = wireExecutedResults
        let batchScreenshots = wireBatchScreenshots
        let recalledSnapshot = wireRecalledAttachments
        let skipFallback = wireSkipFallbackScreenshot
        resetWireResponseState()
        streamingBuffer = ""
        state.statusText = "整理总结中…"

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
                recalledOnly: recalledOnly
            )
            let wrapUpDirective = #"[Step budget reached] Do NOT emit any more action commands. Immediately summarize everything you have observed so far for the user using say "..." (with \n and - bullets for lists) followed by done."#
            let payload = "\(resultsBlock)\n\(wrapUpDirective)"

            self.beginProtocolTurnTiming()
            self.responseInFlight = true
            do {
                try await self.realtime.sendUserText(payload, attachedImages: attachments, triggerResponse: true)
            } catch {
                guard self.turnEpoch == epoch else { return }
                self.responseInFlight = false
                self.wireFinalSummaryRequested = false
                self.telemetry.logError(error.localizedDescription, context: "wireFinalSummaryContinuation")
                if self.streamingBuffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let notice = "已达到本轮最大操作步数（\(self.maxToolSteps) 步），已暂停等待你的下一步指示。"
                    self.streamingBuffer = notice
                    self.state.streamingAnswer = notice
                    self.state.showAnswerPlatter = true
                    self.state.statusText = "已达步数上限"
                }
                self.finishTurnIfAwaiting(reply: self.streamingBuffer, error: error.localizedDescription)
            }
        }
    }

    private func dispatchWireContinuation(epoch: UInt64) {
        let resultsSnapshot = wireExecutedResults
        let batchScreenshots = wireBatchScreenshots
        let recalledSnapshot = wireRecalledAttachments
        let skipFallback = wireSkipFallbackScreenshot
        resetWireResponseState()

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

            let payload = SkydiveWire.formatWireResultsMessage(
                results: resultsSnapshot.map { ($0.rawLine, $0.toolName, $0.ok, $0.summaryJSON) },
                hasScreenshot: !attachments.isEmpty,
                screenshotCaption: attachments.count == 1 ? attachments[0].caption : nil,
                screenshotCount: attachments.count,
                recalledOnly: recalledOnly
            )
            self.beginProtocolTurnTiming()
            self.responseInFlight = true
            do {
                try await self.realtime.sendUserText(payload, attachedImages: attachments, triggerResponse: true)
            } catch {
                guard self.turnEpoch == epoch else { return }
                self.responseInFlight = false
                self.telemetry.logError(error.localizedDescription, context: "wireContinuation")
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

    private func handleResponsesVoiceFinalTranscript(_ rawText: String) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let capturedSpeechMs = lastVoiceSpeechMs
        lastVoiceSpeechMs = nil

        let capturedOnset = pendingResponsesVoiceOnset ?? speechOnsetSnapshot
        let pendingOnsetTask = pendingResponsesVoiceOnsetTask ?? speechOnsetTask
        let pendingSpeculative = speculativePrewarmTask
        let endpointTs = pendingResponsesVoiceEndpointTimestamp ?? CFAbsoluteTimeGetCurrent()
        let measuredEndpointMs = pendingResponsesVoiceEndpointLatencyMs

        pendingResponsesVoiceOnset = nil
        pendingResponsesVoiceOnsetTask = nil
        pendingResponsesVoiceEndpointTimestamp = nil
        pendingResponsesVoiceEndpointLatencyMs = nil
        speechOnsetSnapshot = nil
        speechOnsetTask = nil
        speculativePrewarmTask = nil

        guard !trimmed.isEmpty else {
            state.liveTranscript = ""
            state.phase = isVoiceLiveActive ? (state.isMuted ? .muted : .listening) : .idle
            state.statusText = isVoiceLiveActive ? (state.isMuted ? "已静音" : "正在聆听…") : "就绪"
            return
        }

        transcriptBuffer = trimmed
        state.liveTranscript = ""
        state.lastUserPrompt = trimmed

        let wasMidExecution = responseInFlight || toolRunnerTask != nil || !pendingToolQueue.isEmpty || !wireExecutedResults.isEmpty
        let executedSnapshot = wasMidExecution ? wireExecutedResults : []
        let skippedCommands = wasMidExecution ? pendingToolQueue.compactMap { $0.rawWireLine ?? $0.name } : []
        if wasMidExecution {
            pendingOnsetTask?.cancel()
            pendingSpeculative?.cancel()
        }

        actionGate.resetEmergencyStop()
        cancelExecutionTasks(preserveSpeechOnset: true)
        let epoch = turnEpoch
        activeTurnAwaitingCompletion = true
        turnToolExecutionIndex = 0
        stepCount = 0
        wireFinalSummaryRequested = false
        streamingBuffer = ""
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

            let awaitedOnsetFrame: CapturedFrame? = wasMidExecution ? nil : await pendingOnsetTask?.value
            let awaitedSpeculativeFrame: CapturedFrame? = wasMidExecution ? nil : await pendingSpeculative?.value
            guard !Task.isCancelled, self.turnEpoch == epoch else { return }

            let targetApp: AppIdentity
            if !wasMidExecution, let onset = capturedOnset, onset.onsetAppPID > 0 {
                targetApp = onset.appIdentity
            } else {
                targetApp = self.currentFrontmostApp()
            }

            // Attach fresh/pre-warmed screenshot + user text to ResponsesClient.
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
                if wasMidExecution {
                    frame = await self.captureScreen(fresh: true)
                } else {
                    let now = CFAbsoluteTimeGetCurrent()
                    let candidates: [CapturedFrame?] = [
                        self.prewarmedFrame,
                        awaitedSpeculativeFrame,
                        capturedOnset?.prewarmedFrame,
                        awaitedOnsetFrame,
                        self.latestFrame
                    ]
                    let freshCached = candidates.compactMap { $0 }.first { (now - $0.capturedAt) < 3.0 }
                    if let freshCached {
                        frame = freshCached
                    } else {
                        frame = await self.captureScreen(fresh: false)
                    }
                }
                guard !Task.isCancelled, self.turnEpoch == epoch else { return }

                self.setLatestFrame(frame)
                self.prewarmedFrame = nil
                self.turnDefaultTargetApp = targetApp

                self.telemetry.newTurn(source: "voice", prompt: trimmed, frontmostApp: targetApp.name)
                self.hasActiveTurn = true
                if let measuredEndpointMs {
                    self.telemetry.markClock(
                        .endpoint,
                        at: endpointTs,
                        explicitMs: measuredEndpointMs
                    )
                } else {
                    self.telemetry.setClockOrigin(at: endpointTs)
                }
                self.telemetry.logUserInput(source: "voice", text: trimmed, isFinal: true, speechMs: capturedSpeechMs)
                if let jpeg = frame?.jpegData {
                    _ = self.telemetry.saveScreenshot(jpeg, step: 0, action: "input")
                }

                let promptContext: String
                if wasMidExecution,
                   let existingActive = self.taskStateMachine.snapshot().activeTask,
                   !TaskStateMachine.isExplicitCancellationRequest(trimmed) {
                    // Keep the active task intact across mid-execution steering instead of stacking
                    // a duplicate preempted task; cloud gpt-4.1 decides whether to continue/redirect/stop.
                    self.turnOwnedTaskID = existingActive.id
                    self.latestAssistantReply = ""
                    self.taskToolsInvokedInTurn = false
                    self.preserveOpenTasksOnResponseDone = false
                    self.lastResumedTaskInTurn = nil
                    self.syncTaskStateToUI()
                    promptContext = await self.buildPromptContext()
                } else {
                    let (_, ctx) = await self.startNewTask(
                        request: trimmed,
                        source: .voice,
                        frontmostApp: targetApp.name
                    )
                    promptContext = ctx
                }
                guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                let overlayContext = self.buildVisibleOverlayContext()
                let baseEnriched = Self.formatEnrichedUserMessage(
                    prompt: trimmed,
                    app: targetApp,
                    memoryContext: promptContext,
                    overlayContext: overlayContext
                )
                let enriched = wasMidExecution
                    ? "\(Self.formatMidExecutionPrefix(executed: executedSnapshot, skippedCommands: skippedCommands))\n\(baseEnriched)"
                    : baseEnriched
                self.responseInFlight = true
                self.beginProtocolTurnTiming()
                if let jpeg = frame?.jpegData, !jpeg.isEmpty {
                    self.telemetry.recordFrameToModel()
                    let entry = self.archiveOutboundFrame(
                        jpegData: jpeg,
                        app: targetApp.name,
                        pid: targetApp.pid,
                        action: "voice_input",
                        hint: trimmed
                    )
                    let attachment = ScreenImageAttachment(jpegData: jpeg, pruneMarker: entry?.pruneMarker)
                    try await self.realtime.sendUserText(enriched, attachedImages: [attachment], triggerResponse: true)
                } else {
                    try await self.realtime.sendUserText(enriched, attachedImages: [], triggerResponse: true)
                }
            } catch {
                guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                self.responseInFlight = false
                self.completeActiveTask(state: .failed, reason: .error, summary: error.localizedDescription, autoResumeQueued: false)
                self.state.phase = self.isVoiceLiveActive ? (self.state.isMuted ? .muted : .listening) : .idle
                self.state.lastError = error.localizedDescription
                self.state.statusText = "请求失败"
                self.state.streamingAnswer = "连接云端引擎失败：\(error.localizedDescription)"
                self.telemetry.logError(error.localizedDescription, context: "responsesVoiceFinalTranscript")
                if self.hasActiveTurn {
                    self.telemetry.finishTurn(status: "error", error: error.localizedDescription)
                    self.hasActiveTurn = false
                }
                self.finishTurnIfAwaiting(reply: self.streamingBuffer, error: error.localizedDescription)
            }
        }
    }

    private func recordCleanAssistantReply(_ full: String) {
        let trimmed = full.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        latestAssistantReply = trimmed
        state.appendNote(user: state.lastUserPrompt, assistant: trimmed)
        telemetry.logAssistantReply(trimmed)

        if !taskToolsInvokedInTurn,
           !preserveOpenTasksOnResponseDone,
           let taskID = activeTaskID,
           turnOwnedTaskID == nil || turnOwnedTaskID == taskID {
            _ = try? taskStore.updateTask(id: taskID, summary: trimmed)
        }
    }

    private func finalizeCompletedTurn() {
        if hasActiveTurn {
            telemetry.finishTurn(status: "completed")
            hasActiveTurn = false
        }
        if let recorder = activeSessionRecorder {
            state.lastSessionReportURL = recorder.writeSummaryAndReport(outcome: "active").reportURL
        }
        var resumedForUI = lastResumedTaskInTurn
        if !taskToolsInvokedInTurn && !preserveOpenTasksOnResponseDone {
            if let ownedID = turnOwnedTaskID,
               let owned = try? taskStore.getTask(id: ownedID),
               owned.state == .active {
                let res = completeActiveTask(state: .done, reason: .success, autoResumeQueued: true)
                if let r = res?.resumedTask {
                    resumedForUI = r
                }
            } else if turnOwnedTaskID == nil, activeTaskID != nil {
                let res = completeActiveTask(state: .done, reason: .success, autoResumeQueued: true)
                if let r = res?.resumedTask {
                    resumedForUI = r
                }
            } else {
                syncTaskStateToUI(resumedTask: resumedForUI)
            }
        } else {
            syncTaskStateToUI(resumedTask: resumedForUI)
        }
        turnOwnedTaskID = nil
        taskToolsInvokedInTurn = false
        preserveOpenTasksOnResponseDone = false
        lastResumedTaskInTurn = nil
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
            if let resumed = resumedForUI {
                state.statusText = "已恢复任务 #\(resumed.id)"
            } else {
                state.statusText = "完成"
            }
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
            await executeToolCall(item, epoch: epoch)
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

    /// Post-action L0 settle detection wired directly to `FrameMotionDetector` + `AdaptiveSettleTracker`.
    private func capturePostActionFrame(
        beforeThumbnail: [UInt8]?,
        timeoutMs: Int = 900,
        escalateHighDetailOnNoChange: Bool = false
    ) async -> (changed: Bool, jpeg: Data?) {
        let hasTestCaptureHook = (captureFrameHook != nil || captureFrameWithWidthHook != nil)
        let changed: Bool
        if let hook = lumaChangedHook {
            changed = await hook()
        } else if let thumb = beforeThumbnail, !hasTestCaptureHook {
            let beforeFP = motionDetector.fingerprint(fromLuma: thumb, width: 32, height: 20)
            let detector = motionDetector
            let settle = await settleTracker.waitUntilSettled(
                before: beforeFP,
                timeoutMs: timeoutMs
            ) {
                guard let liveThumb = await ScreenCaptureManager.shared.quickThumbnail() else {
                    return nil
                }
                return detector.fingerprint(fromLuma: liveThumb, width: 32, height: 20)
            }
            changed = settle.screenChanged
        } else {
            try? await Task.sleep(nanoseconds: 120_000_000)
            changed = true
        }
        if Task.isCancelled { return (changed, nil) }
        let targetMaxWidth: Int? = (escalateHighDetailOnNoChange && !changed)
            ? ScreenCaptureManager.highDetailMaxWidth
            : nil
        let targetQuality: CGFloat? = (escalateHighDetailOnNoChange && !changed)
            ? CaptureQualityMode.highDetail.jpegQuality
            : nil
        if let after = await captureScreen(fresh: true, maxWidth: targetMaxWidth, jpegQuality: targetQuality) {
            setLatestFrame(after)
            return (changed, after.jpegData)
        }
        return (changed, nil)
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
        return CoordinateResolver.resolve(spec, in: space, currentCursor: DesktopActions.currentCursor())
    }

    // MARK: - Native tool execution

    private func executeToolCall(_ call: PendingToolCall, epoch: UInt64) async {
        let t0 = CFAbsoluteTimeGetCurrent()
        let callID = call.callID
        let name = call.name
        let argsJSON = call.argumentsJSON

        stepCount += 1
        if stepCount > maxToolSteps {
            let err = encodeJSON(["ok": false, "error": "达到单回合最大操作步数 (\(maxToolSteps))"])
            telemetry.logToolCall(name: name, ms: 0, ok: false, error: "max_tool_steps")
            wireExecutedResults.append(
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
        state.phase = .working
        state.statusText = toolStatusLabel(name, args: args)

        let beforeFrontName = resolveFrontmostApp().name
        let beforeAppForLog = beforeFrontName

        let guardObj = InterruptGuard(escapeDetector: actionGate.escapeDetector)
        var attachedJPEG: Data? = nil
        var attachedCaption: String? = nil
        var resultDict: [String: Any] = ["ok": true]
        var logSource: String? = nil
        var logX: Double? = nil
        var logY: Double? = nil
        var logImgX: Int? = nil
        var logImgY: Int? = nil
        var logImgW: Int? = nil
        var logImgH: Int? = nil
        var logScreenChanged: Bool? = nil
        var logTarget: String? = (args["element_id"] as? Int).map { "#\($0)" }
        var preFrameRelPath: String? = nil
        var postFrameRelPath: String? = nil

        let isMutatingAction = Self.isDesktopActionTool(name, args: args)
        if isMutatingAction && name != "click", let preJPEG = latestFrame?.jpegData {
            preFrameRelPath = activeSessionRecorder?.saveStepFrame(
                step: currentStep,
                phase: .pre,
                jpegData: preJPEG,
                action: name
            )?.relativePath
        }

        if Self.wireObservationTools.contains(name) {
            wireObservedInResponse = true
            if !wireObservedToolsInResponse.contains(name) {
                wireObservedToolsInResponse.append(name)
            }
            if wireDoneReceivedInResponse {
                wireDoneReceivedInResponse = false
                wireIgnoredDoneAfterObservationCount += 1
                telemetry.logEvent("wire.done_ignored_after_observation", fields: [
                    "observed_tools": wireObservedToolsInResponse.joined(separator: ","),
                    "order": "execution_guard"
                ])
            }
        }

        if let hook = testToolHook, let custom = await hook(name, args) {
            if isMutatingAction {
                telemetry.markClock(.action)
            }
            if name == "click" || name == "drag" || name == "highlight" {
                let hx = (custom["screen_x"] as? NSNumber)?.doubleValue ?? (args["x"] as? NSNumber)?.doubleValue
                let hy = (custom["screen_y"] as? NSNumber)?.doubleValue ?? (args["y"] as? NSNumber)?.doubleValue
                telemetry.logPointer(kind: name == "highlight" ? "highlight" : "cursor", x: hx, y: hy, label: logTarget ?? name)
                if name == "click", let preJPEG = latestFrame?.jpegData {
                    preFrameRelPath = activeSessionRecorder?.saveStepFrame(
                        step: currentStep,
                        phase: .pre,
                        jpegData: preJPEG,
                        action: name,
                        clickX: hx.map { Int(round($0)) },
                        clickY: hy.map { Int(round($0)) },
                        imageWidth: latestFrame?.geometry.imageWidth,
                        imageHeight: latestFrame?.geometry.imageHeight
                    )?.relativePath
                }
            }
            if let sc = custom["screen_changed"] as? Bool {
                logScreenChanged = sc
                if let postJPEG = latestFrame?.jpegData {
                    postFrameRelPath = activeSessionRecorder?.saveStepFrame(
                        step: currentStep,
                        phase: .post,
                        jpegData: postJPEG,
                        action: name
                    )?.relativePath
                }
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
                wireSkipFallbackScreenshot = true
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
                        wireRecalledAttachments.append(item.attachment)
                    }
                    if !loaded.isEmpty {
                        telemetry.recordFrameToModel()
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

            case "inspect_ui":
                let limit = (args["limit"] as? Int) ?? 60
                let requestedApp = (args["app"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let modeRaw = ((args["mode"] as? String) ?? "auto")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                let mode = InspectUIMode(rawValue: modeRaw) ?? .auto
                let front = currentFrontmostApp()
                let resolvedPID: pid_t
                let inspectedAppName: String
                if let requestedApp, !requestedApp.isEmpty,
                   let running = DesktopActions.findRunningRegularApp(named: requestedApp) {
                    resolvedPID = running.processIdentifier
                    inspectedAppName = running.localizedName ?? requestedApp
                } else {
                    resolvedPID = front.pid
                    inspectedAppName = front.name
                }
                let frame = await captureScreen(fresh: true)
                if let frame { setLatestFrame(frame, isROI: false) }
                let displayRect = frame?.geometry.screenRect
                let frameGen = frame?.frameGeneration ?? actionGate.currentGeneration
                let maxEls = max(20, min(180, limit))
                let elements: [UIElementInfo]
                if let hook = inspectUIHook {
                    elements = await hook(resolvedPID, displayRect, maxEls)
                    AXInspector.shared.storeCachedElements(elements, pid: resolvedPID, frameGeneration: frameGen)
                } else {
                    elements = await DesktopActions.performOffMain {
                        AXInspector.shared.inspectUI(
                            pid: resolvedPID,
                            displayRect: displayRect,
                            maxElements: maxEls,
                            frameGeneration: frameGen
                        )
                    }
                }
                let rendered = AXInspector.shared.diffEngine.recordAndRender(
                    pid: resolvedPID,
                    elements: elements,
                    mode: mode,
                    limit: limit
                )
                let res: [String: Any] = [
                    "ok": true,
                    "frontmost_app": inspectedAppName,
                    "frame_generation": frameGen,
                    "count": elements.count,
                    "format": rendered.format,
                    "added_count": rendered.addedCount,
                    "changed_count": rendered.changedCount,
                    "removed_count": rendered.removedCount,
                    "elements": rendered.text
                ]
                resultDict = res

            case "click":
                let elID = args["element_id"] as? Int
                let button = (args["button"] as? String) ?? "left"
                let count = (args["count"] as? Int) ?? 1
                let mods = (args["modifiers"] as? [String]) ?? []

                guard let frame = await ensureFrame() else {
                    resultDict = ["ok": false, "error": "无可用屏幕帧"]
                    break
                }

                let liveWindowSnap: WindowSnapshot? = clickActionHook == nil
                    ? await DesktopActions.performOffMain { ActionGate.captureActiveWindowSnapshot() }
                    : nil
                let frameCheck = actionGate.validateFrame(
                    frame,
                    currentWindow: liveWindowSnap,
                    allowWindowChange: false
                )
                if case .blocked(let reason, let message) = frameCheck {
                    if let fresh = await captureScreen(fresh: true, maxWidth: ScreenCaptureManager.highDetailMaxWidth) {
                        setLatestFrame(fresh)
                        attachedJPEG = fresh.jpegData
                    }
                    resultDict = [
                        "ok": false,
                        "blocked": true,
                        "reason": reason.rawValue,
                        "error": message,
                        "frame_generation": actionGate.currentGeneration
                    ]
                    break
                }

                let front = currentFrontmostApp()
                let beforeApp = front.name
                let activeWinFrame = resolveActiveWindowFrame(pid: front.pid)

                var resolvedPoint: CGPoint? = nil
                var resolvedSource = "coords"
                if let elID, let cached = AXInspector.shared.cachedElement(byID: elID) {
                    resolvedPoint = CGPoint(x: cached.frame.midX, y: cached.frame.midY)
                    resolvedSource = "ax_id"
                    logTarget = "#\(elID)"
                } else if let coordPt = resolveCoordinatePoint(args: args, frame: frame) {
                    resolvedPoint = coordPt
                    resolvedSource = "coords"
                }

                guard let screenPoint = resolvedPoint else {
                    resultDict = ["ok": false, "error": "请提供有效的坐标 (x, y) 或 inspect_ui 返回的 element_id"]
                    break
                }

                if Task.isCancelled || self.turnEpoch != epoch { return }
                logSource = resolvedSource
                logX = screenPoint.x
                logY = screenPoint.y
                let imgPt = frame.geometry.toImage(screenX: screenPoint.x, screenY: screenPoint.y)
                logImgX = Int(round(imgPt.x))
                logImgY = Int(round(imgPt.y))
                logImgW = frame.geometry.imageWidth
                logImgH = frame.geometry.imageHeight

                preFrameRelPath = activeSessionRecorder?.saveStepFrame(
                    step: currentStep,
                    phase: .pre,
                    jpegData: frame.jpegData,
                    action: name,
                    clickX: logImgX,
                    clickY: logImgY,
                    imageWidth: logImgW,
                    imageHeight: logImgH
                )?.relativePath

                // Hard guard BEFORE posting any mouse event: block accidental macOS Dock clicks
                // unless the caller explicitly targeted macOS Dock / system chrome.
                let clickContextLabel = (args["label"] as? String) ?? (args["target"] as? String) ?? ""
                if isPointInDock(screenPoint) && !ActionGate.targetsSystemChrome(clickContextLabel) {
                    attachedJPEG = frame.jpegData
                    logScreenChanged = false
                    let sx = Int(round(screenPoint.x))
                    let sy = Int(round(screenPoint.y))
                    telemetry.logDockIntercept(
                        target: elID.map { "#\($0)" } ?? "click",
                        blockedCount: 1,
                        chosenInActiveWindow: false,
                        x: screenPoint.x,
                        y: screenPoint.y,
                        reason: "hard_dock_click_blocked",
                        frontmostApp: beforeApp
                    )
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
                let landedDesc: String
                let nextGen: UInt64
                let clickLabel = elID.map { "#\($0)" } ?? "点击"
                telemetry.logPointer(
                    kind: "cursor",
                    x: screenPoint.x,
                    y: screenPoint.y,
                    label: clickLabel
                )
                if let clickHook = clickActionHook {
                    if let landedHook = landedElementHook {
                        landedDesc = landedHook(screenPoint) ?? ""
                    } else {
                        landedDesc = ""
                    }
                    telemetry.markClock(.action)
                    await clickHook(screenPoint, button, count, mods)
                    nextGen = actionGate.advanceGeneration(reason: "click")
                } else {
                    let savedCursor = DesktopActions.currentCursor()
                    state.agentCursorVisible = true
                    state.agentActionLabel = clickLabel
                    state.agentCursorTarget = screenPoint
                    try? await Task.sleep(nanoseconds: Self.preClickCursorSleepNs)

                    if Task.isCancelled || self.turnEpoch != epoch { return }
                    if guardObj.checkInterrupted() {
                        _ = actionGate.inputTracker.releaseAllHeldInputsAtomically()
                        resultDict = [
                            "ok": false,
                            "interrupted": true,
                            "reason": guardObj.interruptReason ?? "用户打断操作"
                        ]
                        break
                    }

                    await enforceExternalAppFocusBeforeMutation()

                    // Final ~1ms pre-click verification: confirm AX element at (x, y) belongs to target PID
                    let hitCheck: ActionGateDecision
                    if let gateHook = clickTargetGateHook {
                        hitCheck = gateHook(screenPoint, front.pid, nil, false)
                    } else {
                        hitCheck = await DesktopActions.performOffMain { [actionGate = self.actionGate] in
                            actionGate.verifyClickTarget(
                                at: screenPoint,
                                expectedPID: front.pid,
                                targetDescription: nil,
                                allowSystemChrome: false
                            )
                        }
                    }
                    if case .blocked(let reason, let message) = hitCheck {
                        if let fresh = await captureScreen(fresh: true, maxWidth: ScreenCaptureManager.highDetailMaxWidth) {
                            setLatestFrame(fresh)
                            attachedJPEG = fresh.jpegData
                        }
                        resultDict = [
                            "ok": false,
                            "blocked": true,
                            "reason": reason.rawValue,
                            "error": message,
                            "frontmost_app": currentFrontmostApp().name
                        ]
                        break
                    }

                    state.triggerClickRipple(at: screenPoint)
                    GlassChimes.shared.play(.click)
                    if let landedHook = landedElementHook {
                        landedDesc = landedHook(screenPoint) ?? ""
                    } else {
                        landedDesc = await DesktopActions.performOffMain {
                            AXInspector.shared.landedElementSummary(at: screenPoint)
                        } ?? ""
                    }
                    telemetry.markClock(.action)
                    let clickedOK = await DesktopActions.clickAsync(
                        at: screenPoint,
                        button: button,
                        count: count,
                        modifiers: mods,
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
                    await DesktopActions.restoreCursorAsync(savedCursor)
                    nextGen = actionGate.advanceGeneration(reason: "click")
                }

                let (changed, postJPEG) = await capturePostActionFrame(
                    beforeThumbnail: beforeThumb,
                    timeoutMs: 750,
                    escalateHighDetailOnNoChange: true
                )
                let (outboundPostJPEG, pointerMarkerHint) = Self.prepareOutboundPointerMarker(
                    postFrame: latestFrame,
                    postJPEG: postJPEG,
                    screenPoint: screenPoint,
                    enabled: config.pointerMarkerEnabled
                )
                if pointerMarkerHint != nil {
                    lastOutboundAnnotatedJPEG = outboundPostJPEG
                }
                attachedJPEG = outboundPostJPEG
                logScreenChanged = changed
                if let postJPEG {
                    postFrameRelPath = activeSessionRecorder?.saveStepFrame(
                        step: currentStep,
                        phase: .post,
                        jpegData: postJPEG,
                        action: name
                    )?.relativePath
                }

                let afterFront = currentFrontmostApp()
                let afterApp = afterFront.name
                let normalizedY = imgPt.y / Double(max(1, frame.geometry.imageHeight))
                var outcome = Self.evaluateClickOutcome(
                    source: resolvedSource,
                    screenPoint: screenPoint,
                    normalizedY: normalizedY,
                    landedOn: landedDesc,
                    screenChanged: changed,
                    beforeApp: beforeApp,
                    afterApp: afterApp,
                    target: nil
                )
                outcome["frame_generation"] = nextGen
                if let pointerMarkerHint {
                    outcome["pointer_marker"] = pointerMarkerHint
                }
                let popoverExcerpt: String?
                if let hook = popoverExcerptHook {
                    popoverExcerpt = hook(screenPoint, afterFront.pid)
                } else if clickActionHook == nil && changed {
                    let targetPID = afterFront.pid
                    popoverExcerpt = await DesktopActions.performOffMain {
                        AXInspector.shared.popoverOrDialogTextExcerpt(near: screenPoint, pid: targetPID)
                    }
                } else {
                    popoverExcerpt = nil
                }
                if let excerpt = popoverExcerpt?.trimmingCharacters(in: .whitespacesAndNewlines), !excerpt.isEmpty {
                    outcome["popover_text"] = excerpt
                }
                let unexpectedSwitch = (outcome["app_switched_unexpectedly"] as? Bool) ?? false
                telemetry.logFocusCheck(
                    beforeApp: beforeApp,
                    afterApp: afterApp,
                    unexpectedSwitch: unexpectedSwitch,
                    dockStrip: normalizedY > 0.88,
                    target: logTarget,
                    x: screenPoint.x,
                    y: screenPoint.y
                )
                if unexpectedSwitch && normalizedY > 0.88 {
                    telemetry.logDockIntercept(
                        target: logTarget ?? "click",
                        blockedCount: 1,
                        chosenInActiveWindow: false,
                        x: screenPoint.x,
                        y: screenPoint.y,
                        reason: "unexpected_app_switch_in_dock_strip",
                        frontmostApp: beforeApp
                    )
                }
                resultDict = outcome

            case "hover":
                if guardObj.checkInterrupted() {
                    _ = actionGate.inputTracker.releaseAllHeldInputsAtomically()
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
                let beforeThumb = frame.thumbnail
                var screenPoint: CGPoint?
                var resolvedSource = "coords"
                if let eid = args["element_id"] as? Int {
                    if let cached = AXInspector.shared.cachedElement(byID: eid) {
                        screenPoint = CGPoint(x: cached.frame.midX, y: cached.frame.midY)
                        resolvedSource = "ax_id"
                    } else {
                        resultDict = ["ok": false, "error": "未找到元素 #\(eid)，请先 inspect_ui"]
                        break
                    }
                } else if let coordPt = resolveCoordinatePoint(args: args, frame: frame) {
                    screenPoint = coordPt
                }
                guard let pt = screenPoint else {
                    resultDict = ["ok": false, "error": "hover 需要有效坐标 (x, y) 或 element_id"]
                    break
                }
                logX = pt.x
                logY = pt.y
                logSource = resolvedSource
                telemetry.markClock(.action)
                if let hook = hoverActionHook {
                    await hook(pt)
                } else {
                    let movedOK = await DesktopActions.moveAsync(to: pt, guard: guardObj)
                    if !movedOK {
                        resultDict = [
                            "ok": false,
                            "interrupted": true,
                            "reason": guardObj.interruptReason ?? "用户打断操作"
                        ]
                        break
                    }
                }
                let (changed, postJPEG) = await capturePostActionFrame(
                    beforeThumbnail: beforeThumb,
                    timeoutMs: 500
                )
                attachedJPEG = postJPEG
                logScreenChanged = changed
                if let postJPEG {
                    postFrameRelPath = activeSessionRecorder?.saveStepFrame(
                        step: currentStep,
                        phase: .post,
                        jpegData: postJPEG,
                        action: name
                    )?.relativePath
                }
                resultDict = [
                    "ok": true,
                    "x": Int(pt.x.rounded()),
                    "y": Int(pt.y.rounded()),
                    "source": resolvedSource,
                    "screen_changed": changed,
                    "frame_generation": actionGate.currentGeneration
                ]

            case "read_clipboard":
                let text = readClipboardHook?() ?? DesktopActions.readClipboardString()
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
                if let hook = writeClipboardHook {
                    hook(text)
                } else {
                    _ = DesktopActions.setClipboardString(text)
                }
                resultDict = [
                    "ok": true,
                    "length": text.count
                ]

            case "type_text":
                let text = (args["text"] as? String) ?? ""
                let submit = (args["submit"] as? Bool) ?? false
                if guardObj.checkInterrupted() {
                    _ = actionGate.inputTracker.releaseAllHeldInputsAtomically()
                    resultDict = [
                        "ok": false,
                        "interrupted": true,
                        "reason": guardObj.interruptReason ?? "用户打断操作"
                    ]
                    break
                }

                await enforceExternalAppFocusBeforeMutation()

                let front = currentFrontmostApp()
                // Pre-typing focused control hard check (editable control required; password fields unconditionally blocked)
                let focusCheck: ActionGateDecision
                if let gateHook = textInputGateHook {
                    focusCheck = gateHook(front.pid > 0 ? front.pid : nil)
                } else if typeTextActionHook != nil {
                    focusCheck = .allowed
                } else {
                    focusCheck = await DesktopActions.performOffMain { [actionGate = self.actionGate] in
                        actionGate.verifyTextInputTarget(expectedPID: front.pid > 0 ? front.pid : nil)
                    }
                }
                if case .blocked(let reason, let message) = focusCheck {
                    resultDict = [
                        "ok": false,
                        "blocked": true,
                        "reason": reason.rawValue,
                        "error": message,
                        "frontmost_app": front.name
                    ]
                } else {
                    let beforeThumb = latestFrame?.thumbnail
                    telemetry.markClock(.action)
                    let typedOK: Bool
                    if let hook = typeTextActionHook {
                        typedOK = await hook(text, submit)
                    } else {
                        typedOK = await DesktopActions.typeTextAsync(text, submit: submit, guard: guardObj)
                    }
                    if !typedOK {
                        _ = actionGate.inputTracker.releaseAllHeldInputsAtomically()
                        resultDict = [
                            "ok": false,
                            "interrupted": true,
                            "reason": guardObj.interruptReason ?? "用户打断操作"
                        ]
                        break
                    }
                    AXInspector.shared.invalidateCache()
                    let nextGen = actionGate.advanceGeneration(reason: "type_text")
                    let (changed, postJPEG) = await capturePostActionFrame(beforeThumbnail: beforeThumb, timeoutMs: 600)
                    attachedJPEG = postJPEG
                    logScreenChanged = changed
                    if let postJPEG {
                        postFrameRelPath = activeSessionRecorder?.saveStepFrame(step: currentStep, phase: .post, jpegData: postJPEG, action: name)?.relativePath
                    }
                    resultDict = [
                        "ok": true,
                        "typed_chars": text.count,
                        "submitted": submit,
                        "screen_changed": changed,
                        "frame_generation": nextGen,
                        "frontmost_app": currentFrontmostApp().name
                    ]
                }

            case "press_keys":
                let keys = (args["keys"] as? String) ?? ""
                let rep = (args["repeat"] as? Int) ?? 1
                if guardObj.checkInterrupted() {
                    _ = actionGate.inputTracker.releaseAllHeldInputsAtomically()
                    resultDict = [
                        "ok": false,
                        "interrupted": true,
                        "reason": guardObj.interruptReason ?? "用户打断操作"
                    ]
                    break
                }
                await enforceExternalAppFocusBeforeMutation()
                let beforeThumb = latestFrame?.thumbnail
                telemetry.markClock(.action)
                let pressedOK: Bool
                if let hook = pressKeysActionHook {
                    pressedOK = await hook(keys, rep)
                } else {
                    pressedOK = await DesktopActions.pressKeysAsync(keys, repeatCount: rep, guard: guardObj)
                }
                if !pressedOK {
                    _ = actionGate.inputTracker.releaseAllHeldInputsAtomically()
                    resultDict = [
                        "ok": false,
                        "interrupted": true,
                        "reason": guardObj.interruptReason ?? "用户打断操作"
                    ]
                    break
                }
                AXInspector.shared.invalidateCache()
                let nextGen = actionGate.advanceGeneration(reason: "press_keys")
                let (changed, postJPEG) = await capturePostActionFrame(beforeThumbnail: beforeThumb, timeoutMs: 650)
                attachedJPEG = postJPEG
                logScreenChanged = changed
                if let postJPEG {
                    postFrameRelPath = activeSessionRecorder?.saveStepFrame(step: currentStep, phase: .post, jpegData: postJPEG, action: name)?.relativePath
                }
                resultDict = [
                    "ok": true,
                    "keys": keys,
                    "screen_changed": changed,
                    "frame_generation": nextGen,
                    "frontmost_app": currentFrontmostApp().name
                ]

            case "scroll":
                let dy = (args["dy"] as? Int) ?? 320
                let dx = (args["dx"] as? Int) ?? 0
                await enforceExternalAppFocusBeforeMutation()
                let beforeThumb = latestFrame?.thumbnail
                var pt: CGPoint? = nil
                if args["x"] != nil, args["y"] != nil, let frame = await ensureFrame() {
                    pt = resolveCoordinatePoint(args: args, frame: frame)
                }
                telemetry.markClock(.action)
                if let hook = scrollActionHook {
                    await hook(pt, dx, dy)
                } else {
                    await DesktopActions.scrollAsync(at: pt, dx: dx, dy: dy, guard: guardObj)
                }
                let nextGen = actionGate.advanceGeneration(reason: "scroll")
                let (changed, postJPEG) = await capturePostActionFrame(beforeThumbnail: beforeThumb, timeoutMs: 550)
                attachedJPEG = postJPEG
                logScreenChanged = changed
                if let postJPEG {
                    postFrameRelPath = activeSessionRecorder?.saveStepFrame(step: currentStep, phase: .post, jpegData: postJPEG, action: name)?.relativePath
                }
                resultDict = [
                    "ok": true,
                    "dx": dx,
                    "dy": dy,
                    "screen_changed": changed,
                    "frame_generation": nextGen,
                    "frontmost_app": currentFrontmostApp().name
                ]

            case "drag":
                if let frame = await ensureFrame() {
                    let liveWindowSnap = await DesktopActions.performOffMain {
                        ActionGate.captureActiveWindowSnapshot()
                    }
                    if case .blocked(let reason, let message) = actionGate.validateFrame(frame, currentWindow: liveWindowSnap) {
                        if let fresh = await captureScreen(fresh: true, maxWidth: ScreenCaptureManager.highDetailMaxWidth) {
                            setLatestFrame(fresh)
                            attachedJPEG = fresh.jpegData
                        }
                        resultDict = [
                            "ok": false,
                            "blocked": true,
                            "reason": reason.rawValue,
                            "error": message,
                            "frame_generation": actionGate.currentGeneration
                        ]
                        break
                    }
                    let front = currentFrontmostApp()
                    let p1 = resolveCoordinatePoint(args: args, frame: frame, xKey: "from_x", yKey: "from_y")
                    let p2 = resolveCoordinatePoint(args: args, frame: frame, xKey: "to_x", yKey: "to_y")
                    if let a = p1, let b = p2 {
                        if guardObj.checkInterrupted() {
                            _ = actionGate.inputTracker.releaseAllHeldInputsAtomically()
                            resultDict = [
                                "ok": false,
                                "interrupted": true,
                                "reason": guardObj.interruptReason ?? "用户打断操作"
                            ]
                            break
                        }
                        let hitCheck = await DesktopActions.performOffMain { [actionGate = self.actionGate] in
                            actionGate.verifyClickTarget(
                                at: a,
                                expectedPID: front.pid,
                                targetDescription: nil
                            )
                        }
                        if case .blocked(let reason, let message) = hitCheck {
                            resultDict = [
                                "ok": false,
                                "blocked": true,
                                "reason": reason.rawValue,
                                "error": message
                            ]
                            break
                        }
                        let beforeThumb = frame.thumbnail
                        state.agentCursorVisible = true
                        state.agentActionLabel = "拖拽"
                        state.agentCursorTarget = a
                        telemetry.logPointer(kind: "cursor", x: a.x, y: a.y, label: "拖拽")
                        try? await Task.sleep(nanoseconds: 100_000_000)
                        if Task.isCancelled || self.turnEpoch != epoch { return }
                        state.agentCursorTarget = b
                        telemetry.markClock(.action)
                        let draggedOK = await DesktopActions.dragAsync(from: a, to: b, guard: guardObj)
                        if !draggedOK {
                            resultDict = [
                                "ok": false,
                                "interrupted": true,
                                "reason": guardObj.interruptReason ?? "用户打断操作"
                            ]
                            break
                        }
                        AXInspector.shared.invalidateCache()
                        let nextGen = actionGate.advanceGeneration(reason: "drag")
                        let (changed, postJPEG) = await capturePostActionFrame(beforeThumbnail: beforeThumb, timeoutMs: 650)
                        let (outboundPostJPEG, pointerMarkerHint) = Self.prepareOutboundPointerMarker(
                            postFrame: latestFrame,
                            postJPEG: postJPEG,
                            screenPoint: b,
                            enabled: config.pointerMarkerEnabled
                        )
                        if pointerMarkerHint != nil {
                            lastOutboundAnnotatedJPEG = outboundPostJPEG
                        }
                        attachedJPEG = outboundPostJPEG
                        logScreenChanged = changed
                        if let postJPEG {
                            postFrameRelPath = activeSessionRecorder?.saveStepFrame(step: currentStep, phase: .post, jpegData: postJPEG, action: name)?.relativePath
                        }
                        var dragResult: [String: Any] = [
                            "ok": true,
                            "screen_changed": changed,
                            "frame_generation": nextGen,
                            "frontmost_app": currentFrontmostApp().name
                        ]
                        if let pointerMarkerHint {
                            dragResult["pointer_marker"] = pointerMarkerHint
                        }
                        resultDict = dragResult
                    } else {
                        resultDict = ["ok": false, "error": "无法解析拖拽起点或终点，请提供 (from_x, from_y) 和 (to_x, to_y)"]
                    }
                } else {
                    resultDict = ["ok": false, "error": "无可用屏幕帧"]
                }

            case "open_app":
                let appName = (args["name"] as? String) ?? ""
                let beforeThumb = latestFrame?.thumbnail
                telemetry.markClock(.action)
                let openResult: Result<String, NSError>
                if let hook = openAppHook {
                    openResult = await hook(appName)
                } else {
                    openResult = await DesktopActions.openAppAsync(named: appName)
                }
                switch openResult {
                case .success(let msg):
                    if openAppHook == nil {
                        try? await Task.sleep(nanoseconds: 350_000_000)
                    }
                    let nextGen = actionGate.advanceGeneration(reason: "open_app")
                    let (changed, postJPEG) = await capturePostActionFrame(beforeThumbnail: beforeThumb, timeoutMs: 750)
                    attachedJPEG = postJPEG
                    logScreenChanged = changed
                    if let postJPEG {
                        postFrameRelPath = activeSessionRecorder?.saveStepFrame(step: currentStep, phase: .post, jpegData: postJPEG, action: name)?.relativePath
                    }
                    let front = resolveFrontmostApp()
                    turnDefaultTargetApp = AppIdentity(name: front.name, bundleID: front.bundleID, pid: front.pid)
                    let running = openAppHook == nil ? DesktopActions.findRunningRegularApp(named: appName) : nil
                    let windows = resolveWindowsList()
                    var res: [String: Any] = [
                        "ok": true,
                        "installed": true,
                        "message": msg,
                        "screen_changed": changed,
                        "frame_generation": nextGen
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
                    let browsers = runningBrowsersHook?() ?? DesktopActions.runningBrowsers()
                    resultDict = DesktopActions.failOpenNotInstalledPayload(
                        appName: appName,
                        runningBrowsers: browsers
                    )
                }

            case "open_url":
                let rawURL = (args["url"] as? String) ?? ""
                let beforeThumb = latestFrame?.thumbnail
                telemetry.markClock(.action)
                switch DesktopActions.openURL(rawURL) {
                case .success(let msg):
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                    let nextGen = actionGate.advanceGeneration(reason: "open_url")
                    let (changed, postJPEG) = await capturePostActionFrame(beforeThumbnail: beforeThumb, timeoutMs: 750)
                    attachedJPEG = postJPEG
                    logScreenChanged = changed
                    if let postJPEG {
                        postFrameRelPath = activeSessionRecorder?.saveStepFrame(step: currentStep, phase: .post, jpegData: postJPEG, action: name)?.relativePath
                    }
                    let front = resolveFrontmostApp()
                    turnDefaultTargetApp = AppIdentity(name: front.name, bundleID: front.bundleID, pid: front.pid)
                    resultDict = [
                        "ok": true,
                        "message": msg,
                        "screen_changed": changed,
                        "frame_generation": nextGen
                    ]
                case .failure(let err):
                    resultDict = ["ok": false, "error": err.localizedDescription]
                }

            case "list_windows":
                let filterApp = (args["app"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let front = resolveFrontmostApp()
                let rawWindows = listWindowsHook?() ?? AXInspector.shared.listWindows()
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
                telemetry.markClock(.action)
                let focusRes: Result<(app: String, title: String, pid: pid_t), NSError>
                if let hook = focusWindowHook {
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
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                    let nextGen = actionGate.advanceGeneration(reason: "focus_window")
                    let (changed, postJPEG) = await capturePostActionFrame(beforeThumbnail: beforeThumb, timeoutMs: 750)
                    attachedJPEG = postJPEG
                    logScreenChanged = changed
                    if let postJPEG {
                        postFrameRelPath = activeSessionRecorder?.saveStepFrame(
                            step: currentStep,
                            phase: .post,
                            jpegData: postJPEG,
                            action: name
                        )?.relativePath
                    }
                    let front = resolveFrontmostApp()
                    turnDefaultTargetApp = AppIdentity(name: front.name, bundleID: front.bundleID, pid: front.pid)
                    resultDict = [
                        "ok": true,
                        "app": info.app,
                        "title": info.title,
                        "pid": Int(info.pid),
                        "frontmost_app": front.name,
                        "screen_changed": changed,
                        "frame_generation": nextGen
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
                let elID = args["element_id"] as? Int
                let caption = args["caption"] as? String
                if let frame = await ensureFrame() {
                    var targetRect: CGRect? = nil
                    var centerPoint: CGPoint? = nil
                    var highlightSource = "coords"
                    if let elID, let cached = AXInspector.shared.cachedElement(byID: elID) {
                        targetRect = cached.frame
                        centerPoint = CGPoint(x: cached.frame.midX, y: cached.frame.midY)
                        highlightSource = "ax_id"
                    } else if let pt = resolveCoordinatePoint(args: args, frame: frame) {
                        let space = DisplayCoordinateSpace(geometry: frame.geometry)
                        let wPts = max(24.0, ((args["width"] as? NSNumber)?.doubleValue ?? 96.0) * space.scaleX)
                        let hPts = max(24.0, ((args["height"] as? NSNumber)?.doubleValue ?? 48.0) * space.scaleY)
                        targetRect = CGRect(x: pt.x - wPts / 2.0, y: pt.y - hPts / 2.0, width: wPts, height: hPts)
                        centerPoint = pt
                    }
                    if let rect = targetRect, let pt = centerPoint {
                        logSource = highlightSource
                        logX = pt.x
                        logY = pt.y
                        state.addHighlight(screenRect: rect, caption: caption ?? "")
                        telemetry.logPointer(
                            kind: "highlight",
                            x: pt.x,
                            y: pt.y,
                            label: caption ?? elID.map { "#\($0)" }
                        )
                        resultDict = [
                            "ok": true,
                            "screen_x": Int(round(pt.x)),
                            "screen_y": Int(round(pt.y))
                        ]
                    } else {
                        resultDict = ["ok": false, "error": "请提供坐标 (x, y) 或 inspect_ui 返回的 element_id"]
                    }
                } else {
                    resultDict = ["ok": false, "error": "无可用屏幕帧"]
                }

            case "clear_highlights":
                state.clearHighlights()
                resultDict = ["ok": true]

            case "clear_annotations":
                state.clearHighlights()
                state.clearShapes()
                resultDict = ["ok": true, "cleared": true]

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
                let textArg = (args["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

                state.applyAnswerStyle(
                    text: textArg,
                    color: colorArg,
                    size: sizeArg,
                    scale: scaleArg,
                    bold: boldArg,
                    reset: reset
                )
                if let textArg, !textArg.isEmpty {
                    wireDidEmitSayInResponse = true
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
                resultDict = [
                    "ok": true,
                    "visible": state.showAnswerPlatter,
                    "font_size": Double(state.answerFontSize),
                    "color": state.answerTextColor ?? "default",
                    "bold": state.answerBold,
                    "text_length": state.streamingAnswer.count
                ]

            case "draw_shape":
                let clearExisting = (args["clear_existing"] as? Bool) ?? (args["clear"] as? Bool) ?? false
                if clearExisting {
                    state.clearShapes()
                }
                if clearExisting && (args["shape"] as? String) == nil && (args["kind"] as? String) == nil {
                    resultDict = ["ok": true, "cleared": true, "shape_count": state.drawnShapes.count]
                } else {
                    let displayGeometry = currentDisplayGeometry()
                    switch ShapeGeometryResolver.resolve(args: args, geometry: displayGeometry) {
                    case .success(let shape):
                        state.addShape(shape)
                        var payload: [String: Any] = [
                            "ok": true,
                            "shape_id": shape.id.uuidString,
                            "shape": shape.kind.rawValue,
                            "color": shape.color.name,
                            "line_width": Double(shape.lineWidth),
                            "shape_count": state.drawnShapes.count
                        ]
                        if !shape.label.isEmpty {
                            payload["label"] = shape.label
                        }
                        if let c = shape.center {
                            payload["center_x"] = Int(c.x.rounded())
                            payload["center_y"] = Int(c.y.rounded())
                            logX = c.x
                            logY = c.y
                        }
                        if let r = shape.radius {
                            payload["radius"] = Int(r.rounded())
                        }
                        if let rect = shape.rect {
                            payload["rect"] = [
                                "x": Int(rect.origin.x.rounded()),
                                "y": Int(rect.origin.y.rounded()),
                                "width": Int(rect.width.rounded()),
                                "height": Int(rect.height.rounded())
                            ]
                            logX = rect.midX
                            logY = rect.midY
                        }
                        if let s = shape.startPoint, let e = shape.endPoint {
                            payload["start"] = ["x": Int(s.x.rounded()), "y": Int(s.y.rounded())]
                            payload["end"] = ["x": Int(e.x.rounded()), "y": Int(e.y.rounded())]
                            logX = e.x
                            logY = e.y
                        }
                        if let pts = shape.points, !pts.isEmpty {
                            payload["point_count"] = pts.count
                            payload["closed"] = shape.closed
                            payload["smooth"] = shape.smooth
                            if logX == nil, let first = pts.first {
                                logX = first.x
                                logY = first.y
                            }
                        }
                        logSource = "ink_canvas"
                        resultDict = payload
                    case .failure(let err):
                        resultDict = ["ok": false, "error": err.localizedDescription]
                    }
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
                let displayGeometry = currentDisplayGeometry()
                if let scaled = state.scaleShapes(factor: factor, dx: dx, dy: dy, displayGeometry: displayGeometry) {
                    logX = scaled.newBounds.midX
                    logY = scaled.newBounds.midY
                    logSource = "ink_canvas"
                    resultDict = [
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
                } else {
                    resultDict = [
                        "ok": false,
                        "error": "no drawn shapes on canvas to scale",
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
                let secs = min(3.0, max(0.05, (args["seconds"] as? NSNumber)?.doubleValue ?? 0.6))
                let preFrame = latestFrame
                try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
                guard !Task.isCancelled, self.turnEpoch == epoch else { return }

                var res: [String: Any] = ["ok": true, "waited": secs]
                if let postFrame = await captureScreen(fresh: true) {
                    let screenChanged: Bool
                    if let hook = lumaChangedHook {
                        screenChanged = await hook()
                    } else if let preFrame {
                        if preFrame.thumbnail.count == postFrame.thumbnail.count && !preFrame.thumbnail.isEmpty {
                            screenChanged = ScreenCaptureManager.thumbnailMAD(preFrame.thumbnail, postFrame.thumbnail) >= 1.6
                        } else {
                            screenChanged = (preFrame.jpegData != postFrame.jpegData)
                        }
                    } else {
                        screenChanged = true
                    }

                    let updatedFrame: CapturedFrame
                    if screenChanged {
                        let nextGen = actionGate.advanceGeneration(reason: "wait")
                        updatedFrame = postFrame.withContext(frameGeneration: nextGen)
                    } else {
                        updatedFrame = postFrame.withContext(frameGeneration: actionGate.currentGeneration)
                    }
                    setLatestFrame(updatedFrame)
                    attachedJPEG = updatedFrame.jpegData
                    logScreenChanged = screenChanged
                    postFrameRelPath = activeSessionRecorder?.saveStepFrame(
                        step: currentStep,
                        phase: .post,
                        jpegData: updatedFrame.jpegData,
                        action: name
                    )?.relativePath
                    res["screen_changed"] = screenChanged
                    res["frame_generation"] = updatedFrame.frameGeneration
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
                let rawPatch = (args["patch"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let rawFile = (args["file"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let rawContent = args["content"] as? String
                let mode = ((args["mode"] as? String) ?? "append").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                do {
                    if !rawPatch.isEmpty {
                        let report = try await vfsMemory.applyPatch(rawPatch)
                        resultDict = [
                            "ok": true,
                            "modified_files": report.modifiedFiles.map(\.filename),
                            "hunks_applied": report.hunksApplied,
                            "summary": report.summary
                        ]
                    } else if !rawFile.isEmpty, let content = rawContent {
                        if mode == "replace" {
                            try await vfsMemory.write(path: rawFile, content: content)
                        } else {
                            let existing = try await vfsMemory.read(path: rawFile)
                            let updated: String
                            if existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                updated = content
                            } else if existing.hasSuffix("\n") {
                                updated = existing + content
                            } else {
                                updated = existing + "\n" + content
                            }
                            try await vfsMemory.write(path: rawFile, content: updated)
                        }
                        resultDict = [
                            "ok": true,
                            "file": rawFile,
                            "mode": mode
                        ]
                    } else {
                        resultDict = ["ok": false, "error": "请提供 patch 或 file + content"]
                    }
                } catch {
                    resultDict = ["ok": false, "error": error.localizedDescription]
                }

            case "task_create":
                let title = ((args["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let description = args["description"] as? String
                let pendingInputPrompt = args["pending_input_prompt"] as? String
                let rawState = (args["state"] as? String) ?? "active"
                let preemptCurrent = (args["preempt_current"] as? Bool) ?? true
                guard !title.isEmpty else {
                    resultDict = ["ok": false, "error": "title 不能为空"]
                    break
                }
                guard let parsedState = TaskState.parse(rawState), !parsedState.isTerminal else {
                    resultDict = ["ok": false, "error": "state 必须为 active / queued / waiting_input"]
                    break
                }
                do {
                    let frontAppName = resolveFrontmostApp().name
                    let apps = (frontAppName.isEmpty || frontAppName == "Unknown") ? [] : [frontAppName]
                    let res = try taskStateMachine.createTask(
                        title: title,
                        description: description,
                        initialState: parsedState,
                        preemptCurrent: preemptCurrent,
                        source: isVoiceLiveActive ? .voice : .text,
                        appsUsed: apps,
                        pendingInputPrompt: pendingInputPrompt
                    )
                    taskToolsInvokedInTurn = true
                    syncTaskStateToUI()
                    var out: [String: Any] = [
                        "ok": true,
                        "task": TaskStateMachine.serializeTask(res.task),
                        "task_snapshot": TaskStateMachine.serializeSnapshot(res.snapshot),
                        "snapshot_summary": taskStateMachine.snapshotSummaryForPrompt(),
                    ]
                    if let preempted = res.preemptedTask {
                        out["preempted_task"] = TaskStateMachine.serializeTask(preempted)
                    }
                    resultDict = out
                } catch {
                    resultDict = ["ok": false, "error": error.localizedDescription]
                }

            case "task_update":
                guard let taskID = parseInt64Arg(args["task_id"]) else {
                    resultDict = ["ok": false, "error": "task_id 必须为整数"]
                    break
                }
                var parsedState: TaskState?
                if let rawState = args["state"] as? String, !rawState.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    guard let s = TaskState.parse(rawState), !s.isTerminal else {
                        resultDict = ["ok": false, "error": "task_update 的 state 必须为 active / queued / waiting_input（终结任务请使用 task_complete）"]
                        break
                    }
                    parsedState = s
                }
                let description = args["description"] as? String
                let pendingInputPrompt = args["pending_input_prompt"] as? String
                let preemptCurrent = (args["preempt_current"] as? Bool) ?? true
                let parsedReason = (args["reason"] as? String).flatMap(TaskReason.parse)
                do {
                    let res = try taskStateMachine.updateTask(
                        id: taskID,
                        state: parsedState,
                        description: description,
                        pendingInputPrompt: pendingInputPrompt,
                        reason: parsedReason,
                        preemptCurrent: preemptCurrent
                    )
                    taskToolsInvokedInTurn = true
                    syncTaskStateToUI()
                    var out: [String: Any] = [
                        "ok": true,
                        "task": TaskStateMachine.serializeTask(res.task),
                        "task_snapshot": TaskStateMachine.serializeSnapshot(res.snapshot),
                        "snapshot_summary": taskStateMachine.snapshotSummaryForPrompt(),
                    ]
                    if let preempted = res.preemptedTask {
                        out["preempted_task"] = TaskStateMachine.serializeTask(preempted)
                    }
                    resultDict = out
                } catch {
                    resultDict = ["ok": false, "error": error.localizedDescription]
                }

            case "task_complete":
                let explicitID = parseInt64Arg(args["task_id"])
                let rawState = (args["state"] as? String) ?? "done"
                guard let parsedState = TaskState.parse(rawState), parsedState.isTerminal else {
                    resultDict = ["ok": false, "error": "task_complete 的 state 必须为 done / failed / cancelled"]
                    break
                }
                let summary = args["summary"] as? String
                let parsedReason = (args["reason"] as? String).flatMap(TaskReason.parse)
                do {
                    let res = try taskStateMachine.completeTask(
                        id: explicitID,
                        state: parsedState,
                        reason: parsedReason,
                        summary: summary,
                        autoResumeQueued: true
                    )
                    taskToolsInvokedInTurn = true
                    lastResumedTaskInTurn = res.resumedTask
                    syncTaskStateToUI(resumedTask: res.resumedTask)
                    var out: [String: Any] = [
                        "ok": true,
                        "completed_task": TaskStateMachine.serializeTask(res.completedTask),
                        "task_snapshot": TaskStateMachine.serializeSnapshot(res.snapshot),
                        "snapshot_summary": taskStateMachine.snapshotSummaryForPrompt(),
                    ]
                    if let resumed = res.resumedTask {
                        out["resumed_task"] = TaskStateMachine.serializeTask(resumed)
                        out["resumed_message"] = "Automatically resumed queued task #\(resumed.id) (\(resumed.title)). Continue executing it now."
                    }
                    resultDict = out
                } catch {
                    resultDict = ["ok": false, "error": error.localizedDescription]
                }

            case "task_list":
                let includeCompleted = (args["include_completed"] as? Bool) ?? false
                do {
                    let tasks = try taskStateMachine.listTasks(includeCompleted: includeCompleted)
                    let snap = taskStateMachine.snapshot()
                    var out: [String: Any] = [
                        "ok": true,
                        "count": tasks.count,
                        "tasks": tasks.map(TaskStateMachine.serializeTask),
                        "waiting_input_tasks": snap.waitingInputTasks.map(TaskStateMachine.serializeTask),
                        "queued_tasks": snap.queuedTasks.map(TaskStateMachine.serializeTask),
                        "task_snapshot": TaskStateMachine.serializeSnapshot(snap),
                        "snapshot_summary": taskStateMachine.snapshotSummaryForPrompt(),
                    ]
                    if let active = snap.activeTask {
                        out["active_task"] = TaskStateMachine.serializeTask(active)
                    }
                    resultDict = out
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
        let activeWin = resolveActiveWindowFrame(pid: postFront.pid)
        let screenMetrics = latestFrame.flatMap { ActionGate.liveScreenCGMetrics(for: $0.geometry.screenRect) }
        let postScreenshot = attachedJPEG.flatMap {
            telemetry.saveScreenshot($0, step: stepCount, action: name, stage: "post")
        }

        if let sc = logScreenChanged {
            telemetry.logScreenChanged(
                step: currentStep,
                action: name,
                changed: sc,
                preFrame: preFrameRelPath,
                postFrame: postFrameRelPath
            )
        }
        telemetry.logToolCall(
            name: name,
            ms: ms,
            ok: ok,
            source: logSource,
            x: logX,
            y: logY,
            screenChanged: logScreenChanged,
            frontmostApp: frontName,
            target: logTarget,
            error: errStr,
            callID: callID,
            step: currentStep,
            args: args,
            result: resultDict,
            beforeApp: beforeAppForLog,
            preFrame: preFrameRelPath,
            postFrame: postFrameRelPath,
            imgX: logImgX.map(Double.init),
            imgY: logImgY.map(Double.init),
            imageWidth: logImgW,
            imageHeight: logImgH,
            activeWindow: activeWin,
            activeWindowKnown: true,
            screenBounds: screenMetrics?.screenCG ?? latestFrame?.geometry.screenRect,
            visibleBounds: screenMetrics?.visibleCG,
            screenshot: postScreenshot
        )

        if attachedJPEG != nil {
            telemetry.recordFrameToModel()
        }

        turnToolExecutionIndex += 1
        let toolRecord = EvalToolCallRecord(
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
        if let activeID = activeTaskID, !frontName.isEmpty, frontName != "Unknown" {
            _ = try? taskStore.recordAppUsed(taskID: activeID, appName: frontName)
        }

        let rawStepLine = call.rawWireLine ?? name
        wireExecutedResults.append(
            WireCommandResult(
                rawLine: rawStepLine,
                toolName: name,
                ok: ok,
                summaryJSON: String(outJSON.prefix(8192))
            )
        )
        if let jpg = attachedJPEG, !jpg.isEmpty {
            let hintText = (resultDict["popover_text"] as? String)
                ?? attachedCaption
                ?? ""
            let frontNow = currentFrontmostApp()
            let archived = archiveOutboundFrame(
                jpegData: jpg,
                app: frontNow.name,
                pid: frontNow.pid,
                action: rawStepLine,
                hint: hintText
            )
            wireBatchScreenshots.append(
                WireBatchScreenshot(
                    stepIndex: wireExecutedResults.count,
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
            wireBatchFailedInResponse = true
            let dropped = pendingToolQueue
            if !dropped.isEmpty {
                wireBatchTruncatedInResponse = true
                pendingToolQueue.removeAll()
                for item in dropped {
                    let rawLine = item.rawWireLine ?? item.name
                    let skippedSummary = encodeJSON([
                        "ok": false,
                        "skipped": true,
                        "reason": "skipped because prior command failed"
                    ])
                    wireExecutedResults.append(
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
        } else if name == "open_app" || name == "open_url" || name == "focus_window" {
            wireAppSwitchedInResponse = true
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
                wireBatchTruncatedInResponse = true
                pendingToolQueue = kept
                for item in dropped {
                    let rawLine = item.rawWireLine ?? item.name
                    let skippedSummary = encodeJSON([
                        "ok": false,
                        "skipped": true,
                        "reason": "dropped stale coordinate command batched after \(name); inspect fresh screenshot first"
                    ])
                    wireExecutedResults.append(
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
        if let hook = ensureExternalFocusHook {
            _ = await hook()
            return
        }
        guard clickActionHook == nil
                && pressKeysActionHook == nil
                && typeTextActionHook == nil
                && scrollActionHook == nil else {
            return
        }
        _ = await SyntheticAppFocusEnforcer.ensureExternalAppFocusedAsync()
    }

    private static func isDesktopActionTool(_ name: String, args: [String: Any]) -> Bool {
        switch name {
        case "click", "type_text", "press_keys", "scroll", "drag", "draw_shape", "open_app", "open_url":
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
        if let hook = frontmostWindowTitleHook {
            return hook(pid) ?? ""
        }
        // Avoid querying live WindowServer during headless unit tests using mock hooks.
        if captureFrameHook != nil || captureFrameWithWidthHook != nil || clickActionHook != nil {
            return ""
        }
        guard pid > 0,
              let infoList = CGWindowListCopyWindowInfo(
                  [.optionOnScreenOnly, .excludeDesktopElements],
                  kCGNullWindowID
              ) as? [[String: Any]] else {
            return ""
        }
        for info in infoList {
            guard let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  ownerPID == pid,
                  let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  layer == 0,
                  let title = info[kCGWindowName as String] as? String else {
                continue
            }
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return ""
    }

    @discardableResult
    private func archiveOutboundFrame(
        jpegData: Data,
        app: String,
        pid: pid_t,
        action: String,
        hint: String
    ) -> ScreenHistoryEntry? {
        screenHistory.record(
            jpegData: jpegData,
            app: app,
            windowTitle: currentFrontmostWindowTitle(pid: pid),
            action: action,
            hint: hint
        )
    }

    private func toolStatusLabel(_ name: String, args: [String: Any]) -> String {
        switch name {
        case "see_screen": return "查看屏幕…"
        case "recall_screen": return "回溯历史画面…"
        case "zoom": return "放大查看局部…"
        case "inspect_ui": return "解析窗口控件…"
        case "click":
            if let id = args["element_id"] as? Int { return "点击 #\(id)" }
            return "执行点击…"
        case "type_text": return "输入文本…"
        case "press_keys": return "快捷键 \(args["keys"] as? String ?? "")"
        case "hover": return "悬停鼠标指针"
        case "read_clipboard": return "读取剪贴板…"
        case "write_clipboard": return "写入剪贴板…"
        case "list_windows": return "列举当前窗口…"
        case "focus_window": return "聚焦窗口 \(args["app"] as? String ?? "")"
        case "open_app": return "打开 \(args["name"] as? String ?? "")"
        case "show_card": return "固定摘要卡片"
        case "style_answer": return "调整输出样式"
        case "highlight": return "标注屏幕区域"
        case "draw_shape":
            let shapeName = (args["shape"] as? String) ?? "图形"
            return "绘制 \(shapeName)"
        case "scale_shapes": return "缩放屏幕图形"
        case "undo_shape": return "撤销上一笔画"
        case "clear_shapes": return "清除屏幕图形"
        case "clear_annotations": return "清除屏幕标注"
        case "read_memory": return "读取本地记忆…"
        case "patch_memory": return "更新本地记忆…"
        case "task_create": return "创建任务…"
        case "task_update": return "更新任务状态…"
        case "task_complete": return "完成任务…"
        case "task_list": return "查看任务队列…"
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
            res["hint"] = "Click produced no visible screen change; inspect the red crosshair and landed_on control, then adjust coordinates, use inspect_ui, or try a keyboard shortcut."
        }

        return res
    }

    private func encodeJSON(_ dict: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: []),
              let str = String(data: data, encoding: .utf8) else { return "{\"ok\":false}" }
        return str
    }
}
