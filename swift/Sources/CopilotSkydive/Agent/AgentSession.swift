import AppKit
import CoreGraphics
import Foundation

private struct PendingToolCall: Sendable {
    let callID: String
    let name: String
    let argumentsJSON: String
    let isWire: Bool
    let rawWireLine: String?

    init(
        callID: String,
        name: String,
        argumentsJSON: String,
        isWire: Bool = false,
        rawWireLine: String? = nil
    ) {
        self.callID = callID
        self.name = name
        self.argumentsJSON = argumentsJSON
        self.isWire = isWire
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

/// Per-step execution timing recorded inside `run_actions` (modeled after native Skydive's `CommandTiming`).
public struct CommandTiming: Equatable, Sendable {
    public let stepIndex: Int
    public let type: String
    public let executionMs: Double
    public let ok: Bool

    public init(stepIndex: Int, type: String, executionMs: Double, ok: Bool) {
        self.stepIndex = stepIndex
        self.type = type
        self.executionMs = executionMs
        self.ok = ok
    }
}

/// End-to-end single-process Agent session orchestrator bridging AudioCaptureEngine,
/// RealtimeClient, ScreenCaptureManager, AXInspector, VisionOCR, ElementGrounder,
/// CloudGrounder, DesktopActions, ActionGate, TelemetryLogger, and the native Liquid Glass UI (`AppState`).
@MainActor
public final class AgentSession {
    public static let preClickCursorSleepNs: UInt64 = 35_000_000
    public static let maxBatchActions: Int = 8

    public let state: AppState
    public private(set) var telemetry: TelemetryLogger
    public private(set) var activeSessionRecorder: SessionRecorder?
    public let taskStore: TaskStore
    public let taskStateMachine: TaskStateMachine
    public let actionGate: ActionGate
    public let visionPipeline: TieredVisionPipeline
    public private(set) var lastBatchTimings: [CommandTiming] = []

    /// Optional evaluation/observability hooks fired on tool completion and end of a text turn.
    public var onToolExecuted: ((EvalToolCallRecord) -> Void)?
    public var onTurnCompleted: ((_ reply: String, _ error: String?) -> Void)?

    private let config: EnvConfig
    private let auth: AuthProvider
    private let realtime: RealtimeTransport
    private let cloudGrounder: CloudGrounder
    public let audio: AudioCaptureEngine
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
    private let groundElementHook: (@Sendable (String?, Int?, Double?, Double?, CapturedFrame, pid_t, String?, Bool, [CGPoint]) async -> GroundedPoint?)?
    private let frontmostAppHook: (@Sendable () -> (name: String, bundleID: String, pid: pid_t))?
    private let activeWindowHook: (@Sendable (pid_t) -> CGRect?)?
    private let openAppHook: (@Sendable (String) async -> Result<String, NSError>)?
    private let listWindowsHook: (@Sendable () -> [WindowEntry])?
    private let typeTextActionHook: (@Sendable (String, Bool) async -> Bool)?
    private let pressKeysActionHook: (@Sendable (String, Int) async -> Bool)?
    private let scrollActionHook: (@Sendable (CGPoint?, Int, Int) async -> Void)?
    private let focusWindowActionHook: (@Sendable (String?, String?) async -> String)?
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
    private var toolRunnerTask: Task<Void, Never>?
    private var escapeMonitor: GlobalEscapeMonitor?
    private var pendingToolQueue: [PendingToolCall] = []
    private var turnEpoch: UInt64 = 0
    private var responseInFlight = false
    private var pendingResponseCreateAfterDone = false
    private var awaitingCancelledResponseDone = false
    private var activeTurnAwaitingCompletion = false
    private var isSpeechActive = false
    private var compactionInProgress = false
    private var turnToolExecutionIndex = 0

    public private(set) var speechOnsetSnapshot: SpeechOnsetSnapshot?
    public private(set) var turnDefaultTargetApp: AppIdentity?
    private var prewarmedFrame: CapturedFrame?
    private var latestFrame: CapturedFrame?
    private var failedClickCoordsByTarget: [String: [CGPoint]] = [:]
    private var stepCount = 0
    private let maxToolSteps = 16
    private var streamingBuffer = ""
    private var transcriptBuffer = ""
    private var lastVoiceSpeechMs: Double?
    private var hasActiveTurn = false
    private var isVoiceLiveActive = false
    private var sessionStartLogged = false
    private var storeSessionStarted = false
    public private(set) var activeTaskID: Int64?
    private var turnOwnedTaskID: Int64?
    private var taskToolsInvokedInTurn = false
    private var preserveOpenTasksOnResponseDone = false
    private var lastResumedTaskInTurn: TaskRecord?
    private var latestAssistantReply = ""
    private var voiceTaskHasUserText = false

    // Skydive-Wire v1 streaming command state & A/B latency telemetry
    private var wireParser = SkydiveWireStreamParser()
    private var wireCommandSeq: Int = 0
    private var wireDoneReceivedInResponse = false
    private var wireExecutedResults: [WireCommandResult] = []
    private var wireLatestPostActionJPEG: Data? = nil
    private var turnPromptSentAt: CFAbsoluteTime? = nil
    private var turnFirstTokenRecorded = false
    private var turnFirstCommandDispatchRecorded = false
    private var wireDidConsumeDeltaInResponse = false
    public private(set) var lastOutboundAnnotatedJPEG: Data? = nil

    public var pendingToolCount: Int { pendingToolQueue.count }
    public var isToolRunnerActive: Bool { toolRunnerTask != nil }

    private var isResponsesDirectMode: Bool {
        config.isResponsesDirectBackend || realtime is ResponsesVoiceDirectTransport
    }

    /// Selects the native `RealtimeTransport` implementation based on `SKYDIVE_BACKEND`:
    /// - `responses-direct` / `responses` / `azure-responses` / `responses-direct`: `ResponsesVoiceDirectTransport`
    /// - `gptlive` / `gpt-live`: native Azure Foundry GPT Live (`GptLiveClient`)
    /// - default (`voicelive` / `openai` / etc.): `RealtimeClient` (100% backward compatible)
    public static func makeDefaultTransport(
        config: EnvConfig,
        auth: AuthProvider,
        telemetry: TelemetryLogger? = nil
    ) -> RealtimeTransport {
        if config.isResponsesDirectBackend {
            return ResponsesVoiceDirectTransport(
                config: config,
                auth: auth,
                telemetry: telemetry ?? .shared
            )
        }
        if config.isGptLiveBackend {
            return GptLiveClient(config: config, auth: auth, telemetry: telemetry)
        }
        return RealtimeClient(config: config, auth: auth, telemetry: telemetry)
    }

    public init(
        state: AppState,
        config: EnvConfig = .shared,
        realtime: RealtimeTransport? = nil,
        cloudGrounder: CloudGrounder? = nil,
        audio: AudioCaptureEngine? = nil,
        telemetry: TelemetryLogger = .shared,
        taskStore: TaskStore? = nil,
        actionGate: ActionGate = .shared,
        sessionRecorder: SessionRecorder? = nil,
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
        groundElementHook: (@Sendable (String?, Int?, Double?, Double?, CapturedFrame, pid_t, String?, Bool, [CGPoint]) async -> GroundedPoint?)? = nil,
        frontmostAppHook: (@Sendable () -> (name: String, bundleID: String, pid: pid_t))? = nil,
        activeWindowHook: (@Sendable (pid_t) -> CGRect?)? = nil,
        openAppHook: (@Sendable (String) async -> Result<String, NSError>)? = nil,
        listWindowsHook: (@Sendable () -> [WindowEntry])? = nil,
        visionPipeline: TieredVisionPipeline? = nil,
        typeTextActionHook: (@Sendable (String, Bool) async -> Bool)? = nil,
        pressKeysActionHook: (@Sendable (String, Int) async -> Bool)? = nil,
        scrollActionHook: (@Sendable (CGPoint?, Int, Int) async -> Void)? = nil,
        focusWindowActionHook: (@Sendable (String?, String?) async -> String)? = nil,
        lumaChangedHook: (@Sendable () async -> Bool)? = nil,
        interruptCheckHook: (@Sendable () -> String?)? = nil,
        ensureExternalFocusHook: (@Sendable () async -> Bool)? = nil,
        inspectUIHook: (@Sendable (pid_t, CGRect?, Int) async -> [UIElementInfo])? = nil,
        clickTargetGateHook: (@Sendable (CGPoint, pid_t, String?, Bool) -> ActionGateDecision)? = nil,
        textInputGateHook: (@Sendable (pid_t?) -> ActionGateDecision)? = nil
    ) {
        self.state = state
        self.config = config
        let auth = AuthProvider(config: config)
        self.auth = auth
        self.realtime = realtime ?? Self.makeDefaultTransport(config: config, auth: auth, telemetry: telemetry)
        self.cloudGrounder = cloudGrounder ?? CloudGrounder(config: config, auth: auth)
        self.telemetry = telemetry
        self.actionGate = actionGate
        self.activeSessionRecorder = sessionRecorder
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
        self.taskStateMachine = TaskStateMachine(store: self.taskStore)
        self.captureFrameHook = captureFrameHook
        self.captureFrameWithWidthHook = captureFrameWithWidthHook
        self.frontmostAppProvider = frontmostAppProvider
        self.testToolHook = testToolHook
        self.micPermissionHook = micPermissionHook
        self.audioStartHook = audioStartHook
        self.dockCheckHook = dockCheckHook
        self.clickActionHook = clickActionHook
        self.groundElementHook = groundElementHook
        self.frontmostAppHook = frontmostAppHook
        self.activeWindowHook = activeWindowHook
        self.openAppHook = openAppHook
        self.listWindowsHook = listWindowsHook
        self.typeTextActionHook = typeTextActionHook
        self.pressKeysActionHook = pressKeysActionHook
        self.scrollActionHook = scrollActionHook
        self.focusWindowActionHook = focusWindowActionHook
        self.lumaChangedHook = lumaChangedHook
        self.interruptCheckHook = interruptCheckHook
        self.ensureExternalFocusHook = ensureExternalFocusHook
        self.inspectUIHook = inspectUIHook
        self.clickTargetGateHook = clickTargetGateHook
        self.textInputGateHook = textInputGateHook
        self.audio = audio ?? AudioCaptureEngine()

        if config.isResponsesDirectBackend {
            self.state.backendLabel = "Responses Direct (\(config.responsesModel))"
        } else if config.isGptLiveBackend {
            self.state.backendLabel = "GPT Live"
        }

        if let providedPipeline = visionPipeline {
            self.visionPipeline = providedPipeline
        } else {
            let hookWidthCapture = captureFrameWithWidthHook
            let hookCapture = captureFrameHook
            let hookFront = frontmostAppHook
            let hookFrontProvider = frontmostAppProvider
            let gate = actionGate
            self.visionPipeline = TieredVisionPipeline(
                config: config,
                telemetry: telemetry,
                captureProvider: { fresh, maxWidth, jpegQuality, roiScreenRect in
                    let raw: CapturedFrame?
                    if let hookWidthCapture {
                        raw = await hookWidthCapture(fresh, maxWidth)
                    } else if let hookCapture {
                        raw = await hookCapture(fresh)
                    } else {
                        let mode: CaptureQualityMode = maxWidth >= ScreenCaptureManager.highDetailMaxWidth ? .highDetail : .standard
                        raw = try? await ScreenCaptureManager.shared.captureFrame(
                            fresh: fresh,
                            maxWidth: maxWidth,
                            mode: mode,
                            jpegQuality: jpegQuality,
                            roiScreenRect: roiScreenRect
                        )
                    }
                    guard let base = raw else { return nil }
                    let cropped: CapturedFrame
                    if let roi = roiScreenRect, (hookWidthCapture != nil || hookCapture != nil) {
                        cropped = (try? ScreenCaptureManager.cropFrame(
                            base,
                            roiScreenRect: roi,
                            maxWidth: maxWidth,
                            jpegQuality: jpegQuality
                        )) ?? base
                    } else {
                        cropped = base
                    }
                    if cropped.frameGeneration == 0 {
                        let frontPID: pid_t?
                        if let hookFront {
                            let pid = hookFront().pid
                            frontPID = pid > 0 ? pid : nil
                        } else if let hookFrontProvider {
                            let pid = hookFrontProvider().pid
                            frontPID = pid > 0 ? pid : nil
                        } else {
                            frontPID = nil
                        }
                        return cropped.withContext(
                            frameGeneration: gate.currentGeneration,
                            activeWindowID: cropped.activeWindowID,
                            activeAppPID: cropped.activeAppPID ?? frontPID,
                            windowFrame: cropped.windowFrame
                        )
                    }
                    return cropped
                },
                contextProvider: {
                    if let hookFront {
                        let app = hookFront()
                        return ScreenContextSnapshot(appName: app.name)
                    }
                    if let hookFrontProvider {
                        let app = hookFrontProvider()
                        return ScreenContextSnapshot(appName: app.name)
                    }
                    return ScreenContextSummary.captureLiveSnapshot()
                }
            )
        }

        // Initialize local SQLite session, clean expired history, and restore recent tasks into AppState.notes.
        ensureStoreSessionStarted()
        _ = try? self.taskStore.purgeExpiredHistory()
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

        // Wire 24kHz PCM16 chunks -> Realtime WebSocket via L3 P0 audio lane
        self.audio.onPCMChunk = { [weak self] data in
            guard let self else { return }
            Task {
                await self.visionPipeline.enqueueAudioPCM16(data, transport: self.realtime)
            }
        }
        // Wire audio capture diagnostics -> blackbox TelemetryLogger / events.jsonl (zero hot-path spam)
        self.audio.onAudioDiagnostic = { [weak self] event, fields in
            Task { @MainActor [weak self] in
                self?.telemetry.logEvent(event, fields: fields)
            }
        }
        // Register idle compaction callback for transports without item delete (e.g. native gpt-live)
        Task { [weak self] in
            await self?.wireVisionCompactionHandler()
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
                    await startBackgroundRadarIfEnabled()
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
            await visionPipeline.stopBackgroundRadar()
            await realtime.cancelResponse()
        }
    }

    public func prewarmAuth() async {
        await auth.prewarm()
    }

    public func interrupt() {
        GlassChimes.shared.play(.stop)
        audio.flushPlayback()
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
        syncVisionActivity()
        Task {
            await visionPipeline.transportQueue.dropPendingRadar(reason: .interrupted)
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

        actionGate.resetEmergencyStop()
        cancelExecutionTasks()
        let epoch = turnEpoch
        activeTurnAwaitingCompletion = true
        turnToolExecutionIndex = 0

        state.lastUserPrompt = prompt
        state.composerText = ""
        state.phase = .thinking
        state.statusText = "思考中…"
        state.streamingAnswer = ""
        state.lastError = nil
        streamingBuffer = ""
        stepCount = 0
        failedClickCoordsByTarget.removeAll()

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

            let fastFront = self.currentFrontmostApp()
            let taskSnap = self.taskStateMachine.snapshot()
            let hasOpenMultiTurnTask = !taskSnap.waitingInputTasks.isEmpty
                || taskSnap.activeTask != nil
                || !taskSnap.queuedTasks.isEmpty
            if self.config.fastPathEnabled,
               let fastCmd = FastPathCommandRouter.match(
                   prompt,
                   frontmostBundleID: fastFront.bundleID,
                   frontmostAppName: fastFront.name,
                   hasWaitingInputTask: hasOpenMultiTurnTask
               ) {
                await self.executeFastPathCommand(fastCmd, prompt: prompt, front: fastFront, epoch: epoch)
                return
            }

            await self.wireRealtimeEvents()
            do {
                if !(await self.realtime.connected()) {
                    try await self.realtime.connect()
                }
                guard !Task.isCancelled, self.turnEpoch == epoch else { return }

                // Attach crisp current display frame so first-turn answers already see the desktop
                let frame = await self.captureScreen(fresh: false)
                guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                self.latestFrame = frame

                let front = self.currentFrontmostApp()
                self.turnDefaultTargetApp = front
                self.telemetry.newTurn(source: "text", prompt: prompt, frontmostApp: front.name)
                self.hasActiveTurn = true
                self.telemetry.markClock(.endpoint, explicitMs: 0.0)
                if let jpeg = frame?.jpegData {
                    _ = self.telemetry.saveScreenshot(jpeg, step: 0, action: "input")
                }
                self.telemetry.logUserInput(source: "text", text: prompt, isFinal: true)

                let (_, promptContext) = self.startNewTask(
                    request: prompt,
                    source: .text,
                    frontmostApp: front.name,
                    recordUserTextItem: true
                )
                let enriched = Self.formatEnrichedUserMessage(
                    prompt: prompt,
                    app: front,
                    memoryContext: promptContext
                )
                self.responseInFlight = true
                self.beginProtocolTurnTiming()
                self.syncVisionActivity()
                if frame?.jpegData != nil {
                    self.telemetry.recordFrameToModel()
                }
                try await self.realtime.sendUserText(enriched, attachedJPEG: frame?.jpegData, triggerResponse: true)
                if let frame {
                    _ = await self.visionPipeline.recordExternalFrameSent(
                        trigger: .explicitSniper,
                        tier: .highSniper,
                        frame: frame,
                        supportsItemDelete: self.realtime.supportsItemDelete
                    )
                }
            } catch {
                guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                self.responseInFlight = false
                self.syncVisionActivity()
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
        latestFrame = nil
        prewarmedFrame = nil
        lastOutboundAnnotatedJPEG = nil
        pendingResponsesVoiceOnset = nil
        pendingResponsesVoiceOnsetTask?.cancel()
        pendingResponsesVoiceOnsetTask = nil
        pendingResponsesVoiceEndpointTimestamp = nil
        failedClickCoordsByTarget.removeAll()
        lastBatchTimings.removeAll()
        AXInspector.shared.resetDiffHistory()
        stepCount = 0
        turnToolExecutionIndex = 0
        streamingBuffer = ""
        transcriptBuffer = ""
        await visionPipeline.stopBackgroundRadar()
        await visionPipeline.resetAfterCompaction()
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
        _ = try? taskStore.touchSessionActivity()
        setVoiceLiveActive(false)
        audio.stop()
        ScreenCaptureManager.shared.stopStream()
        finalizeSessionRecorderIfNeeded(outcome: "shutdown")
        Task {
            await visionPipeline.stopBackgroundRadar()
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

    /// Formats the user prompt with frontmost app metadata, dynamic shortcut context, and optional local memory context.
    public nonisolated static func formatEnrichedUserMessage(
        prompt: String,
        app: AppIdentity,
        memoryContext: String = ""
    ) -> String {
        let shortcuts = ToolSchemas.shortcutContext(bundleID: app.bundleID, appName: app.name)
        var lines: [String] = []
        if let shortcuts {
            lines.append("[Frontmost app: \(app.name)]")
            lines.append(shortcuts)
            if !memoryContext.isEmpty {
                lines.append(memoryContext)
                lines.append("User request: \(prompt)")
            } else {
                lines.append(prompt)
            }
            return lines.joined(separator: "\n")
        }
        if !memoryContext.isEmpty {
            return "[Frontmost app: \(app.name)]\n\(memoryContext)\nUser request: \(prompt)"
        }
        return "[Frontmost app: \(app.name)] \(prompt)"
    }

    /// Formats the voice screenshot attachment caption with onset frontmost app metadata + dynamic shortcut context.
    public nonisolated static func formatVoiceAttachmentCaption(
        app: AppIdentity,
        memoryContext: String = ""
    ) -> String {
        var parts = ["[Frontmost app: \(app.name)] Current desktop screenshot for the user's voice request"]
        if let shortcuts = ToolSchemas.shortcutContext(bundleID: app.bundleID, appName: app.name) {
            parts.append(shortcuts)
        }
        if !memoryContext.isEmpty {
            parts.append(memoryContext)
        }
        return parts.joined(separator: "\n")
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

    /// Resolves the target capture width for `see_screen` (defaults to 1600px crisp detail).
    public nonisolated static func resolveSeeScreenMaxWidth(detail: String?, explicitMaxWidth: Int?) -> Int {
        if let explicit = explicitMaxWidth {
            return max(640, min(1920, explicit))
        }
        if detail?.lowercased() == "standard" {
            return ScreenCaptureManager.defaultMaxWidth
        }
        return ScreenCaptureManager.highDetailMaxWidth
    }

    private func finishTurnIfAwaiting(reply: String, error: String?) {
        guard activeTurnAwaitingCompletion else { return }
        activeTurnAwaitingCompletion = false
        onTurnCompleted?(reply, error)
    }

    private func logSessionStartIfNeeded() {
        ensureSessionRecorderStarted()
        ensureStoreSessionStarted()
        guard !sessionStartLogged else { return }
        sessionStartLogged = true
        let front = currentFrontmostApp()
        let schemaChars = currentSchemaPromptChars(frontmostBundleID: front.bundleID, frontmostAppName: front.name)
        telemetry.logSessionStart(
            backend: config.backend,
            grounder: config.grounderDeployment,
            commandProtocol: config.commandProtocol.rawValue,
            schemaPromptChars: schemaChars,
            outputAudioEnabled: config.outputAudioEnabled,
            pointerMarkerEnabled: config.pointerMarkerEnabled
        )
    }

    private func currentSchemaPromptChars(
        frontmostBundleID: String? = nil,
        frontmostAppName: String? = nil
    ) -> Int {
        RealtimeClient.schemaAndPromptCharCount(
            config: config,
            isVoiceLive: !config.isGptLiveBackend,
            frontmostBundleID: frontmostBundleID,
            frontmostAppName: frontmostAppName
        )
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
        wireExecutedResults.removeAll()
        wireLatestPostActionJPEG = nil
        wireDidConsumeDeltaInResponse = false
    }

    private func recordFirstTokenTimingIfNeeded(at timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
        guard !turnFirstTokenRecorded else { return }
        turnFirstTokenRecorded = true
        let anchor = turnPromptSentAt ?? timestamp
        let ms = max(0.0, (timestamp - anchor) * 1000.0)
        let front = currentFrontmostApp()
        telemetry.logProtocolTiming(
            commandProtocol: config.commandProtocol.rawValue,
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
            commandProtocol: config.commandProtocol.rawValue,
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

    private func ensureStoreSessionStarted() {
        if !storeSessionStarted {
            storeSessionStarted = true
            _ = try? taskStore.beginSession()
        }
        _ = try? taskStore.purgeExpiredHistoryIfNeeded()
    }

    private func syncTaskStateToUI(resumedTask: TaskRecord? = nil) {
        let snap = taskStateMachine.snapshot()
        activeTaskID = snap.activeTask?.id
        state.syncTaskSnapshot(snap, resumedTask: resumedTask)
    }

    private func buildPromptContext(
        memoryQuery: String,
        excludeTaskID: Int64?,
        resumedTaskNotice: TaskRecord? = nil
    ) -> String {
        var sections: [String] = []
        let trimmedQuery = memoryQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedQuery.isEmpty,
           let hits = try? taskStore.searchMemory(
               query: trimmedQuery,
               limit: 5,
               excludeTaskID: excludeTaskID,
               touchLastAccessed: true
           ),
           !hits.isEmpty {
            let mem = TaskStore.formatMemoryContext(hits)
            if !mem.isEmpty {
                sections.append(mem)
            }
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
        frontmostApp: String,
        recordUserTextItem: Bool
    ) -> (taskID: Int64?, promptContext: String) {
        ensureStoreSessionStarted()
        latestAssistantReply = ""
        taskToolsInvokedInTurn = false
        preserveOpenTasksOnResponseDone = false
        turnOwnedTaskID = nil
        lastResumedTaskInTurn = nil

        let existingSnap = taskStateMachine.snapshot()

        // 1. Explicit cancellation ("取消", "算了", "停下", "cancel", "cancel all")
        if recordUserTextItem && !existingSnap.isEmpty && TaskStateMachine.isExplicitCancellationRequest(request) {
            preserveOpenTasksOnResponseDone = true
            var resumed: TaskRecord?
            var cancelledIDs: [Int64] = []
            if TaskStateMachine.isExplicitCancelAllRequest(request) {
                let cancelled = (try? taskStateMachine.cancelAllOpenTasks(reason: .userCancelled)) ?? []
                cancelledIDs = cancelled.map(\.id)
            } else if let currentActive = existingSnap.activeTask {
                cancelledIDs = [currentActive.id]
                let res = try? taskStateMachine.completeTask(
                    id: currentActive.id,
                    state: .cancelled,
                    reason: .userCancelled,
                    autoResumeQueued: true
                )
                resumed = res?.resumedTask
            } else if let waiting = existingSnap.waitingInputTasks.first {
                cancelledIDs = [waiting.id]
                let res = try? taskStateMachine.completeTask(
                    id: waiting.id,
                    state: .cancelled,
                    reason: .userCancelled,
                    autoResumeQueued: true
                )
                resumed = res?.resumedTask
            }
            lastResumedTaskInTurn = resumed
            voiceTaskHasUserText = true
            syncTaskStateToUI(resumedTask: resumed)

            _ = try? taskStore.appendHistoryItem(
                kind: .userText,
                taskIDs: cancelledIDs,
                text: request,
                source: source.rawValue,
                frontmostApp: frontmostApp
            )
            let context = buildPromptContext(
                memoryQuery: "",
                excludeTaskID: activeTaskID,
                resumedTaskNotice: resumed
            )
            return (activeTaskID, context)
        }

        // 2. Bystander / casual chitchat isolation: never disrupt active/queued/waiting_input tasks.
        if recordUserTextItem && !existingSnap.isEmpty && TaskStateMachine.isLikelyChitchatOrBystander(request) {
            preserveOpenTasksOnResponseDone = true
            voiceTaskHasUserText = true
            syncTaskStateToUI()
            _ = try? taskStore.appendHistoryItem(
                kind: .userText,
                taskIDs: activeTaskID.map { [$0] } ?? [],
                text: request,
                source: source.rawValue,
                frontmostApp: frontmostApp
            )
            let context = buildPromptContext(
                memoryQuery: "",
                excludeTaskID: activeTaskID
            )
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
        voiceTaskHasUserText = recordUserTextItem
        syncTaskStateToUI()

        if let taskID, recordUserTextItem {
            if let item = try? taskStore.appendHistoryItem(
                kind: .userText,
                taskIDs: [taskID],
                text: request,
                source: source.rawValue,
                frontmostApp: frontmostApp
            ) {
                _ = try? taskStore.updateTask(id: taskID, originItemID: item.id)
            }
        }

        let promptContext = buildPromptContext(
            memoryQuery: recordUserTextItem ? request : "",
            excludeTaskID: taskID
        )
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
        voiceTaskHasUserText = false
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
        preserveSpeechOnset: Bool = false,
        preserveResponseInFlight: Bool = false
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
            isSpeechActive = false
        }
        toolRunnerTask?.cancel()
        toolRunnerTask = nil
        pendingToolQueue.removeAll()
        if !preserveResponseInFlight {
            responseInFlight = false
        }
        pendingResponseCreateAfterDone = false
        awaitingCancelledResponseDone = false
        activeTurnAwaitingCompletion = false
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
                // One tiny extra settle slice so the restored app's window finishes raising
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
        let resolvedMaxW = maxWidth ?? (config.visionTieredEnabled ? config.visionHighMaxWidth : ScreenCaptureManager.defaultMaxWidth)
        let raw: CapturedFrame?
        if let widthHook = captureFrameWithWidthHook {
            raw = await widthHook(fresh, resolvedMaxW)
        } else if let hook = captureFrameHook {
            raw = await hook(fresh)
        } else {
            let mode: CaptureQualityMode = resolvedMaxW >= ScreenCaptureManager.highDetailMaxWidth ? .highDetail : .standard
            raw = try? await ScreenCaptureManager.shared.captureFrame(
                fresh: fresh,
                maxWidth: resolvedMaxW,
                mode: mode,
                jpegQuality: jpegQuality,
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
                jpegQuality: jpegQuality ?? 0.78
            )) ?? base
        } else {
            finalFrame = base
        }
        return enrichFrameContext(finalFrame)
    }

    // MARK: - L3 Vision activity sync & idle session compaction

    private func wireVisionCompactionHandler() async {
        await visionPipeline.setCompactionHandler { [weak self] snapshot in
            await self?.performIdleCompaction(snapshot: snapshot)
        }
    }

    private func startBackgroundRadarIfEnabled() async {
        guard !isResponsesDirectMode, config.visionTieredEnabled && audioStartHook == nil else { return }
        let isListening: @MainActor @Sendable () -> Bool = { [weak self] in
            self?.isVoiceLiveActive ?? false
        }
        let isMuted: @MainActor @Sendable () -> Bool = { [weak self] in
            self?.state.isMuted ?? true
        }
        await visionPipeline.startBackgroundRadar(
            transport: realtime,
            isVoiceListeningProvider: { await isListening() },
            isMutedProvider: { await isMuted() }
        )
    }

    private func syncVisionActivity() {
        let midSpeech = isSpeechActive
        let respBusy = responseInFlight || pendingResponseCreateAfterDone || awaitingCancelledResponseDone
        let toolBusy = toolRunnerTask != nil || !pendingToolQueue.isEmpty
        let supportsDelete = realtime.supportsItemDelete
        Task { [weak self] in
            guard let self else { return }
            _ = await self.visionPipeline.updateSessionActivity(
                isMidSpeech: midSpeech,
                responseInFlight: respBusy,
                toolExecutionInFlight: toolBusy,
                supportsItemDelete: supportsDelete
            )
        }
    }

    /// Seamless idle session compaction / reconnect for transports lacking `conversation.item.delete`
    /// (such as native `gpt-live`): reconnects cleanly while idle, carries forward current task context
    /// + recent memory summary via `sendContextHint(_:)` and attaches 1 fresh latest screenshot.
    public func performIdleCompaction(snapshot: VisionBudgetSnapshot) async {
        guard !compactionInProgress,
              !isSpeechActive,
              activeTurnTask == nil,
              !responseInFlight,
              !pendingResponseCreateAfterDone,
              !awaitingCancelledResponseDone,
              toolRunnerTask == nil,
              pendingToolQueue.isEmpty else {
            return
        }
        guard await realtime.connected() else { return }

        compactionInProgress = true
        defer { compactionInProgress = false }

        var summaryLines: [String] = []
        let front = resolveFrontmostApp()
        summaryLines.append("[Session Compacted] Frontmost app: \(front.name)")
        if !state.lastUserPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            summaryLines.append("Last user request: \(state.lastUserPrompt.prefix(240))")
        }
        let taskSnapshotSummary = taskStateMachine.snapshotSummaryForPrompt()
        if !taskSnapshotSummary.isEmpty {
            summaryLines.append(taskSnapshotSummary)
        }
        if let recent = try? taskStore.recentTasks(limit: 3), !recent.isEmpty {
            let taskSummary = recent.map { t in
                let detail = (t.summary ?? t.request).prefix(120)
                return "- \(t.title): \(detail)"
            }.joined(separator: "\n")
            summaryLines.append("Recent tasks:\n\(taskSummary)")
        }
        let carryForwardText = summaryLines.joined(separator: "\n")

        do {
            await realtime.disconnect()
            try await realtime.connect()
            await wireRealtimeEvents()
            try await realtime.sendContextHint(carryForwardText)

            let spec = await visionPipeline.highSniperSpec()
            if let fresh = await captureScreen(fresh: true, maxWidth: spec.maxWidth, jpegQuality: spec.jpegQuality) {
                latestFrame = fresh
                try await realtime.sendScreenAttachment(
                    fresh.jpegData,
                    caption: "[Frontmost app: \(front.name)] Post-compaction refreshed desktop screenshot",
                    detail: spec.detail
                )
            }
            await visionPipeline.resetAfterCompaction()
        } catch {
            telemetry.logError(error.localizedDescription, context: "vision.idleCompaction")
        }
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
        return ElementGrounder.isPointInLiveSystemDock(screenPoint)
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
            audio.flushPlayback()
            cancelExecutionTasks()
            syncVisionActivity()
            Task { await self.visionPipeline.stopBackgroundRadar() }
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
            // Zero-tail instant Barge-In: immediately clear pending PCM queue & stop AVAudioPlayerNode
            audio.flushPlayback()
            // Unify C's SpeechOnsetSnapshot (locks onsetAppPID to prevent mouse/focus drift) with
            // E's L2 Trigger 1a (`speechOnset` single capture + upload on P1, avoiding double capture).
            isSpeechActive = true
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
            if !isResponsesDirectMode && config.visionTieredEnabled {
                let onsetCaption = Self.formatVoiceAttachmentCaption(app: onsetFront)
                speechOnsetTask = Task { [weak self] in
                    guard let self else { return nil }
                    let rawFrame = await self.visionPipeline.handleSpeechOnset(
                        transport: self.realtime,
                        frontmostApp: onsetFront.name,
                        caption: onsetCaption
                    )
                    guard !Task.isCancelled else { return nil }
                    let frame = rawFrame.map { self.enrichFrameContext($0) }
                    if let frame {
                        self.telemetry.recordFrameToModel()
                        self.prewarmedFrame = frame
                        self.latestFrame = frame
                    }
                    if self.speechOnsetSnapshot?.capturedAt == onsetTime {
                        self.speechOnsetSnapshot = self.speechOnsetSnapshot?.withPrewarmedFrame(frame)
                    }
                    return frame
                }
            } else {
                speechOnsetTask = Task { [weak self] in
                    guard let self else { return nil }
                    let captured = await self.captureScreen(fresh: false)
                    guard !Task.isCancelled else { return nil }
                    if let captured {
                        self.prewarmedFrame = captured
                        self.latestFrame = captured
                    }
                    if self.speechOnsetSnapshot?.capturedAt == onsetTime {
                        self.speechOnsetSnapshot = self.speechOnsetSnapshot?.withPrewarmedFrame(captured)
                    }
                    return captured
                }
            }

        case .speechStopped:
            // Voice first-turn closed loop: consume speech-onset snapshot (onsetAppPID + prewarmed frame),
            // StarDive 6-clock speech endpointing, and L2 Trigger 1b (`speechStopped` dedup when changedRatio < 0.08)
            // before explicitly sending `response.create` (since `turn_detection.create_response = false`).
            telemetry.logWSEvent(direction: "recv", eventType: "input_audio_buffer.speech_stopped")
            let capturedSpeechMs = telemetry.consumeSpeechDurationMs()
            lastVoiceSpeechMs = capturedSpeechMs
            let endpointTimestamp = CFAbsoluteTimeGetCurrent()

            if isResponsesDirectMode {
                // On responses-direct, transcription (`AzureTranscriptionClient`) is decoupled from reasoning
                // (`ResponsesClient`): preserve onset snapshot + prewarmed frame and wait for the final
                // `.userTranscript(_, isFinal: true)` before running FastPath or calling Responses.
                pendingResponsesVoiceOnset = speechOnsetSnapshot
                pendingResponsesVoiceOnsetTask = speechOnsetTask
                pendingResponsesVoiceEndpointTimestamp = endpointTimestamp
                speechOnsetSnapshot = nil
                speechOnsetTask = nil
                isSpeechActive = false
                state.phase = .thinking
                state.statusText = "转写中…"
                scheduleSpeculativePrewarmIfStale()
                return
            }

            let capturedOnset = speechOnsetSnapshot
            let pendingOnset = speechOnsetTask
            speechOnsetSnapshot = nil
            speechOnsetTask = nil
            isSpeechActive = false

            let hadActiveResponse = responseInFlight
            actionGate.resetEmergencyStop()
            cancelExecutionTasks(preserveSpeechOnset: true, preserveResponseInFlight: hadActiveResponse)
            awaitingCancelledResponseDone = hadActiveResponse
            let epoch = turnEpoch
            stepCount = 0
            failedClickCoordsByTarget.removeAll()
            streamingBuffer = ""
            state.phase = .thinking
            state.statusText = "理解中…"

            activeTurnTaskID &+= 1
            let taskID = activeTurnTaskID
            activeTurnTask = Task { [weak self] in
                guard let self else { return }
                defer {
                    if self.activeTurnTaskID == taskID {
                        self.activeTurnTask = nil
                    }
                }
                if hadActiveResponse {
                    // Cancel the active server response immediately before starting the overlapping voice turn
                    // so we never issue a concurrent `response.create` while the prior response is open.
                    await self.realtime.cancelResponse()
                    guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                }
                let awaitedOnsetFrame = await pendingOnset?.value
                guard !Task.isCancelled, self.turnEpoch == epoch else { return }

                // Prefer the speech-onset application identity (captured the instant the user began speaking)
                // over the current mouse/focus state at speechStopped to prevent context drift.
                let targetApp: AppIdentity
                if let onset = capturedOnset, onset.onsetAppPID > 0 {
                    targetApp = onset.appIdentity
                } else {
                    targetApp = self.currentFrontmostApp()
                }
                self.turnDefaultTargetApp = targetApp

                self.telemetry.newTurn(source: "voice", frontmostApp: targetApp.name)
                self.hasActiveTurn = true
                self.telemetry.markClock(
                    .endpoint,
                    at: endpointTimestamp,
                    explicitMs: Double(self.config.vadSilenceMs)
                )
                let trimmedTranscript = self.transcriptBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                let initialRequest = trimmedTranscript.isEmpty ? "(语音指令)" : trimmedTranscript
                let (_, promptContext) = self.startNewTask(
                    request: initialRequest,
                    source: .voice,
                    frontmostApp: targetApp.name,
                    recordUserTextItem: !trimmedTranscript.isEmpty
                )

                do {
                    if self.config.visionTieredEnabled {
                        var voiceContextParts: [String] = []
                        if let shortcuts = ToolSchemas.shortcutContext(bundleID: targetApp.bundleID, appName: targetApp.name) {
                            voiceContextParts.append(shortcuts)
                        }
                        if !promptContext.isEmpty {
                            voiceContextParts.append(promptContext)
                        }
                        let outcome = await self.visionPipeline.handleSpeechStopped(
                            transport: self.realtime,
                            frontmostApp: targetApp.name,
                            memoryContext: voiceContextParts.joined(separator: "\n")
                        )
                        guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                        switch outcome {
                        case .sentInitialFrame(let f), .sentDiffFrame(let f, _):
                            self.telemetry.recordFrameToModel()
                            let enrichedFrame = self.enrichFrameContext(f)
                            self.latestFrame = enrichedFrame
                            self.prewarmedFrame = nil
                            _ = self.telemetry.saveScreenshot(enrichedFrame.jpegData, step: 0, action: "input")
                        case .skippedUnchanged(let f, _):
                            if let f {
                                let enrichedFrame = self.enrichFrameContext(f)
                                self.latestFrame = enrichedFrame
                                _ = self.telemetry.saveScreenshot(enrichedFrame.jpegData, step: 0, action: "input")
                            }
                            self.prewarmedFrame = nil
                        case .noFrameAvailable:
                            self.prewarmedFrame = nil
                        }
                    } else {
                        let now = CFAbsoluteTimeGetCurrent()
                        let resolvedPrewarm: CapturedFrame?
                        if let snapFrame = capturedOnset?.prewarmedFrame, (now - snapFrame.capturedAt) < 4.0 {
                            resolvedPrewarm = snapFrame
                        } else if let pre = self.prewarmedFrame, (now - pre.capturedAt) < 4.0 {
                            resolvedPrewarm = pre
                        } else if let awaited = awaitedOnsetFrame, (now - awaited.capturedAt) < 4.0 {
                            resolvedPrewarm = awaited
                        } else {
                            resolvedPrewarm = nil
                        }
                        self.prewarmedFrame = nil
                        let frame: CapturedFrame?
                        if let resolvedPrewarm {
                            frame = resolvedPrewarm
                        } else {
                            frame = await self.captureScreen(fresh: false)
                        }
                        guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                        if let frame {
                            self.latestFrame = frame
                            self.telemetry.recordFrameToModel()
                            _ = self.telemetry.saveScreenshot(frame.jpegData, step: 0, action: "input")
                            try await self.realtime.sendScreenAttachment(
                                frame.jpegData,
                                caption: Self.formatVoiceAttachmentCaption(
                                    app: targetApp,
                                    memoryContext: promptContext
                                )
                            )
                        }
                    }
                    guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                    if self.responseInFlight {
                        // The cancelled prior response has not emitted `.responseDone` yet.
                        // Defer `createResponse()` until `.responseDone` so Voice Live never
                        // rejects with "Conversation already has an active response".
                        self.awaitingCancelledResponseDone = false
                        self.pendingResponseCreateAfterDone = true
                        self.syncVisionActivity()
                    } else {
                        self.awaitingCancelledResponseDone = false
                        self.responseInFlight = true
                        self.beginProtocolTurnTiming()
                        self.syncVisionActivity()
                        try await self.realtime.createResponse()
                    }
                } catch {
                    guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                    self.awaitingCancelledResponseDone = false
                    self.pendingResponseCreateAfterDone = false
                    self.responseInFlight = false
                    self.syncVisionActivity()
                    self.completeActiveTask(state: .failed, reason: .error, summary: error.localizedDescription, autoResumeQueued: false)
                    self.state.lastError = error.localizedDescription
                    self.state.statusText = "语音回合触发失败"
                    self.telemetry.logError(error.localizedDescription, context: "speechStopped")
                    if self.hasActiveTurn {
                        self.telemetry.finishTurn(status: "error", error: error.localizedDescription)
                        self.hasActiveTurn = false
                    }
                }
            }

        case .userTranscript(let text, let isFinal):
            if isResponsesDirectMode {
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
                return
            }
            if isFinal {
                transcriptBuffer = text
                state.lastUserPrompt = text
                telemetry.logUserInput(source: "voice", text: text, isFinal: true, speechMs: lastVoiceSpeechMs)
                lastVoiceSpeechMs = nil
                if let taskID = activeTaskID, !voiceTaskHasUserText {
                    voiceTaskHasUserText = true
                    // If a placeholder voice task was created before final transcript arrived,
                    // reconcile explicit cancellation or bystander chitchat without corrupting prior tasks.
                    if turnOwnedTaskID == taskID && TaskStateMachine.isExplicitCancellationRequest(text) {
                        preserveOpenTasksOnResponseDone = true
                        _ = try? taskStore.updateTask(id: taskID, hidden: true)
                        _ = try? taskStateMachine.completeTask(
                            id: taskID,
                            state: .cancelled,
                            reason: .userCancelled,
                            autoResumeQueued: false
                        )
                        var resumed: TaskRecord?
                        if TaskStateMachine.isExplicitCancelAllRequest(text) {
                            _ = try? taskStateMachine.cancelAllOpenTasks(reason: .userCancelled)
                        } else if let nextPrev = try? taskStore.nextQueuedTask() {
                            let res = try? taskStateMachine.completeTask(
                                id: nextPrev.id,
                                state: .cancelled,
                                reason: .userCancelled,
                                autoResumeQueued: true
                            )
                            resumed = res?.resumedTask
                        } else if let waiting = taskStateMachine.snapshot().waitingInputTasks.first {
                            let res = try? taskStateMachine.completeTask(
                                id: waiting.id,
                                state: .cancelled,
                                reason: .userCancelled,
                                autoResumeQueued: true
                            )
                            resumed = res?.resumedTask
                        }
                        lastResumedTaskInTurn = resumed
                        turnOwnedTaskID = nil
                        syncTaskStateToUI(resumedTask: resumed)
                    } else if turnOwnedTaskID == taskID
                        && TaskStateMachine.isLikelyChitchatOrBystander(text)
                        && (!taskStateMachine.snapshot().queuedTasks.isEmpty
                            || !taskStateMachine.snapshot().waitingInputTasks.isEmpty) {
                        preserveOpenTasksOnResponseDone = true
                        _ = try? taskStore.updateTask(id: taskID, hidden: true)
                        let res = try? taskStateMachine.completeTask(
                            id: taskID,
                            state: .cancelled,
                            reason: .interrupted,
                            autoResumeQueued: true
                        )
                        turnOwnedTaskID = nil
                        syncTaskStateToUI(resumedTask: res?.resumedTask)
                    } else {
                        _ = try? taskStore.updateTask(
                            id: taskID,
                            title: TaskStore.deriveTitle(from: text),
                            request: text
                        )
                        if let item = try? taskStore.appendHistoryItem(
                            kind: .userText,
                            taskIDs: [taskID],
                            text: text,
                            source: "voice",
                            frontmostApp: resolveFrontmostApp().name
                        ) {
                            _ = try? taskStore.updateTask(id: taskID, originItemID: item.id)
                        }
                        syncTaskStateToUI()
                    }
                }
            } else {
                transcriptBuffer += text
                state.liveTranscript = transcriptBuffer
            }

        case .responseCreated:
            responseInFlight = true
            if turnPromptSentAt == nil {
                turnPromptSentAt = CFAbsoluteTimeGetCurrent()
                turnFirstTokenRecorded = false
                turnFirstCommandDispatchRecorded = false
            }
            if config.commandProtocol == .wire {
                resetWireResponseState()
            }
            telemetry.logWSEvent(direction: "recv", eventType: "response.created")
            telemetry.markClock(.feedback)
            syncVisionActivity()

        case .assistantTextDelta(let delta):
            recordFirstTokenTimingIfNeeded()
            if config.commandProtocol == .wire {
                wireDidConsumeDeltaInResponse = true
                let commands = wireParser.feed(delta)
                if !commands.isEmpty {
                    handleWireCommands(commands)
                }
            } else {
                if state.phase == .thinking || state.phase == .listening {
                    state.phase = .responding
                }
                let isFirstToken = streamingBuffer.isEmpty
                streamingBuffer += delta
                if isFirstToken {
                    telemetry.logAssistantFirstToken(delta)
                }
                state.streamingAnswer = streamingBuffer
                state.showAnswerPlatter = true
            }

        case .assistantAudioDelta(let pcmData):
            guard config.outputAudioEnabled else { break }
            if state.phase == .thinking || state.phase == .listening {
                state.phase = .responding
            }
            if !audio.running && audioStartHook == nil && NSClassFromString("XCTestCase") == nil {
                try? audio.startPlaybackOnly()
            }
            audio.enqueueOutputPCM16(pcmData)

        case .assistantTextDone(let full):
            if config.commandProtocol == .wire {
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
            } else if !full.isEmpty {
                streamingBuffer = full
                state.streamingAnswer = full
                state.showAnswerPlatter = true
                recordCleanAssistantReply(full)
            }

        case .functionCall(let callID, let name, let argsJSON):
            telemetry.logWSEvent(
                direction: "recv",
                eventType: "response.function_call_arguments.done",
                fields: ["detail": "\(name) (\(callID))", "tool": name, "call_id": callID]
            )
            telemetry.markClock(.feedback)
            recordFirstCommandDispatchTimingIfNeeded(toolName: name)
            pendingToolQueue.append(PendingToolCall(callID: callID, name: name, argumentsJSON: argsJSON))
            startToolRunnerIfNeeded(epoch: turnEpoch)

        case .responseDone:
            responseInFlight = false
            telemetry.logWSEvent(direction: "recv", eventType: "response.done")

            if awaitingCancelledResponseDone {
                // Prior cancelled response closed while an overlapping `speechStopped` turn is still
                // preparing its screen attachment before calling `createResponse()`.
                awaitingCancelledResponseDone = false
                if config.commandProtocol == .wire {
                    resetWireResponseState()
                }
                syncVisionActivity()
                return
            }

            // If a deferred `response.create` is waiting for the prior response to close
            // (after tool queue drain OR after cancelling an overlapping voice turn), fire it now.
            if pendingResponseCreateAfterDone && pendingToolQueue.isEmpty && toolRunnerTask == nil {
                pendingResponseCreateAfterDone = false
                if config.commandProtocol == .wire {
                    resetWireResponseState()
                }
                let epoch = turnEpoch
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
                    self.responseInFlight = true
                    self.beginProtocolTurnTiming()
                    self.syncVisionActivity()
                    do {
                        try await self.realtime.createResponse()
                    } catch {
                        self.responseInFlight = false
                        self.syncVisionActivity()
                        self.telemetry.logError(error.localizedDescription, context: "deferredCreateResponse")
                        self.finishTurnIfAwaiting(reply: self.streamingBuffer, error: error.localizedDescription)
                    }
                }
                return
            }

            if config.commandProtocol == .wire {
                let flushed = wireParser.finish()
                if !flushed.isEmpty {
                    handleWireCommands(flushed)
                }
                if toolRunnerTask != nil || !pendingToolQueue.isEmpty {
                    syncVisionActivity()
                    return
                }
                if shouldSendWireContinuation() {
                    dispatchWireContinuation(epoch: turnEpoch)
                    return
                }
                if !streamingBuffer.isEmpty && latestAssistantReply != streamingBuffer {
                    recordCleanAssistantReply(streamingBuffer)
                }
                resetWireResponseState()
                finalizeCompletedTurn()
                return
            }

            // Keep working UI active while queued tool calls are still draining.
            if toolRunnerTask != nil || !pendingToolQueue.isEmpty {
                syncVisionActivity()
                return
            }
            finalizeCompletedTurn()

        case .error(let msg):
            responseInFlight = false
            pendingResponseCreateAfterDone = false
            awaitingCancelledResponseDone = false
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
            syncVisionActivity()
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
                wireDoneReceivedInResponse = true
                if let summary = summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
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

            case .tool(let rawLine, _, let toolName, let argsJSON):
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
                        isWire: true,
                        rawWireLine: rawLine
                    )
                )
                // Dispatch immediately during token streaming — NEVER wait for `.responseDone`.
                startToolRunnerIfNeeded(epoch: turnEpoch)
            }
        }
    }

    private func shouldSendWireContinuation() -> Bool {
        !wireExecutedResults.isEmpty && !wireDoneReceivedInResponse && stepCount < maxToolSteps
    }

    private func dispatchWireContinuation(epoch: UInt64) {
        let resultsSnapshot = wireExecutedResults
        let postJPEG = wireLatestPostActionJPEG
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

            var resolvedJPEG = postJPEG
            if resolvedJPEG == nil {
                if let cached = self.latestFrame?.jpegData {
                    resolvedJPEG = cached
                } else if self.captureFrameHook != nil || self.captureFrameWithWidthHook != nil {
                    resolvedJPEG = (await self.captureScreen(fresh: false))?.jpegData
                }
            }
            guard !Task.isCancelled, self.turnEpoch == epoch else { return }

            let payload = SkydiveWire.formatWireResultsMessage(
                results: resultsSnapshot.map { ($0.rawLine, $0.toolName, $0.ok, $0.summaryJSON) },
                hasScreenshot: resolvedJPEG != nil
            )
            self.beginProtocolTurnTiming()
            self.responseInFlight = true
            self.syncVisionActivity()
            do {
                try await self.realtime.sendUserText(payload, attachedJPEG: resolvedJPEG, triggerResponse: true)
            } catch {
                guard self.turnEpoch == epoch else { return }
                self.responseInFlight = false
                self.syncVisionActivity()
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
                self.latestFrame = captured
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

        pendingResponsesVoiceOnset = nil
        pendingResponsesVoiceOnsetTask = nil
        pendingResponsesVoiceEndpointTimestamp = nil
        speechOnsetSnapshot = nil
        speechOnsetTask = nil
        speculativePrewarmTask = nil
        isSpeechActive = false

        guard !trimmed.isEmpty else {
            state.liveTranscript = ""
            state.phase = isVoiceLiveActive ? (state.isMuted ? .muted : .listening) : .idle
            state.statusText = isVoiceLiveActive ? (state.isMuted ? "已静音" : "正在聆听…") : "就绪"
            return
        }

        transcriptBuffer = trimmed
        state.liveTranscript = ""
        state.lastUserPrompt = trimmed

        actionGate.resetEmergencyStop()
        cancelExecutionTasks(preserveSpeechOnset: true)
        let epoch = turnEpoch
        activeTurnAwaitingCompletion = true
        turnToolExecutionIndex = 0
        stepCount = 0
        failedClickCoordsByTarget.removeAll()
        streamingBuffer = ""
        state.streamingAnswer = ""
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

            let awaitedOnsetFrame = await pendingOnsetTask?.value
            let awaitedSpeculativeFrame = await pendingSpeculative?.value
            guard !Task.isCancelled, self.turnEpoch == epoch else { return }

            let targetApp: AppIdentity
            if let onset = capturedOnset, onset.onsetAppPID > 0 {
                targetApp = onset.appIdentity
            } else {
                targetApp = self.currentFrontmostApp()
            }

            // Step 1: Run zero-model FastPathCommandRouter before paying any cloud LLM round-trip.
            let taskSnap = self.taskStateMachine.snapshot()
            let hasOpenMultiTurnTask = !taskSnap.waitingInputTasks.isEmpty
                || taskSnap.activeTask != nil
                || !taskSnap.queuedTasks.isEmpty
            if self.config.fastPathEnabled,
               let fastCmd = FastPathCommandRouter.match(
                   trimmed,
                   frontmostBundleID: targetApp.bundleID,
                   frontmostAppName: targetApp.name,
                   hasWaitingInputTask: hasOpenMultiTurnTask
               ) {
                await self.executeFastPathCommand(
                    fastCmd,
                    prompt: trimmed,
                    front: targetApp,
                    epoch: epoch,
                    source: "voice",
                    speechMs: capturedSpeechMs
                )
                return
            }

            // Step 2: Otherwise attach fresh/pre-warmed screenshot + user text to ResponsesClient.
            await self.wireRealtimeEvents()
            do {
                if !(await self.realtime.connected()) {
                    try await self.realtime.connect()
                }
                guard !Task.isCancelled, self.turnEpoch == epoch else { return }

                let now = CFAbsoluteTimeGetCurrent()
                let candidates: [CapturedFrame?] = [
                    self.prewarmedFrame,
                    awaitedSpeculativeFrame,
                    capturedOnset?.prewarmedFrame,
                    awaitedOnsetFrame,
                    self.latestFrame
                ]
                let freshCached = candidates.compactMap { $0 }.first { (now - $0.capturedAt) < 3.0 }
                let frame: CapturedFrame?
                if let freshCached {
                    frame = freshCached
                } else {
                    frame = await self.captureScreen(fresh: false)
                }
                guard !Task.isCancelled, self.turnEpoch == epoch else { return }

                self.latestFrame = frame
                self.prewarmedFrame = nil
                self.turnDefaultTargetApp = targetApp

                self.telemetry.newTurn(source: "voice", prompt: trimmed, frontmostApp: targetApp.name)
                self.hasActiveTurn = true
                self.telemetry.markClock(
                    .endpoint,
                    at: endpointTs,
                    explicitMs: Double(self.config.vadSilenceMs)
                )
                self.telemetry.logUserInput(source: "voice", text: trimmed, isFinal: true, speechMs: capturedSpeechMs)
                if let jpeg = frame?.jpegData {
                    _ = self.telemetry.saveScreenshot(jpeg, step: 0, action: "input")
                }

                let (_, promptContext) = self.startNewTask(
                    request: trimmed,
                    source: .voice,
                    frontmostApp: targetApp.name,
                    recordUserTextItem: true
                )
                let enriched = Self.formatEnrichedUserMessage(
                    prompt: trimmed,
                    app: targetApp,
                    memoryContext: promptContext
                )
                self.responseInFlight = true
                self.beginProtocolTurnTiming()
                self.syncVisionActivity()
                if frame?.jpegData != nil {
                    self.telemetry.recordFrameToModel()
                }
                try await self.realtime.sendUserText(enriched, attachedJPEG: frame?.jpegData, triggerResponse: true)
            } catch {
                guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                self.responseInFlight = false
                self.syncVisionActivity()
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

        ensureStoreSessionStarted()
        if activeTaskID == nil
            && !taskToolsInvokedInTurn
            && !preserveOpenTasksOnResponseDone
            && taskStateMachine.snapshot().isEmpty
            && !state.lastUserPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let front = resolveFrontmostApp().name
            _ = startNewTask(
                request: state.lastUserPrompt,
                source: isVoiceLiveActive ? .voice : .text,
                frontmostApp: front,
                recordUserTextItem: true
            )
        }
        let taskIDs = activeTaskID.map { [$0] } ?? []
        _ = try? taskStore.appendHistoryItem(
            kind: .assistantReply,
            taskIDs: taskIDs,
            text: trimmed
        )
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
        syncVisionActivity()
        finishTurnIfAwaiting(reply: streamingBuffer, error: state.lastError)
    }

    // MARK: - Strict FIFO serial tool execution loop

    private func startToolRunnerIfNeeded(epoch: UInt64) {
        guard toolRunnerTask == nil else { return }
        toolRunnerTask = Task { [weak self] in
            await self?.drainToolQueue(epoch: epoch)
        }
        syncVisionActivity()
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
            syncVisionActivity()
            return
        }

        if config.commandProtocol == .wire {
            // In Skydive-Wire mode, wait for `.responseDone` so we observe all streamed commands and any `done`.
            if responseInFlight {
                syncVisionActivity()
                return
            }
            if shouldSendWireContinuation() {
                dispatchWireContinuation(epoch: epoch)
            } else {
                if !streamingBuffer.isEmpty && latestAssistantReply != streamingBuffer {
                    recordCleanAssistantReply(streamingBuffer)
                }
                resetWireResponseState()
                finalizeCompletedTurn()
            }
            return
        }

        // Send exactly ONE `response.create` after the entire tool queue drains.
        // If the server has not yet emitted `response.done` for the tool-emitting response,
        // defer until `.responseDone` so we never trigger `active response in progress`.
        if responseInFlight {
            pendingResponseCreateAfterDone = true
            syncVisionActivity()
        } else {
            responseInFlight = true
            syncVisionActivity()
            do {
                try await realtime.createResponse()
            } catch {
                if self.turnEpoch == epoch {
                    responseInFlight = false
                    syncVisionActivity()
                    telemetry.logError(error.localizedDescription, context: "toolQueueCreateResponse")
                    finishTurnIfAwaiting(reply: streamingBuffer, error: error.localizedDescription)
                }
            }
        }
    }

    private func capturePostActionFrame(beforeThumbnail: [UInt8]?, timeoutMs: Int = 900) async -> (changed: Bool, jpeg: Data?) {
        let hasTestCaptureHook = (captureFrameHook != nil || captureFrameWithWidthHook != nil)
        if config.visionTieredEnabled && !hasTestCaptureHook {
            let (changed, afterFrame, _) = await visionPipeline.capturePostActionSettled(
                beforeFrame: latestFrame,
                beforeThumbnail: beforeThumbnail,
                timeoutMs: timeoutMs,
                skipLivePolling: false
            )
            if Task.isCancelled { return (changed, nil) }
            if let afterFrame {
                let enriched = enrichFrameContext(afterFrame)
                latestFrame = enriched
                return (changed, enriched.jpegData)
            }
            return (changed, nil)
        }

        let changed: Bool
        if let hook = lumaChangedHook {
            changed = await hook()
        } else if let thumb = beforeThumbnail, !hasTestCaptureHook {
            changed = await ScreenCaptureManager.shared.waitSettled(beforeThumbnail: thumb, timeoutMs: timeoutMs)
        } else {
            try? await Task.sleep(nanoseconds: 120_000_000)
            changed = true
        }
        if Task.isCancelled { return (changed, nil) }
        if let after = await captureScreen(fresh: true) {
            latestFrame = after
            return (changed, after.jpegData)
        }
        return (changed, nil)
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
            if call.isWire {
                wireExecutedResults.append(
                    WireCommandResult(
                        rawLine: call.rawWireLine ?? name,
                        toolName: name,
                        ok: false,
                        summaryJSON: err
                    )
                )
            } else {
                try? await realtime.sendToolOutput(callID: callID, outputJSON: err, attachedJPEG: nil, triggerResponse: false)
            }
            return
        }

        let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any]) ?? [:]
        let currentStep = stepCount
        state.phase = .working
        state.statusText = toolStatusLabel(name, args: args)

        ensureStoreSessionStarted()
        let taskIDs = activeTaskID.map { [$0] } ?? []
        let beforeFrontName = resolveFrontmostApp().name
        let beforeAppForLog = beforeFrontName
        let commandItem = try? taskStore.appendHistoryItem(
            kind: .command,
            taskIDs: taskIDs,
            callID: callID,
            toolName: name,
            arguments: String(argsJSON.prefix(4000)),
            frontmostApp: beforeFrontName
        )

        let guardObj = InterruptGuard(escapeDetector: actionGate.escapeDetector)
        var attachedJPEG: Data? = nil
        var resultDict: [String: Any] = ["ok": true]
        var logSource: String? = nil
        var logX: Double? = nil
        var logY: Double? = nil
        var logImgX: Int? = nil
        var logImgY: Int? = nil
        var logImgW: Int? = nil
        var logImgH: Int? = nil
        var logScreenChanged: Bool? = nil
        var logTarget: String? = args["target"] as? String
        var preFrameRelPath: String? = nil
        var postFrameRelPath: String? = nil
        var groundScreenshot: String? = nil
        let dockCheckFn = self.dockCheckHook

        let isMutatingAction = Self.isDesktopActionTool(name, args: args)
        if isMutatingAction && name != "click", let preJPEG = latestFrame?.jpegData {
            preFrameRelPath = activeSessionRecorder?.saveStepFrame(
                step: currentStep,
                phase: .pre,
                jpegData: preJPEG,
                action: name
            )?.relativePath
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
                let detail = args["detail"] as? String
                let explicitMaxW = (args["max_width"] as? NSNumber)?.intValue
                let requestedWidth = Self.resolveSeeScreenMaxWidth(detail: detail, explicitMaxWidth: explicitMaxW)
                let roiRect: CGRect?
                if let rx = (args["roi_x"] as? NSNumber)?.doubleValue,
                   let ry = (args["roi_y"] as? NSNumber)?.doubleValue,
                   let rw = (args["roi_width"] as? NSNumber)?.doubleValue,
                   let rh = (args["roi_height"] as? NSNumber)?.doubleValue,
                   rw >= 16, rh >= 16 {
                    roiRect = CGRect(x: rx, y: ry, width: rw, height: rh)
                } else {
                    roiRect = nil
                }
                let aroundCursor = (args["around_cursor"] as? Bool) ?? false
                let captured: CapturedFrame?
                if config.visionTieredEnabled {
                    captured = await visionPipeline.captureExplicitSniper(
                        roiScreenRect: roiRect,
                        aroundCursor: aroundCursor,
                        maxWidth: requestedWidth
                    )
                } else {
                    captured = await captureScreen(fresh: true, maxWidth: requestedWidth, roiScreenRect: roiRect)
                }
                if let frame = captured.map({ enrichFrameContext($0) }) {
                    latestFrame = frame
                    attachedJPEG = frame.jpegData
                    let front = currentFrontmostApp()
                    var res: [String: Any] = [
                        "ok": true,
                        "frontmost_app": front.name,
                        "image_width": frame.geometry.imageWidth,
                        "image_height": frame.geometry.imageHeight,
                        "requested_max_width": requestedWidth,
                        "frame_generation": frame.frameGeneration
                    ]
                    if let shortcuts = ToolSchemas.shortcutContext(bundleID: front.bundleID, appName: front.name) {
                        res["app_shortcuts"] = shortcuts
                    }
                    resultDict = res
                } else {
                    resultDict = ["ok": false, "error": "屏幕录制权限未授权或截屏失败"]
                }

            case "read_text":
                let scan = (args["scan"] as? String) ?? "viewport"
                if let frame = await captureScreen(fresh: false, maxWidth: ScreenCaptureManager.highDetailMaxWidth) {
                    latestFrame = frame
                    var combined = ""
                    if scan == "full" {
                        let axText = await DesktopActions.performOffMain { AXInspector.shared.readFullAXText() }
                        if !axText.isEmpty { combined += "[Accessibility Tree]\n\(axText)\n\n" }
                    }
                    let ocr = await VisionOCR.recognize(in: frame.cgImage, fast: false)
                    combined += "[Vision OCR]\n" + VisionOCR.formatViewportText(ocr)
                    resultDict = ["ok": true, "text": String(combined.prefix(8000))]
                } else {
                    resultDict = ["ok": false, "error": "无法截取屏幕文本"]
                }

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
                let inspectedBundleID: String
                if let requestedApp, !requestedApp.isEmpty,
                   let running = DesktopActions.findRunningRegularApp(named: requestedApp) {
                    resolvedPID = running.processIdentifier
                    inspectedAppName = running.localizedName ?? requestedApp
                    inspectedBundleID = running.bundleIdentifier ?? front.bundleID
                } else {
                    resolvedPID = front.pid
                    inspectedAppName = front.name
                    inspectedBundleID = front.bundleID
                }
                let frame = await captureScreen(fresh: false)
                if let frame { latestFrame = frame }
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
                var res: [String: Any] = [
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
                if let shortcuts = ToolSchemas.shortcutContext(bundleID: inspectedBundleID, appName: inspectedAppName) {
                    res["app_shortcuts"] = shortcuts
                }
                resultDict = res

            case "click":
                let target = args["target"] as? String
                let elID = args["element_id"] as? Int
                let rx = (args["x"] as? NSNumber)?.doubleValue
                let ry = (args["y"] as? NSNumber)?.doubleValue
                let button = (args["button"] as? String) ?? "left"
                let count = (args["count"] as? Int) ?? 1
                let mods = (args["modifiers"] as? [String]) ?? []
                let explicitEscalate = (args["escalate"] as? Bool) ?? false

                guard var frame = await ensureFrame() else {
                    resultDict = ["ok": false, "error": "无可用屏幕帧"]
                    break
                }

                let allowSystemChrome = ActionGate.targetAllowsSystemChrome(target)
                let usesExplicitRef = (elID != nil || ElementGrounder.parseHashID(target) != nil || (target == nil && rx != nil && ry != nil))
                let liveWindowSnap: WindowSnapshot? = clickActionHook == nil
                    ? await DesktopActions.performOffMain { ActionGate.captureActiveWindowSnapshot() }
                    : nil
                let frameCheck = actionGate.validateFrame(
                    frame,
                    currentWindow: liveWindowSnap,
                    allowWindowChange: allowSystemChrome
                )
                if case .blocked(let reason, let message) = frameCheck {
                    if usesExplicitRef {
                        // Refuse blind click against stale #element_id or raw coordinates from an expired/drifted frame.
                        if let fresh = await captureScreen(fresh: true, maxWidth: ScreenCaptureManager.highDetailMaxWidth) {
                            latestFrame = fresh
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
                    } else if let fresh = await captureScreen(fresh: true, maxWidth: ScreenCaptureManager.highDetailMaxWidth) {
                        latestFrame = fresh
                        frame = fresh
                    }
                }

                let front = currentFrontmostApp()
                let beforeApp = front.name
                let activeWinFrame = resolveActiveWindowFrame(pid: front.pid)
                let targetKey = (target ?? elID.map { "#\($0)" } ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                logTarget = target ?? elID.map { "#\($0)" }
                let excludeCoords = targetKey.isEmpty ? [] : (failedClickCoordsByTarget[targetKey] ?? [])
                let shouldEscalate = explicitEscalate || !excludeCoords.isEmpty
                groundScreenshot = telemetry.saveScreenshot(frame.jpegData, step: stepCount, action: "ground")

                let grounded: GroundedPoint?
                if let hook = groundElementHook {
                    grounded = await hook(target, elID, rx, ry, frame, front.pid, beforeApp, shouldEscalate, excludeCoords)
                } else {
                    grounded = await ElementGrounder.locate(
                        target: target,
                        elementID: elID,
                        rawX: rx,
                        rawY: ry,
                        frame: frame,
                        pid: front.pid,
                        frontmostAppName: beforeApp,
                        escalate: shouldEscalate,
                        excludeCoords: excludeCoords,
                        cloudGrounder: cloudGrounder,
                        telemetry: telemetry,
                        groundScreenshot: groundScreenshot,
                        dockCheck: dockCheckFn
                    )
                }

                if let grounded {
                    if Task.isCancelled || self.turnEpoch != epoch { return }
                    logSource = grounded.source
                    logX = grounded.screenPoint.x
                    logY = grounded.screenPoint.y
                    let imgPt = frame.geometry.toImage(screenX: grounded.screenPoint.x, screenY: grounded.screenPoint.y)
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
                    // when the user/model did not explicitly target system chrome (Dock / menu bar / desktop).
                    if !ElementGrounder.targetsSystemChrome(target ?? "") && isPointInDock(grounded.screenPoint) {
                        if !targetKey.isEmpty {
                            var prev = failedClickCoordsByTarget[targetKey] ?? []
                            prev.append(imgPt)
                            failedClickCoordsByTarget[targetKey] = prev
                        }
                        attachedJPEG = frame.jpegData
                        logScreenChanged = false
                        let sx = Int(round(grounded.screenPoint.x))
                        let sy = Int(round(grounded.screenPoint.y))
                        telemetry.logDockIntercept(
                            target: target ?? (elID.map { "#\($0)" } ?? "click"),
                            blockedCount: 1,
                            chosenInActiveWindow: false,
                            x: grounded.screenPoint.x,
                            y: grounded.screenPoint.y,
                            reason: "hard_dock_click_blocked",
                            frontmostApp: beforeApp
                        )
                        resultDict = [
                            "ok": false,
                            "blocked_dock_click": true,
                            "source": grounded.source,
                            "screen_x": sx,
                            "screen_y": sy,
                            "frontmost_app": beforeApp,
                            "active_window_visible": activeWinFrame != nil,
                            "error": "定位落点 (\(sx), \(sy)) 位于 macOS Dock 区域而非当前应用「\(beforeApp)」窗口内，已拦截以防误打开系统应用。请先确认目标应用已有可见窗口（使用 open_app 或 manage_windows 唤出），若仍不可见请直接告知用户，切勿点击 Dock。"
                        ]
                        break
                    }

                    let beforeThumb = frame.thumbnail
                    let hitDesc: String
                    let nextGen: UInt64
                    let clickLabel = target ?? (elID.map { "#\($0)" } ?? "点击")
                    telemetry.logPointer(
                        kind: "cursor",
                        x: grounded.screenPoint.x,
                        y: grounded.screenPoint.y,
                        label: clickLabel
                    )
                    if let clickHook = clickActionHook {
                        hitDesc = ""
                        telemetry.markClock(.action)
                        await clickHook(grounded.screenPoint, button, count, mods)
                        nextGen = actionGate.advanceGeneration(reason: "click")
                    } else {
                        let savedCursor = DesktopActions.currentCursor()
                        state.agentCursorVisible = true
                        state.agentActionLabel = clickLabel
                        state.agentCursorTarget = grounded.screenPoint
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

                        // Final 1ms pre-click hard verification: confirm AX element at (x, y) belongs to target PID
                        let hitCheck: ActionGateDecision
                        if let gateHook = clickTargetGateHook {
                            hitCheck = gateHook(grounded.screenPoint, front.pid, target, allowSystemChrome)
                        } else {
                            hitCheck = await DesktopActions.performOffMain { [actionGate = self.actionGate] in
                                actionGate.verifyClickTarget(
                                    at: grounded.screenPoint,
                                    expectedPID: front.pid,
                                    targetDescription: target,
                                    allowSystemChrome: allowSystemChrome
                                )
                            }
                        }
                        if case .blocked(let reason, let message) = hitCheck {
                            if let fresh = await captureScreen(fresh: true, maxWidth: ScreenCaptureManager.highDetailMaxWidth) {
                                latestFrame = fresh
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

                        state.triggerClickRipple(at: grounded.screenPoint)
                        GlassChimes.shared.play(.click)
                        hitDesc = await DesktopActions.performOffMain {
                            AXInspector.shared.elementAt(screenPoint: grounded.screenPoint)
                        } ?? ""
                        telemetry.markClock(.action)
                        let clickedOK = await DesktopActions.clickAsync(
                            at: grounded.screenPoint,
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

                    let (changed, postJPEG) = await capturePostActionFrame(beforeThumbnail: beforeThumb, timeoutMs: 750)
                    let (outboundPostJPEG, pointerMarkerHint) = Self.prepareOutboundPointerMarker(
                        postFrame: latestFrame,
                        postJPEG: postJPEG,
                        screenPoint: grounded.screenPoint,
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

                    let afterApp = currentFrontmostApp().name
                    let normalizedY = imgPt.y / Double(max(1, frame.geometry.imageHeight))
                    var outcome = Self.evaluateClickOutcome(
                        source: grounded.source,
                        screenPoint: grounded.screenPoint,
                        imagePoint: imgPt,
                        normalizedY: normalizedY,
                        hitDesc: hitDesc,
                        screenChanged: changed,
                        beforeApp: beforeApp,
                        afterApp: afterApp,
                        target: target,
                        targetKey: targetKey,
                        failedCoordsByTarget: &failedClickCoordsByTarget
                    )
                    outcome["frame_generation"] = nextGen
                    if let pointerMarkerHint {
                        outcome["pointer_marker"] = pointerMarkerHint
                    }
                    let unexpectedSwitch = (outcome["app_switched_unexpectedly"] as? Bool) ?? false
                    telemetry.logFocusCheck(
                        beforeApp: beforeApp,
                        afterApp: afterApp,
                        unexpectedSwitch: unexpectedSwitch,
                        dockStrip: normalizedY > 0.88,
                        target: logTarget,
                        x: grounded.screenPoint.x,
                        y: grounded.screenPoint.y
                    )
                    if unexpectedSwitch && normalizedY > 0.88 {
                        telemetry.logDockIntercept(
                            target: logTarget ?? "unknown",
                            blockedCount: 1,
                            chosenInActiveWindow: false,
                            x: grounded.screenPoint.x,
                            y: grounded.screenPoint.y,
                            reason: "unexpected_app_switch_in_dock_strip",
                            frontmostApp: beforeApp
                        )
                    }
                    resultDict = outcome
                } else {
                    resultDict = ["ok": false, "error": "未能定位目标元素：\(target ?? "unknown")"]
                }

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
                let target = args["target"] as? String
                let rx = (args["x"] as? NSNumber)?.doubleValue
                let ry = (args["y"] as? NSNumber)?.doubleValue
                await enforceExternalAppFocusBeforeMutation()
                let beforeThumb = latestFrame?.thumbnail
                var pt: CGPoint? = nil
                if let t = target, let frame = await ensureFrame() {
                    let front = currentFrontmostApp()
                    groundScreenshot = telemetry.saveScreenshot(frame.jpegData, step: stepCount, action: "ground")
                    pt = (await ElementGrounder.locate(
                        target: t,
                        elementID: nil,
                        rawX: nil,
                        rawY: nil,
                        frame: frame,
                        pid: front.pid,
                        frontmostAppName: front.name,
                        cloudGrounder: cloudGrounder,
                        telemetry: telemetry,
                        groundScreenshot: groundScreenshot,
                        dockCheck: dockCheckFn
                    ))?.screenPoint
                } else if let rx, let ry, let frame = await ensureFrame() {
                    pt = frame.geometry.toScreen(imgX: rx, imgY: ry)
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
                if var frame = await ensureFrame() {
                    let liveWindowSnap = await DesktopActions.performOffMain {
                        ActionGate.captureActiveWindowSnapshot()
                    }
                    let usesRawCoords = (args["from_target"] == nil && args["from_x"] != nil)
                        || (args["to_target"] == nil && args["to_x"] != nil)
                    if case .blocked(let reason, let message) = actionGate.validateFrame(frame, currentWindow: liveWindowSnap) {
                        if usesRawCoords {
                            if let fresh = await captureScreen(fresh: true, maxWidth: ScreenCaptureManager.highDetailMaxWidth) {
                                latestFrame = fresh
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
                        } else if let fresh = await captureScreen(fresh: true, maxWidth: ScreenCaptureManager.highDetailMaxWidth) {
                            latestFrame = fresh
                            frame = fresh
                        }
                    }
                    let front = currentFrontmostApp()
                    groundScreenshot = telemetry.saveScreenshot(frame.jpegData, step: stepCount, action: "ground")
                    let p1 = await ElementGrounder.locate(
                        target: args["from_target"] as? String,
                        elementID: nil,
                        rawX: (args["from_x"] as? NSNumber)?.doubleValue,
                        rawY: (args["from_y"] as? NSNumber)?.doubleValue,
                        frame: frame,
                        pid: front.pid,
                        frontmostAppName: front.name,
                        cloudGrounder: cloudGrounder,
                        telemetry: telemetry,
                        groundScreenshot: groundScreenshot,
                        dockCheck: dockCheckFn
                    )
                    let p2 = await ElementGrounder.locate(
                        target: args["to_target"] as? String,
                        elementID: nil,
                        rawX: (args["to_x"] as? NSNumber)?.doubleValue,
                        rawY: (args["to_y"] as? NSNumber)?.doubleValue,
                        frame: frame,
                        pid: front.pid,
                        frontmostAppName: front.name,
                        cloudGrounder: cloudGrounder,
                        telemetry: telemetry,
                        groundScreenshot: groundScreenshot,
                        dockCheck: dockCheckFn
                    )
                    if let a = p1?.screenPoint, let b = p2?.screenPoint {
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
                                targetDescription: args["from_target"] as? String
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
                        resultDict = ["ok": false, "error": "无法解析拖拽起点或终点"]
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
                case .failure(let err):
                    resultDict = ["ok": false, "error": err.localizedDescription]
                }

            case "open_url":
                let rawURL = (args["url"] as? String) ?? ""
                telemetry.markClock(.action)
                switch DesktopActions.openURL(rawURL) {
                case .success(let msg): resultDict = ["ok": true, "message": msg]
                case .failure(let err): resultDict = ["ok": false, "error": err.localizedDescription]
                }

            case "menu_action":
                let path = (args["path"] as? [String]) ?? []
                let requestedApp = (args["app"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let beforeThumb = latestFrame?.thumbnail
                telemetry.markClock(.action)
                if let requestedApp, !requestedApp.isEmpty,
                   !currentFrontmostApp().name.lowercased().contains(requestedApp.lowercased()) {
                    _ = await DesktopActions.performOffMain {
                        AXInspector.shared.focusWindow(appName: requestedApp, titleContains: nil)
                    }
                    try? await Task.sleep(nanoseconds: 120_000_000)
                }
                let res = await DesktopActions.performOffMain {
                    AXInspector.shared.triggerMenuAction(path: path)
                }
                switch res {
                case .success(let msg):
                    let nextGen = actionGate.advanceGeneration(reason: "menu_action")
                    let (changed, postJPEG) = await capturePostActionFrame(beforeThumbnail: beforeThumb, timeoutMs: 700)
                    attachedJPEG = postJPEG
                    logScreenChanged = changed
                    if let postJPEG {
                        postFrameRelPath = activeSessionRecorder?.saveStepFrame(step: currentStep, phase: .post, jpegData: postJPEG, action: name)?.relativePath
                    }
                    resultDict = [
                        "ok": true,
                        "message": msg,
                        "screen_changed": changed,
                        "frame_generation": nextGen,
                        "frontmost_app": currentFrontmostApp().name
                    ]
                case .failure(let err):
                    resultDict = ["ok": false, "error": err.localizedDescription]
                }

            case "manage_windows":
                let action = (args["action"] as? String) ?? "list"
                if action == "focus" {
                    let beforeThumb = latestFrame?.thumbnail
                    let appArg = args["app"] as? String
                    let titleArg = args["title"] as? String
                    telemetry.markClock(.action)
                    let msg = await DesktopActions.performOffMain {
                        AXInspector.shared.focusWindow(appName: appArg, titleContains: titleArg)
                    }
                    let nextGen = actionGate.advanceGeneration(reason: "focus_window")
                    let (changed, postJPEG) = await capturePostActionFrame(beforeThumbnail: beforeThumb, timeoutMs: 650)
                    attachedJPEG = postJPEG
                    logScreenChanged = changed
                    if let postJPEG {
                        postFrameRelPath = activeSessionRecorder?.saveStepFrame(step: currentStep, phase: .post, jpegData: postJPEG, action: name)?.relativePath
                    }
                    let front = resolveFrontmostApp()
                    turnDefaultTargetApp = AppIdentity(name: front.name, bundleID: front.bundleID, pid: front.pid)
                    var res: [String: Any] = [
                        "ok": true,
                        "message": msg,
                        "screen_changed": changed,
                        "frame_generation": nextGen,
                        "frontmost_app": front.name
                    ]
                    if let appArg, !appArg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        let running = DesktopActions.findRunningRegularApp(named: appArg)
                        let status = Self.evaluateOpenAppStatus(
                            requestedApp: appArg,
                            resolvedPID: running?.processIdentifier,
                            resolvedAppName: running?.localizedName,
                            frontmost: front,
                            windows: resolveWindowsList(),
                            capturedDisplayRect: latestFrame?.geometry.screenRect
                        )
                        for (k, v) in status {
                            res[k] = v
                        }
                    }
                    resultDict = res
                } else {
                    let list = resolveWindowsList().prefix(25).map { w in
                        "\(w.appName): \"\(w.title)\" @(\(Int(w.frame.minX)),\(Int(w.frame.minY)) \(Int(w.frame.width))x\(Int(w.frame.height)))\(w.isFrontmost ? " [FRONT]" : "")"
                    }
                    resultDict = ["ok": true, "windows": list]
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
                let target = args["target"] as? String
                let elID = args["element_id"] as? Int
                let caption = args["caption"] as? String
                if let frame = await ensureFrame() {
                    let front = resolveFrontmostApp()
                    groundScreenshot = telemetry.saveScreenshot(frame.jpegData, step: stepCount, action: "ground")
                    if let grounded = await ElementGrounder.locate(
                        target: target,
                        elementID: elID,
                        rawX: nil,
                        rawY: nil,
                        frame: frame,
                        pid: front.pid,
                        frontmostAppName: front.name,
                        cloudGrounder: cloudGrounder,
                        telemetry: telemetry,
                        groundScreenshot: groundScreenshot,
                        dockCheck: dockCheckFn
                    ) {
                        logSource = grounded.source
                        logX = grounded.screenPoint.x
                        logY = grounded.screenPoint.y
                        let rect = grounded.bounds ?? CGRect(x: grounded.screenPoint.x - 48, y: grounded.screenPoint.y - 24, width: 96, height: 48)
                        state.addHighlight(screenRect: rect, caption: caption ?? target ?? "")
                        telemetry.logPointer(
                            kind: "highlight",
                            x: grounded.screenPoint.x,
                            y: grounded.screenPoint.y,
                            label: caption ?? target
                        )
                        resultDict = ["ok": true, "highlighted": target ?? "#\(elID ?? 0)"]
                    } else {
                        resultDict = ["ok": false, "error": "未能定位高亮目标"]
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

            case "draw_shape":
                let clearExisting = (args["clear_existing"] as? Bool) ?? (args["clear"] as? Bool) ?? false
                if clearExisting {
                    state.clearShapes()
                }
                if clearExisting && (args["shape"] as? String) == nil && (args["kind"] as? String) == nil {
                    resultDict = ["ok": true, "cleared": true, "shape_count": state.drawnShapes.count]
                } else {
                    let displayGeometry: DisplayGeometry
                    if let frameGeo = latestFrame?.geometry {
                        displayGeometry = frameGeo
                    } else {
                        let mainID = CGMainDisplayID()
                        let bounds = CGDisplayBounds(mainID)
                        displayGeometry = DisplayGeometry(
                            displayID: mainID,
                            originX: Double(bounds.origin.x),
                            originY: Double(bounds.origin.y),
                            screenWidth: max(1.0, Double(bounds.width)),
                            screenHeight: max(1.0, Double(bounds.height)),
                            imageWidth: max(1, Int(bounds.width.rounded())),
                            imageHeight: max(1, Int(bounds.height.rounded()))
                        )
                    }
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
                        logSource = "ink_canvas"
                        resultDict = payload
                    case .failure(let err):
                        resultDict = ["ok": false, "error": err.localizedDescription]
                    }
                }

            case "clear_shapes":
                state.clearShapes()
                resultDict = ["ok": true, "shape_count": 0]

            case "run_actions":
                let batch = await executeRunActions(
                    args: args,
                    currentStep: currentStep,
                    guardObj: guardObj,
                    epoch: epoch
                )
                if Task.isCancelled || self.turnEpoch != epoch { return }
                resultDict = batch.result
                attachedJPEG = batch.attachedJPEG
                logScreenChanged = batch.screenChanged
                postFrameRelPath = batch.postFrameRelPath

            case "wait":
                let secs = min(3.0, max(0.05, (args["seconds"] as? NSNumber)?.doubleValue ?? 0.6))
                try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
                resultDict = ["ok": true, "waited": secs]

            case "search_memory":
                let query = (args["query"] as? String) ?? ""
                let limit = (args["limit"] as? Int) ?? 5
                do {
                    let hits = try taskStore.searchMemory(query: query, limit: limit, touchLastAccessed: true)
                    let taskEntries: [[String: Any]] = hits.tasks.map { hit in
                        var entry: [String: Any] = [
                            "id": hit.task.id,
                            "title": hit.task.title,
                            "request": hit.task.request,
                            "state": hit.task.state.rawValue,
                            "source": hit.task.source.rawValue,
                            "apps_used": hit.task.appsUsed,
                            "last_accessed": hit.task.lastAccessed,
                            "score": (hit.score * 100.0).rounded() / 100.0
                        ]
                        if let summary = hit.task.summary {
                            entry["summary"] = summary
                        }
                        return entry
                    }
                    let fileEntries: [[String: Any]] = hits.files.map { hit in
                        var entry: [String: Any] = [
                            "id": hit.file.id,
                            "revision": hit.file.revision,
                            "title": hit.file.title,
                            "content": hit.file.content,
                            "updated": hit.file.updated,
                            "score": (hit.score * 100.0).rounded() / 100.0
                        ]
                        if let owner = hit.file.ownerTaskID {
                            entry["owner_task_id"] = owner
                        }
                        return entry
                    }
                    resultDict = [
                        "ok": true,
                        "query": hits.query,
                        "count": hits.totalCount,
                        "tasks": taskEntries,
                        "files": fileEntries
                    ]
                } catch {
                    resultDict = ["ok": false, "error": error.localizedDescription]
                }

            case "save_memory":
                let title = ((args["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let content = ((args["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let requestedTaskID = (args["task_id"] as? NSNumber)?.int64Value ?? activeTaskID
                if content.isEmpty {
                    resultDict = ["ok": false, "error": "content 不能为空"]
                } else {
                    do {
                        let linkedItems = commandItem.map { [$0.id] } ?? []
                        let linkedTasks = requestedTaskID.map { [$0] } ?? []
                        let saved = try taskStore.saveFile(
                            title: title.isEmpty ? TaskStore.deriveTitle(from: content, maxChars: 36) : title,
                            content: content,
                            ownerTaskID: requestedTaskID,
                            linkedTaskIDs: linkedTasks,
                            linkedItemIDs: linkedItems
                        )
                        var res: [String: Any] = [
                            "ok": true,
                            "file_id": saved.id,
                            "revision": saved.revision,
                            "title": saved.title,
                            "wire_bytes": saved.wireBytes
                        ]
                        if let owner = saved.ownerTaskID {
                            res["owner_task_id"] = owner
                        }
                        resultDict = res
                    } catch {
                        resultDict = ["ok": false, "error": error.localizedDescription]
                    }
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
        let screenMetrics = latestFrame.flatMap { ElementGrounder.liveScreenCGMetrics(for: $0.geometry.screenRect) }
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
            screenshot: postScreenshot ?? groundScreenshot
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

        let outJSON = encodeJSON(resultDict)
        if let activeID = activeTaskID, !frontName.isEmpty, frontName != "Unknown" {
            _ = try? taskStore.recordAppUsed(taskID: activeID, appName: frontName)
        }
        _ = try? taskStore.appendHistoryItem(
            kind: .commandResult,
            taskIDs: activeTaskID.map { [$0] } ?? taskIDs,
            callID: callID,
            toolName: name,
            output: String(outJSON.prefix(4000)),
            ok: ok,
            frontmostApp: frontName,
            durationMs: ms
        )

        if call.isWire {
            wireExecutedResults.append(
                WireCommandResult(
                    rawLine: call.rawWireLine ?? name,
                    toolName: name,
                    ok: ok,
                    summaryJSON: String(outJSON.prefix(1200))
                )
            )
            if let jpg = attachedJPEG {
                wireLatestPostActionJPEG = jpg
            }
        } else {
            try? await realtime.sendToolOutput(
                callID: callID,
                outputJSON: outJSON,
                attachedJPEG: attachedJPEG,
                triggerResponse: false
            )
        }
        if attachedJPEG != nil, let frame = latestFrame {
            let trigger: VisionFrameTrigger = (name == "see_screen") ? .explicitSniper : .postActionSettled
            _ = await visionPipeline.recordExternalFrameSent(
                trigger: trigger,
                tier: .highSniper,
                frame: frame,
                supportsItemDelete: realtime.supportsItemDelete
            )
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

    private func executeFastPathCommand(
        _ cmd: FastPathCommand,
        prompt: String,
        front: AppIdentity,
        epoch: UInt64,
        source: String = "text",
        speechMs: Double? = nil
    ) async {
        let t0 = CFAbsoluteTimeGetCurrent()
        turnDefaultTargetApp = front
        telemetry.newTurn(source: "\(source)_fast_path", prompt: prompt, frontmostApp: front.name)
        hasActiveTurn = true
        telemetry.markClock(.endpoint, explicitMs: 0.0)
        telemetry.logUserInput(source: source, text: prompt, isFinal: true, speechMs: speechMs)

        state.phase = .working
        state.statusText = cmd.statusLabel

        let guardObj = InterruptGuard(escapeDetector: actionGate.escapeDetector)
        let fastPathInterruptReason: String?
        if let hook = interruptCheckHook {
            fastPathInterruptReason = hook()
        } else {
            fastPathInterruptReason = guardObj.checkInterrupted() ? (guardObj.interruptReason ?? "用户打断操作") : nil
        }
        if let intReason = fastPathInterruptReason {
            _ = actionGate.inputTracker.releaseAllHeldInputsAtomically()
            state.phase = .idle
            state.statusText = "已中断"
            state.streamingAnswer = intReason
            telemetry.logToolCall(name: "fast_path.\(cmd.id)", ms: 0, ok: false, error: intReason)
            telemetry.finishTurn(status: "interrupted", error: intReason)
            hasActiveTurn = false
            finishTurnIfAwaiting(reply: intReason, error: nil)
            return
        }

        await enforceExternalAppFocusBeforeMutation()
        guard !Task.isCancelled, self.turnEpoch == epoch else { return }

        telemetry.markClock(.action)
        var actionOK = true
        switch cmd.action {
        case .pressKeys(let keys):
            if let hook = pressKeysActionHook {
                actionOK = await hook(keys, 1)
            } else {
                actionOK = await DesktopActions.pressKeysAsync(keys, repeatCount: 1, guard: guardObj)
            }
        case .scroll(let dx, let dy):
            if let hook = scrollActionHook {
                await hook(nil, dx, dy)
            } else {
                await DesktopActions.scrollAsync(at: nil, dx: dx, dy: dy, guard: guardObj)
            }
        }

        if !actionOK {
            _ = actionGate.inputTracker.releaseAllHeldInputsAtomically()
        }

        AXInspector.shared.invalidateCache()
        _ = actionGate.advanceGeneration(reason: "fast_path.\(cmd.id)")
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        telemetry.logToolCall(
            name: "fast_path.\(cmd.id)",
            ms: elapsedMs,
            ok: actionOK,
            error: actionOK ? nil : "interrupted"
        )
        telemetry.finishTurn(status: actionOK ? "ok" : "interrupted", error: actionOK ? nil : "interrupted")
        hasActiveTurn = false

        let replyText = actionOK ? cmd.statusLabel : (guardObj.interruptReason ?? "用户打断操作")
        state.streamingAnswer = replyText
        state.statusText = actionOK ? "已完成" : "已中断"
        state.phase = (source == "voice" && isVoiceLiveActive) ? (state.isMuted ? .muted : .listening) : .idle
        finishTurnIfAwaiting(reply: replyText, error: nil)
    }

    private func checkBatchStepLumaChanged(beforeThumbnail: [UInt8]?) async -> Bool {
        if let hook = lumaChangedHook {
            return await hook()
        }
        guard let before = beforeThumbnail else { return true }
        try? await Task.sleep(nanoseconds: 60_000_000)
        guard let after = await ScreenCaptureManager.shared.quickThumbnail() else { return true }
        return ScreenCaptureManager.thumbnailMAD(before, after) >= 1.6
    }

    private func executeRunActions(
        args: [String: Any],
        currentStep: Int,
        guardObj: InterruptGuard,
        epoch: UInt64
    ) async -> (result: [String: Any], attachedJPEG: Data?, screenChanged: Bool?, postFrameRelPath: String?) {
        let actions = (args["actions"] as? [[String: Any]]) ?? []
        let reason = args["reason"] as? String

        if actions.isEmpty {
            lastBatchTimings = []
            return (
                [
                    "ok": false,
                    "error": "actions 不能为空（需提供 1 到 \(Self.maxBatchActions) 步动作）",
                    "executed_steps": 0,
                    "total_steps": 0,
                    "step_results": [],
                    "saved_round_trips": 0
                ],
                nil,
                nil,
                nil
            )
        }
        if actions.count > Self.maxBatchActions {
            lastBatchTimings = []
            return (
                [
                    "ok": false,
                    "error": "单次 run_actions 最多支持 \(Self.maxBatchActions) 步，当前收到 \(actions.count) 步，请拆分为较短批次",
                    "executed_steps": 0,
                    "total_steps": actions.count,
                    "step_results": [],
                    "saved_round_trips": 0
                ],
                nil,
                nil,
                nil
            )
        }

        let batchStart = CFAbsoluteTimeGetCurrent()
        let batchStartThumb = latestFrame?.thumbnail
        var stepResults: [[String: Any]] = []
        stepResults.reserveCapacity(actions.count)
        var timings: [CommandTiming] = []
        timings.reserveCapacity(actions.count)

        var executedSteps = 0
        var stoppedAtStep: Int? = nil
        var abortReason: String? = nil
        var batchMutated = false
        var lastPointerScreenPoint: CGPoint? = nil
        var lastActionGen = actionGate.currentGeneration
        var lastStepAdvancedGen = false
        var currentFront = currentFrontmostApp()
        let dockCheckFn = self.dockCheckHook

        func pollInterrupt() -> String? {
            if let hook = interruptCheckHook {
                return hook()
            }
            if guardObj.checkInterrupted() {
                return guardObj.interruptReason ?? "用户打断操作"
            }
            return nil
        }

        for (idx, step) in actions.enumerated() {
            let stepType = ((step["type"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()

            if Task.isCancelled || self.turnEpoch != epoch {
                _ = actionGate.inputTracker.releaseAllHeldInputsAtomically()
                stoppedAtStep = idx
                abortReason = "cancelled"
                break
            }

            if let intReason = pollInterrupt() {
                _ = actionGate.inputTracker.releaseAllHeldInputsAtomically()
                let timing = CommandTiming(stepIndex: idx, type: stepType, executionMs: 0.0, ok: false)
                timings.append(timing)
                stepResults.append([
                    "step": idx,
                    "type": stepType,
                    "ok": false,
                    "interrupted": true,
                    "reason": intReason,
                    "execution_ms": 0.0
                ])
                stoppedAtStep = idx
                abortReason = "interrupted"
                break
            }

            let stepStart = CFAbsoluteTimeGetCurrent()
            let expectChange = (step["expect_screen_change"] as? Bool) ?? false
            var stepBeforeThumb: [UInt8]? = nil
            if expectChange && lumaChangedHook == nil {
                stepBeforeThumb = await ScreenCaptureManager.shared.quickThumbnail() ?? latestFrame?.thumbnail
            }

            var stepDict: [String: Any] = [:]
            var stepOK = true
            var stepAbortReason: String? = nil

            switch stepType {
            case "open_app":
                let appName = ((step["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if appName.isEmpty {
                    stepOK = false
                    stepDict["error"] = "open_app 缺少应用名称 name"
                    stepAbortReason = "invalid_arguments"
                } else {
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
                            try? await Task.sleep(nanoseconds: 220_000_000)
                        }
                        AXInspector.shared.invalidateCache()
                        lastActionGen = actionGate.advanceGeneration(reason: "run_actions.open_app")
                        lastStepAdvancedGen = true
                        batchMutated = true
                        currentFront = currentFrontmostApp()
                        turnDefaultTargetApp = currentFront
                        stepDict["message"] = msg
                        stepDict["frontmost_app"] = currentFront.name
                    case .failure(let err):
                        stepOK = false
                        stepDict["error"] = err.localizedDescription
                        stepAbortReason = "open_app_failed"
                    }
                }

            case "focus_window":
                let appArg = step["app"] as? String
                let titleArg = step["title"] as? String
                telemetry.markClock(.action)
                let msg: String
                if let hook = focusWindowActionHook {
                    msg = await hook(appArg, titleArg)
                } else {
                    msg = await DesktopActions.performOffMain {
                        AXInspector.shared.focusWindow(appName: appArg, titleContains: titleArg)
                    }
                }
                if focusWindowActionHook == nil && msg.hasPrefix("未找到") {
                    stepOK = false
                    stepDict["error"] = msg
                    stepAbortReason = "focus_window_not_found"
                } else {
                    AXInspector.shared.invalidateCache()
                    lastActionGen = actionGate.advanceGeneration(reason: "run_actions.focus_window")
                    lastStepAdvancedGen = true
                    batchMutated = true
                    currentFront = currentFrontmostApp()
                    turnDefaultTargetApp = currentFront
                    stepDict["message"] = msg
                    stepDict["frontmost_app"] = currentFront.name
                }

            case "click":
                let target = step["target"] as? String
                let elID = step["element_id"] as? Int
                let rx = (step["x"] as? NSNumber)?.doubleValue
                let ry = (step["y"] as? NSNumber)?.doubleValue
                let button = (step["button"] as? String) ?? "left"
                let count = (step["count"] as? Int) ?? 1
                let mods = (step["modifiers"] as? [String]) ?? []
                let explicitEscalate = (step["escalate"] as? Bool) ?? false

                guard let frame = await ensureFrame() else {
                    stepOK = false
                    stepDict["error"] = "无可用屏幕帧"
                    stepAbortReason = "no_frame"
                    break
                }

                let allowSystemChrome = ActionGate.targetAllowsSystemChrome(target)
                let liveWindowSnap: WindowSnapshot? = clickActionHook == nil
                    ? await DesktopActions.performOffMain { ActionGate.captureActiveWindowSnapshot() }
                    : nil
                let frameCheck = actionGate.validateFrame(
                    frame,
                    currentWindow: liveWindowSnap,
                    allowWindowChange: allowSystemChrome
                )
                if case .blocked(let reason, let message) = frameCheck {
                    stepOK = false
                    stepDict["blocked"] = true
                    stepDict["reason"] = reason.rawValue
                    stepDict["error"] = message
                    stepAbortReason = reason.rawValue
                    break
                }

                let grounded: GroundedPoint?
                if let hook = groundElementHook {
                    grounded = await hook(target, elID, rx, ry, frame, currentFront.pid, currentFront.name, explicitEscalate, [])
                } else {
                    grounded = await ElementGrounder.locate(
                        target: target,
                        elementID: elID,
                        rawX: rx,
                        rawY: ry,
                        frame: frame,
                        pid: currentFront.pid,
                        frontmostAppName: currentFront.name,
                        escalate: explicitEscalate,
                        excludeCoords: [],
                        cloudGrounder: cloudGrounder,
                        telemetry: telemetry,
                        groundScreenshot: nil,
                        dockCheck: dockCheckFn
                    )
                }

                guard let grounded else {
                    stepOK = false
                    stepDict["error"] = "未能定位目标元素：\(target ?? elID.map { "#\($0)" } ?? "unknown")"
                    stepAbortReason = "grounding_failed"
                    break
                }

                if !ElementGrounder.targetsSystemChrome(target ?? "") && isPointInDock(grounded.screenPoint) {
                    stepOK = false
                    stepDict["blocked"] = true
                    stepDict["blocked_dock_click"] = true
                    stepDict["screen_x"] = Int(round(grounded.screenPoint.x))
                    stepDict["screen_y"] = Int(round(grounded.screenPoint.y))
                    stepDict["error"] = "定位落点位于 macOS Dock 区域而非目标应用窗口内，已拦截"
                    stepAbortReason = "blocked_dock_click"
                    break
                }

                let clickExpectedPID = currentFront.pid
                let hitCheck: ActionGateDecision
                if let gateHook = clickTargetGateHook {
                    hitCheck = gateHook(grounded.screenPoint, clickExpectedPID, target, allowSystemChrome)
                } else if clickActionHook == nil {
                    hitCheck = await DesktopActions.performOffMain { [actionGate = self.actionGate] in
                        actionGate.verifyClickTarget(
                            at: grounded.screenPoint,
                            expectedPID: clickExpectedPID,
                            targetDescription: target,
                            allowSystemChrome: allowSystemChrome
                        )
                    }
                } else {
                    hitCheck = .allowed
                }
                if case .blocked(let reason, let message) = hitCheck {
                    stepOK = false
                    stepDict["blocked"] = true
                    stepDict["reason"] = reason.rawValue
                    stepDict["error"] = message
                    stepAbortReason = reason.rawValue
                    break
                }

                await enforceExternalAppFocusBeforeMutation()

                let clickLabel = target ?? (elID.map { "#\($0)" } ?? "点击")
                telemetry.logPointer(
                    kind: "cursor",
                    x: grounded.screenPoint.x,
                    y: grounded.screenPoint.y,
                    label: clickLabel
                )
                if let clickHook = clickActionHook {
                    telemetry.markClock(.action)
                    await clickHook(grounded.screenPoint, button, count, mods)
                } else {
                    let savedCursor = DesktopActions.currentCursor()
                    state.agentCursorVisible = true
                    state.agentActionLabel = clickLabel
                    state.agentCursorTarget = grounded.screenPoint
                    try? await Task.sleep(nanoseconds: Self.preClickCursorSleepNs)
                    if let intReason = pollInterrupt() {
                        _ = actionGate.inputTracker.releaseAllHeldInputsAtomically()
                        stepOK = false
                        stepDict["interrupted"] = true
                        stepDict["reason"] = intReason
                        stepAbortReason = "interrupted"
                        break
                    }
                    state.triggerClickRipple(at: grounded.screenPoint)
                    GlassChimes.shared.play(.click)
                    telemetry.markClock(.action)
                    let clickedOK = await DesktopActions.clickAsync(
                        at: grounded.screenPoint,
                        button: button,
                        count: count,
                        modifiers: mods,
                        pacing: .fast,
                        guard: guardObj
                    )
                    await DesktopActions.restoreCursorAsync(savedCursor)
                    if !clickedOK {
                        _ = actionGate.inputTracker.releaseAllHeldInputsAtomically()
                        stepOK = false
                        stepDict["interrupted"] = true
                        stepDict["reason"] = guardObj.interruptReason ?? "用户打断操作"
                        stepAbortReason = "interrupted"
                        break
                    }
                }
                AXInspector.shared.invalidateCache()
                batchMutated = true
                lastStepAdvancedGen = false
                lastPointerScreenPoint = grounded.screenPoint
                stepDict["source"] = grounded.source
                stepDict["screen_x"] = Int(round(grounded.screenPoint.x))
                stepDict["screen_y"] = Int(round(grounded.screenPoint.y))

            case "type_text":
                let text = (step["text"] as? String) ?? ""
                let submit = (step["submit"] as? Bool) ?? false
                await enforceExternalAppFocusBeforeMutation()

                let typeExpectedPID: pid_t? = currentFront.pid > 0 ? currentFront.pid : nil
                let focusCheck: ActionGateDecision
                if let gateHook = textInputGateHook {
                    focusCheck = gateHook(typeExpectedPID)
                } else if typeTextActionHook != nil {
                    focusCheck = .allowed
                } else {
                    focusCheck = await DesktopActions.performOffMain { [actionGate = self.actionGate] in
                        actionGate.verifyTextInputTarget(expectedPID: typeExpectedPID)
                    }
                }
                if case .blocked(let reason, let message) = focusCheck {
                    stepOK = false
                    stepDict["blocked"] = true
                    stepDict["reason"] = reason.rawValue
                    stepDict["error"] = message
                    stepAbortReason = reason.rawValue
                    break
                }

                telemetry.markClock(.action)
                let typedOK: Bool
                if let hook = typeTextActionHook {
                    typedOK = await hook(text, submit)
                } else {
                    typedOK = await DesktopActions.typeTextAsync(text, submit: submit, guard: guardObj)
                }
                if !typedOK {
                    _ = actionGate.inputTracker.releaseAllHeldInputsAtomically()
                    stepOK = false
                    stepDict["interrupted"] = true
                    stepDict["reason"] = guardObj.interruptReason ?? "用户打断操作"
                    stepAbortReason = "interrupted"
                    break
                }
                AXInspector.shared.invalidateCache()
                batchMutated = true
                lastStepAdvancedGen = false
                stepDict["typed_chars"] = text.count
                stepDict["submitted"] = submit

            case "press_keys":
                let keys = ((step["keys"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let rep = (step["repeat"] as? Int) ?? 1
                if keys.isEmpty {
                    stepOK = false
                    stepDict["error"] = "press_keys 缺少按键组合 keys"
                    stepAbortReason = "invalid_arguments"
                    break
                }
                await enforceExternalAppFocusBeforeMutation()
                telemetry.markClock(.action)
                let pressedOK: Bool
                if let hook = pressKeysActionHook {
                    pressedOK = await hook(keys, rep)
                } else {
                    pressedOK = await DesktopActions.pressKeysAsync(keys, repeatCount: rep, guard: guardObj)
                }
                if !pressedOK {
                    _ = actionGate.inputTracker.releaseAllHeldInputsAtomically()
                    stepOK = false
                    stepDict["interrupted"] = true
                    stepDict["reason"] = guardObj.interruptReason ?? "用户打断操作"
                    stepAbortReason = "interrupted"
                    break
                }
                AXInspector.shared.invalidateCache()
                batchMutated = true
                lastStepAdvancedGen = false
                stepDict["keys"] = keys

            case "scroll":
                let dy = (step["dy"] as? Int) ?? 320
                let dx = (step["dx"] as? Int) ?? 0
                let target = step["target"] as? String
                await enforceExternalAppFocusBeforeMutation()
                var pt: CGPoint? = nil
                if let t = target, let frame = latestFrame {
                    if let hook = groundElementHook {
                        pt = (await hook(t, nil, nil, nil, frame, currentFront.pid, currentFront.name, false, []))?.screenPoint
                    } else {
                        pt = (await ElementGrounder.locate(
                            target: t,
                            elementID: nil,
                            rawX: nil,
                            rawY: nil,
                            frame: frame,
                            pid: currentFront.pid,
                            frontmostAppName: currentFront.name,
                            cloudGrounder: cloudGrounder,
                            telemetry: telemetry,
                            groundScreenshot: nil,
                            dockCheck: dockCheckFn
                        ))?.screenPoint
                    }
                }
                telemetry.markClock(.action)
                if let hook = scrollActionHook {
                    await hook(pt, dx, dy)
                } else {
                    await DesktopActions.scrollAsync(at: pt, dx: dx, dy: dy, guard: guardObj)
                }
                batchMutated = true
                lastStepAdvancedGen = false
                stepDict["dx"] = dx
                stepDict["dy"] = dy

            case "wait":
                let secs = min(3.0, max(0.05, (step["seconds"] as? NSNumber)?.doubleValue ?? 0.25))
                try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
                if let intReason = pollInterrupt() {
                    _ = actionGate.inputTracker.releaseAllHeldInputsAtomically()
                    stepOK = false
                    stepDict["interrupted"] = true
                    stepDict["reason"] = intReason
                    stepAbortReason = "interrupted"
                    break
                }
                stepDict["waited"] = secs

            default:
                stepOK = false
                stepDict["error"] = "不支持的批量动作类型：\(stepType)"
                stepAbortReason = "unsupported_step_type"
            }

            if stepOK && expectChange {
                let changed = await checkBatchStepLumaChanged(beforeThumbnail: stepBeforeThumb)
                stepDict["screen_changed"] = changed
                if !changed {
                    stepOK = false
                    stepDict["expect_screen_change_failed"] = true
                    stepDict["error"] = "步骤 #\(idx) (\(stepType)) 期望屏幕发生变化 (expect_screen_change=true)，但画面未变化，已中止剩余步骤"
                    stepAbortReason = "expect_screen_change_unmet"
                }
            }

            let stepMs = (CFAbsoluteTimeGetCurrent() - stepStart) * 1000.0
            let roundedStepMs = (stepMs * 10.0).rounded() / 10.0
            stepDict["step"] = idx
            stepDict["type"] = stepType
            stepDict["ok"] = stepOK
            stepDict["execution_ms"] = roundedStepMs
            stepResults.append(stepDict)
            timings.append(CommandTiming(stepIndex: idx, type: stepType, executionMs: stepMs, ok: stepOK))

            if stepOK {
                executedSteps += 1
            } else {
                stoppedAtStep = idx
                abortReason = stepAbortReason ?? "step_failed"
                break
            }
        }

        lastBatchTimings = timings
        if stoppedAtStep != nil {
            _ = actionGate.inputTracker.releaseAllHeldInputsAtomically()
        }
        if batchMutated && !lastStepAdvancedGen {
            lastActionGen = actionGate.advanceGeneration(reason: "run_actions")
        }

        let (changed, postJPEG) = await capturePostActionFrame(beforeThumbnail: batchStartThumb, timeoutMs: 700)
        var postRelPath: String? = nil
        if let postJPEG {
            postRelPath = activeSessionRecorder?.saveStepFrame(
                step: currentStep,
                phase: .post,
                jpegData: postJPEG,
                action: "run_actions"
            )?.relativePath
        }
        let outboundPostJPEG: Data?
        let pointerMarkerHint: String?
        if let pointerPoint = lastPointerScreenPoint {
            let annotated = Self.prepareOutboundPointerMarker(
                postFrame: latestFrame,
                postJPEG: postJPEG,
                screenPoint: pointerPoint,
                enabled: config.pointerMarkerEnabled
            )
            outboundPostJPEG = annotated.jpeg
            pointerMarkerHint = annotated.markerHint
            if annotated.markerHint != nil {
                lastOutboundAnnotatedJPEG = annotated.jpeg
            }
        } else {
            outboundPostJPEG = postJPEG
            pointerMarkerHint = nil
        }

        let totalMs = (CFAbsoluteTimeGetCurrent() - batchStart) * 1000.0
        let roundedTotalMs = (totalMs * 10.0).rounded() / 10.0
        let savedRoundTrips = max(0, executedSteps - 1)
        let finalFront = currentFrontmostApp().name
        let batchOK = (stoppedAtStep == nil && executedSteps == actions.count)

        telemetry.logActionBatch(
            totalSteps: actions.count,
            executedSteps: executedSteps,
            savedRoundTrips: savedRoundTrips,
            totalMs: totalMs,
            stepTimingsMs: timings.map(\.executionMs),
            ok: batchOK,
            stoppedAtStep: stoppedAtStep,
            abortReason: abortReason,
            screenChanged: changed,
            frontmostApp: finalFront,
            reason: reason
        )

        var res: [String: Any] = [
            "ok": batchOK,
            "executed_steps": executedSteps,
            "total_steps": actions.count,
            "step_results": stepResults,
            "saved_round_trips": savedRoundTrips,
            "total_execution_ms": roundedTotalMs,
            "screen_changed": changed,
            "frame_generation": lastActionGen,
            "frontmost_app": finalFront
        ]
        if let stoppedAtStep {
            res["stopped_at_step"] = stoppedAtStep
        }
        if let abortReason {
            res["abort_reason"] = abortReason
        }
        if let pointerMarkerHint {
            res["pointer_marker"] = pointerMarkerHint
        }
        return (res, outboundPostJPEG, changed, postRelPath)
    }

    private static func isDesktopActionTool(_ name: String, args: [String: Any]) -> Bool {
        switch name {
        case "click", "type_text", "press_keys", "scroll", "drag", "draw_shape", "open_app", "open_url", "menu_action", "run_actions":
            return true
        case "manage_windows":
            return ((args["action"] as? String) ?? "list") == "focus"
        default:
            return false
        }
    }

    private func ensureFrame() async -> CapturedFrame? {
        if let f = latestFrame { return f }
        let captured = await captureScreen(fresh: false)
        if let captured { latestFrame = captured }
        return captured
    }

    private func toolStatusLabel(_ name: String, args: [String: Any]) -> String {
        switch name {
        case "see_screen": return "查看屏幕…"
        case "read_text": return "识别屏幕文字…"
        case "inspect_ui": return "解析窗口控件…"
        case "click":
            if let t = args["target"] as? String { return "点击 \(t)" }
            if let id = args["element_id"] as? Int { return "点击 #\(id)" }
            return "执行点击…"
        case "type_text": return "输入文本…"
        case "press_keys": return "快捷键 \(args["keys"] as? String ?? "")"
        case "open_app": return "打开 \(args["name"] as? String ?? "")"
        case "run_actions":
            if let reason = args["reason"] as? String, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "批量执行：\(reason)"
            }
            let count = (args["actions"] as? [[String: Any]])?.count ?? 0
            return count > 0 ? "批量执行 \(count) 步操作…" : "批量执行操作…"
        case "show_card": return "固定摘要卡片"
        case "highlight": return "标注屏幕区域"
        case "draw_shape":
            let shapeName = (args["shape"] as? String) ?? "图形"
            return "绘制 \(shapeName)"
        case "clear_shapes": return "清除屏幕图形"
        case "clear_annotations": return "清除屏幕标注"
        case "search_memory": return "检索本地记忆…"
        case "save_memory": return "保存本地记忆…"
        case "task_create": return "创建任务…"
        case "task_update": return "更新任务状态…"
        case "task_complete": return "完成任务…"
        case "task_list": return "查看任务队列…"
        default: return "执行 \(name)…"
        }
    }

    private func parseInt64Arg(_ raw: Any?) -> Int64? {
        guard let raw, !(raw is Bool) else { return nil }
        if let v = raw as? Int64 { return v }
        if let v = raw as? Int { return Int64(v) }
        if let num = raw as? NSNumber {
            // Avoid bridging CFBoolean as NSNumber (0/1)
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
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
                status["warning"] = "「\(displayLabel)」未成为前台（当前前台为「\(frontmost.name)」），且当前截屏显示器上无可见窗口（窗口位于其他显示器）。禁止盲点 macOS Dock，请改用 manage_windows(action=\"focus\", app=\"\(displayLabel)\") 或告知用户切换显示器。"
            } else {
                status["warning"] = "「\(displayLabel)」未能成为前台（当前前台仍为「\(frontmost.name)」）且当前屏幕上没有在屏窗口（窗口可能已关闭、最小化或在其它桌面空间）。禁止盲点屏幕边缘的 macOS Dock，请重试 manage_windows(action=\"focus\", app=\"\(displayLabel)\") 或直接告知用户手动打开「\(displayLabel)」窗口。"
            }
        } else if visibleCount == 0 {
            if hasOtherDisplayWindow {
                status["warning"] = "「\(displayLabel)」已位于前台，但当前截屏显示器上无可见窗口（窗口位于其他显示器，见 other_display_frame）。禁止盲点 Dock，请使用 manage_windows 或提示用户将窗口移到当前屏幕。"
            } else {
                status["warning"] = "「\(displayLabel)」虽已成为前台，但当前显示器上无可见窗口（visible_window_count=0，可能主窗口已关闭、最小化或在其它桌面空间）。禁止盲点 Dock，请尝试 manage_windows(action=\"focus\", app=\"\(displayLabel)\")、新建窗口快捷键或告知用户。"
            }
        } else if !targetFrontmost {
            status["warning"] = "「\(displayLabel)」在当前屏幕有 \(visibleCount) 个可见窗口，但前台仍为「\(frontmost.name)」。请勿在错误前台下盲点界面或 Dock，请重试 manage_windows(action=\"focus\", app=\"\(displayLabel)\")。"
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
        if ElementGrounder.targetsSystemChrome(t) {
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
        imagePoint: CGPoint,
        normalizedY: Double,
        hitDesc: String,
        screenChanged: Bool,
        beforeApp: String,
        afterApp: String,
        target: String?,
        targetKey: String,
        failedCoordsByTarget: inout [String: [CGPoint]]
    ) -> [String: Any] {
        let unexpectedSwitch = isUnexpectedAppSwitch(
            beforeApp: beforeApp,
            afterApp: afterApp,
            target: target,
            normalizedY: normalizedY
        )

        if (!screenChanged || unexpectedSwitch) && !targetKey.isEmpty {
            var prev = failedCoordsByTarget[targetKey] ?? []
            prev.append(imagePoint)
            failedCoordsByTarget[targetKey] = prev
        } else if screenChanged && !unexpectedSwitch && !targetKey.isEmpty {
            failedCoordsByTarget.removeValue(forKey: targetKey)
        }

        var res: [String: Any] = [
            "ok": true,
            "source": source,
            "screen_x": Int(screenPoint.x),
            "screen_y": Int(screenPoint.y),
            "hit_element": hitDesc,
            "screen_changed": screenChanged,
            "frontmost_app": afterApp
        ]

        if unexpectedSwitch {
            res["app_switched_unexpectedly"] = true
            res["previous_app"] = beforeApp
            res["hint"] = "Click switched focus from \(beforeApp) to \(afterApp) (likely hit Dock or another window). Refocus \(beforeApp), inspect_ui or retry inside \(beforeApp) window with escalate=true, and continue completing the user's original request."
        } else if !screenChanged {
            res["no_effect"] = true
            res["hint"] = "Click produced no visible screen change; retry with escalate=true, a different target, or a keyboard shortcut."
        }

        return res
    }

    private func encodeJSON(_ dict: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: []),
              let str = String(data: data, encoding: .utf8) else { return "{\"ok\":false}" }
        return str
    }
}
