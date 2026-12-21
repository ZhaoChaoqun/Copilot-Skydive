import AppKit
import CoreGraphics
import Foundation

private struct PendingToolCall: Sendable {
    let callID: String
    let name: String
    let argumentsJSON: String
}

/// End-to-end single-process Agent session orchestrator bridging AudioCaptureEngine,
/// RealtimeClient, ScreenCaptureManager, AXInspector, VisionOCR, ElementGrounder,
/// CloudGrounder, DesktopActions, TelemetryLogger, and the native Liquid Glass UI (`AppState`).
@MainActor
public final class AgentSession {
    public let state: AppState
    public let telemetry: TelemetryLogger
    public private(set) var activeSessionRecorder: SessionRecorder?

    private let config: EnvConfig
    private let realtime: RealtimeTransport
    private let cloudGrounder: CloudGrounder
    private let audio: AudioCaptureEngine
    private let recorderFactory: (@Sendable (EnvConfig, TelemetryLogger) -> SessionRecorder)?
    private let autoSessionRecording: Bool
    private let captureFrameHook: (@Sendable (Bool) async -> CapturedFrame?)?
    private let testToolHook: (@Sendable (String, [String: Any]) async -> [String: Any]?)?
    private let micPermissionHook: (@Sendable () async -> Bool)?
    private let audioStartHook: (@Sendable () throws -> Void)?

    private var activeTurnTask: Task<Void, Never>?
    private var toolRunnerTask: Task<Void, Never>?
    private var pendingToolQueue: [PendingToolCall] = []
    private var turnEpoch: UInt64 = 0
    private var responseInFlight = false
    private var pendingResponseCreateAfterDone = false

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

    public var pendingToolCount: Int { pendingToolQueue.count }
    public var isToolRunnerActive: Bool { toolRunnerTask != nil }

    public init(
        state: AppState,
        config: EnvConfig = .shared,
        realtime: RealtimeTransport? = nil,
        cloudGrounder: CloudGrounder? = nil,
        telemetry: TelemetryLogger = .shared,
        sessionRecorder: SessionRecorder? = nil,
        recorderFactory: (@Sendable (EnvConfig, TelemetryLogger) -> SessionRecorder)? = nil,
        autoSessionRecording: Bool? = nil,
        captureFrameHook: (@Sendable (Bool) async -> CapturedFrame?)? = nil,
        testToolHook: (@Sendable (String, [String: Any]) async -> [String: Any]?)? = nil,
        micPermissionHook: (@Sendable () async -> Bool)? = nil,
        audioStartHook: (@Sendable () throws -> Void)? = nil
    ) {
        self.state = state
        self.config = config
        let auth = AuthProvider(config: config)
        self.realtime = realtime ?? RealtimeClient(config: config, auth: auth, telemetry: telemetry)
        self.cloudGrounder = cloudGrounder ?? CloudGrounder(config: config, auth: auth)
        self.telemetry = telemetry
        self.activeSessionRecorder = sessionRecorder
        self.recorderFactory = recorderFactory
        self.autoSessionRecording = autoSessionRecording
            ?? (sessionRecorder != nil || recorderFactory != nil || !SessionRecorder.isRunningUnderTests())
        self.captureFrameHook = captureFrameHook
        self.testToolHook = testToolHook
        self.micPermissionHook = micPermissionHook
        self.audioStartHook = audioStartHook
        self.audio = AudioCaptureEngine()

        // Wire audio level -> Metal shader orb amplitude at 60fps
        self.audio.onAudioLevel = { [weak state] rms, peak in
            Task { @MainActor in
                state?.audioRMS = rms
                state?.audioPeak = peak
            }
        }
        // Wire 24kHz PCM16 chunks -> Realtime WebSocket
        self.audio.onPCMChunk = { [weak self] data in
            guard let self else { return }
            Task {
                await self.realtime.appendAudioPCM16(data)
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
        cancelExecutionTasks()
        state.audioRMS = 0
        state.audioPeak = 0
        state.agentCursorVisible = false
        state.agentActionLabel = nil
        state.phase = .idle
        state.statusText = "就绪 · ⌥Space 唤醒"
        finalizeSessionRecorderIfNeeded(outcome: "completed")
        Task {
            await realtime.cancelResponse()
        }
    }

    public func interrupt() {
        GlassChimes.shared.play(.stop)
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

        // Immediately drop Composer focus and reactivate the external frontmost app
        // BEFORE capturing the screen or querying AXInspector.
        state.onReleaseFocus?()

        cancelExecutionTasks()
        let epoch = turnEpoch

        state.lastUserPrompt = prompt
        state.composerText = ""
        state.phase = .thinking
        state.statusText = "思考中…"
        state.streamingAnswer = ""
        state.lastError = nil
        streamingBuffer = ""
        stepCount = 0
        failedClickCoordsByTarget.removeAll()

        activeTurnTask = Task { [weak self] in
            guard let self else { return }
            await self.waitForExternalAppFocus()
            guard !Task.isCancelled, self.turnEpoch == epoch else { return }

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

                let front = AXInspector.shared.frontmostApp()
                self.telemetry.newTurn(source: "text", prompt: prompt, frontmostApp: front.name)
                self.hasActiveTurn = true
                self.telemetry.markClock(.endpoint, explicitMs: 0.0)
                self.telemetry.logUserInput(source: "text", text: prompt, isFinal: true)

                let enriched = "[Frontmost app: \(front.name)] \(prompt)"
                self.responseInFlight = true
                if frame?.jpegData != nil {
                    self.telemetry.recordFrameToModel()
                }
                try await self.realtime.sendUserText(enriched, attachedJPEG: frame?.jpegData, triggerResponse: true)
            } catch {
                guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                self.responseInFlight = false
                self.state.phase = .idle
                self.state.lastError = error.localizedDescription
                self.state.statusText = "请求失败"
                self.state.streamingAnswer = "连接云端实时引擎失败：\(error.localizedDescription)"
                self.telemetry.logError(error.localizedDescription, context: "submitTextPrompt")
                if self.hasActiveTurn {
                    self.telemetry.finishTurn(status: "error", error: error.localizedDescription)
                    self.hasActiveTurn = false
                }
            }
        }
    }

    public func shutdown() {
        cancelExecutionTasks()
        setVoiceLiveActive(false)
        audio.stop()
        ScreenCaptureManager.shared.stopStream()
        finalizeSessionRecorderIfNeeded(outcome: "shutdown")
        Task { await realtime.disconnect() }
    }

    /// Exposes event dispatch for deterministic offline unit testing with a mock `RealtimeTransport`.
    public func dispatchEventForTesting(_ event: RealtimeEvent) {
        handleRealtimeEvent(event)
    }

    private func logSessionStartIfNeeded() {
        ensureSessionRecorderStarted()
        guard !sessionStartLogged else { return }
        sessionStartLogged = true
        telemetry.logSessionStart(backend: config.backend, grounder: config.grounderDeployment)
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

    private func cancelExecutionTasks() {
        turnEpoch &+= 1
        activeTurnTask?.cancel()
        activeTurnTask = nil
        toolRunnerTask?.cancel()
        toolRunnerTask = nil
        pendingToolQueue.removeAll()
        responseInFlight = false
        pendingResponseCreateAfterDone = false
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

    private func captureScreen(fresh: Bool) async -> CapturedFrame? {
        if let hook = captureFrameHook {
            return await hook(fresh)
        }
        return try? await ScreenCaptureManager.shared.captureFrame(fresh: fresh)
    }

    // MARK: - Realtime event routing

    private func wireRealtimeEvents() async {
        await realtime.setEventHandler { [weak self] event in
            Task { @MainActor in
                self?.handleRealtimeEvent(event)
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
            // Speculatively prewarm a hot screenshot as soon as user starts talking
            transcriptBuffer = ""
            streamingBuffer = ""
            lastVoiceSpeechMs = nil
            telemetry.markSpeechStarted()
            telemetry.logWSEvent(direction: "recv", eventType: "input_audio_buffer.speech_started")
            state.phase = .listening
            state.statusText = "听到语音…"
            Task { [weak self] in
                guard let self else { return }
                self.prewarmedFrame = await self.captureScreen(fresh: false)
            }

        case .speechStopped:
            // Voice first-turn closed loop: attach fresh/prewarmed screenshot + frontmost app
            // before explicitly sending `response.create` (since `turn_detection.create_response = false`).
            telemetry.logWSEvent(direction: "recv", eventType: "input_audio_buffer.speech_stopped")
            let capturedSpeechMs = telemetry.consumeSpeechDurationMs()
            lastVoiceSpeechMs = capturedSpeechMs
            let endpointTimestamp = CFAbsoluteTimeGetCurrent()
            cancelExecutionTasks()
            let epoch = turnEpoch
            stepCount = 0
            failedClickCoordsByTarget.removeAll()
            streamingBuffer = ""
            state.phase = .thinking
            state.statusText = "理解中…"

            activeTurnTask = Task { [weak self] in
                guard let self else { return }
                guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                let now = CFAbsoluteTimeGetCurrent()
                let frame: CapturedFrame?
                if let pre = self.prewarmedFrame, (now - pre.capturedAt) < 2.0 {
                    frame = pre
                    self.prewarmedFrame = nil
                } else {
                    frame = await self.captureScreen(fresh: false)
                }
                guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                if let frame {
                    self.latestFrame = frame
                }
                let front = AXInspector.shared.frontmostApp()
                self.telemetry.newTurn(source: "voice", frontmostApp: front.name)
                self.hasActiveTurn = true
                self.telemetry.markClock(
                    .endpoint,
                    at: endpointTimestamp,
                    explicitMs: Double(self.config.vadSilenceMs)
                )
                do {
                    if let jpeg = frame?.jpegData {
                        self.telemetry.recordFrameToModel()
                        try await self.realtime.sendScreenAttachment(
                            jpeg,
                            caption: "[Frontmost app: \(front.name)] Current desktop screenshot for the user's voice request"
                        )
                    }
                    guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                    self.responseInFlight = true
                    try await self.realtime.createResponse()
                } catch {
                    guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                    self.responseInFlight = false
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
            if isFinal {
                transcriptBuffer = text
                state.lastUserPrompt = text
                telemetry.logUserInput(source: "voice", text: text, isFinal: true, speechMs: lastVoiceSpeechMs)
                lastVoiceSpeechMs = nil
            } else {
                transcriptBuffer += text
                state.liveTranscript = transcriptBuffer
            }

        case .responseCreated:
            responseInFlight = true
            telemetry.logWSEvent(direction: "recv", eventType: "response.created")
            telemetry.markClock(.feedback)

        case .assistantTextDelta(let delta):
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

        case .assistantTextDone(let full):
            if !full.isEmpty {
                streamingBuffer = full
                state.streamingAnswer = full
                state.showAnswerPlatter = true
                state.appendNote(user: state.lastUserPrompt, assistant: full)
                telemetry.logAssistantReply(full)
            }

        case .functionCall(let callID, let name, let argsJSON):
            telemetry.logWSEvent(
                direction: "recv",
                eventType: "response.function_call_arguments.done",
                fields: ["detail": "\(name) (\(callID))", "tool": name, "call_id": callID]
            )
            telemetry.markClock(.feedback)
            pendingToolQueue.append(PendingToolCall(callID: callID, name: name, argumentsJSON: argsJSON))
            startToolRunnerIfNeeded(epoch: turnEpoch)

        case .responseDone:
            responseInFlight = false
            telemetry.logWSEvent(direction: "recv", eventType: "response.done")
            // If all tools already drained while the prior response was still open, send the single deferred response.create now.
            if pendingResponseCreateAfterDone && pendingToolQueue.isEmpty && toolRunnerTask == nil {
                pendingResponseCreateAfterDone = false
                let epoch = turnEpoch
                activeTurnTask = Task { [weak self] in
                    guard let self, !Task.isCancelled, self.turnEpoch == epoch else { return }
                    self.responseInFlight = true
                    do {
                        try await self.realtime.createResponse()
                    } catch {
                        self.responseInFlight = false
                        self.telemetry.logError(error.localizedDescription, context: "deferredCreateResponse")
                    }
                }
                return
            }
            // Keep working UI active while queued tool calls are still draining.
            if toolRunnerTask != nil || !pendingToolQueue.isEmpty {
                return
            }
            if hasActiveTurn {
                telemetry.finishTurn(status: "completed")
                hasActiveTurn = false
            }
            if let recorder = activeSessionRecorder {
                state.lastSessionReportURL = recorder.writeSummaryAndReport(outcome: "active").reportURL
            }
            state.agentCursorVisible = false
            state.agentActionLabel = nil
            if isVoiceLiveActive {
                state.phase = state.isMuted ? .muted : .listening
                state.statusText = state.isMuted ? "已静音" : "正在聆听…"
            } else {
                state.phase = .idle
                state.statusText = "完成"
            }

        case .error(let msg):
            responseInFlight = false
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
        }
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

        // Send exactly ONE `response.create` after the entire tool queue drains.
        // If the server has not yet emitted `response.done` for the tool-emitting response,
        // defer until `.responseDone` so we never trigger `active response in progress`.
        if responseInFlight {
            pendingResponseCreateAfterDone = true
        } else {
            responseInFlight = true
            do {
                try await realtime.createResponse()
            } catch {
                if self.turnEpoch == epoch {
                    responseInFlight = false
                    telemetry.logError(error.localizedDescription, context: "toolQueueCreateResponse")
                }
            }
        }
    }

    private func capturePostActionFrame(beforeThumbnail: [UInt8]?, timeoutMs: Int = 700) async -> (changed: Bool, jpeg: Data?) {
        let changed: Bool
        if let thumb = beforeThumbnail, captureFrameHook == nil {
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
            try? await realtime.sendToolOutput(callID: callID, outputJSON: err, attachedJPEG: nil, triggerResponse: false)
            return
        }

        let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any]) ?? [:]
        let currentStep = stepCount
        let beforeAppForLog = AXInspector.shared.frontmostApp().name
        state.phase = .working
        state.statusText = toolStatusLabel(name, args: args)

        let guardObj = InterruptGuard()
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
                if let frame = await captureScreen(fresh: true) {
                    latestFrame = frame
                    attachedJPEG = frame.jpegData
                    let front = AXInspector.shared.frontmostApp()
                    resultDict = [
                        "ok": true,
                        "frontmost_app": front.name,
                        "image_width": frame.geometry.imageWidth,
                        "image_height": frame.geometry.imageHeight
                    ]
                } else {
                    resultDict = ["ok": false, "error": "屏幕录制权限未授权或截屏失败"]
                }

            case "read_text":
                let scan = (args["scan"] as? String) ?? "viewport"
                if let frame = await captureScreen(fresh: false) {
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
                let front = AXInspector.shared.frontmostApp()
                let frame = await captureScreen(fresh: false)
                if let frame { latestFrame = frame }
                let displayRect = frame?.geometry.screenRect
                let maxEls = max(20, min(180, limit))
                let elements = await DesktopActions.performOffMain {
                    AXInspector.shared.inspectUI(pid: front.pid, displayRect: displayRect, maxElements: maxEls)
                }
                resultDict = [
                    "ok": true,
                    "frontmost_app": front.name,
                    "count": elements.count,
                    "elements": AXInspector.shared.formatInspectUI(elements, limit: limit)
                ]

            case "click":
                let target = args["target"] as? String
                let elID = args["element_id"] as? Int
                let rx = (args["x"] as? NSNumber)?.doubleValue
                let ry = (args["y"] as? NSNumber)?.doubleValue
                let button = (args["button"] as? String) ?? "left"
                let count = (args["count"] as? Int) ?? 1
                let mods = (args["modifiers"] as? [String]) ?? []
                let explicitEscalate = (args["escalate"] as? Bool) ?? false

                guard let frame = await ensureFrame() else {
                    resultDict = ["ok": false, "error": "无可用屏幕帧"]
                    break
                }
                let front = AXInspector.shared.frontmostApp()
                let beforeApp = front.name
                let targetKey = (target ?? elID.map { "#\($0)" } ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                logTarget = target ?? elID.map { "#\($0)" }
                let excludeCoords = targetKey.isEmpty ? [] : (failedClickCoordsByTarget[targetKey] ?? [])
                let shouldEscalate = explicitEscalate || !excludeCoords.isEmpty

                if let grounded = await ElementGrounder.locate(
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
                    telemetry: telemetry
                ) {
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

                    let beforeThumb = frame.thumbnail
                    let savedCursor = DesktopActions.currentCursor()
                    state.agentCursorVisible = true
                    state.agentActionLabel = target ?? (elID.map { "#\($0)" } ?? "点击")
                    state.agentCursorTarget = grounded.screenPoint
                    telemetry.logPointer(
                        kind: "cursor",
                        x: grounded.screenPoint.x,
                        y: grounded.screenPoint.y,
                        label: state.agentActionLabel
                    )
                    try? await Task.sleep(nanoseconds: 140_000_000)

                    if Task.isCancelled || self.turnEpoch != epoch { return }
                    if guardObj.checkInterrupted() {
                        resultDict = ["ok": false, "interrupted": true, "reason": "用户移动鼠标打断操作"]
                        break
                    }

                    state.triggerClickRipple(at: grounded.screenPoint)
                    GlassChimes.shared.play(.click)
                    let hitDesc = await DesktopActions.performOffMain {
                        AXInspector.shared.elementAt(screenPoint: grounded.screenPoint)
                    }
                    telemetry.markClock(.action)
                    await DesktopActions.clickAsync(at: grounded.screenPoint, button: button, count: count, modifiers: mods, guard: guardObj)
                    await DesktopActions.restoreCursorAsync(savedCursor)
                    AXInspector.shared.invalidateCache()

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

                    let afterApp = AXInspector.shared.frontmostApp().name
                    let normalizedY = imgPt.y / Double(max(1, frame.geometry.imageHeight))
                    let outcome = Self.evaluateClickOutcome(
                        source: grounded.source,
                        screenPoint: grounded.screenPoint,
                        imagePoint: imgPt,
                        normalizedY: normalizedY,
                        hitDesc: hitDesc ?? "",
                        screenChanged: changed,
                        beforeApp: beforeApp,
                        afterApp: afterApp,
                        target: target,
                        targetKey: targetKey,
                        failedCoordsByTarget: &failedClickCoordsByTarget
                    )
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
                // Unrestricted by default per user requirement; only enforce Secure Input block when SKYDIVE_STRICT_SAFETY=1
                if config.strictSafety && DesktopActions.isSecureInputEnabled() {
                    resultDict = ["ok": false, "error": "SKYDIVE_STRICT_SAFETY=1 已开启，检测到 macOS 安全输入已暂停自动输入。"]
                } else {
                    let beforeThumb = latestFrame?.thumbnail
                    telemetry.markClock(.action)
                    await DesktopActions.typeTextAsync(text, submit: submit)
                    AXInspector.shared.invalidateCache()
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
                        "frontmost_app": AXInspector.shared.frontmostApp().name
                    ]
                }

            case "press_keys":
                let keys = (args["keys"] as? String) ?? ""
                let rep = (args["repeat"] as? Int) ?? 1
                let beforeThumb = latestFrame?.thumbnail
                telemetry.markClock(.action)
                await DesktopActions.pressKeysAsync(keys, repeatCount: rep)
                AXInspector.shared.invalidateCache()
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
                    "frontmost_app": AXInspector.shared.frontmostApp().name
                ]

            case "scroll":
                let dy = (args["dy"] as? Int) ?? 320
                let dx = (args["dx"] as? Int) ?? 0
                let target = args["target"] as? String
                let beforeThumb = latestFrame?.thumbnail
                var pt: CGPoint? = nil
                if let t = target, let frame = await ensureFrame() {
                    let front = AXInspector.shared.frontmostApp()
                    pt = (await ElementGrounder.locate(
                        target: t,
                        elementID: nil,
                        rawX: nil,
                        rawY: nil,
                        frame: frame,
                        pid: front.pid,
                        frontmostAppName: front.name,
                        cloudGrounder: cloudGrounder,
                        telemetry: telemetry
                    ))?.screenPoint
                }
                telemetry.markClock(.action)
                await DesktopActions.scrollAsync(at: pt, dx: dx, dy: dy, guard: guardObj)
                AXInspector.shared.invalidateCache()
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
                    "frontmost_app": AXInspector.shared.frontmostApp().name
                ]

            case "drag":
                if let frame = await ensureFrame() {
                    let front = AXInspector.shared.frontmostApp()
                    let p1 = await ElementGrounder.locate(
                        target: args["from_target"] as? String,
                        elementID: nil,
                        rawX: (args["from_x"] as? NSNumber)?.doubleValue,
                        rawY: (args["from_y"] as? NSNumber)?.doubleValue,
                        frame: frame,
                        pid: front.pid,
                        frontmostAppName: front.name,
                        cloudGrounder: cloudGrounder,
                        telemetry: telemetry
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
                        telemetry: telemetry
                    )
                    if let a = p1?.screenPoint, let b = p2?.screenPoint {
                        let beforeThumb = frame.thumbnail
                        state.agentCursorVisible = true
                        state.agentActionLabel = "拖拽"
                        state.agentCursorTarget = a
                        telemetry.logPointer(kind: "cursor", x: a.x, y: a.y, label: "拖拽")
                        try? await Task.sleep(nanoseconds: 100_000_000)
                        if Task.isCancelled || self.turnEpoch != epoch { return }
                        state.agentCursorTarget = b
                        telemetry.markClock(.action)
                        await DesktopActions.dragAsync(from: a, to: b, guard: guardObj)
                        AXInspector.shared.invalidateCache()
                        let (changed, postJPEG) = await capturePostActionFrame(beforeThumbnail: beforeThumb, timeoutMs: 650)
                        attachedJPEG = postJPEG
                        logScreenChanged = changed
                        if let postJPEG {
                            postFrameRelPath = activeSessionRecorder?.saveStepFrame(step: currentStep, phase: .post, jpegData: postJPEG, action: name)?.relativePath
                        }
                        resultDict = [
                            "ok": true,
                            "screen_changed": changed,
                            "frontmost_app": AXInspector.shared.frontmostApp().name
                        ]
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
                switch await DesktopActions.openAppAsync(named: appName) {
                case .success(let msg):
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    AXInspector.shared.invalidateCache()
                    let (changed, postJPEG) = await capturePostActionFrame(beforeThumbnail: beforeThumb, timeoutMs: 750)
                    attachedJPEG = postJPEG
                    logScreenChanged = changed
                    if let postJPEG {
                        postFrameRelPath = activeSessionRecorder?.saveStepFrame(step: currentStep, phase: .post, jpegData: postJPEG, action: name)?.relativePath
                    }
                    resultDict = [
                        "ok": true,
                        "message": msg,
                        "screen_changed": changed,
                        "frontmost_app": AXInspector.shared.frontmostApp().name
                    ]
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
                let beforeThumb = latestFrame?.thumbnail
                telemetry.markClock(.action)
                let res = await DesktopActions.performOffMain {
                    AXInspector.shared.triggerMenuAction(path: path)
                }
                switch res {
                case .success(let msg):
                    AXInspector.shared.invalidateCache()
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
                        "frontmost_app": AXInspector.shared.frontmostApp().name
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
                    AXInspector.shared.invalidateCache()
                    let (changed, postJPEG) = await capturePostActionFrame(beforeThumbnail: beforeThumb, timeoutMs: 650)
                    attachedJPEG = postJPEG
                    logScreenChanged = changed
                    if let postJPEG {
                        postFrameRelPath = activeSessionRecorder?.saveStepFrame(step: currentStep, phase: .post, jpegData: postJPEG, action: name)?.relativePath
                    }
                    resultDict = [
                        "ok": true,
                        "message": msg,
                        "screen_changed": changed,
                        "frontmost_app": AXInspector.shared.frontmostApp().name
                    ]
                } else {
                    let list = AXInspector.shared.listWindows().prefix(25).map { w in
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
                    let front = AXInspector.shared.frontmostApp()
                    if let grounded = await ElementGrounder.locate(
                        target: target,
                        elementID: elID,
                        rawX: nil,
                        rawY: nil,
                        frame: frame,
                        pid: front.pid,
                        frontmostAppName: front.name,
                        cloudGrounder: cloudGrounder,
                        telemetry: telemetry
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

            case "wait":
                let secs = min(3.0, max(0.05, (args["seconds"] as? NSNumber)?.doubleValue ?? 0.6))
                try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
                resultDict = ["ok": true, "waited": secs]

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
        let frontName = (resultDict["frontmost_app"] as? String) ?? AXInspector.shared.frontmostApp().name
        let outJSON = encodeJSON(resultDict)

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
            imageHeight: logImgH
        )

        if attachedJPEG != nil {
            telemetry.recordFrameToModel()
        }
        try? await realtime.sendToolOutput(
            callID: callID,
            outputJSON: outJSON,
            attachedJPEG: attachedJPEG,
            triggerResponse: false
        )
    }

    private static func isDesktopActionTool(_ name: String, args: [String: Any]) -> Bool {
        switch name {
        case "click", "type_text", "press_keys", "scroll", "drag", "open_app", "open_url", "menu_action":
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
        case "show_card": return "固定摘要卡片"
        case "highlight": return "标注屏幕区域"
        default: return "执行 \(name)…"
        }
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
